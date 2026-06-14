#!/usr/bin/env bash
# Builds AirlockTestHarness and deploys it to:
#   1. First connected physical iOS device (iPhone/iPad via USB)
#   2. A booted simulator (if no physical device is connected)
#   3. The most recently used simulator, booted automatically (if none is running)
#
# Requires Xcode 15+ for physical device deployment (xcrun devicectl).
# For older Xcode, install ios-deploy via Homebrew as an alternative.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT="$SCRIPT_DIR/AirlockTestHarness.xcodeproj"
SCHEME="AirlockTestHarness"
BUNDLE_ID="com.maxisdigital.airlock.testharness"
DERIVED_DATA="$SCRIPT_DIR/.build"

find_physical_device_udid() {
    # devicectl filters by live connection state; xctrace lists all paired
    # devices regardless of availability and would pick up unavailable ones.
    xcrun devicectl list devices 2>/dev/null \
        | grep 'available' \
        | grep -v 'unavailable' \
        | grep -iE 'iPhone|iPad' \
        | grep -oiE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' \
        | head -1
}

find_booted_simulator_udid() {
    xcrun simctl list devices --json 2>/dev/null \
        | python3 -c "
import sys, json
for sims in json.load(sys.stdin).get('devices', {}).values():
    for s in sims:
        if s.get('state') == 'Booted':
            print(s['udid']); sys.exit(0)
"
}

find_recent_simulator_udid() {
    ls -td ~/Library/Developer/CoreSimulator/Devices/*/data 2>/dev/null \
        | head -1 \
        | sed 's|.*/Devices/\([^/]*\)/data|\1|'
}

select_target() {
    local udid
    udid=$(find_physical_device_udid)
    if [[ -n "$udid" ]]; then
        echo >&2 "Target: $udid (physical device)"
        echo "physical:$udid"; return
    fi

    udid=$(find_booted_simulator_udid)
    if [[ -n "$udid" ]]; then
        echo >&2 "Target: $udid (simulator, booted)"
        echo "simulator:$udid"; return
    fi

    udid=$(find_recent_simulator_udid)
    if [[ -z "$udid" ]]; then
        echo >&2 "Error: no simulators found — create one in Xcode first."
        exit 1
    fi
    echo >&2 "Booting simulator $udid..."
    xcrun simctl boot "$udid"
    open -a Simulator
    echo "simulator:$udid"
}

TARGET=$(select_target)
KIND="${TARGET%%:*}"
UDID="${TARGET##*:}"

if [[ "$KIND" == "physical" ]]; then
    DEST="platform=iOS,id=$UDID"
    PRODUCTS_SUBDIR="Debug-iphoneos"
else
    DEST="platform=iOS Simulator,id=$UDID"
    PRODUCTS_SUBDIR="Debug-iphonesimulator"
fi

# SYMROOT passed on the command line takes highest precedence and overrides
# any custom build location set in Xcode preferences.
SYMROOT="$SCRIPT_DIR/.build/sym"

echo "==> Building $SCHEME ($KIND)..."
if command -v xcpretty &>/dev/null; then
    xcodebuild build \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -configuration Debug \
        -destination "$DEST" \
        SYMROOT="$SYMROOT" \
        | xcpretty
else
    xcodebuild build \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -configuration Debug \
        -destination "$DEST" \
        SYMROOT="$SYMROOT"
fi

APP="$SYMROOT/$PRODUCTS_SUBDIR/${SCHEME}.app"
[[ -d "$APP" ]] || { echo >&2 "Error: app bundle not found at $APP"; exit 1; }

echo "==> Installing on $UDID..."
if [[ "$KIND" == "physical" ]]; then
    if ! xcrun devicectl device install app --device "$UDID" "$APP"; then
        echo >&2 "Error: xcrun devicectl failed. Requires Xcode 15+."
        echo >&2 "Alternative: brew install ios-deploy && ios-deploy --bundle '$APP'"
        exit 1
    fi
    echo "==> Launching $BUNDLE_ID..."
    xcrun devicectl device process launch --device "$UDID" "$BUNDLE_ID"
else
    xcrun simctl install "$UDID" "$APP"
    echo "==> Launching $BUNDLE_ID..."
    xcrun simctl launch "$UDID" "$BUNDLE_ID"
fi

echo "==> Done."
