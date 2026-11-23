#!/bin/sh
# Installs or updates the server on a VPS over SSH and restarts it.
#   TRANSCRIBATOR_SERVER=root@host ./scripts/deploy-server.sh
# The first deploy needs /etc/transcribator/server.env (see server/server.env.example)
# and a Caddy site that proxies to 127.0.0.1:8796 (see server/README.md).
set -eu
host=${TRANSCRIBATOR_SERVER:?set TRANSCRIBATOR_SERVER=user@host}
cd "$(dirname "$0")/../server"

# Also ships server/private/transcribers.mjs, the local models git ignores, when it exists.
files="transcribator-server.mjs transcribator.service"
[ -f private/transcribers.mjs ] && files="$files private/transcribers.mjs"
# -h follows server/private when it is a symlink.
COPYFILE_DISABLE=1 tar --no-xattrs -h -cf - $files | ssh "$host" 'set -e
dir=$(mktemp -d)
tar -C "$dir" -xf -
test -f /etc/transcribator/server.env || { echo "Create /etc/transcribator/server.env first." >&2; exit 1; }
install -D -m 644 "$dir/transcribator-server.mjs" /opt/transcribator/transcribator-server.mjs
install -m 644 "$dir/transcribator.service" /etc/systemd/system/transcribator.service
if [ -f "$dir/private/transcribers.mjs" ]; then install -D -m 644 "$dir/private/transcribers.mjs" /opt/transcribator/private/transcribers.mjs; fi
rm -rf "$dir"
systemctl daemon-reload
systemctl enable transcribator >/dev/null 2>&1
systemctl restart transcribator
sleep 1
systemctl is-active transcribator
curl -fsS http://127.0.0.1:8796/health && echo'
