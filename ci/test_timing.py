# SPDX-License-Identifier: Apache-2.0
from pathlib import Path
import os
import shutil
import sqlite3
import subprocess
import sys
import unittest
from uuid import uuid4

from timing import collect, oldapp_retry_summary, read_events, timing_summary


class TimingTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(__file__).resolve().parents[1] / "ci-results" / f"timing-test-{uuid4().hex}"
        self.root.mkdir(parents=True)

    def tearDown(self):
        shutil.rmtree(self.root)

    def write_events(self, name, events):
        (self.root / f"{name}-timing.tsv").write_text(
            "".join(f"{name}\t{phase}\t{epoch}\n" for phase, epoch in events))

    def test_reboot_retry_counts_both_attempts_and_excludes_in_test_poses(self):
        self.write_events("duo", [
            ("segment.start", 100), ("simulator.bootstatus.start", 100),
            ("simulator.bootstatus.end", 120), ("media.seed.add.start", 120),
            ("media.seed.add.end", 130), ("server.pair.start", 130),
            ("server.pair.end", 135), ("xcodebuild.start", 135), ("xcodebuild.end", 150),
            ("simulator.reboot.start", 150), ("simulator.reboot.end", 160),
            ("xcodebuild.start", 160), ("xcodebuild.first-test", 180),
            ("pose.request.start", 190), ("pose.hinge.start", 190),
            ("pose.hinge.end", 195), ("pose.request.end", 195),
            ("xcodebuild.last-test", 210), ("xcodebuild.end", 215),
            ("cleanup.start", 215), ("cleanup.end", 220), ("segment.end", 220),
        ])
        self.assertIn("| duo | 30 | 10 | 5 | 35 | 30 | 10 | 120 |",
                      timing_summary(self.root))

    def test_cancelled_and_truncated_timings_do_not_claim_completed_phases(self):
        self.write_events("unit", [
            ("segment.start", 100), ("simulator.bootstatus.start", 100),
            ("simulator.bootstatus.end", 125), ("xcodebuild.start", 125),
            ("xcodebuild.first-test", 150),
        ])
        with (self.root / "unit-timing.tsv").open("a") as file:
            file.write("unit\tcleanup.start\t\nunit\tsegment")
        self.assertIn("| unit | 25 | – | – | – | – | – | ≥50 |",
                      timing_summary(self.root))
        self.assertEqual(timing_summary(self.root / "missing"), [])

    def test_collection_keeps_all_segments_and_sqlite_but_no_payloads(self):
        manifest = self.root / "demo-duo-duo-recovery.json"
        manifest.write_text('{"tests": ["HomespunUITests/Synthetic/testStuck"], "other_failures": false}')
        sample = self.root / "demo-server-sample-123-456.txt"
        sample.write_text("synthetic blocked encoder stack")
        for name in ("demo", "demo-duo"):
            self.write_events(name, [("segment.start", 100), ("segment.end", 110)])
            (self.root / f"{name}.log").write_text("synthetic log")
            bundle = self.root / f"{name}.xcresult"
            (bundle / "Data").mkdir(parents=True)
            (bundle / "Data" / "large-payload").write_bytes(b"not for timing")
            with sqlite3.connect(bundle / "database.sqlite3") as database:
                database.execute("CREATE TABLE timing (epoch INTEGER)")
                database.execute("INSERT INTO timing VALUES (100)")
        destination = self.root / "collected"
        collect(self.root, destination)
        self.assertEqual(len(list(destination.glob("*-timing.tsv"))), 2)
        self.assertEqual(len(list(destination.glob("*.log"))), 2)
        self.assertEqual((destination / manifest.name).read_text(), manifest.read_text())
        self.assertEqual((destination / sample.name).read_text(), sample.read_text())
        self.assertFalse(list(destination.glob("*.xcresult/Data")))
        for database in destination.glob("*.xcresult/database.sqlite3"):
            with sqlite3.connect(database) as connection:
                self.assertEqual(connection.execute("SELECT epoch FROM timing").fetchone(), (100,))

    def run_zsh(self, script):
        if not shutil.which("zsh"):
            self.skipTest("zsh is only required by the macOS CI scripts")
        return subprocess.run(
            ["zsh", "-c", 'source "$ROOT/ci/env.sh"\nNAME=probe\n' + script],
            env={**os.environ, "ROOT": str(Path(__file__).resolve().parents[1]),
                 "CI_STATE": str(self.root / "state"), "RESULTS": str(self.root)},
            capture_output=True, text=True, timeout=15)

    def test_shell_stamps_do_not_corrupt_command_substitutions_or_status(self):
        run = self.run_zsh("""
SIM=$(timed simulator.create printf synthetic-udid)
print -r -- "$SIM"
timed server.pair sh -c 'exit 7'
exit $?
""")
        self.assertEqual(run.stdout, "synthetic-udid\n")
        self.assertEqual(run.returncode, 7, run.stderr)
        self.assertEqual([phase for phase, _ in read_events(self.root / "probe-timing.tsv")],
                         ["simulator.create.start", "simulator.create.end",
                          "server.pair.start", "server.pair.end"])

    def test_server_stack_sample_precedes_forced_kill(self):
        sample = self.root / "sample"
        sample.write_text('#!/bin/sh\nprintf "sample\\n" >> "$RESULTS/signals"\n'
                          'printf "blocked encoder\\n" > "$4"\n')
        sample.chmod(0o755)
        run = self.run_zsh("""
path=($RESULTS $path)
kill() { [[ $1 == -0 ]] || print -r -- "$1" >> $RESULTS/signals; }
sleep() { :; }
wait() { :; }
uname() { print Darwin; }
stop_test_server 12345
""")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((self.root / "signals").read_text(), "12345\nsample\n-KILL\n")
        self.assertEqual(len(list(self.root.glob("probe-server-sample-12345-*.txt"))), 1)

    def test_server_log_is_retained_without_teardown_copy(self):
        run = self.run_zsh("""
mkdir -p $RESULTS/state
prepare_test_server_log $RESULTS/state/server.log
print started >> $RESULTS/state/server.log
rm $RESULTS/state/server.log
rmdir $RESULTS/state
""")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((self.root / "probe-server.log").read_text(), "started\n")

    def test_long_job_samples_only_owned_workers_once_per_fenced_lease(self):
        run = self.run_zsh("""
fixtureJob=legacy-1-owner-1
sqlite3() { [[ $* == *backup_jobs* ]] || print -r -- $fixtureJob; }
ps() { printf '200 100\\n300 999\\n'; }
sample_test_server() { print -r -- "$1" >> $RESULTS/sampled; }
sample_long_running_jobs $RESULTS/state 100 100
sample_long_running_jobs $RESULTS/state 100 399
sample_long_running_jobs $RESULTS/state 100 400
sample_long_running_jobs $RESULTS/state 100 500
fixtureJob=legacy-1-owner-2
sample_long_running_jobs $RESULTS/state 100 501
sample_long_running_jobs $RESULTS/state 100 801
""")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((self.root / "sampled").read_text(), "100\n200\n100\n200\n")

    def test_filter_stamps_xctest_and_swift_testing_and_preserves_pipeline_status(self):
        for output in ("Test Case 'synthetic' started.\nTest Case 'synthetic' passed (1.0 seconds).",
                       "◇ Test run started.\n✔ Test run with 2 tests passed after 1.0 seconds."):
            with self.subTest(output=output):
                timing = self.root / "probe-timing.tsv"
                timing.unlink(missing_ok=True)
                run = self.run_zsh(f"""
producer() {{ print -r -- "{output}"; return 9; }}
producer | filter
exit ${{pipestatus[1]}}
""")
                self.assertEqual(run.returncode, 9, run.stderr)
                self.assertEqual(run.stdout, output + "\n")
                self.assertEqual([phase for phase, _ in read_events(timing)],
                                 ["xcodebuild.first-test", "xcodebuild.last-test"])

    def test_oldapp_retry_restores_host_and_preserves_all_logs_and_status(self):
        run = self.run_zsh("""
source "$ROOT/ci/oldapp-retry.sh"
target=HomespunUITests/ServerTabUITests/test8ServerFollowsItsPinnedKeyToANewAddress
ONLY="HomespunUITests/Before/testBefore,$target,HomespunUITests/After/testAfter"
RESULT=$RESULTS/probe.xcresult LOG=$RESULTS/probe.log
RETRY_UI=1
host=home
run_with_runner_recovery() {
    print -r -- "$ONLY" > $LOG
    if [[ $LOG == *test8-1.log ]]; then
        [[ -z $RETRY_UI ]] || return 9
        host=rogue
        return 1
    elif [[ $LOG == *test8-2.log ]]; then
        [[ -z $RETRY_UI && $host == home ]] || return 9
    elif [[ $LOG == *before-test8.log ]]; then
        return 1
    fi
}
reset_test_server_home() {
    [[ $host == rogue ]] || return 1
    host=home
    print restored > $RESULTS/restored
}
run_oldapp_sections
exit $?
""")
        # A recovered test8 must not erase the failure in the before segment.
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertEqual((self.root / "restored").read_text(), "restored\n")
        union = (self.root / "probe.log").read_text()
        self.assertEqual(union.count("test8ServerFollowsItsPinnedKeyToANewAddress"), 2)
        self.assertIn("Before/testBefore", union)
        self.assertIn("After/testAfter", union)
        self.assertEqual((self.root / "probe-test8-attempts.tsv").read_text(),
                         "attempt\texit_status\n1\t1\n2\t0\n")
        summary = "\n".join(oldapp_retry_summary(self.root))
        self.assertIn("| probe | 1 | failed |", summary)
        self.assertIn("| probe | 2 | passed |", summary)

    def test_oldapp_first_pass_does_not_reset_or_retry(self):
        run = self.run_zsh("""
source "$ROOT/ci/oldapp-retry.sh"
ONLY=HomespunUITests/Before/testBefore,HomespunUITests/ServerTabUITests/test8ServerFollowsItsPinnedKeyToANewAddress,HomespunUITests/After/testAfter
RESULT=$RESULTS/probe.xcresult LOG=$RESULTS/probe.log
run_with_runner_recovery() { print -r -- "$ONLY" > $LOG; }
reset_test_server_home() { print unexpected > $RESULTS/reset; return 1; }
run_oldapp_sections
""")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse((self.root / "reset").exists())
        self.assertFalse((self.root / "probe-test8-2.log").exists())
        self.assertEqual((self.root / "probe-test8-attempts.tsv").read_text(),
                         "attempt\texit_status\n1\t0\n")

    def test_rendered_summary_is_not_read_as_another_performance_log(self):
        (self.root / "fixture.log").write_text("PERF synthetic budget\n")
        environment = {key: value for key, value in os.environ.items()
                       if key not in ("GITHUB_STEP_SUMMARY", "GITHUB_OUTPUT")}
        script = Path(__file__).with_name("summary.py")
        for _ in range(2):
            run = subprocess.run([sys.executable, str(script), str(self.root)], env=environment,
                                 capture_output=True, text=True, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout.count("PERF synthetic budget"), 1)


if __name__ == "__main__":
    unittest.main()
