#!/usr/bin/env bash
# Office OS — publish the page to the VPS. Run from your PC in Git Bash:   bash vps/deploy.sh
#
# Builds dist/index.html and copies it to /var/www/officeos on the "trader" server.
# Uses Windows' own ssh/scp so the key unlocked in the Windows SSH agent is used.
set -euo pipefail
cd "$(dirname "$0")/.."

HOST="${HOST:-trader}"
SSH=/c/Windows/System32/OpenSSH/ssh.exe
SCP=/c/Windows/System32/OpenSSH/scp.exe
[ -x "$SSH" ] || SSH=ssh
[ -x "$SCP" ] || SCP=scp

npm run build --silent
grep -q 'officeos-config.js' dist/index.html || { echo "Build is missing the VPS config line."; exit 1; }

"$SCP" -q dist/index.html "$HOST:/var/www/officeos/index.html.new"
"$SSH" "$HOST" 'mv /var/www/officeos/index.html.new /var/www/officeos/index.html'
echo "Published. Staff get it on their next page load."
