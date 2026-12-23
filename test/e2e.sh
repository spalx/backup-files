#!/usr/bin/env bash
# Backs up a directory to a fake S3 with the image, restores from it, and checks encryption and retention.
#
#   test/e2e.sh                                                 builds and tests this checkout
#   BKP_E2E_IMAGE=ghcr.io/spalx/files-backup:1.0 test/e2e.sh    tests a published image
set -uo pipefail

cd "$(dirname "$0")"

COMPOSE=(docker compose -f compose.yml)
FAILED=0

pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1${2:+ -- $2}"
  FAILED=1
}
check() {
  local name="$1"
  shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}

cleanup() { "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1; }
trap cleanup EXIT

# sidecar [KEY=VALUE ...] -- <bash script>: runs the script in a one-off backup container, passing stdin through.
sidecar() {
  local envs=()
  while [ "$1" != "--" ]; do
    envs+=(-e "$1")
    shift
  done
  shift
  "${COMPOSE[@]}" run --rm -T --no-deps --quiet-pull "${envs[@]}" --entrypoint bash backup -c "$1" 2> >(grep -v -E '^ ?Container ' >&2)
}

# starts [KEY=VALUE ...]: starts the container with its own entrypoint and the schedule on.
# Prints "running" if it is still up after a few seconds, otherwise "exited:<code>".
starts() {
  local envs=(-e BKP_CRON_ENABLED=1) name="files-backup-e2e-start-$RANDOM"
  for e in "$@"; do envs+=(-e "$e"); done
  "${COMPOSE[@]}" run -d --no-deps --name "$name" "${envs[@]}" backup >/dev/null 2>&1
  sleep 4
  if [ "$(docker inspect -f '{{.State.Running}}' "$name")" = "true" ]; then
    echo running
  else
    echo "exited:$(docker inspect -f '{{.State.ExitCode}}' "$name")"
  fi
  docker logs "$name" >"$LAST_START_LOG" 2>&1
  docker rm -f "$name" >/dev/null
}

# objects [folder]: the object names in a folder under the prefix, BKP_NAME's by default
objects() {
  sidecar -- "aws s3 ls \"s3://\$BKP_S3_BUCKET/\$BKP_S3_PREFIX/${1:-\$BKP_NAME}/\" --endpoint-url \"\$BKP_S3_ENDPOINT\" 2>/dev/null" |
    awk '{print $4}'
}
empty_bucket() {
  sidecar -- 'aws s3 rm "s3://$BKP_S3_BUCKET/$BKP_S3_PREFIX/" --recursive --endpoint-url "$BKP_S3_ENDPOINT" >/dev/null 2>&1; true'
}
object_head() {
  sidecar -- "aws s3 cp \"s3://\$BKP_S3_BUCKET/\$BKP_S3_PREFIX/\$BKP_NAME/$1\" - --endpoint-url \"\$BKP_S3_ENDPOINT\" | head -c $2"
}
# put_object <folder/name>: uploads a few bytes under the prefix
put_object() {
  sidecar -- "printf x | aws s3 cp - \"s3://\$BKP_S3_BUCKET/\$BKP_S3_PREFIX/$1\" --endpoint-url \"\$BKP_S3_ENDPOINT\" >/dev/null"
}

# Every file under /data/files with its owner, mode and checksum, one per line
files_state() {
  sidecar -- 'cd /data/files && find . -type f | sort | while read -r f; do
    echo "$(stat -c "%n %u %a" "$f") $(md5sum <"$f" | cut -d" " -f1)"; done'
}

LAST_START_LOG=$(mktemp)
OUT=$(mktemp)

if [ -z "${BKP_E2E_IMAGE:-}" ]; then
  docker build -q -t files-backup:e2e .. >/dev/null || {
    echo "image build failed"
    exit 1
  }
fi

cleanup
"${COMPOSE[@]}" up -d s3 >/dev/null && sleep 3 || {
  echo "test stack failed to start"
  exit 1
}

KEY=$(sidecar -- 'age-keygen 2>/dev/null')
RECIPIENT=$(awk '/^# public key:/ {print $4}' <<<"$KEY")
[ -n "$RECIPIENT" ] || {
  echo "could not generate an age key"
  exit 1
}

sidecar -- 'rm -rf /data/files/* && mkdir /data/files/sub && printf a >/data/files/a.jpg && printf b >/data/files/b.jpg &&
  printf c >/data/files/sub/c.png && chown -R 33:33 /data/files && chmod 640 /data/files/a.jpg' >/dev/null
ORIGINAL=$(files_state)

# --- An encrypted backup -----------------------------------------------------------------

empty_bucket
sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" -- '/app/backup.sh' >"$OUT" 2>&1
ENCRYPTED=$(objects)
if [ "$(wc -l <<<"$ENCRYPTED" | tr -d ' ')" = 1 ] && [[ "$ENCRYPTED" == *.tar.gz.age ]]; then
  pass "an encrypted backup uploads one .tar.gz.age object"
else
  fail "an encrypted backup uploads one .tar.gz.age object" "got: $(tr '\n' ' ' <<<"$ENCRYPTED")"
  tail -5 "$OUT"
fi
check "  ... which is age ciphertext, not an archive" \
  test "$(object_head "$ENCRYPTED" 21)" = "age-encryption.org/v1"

# --- Restoring it -------------------------------------------------------------------------

# Lose one file, change another's content, owner and mode, and add one the backup does not have
sidecar -- 'rm /data/files/b.jpg && printf changed >/data/files/a.jpg && chown 0:0 /data/files/a.jpg &&
  chmod 600 /data/files/a.jpg && printf new >/data/files/new.jpg' >/dev/null
CHANGED=$(files_state)

sidecar -- "/app/restore.sh $ENCRYPTED </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -qi "key" "$OUT" && [ "$(files_state)" = "$CHANGED" ]; then
  pass "a restore without the key fails, names the key and changes no file"
else
  fail "a restore without the key fails, names the key and changes no file" "rc=$RC"
fi

printf '%s\n' "$KEY" |
  sidecar -- "/app/restore.sh $ENCRYPTED && [ ! -e /tmp/restore ] && echo NO_FILES_LEFT" >"$OUT" 2>&1
RC=$?
RESTORED=$(files_state)
if [ "$RC" -eq 0 ] && [ "$(grep -v '^./new.jpg ' <<<"$RESTORED")" = "$ORIGINAL" ] && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a restore with the key brings back every file with its owner and mode, and leaves no files"
else
  fail "a restore with the key brings back every file with its owner and mode, and leaves no files" "rc=$RC"
  diff <(echo "$ORIGINAL") <(echo "$RESTORED")
  tail -5 "$OUT"
fi
check "  ... and keeps a file added after the backup" grep -q '^./new.jpg ' <<<"$RESTORED"

# --- Failing closed -----------------------------------------------------------------------

check "the schedule refuses to start when encryption is required and the key is empty" \
  test "$(starts BKP_ENCRYPTION_REQUIRED=1 BKP_ENCRYPTION_RECIPIENT=)" != running
check "  ... and says which setting is missing" grep -q BKP_ENCRYPTION_RECIPIENT "$LAST_START_LOG"
check "the schedule refuses to start with a malformed key" \
  test "$(starts BKP_ENCRYPTION_RECIPIENT=age1notakey)" != running
check "the schedule starts when encryption is required and the key is valid" \
  test "$(starts BKP_ENCRYPTION_REQUIRED=1 "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT")" = running

empty_bucket
sidecar BKP_ENCRYPTION_REQUIRED=1 -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && [ -z "$(objects)" ]; then
  pass "a backup run that must encrypt and has no key fails and uploads nothing"
else
  fail "a backup run that must encrypt and has no key fails and uploads nothing" "rc=$RC objects=$(objects)"
fi

sidecar BKP_ENCRYPTION_RECIPIENT=age1notakey -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && [ -z "$(objects)" ]; then
  pass "a backup run with a malformed key fails and uploads nothing"
else
  fail "a backup run with a malformed key fails and uploads nothing" "rc=$RC objects=$(objects)"
fi

sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" BKP_S3_ENDPOINT=http://s3:1 BKP_RETRY_FIRST_WAIT=1 -- \
  '/app/backup.sh; rc=$?; [ ! -e /tmp/backup ] && echo NO_FILES_LEFT; exit $rc' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q "Uploading backup" "$OUT" && grep -q NO_FILES_LEFT "$OUT"; then
  pass "a backup run whose upload fails leaves no archive in the container"
else
  fail "a backup run whose upload fails leaves no archive in the container" "rc=$RC"
fi
WAITS="$(grep -oE 'Retry [0-9] of 5 in [0-9]+s' "$OUT" | tr '\n' ',')"
if [ "$WAITS" = "Retry 1 of 5 in 1s,Retry 2 of 5 in 2s,Retry 3 of 5 in 4s,Retry 4 of 5 in 8s,Retry 5 of 5 in 16s," ]; then
  pass "a failing upload is retried 5 times, each wait twice the one before"
else
  fail "a failing upload is retried 5 times, each wait twice the one before" "got: $WAITS"
fi

empty_bucket
sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" BKP_RETRY_FIRST_WAIT=soon -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q "BKP_RETRY_FIRST_WAIT must be a whole number" "$OUT" && [ -z "$(objects)" ]; then
  pass "a backup run with a malformed BKP_RETRY_FIRST_WAIT fails and uploads nothing"
else
  fail "a backup run with a malformed BKP_RETRY_FIRST_WAIT fails and uploads nothing" "rc=$RC objects=$(objects)"
fi

# --- Retention ----------------------------------------------------------------------------

empty_bucket
put_object files/kept.tar.gz.age
put_object other/kept.tar.gz.age
sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" BKP_RETENTION_DAYS=14 -- '/app/backup.sh' >"$OUT" 2>&1
check "retention keeps backups younger than BKP_RETENTION_DAYS" test "$(objects | grep -c .)" = 2

# Minus one day: everything uploaded before tomorrow counts as old
sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" BKP_RETENTION_DAYS=-1 -- '/app/backup.sh' >"$OUT" 2>&1
check "retention deletes older backups in BKP_NAME's folder" test -z "$(objects)"
check "  ... and leaves another folder's backups alone" test "$(objects other)" = kept.tar.gz.age

# --- Without encryption -------------------------------------------------------------------

check "the schedule starts with neither encryption setting" test "$(starts)" = running

empty_bucket
sidecar -- '/app/backup.sh' >"$OUT" 2>&1
PLAIN=$(objects)
if [ "$(wc -l <<<"$PLAIN" | tr -d ' ')" = 1 ] && [[ "$PLAIN" == *.tar.gz ]] &&
  [ "$(object_head "$PLAIN" 2 | od -An -tx1 | tr -d ' \n')" = 1f8b ]; then
  pass "without encryption settings, a backup uploads a gzip .tar.gz"
else
  fail "without encryption settings, a backup uploads a gzip .tar.gz" "got: $(tr '\n' ' ' <<<"$PLAIN")"
  tail -5 "$OUT"
fi

sidecar -- 'rm /data/files/sub/c.png' >/dev/null
sidecar -- "/app/restore.sh $PLAIN </dev/null" >"$OUT" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && [ "$(files_state)" = "$RESTORED" ]; then
  pass "an unencrypted backup restores without a key"
else
  fail "an unencrypted backup restores without a key" "rc=$RC"
  tail -5 "$OUT"
fi

sidecar -- '/app/list-backups.sh' >"$OUT" 2>&1
check "list-backups.sh lists the folder's backups" grep -q "$PLAIN" "$OUT"

# --- Nothing to back up -------------------------------------------------------------------

sidecar -- 'rm -rf /data/files/*' >/dev/null
empty_bucket
sidecar "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q BKP_FILES_DIR "$OUT" && [ -z "$(objects)" ]; then
  pass "a backup of an empty directory fails, names BKP_FILES_DIR and uploads nothing"
else
  fail "a backup of an empty directory fails, names BKP_FILES_DIR and uploads nothing" "rc=$RC objects=$(objects)"
fi

sidecar BKP_FILES_DIR=/data/missing "BKP_ENCRYPTION_RECIPIENT=$RECIPIENT" -- '/app/backup.sh' >"$OUT" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && grep -q BKP_FILES_DIR "$OUT" && [ -z "$(objects)" ]; then
  pass "a backup of a missing directory fails, names BKP_FILES_DIR and uploads nothing"
else
  fail "a backup of a missing directory fails, names BKP_FILES_DIR and uploads nothing" "rc=$RC objects=$(objects)"
fi

rm -f "$LAST_START_LOG" "$OUT"

if [ "$FAILED" -ne 0 ]; then
  echo "e2e: FAILED"
  exit 1
fi
echo "e2e: all passed"
