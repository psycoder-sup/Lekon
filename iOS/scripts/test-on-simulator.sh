#!/bin/bash
set -euo pipefail
# Runs LekonCoreTests and LekonMobileTests on an iOS simulator, headless.
#   iOS/scripts/test-on-simulator.sh <simulator-udid>
# `xcodebuild test -scheme LekonPhone -destination 'platform=iOS Simulator,id=<udid>'` runs the same two bundles when Xcode can drive
# the simulator. This script builds them with build-for-testing and runs them with the simulator's xctest agent, which also works
# while Xcode's CoreSimulator update is pending; set SIMCTL to the simctl binary that can still boot your simulators.
cd "$(dirname "$0")/.."
UDID="${1:?Pass a simulator UDID; list them with: xcrun simctl list devices}"
SIMCTL="${SIMCTL:-xcrun simctl}"
DERIVED="${DERIVED_DATA:-/tmp/lekon-ios-dd}"
PLATFORM="$(xcode-select -p)/Platforms/iPhoneSimulator.platform/Developer"
xcodebuild -project LekonPhone.xcodeproj -scheme LekonPhone -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO build-for-testing -quiet
$SIMCTL boot "$UDID" 2>/dev/null || true
$SIMCTL bootstatus "$UDID" -b >/dev/null
status=0
for bundle in LekonCoreTests LekonMobileTests; do
    printf '== %s\n' "$bundle"
    log="$(mktemp)"
    SIMCTL_CHILD_DYLD_FRAMEWORK_PATH="$PLATFORM/Library/Frameworks" SIMCTL_CHILD_DYLD_LIBRARY_PATH="$PLATFORM/usr/lib" \
        $SIMCTL spawn "$UDID" "$PLATFORM/Library/Xcode/Agents/xctest" "$DERIVED/Build/Products/Debug-iphonesimulator/$bundle.xctest" >"$log" 2>&1 || status=1
    grep -E '✘|Test run with' "$log" || { cat "$log"; status=1; }
    grep -q 'Test run with .* passed' "$log" || status=1
    rm -f "$log"
done
exit $status
