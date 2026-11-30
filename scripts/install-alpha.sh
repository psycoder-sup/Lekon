#!/bin/bash
set -euo pipefail
# Resolve before cd so a relative INSTALL_DIR means the caller's directory, and the
# process pattern below matches the absolute executable path.
REQUESTED_DIR="${INSTALL_DIR:-/Applications}"
INSTALL_DIR="$(cd "$REQUESTED_DIR" 2>/dev/null && pwd -P)" || {
    printf 'Install directory does not exist: %s\n' "$REQUESTED_DIR" >&2
    exit 1
}
if [ -n "${LEKON_E2E_BRIDGE:-}" ] && [ "${LEKON_E2E_BRIDGE}" != "0" ]; then
    printf 'Refusing to install a release build while LEKON_E2E_BRIDGE is enabled: it would link the e2e bridge. Unset it.\n' >&2
    exit 1
fi
cd "$(dirname "$0")/.."
APP_NAME="(alpha) Lekon"
BUNDLE_ID="app.lekon.mac.alpha"
INSTALL_PATH="$INSTALL_DIR/$APP_NAME.app"
STAGE_PATH="$PWD/build/alpha/$APP_NAME.app"
EXECUTABLE="$INSTALL_PATH/Contents/MacOS/LekonApp"
# pgrep/pkill take an extended regex, so escape the parentheses and dots in the path.
EXECUTABLE_PATTERN="^$(printf '%s' "$EXECUTABLE" | sed 's/[][().*+?^$|\\]/\\&/g')"
# The database path is fixed, so the alpha app shares data with the development build.
rm -rf "$STAGE_PATH"
CONFIGURATION=release APP_PATH="$STAGE_PATH" ./scripts/build-app.sh
BUILD_NUMBER="$(date -u +%Y%m%d%H%M%S)"
SHORT_SHA="$(git rev-parse --short HEAD)"
PLIST="$STAGE_PATH/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
plutil -replace CFBundleName -string "$APP_NAME" "$PLIST"
plutil -replace CFBundleDisplayName -string "$APP_NAME" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$PLIST"
plutil -replace CFBundleShortVersionString -string "0.1.0-alpha+$SHORT_SHA" "$PLIST"
codesign --force --sign - "$STAGE_PATH/Contents/Helpers/LekonMCP"
codesign --force --deep --sign - "$STAGE_PATH"
codesign --verify --deep --strict --verbose=2 "$STAGE_PATH"
# Quit only the installed alpha app; other Lekon builds keep running.
if pgrep -f "$EXECUTABLE_PATTERN" >/dev/null; then
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        pgrep -f "$EXECUTABLE_PATTERN" >/dev/null || break
        sleep 0.5
    done
    if pgrep -f "$EXECUTABLE_PATTERN" >/dev/null; then
        pkill -f "$EXECUTABLE_PATTERN" || true
        sleep 1
    fi
fi
TEMP_PATH="$INSTALL_DIR/.$APP_NAME.app.installing.$$"
BACKUP_PATH="$INSTALL_DIR/.$APP_NAME.app.previous.$$"
REJECTED_PATH="$INSTALL_DIR/.$APP_NAME.app.rejected.$$"
# Until the new bundle verifies, a failure puts the previous install back. Cleanup
# is best effort; only the restore matters, and the original status is kept.
restore_previous() {
    local status=$?
    set +e
    rm -rf "$TEMP_PATH"
    if [ -e "$BACKUP_PATH" ]; then
        if [ -e "$INSTALL_PATH" ] && ! mv "$INSTALL_PATH" "$REJECTED_PATH"; then
            printf 'Could not restore; previous install is at %s\n' "$BACKUP_PATH" >&2
        elif ! mv "$BACKUP_PATH" "$INSTALL_PATH"; then
            printf 'Could not restore; previous install is at %s\n' "$BACKUP_PATH" >&2
        fi
        rm -rf "$REJECTED_PATH"
    fi
    exit "$status"
}
trap restore_previous EXIT
rm -rf "$TEMP_PATH" "$BACKUP_PATH"
ditto "$STAGE_PATH" "$TEMP_PATH"
if [ -e "$INSTALL_PATH" ]; then
    mv "$INSTALL_PATH" "$BACKUP_PATH"
fi
mv "$TEMP_PATH" "$INSTALL_PATH"
codesign --verify --deep --strict "$INSTALL_PATH"
trap - EXIT
rm -rf "$BACKUP_PATH"
if [ "${NO_LAUNCH:-0}" != "1" ]; then
    open "$INSTALL_PATH"
fi
printf 'Installed %s\nMCP helper: %s\n' "$INSTALL_PATH" "$INSTALL_PATH/Contents/Helpers/LekonMCP"
