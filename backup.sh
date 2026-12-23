#!/usr/bin/env bash
set -euo pipefail

TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
BACKUP_DIR="/tmp/backup"
FOLDER="s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_NAME}"

source /app/encryption.sh

mkdir -p "$BACKUP_DIR"
trap 'rm -rf "$BACKUP_DIR"' EXIT

log() {
  echo "[$(date)] $1"
}

# Retries a failing command up to 5 times, waiting BKP_RETRY_FIRST_WAIT seconds (30 by default) before the first retry
# and twice as long before each next one: about 15 minutes in all, so a network blip or a storage outage of a few
# minutes doesn't cost a whole run.
RETRY_FIRST_WAIT="${BKP_RETRY_FIRST_WAIT:-30}"
if ! [[ "$RETRY_FIRST_WAIT" =~ ^[0-9]+$ ]]; then
  log "BKP_RETRY_FIRST_WAIT must be a whole number of seconds"
  exit 1
fi

retry() {
  local n=0 wait="$RETRY_FIRST_WAIT"
  until "$@"; do
    n=$((n+1))
    if [ "$n" -gt 5 ]; then
      log "Command failed after retries"
      exit 1
    fi
    log "Retry $n of 5 in ${wait}s..."
    sleep "$wait"
    wait=$((wait*2))
  done
}

check_encryption || exit 1

# An unmounted directory would upload empty archives until retention had deleted every real one
if [ ! -d "${BKP_FILES_DIR:-}" ] || [ -z "$(find "$BKP_FILES_DIR" -type f | head -n 1)" ]; then
  log "BKP_FILES_DIR (${BKP_FILES_DIR:-not set}) is not a directory holding files; no backup taken"
  exit 1
fi

log "Archiving $BKP_FILES_DIR"

FILE="$BACKUP_DIR/${BKP_NAME}_${TIMESTAMP}.tar.gz"
EXTENSION="tar.gz"

# tar exits 1 when a file changed while it was read: every other file is whole, and the next run takes that one
archive() {
  tar --create --gzip --numeric-owner --file "$FILE" --directory "$BKP_FILES_DIR" . || [ $? -eq 1 ]
}

retry archive

if [ -n "${BKP_ENCRYPTION_RECIPIENT:-}" ]; then

  log "Encrypting backup"

  age -r "$BKP_ENCRYPTION_RECIPIENT" -o "$FILE.age" "$FILE"
  rm -f "$FILE"

  FILE="$FILE.age"
  EXTENSION="$EXTENSION.age"

fi

log "Uploading backup"

retry aws s3 cp "$FILE" "$FOLDER/${TIMESTAMP}.${EXTENSION}" \
  --endpoint-url "$BKP_S3_ENDPOINT" \
  --no-progress

log "Upload complete"

rm -rf "$BACKUP_DIR"

# -----------------------
# RETENTION CLEANUP
# -----------------------

if [ -n "${BKP_RETENTION_DAYS:-}" ]; then

  log "Running retention cleanup (>${BKP_RETENTION_DAYS} days)"

  olderThan=$(date -d "$BKP_RETENTION_DAYS days ago" +%s)

  aws s3 ls "$FOLDER/" \
    --endpoint-url "$BKP_S3_ENDPOINT" \
  | while read -r line; do

      createDate=$(echo "$line" | awk '{print $1" "$2}')
      fileName=$(echo "$line" | awk '{print $4}')

      if [[ -n "$fileName" ]] && [[ $(date -d "$createDate" +%s) -lt $olderThan ]]; then

        log "Deleting old backup: $fileName"

        aws s3 rm "$FOLDER/$fileName" \
          --endpoint-url "$BKP_S3_ENDPOINT"

      fi
  done
fi

log "Backup job completed"
