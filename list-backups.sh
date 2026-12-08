#!/usr/bin/env bash
set -euo pipefail

FOLDER="s3://${BKP_S3_BUCKET}/${BKP_S3_PREFIX}/${BKP_NAME}/"

echo "[$(date)] Listing backups from $FOLDER"

aws s3 ls "$FOLDER" \
  --endpoint-url "$BKP_S3_ENDPOINT" \
  --human-readable \
  --summarize
