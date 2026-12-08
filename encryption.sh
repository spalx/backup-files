#!/usr/bin/env bash
# Sourced by entrypoint.sh, backup.sh and the restore scripts.
#
# BKP_ENCRYPTION_RECIPIENT  an age public key (age1...). When set, every archive is encrypted with it
#                           before upload. Only the private key can decrypt, so keep that off the host.
# BKP_ENCRYPTION_REQUIRED   1 or true: refuse to back up at all without a valid recipient.

encryption_required() {
  [[ "${BKP_ENCRYPTION_REQUIRED:-}" == "1" || "${BKP_ENCRYPTION_REQUIRED:-}" == "true" ]]
}

# Fails when encryption is required and there is no recipient, or when the recipient cannot encrypt.
check_encryption() {
  if encryption_required && [ -z "${BKP_ENCRYPTION_RECIPIENT:-}" ]; then
    echo "BKP_ENCRYPTION_REQUIRED is set but BKP_ENCRYPTION_RECIPIENT is empty; no backup will be taken" >&2
    return 1
  fi

  if [ -n "${BKP_ENCRYPTION_RECIPIENT:-}" ]; then
    local error
    if ! error=$(echo | age -r "$BKP_ENCRYPTION_RECIPIENT" 2>&1 >/dev/null); then
      echo "BKP_ENCRYPTION_RECIPIENT is not a usable age public key: $error" >&2
      return 1
    fi
  fi
}

# Reads the age private key from stdin, for restoring an encrypted backup. Prints it.
read_identity() {
  if [ -t 0 ]; then
    echo "This backup is encrypted. Pipe the age private key in on stdin: docker exec -i <container> /app/restore.sh <backup-file> < key.txt" >&2
    return 1
  fi

  local identity
  identity=$(cat)
  if [ -z "$identity" ]; then
    echo "This backup is encrypted, and no age private key was given on stdin" >&2
    return 1
  fi
  printf '%s\n' "$identity"
}
