#!/bin/sh
# Builds the Rust server for Linux x86_64 and installs or updates it on a VPS over SSH, then restarts it.
#   TRANSCRIBATOR_SERVER=root@host [TRANSCRIBATOR_SSH_KEY=~/.ssh/key] ./scripts/deploy-server.sh
# On Linux the binary is built here. On macOS it is built on TRANSCRIBATOR_BUILD_HOST (an SSH host with
# rustup, default `wsl`), from a copy of this checkout in ~/.cache/transcribator-src there.
# The first deploy needs /etc/transcribator/server.env (see server/server.env.example)
# and a Caddy site that proxies to 127.0.0.1:8796 (see server/README.md).
# The private part (private/rust, chatgpt-dictation) is compiled in when crates/core/src/private exists.
set -eu
host=${TRANSCRIBATOR_SERVER:?set TRANSCRIBATOR_SERVER=user@host}
server_ssh="ssh${TRANSCRIBATOR_SSH_KEY:+ -i $TRANSCRIBATOR_SSH_KEY}"
cd "$(dirname "$0")/.."
binary=target/release/transcribator-server

if [ "$(uname -s)" = Linux ]; then
    cargo build --release -p transcribator-server
else
    builder=${TRANSCRIBATOR_BUILD_HOST:-wsl}
    # -L copies the private symlinks' targets.
    rsync -aL --delete --exclude target --exclude .build --exclude build --exclude .git --exclude iOS --exclude .env \
        ./ "$builder:.cache/transcribator-src/"
    ssh "$builder" 'cd ~/.cache/transcribator-src && . ~/.cargo/env && cargo build --release -p transcribator-server'
    mkdir -p target/release
    scp -q "$builder:.cache/transcribator-src/$binary" "$binary"
fi
file "$binary" | grep -q 'ELF 64-bit.*x86-64' || { echo "$binary is not a Linux x86_64 binary" >&2; exit 1; }

COPYFILE_DISABLE=1 tar --no-xattrs -cf - "$binary" server/transcribator.service | $server_ssh "$host" 'set -e
dir=$(mktemp -d)
tar -C "$dir" -xf -
test -f /etc/transcribator/server.env || { echo "Create /etc/transcribator/server.env first." >&2; exit 1; }
install -D -m 755 "$dir/target/release/transcribator-server" /opt/transcribator/transcribator-server
install -m 644 "$dir/server/transcribator.service" /etc/systemd/system/transcribator.service
rm -rf "$dir"
systemctl daemon-reload
systemctl enable transcribator >/dev/null 2>&1
systemctl restart transcribator
sleep 1
systemctl is-active transcribator
curl -fsS http://127.0.0.1:8796/health && echo'
