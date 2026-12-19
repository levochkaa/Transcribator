#!/usr/bin/env bash
# Builds the transcribator CLI on Linux (WSL included) and installs it to ~/.local/bin.
# Needs Rust (rustup), ffmpeg for formats the API rejects and for chatgpt-dictation's WebM upload, and Codex
# or Claude Code for the merge. The microphone (`record`, `live` without --file/--stdin) is macOS only.
set -euo pipefail
cd "$(dirname "$0")/.."
BIN_DIR="$HOME/.local/bin"
cargo build --release -p transcribator
mkdir -p "$BIN_DIR"
install -m 755 target/release/transcribator "$BIN_DIR/transcribator"

CONFIG="$HOME/.config/transcribator/config.json"
if [[ ! -f "$CONFIG" ]]; then
    mkdir -p "$(dirname "$CONFIG")"
    printf '{\n  "envFile": "%s"\n}\n' "$PWD/.env" > "$CONFIG"
fi
command -v ffmpeg >/dev/null || echo "ffmpeg is not installed: other formats and chatgpt-dictation will fail." >&2
echo "Installed $BIN_DIR/transcribator"
