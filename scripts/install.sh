#!/bin/zsh
# Builds Transcribator.app with the Rust CLI inside, installs it to ~/Applications, links the CLI to ~/.local/bin,
# and relaunches the app. Needs Rust (rustup) and Xcode.
set -euo pipefail

cd "${0:A:h}/.."
APP_NAME=Transcribator
BUNDLE_ID=com.levochkaa.Transcribator
INSTALL_DIR="$HOME/Applications"
BIN_DIR="$HOME/.local/bin"
# A stable signing identity keeps Microphone and Accessibility permissions across rebuilds. It comes from
# $SIGN_IDENTITY, then SIGN_IDENTITY= in .env, then the only "Apple Development" identity in the keychain.
if [[ -z "${SIGN_IDENTITY:-}" && -f .env ]]; then
    SIGN_IDENTITY="$(sed -n 's/^SIGN_IDENTITY=//p' .env | tail -1 | tr -d '"')"
fi
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    identities=("${(@f)$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p')}")
    (( ${#identities} == 1 )) && [[ -n "${identities[1]}" ]] && SIGN_IDENTITY="${identities[1]}"
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

# The CLI is Rust (crates/cli); the menu bar app calls it for every transcription, merge, live session and sync.
cargo build --release -p transcribator
swift build -c release --product TranscribatorBar
BUILD_DIR="$(swift build -c release --show-bin-path)"

APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BUILD_DIR/TranscribatorBar" "$APP/Contents/MacOS/$APP_NAME"
# The file system is case-insensitive, so the CLI cannot sit next to the app binary.
cp target/release/transcribator "$APP/Contents/Helpers/transcribator"
# Compiles the Icon Composer icon (made by scripts/make-icons.py) into Assets.car for macOS 26
# and AppIcon.icns for older systems.
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx \
    --minimum-deployment-target 15.0 --target-device mac --app-icon AppIcon \
    --output-partial-info-plist build/AppIcon-Info.plist >/dev/null
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key><string>Transcribator records your voice to transcribe it.</string>
</dict>
</plist>
EOF

if [[ "$SIGN_IDENTITY" == - ]]; then
    echo "No signing identity: set SIGN_IDENTITY in .env. Signing ad hoc; permissions will reset on every rebuild." >&2
elif ! security find-identity -v -p codesigning | grep -qF "$SIGN_IDENTITY"; then
    echo "Signing identity '$SIGN_IDENTITY' not found, signing ad hoc. Permissions will reset on every rebuild." >&2
    SIGN_IDENTITY=-
fi
codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID.cli" "$APP/Contents/Helpers/transcribator"
codesign --force --sign "$SIGN_IDENTITY" "$APP"

# First install: point the config at this checkout's .env.
CONFIG="$HOME/.config/transcribator/config.json"
if [[ ! -f "$CONFIG" ]]; then
    mkdir -p "${CONFIG:h}"
    printf '{\n  "envFile": "%s"\n}\n' "$PWD/.env" > "$CONFIG"
fi
[[ -f .env ]] || echo "Create $PWD/.env with OPENAI_API_KEY=... (see .env.example)." >&2

pkill -x "$APP_NAME" 2>/dev/null && sleep 0.5 || true
mkdir -p "$INSTALL_DIR" "$BIN_DIR"
rm -rf "$INSTALL_DIR/$APP_NAME.app"
cp -R "$APP" "$INSTALL_DIR/"
ln -sf "$INSTALL_DIR/$APP_NAME.app/Contents/Helpers/transcribator" "$BIN_DIR/transcribator"
open "$INSTALL_DIR/$APP_NAME.app"
echo "Installed $INSTALL_DIR/$APP_NAME.app and $BIN_DIR/transcribator"
