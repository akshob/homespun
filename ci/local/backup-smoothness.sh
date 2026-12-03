#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Opt-in regression harness, not a CI lane. Usage: backup-smoothness.sh <synthetic JPG folder> [8890..8899]
set -eu
set -o pipefail
source ${0:A:h:h}/server-process.sh
export PATH=/opt/homebrew/bin:$PATH
BASE=${HOMESPUN_AGENT_BASE:-$HOME/homespun-agent-run}
cd "$BASE"
PHOTO_DIR=${1:?Pass a read-only folder of synthetic JPGs}
PORT=${2:-8890}
[[ $PORT == 889[0-9] ]] || { print -u2 "Only ports 8890–8899 are allowed."; exit 2; }
OUTAGE_SECONDS=${OUTAGE_SECONDS:-0}
[[ $OUTAGE_SECONDS == <-> ]] && (( OUTAGE_SECONDS == 0 || OUTAGE_SECONDS >= 30 && OUTAGE_SECONDS <= 120 )) \
    || { print -u2 "OUTAGE_SECONDS must be 0 (off) or 30–120."; exit 2; }
ROOT=${HOMESPUN_AGENT_SOURCE:-$BASE/src}
DD=${HOMESPUN_AGENT_DD:-$BASE/dd}
CLASS=${HOMESPUN_UI_CLASS:-BackupSmoothnessUITests}
SERVER_BIN=$ROOT/.build/release/homespun-server
SPECS=("$DD/Build/Products"/Homespun_*iphonesimulator*.xctestrun(N))
(( ${#SPECS} == 1 )) || { print -u2 "Build-for-testing must produce exactly one simulator .xctestrun."; exit 2; }
SPEC=$SPECS[1]
DATA=$BASE/servers/$PORT
RESULT=$BASE/results/$(date -u +%Y%m%dT%H%M%SZ)-$PORT
MEDIA=$BASE/media
[[ -d $ROOT/.git || -f $ROOT/.git ]] && [[ -x $SERVER_BIN ]] || exit 2
[[ ! -e $DATA ]] || { print -u2 "Refusing to overwrite existing test data: $DATA"; exit 2; }
if lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
    print -u2 "Test port $PORT is already in use."
    exit 2
fi
mkdir -p "$RESULT" "$MEDIA" "$DATA/originals"
SIM=""; SERVER=""; LOGPID=""; TESTPID=""; GENERATOR=""; TRACEWATCH=""
cleanup() {
    local exitCode=$?
    trap - EXIT INT TERM HUP
    set +e
    local -a children
    children=()
    if [[ -n $SERVER ]]; then
        children=("${(@f)$(ps -ax -o pid= -o ppid= | awk -v parent="$SERVER" '$2 == parent {print $1}')}")
        printf '%s\n' "${children[@]}" > "$RESULT/server-child-pids.txt"
    fi
    local tracePID=""
    [[ -f $RESULT/trace-pid.txt ]] && tracePID=$(cat "$RESULT/trace-pid.txt")
    for pid in "$TRACEWATCH" "$tracePID" "$TESTPID" "$LOGPID" "$GENERATOR"; do
        if [[ -n $pid ]]; then kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fi
    done
    [[ -n $SERVER ]] && stop_test_server "$SERVER"
    for pid in "${children[@]}"; do
        [[ -n $pid ]] && stop_test_server "$pid"
    done
    if [[ -n $SIM ]]; then
        xcrun simctl shutdown "$SIM" >> "$RESULT/cleanup.log" 2>&1
        xcrun simctl delete "$SIM" >> "$RESULT/cleanup.log" 2>&1
    fi
    rm -rf -- "$DATA"
    print -r -- "simulator=$SIM; server PID=$SERVER; data removed=$([[ ! -e $DATA ]] && echo yes)" \
        >> "$RESULT/cleanup.log"
    local health=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' https://127.0.0.1:8787/api/v1/health)
    print -r -- "real server: $health" | tee -a "$RESULT/cleanup.log"
    print -r -- "results: $RESULT"
    exit $exitCode
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

git -C "$ROOT" rev-parse HEAD > "$RESULT/commit.txt"
if [[ ${HOMESPUN_SEED_MODE:-smooth} == standard ]]; then
    PHOTOS=("$PHOTO_DIR"/*.(JPG|MOV|HEIC)(N))
    (( ${#PHOTOS} > 0 )) || { print -u2 "No standard synthetic seed media."; exit 2; }
    VIDEOS=()
else
PHOTOS=("$PHOTO_DIR"/*.JPG(N))
(( ${#PHOTOS} >= 70 )) || { print -u2 "Need at least 70 synthetic JPGs."; exit 2; }
PHOTOS=("${PHOTOS[@]:0:70}")
if [[ ${PHOTO_MODE:-fullsize} == fullsize ]]; then
    SOURCE_PHOTOS=("${PHOTOS[@]}")
    PHOTOS=()
    for source in "${SOURCE_PHOTOS[@]}"; do
        photo=$MEDIA/smooth-photo-3072-v1-${source:t}
        if [[ ! -s $photo ]]; then
            # Small grid-test fixtures would be intentionally held unchanged, not imported.
            # Enlarge only these synthetic FIXTURES; product media must never be upscaled.
            ffmpeg -hide_banner -loglevel error -nostdin -y -i "$source" \
                -vf 'scale=3072:2304:flags=neighbor' -frames:v 1 -q:v 2 -threads 2 \
                "$MEDIA/partial.jpg" >> "$RESULT/media.log" 2>&1 &
            GENERATOR=$!
            wait "$GENERATOR"; GENERATOR=""
            mv "$MEDIA/partial.jpg" "$photo"
        fi
        PHOTOS+=("$photo")
    done
fi
VIDEOS=()
VIDEO_SECONDS=${VIDEO_SECONDS:-10}
[[ $VIDEO_SECONDS == <-> ]] && (( VIDEO_SECONDS >= 10 && VIDEO_SECONDS <= 20 )) \
    || { print -u2 "VIDEO_SECONDS must be 10–20."; exit 2; }
for n in {1..30}; do
    video=$MEDIA/smooth-1080p${VIDEO_SECONDS}-v2-$(printf '%02d' $n).mp4
    if [[ ! -s $video ]]; then
        # Unique pixels and capture times: every original must have its own SHA-256 identity.
        ffmpeg -hide_banner -loglevel error -nostdin -y \
            -f lavfi -i 'testsrc2=size=1920x1080:rate=30' -f lavfi -i "sine=frequency=$((300+n*19)):sample_rate=48000" \
            -t "$VIDEO_SECONDS" -vf "hue=h=$((n*11))" -c:v libx264 -preset veryfast -crf 18 -threads 2 \
            -pix_fmt yuv420p -c:a aac -b:a 128k -movflags +faststart \
            -metadata creation_time="2020-01-02T12:00:$(printf '%02d' $n)Z" \
            "$MEDIA/partial.mp4" >> "$RESULT/media.log" 2>&1 &
        GENERATOR=$!
        wait "$GENERATOR"; GENERATOR=""
        mv "$MEDIA/partial.mp4" "$video"
    fi
    VIDEOS+=("$video")
done
fi
RECENT=${HOMESPUN_RECENT_COUNT:-0}
RECENT_SEED=${HOMESPUN_RECENT_SEED_COUNT:-0}
if (( RECENT > 0 )); then
    (( RECENT >= RECENT_SEED )) || exit 2
    for ((n=1; n<=RECENT-RECENT_SEED; n++)); do
        source=$BASE/media/smooth-photo-3072-v1-IMG_$(printf '%05d' $n).JPG
        [[ -s $source ]] || { print -u2 "Generate the smooth fixtures before recent media."; exit 2; }
        recent=$MEDIA/recent-$PORT-$n.JPG
        cp "$source" "$recent"
        exiftool -overwrite_original "-AllDates=$(date '+%Y:%m:%d %H:%M:%S')" "$recent" >/dev/null
        PHOTOS+=("$recent")
    done
fi
printf '%s\n' "${PHOTOS[@]}" "${VIDEOS[@]}" > "$RESULT/media-files.txt"
du -ch "${PHOTOS[@]}" "${VIDEOS[@]}" | tail -1 > "$RESULT/media-size.txt"

SIM=$(xcrun simctl create "HS Agent Perf Smooth $PORT" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro \
    com.apple.CoreSimulator.SimRuntime.iOS-27-2)
print -r -- "$SIM" > "$RESULT/simulator.txt"
xcrun simctl boot "$SIM"
xcrun simctl bootstatus "$SIM" -b > "$RESULT/boot.log" 2>&1
xcrun simctl privacy "$SIM" grant photos photos.homespun.app.dev
xcrun simctl addmedia "$SIM" "${PHOTOS[@]}" "${VIDEOS[@]}"

export HOMESPUN_DATA=$DATA HOMESPUN_ORIGINALS=$DATA/originals HOMESPUN_HOST=127.0.0.1 \
    HOMESPUN_PORT=$PORT HOMESPUN_NAME="Home Mac (test)" HOMESPUN_PUBLIC_URL=https://127.0.0.1:$PORT \
    HOMESPUN_VIDEO_WORKERS=${VIDEO_WORKERS:-2} HOMESPUN_PHOTO_WORKERS=1
"$SERVER_BIN" certificate > "$RESULT/certificate.txt"
PIN=$(sed -n 's/^curl: --pinnedpubkey //p' "$RESULT/certificate.txt")
[[ -n $PIN ]] || { print -u2 "No test-server TLS pin."; exit 2; }
"$SERVER_BIN" serve > "$RESULT/server.log" 2>&1 & SERVER=$!
print -r -- "$SERVER" > "$RESULT/server-pid.txt"
ready=0
for attempt in {1..60}; do
    kill -0 "$SERVER"
    if [[ $(curl -sk --pinnedpubkey "$PIN" --max-time 2 -o /dev/null -w '%{http_code}' \
        "https://127.0.0.1:$PORT/api/v1/health") == 200 ]]; then ready=1; break; fi
    sleep 0.5
done
(( ready )) || { print -u2 "Test server did not become ready."; exit 2; }
PAIR=$("$SERVER_BIN" pair --minutes 60)
CODE=$(print -r -- "$PAIR" | sed -n 's/^Pairing code: \([A-Z0-9-]*\).*/\1/p')
LINK=$(print -r -- "$PAIR" | grep -o 'homespun://pair[^ ]*' | head -1)
[[ -n $CODE && -n $LINK ]] || { print -u2 "No test-server pairing code/link."; exit 2; }

xcrun simctl spawn "$SIM" log stream --level debug --style compact \
    --predicate 'subsystem == "photos.homespun.app"' > "$RESULT/app-stream.log" 2>&1 & LOGPID=$!
cd "$ROOT/Apps/Homespun"
# Xcode's retry option is a bare flag, and this build rejects -test-iterations 1.
# Omitting BOTH repetition options means one execution, with no automatic retries.
TEST_RUNNER_HOMESPUN_ISOLATED_LOCAL=1 TEST_RUNNER_HOMESPUN_DISCOVER_ONLY="" \
TEST_RUNNER_HOMESPUN_SERVER="127.0.0.1:$PORT" TEST_RUNNER_HOMESPUN_PAIRING_CODE="$CODE" \
TEST_RUNNER_HOMESPUN_PAIR_LINK="$LINK" \
TEST_RUNNER_HOMESPUN_REMOVE=1 \
TEST_RUNNER_HOMESPUN_RECENT="$RECENT" \
TEST_RUNNER_HOMESPUN_SMOOTH_UPLOAD_PACING="${UPLOAD_PACING:-1048576,200}" \
TEST_RUNNER_HOMESPUN_SMOOTH_OUTAGE="$OUTAGE_SECONDS" \
    xcodebuild test-without-building -xctestrun "$SPEC" \
    -destination "id=$SIM" -resultBundlePath "$RESULT/BackupSmoothness.xcresult" \
    "-only-testing:HomespunUITests/$CLASS" \
    -parallel-testing-enabled NO -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 1100 -maximum-test-execution-time-allowance 1100 \
    > "$RESULT/xcodebuild.log" 2>&1 & TESTPID=$!
print -r -- "$TESTPID" > "$RESULT/test-pid.txt"
if [[ ${TRACE_QUEUE_ERRORS:-0} == 1 ]]; then
    # Optional read-only, one-shot debugger evidence. The exact app job belongs to this UDID,
    # not an app-name process search (which could attach to somebody else's simulator).
    (
        while kill -0 "$TESTPID" 2>/dev/null; do
            # Never attach during dyld/startup: XCTest needs the app's automation window.
            # This selection control is resolved only after pairing and the initial filter census.
            if ! grep -q 'Find the "compact.selected" Button' "$RESULT/xcodebuild.log"; then
                sleep 0.5
                continue
            fi
            appPID=$(xcrun simctl spawn "$SIM" launchctl list | awk \
                'index($3, "UIKitApplication:photos.homespun.app.dev[") == 1 && $1 ~ /^[0-9]+$/ {print $1}')
            if [[ $appPID == <-> ]]; then
                xcrun lldb --batch --attach-pid "$appPID" --source "$ROOT/ci/local/backup-smoothness.lldb" \
                    > "$RESULT/queue-error-backtrace.log" 2>&1 & tracePID=$!
                print -r -- "$tracePID" > "$RESULT/trace-pid.txt"
                wait "$tracePID"
                break
            fi
            sleep 0.5
        done
    ) > "$RESULT/trace-watch.log" 2>&1 & TRACEWATCH=$!
fi
if (( OUTAGE_SECONDS > 0 )); then
    started=0
    for attempt in {1..240}; do
        kill -0 "$TESTPID" 2>/dev/null || break
        if grep -q '^SMOOTH ' "$RESULT/xcodebuild.log"; then started=1; break; fi
        sleep 0.5
    done
    (( started )) || { print -u2 "Backup did not start before the outage deadline."; exit 2; }
    children=("${(@f)$(ps -ax -o pid= -o ppid= | awk -v parent="$SERVER" '$2 == parent {print $1}')}")
    oldServer=$SERVER
    stop_test_server "$SERVER"; SERVER=""
    for pid in "${children[@]}"; do if [[ -n $pid ]]; then stop_test_server "$pid"; fi; done
    print -r -- "stopped $(date -u +%s) pid=$oldServer" >> "$RESULT/outage.txt"
    sleep "$OUTAGE_SECONDS"
    "$SERVER_BIN" serve >> "$RESULT/server.log" 2>&1 & SERVER=$!
    print -r -- "$SERVER" > "$RESULT/server-pid.txt"
    ready=0
    for attempt in {1..60}; do
        kill -0 "$SERVER"
        if [[ $(curl -sk --pinnedpubkey "$PIN" --max-time 2 -o /dev/null -w '%{http_code}' \
            "https://127.0.0.1:$PORT/api/v1/health") == 200 ]]; then ready=1; break; fi
        sleep 0.5
    done
    (( ready )) || { print -u2 "Test server did not recover."; exit 2; }
    print -r -- "ready $(date -u +%s)" >> "$RESULT/outage.txt"
fi
exitCode=0
wait "$TESTPID" || exitCode=$?
TESTPID=""
xcrun simctl spawn "$SIM" log show --last 30m --info --debug --style compact \
    --predicate 'subsystem == "photos.homespun.app"' > "$RESULT/app.log" 2>&1 || true
xcrun xcresulttool get test-results tests --path "$RESULT/BackupSmoothness.xcresult" > "$RESULT/tests.json" || true
xcrun xcresulttool get test-results summary --path "$RESULT/BackupSmoothness.xcresult" > "$RESULT/summary.json" || true
xcrun xcresulttool export attachments --path "$RESULT/BackupSmoothness.xcresult" \
    --output-path "$RESULT/attachments" > "$RESULT/attachment-export.log" 2>&1 || true
if [[ -f $RESULT/attachments/manifest.json ]]; then
    python3 - "$RESULT" <<'PY'
import json
from pathlib import Path
import shutil
import sys

result = Path(sys.argv[1])
manifest = json.loads((result / "attachments/manifest.json").read_text())
for test in manifest:
    for attachment in test["attachments"]:
        if "backup-smoothness-timeline" in attachment.get("suggestedHumanReadableName", ""):
            shutil.copyfile(result / "attachments" / attachment["exportedFileName"], result / "timeline.txt")
PY
fi
grep -E 'SMOOTH |error:|Test Case.*(passed|failed|skipped)|TEST (SUCC|FAIL)' "$RESULT/xcodebuild.log" \
    > "$RESULT/timeline-and-failures.txt" || true
cat "$RESULT/timeline-and-failures.txt"
exit $exitCode
