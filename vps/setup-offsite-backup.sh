#!/usr/bin/env bash
# Office OS — set up encrypted off-server backups to Google Drive. Run once, from your PC:
#
#   ssh -t -L 53682:127.0.0.1:53682 trader "sudo bash ~/officeos-vps/setup-offsite-backup.sh"
#
# (-L lets the Google sign-in page in your PC's browser hand the access token straight to
#  this server.) Access is limited to files this server creates (Drive scope drive.file).
# Every backup is encrypted with AES-256 before upload, using a passphrase made here.
set -euo pipefail
say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "Run with sudo."
command -v rclone >/dev/null || apt-get install -y -q rclone
command -v gpg >/dev/null || apt-get install -y -q gnupg

HERE="$(cd "$(dirname "$0")" && pwd)"
OFFSITE=/var/lib/postgresql/officeos-offsite
install -d -m 700 -o postgres -g postgres "$OFFSITE"
as_pg() { sudo -u postgres -H "$@"; }

# Updated backup script (adds the upload step).
install -m 755 "$HERE/backup.sh" /opt/officeos/bin/backup.sh

say "Encryption passphrase"
if [ ! -s "$OFFSITE/backup.pass" ]; then
  as_pg sh -c "umask 077; openssl rand -base64 33 | tr -d '\n' > '$OFFSITE/backup.pass'"
  cat <<EOF

  ┌───────────────────────────────────────────────────────────────────────────┐
  │ SAVE THIS PASSPHRASE NOW (password manager, or printed in a safe place).  │
  │ Without it the Google Drive backups cannot be opened — including if this  │
  │ server is lost. It is shown only this once.                               │
  └───────────────────────────────────────────────────────────────────────────┘

      $(cat "$OFFSITE/backup.pass")

EOF
  read -rp "  Type SAVED once you have stored it: " ans
  [ "$ans" = "SAVED" ] || { rm -f "$OFFSITE/backup.pass"; die "Not saved. Nothing was changed; run again."; }
else
  echo "  Already set (kept from before)."
fi

say "Google Drive access"
if as_pg rclone --config "$OFFSITE/rclone.conf" listremotes 2>/dev/null | grep -qx 'gdrive:'; then
  echo "  Already connected."
else
  cat <<EOF
  A link will appear below. Open it in the browser on your PC, sign in with the Google
  account that should hold the backups, and allow access. Then come back here.
EOF
  as_pg rclone --config "$OFFSITE/rclone.conf" config create gdrive drive scope=drive.file
  chmod 600 "$OFFSITE/rclone.conf"
fi

say "Test upload (runs tonight's backup now)"
install -m 644 "$HERE/systemd/officeos-backup.service" /etc/systemd/system/officeos-backup.service
systemctl daemon-reload
systemctl start officeos-backup.service
journalctl -u officeos-backup.service -n 5 --no-pager -o cat
as_pg rclone --config "$OFFSITE/rclone.conf" lsl gdrive:OfficeOS-backups | tail -3

cat <<'EOF'

Done. Every night at 02:30 an encrypted copy goes to Google Drive, folder "OfficeOS-backups"
(kept 90 days). To restore one: download it, then
    gpg --decrypt officeos-YYYYMMDD-HHMM.dump.gpg > officeos.dump   (asks for the passphrase)
    pg_restore -d <database> officeos.dump
EOF
