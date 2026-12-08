#!/usr/bin/env bash
set -euo pipefail

if [ -z "${1:-}" ]; then
  echo "Usage: restore.sh <backup-file>"
  exit 1
fi

if [ ! -d "${BKP_FILES_DIR:-}" ]; then
  echo "BKP_FILES_DIR (${BKP_FILES_DIR:-not set}) is not a directory to restore into"
  exit 1
fi

source /app/encryption.sh

BACKUP_FILE="$1"
S3_PATH="s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_NAME}/${BACKUP_FILE}"
TMP_DIR="/tmp/restore"
ARCHIVE="$TMP_DIR/backup.tar.gz"

# Read before anything else, so a missing key fails before the download and the restore
if [[ "$BACKUP_FILE" == *.age ]]; then
  IDENTITY=$(read_identity)
fi

mkdir -p "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading backup from:"
echo "$S3_PATH"

if [[ "$BACKUP_FILE" == *.age ]]; then
  aws s3 cp "$S3_PATH" "$ARCHIVE.age" --endpoint-url "$BKP_S3_ENDPOINT"

  echo "Decrypting backup..."
  printf '%s\n' "$IDENTITY" | age -d -i - -o "$ARCHIVE" "$ARCHIVE.age"
  rm -f "$ARCHIVE.age"
else
  aws s3 cp "$S3_PATH" "$ARCHIVE" --endpoint-url "$BKP_S3_ENDPOINT"
fi

# Every file in the archive returns with its content, owner and mode; files added since the backup stay
echo "Restoring files into $BKP_FILES_DIR..."

tar --extract --gzip --same-owner --same-permissions --numeric-owner \
  --file "$ARCHIVE" \
  --directory "$BKP_FILES_DIR"

echo "Done."
