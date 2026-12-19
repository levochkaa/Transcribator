#!/usr/bin/env bash
# Builds the transcribator CLI on Linux (WSL included) and installs it to ~/.local/bin.
# Needs a Swift toolchain (swiftly), ffmpeg for formats the API rejects and for chatgpt-dictation's
# WebM upload, and Codex or Claude Code for the merge. `record` and `live` stay macOS only.
set -euo pipefail
cd "$(dirname "$0")/.."
BIN_DIR="$HOME/.local/bin"

# The Swift runtime is linked statically, so the binary keeps working after a toolchain update.
# It still needs libcurl.so to link; without libcurl4-openssl-dev a symlink to the runtime library does.
LIBS=.build-linux/libs
mkdir -p "$LIBS"
if ! ldconfig -p | grep -q 'libcurl\.so '; then
    ln -sf "$(ldconfig -p | sed -n 's/.*libcurl\.so\.4 .*=> //p' | head -1)" "$LIBS/libcurl.so"
fi
# -Onone: with optimization, Swift 6.4.4 on Linux crashes when a task group hands back its
# results (a release build segfaulted in TaskGroup offer; debug and TSan builds ran clean).
swift build -c release --product transcribator --build-path .build-linux \
    -Xswiftc -Onone --static-swift-stdlib -Xlinker -L"$PWD/$LIBS"
mkdir -p "$BIN_DIR"
install -m 755 .build-linux/release/transcribator "$BIN_DIR/transcribator"

CONFIG="$HOME/.config/transcribator/config.json"
if [[ ! -f "$CONFIG" ]]; then
    mkdir -p "$(dirname "$CONFIG")"
    printf '{\n  "envFile": "%s"\n}\n' "$PWD/.env" > "$CONFIG"
fi
command -v ffmpeg >/dev/null || echo "ffmpeg is not installed: other formats and chatgpt-dictation will fail." >&2
echo "Installed $BIN_DIR/transcribator"
