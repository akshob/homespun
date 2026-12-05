# SPDX-License-Identifier: Apache-2.0
import importlib.machinery
import importlib.util
import json
import os
import plistlib
from pathlib import Path
import shlex
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from timing import duo_recovery_summary


ROOT = Path(__file__).resolve().parent
loader = importlib.machinery.SourceFileLoader("duoctl_for_tests", str(ROOT / "tools/duoctl/duoctl"))
spec = importlib.util.spec_from_loader(loader.name, loader)
duoctl = importlib.util.module_from_spec(spec)
loader.exec_module(duoctl)
recovery_spec = importlib.util.spec_from_file_location("duo_recovery", ROOT / "duo-recovery.py")
recovery = importlib.util.module_from_spec(recovery_spec)
recovery_spec.loader.exec_module(recovery)

class DeviceLookupTests(unittest.TestCase):
    token = "11111111-1111-4111-8111-111111111111"

    def setUp(self):
        results = ROOT.parent / "ci-results"
        results.mkdir(exist_ok=True)
        self.folder = tempfile.TemporaryDirectory(prefix="duo-device-", dir=results)
        self.addCleanup(self.folder.cleanup)
        self.device = Path(self.folder.name) / self.token / "device.plist"
        self.device.parent.mkdir()

    def write_device(self, kind="iPhone-Duo", state=3):
        with self.device.open("wb") as file:
            plistlib.dump({"UDID": self.token, "deviceType": "com.apple.CoreSimulator.SimDeviceType." + kind,
                          "state": state}, file)

    def test_explicit_booted_duo_uuid_does_not_run_a_slow_device_list(self):
        self.write_device()
        with patch.dict(os.environ, {"SIMULATOR_DEVICE_SET_PATH": self.folder.name}), \
             patch.object(duoctl, "booted_duos", side_effect=AssertionError("unnecessary enumeration")):
            self.assertEqual(duoctl.resolve_udid(self.token), self.token)

    def test_cached_non_duo_identity_does_not_bypass_device_validation(self):
        self.write_device(kind="iPhone-18-Pro")
        with patch.dict(os.environ, {"SIMULATOR_DEVICE_SET_PATH": self.folder.name}), \
             patch.object(duoctl, "booted_duos", return_value=[]):
            with self.assertRaisesRegex(duoctl.DuoError, "no booted iPhone Duo"):
                duoctl.resolve_udid(self.token)

    def test_stale_cached_boot_state_falls_back_to_the_live_list(self):
        self.write_device(state=1)
        with patch.dict(os.environ, {"SIMULATOR_DEVICE_SET_PATH": self.folder.name}), \
             patch.object(duoctl, "booted_duos", return_value=[{"udid": self.token, "name": "synthetic"}]) as live:
            self.assertEqual(duoctl.resolve_udid(self.token), self.token)
        live.assert_called_once()

    def test_names_still_use_the_live_device_list(self):
        with patch.object(duoctl, "booted_duos", return_value=[{"udid": self.token, "name": "synthetic"}]):
            self.assertEqual(duoctl.resolve_udid("synthetic"), self.token)


class DisplayTransitionTests(unittest.TestCase):
    def setUp(self):
        self.angle = 0
        self.clock = 0.0
        self.calls = []
        for target, name, effect in [
                (duoctl, "hinge_angle", lambda _: self.angle),
                (duoctl, "helper", self.helper),
                (duoctl, "displays", self.displays),
                (duoctl.time, "monotonic", lambda: self.clock),
                (duoctl.time, "sleep", self.sleep)]:
            mocked = patch.object(target, name, side_effect=effect)
            mocked.start()
            self.addCleanup(mocked.stop)
        duoctl.CALL_LATENCY = 0

    def sleep(self, seconds):
        self.clock += seconds

    def helper(self, _, command, current, target, duration):
        self.assertEqual(command, "hinge-sweep-read")
        self.calls.append(("sweep", current, target, duration))
        self.angle = target
        return str(self.angle)

    def displays(self, _):
        self.calls.append(("read", self.angle))
        return [{"active": True, "primary": self.angle < 120}]

    def test_handover_checks_each_angle_but_only_queries_the_display_at_the_end(self):
        with patch.object(duoctl, "hinge_angle", side_effect=lambda _: self.angle) as read_angle:
            duoctl.set_hinge("synthetic", 180)
        self.assertEqual([call[2] for call in self.calls if call[0] == "sweep"], [25, 60, 120, 155, 180])
        self.assertEqual(read_angle.call_count, 1)
        self.assertEqual([call[0] for call in self.calls], ["sweep"] * 5 + ["read"])
        self.assertTrue(all(call[3] >= 0.3 for call in self.calls if call[0] == "sweep"))

    def test_closing_uses_reverse_segments(self):
        self.angle = 180
        duoctl.set_hinge("synthetic", 0)
        self.assertEqual([call[2] for call in self.calls if call[0] == "sweep"], [155, 120, 60, 25, 0])

    def test_delayed_coremotion_readback_is_polled_before_the_next_segment(self):
        original = self.helper
        def delayed_helper(*args):
            stale = self.angle
            original(*args)
            return str(stale)
        with patch.object(duoctl, "helper", side_effect=delayed_helper), \
             patch.object(duoctl, "event") as event:
            duoctl.set_hinge("synthetic", 180)
        self.assertEqual([call[2] for call in self.calls if call[0] == "sweep"], [25, 60, 120, 155, 180])
        self.assertEqual(event.call_count, 5)
        event.assert_called_with("readback-retry")
        self.assertAlmostEqual(self.clock, 5 * duoctl.SETTLE_SECONDS)

    def test_missing_combined_readback_uses_a_bounded_angle_read_without_resweeping(self):
        original = self.helper
        def sweep_without_read(*args):
            original(*args)
            return ""
        with patch.object(duoctl, "helper", side_effect=sweep_without_read), \
             patch.object(duoctl, "hinge_angle", side_effect=lambda _: self.angle) as read_angle:
            duoctl.set_hinge("synthetic", 180)
        self.assertEqual(read_angle.call_count, 6)
        self.assertEqual([call[2] for call in self.calls if call[0] == "sweep"], [25, 60, 120, 155, 180])

    def test_transiently_inactive_display_is_polled(self):
        with patch.object(duoctl, "displays", side_effect=lambda _: [] if self.clock < 1 else [
                {"active": True, "primary": False}]):
            duoctl.set_hinge("synthetic", 180)
        self.assertGreaterEqual(self.clock, 1)

    def test_stable_short_segment_residual_is_corrected_without_waiting_out_the_poll_window(self):
        self.angle = 180
        original = self.helper
        shortened = False

        def short_segment(*args):
            nonlocal shortened
            original(*args)
            if self.angle == 60 and not shortened:
                self.angle = 62.8
                shortened = True
            return str(self.angle)

        with patch.object(duoctl, "helper", side_effect=short_segment), \
             patch.object(duoctl, "event") as event:
            duoctl.set_hinge("synthetic", 0)
        sweeps = [call for call in self.calls if call[0] == "sweep"]
        self.assertEqual([call[2] for call in sweeps], [155, 120, 60, 60, 25, 0])
        self.assertEqual(sweeps[3][1], 62.8)
        self.assertEqual(sum(call.args == ("hinge-retry",) for call in event.call_args_list), 1)
        self.assertAlmostEqual(self.clock, duoctl.SETTLE_SECONDS)

    def test_failed_residual_correction_remains_bounded_and_stuck(self):
        self.angle = 180
        original = self.helper

        def short_segment(*args):
            original(*args)
            if self.angle == 60:
                self.angle = 62.8
            return str(self.angle)

        with patch.object(duoctl, "helper", side_effect=short_segment):
            with self.assertRaisesRegex(duoctl.DuoStuck, "hinge did not reach 60"):
                duoctl.set_hinge("synthetic", 0)
        self.assertEqual([call[2] for call in self.calls if call[0] == "sweep"], [155, 120, 60, 60])

    def test_stuck_screen_fails_without_oscillating_in_the_handover_range(self):
        with patch.object(duoctl, "displays", return_value=[]):
            with self.assertRaisesRegex(duoctl.DuoError, "inner screen did not become active"):
                duoctl.set_hinge("synthetic", 180)
        self.assertEqual([call[2] for call in self.calls if call[0] == "sweep"], [25, 60, 120, 155, 180])
        self.assertGreaterEqual(self.clock, duoctl.SCREEN_SWITCH_TIMEOUT)

    def test_matching_hinge_and_screen_skip_the_sweep(self):
        with patch.object(duoctl, "hinge_angle", return_value=179.5), \
             patch.object(duoctl, "displays", return_value=[{"active": True, "primary": False}]), \
             patch.object(duoctl, "helper") as helper:
            duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_not_called()

    def test_unreadable_angle_and_inactive_screen_never_send_a_guessed_sweep(self):
        with patch.object(duoctl, "hinge_angle", return_value=None), \
             patch.object(duoctl, "displays", return_value=[]), \
             patch.object(duoctl, "helper", side_effect=AssertionError("unsafe guessed sweep")) as helper:
            with self.assertRaisesRegex(duoctl.DuoError, "cannot read the hinge angle safely"):
                duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_not_called()

    def test_slow_calls_back_off_and_lengthen_subsequent_segments(self):
        duoctl.CALL_LATENCY = 4
        original = self.helper
        def slow_helper(*args):
            readback = original(*args)
            duoctl.CALL_LATENCY = 4
            return readback
        with patch.object(duoctl, "event") as event:
            with patch.object(duoctl, "helper", side_effect=slow_helper):
                duoctl.set_hinge("synthetic", 180)
        self.assertEqual(self.clock, 20)
        self.assertEqual(event.call_count, 5)
        self.assertTrue(all(call[3] >= 2 for call in self.calls if call[0] == "sweep"))

    def test_fast_readback_does_not_hide_a_slow_sweep(self):
        original = self.helper
        def one_slow_helper(*args):
            readback = original(*args)
            duoctl.CALL_LATENCY = 4 if self.angle == 25 else 0
            return readback
        with patch.object(duoctl, "helper", side_effect=one_slow_helper), patch.object(duoctl, "event") as event:
            duoctl.set_hinge("synthetic", 180)
        sweeps = [call for call in self.calls if call[0] == "sweep"]
        self.assertEqual(sweeps[1][3], 2)
        self.assertEqual(sweeps[2][3], duoctl.MIN_SWEEP_SECONDS)
        event.assert_called_once_with("backoff")

    def test_fast_external_reads_preserve_peak_latency_until_the_next_segment(self):
        result = subprocess.CompletedProcess(["synthetic"], 0, "ok", "")
        with patch.object(duoctl.time, "monotonic", side_effect=[0, 4, 4, 4.1]), \
             patch.object(duoctl.subprocess, "run", return_value=result):
            duoctl.run(["slow-sweep"])
            duoctl.run(["fast-readback"])
        self.assertEqual(duoctl.CALL_LATENCY, 4)

    def test_reseat_goes_fully_closed_then_opens_slowly(self):
        self.angle = 155
        duoctl.reseat("synthetic", 180)
        targets = [call[2] for call in self.calls if call[0] == "sweep"]
        self.assertEqual(targets, [120, 60, 25, 0, 25, 60, 120, 155, 180])
        self.assertTrue(all(call[3] >= 2 for call in self.calls if call[0] == "sweep"))

    def test_killed_sweep_marks_unknown_until_reseat_finishes(self):
        results = ROOT.parent / "ci-results"
        results.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=results) as folder, \
             patch.dict(os.environ, {"DUOCTL_UNKNOWN_FILE": str(Path(folder) / "unknown")}):
            with patch.object(duoctl, "helper", side_effect=duoctl.DuoError("timed out")):
                with self.assertRaisesRegex(duoctl.DuoError, "timed out"):
                    duoctl.set_hinge("synthetic", 180)
            with self.assertRaisesRegex(duoctl.DuoError, "unknown"):
                duoctl.set_hinge("synthetic", 180)
            duoctl.reseat("synthetic", 180)
            self.assertFalse((Path(folder) / "unknown").exists())

    def test_external_call_timeout_becomes_duo_error(self):
        with patch.object(duoctl.subprocess, "run", side_effect=subprocess.TimeoutExpired(["synthetic"], 30)) as run:
            with self.assertRaisesRegex(duoctl.DuoError, "timed out"):
                duoctl.run(["synthetic"])
        self.assertEqual(run.call_args.kwargs["timeout"], 30)

    def test_real_timed_out_child_is_killed_and_joined_promptly(self):
        started = time.perf_counter()
        with self.assertRaisesRegex(duoctl.DuoError, "timed out"):
            duoctl.run([sys.executable, "-c", "import time; time.sleep(10)"], timeout=0.02)
        self.assertLess(time.perf_counter() - started, 2)

    def test_external_read_retries_once_and_respects_request_deadline(self):
        result = subprocess.CompletedProcess(["synthetic"], 0, "ok", "")
        with patch.dict(os.environ, {"DUOCTL_DEADLINE": "110"}), \
             patch.object(duoctl.time, "time", return_value=100), \
             patch.object(duoctl.subprocess, "run", side_effect=[subprocess.TimeoutExpired(["synthetic"], 10), result]) as run:
            self.assertEqual(duoctl.run(["synthetic"], retries=1).stdout, "ok")
        self.assertEqual(run.call_count, 2)
        self.assertEqual(run.call_args.kwargs["timeout"], 10)

    def test_quiet_hinge_skips_the_state_read(self):
        with patch.object(duoctl.sys, "argv", ["duoctl", "--quiet", "hinge", "180"]), \
             patch.object(duoctl, "resolve_udid", return_value="synthetic-simulator"), \
             patch.object(duoctl, "set_hinge") as hinge, patch.object(duoctl, "state") as state:
            duoctl.main()
        hinge.assert_called_once()
        state.assert_not_called()

    def test_cli_distinguishes_stuck_displays_from_ordinary_rotation_failures(self):
        for error, code in [(duoctl.DuoStuck("no display"), 2), (duoctl.DuoError("unsupported rotation"), 1)]:
            with self.subTest(error=error), \
                 patch.object(duoctl.sys, "argv", ["duoctl", "--quiet", "rotate", "landscape"]), \
                 patch.object(duoctl, "resolve_udid", return_value="synthetic"), \
                 patch.object(duoctl, "rotate", side_effect=error):
                with self.assertRaises(SystemExit) as failure:
                    duoctl.main()
                self.assertEqual(failure.exception.code, code)


class PoseRequestTests(unittest.TestCase):
    shell_binary = "bash"
    token = "11111111-1111-4111-8111-111111111111"
    next_token = "22222222-2222-4222-8222-222222222222"

    def setUp(self):
        results = ROOT.parent / "ci-results"
        results.mkdir(exist_ok=True)
        self.folder = tempfile.TemporaryDirectory(prefix="duo-pose-", dir=results)
        self.addCleanup(self.folder.cleanup)
        self.request = Path(self.folder.name) / "pose-request"
        self.trace = Path(self.folder.name) / "commands"

    def shell(self, body):
        script = f"""
source {shlex.quote(str(ROOT / "duo-poses.sh"))}
stamp() {{ :; }}
timed() {{ shift; "$@"; }}
sleep() {{ :; }}
diagnose_duo_stuck() {{ :; }}
reseat_duo_pose() {{ return 2; }}
{body}
"""
        return subprocess.run([self.shell_binary, "-c", script], text=True, capture_output=True, timeout=5,
                              env={**os.environ, "POSEFILE": str(self.request), "TRACE": str(self.trace),
                                   "SHOTS": self.folder.name, "NEXT_TOKEN": self.next_token})

    def test_failed_hinge_never_attempts_rotation(self):
        result = self.shell('pose_call() { echo "$*" >> "$TRACE"; return 1; }; apply_duo_pose landscape')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["hinge 180"])

    def test_exhausted_rotation_retries_return_failure(self):
        result = self.shell('pose_call() { echo "$*" >> "$TRACE"; return 1; }; turn portrait')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["rotate portrait"] * 4)

    def test_inactive_display_goes_directly_to_reseat_not_four_rotation_attempts(self):
        result = self.shell('pose_call() { echo "$*" >> "$TRACE"; return 2; }; turn portrait')
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["rotate portrait"])

    def test_failed_pose_exhausts_reseat_and_replies_stuck_not_success(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("apply_duo_pose() { return 2; }; process_duo_pose_request")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "stuck")
        self.assertFalse(self.request.exists())
        self.assertFalse(Path(str(self.request) + ".inflight").exists())

    def test_late_old_completion_cannot_remove_a_newer_request(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
apply_duo_pose() { printf '%s\\n%s' "$NEXT_TOKEN" portrait > "$POSEFILE"; return 0; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "ok")
        self.assertEqual(self.request.read_text(), self.next_token + "\nportrait")
        self.assertFalse(Path(str(self.request) + ".inflight").exists())

    def test_cancelled_request_never_runs_and_leaves_no_late_result(self):
        self.request.write_text(self.token + "\nlandscape")
        Path(str(self.request) + "." + self.token + ".cancel").touch()
        result = self.shell('apply_duo_pose() { echo unexpected >> "$TRACE"; }; process_duo_pose_request')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("result: cancelled", result.stdout)
        self.assertFalse(self.trace.exists())
        self.assertFalse(list(Path(self.folder.name).glob("*.result")))
        self.assertFalse(Path(str(self.request) + ".inflight").exists())

    def test_cancellation_between_steps_prevents_rotation(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
pose_call() { echo "$*" >> "$TRACE"; touch "$DUOCTL_CANCEL_FILE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["hinge 180"])
        self.assertIn("result: cancelled", result.stdout)

    def test_expired_request_fails_without_executing_any_step(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
DUO_POSE_TIMEOUT=0
apply_duo_pose() { echo unexpected >> "$TRACE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.trace.exists())
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "failed")

    def test_warmup_runs_even_for_the_initially_closed_grid_lane(self):
        result = self.shell("""
DUOCTL=echo; SIM=synthetic; POSE=""
timed() { echo "$1" >> "$TRACE"; }
prepare_duo_simulator
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["simulator.duo-warm"])

    def test_initial_open_tries_twice_before_rebooting_and_once_after(self):
        result = self.shell("""
DUOCTL=echo; SIM=synthetic; POSE=open; attempts=0
initial_duo_pose() { echo open >> "$TRACE"; (( ++attempts == 3 )); }
reboot_duo_simulator() { echo reboot >> "$TRACE"; }
prepare_duo_simulator
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["open", "open", "reboot", "open"])

    def test_two_failed_warmups_reboot_before_tests_and_try_state_again(self):
        result = self.shell("""
SIM=synthetic; POSE=""; DUOCTL=fake_duo; attempts=0
fake_duo() { echo warm >> "$TRACE"; (( ++attempts == 3 )); }
reboot_duo_simulator() { echo reboot >> "$TRACE"; }
prepare_duo_simulator
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["warm", "warm", "reboot", "warm"])

    def test_warmup_and_opening_share_one_pretest_reboot_budget(self):
        result = self.shell("""
SIM=synthetic; POSE=open; DUOCTL=fake_duo; attempts=0
fake_duo() { echo warm >> "$TRACE"; (( ++attempts == 3 )); }
reboot_duo_simulator() { echo reboot >> "$TRACE"; }
initial_duo_pose() { echo open >> "$TRACE"; return 1; }
prepare_duo_simulator
""")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["warm", "warm", "reboot", "warm", "open", "open"])

    def test_summary_shows_zero_and_nonzero_recovery_counts(self):
        timing = Path(self.folder.name) / "duo-grid-timing.tsv"
        timing.write_text("duo-grid\tsimulator.duo-warm.start\t100\n")
        self.assertIn("| duo-grid | " + " | ".join(["0"] * 18) + " |",
                      duo_recovery_summary(self.folder.name))
        with timing.open("a") as events:
            events.write("duo-grid\tduo.call-timeout\t101\nduo-grid\tduo.call-timeout\t102\n")
        self.assertIn("| duo-grid | 0 | 2 | " + " | ".join(["0"] * 16) + " |",
                      duo_recovery_summary(self.folder.name))

    def test_same_request_reseat_recovers_without_asking_xcode_to_retry(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
stamp() { echo "$1" >> "$TRACE"; }
apply_duo_pose() { return 2; }
reseat_duo_pose() { echo "closed then $1" >> "$TRACE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "ok")
        self.assertIn("duo.reseat", self.trace.read_text())
        self.assertIn("closed then landscape", self.trace.read_text())

    def test_reseat_limit_is_four_per_lane_and_one_per_request(self):
        self.request.write_text(self.token + "\nlandscape")
        Path(str(self.request) + ".reseat-count").write_text("4")
        result = self.shell("""
apply_duo_pose() { return 2; }
reseat_duo_pose() { echo unexpected >> "$TRACE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.trace.exists())
        self.assertEqual(Path(str(self.request) + ".reseat-count").read_text(), "4")

    def test_supported_display_with_unsupported_rotation_is_not_reclassified_as_stuck(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
apply_duo_pose() { return 1; }
reseat_duo_pose() { echo unexpected >> "$TRACE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "failed")
        self.assertFalse(self.trace.exists())
        self.assertFalse(Path(str(self.request) + ".reseat-count").exists())

    def test_rotation_regression_after_reseat_still_fails_without_app_off_recovery(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
apply_duo_pose() { return 2; }
reseat_duo_pose() { return 1; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "failed")

    def test_app_off_recovery_is_counted_and_capped_at_two(self):
        self.request.write_text(self.token + "\nrecover landscape")
        result = self.shell("""
stamp() { echo "$1" >> "$TRACE"; }
reseat_duo_pose() { echo "app-off $1" >> "$TRACE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("duo.recover", self.trace.read_text())
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "ok")
        self.request.write_text(self.next_token + "\nrecover portrait")
        Path(str(self.request) + ".recover-count").write_text("2")
        result = self.shell("process_duo_pose_request")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(Path(str(self.request) + ".stuck").exists())

    def test_failed_app_off_recovery_makes_subsequent_pose_fail_fast(self):
        self.request.write_text(self.token + "\nrecover landscape")
        result = self.shell("process_duo_pose_request")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(Path(str(self.request) + ".stuck").exists())
        Path(str(self.request) + ".hinge-unknown").touch()
        self.request.write_text(self.next_token + "\nlandscape")
        result = self.shell("""
stamp() { echo "$1" >> "$TRACE"; }
apply_duo_pose() { echo unexpected >> "$TRACE"; }
pose_call() { echo unexpected >> "$TRACE"; }
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("duo.stuck-fast", self.trace.read_text())
        self.assertNotIn("unexpected", self.trace.read_text())
        self.assertEqual(Path(str(self.request) + "." + self.next_token + ".result").read_text().strip(), "stuck")

    def test_cancelled_interrupted_sweep_is_reseated_before_releasing_claim(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("""
apply_duo_pose() { touch "$DUOCTL_UNKNOWN_FILE" "$DUOCTL_CANCEL_FILE"; return 1; }
pose_call() {
    [[ -f "$POSEFILE.inflight" && -z "$DUOCTL_CANCEL_FILE" ]] || return 1
    echo "$*" >> "$TRACE"
    rm -f "$DUOCTL_UNKNOWN_FILE"
}
process_duo_pose_request
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["reseat 0"])
        self.assertIn("result: cancelled", result.stdout)

    def test_reseat_command_closes_before_reapplying_the_pose(self):
        result = self.shell(f"""
source {shlex.quote(str(ROOT / "duo-poses.sh"))}
pose_call() {{ echo "$*" >> "$TRACE"; }}
reseat_duo_pose landscape
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(), ["reseat 180", "hinge 180", "rotate landscape"])

    def test_boundary_reboot_selects_stuck_only_and_runs_once(self):
        recovery_file = Path(self.folder.name) / "selection.json"
        recovery_file.write_text(json.dumps({"tests": ["HomespunUITests/Synthetic/testStuck"], "other_failures": False}))
        Path(str(self.request) + ".stuck").touch()
        result = self.shell(f"""
ROOT={shlex.quote(str(ROOT.parent))}
RESULT=original.xcresult; RESULTS={shlex.quote(self.folder.name)}; NAME=synthetic; ONLY=original
python3() {{
    if [[ "$1" == -c ]]; then command python3 "$@"; else cat {shlex.quote(str(recovery_file))}; fi
}}
stamp() {{ echo "$1" >> "$TRACE"; }}
reboot_duo_simulator() {{ echo reboot >> "$TRACE"; }}
prepare_duo_simulator() {{ echo "prepare $DUO_REBOOTED" >> "$TRACE"; }}
run_tests() {{ echo "tests $ONLY $RESULT" >> "$TRACE"; }}
require_test_environment() {{ echo "environment $1" >> "$TRACE"; }}
require_selected_tests_ran() {{ echo "selected $2" >> "$TRACE"; }}
rerun_duo_stuck_tests || exit 1
touch "$POSEFILE.stuck"
if rerun_duo_stuck_tests; then exit 2; fi
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        trace = self.trace.read_text()
        self.assertEqual(trace.splitlines().count("reboot"), 1)
        self.assertIn("prepare 1", trace)
        self.assertIn("tests HomespunUITests/Synthetic/testStuck", trace)
        self.assertIn("synthetic-rerun.xcresult", trace)
        self.assertIn("duo.midrun-reboot", trace)
        self.assertIn("duo.rerun", trace)
        self.assertIn("environment " + self.folder.name + "/synthetic-rerun.log", trace)
        self.assertIn("selected HomespunUITests/Synthetic/testStuck", trace)

    def test_abandoned_unclaimed_request_discards_cancel_marker_and_late_result(self):
        marker = Path(str(self.request) + "." + self.token + ".cancel")
        reply = Path(str(self.request) + "." + self.token + ".result")
        marker.touch()
        reply.write_text("ok")
        result = self.shell("discard_duo_cancellations; discard_duo_cancellations")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists())
        self.assertFalse(reply.exists())


class RecoverySelectionTests(unittest.TestCase):
    def setUp(self):
        results = ROOT.parent / "ci-results"
        results.mkdir(exist_ok=True)
        self.folder = tempfile.TemporaryDirectory(dir=results)
        self.addCleanup(self.folder.cleanup)
        self.db = sqlite3.connect(Path(self.folder.name) / "database.sqlite3")
        self.addCleanup(self.db.close)
        self.db.executescript("""
            CREATE TABLE TestCases (identifierURL TEXT);
            CREATE TABLE TestCaseResultsByDestinationAndConfiguration (testCase_fk INTEGER, result TEXT);
            CREATE TABLE TestCaseRuns (testCase_fk INTEGER);
            CREATE TABLE TestIssues (testCaseRun_fk INTEGER, compactDescription TEXT);
        """)

    def case(self, name, result, messages):
        case = self.db.execute("INSERT INTO TestCases VALUES (?)", (
            "test://com.apple.xcode/Homespun/HomespunUITests/Synthetic/" + name,)).lastrowid
        self.db.execute("INSERT INTO TestCaseResultsByDestinationAndConfiguration VALUES (?, ?)", (case, result))
        run = self.db.execute("INSERT INTO TestCaseRuns VALUES (?)", (case,)).lastrowid
        self.db.executemany("INSERT INTO TestIssues VALUES (?, ?)", [(run, message) for message in messages])
        self.db.commit()

    def test_only_stuck_failed_tests_are_selected_not_successes_or_product_failures(self):
        self.case("testStuck", "Failure", ["failed - Duo simulator stuck: landscape; recovered=False"] * 2)
        self.case("testProduct", "Failure", ["XCTAssertEqual failed"])
        self.case("testMixed", "Failure", ["Duo simulator stuck: folded", "XCTAssertTrue failed"])
        self.case("testPassedOnRetry", "Success", ["Duo simulator stuck: portrait"])
        result = recovery.select_failures(self.folder.name)
        self.assertEqual(result["tests"], ["HomespunUITests/Synthetic/testStuck"])
        self.assertTrue(result["other_failures"])

    def test_stuck_only_failure_can_be_replaced_by_a_successful_boundary_rerun(self):
        self.case("testStuck", "Failure", ["Duo simulator stuck: laptop"])
        result = recovery.select_failures(self.folder.name)
        self.assertFalse(result["other_failures"])
        self.assertEqual(len(result["tests"]), 1)

    def test_unattributed_failure_is_never_masked(self):
        self.case("testStuck", "Failure", ["Duo simulator stuck: folded"])
        self.db.execute("INSERT INTO TestIssues VALUES (NULL, 'runner disconnected')")
        self.db.commit()
        self.assertTrue(recovery.select_failures(self.folder.name)["other_failures"])

    def test_missing_result_database_is_indexed_before_readonly_selection(self):
        self.case("testStuck", "Failure", ["Duo simulator stuck: folded"])
        self.db.close()
        database = Path(self.folder.name) / "database.sqlite3"
        saved = database.with_name("not-yet-indexed.sqlite3")
        database.rename(saved)

        def index(*args, **kwargs):
            saved.rename(database)
            return subprocess.CompletedProcess(args[0], 0)

        with patch.object(recovery.subprocess, "run", side_effect=index) as run:
            result = recovery.select_failures(self.folder.name)
        self.assertEqual(result, {"tests": ["HomespunUITests/Synthetic/testStuck"], "other_failures": False})
        self.assertEqual(run.call_args.args[0][1:5], ["xcresulttool", "get", "test-results", "summary"])
        self.assertTrue(run.call_args.kwargs["check"])

    def test_indexing_without_a_database_fails_instead_of_masking_the_run(self):
        self.db.close()
        (Path(self.folder.name) / "database.sqlite3").unlink()
        with patch.object(recovery.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
            with self.assertRaisesRegex(RuntimeError, "did not create"):
                recovery.select_failures(self.folder.name)

@unittest.skipUnless(shutil.which("zsh"), "macOS pose watcher requires zsh")
class ZshPoseRequestTests(PoseRequestTests):
    shell_binary = "zsh"
