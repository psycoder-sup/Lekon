#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
SCRATCH_PATH="${SCRATCH_PATH:-/tmp/lekon-build}"
CONFIGURATION="${CONFIGURATION:-debug}"
APP_PATH="${APP_PATH:-$PWD/build/Lekon.app}"
if [ "$CONFIGURATION" != "debug" ] && [ -n "${LEKON_E2E_BRIDGE:-}" ] && [ "${LEKON_E2E_BRIDGE}" != "0" ]; then
    printf 'Refusing a %s build while LEKON_E2E_BRIDGE is enabled: it would link the e2e bridge. Unset it.\n' "$CONFIGURATION" >&2
    exit 1
fi
swift build --scratch-path "$SCRATCH_PATH" -c "$CONFIGURATION" --product LekonApp
swift build --scratch-path "$SCRATCH_PATH" -c "$CONFIGURATION" --product LekonMCP
BIN_PATH="$(swift build --scratch-path "$SCRATCH_PATH" -c "$CONFIGURATION" --show-bin-path)"
[ -d "$BIN_PATH/Lekon_LekonAgent.bundle" ] || { printf 'Lekon_LekonAgent.bundle is missing from the build output %s. The agent manifest would not load.\n' "$BIN_PATH" >&2; exit 1; }
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Helpers" "$APP_PATH/Contents/Resources" "$APP_PATH/Contents/Frameworks"
cp "$BIN_PATH/LekonApp" "$APP_PATH/Contents/MacOS/LekonApp.new"
mv -f "$APP_PATH/Contents/MacOS/LekonApp.new" "$APP_PATH/Contents/MacOS/LekonApp"
cp "$BIN_PATH/LekonMCP" "$APP_PATH/Contents/Helpers/LekonMCP.new"
mv -f "$APP_PATH/Contents/Helpers/LekonMCP.new" "$APP_PATH/Contents/Helpers/LekonMCP"
rm -rf "$APP_PATH/Contents/Resources/Lekon_LekonAgent.bundle"
# SwiftPM dependency resources sit beside executable products during development.
for resource in "$BIN_PATH"/*.bundle; do
    [ -d "$resource" ] || continue
    name="$(basename "$resource")"
    rm -rf "$APP_PATH/Contents/Resources/$name"
    cp -R "$resource" "$APP_PATH/Contents/Resources/$name"
done
cp Resources/AppIcon.icns "$APP_PATH/Contents/Resources/AppIcon.icns"
for library in "$BIN_PATH"/*.dylib; do
    [ -f "$library" ] || continue
    cp "$library" "$APP_PATH/Contents/Frameworks/"
done
# Sparkle is a binary framework; ditto keeps its symlinks.
for framework in "$BIN_PATH"/*.framework; do
    [ -d "$framework" ] || continue
    name="$(basename "$framework")"
    rm -rf "$APP_PATH/Contents/Frameworks/$name"
    ditto "$framework" "$APP_PATH/Contents/Frameworks/$name"
done
cat > "$APP_PATH/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>LekonApp</string>
<key>CFBundleIdentifier</key><string>app.lekon.mac.dev</string>
<key>CFBundleName</key><string>Lekon</string>
<key>CFBundleDisplayName</key><string>Lekon</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP_PATH/Contents/Helpers/LekonMCP"
codesign --force --deep --sign - "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
printf 'Built %s\nLaunch: open "%s"\n' "$APP_PATH" "$APP_PATH"
