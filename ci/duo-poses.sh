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
    local attempt
    for attempt in 1 2 3 4; do
        pose_active || return 1
        pose_call rotate "$1" && return 0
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
    local rebooted=0
    if ! timed simulator.duo-warm "$DUOCTL" -d "$SIM" state \
       && ! timed simulator.duo-warm "$DUOCTL" -d "$SIM" state; then
        reboot_duo_simulator || return 1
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

process_duo_pose_request() {
    local claimed="$POSEFILE.inflight" request token action reply outcome newline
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
    export DUOCTL_DEADLINE DUOCTL_CANCEL_FILE
    stamp pose.request.start
    if pose_active && apply_duo_pose "$action"; then outcome=ok; else outcome=failed; fi
    if [[ -f $DUOCTL_CANCEL_FILE ]]; then
        outcome=cancelled
        stamp duo.cancelled
    elif ! pose_active; then
        outcome=failed
        stamp duo.request-timeout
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
