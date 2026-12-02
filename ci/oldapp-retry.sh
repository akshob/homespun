# SPDX-License-Identifier: Apache-2.0
# The immutable 1.0 test changes host state. Never let Xcode retry it against the rogue server.
run_oldapp_sections() {
    local originalOnly=$ONLY originalResult=$RESULT originalLog=$LOG
    local target=HomespunUITests/ServerTabUITests/test8ServerFollowsItsPinnedKeyToANewAddress
    local -a before after
    local selected found=0 overall=0 code
    for selected in ${(s:,:)ONLY}; do
        if [[ $selected == $target ]]; then
            (( found += 1 ))
        elif (( found == 0 )); then
            before+=($selected)
        else
            after+=($selected)
        fi
    done
    if (( found != 1 || ${#before} == 0 || ${#after} == 0 )); then
        echo "error: isolated test8 requires exact before/test8/after selectors" >&2
        return 1
    fi
    local attempts=$RESULTS/$NAME-test8-attempts.tsv
    printf 'attempt\texit_status\n' > $attempts
    ONLY=${(j:,:)before} RESULT=$RESULTS/$NAME-before-test8.xcresult LOG=$RESULTS/$NAME-before-test8.log
    run_with_runner_recovery || overall=1
    ONLY=$target RESULT=$RESULTS/$NAME-test8-1.xcresult LOG=$RESULTS/$NAME-test8-1.log
    stamp test8.attempt1.start
    RETRY_UI="" run_with_runner_recovery; code=$?
    stamp test8.attempt1.end
    printf '1\t%s\n' $code >> $attempts
    if (( code != 0 )); then
        if reset_test_server_home; then
            RESULT=$RESULTS/$NAME-test8-2.xcresult LOG=$RESULTS/$NAME-test8-2.log
            stamp test8.attempt2.start
            RETRY_UI="" run_with_runner_recovery; code=$?
            stamp test8.attempt2.end
            printf '2\t%s\n' $code >> $attempts
        fi
    fi
    (( code == 0 )) || overall=1
    ONLY=${(j:,:)after} RESULT=$RESULTS/$NAME-after-test8.xcresult LOG=$RESULTS/$NAME-after-test8.log
    run_with_runner_recovery || overall=1
    # Strict selection and missing-runner checks consume every invocation, not only the last.
    cat $RESULTS/$NAME-before-test8.log $RESULTS/$NAME-test8-1.log \
        $RESULTS/$NAME-test8-2.log(N) $RESULTS/$NAME-after-test8.log > $originalLog
    ONLY=$originalOnly RESULT=$originalResult LOG=$originalLog
    return $overall
}
