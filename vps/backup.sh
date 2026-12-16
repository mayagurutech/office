#!/usr/bin/env bash
# Nightly Office OS database backup (runs as the postgres user from officeos-backup.timer).
# Keeps 30 days in /var/backups/officeos. If off-server backup is set up
# (setup-offsite-backup.sh), also uploads an encrypted copy to Google Drive and keeps 90 days there.
set -euo pipefail
dir=/var/backups/officeos
file="$dir/officeos-$(date +%Y%m%d-%H%M).dump"
pg_dump -p 5433 -d officeos --format=custom --file="$file.part"
mv "$file.part" "$file"
find "$dir" -name 'officeos-*.dump' -mtime +30 -delete

# ---- off-server copy (encrypted before it leaves this machine)
OFFSITE=/var/lib/postgresql/officeos-offsite
RCLONE=(rclone --config "$OFFSITE/rclone.conf")
REMOTE="gdrive:OfficeOS-backups"
if [ -s "$OFFSITE/rclone.conf" ] && [ -s "$OFFSITE/backup.pass" ]; then
  gnupg="$(mktemp -d)"; trap 'rm -rf "$gnupg"; rm -f "$file.gpg"' EXIT
  GNUPGHOME="$gnupg" gpg --batch --yes --quiet --pinentry-mode loopback \
    --symmetric --cipher-algo AES256 --passphrase-file "$OFFSITE/backup.pass" \
    --output "$file.gpg" "$file"
  "${RCLONE[@]}" copy "$file.gpg" "$REMOTE" --retries 5
  "${RCLONE[@]}" delete "$REMOTE" --min-age 90d --include 'officeos-*.dump.gpg'
  echo "Off-server copy uploaded: $(basename "$file").gpg"
fi
