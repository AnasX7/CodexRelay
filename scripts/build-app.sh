#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then echo 'Build the .app on macOS 14 or later.' >&2; exit 1; fi
swift build -c release "$@"
BIN="$(swift build -c release "$@" --show-bin-path)/CodexRelay"
APP="${RELAY_APP_PATH:-$PWD/dist/Codex Relay.app}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/CodexRelay"
cp Resources/CompiledIcon/{AppIcon.icns,Assets.car} "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodexRelay</string>
<key>CFBundleIdentifier</key><string>local.codexrelay.app</string>
<key>CFBundleName</key><string>Codex Relay</string>
<key>CFBundleDisplayName</key><string>Codex Relay</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>20</string>
<key>CFBundleShortVersionString</key><string>1.1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleVersion -string "${RELAY_BUILD_NUMBER:-20}" "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "${RELAY_VERSION:-1.1.0}" "$APP/Contents/Info.plist"
/usr/bin/codesign --force --sign "${RELAY_SIGNING_IDENTITY:--}" "$APP"
/usr/bin/codesign --verify --strict "$APP"
printf '\nBuilt: %s\n' "$APP"
printf 'Quit any old Codex Relay instance before copying the bundle to ~/Applications.\n'
