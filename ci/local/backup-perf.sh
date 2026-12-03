#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Owner-authorised, isolated 35k-library validation; never uses or erases an existing simulator.
set -eu
set -o pipefail
source ${0:A:h:h}/server-process.sh
export PATH=/opt/homebrew/bin:$PATH
BASE=${HOMESPUN_AGENT_BASE:-$HOME/homespun-agent-run}
ROOT=${HOMESPUN_AGENT_SOURCE:-$BASE/fix-src}
DD=${HOMESPUN_AGENT_PERF_DD:-$BASE/dd-perf}
MEDIA=${1:?Pass the read-only 35000-photo synthetic media folder}
RESULT=$BASE/results/perf-$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$RESULT" "$DD"
cd "$ROOT/Apps/Homespun"
SIM=""; SERVER=""; OWNS_DATA=0
TRACEWATCH=""; PAGINGWATCH=""; SCROLLWATCH=""; AUTOPAGEWATCH=""; TRACE_READY=""
DATA=$BASE/servers/8899
record_host() {
    {
        date -u
        sysctl -n vm.loadavg
        top -l 1 -o cpu -n 12 -stats pid,command,cpu
        vm_stat
        xcrun simctl list devices booted
    } > "$RESULT/host-$1.txt" 2>&1
}
quiet_host() {
    local limit=${HOMESPUN_PERF_MAX_LOAD:-$(($(sysctl -n hw.ncpu) / 2))}
    local started=$SECONDS
    while true; do
        local -a loads
        loads=($(sysctl -n vm.loadavg | awk '{print $2, $3}'))
        if awk -v one="$loads[1]" -v five="$loads[2]" -v limit="$limit" \
           'BEGIN {exit !(one < limit && five < limit)}' \
           && xcrun simctl list devices booted --json | python3 -c '
import json,sys
devices=json.load(sys.stdin)["devices"]
sys.exit(any(d["state"]=="Booted" and d["udid"]!=sys.argv[1]
             for group in devices.values() for d in group))
' "$SIM"; then return; fi
        if (( SECONDS - started >= 1800 )); then
            print "PERF noisy host: load1=$loads[1], load5=$loads[2], limit=$limit; see host records" >> "$RESULT/budgets.log"
            exit 2
        fi
        sleep 10
    done
}
cleanup() {
    local code=$?
    trap - EXIT INT TERM HUP
    set +e
    [[ -n $TRACEWATCH ]] && kill "$TRACEWATCH" 2>/dev/null
    [[ -n $PAGINGWATCH ]] && kill "$PAGINGWATCH" 2>/dev/null
    [[ -n $SCROLLWATCH ]] && kill "$SCROLLWATCH" 2>/dev/null
    [[ -n $AUTOPAGEWATCH ]] && kill "$AUTOPAGEWATCH" 2>/dev/null
    for record in "$RESULT"/trace-*-pid.txt(N); do
        local pid=$(cat "$record")
        kill "$pid" 2>/dev/null
        for attempt in {1..30}; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null
            print "stopped unresponsive owned trace PID: $pid" >> "$RESULT/cleanup.log"
        fi
    done
    record_host after
    if [[ -n $SERVER ]]; then
        local -a children
        children=("${(@f)$(ps -ax -o pid= -o ppid= | awk -v parent="$SERVER" '$2 == parent {print $1}')}")
        printf '%s\n' "${children[@]}" > "$RESULT/server-child-pids.txt"
        stop_test_server "$SERVER"
        for pid in "${children[@]}"; do
            [[ -n $pid ]] && stop_test_server "$pid"
        done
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
quiet_host
TEMPLATE_FILE=$BASE/fix-perf-template.txt
if [[ ! -f $TEMPLATE_FILE ]]; then
    SIM=$(xcrun simctl create "HS Agent Perf Source" com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro \
        com.apple.CoreSimulator.SimRuntime.iOS-27-2)
    xcrun simctl boot "$SIM"
    xcrun simctl bootstatus "$SIM" -b > "$RESULT/source-boot.log" 2>&1
    printf '%s\0' "${PHOTOS[@]}" | xargs -0 -n 500 xcrun simctl addmedia "$SIM"
    xcrun simctl shutdown "$SIM"
    print "$SIM" > "$TEMPLATE_FILE"
    SIM=""
fi
TEMPLATE=$(cat "$TEMPLATE_FILE")
xcrun simctl list devices available --json | python3 -c '
import json,sys
devices=json.load(sys.stdin)["devices"]
assert any(d["udid"]==sys.argv[1] and d["name"]=="HS Agent Perf Source"
           for group in devices.values() for d in group), "Not this harness'\''s source simulator"
' "$TEMPLATE"
SIM=$(xcrun simctl clone "$TEMPLATE" "HS Agent Perf")
print "$SIM" > "$RESULT/simulator.txt"
xcrun simctl boot "$SIM"
xcrun simctl bootstatus "$SIM" -b > "$RESULT/boot.log" 2>&1
xcrun simctl privacy "$SIM" grant photos "$BUNDLE"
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
quiet_host
record_host before
trace_test() {
    local name=$1 test=$2 trigger=$3 seconds=$4
    while ! grep -q "$test.*started" "$RESULT/ui.log" 2>/dev/null; do
        [[ ! -f $RESULT/test-finished ]] || return 2
        sleep 0.5
    done
    while ! awk -v test="$test" -v trigger="$trigger" '
        $0 ~ test ".*started" { started=1 }
        started && index($0, trigger) { found=1 }
        END { exit !found }
    ' "$RESULT/ui.log" 2>/dev/null; do
        [[ ! -f $RESULT/test-finished ]] || return 2
        sleep 0.1
    done
    local pid=""
    for attempt in {1..300}; do
        pid=$(ps -ax -o pid= -o command= | awk -v device="$SIM" \
            'index($0, "/Devices/" device "/") && index($0, "/Homespun.app/Homespun") {print $1}')
        [[ $pid == <-> ]] && break
        [[ ! -f $RESULT/test-finished ]] || return 2
        sleep 0.1
    done
    [[ $pid == <-> ]] || return 2
    local notification="photos.homespun.perf.$SIM.$name" listener=""
    if [[ $name == backup && -n $TRACE_READY ]]; then
        /usr/bin/notifyutil -1 "$notification" > "$RESULT/trace-started-$name.log" 2>&1 & listener=$!
        print "$listener" > "$RESULT/trace-notify-$name-pid.txt"
        sleep 0.1
    fi
    local -a options
    options=()
    [[ -z ${HOMESPUN_PERF_TRACE_OPTIONS:-} ]] || options=(--recording-options "$HOMESPUN_PERF_TRACE_OPTIONS")
    xcrun xctrace record --template 'Time Profiler' --device "$SIM" --attach "$pid" --time-limit "${seconds}s" \
        "${options[@]}" \
        --notify-tracing-started "$notification" \
        --output "$RESULT/$name.trace" > "$RESULT/trace-$name.log" 2>&1 &
    local tracePID=$!
    print "$tracePID" > "$RESULT/trace-$name-pid.txt"
    if [[ -n $listener ]]; then
        local started=$SECONDS
        while kill -0 "$listener" 2>/dev/null; do
            if ! kill -0 "$tracePID" 2>/dev/null || [[ -f $RESULT/test-finished ]] || (( SECONDS - started >= 90 )); then
                kill "$listener" 2>/dev/null || true
                wait "$listener" 2>/dev/null || true
                rm -f "$RESULT/trace-notify-$name-pid.txt"
                return 2
            fi
            sleep 0.1
        done
        wait "$listener"
        rm "$RESULT/trace-notify-$name-pid.txt"
        touch "$TRACE_READY"
    fi
    wait "$tracePID"
    rm "$RESULT/trace-$name-pid.txt"
    xcrun xctrace export --input "$RESULT/$name.trace" \
        --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' \
        --output "$RESULT/$name-samples.xml" >> "$RESULT/trace-$name.log" 2>&1
}
if [[ ${HOMESPUN_PERF_TRACE:-0} == 1 ]]; then
    print "PERF diagnostic trace: excluded from A/B medians" >> "$RESULT/budgets.log"
    if [[ -z ${HOMESPUN_PERF_TEST:-} || ${HOMESPUN_PERF_TEST:-} == test11BackUp* ]]; then
        if grep -q 'func test11BackUpSixtyItemsWhileGridIsStill' "$ROOT/Apps/Homespun/HomespunUITests/PerformanceUITests.swift"; then
            TRACE_READY=$RESULT/trace-backup-ready
            trace_test backup 'test11BackUp.*ItemsWhileGridIsStill' 'PERF backup selection ready' 40 & TRACEWATCH=$!
        else
            trace_test backup 'test11BackUp.*ItemsWhileGridIsStill' 'Tap "select.start"' 60 & TRACEWATCH=$!
        fi
    fi
    if [[ -z ${HOMESPUN_PERF_TEST:-} || ${HOMESPUN_PERF_TEST:-} == test03OpenItemsAndPage ]]; then
        trace_test paging test03OpenItemsAndPage "Press Application 'com.apple.springboard'" 30 & PAGINGWATCH=$!
    fi
    if [[ -z ${HOMESPUN_PERF_TEST:-} || ${HOMESPUN_PERF_TEST:-} == test10AutoscrollTheLibrary ]]; then
        trace_test autoscroll test10AutoscrollTheLibrary 'Waiting 10.0s for "perf.monitor"' 40 & SCROLLWATCH=$!
    fi
    if [[ -z ${HOMESPUN_PERF_TEST:-} || ${HOMESPUN_PERF_TEST:-} == test13AutopageItems ]]; then
        trace_test autopage test13AutopageItems 'Waiting 10.0s for "perf.monitor"' 30 & AUTOPAGEWATCH=$!
    fi
fi
code=0
SELECTOR=HomespunUITests/PerformanceUITests
[[ -z ${HOMESPUN_PERF_TEST:-} ]] || SELECTOR+=/$HOMESPUN_PERF_TEST
TEST_RUNNER_HOMESPUN_SERVER=127.0.0.1:8899 TEST_RUNNER_HOMESPUN_PAIRING_CODE="$CODE" \
TEST_RUNNER_HOMESPUN_ISOLATED_LOCAL=1 TEST_RUNNER_HOMESPUN_DISCOVER_ONLY="" TEST_RUNNER_HOMESPUN_PERF=1 \
TEST_RUNNER_HOMESPUN_PERF_TRACE_READY_FILE="$TRACE_READY" \
    xcodebuild test-without-building -xctestrun "$SPECS[1]" -destination "id=$SIM" \
    "-only-testing:$SELECTOR" -parallel-testing-enabled NO \
    -resultBundlePath "$RESULT/Performance.xcresult" > "$RESULT/ui.log" 2>&1 || code=$?
touch "$RESULT/test-finished"
xcrun xcresulttool get test-results summary --path "$RESULT/Performance.xcresult" > "$RESULT/summary.json"
grep -E 'PERF |Test Case.*(passed|failed|skipped)' "$RESULT/ui.log" >> "$RESULT/budgets.log"
cat "$RESULT/launch.log" "$RESULT/budgets.log"
[[ -n $TRACEWATCH ]] && { wait "$TRACEWATCH" || true; TRACEWATCH=""; }
[[ -n $PAGINGWATCH ]] && { wait "$PAGINGWATCH" || true; PAGINGWATCH=""; }
[[ -n $SCROLLWATCH ]] && { wait "$SCROLLWATCH" || true; SCROLLWATCH=""; }
[[ -n $AUTOPAGEWATCH ]] && { wait "$AUTOPAGEWATCH" || true; AUTOPAGEWATCH=""; }
exit $code
