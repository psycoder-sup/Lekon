#!/bin/bash
set -euo pipefail
# Builds the iPhone app for the simulator and captures every screen in light and dark mode, headless: the simulator is booted
# with simctl and Simulator.app is never opened. Screens come from debug-only launch arguments (Lekon/DebugLaunch.swift) and a
# demo database that is reseeded on each launch, so the real one is never touched.
#   iOS/scripts/screenshots.sh <simulator-udid> [output-dir]
# Set SIMCTL to another simctl binary when `xcrun simctl` cannot run (for example while Xcode's CoreSimulator update is pending).
cd "$(dirname "$0")/.."
UDID="${1:?Pass a simulator UDID; list them with: xcrun simctl list devices}"
OUT="${2:-build/screenshots}"
SIMCTL="${SIMCTL:-xcrun simctl}"
DERIVED="${DERIVED_DATA:-/tmp/lekon-ios-dd}"
mkdir -p "$OUT"
xcodebuild -project LekonPhone.xcodeproj -scheme LekonPhone -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO build -quiet
$SIMCTL boot "$UDID" 2>/dev/null || true
$SIMCTL bootstatus "$UDID" -b >/dev/null
# A fresh simulator covers the capture sheet with the keyboard's one-time swipe-typing tip.
$SIMCTL spawn "$UDID" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
$SIMCTL install "$UDID" "$DERIVED/Build/Products/Debug-iphonesimulator/Lekon.app"
$SIMCTL status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 --wifiBars 3 --cellularBars 4 2>/dev/null || true
for appearance in light dark; do
    $SIMCTL ui "$UDID" appearance "$appearance"
    for screen in today today-end inbox clarify lists waiting projects project task capture; do
        $SIMCTL terminate "$UDID" app.lekon.ios 2>/dev/null || true
        # "<screen>-end" opens <screen> scrolled to its last row.
        end=NO; [[ "$screen" == *-end ]] && end=YES
        $SIMCTL launch "$UDID" app.lekon.ios -LekonDemo YES -LekonScreen "${screen%-end}" -LekonScrollToEnd "$end" >/dev/null
        sleep 3
        $SIMCTL io "$UDID" screenshot "$OUT/$screen-$appearance.png" >/dev/null 2>&1
        printf 'Wrote %s\n' "$OUT/$screen-$appearance.png"
    done
done
$SIMCTL terminate "$UDID" app.lekon.ios 2>/dev/null || true
