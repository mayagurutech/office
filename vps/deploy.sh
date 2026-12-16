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

[ -f dist/assets/app.css ] || { echo "Build is missing dist/assets."; exit 1; }

# Upload next to the live files, then swap assets and page in one quick step.
"$SSH" "$HOST" 'rm -rf /var/www/officeos/assets.new /var/www/officeos/index.html.new'
"$SCP" -q -r dist/assets "$HOST:/var/www/officeos/assets.new"
"$SCP" -q dist/index.html "$HOST:/var/www/officeos/index.html.new"
"$SSH" "$HOST" 'cd /var/www/officeos && rm -rf assets.old && { [ -d assets ] && mv assets assets.old || true; } && mv assets.new assets && mv index.html.new index.html && rm -rf assets.old'
echo "Published. Staff get it on their next page load."
