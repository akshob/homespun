# SPDX-License-Identifier: Apache-2.0
# Sourced by test harnesses; only pass a PID that this harness owns.
prepare_test_server_log() {
    local output=${RESULTS:A}/${NAME:-server}-server.log
    : > $output
    ln -sf $output $1
}

sample_test_server() {
    local pid=$1 results=${RESULTS:-${RESULT:-.}} name=${NAME:-server}
    local log=$results/$name-server-stop.log
    kill -0 $pid 2>/dev/null || return 0
    local sample=$results/$name-server-sample-$pid-$(date -u +%s).txt
    print -r -- "Server PID $pid: $2; capturing diagnostics." >> $log
    if [[ $(uname -s) == Darwin ]]; then
        command sample $pid 5 -file $sample >> $log 2>&1 || true
    else
        print -r -- "Linux: no stack sampler requested for server PID $pid." >> $log
    fi
}

sample_long_running_jobs() {
    local directory=$1 pid=$2 now=${3:-$EPOCHSECONDS} jobs versioned job key worker
    typeset -gA testJobSince testJobSampled
    jobs=$(sqlite3 -cmd ".timeout 500" $directory/homespun.db \
        "SELECT 'legacy-' || id || '-' || COALESCE(lease_owner, '') || '-' || fence FROM jobs WHERE status = 'leased' AND type IN ('compress','immich')" 2>/dev/null)
    versioned=$(sqlite3 -cmd ".timeout 500" $directory/homespun.db \
        "SELECT 'versioned-' || id || '-' || COALESCE(owner, '') || '-' || fence FROM backup_jobs WHERE status = 'leased'" 2>/dev/null)
    for job in ${(f)jobs} ${(f)versioned}; do
        [[ -n $job ]] || continue
        key=${pid}:${job}
        [[ -n ${testJobSince[$key]:-} ]] || testJobSince[$key]=$now
        if [[ -z ${testJobSampled[$key]:-} ]] && (( now - testJobSince[$key] >= 300 )); then
            testJobSampled[$key]=1
            sample_test_server $pid "job $job leased for more than five minutes"
            for worker in ${(f)"$(ps -axo pid=,ppid= | awk -v parent=$pid '$2 == parent {print $1}')"}; do
                [[ -n $worker ]] && sample_test_server $worker "child of server $pid during job $job"
            done
        fi
    done
}

stop_test_server() {
    local pid=$1
    [[ -n $pid ]] || return 0
    kill $pid 2>/dev/null || true
    for attempt in {1..100}; do
        kill -0 $pid 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 $pid 2>/dev/null; then
        sample_test_server $pid "did not stop in 10 seconds, before SIGKILL"
        kill -KILL $pid 2>/dev/null || true
    fi
    wait $pid 2>/dev/null || true
}
