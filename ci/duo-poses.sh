#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

pose_active() {
    [[ ! -f ${DUOCTL_CANCEL_FILE:-/dev/null} ]] || return 1
    [[ -z ${DUOCTL_DEADLINE:-} ]] || (( $(date +%s) < DUOCTL_DEADLINE ))
}

pose_call() {
    pose_active || return 1
    timed "pose.$1" "$DUOCTL" --quiet -d "$SIM" "$@"
}

pose_pause() { pose_active && sleep "$1" && pose_active; }

turn() {
    local attempt code
    for attempt in 1 2 3 4; do
        pose_active || return 1
        if pose_call rotate "$1"; then return 0; else code=$?; fi
        (( code != 2 )) || return 2
        if (( attempt < 4 )); then
            stamp duo.rotate-retry
            timed pose.rotate-wait pose_pause 3 || return 1
        fi
    done
    return 1
}

apply_duo_pose() {
    local action=$1 name command x1="" y1="" x2="" y2=""
    case "$action" in
        shot\ *)
            name=${action#shot }
            case "$name" in
                ""|*/*|*\\*) echo "Invalid pose screenshot name" >&2; return 1;;
            esac
            pose_call screenshot "$SHOTS/$name.png";;
        landscape) pose_call hinge 180 && turn landscape;;
        portrait) pose_call hinge 180 && turn portrait;;
        laptop) pose_call hinge 180 && turn portrait && pose_call hinge 100;;
        folded) pose_call hinge 0 && timed pose.fold-wait pose_pause 2 && turn portrait;;
        swipe\ *)
            read -r command x1 y1 x2 y2 <<< "$action"
            pose_call swipe "$x1" "$y1" "$x2" "$y2";;
        *) echo "Unknown pose request: $action" >&2; return 1;;
    esac
}

initial_duo_pose() {
    local DUOCTL_DEADLINE=$(( $(date +%s) + 120 ))
    export DUOCTL_DEADLINE
    timed simulator.pose "$DUOCTL" --quiet -d "$SIM" "$POSE" \
      && timed simulator.pose-check "$DUOCTL" -d "$SIM" state --require-open
}

reboot_duo_simulator() {
    local code=0
    stamp duo.reboot
    stamp simulator.reboot.start
    xcrun simctl shutdown "$SIM"
    xcrun simctl boot "$SIM" && xcrun simctl bootstatus "$SIM" -b >/dev/null || code=$?
    stamp simulator.reboot.end
    return "$code"
}

prepare_duo_simulator() {
    local rebooted=${DUO_REBOOTED:-0}
    if ! timed simulator.duo-warm "$DUOCTL" -d "$SIM" state \
       && ! timed simulator.duo-warm "$DUOCTL" -d "$SIM" state; then
        (( rebooted == 0 )) && reboot_duo_simulator || return 1
        rebooted=1
        timed simulator.duo-warm "$DUOCTL" -d "$SIM" state || return 1
    fi
    [[ -n ${POSE:-} ]] || return 0
    initial_duo_pose && return 0
    stamp duo.open-retry
    initial_duo_pose && return 0
    (( rebooted == 0 )) || return 1
    # Only called during setup: rebooting during an in-test pose kills the app.
    reboot_duo_simulator && initial_duo_pose
}

discard_duo_cancellations() {
    local cancel token queued=""
    [[ -z ${ZSH_VERSION:-} ]] || setopt local_options nonomatch
    [[ ! -f "$POSEFILE.inflight" ]] || return 0
    [[ ! -f "$POSEFILE" ]] || read -r queued < "$POSEFILE"
    for cancel in "$POSEFILE".*.cancel; do
        [[ -f "$cancel" ]] || continue
        token=${cancel#"$POSEFILE."}
        token=${token%.cancel}
        [[ "$queued" != "$token" ]] || continue
        stamp duo.cancelled
        rm -f "$cancel" "$POSEFILE.$token.result"
    done
}

take_duo_recovery() {
    local kind=$1 limit=$2 count=0 counter="$POSEFILE.$1-count"
    [[ ! -f "$counter" ]] || read -r count < "$counter"
    (( count < limit )) || return 1
    printf '%s\n' "$(( count + 1 ))" > "$counter"
    stamp "duo.$kind"
}

reseat_duo_pose() {
    local action=$1 target=180
    [[ "$action" != folded ]] || target=0
    pose_call reseat "$target" && apply_duo_pose "$action"
}

diagnose_duo_stuck() {
    [[ ! -f "$POSEFILE.diagnosed" ]] || return 0
    touch "$POSEFILE.diagnosed"
    stamp duo.diagnostics
    python3 "$ROOT/ci/duo-recovery.py" diagnose "$SIM" "$RESULTS/$NAME-stuck" "$DUOCTL"
}

rerun_duo_stuck_tests() {
    [[ -f "$POSEFILE.stuck" && ! -f "$POSEFILE.midrun-reboot" ]] || return 1
    local selection tests other
    selection=$(python3 "$ROOT/ci/duo-recovery.py" select "$RESULT") || return 1
    printf '%s\n' "$selection" > "$RESULTS/$NAME-duo-recovery.json"
    tests=$(printf '%s' "$selection" | python3 -c 'import json,sys; print(",".join(json.load(sys.stdin)["tests"]))') || return 1
    other=$(printf '%s' "$selection" | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["other_failures"]))') || return 1
    [[ -n "$tests" ]] || return 1
    local attempt
    for attempt in {1..180}; do
        [[ -f "$POSEFILE.inflight" ]] || break
        sleep 1
    done
    [[ ! -f "$POSEFILE.inflight" ]] || return 1
    touch "$POSEFILE.midrun-reboot"
    stamp duo.midrun-reboot
    reboot_duo_simulator || return 1
    rm -f "$POSEFILE.stuck" "$POSEFILE.hinge-unknown"
    local DUO_REBOOTED=1
    prepare_duo_simulator || return 1
    local ONLY=$tests RESULT="$RESULTS/$NAME-rerun.xcresult" LOG="$RESULTS/$NAME-rerun.log"
    stamp duo.rerun
    run_tests || return 1
    require_test_environment "$LOG" || return 1
    require_selected_tests_ran "$LOG" "$ONLY" /dev/null || return 1
    (( other == 0 ))
}

process_duo_pose_request() {
    local claimed="$POSEFILE.inflight" request token action reply outcome newline attempted=0 code
    [[ -f "$POSEFILE" ]] || return 0
    [[ ! -e "$claimed" ]] || { echo "An earlier pose request is still claimed" >&2; return 1; }
    mv "$POSEFILE" "$claimed" || return 1
    request=$(cat "$claimed") || return 1
    newline='
'
    token=${request%%"$newline"*}
    action=${request#*"$newline"}
    if [[ "$action" == "$request" ]] || ! printf '%s\n' "$token" |
        grep -Eq '^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'; then
        echo "Malformed pose request" >&2
        rm -f "$claimed"
        return 1
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) request $token: $action"
    local DUOCTL_DEADLINE=$(( $(date +%s) + ${DUO_POSE_TIMEOUT:-120} ))
    local DUOCTL_CANCEL_FILE="$POSEFILE.$token.cancel"
    local DUOCTL_UNKNOWN_FILE="$POSEFILE.hinge-unknown"
    export DUOCTL_DEADLINE DUOCTL_CANCEL_FILE DUOCTL_UNKNOWN_FILE
    stamp pose.request.start
    if ! pose_active; then
        outcome=failed
    elif [[ -f "$POSEFILE.stuck" && "$action" != recover\ * ]]; then
        stamp duo.stuck-fast
        outcome=stuck
    else case "$action" in
        recover\ *)
            action=${action#recover }
            if take_duo_recovery recover 2; then
                attempted=1
                if reseat_duo_pose "$action"; then
                    rm -f "$POSEFILE.stuck"
                    outcome=ok
                else
                    touch "$POSEFILE.stuck"
                    outcome=stuck
                fi
            else
                touch "$POSEFILE.stuck"
                outcome=stuck
            fi;;
        landscape|portrait|laptop|folded)
            attempted=1
            if apply_duo_pose "$action"; then
                outcome=ok
            else
                code=$?
                outcome=failed
                if (( code == 2 )) || [[ -f "$DUOCTL_UNKNOWN_FILE" ]]; then
                    outcome=stuck
                    if pose_active && take_duo_recovery reseat 4; then
                        DUOCTL_DEADLINE=$(( $(date +%s) + 150 ))
                        if reseat_duo_pose "$action"; then
                            outcome=ok
                        else
                            code=$?
                            if (( code != 2 )) && [[ ! -f "$DUOCTL_UNKNOWN_FILE" ]]; then outcome=failed; fi
                        fi
                    fi
                fi
            fi;;
        *) attempted=1; if pose_active && apply_duo_pose "$action"; then outcome=ok; else outcome=failed; fi;;
    esac
    fi
    if (( attempted )) && [[ -f "$DUOCTL_UNKNOWN_FILE" ]]; then
        # A killed sweep must leave a known closed hinge, even after the caller cancelled.
        local DUOCTL_CANCEL_FILE="" DUOCTL_DEADLINE=$(( $(date +%s) + 90 ))
        export DUOCTL_CANCEL_FILE DUOCTL_DEADLINE
        stamp duo.sweep-finish
        if pose_call reseat 0; then
            stamp duo.sweep-finished
        else
            touch "$POSEFILE.stuck"
            outcome=stuck
        fi
        DUOCTL_CANCEL_FILE="$POSEFILE.$token.cancel"
    fi
    if [[ -f $DUOCTL_CANCEL_FILE ]]; then
        outcome=cancelled
        stamp duo.cancelled
    elif ! pose_active; then
        [[ "$outcome" == stuck ]] || outcome=failed
        stamp duo.request-timeout
    fi
    if [[ "$outcome" == stuck ]]; then
        stamp duo.stuck
        diagnose_duo_stuck
    fi
    stamp pose.request.end
    echo "request $token result: $outcome"
    reply="$POSEFILE.$token.result"
    printf '%s\n' "$outcome" > "$reply.tmp" && mv "$reply.tmp" "$reply" || return 1
    # Publish before releasing the claim, so the next test cannot overlap this action.
    rm -f "$claimed" || return 1
    if [[ -f $DUOCTL_CANCEL_FILE ]]; then
        rm -f "$reply" "$DUOCTL_CANCEL_FILE"
    fi
}
