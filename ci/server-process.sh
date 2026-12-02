# SPDX-License-Identifier: Apache-2.0
# Sourced by test harnesses; only pass a PID that this harness owns.
stop_test_server() {
    local pid=$1 results=${RESULTS:-${RESULT:-.}} name=${NAME:-server}
    local log=$results/$name-server-stop.log
    [[ -n $pid ]] || return 0
    kill $pid 2>/dev/null || true
    for attempt in {1..100}; do
        kill -0 $pid 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 $pid 2>/dev/null; then
        local sample=$results/$name-server-sample-$pid-$(date -u +%s).txt
        print -r -- "Server PID $pid did not stop in 10 seconds; capturing diagnostics before SIGKILL." >> $log
        if [[ $(uname -s) == Darwin ]]; then
            command sample $pid 5 -file $sample >> $log 2>&1 || true
        else
            print -r -- "Linux: no stack sampler requested for server PID $pid." >> $log
        fi
        kill -KILL $pid 2>/dev/null || true
    fi
    wait $pid 2>/dev/null || true
}
