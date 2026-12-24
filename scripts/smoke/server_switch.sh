#!/bin/bash
# In-session server switch (bd 92bz.3): the app plays a saved copy from the
# test LMS through faultproxy.py, then its ports are changed in Settings to
# the LMS's own WITHOUT a relaunch (ServerSwitchUITests drives the Settings
# screens; server_switch.py plays music, reads the app log and checks the LMS).
# The same LMS at two addresses is two servers to the app ("host:slimport").
#
#   scripts/smoke/server_switch.sh [out dir]      (default build/server-switch)
#
# Needs faultproxy.py on the LMS host (see outage.py). Env: LYRPLAY_LMS_HOST
# (192.168.1.8)  LYRPLAY_LMS_PORT (9010)  LYRPLAY_SLIM_PORT (3490)
# LYRPLAY_APP_WEB_PORT (9011)  LYRPLAY_APP_SLIM_PORT (3491)  LYRPLAY_SIM_NAME (iPhone 17).
# Do not run it while the smoke rig or the unit tests use the same simulator.
set -euo pipefail

export LYRPLAY_LMS_HOST="${LYRPLAY_LMS_HOST:-192.168.1.8}"
export LYRPLAY_LMS_PORT="${LYRPLAY_LMS_PORT:-9010}"
export LYRPLAY_SLIM_PORT="${LYRPLAY_SLIM_PORT:-3490}"
export LYRPLAY_APP_WEB_PORT="${LYRPLAY_APP_WEB_PORT:-9011}"
export LYRPLAY_APP_SLIM_PORT="${LYRPLAY_APP_SLIM_PORT:-3491}"
export LYRPLAY_SIM_NAME="${LYRPLAY_SIM_NAME:-iPhone 17}"
export LYRPLAY_PLAYER_NAME="${LYRPLAY_PLAYER_NAME:-SmokeTest Player}"
BUNDLE_ID="elm.LMS-StreamTest"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DD="${LYRPLAY_LAYOUT_DD:-$HOME/Library/Developer/Xcode/DerivedData/LyrPlay-layout}"
OUT_ROOT="${1:-$ROOT/build/server-switch}"
rm -rf "$OUT_ROOT"; mkdir -p "$OUT_ROOT/steps"
OUT="$(cd "$OUT_ROOT" && pwd)"

UDID=$(xcrun simctl list -j devices available | python3 -c "
import json, os, sys
data = json.load(sys.stdin)
matches = [(runtime, dev['udid']) for runtime, devs in data['devices'].items()
           for dev in devs if dev['name'] == os.environ['LYRPLAY_SIM_NAME']]
if not matches:
    sys.exit('no available simulator named ' + os.environ['LYRPLAY_SIM_NAME'])
print(max(matches)[1])
")
DEST="platform=iOS Simulator,id=$UDID"
echo "== in-session server switch: $LYRPLAY_SIM_NAME, $LYRPLAY_LMS_HOST:$LYRPLAY_APP_SLIM_PORT -> :$LYRPLAY_SLIM_PORT =="

echo "-- building (app + UI tests)..."
if ! xcodebuild build-for-testing -workspace "$ROOT/LMS_StreamTest.xcworkspace" -scheme LMS_StreamTest \
    -configuration Debug -destination "$DEST" -derivedDataPath "$DD" \
    -only-testing:LMS_StreamTestUITests > "$OUT/build.log" 2>&1; then
  echo "-- BUILD FAILED ($OUT/build.log):"
  grep -m 8 "error:" "$OUT/build.log" || tail -15 "$OUT/build.log"
  exit 1
fi
APP="$DD/Build/Products/Debug-iphonesimulator/LMS_StreamTest.app"

xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl install "$UDID" "$APP"
xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
CONTAINER="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)"
PREFS="$CONTAINER/Library/Preferences/$BUNDLE_ID"
seed() { xcrun simctl spawn "$UDID" defaults write "$PREFS" "$@"; }
seed ServerHost -string "$LYRPLAY_LMS_HOST"
seed ServerWebPort -int "$LYRPLAY_APP_WEB_PORT"
seed ServerSlimProtoPort -int "$LYRPLAY_APP_SLIM_PORT"
seed PlayerName -string "$LYRPLAY_PLAYER_NAME"
seed IsBackupServerEnabled -bool NO
seed CurrentActiveServer -int 0
seed IsConfigured -bool YES
rm -rf "$CONTAINER/Library/Caches/Lifeboat"   # no copies from an earlier run

xcrun simctl spawn "$UDID" log stream --level debug --predicate 'subsystem == "com.lmsstream"' > "$OUT/app.log" 2>&1 &
LOG_PID=$!
trap 'kill $LOG_PID 2>/dev/null || true' EXIT

TEST_RUNNER_LYRPLAY_SWITCH_DIR="$OUT/steps" \
TEST_RUNNER_LYRPLAY_SWITCH_WEB_PORT="$LYRPLAY_LMS_PORT" \
TEST_RUNNER_LYRPLAY_SWITCH_SLIM_PORT="$LYRPLAY_SLIM_PORT" \
TEST_RUNNER_LYRPLAY_SWITCH_LAUNCH_ARGS="-Lifeboat 2" \
xcodebuild test-without-building -workspace "$ROOT/LMS_StreamTest.xcworkspace" -scheme LMS_StreamTest \
  -destination "$DEST" -derivedDataPath "$DD" -parallel-testing-enabled NO \
  -resultBundlePath "$OUT/result.xcresult" \
  -only-testing:LMS_StreamTestUITests/ServerSwitchUITests > "$OUT/test.log" 2>&1 &
TEST_PID=$!

set +e
python3 -u "$ROOT/scripts/smoke/server_switch.py" "$OUT"
STATUS=$?
touch "$OUT/steps/edit" "$OUT/steps/close" "$OUT/steps/finish"   # let the UI test end whatever happened
wait $TEST_PID
[ $? -eq 0 ] || { echo "-- UI test reported failures:"; grep -E "error:|XCTAssert" "$OUT/test.log" | sed 's/^.*error: //' | sort -u | head -10; STATUS=1; }
exit $STATUS
