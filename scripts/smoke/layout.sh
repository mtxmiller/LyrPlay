#!/bin/bash
# Material layout run (bd hpqx): drives the app on one simulator through cold
# launch, rotation, background/foreground, a web content process end and a
# landscape relaunch, and saves the debug LayoutProbe's measurements and a
# screenshot per step. Compare two runs with layout_compare.py.
#
#   scripts/smoke/layout.sh "iPhone 17" build/layout/baseline
#   scripts/smoke/layout.sh "iPad Air 11-inch (M3)" build/layout/baseline
#
# Results land in <out dir>/<simulator name>/ (results.json, probe.jsonl, *.png).
# Env: LYRPLAY_LMS_HOST (192.168.1.8)  LYRPLAY_LMS_PORT (9010)  LYRPLAY_SLIM_PORT (3490)
#      LYRPLAY_LAYOUT_DD (DerivedData folder; default: one per checkout)
# Do not run it while the smoke rig or the unit tests use the same simulator.
set -euo pipefail

SIM_NAME="${1:?simulator name}"
OUT_ROOT="${2:?output directory}"
LMS_HOST="${LYRPLAY_LMS_HOST:-192.168.1.8}"
LMS_PORT="${LYRPLAY_LMS_PORT:-9010}"
SLIM_PORT="${LYRPLAY_SLIM_PORT:-3490}"
BUNDLE_ID="elm.LMS-StreamTest"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# One build folder per checkout, and a time limit on every step (as run.sh).
DD="${LYRPLAY_LAYOUT_DD:-$(python3 "$ROOT/scripts/smoke/appinfo.py" dd layout)}"
# shellcheck source=limit.sh
. "$ROOT/scripts/smoke/limit.sh"
mkdir -p "$OUT_ROOT"
OUT="$(cd "$OUT_ROOT" && pwd)/$SIM_NAME"
rm -rf "$OUT"
mkdir -p "$OUT"

UDID=$(limit 60 xcrun simctl list -j devices available | SIM_NAME="$SIM_NAME" python3 -c "
import json, os, sys
data = json.load(sys.stdin)
matches = [(runtime, dev['udid']) for runtime, devs in data['devices'].items()
           for dev in devs if dev['name'] == os.environ['SIM_NAME']]
if not matches:
    sys.exit('no available simulator named ' + os.environ['SIM_NAME'])
print(max(matches)[1])
")
echo "== Material layout run: $SIM_NAME ($UDID) vs LMS $LMS_HOST:$LMS_PORT =="
DEST="platform=iOS Simulator,id=$UDID"

echo "-- building (app + UI tests)..."
if ! limit "${LYRPLAY_BUILD_TIMEOUT:-1800}" xcodebuild build-for-testing -workspace "$ROOT/LMS_StreamTest.xcworkspace" -scheme LMS_StreamTest \
    -configuration Debug -destination "$DEST" -derivedDataPath "$DD" \
    -only-testing:LMS_StreamTestUITests > "$OUT/build.log" 2>&1; then
  echo "-- BUILD FAILED ($OUT/build.log):"
  grep -m 8 "error:" "$OUT/build.log" || tail -15 "$OUT/build.log"
  exit 1
fi
APP="$DD/Build/Products/Debug-iphonesimulator/LMS_StreamTest.app"

# A simulator that has only just booted ignores interface rotation for a
# while (seen 2026-12-04: the device turned, the app did not).
WAS_BOOTED=$(xcrun simctl list devices booted | grep -c "$UDID" || true)
limit 300 xcrun simctl bootstatus "$UDID" -b >/dev/null
[ "$WAS_BOOTED" = "1" ] || sleep 45
limit 30 xcrun simctl ui "$UDID" appearance dark
limit 30 xcrun simctl status_bar "$UDID" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100

# Seed the app's own container so it starts on the TEST server (launch
# arguments cannot set the ports), then check before anything launches.
limit 180 xcrun simctl install "$UDID" "$APP"
limit 30 xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
PREFS="$(limit 30 xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)/Library/Preferences/$BUNDLE_ID"
seed() { limit 30 xcrun simctl spawn "$UDID" defaults write "$PREFS" "$@"; }
seed ServerHost -string "$LMS_HOST"
seed ServerWebPort -int "$LMS_PORT"
seed ServerSlimProtoPort -int "$SLIM_PORT"
seed PlayerName -string "LayoutTest"
seed IsConfigured -bool YES
GOT="$(limit 30 xcrun simctl spawn "$UDID" defaults read "$PREFS" ServerWebPort)/$(limit 30 xcrun simctl spawn "$UDID" defaults read "$PREFS" ServerSlimProtoPort)"
[ "$GOT" = "$LMS_PORT/$SLIM_PORT" ] || { echo "seeding failed: ports are $GOT"; exit 1; }

echo "-- running the layout test..."
set +e
TEST_RUNNER_LYRPLAY_LAYOUT_OUT="$OUT" \
TEST_RUNNER_LYRPLAY_SEEDED_SERVER="$LMS_HOST:$LMS_PORT/$SLIM_PORT" \
limit "${LYRPLAY_LAYOUT_TIMEOUT:-1800}" xcodebuild test-without-building -workspace "$ROOT/LMS_StreamTest.xcworkspace" -scheme LMS_StreamTest \
  -destination "$DEST" -derivedDataPath "$DD" -parallel-testing-enabled NO -collect-test-diagnostics never \
  -resultBundlePath "$OUT/result.xcresult" \
  -only-testing:LMS_StreamTestUITests/MaterialLayoutUITests > "$OUT/test.log" 2>&1
STATUS=$?
set -e
limit 30 xcrun simctl status_bar "$UDID" clear || true

if [ -f "$OUT/results.json" ]; then
  echo "-- $(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))['_order']))" "$OUT/results.json") steps recorded in $OUT"
else
  echo "-- no results.json (see $OUT/test.log)"
fi
if [ $STATUS -ne 0 ]; then
  echo "-- test reported failures:"
  grep -E "error:|XCTAssert" "$OUT/test.log" | sed 's/^.*error: //' | sort -u | head -20
fi
exit $STATUS
