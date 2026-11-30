#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Owner-authorised, isolated 35k-library validation; never uses or erases an existing simulator.
set -eu
set -o pipefail
export PATH=/opt/homebrew/bin:$PATH
BASE=${HOMESPUN_AGENT_BASE:-$HOME/homespun-agent-run}
ROOT=${HOMESPUN_AGENT_SOURCE:-$BASE/fix-src}
DD=${HOMESPUN_AGENT_PERF_DD:-$BASE/dd-perf}
MEDIA=${1:?Pass the read-only 35000-photo synthetic media folder}
RESULT=$BASE/results/perf-$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$RESULT" "$DD"
cd "$ROOT/Apps/Homespun"
SIM=""; SERVER=""; OWNS_DATA=0
DATA=$BASE/servers/8899
cleanup() {
    local code=$?
    trap - EXIT INT TERM HUP
    set +e
    if [[ -n $SERVER ]]; then
        local -a children
        children=("${(@f)$(ps -ax -o pid= -o ppid= | awk -v parent="$SERVER" '$2 == parent {print $1}')}")
        printf '%s\n' "${children[@]}" > "$RESULT/server-child-pids.txt"
        for pid in "$SERVER" "${children[@]}"; do
            [[ -n $pid ]] && kill "$pid" 2>/dev/null
        done
        wait "$SERVER" 2>/dev/null
    fi
    if [[ -n $SIM ]]; then
        xcrun simctl shutdown "$SIM" >> "$RESULT/cleanup.log" 2>&1
        xcrun simctl delete "$SIM" >> "$RESULT/cleanup.log" 2>&1
    fi
    print "owned simulator removed: $SIM" >> "$RESULT/cleanup.log"
    (( OWNS_DATA )) && rm -rf "$DATA"
    curl -sk --max-time 10 -o /dev/null -w 'real server: %{http_code}\n' \
        https://127.0.0.1:8787/api/v1/health | tee -a "$RESULT/cleanup.log"
    print "results: $RESULT"
    exit $code
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
git -C "$ROOT" rev-parse HEAD > "$RESULT/commit.txt"
xcodegen generate --quiet
xcodebuild build-for-testing -quiet -project Homespun.xcodeproj -scheme HomespunPerf \
    -configuration Profile -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DD" \
    > "$RESULT/build.log" 2>&1
SPECS=("$DD/Build/Products"/HomespunPerf_*iphonesimulator*.xctestrun(N))
(( ${#SPECS} == 1 )) || exit 2
APP=$DD/Build/Products/Profile-iphonesimulator/Homespun.app
BUNDLE=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")
[[ $BUNDLE == photos.homespun.app || $BUNDLE == photos.homespun.app.dev ]] || exit 2
PHOTOS=("$MEDIA"/*.JPG(N))
(( ${#PHOTOS} == 35000 )) || { print -u2 "Expected exactly 35000 synthetic photos."; exit 2; }
SIM=$(xcrun simctl create "HS Agent Perf" com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro \
    com.apple.CoreSimulator.SimRuntime.iOS-27-2)
print "$SIM" > "$RESULT/simulator.txt"
xcrun simctl boot "$SIM"
xcrun simctl bootstatus "$SIM" -b > "$RESULT/boot.log" 2>&1
xcrun simctl privacy "$SIM" grant photos "$BUNDLE"
printf '%s\0' "${PHOTOS[@]}" | xargs -0 -n 500 xcrun simctl addmedia "$SIM"
xcrun simctl install "$SIM" "$APP"
sleep 90
values=()
for n in 1 2 3 4 5; do
    xcrun simctl terminate "$SIM" "$BUNDLE" 2>/dev/null || true
    sleep 2
    container=$(xcrun simctl get_app_container "$SIM" "$BUNDLE" data)
    rm -f "$container/Documents/perf-monitor.txt"
    SIMCTL_CHILD_HOMESPUN_DISCOVER_ONLY="" xcrun simctl launch "$SIM" "$BUNDLE" \
        -onboardingComplete YES -hideTips YES -session.foreground NO -perfMonitor YES >/dev/null
    sleep 10
    tr ';' '\n' < "$container/Documents/perf-monitor.txt" > "$RESULT/launch-$n.txt"
    value=$(sed -n 's/^launchFromMain=//p' "$RESULT/launch-$n.txt")
    [[ -n $value ]] || exit 2
    print "launch $n: $value ms" | tee -a "$RESULT/launch.log"
    values+=("$value")
done
median=$(printf '%s\n' "${values[@]}" | sort -n | sed -n '3p')
print "launch median: $median ms; budget: 1200 ms" | tee -a "$RESULT/launch.log"
(( ${median%.*} < 1200 )) || exit 1
xcrun simctl terminate "$SIM" "$BUNDLE" 2>/dev/null || true
[[ ! -e $DATA ]] && ! lsof -nP -iTCP:8899 -sTCP:LISTEN >/dev/null 2>&1 || exit 2
mkdir -p "$DATA/originals"
OWNS_DATA=1
export HOMESPUN_DATA=$DATA HOMESPUN_ORIGINALS=$DATA/originals HOMESPUN_HOST=127.0.0.1 \
    HOMESPUN_PORT=8899 HOMESPUN_NAME="Home Mac (test)" HOMESPUN_PUBLIC_URL=https://127.0.0.1:8899
SERVER_BIN=$ROOT/.build/release/homespun-server
"$SERVER_BIN" certificate > "$RESULT/certificate.txt"
PIN=$(sed -n 's/^curl: --pinnedpubkey //p' "$RESULT/certificate.txt")
[[ -n $PIN ]] || exit 2
"$SERVER_BIN" serve > "$RESULT/server.log" 2>&1 & SERVER=$!
print "$SERVER" > "$RESULT/server-pid.txt"
ready=0
for n in {1..60}; do
    if [[ $(curl -sk --pinnedpubkey "$PIN" --max-time 2 -o /dev/null -w '%{http_code}' \
        https://127.0.0.1:8899/api/v1/health) == 200 ]]; then ready=1; break; fi
    sleep 0.5
done
(( ready )) || exit 2
CODE=$("$SERVER_BIN" pair --minutes 60 | sed -n 's/^Pairing code: \([A-Z0-9-]*\).*/\1/p')
[[ -n $CODE ]] || exit 2
code=0
TEST_RUNNER_HOMESPUN_SERVER=127.0.0.1:8899 TEST_RUNNER_HOMESPUN_PAIRING_CODE="$CODE" \
TEST_RUNNER_HOMESPUN_ISOLATED_LOCAL=1 TEST_RUNNER_HOMESPUN_DISCOVER_ONLY="" TEST_RUNNER_HOMESPUN_PERF=1 \
    xcodebuild test-without-building -xctestrun "$SPECS[1]" -destination "id=$SIM" \
    -only-testing:HomespunUITests/PerformanceUITests -parallel-testing-enabled NO \
    -resultBundlePath "$RESULT/Performance.xcresult" > "$RESULT/ui.log" 2>&1 || code=$?
xcrun xcresulttool get test-results summary --path "$RESULT/Performance.xcresult" > "$RESULT/summary.json"
grep -E 'PERF |Test Case.*(passed|failed|skipped)' "$RESULT/ui.log" > "$RESULT/budgets.log"
cat "$RESULT/launch.log" "$RESULT/budgets.log"
exit $code
