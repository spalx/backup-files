### Sidecar service for backing up a directory

Archives `BKP_FILES_DIR` with tar and gzip on `BKP_CRON_SCHEDULE` and uploads it as
`<prefix>/<name>/<timestamp>.tar.gz`, or `.tar.gz.age` when `BKP_ENCRYPTION_RECIPIENT` is set. Backups in that
folder older than `BKP_RETENTION_DAYS` are deleted after each run. A run whose directory is missing or holds no
files fails and uploads nothing.

An archive or upload that fails is retried 5 times, waiting `BKP_RETRY_FIRST_WAIT` seconds (30 by default) before the
first retry and twice as long before each next one, about 15 minutes in all. A run that still fails exits non-zero.

The storage, encryption, schedule and retention settings have the same names and meaning as in
[spalx/backup-db](https://github.com/spalx/backup-db), so the two can share their values. The settings are in
`.env.example`.

- List backups: `docker exec <container> /app/list-backups.sh`
- Restore one into `BKP_FILES_DIR`: `docker exec -i <container> /app/restore.sh <file> < key.txt`. Every file in
  the backup comes back with its owner and permissions; files added since stay. Stop whatever writes to the
  directory first.

`test/e2e.sh` runs the image against a fake S3. `./publish.sh <version>` publishes `ghcr.io/spalx/files-backup`.
