#!/usr/bin/env bash
# Office OS — prove the Google Drive backups can be restored. Run with sudo:
#   sudo bash ~/officeos-vps/test-restore.sh
# Downloads the newest encrypted backup from Google Drive, decrypts it, restores it into a
# throw-away database "officeos_restore_test", and compares every table's row count with the
# live database. The live database is only read. The scratch database is removed at the end.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Run with sudo." >&2; exit 1; }
OFFSITE=/var/lib/postgresql/officeos-offsite
REMOTE="gdrive:OfficeOS-backups"
PORT=5433
SCRATCH=officeos_restore_test
pg() { sudo -u postgres -H "$@"; }
work="$(pg mktemp -d)"
cleanup() {
  pg psql -p $PORT -q -c "drop database if exists $SCRATCH" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

echo "==> Backups in Google Drive ($REMOTE):"
pg rclone --config "$OFFSITE/rclone.conf" lsl "$REMOTE" | sort -k2,3 | tail -5
latest="$(pg rclone --config "$OFFSITE/rclone.conf" lsf "$REMOTE" --include 'officeos-*.dump.gpg' | sort | tail -1)"
[ -n "$latest" ] || { echo "No backups found in Drive." >&2; exit 1; }

echo; echo "==> Downloading $latest from Google Drive"
pg rclone --config "$OFFSITE/rclone.conf" copy "$REMOTE/$latest" "$work/"

echo "==> Decrypting"
pg env GNUPGHOME="$work" gpg --batch --quiet --pinentry-mode loopback \
  --passphrase-file "$OFFSITE/backup.pass" --decrypt --output "$work/restore.dump" "$work/$latest"

echo "==> Restoring into scratch database $SCRATCH"
pg psql -p $PORT -q -c "drop database if exists $SCRATCH" -c "create database $SCRATCH"
pg pg_restore -p $PORT -d $SCRATCH --no-owner --exit-on-error "$work/restore.dump"

counts() {
  pg psql -p $PORT -d "$1" -At -F ' ' <<'SQL'
select t.relname, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', t.relname), false, true, '')))[1]::text::int
from pg_class t join pg_namespace n on n.oid = t.relnamespace
where n.nspname = 'public' and t.relkind = 'r' order by 1;
SQL
}
echo; echo "==> Row counts: restored backup vs live database"
printf '  %-30s %10s %10s\n' TABLE BACKUP LIVE
LC_ALL=C join -a1 -a2 -e MISSING -o 0,1.2,2.2 <(counts $SCRATCH) <(counts officeos) | while read -r t b l; do
  mark=""; [ "$b" = "$l" ] || mark="   <- differs (changed since $latest)"
  printf '  %-30s %10s %10s%s\n' "$t" "$b" "$l" "$mark"
done
tables=$(counts $SCRATCH | wc -l)
echo; echo "RESTORE OK: $latest decrypted and restored ($tables tables). Scratch database removed."
