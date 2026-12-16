#!/usr/bin/env bash
# Nightly Office OS database backup (runs as the postgres user from officeos-backup.timer).
# Keeps 30 days in /var/backups/officeos. Copy these off the server too: see vps/README.md.
set -euo pipefail
dir=/var/backups/officeos
file="$dir/officeos-$(date +%Y%m%d-%H%M).dump"
pg_dump -p 5433 -d officeos --format=custom --file="$file.part"
mv "$file.part" "$file"
find "$dir" -name 'officeos-*.dump' -mtime +30 -delete
