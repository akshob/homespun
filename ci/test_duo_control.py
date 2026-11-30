# SPDX-License-Identifier: Apache-2.0
import importlib.machinery
import importlib.util
import os
import plistlib
from pathlib import Path
import shlex
import shutil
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
    def test_hinge_waits_for_a_transiently_inactive_display(self):
        clock = [0.0]
        inner = {"active": True, "primary": False}
        with patch.object(duoctl, "hinge_angle", return_value=0), \
             patch.object(duoctl, "helper") as helper, \
             patch.object(duoctl, "displays", side_effect=[[], [], [inner]]) as displays, \
             patch.object(duoctl.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(duoctl.time, "sleep", side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            duoctl.set_hinge("synthetic-simulator", 180)
        self.assertEqual(displays.call_count, 3)
        helper.assert_called_once_with("synthetic-simulator", "hinge-sweep", 0, 180, duoctl.MIN_SWEEP_SECONDS)

    def test_missing_display_exhausts_three_bounded_sweeps(self):
        clock = [0.0]
        with patch.object(duoctl, "hinge_angle", return_value=0), \
             patch.object(duoctl, "helper") as helper, \
             patch.object(duoctl, "displays", return_value=[]), \
             patch.object(duoctl.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(duoctl.time, "sleep", side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            with self.assertRaisesRegex(duoctl.DuoError, "inner screen did not become active"):
                duoctl.set_hinge("synthetic-simulator", 180)
        self.assertGreaterEqual(clock[0], 3 * duoctl.SCREEN_SWITCH_TIMEOUT)
        self.assertLess(clock[0], 3 * (duoctl.SCREEN_SWITCH_TIMEOUT + duoctl.SETTLE_SECONDS))
        self.assertEqual(helper.call_count, 5)

    def test_matching_hinge_and_screen_skip_the_sweep(self):
        with patch.object(duoctl, "hinge_angle", return_value=179.5), \
             patch.object(duoctl, "displays", return_value=[{"active": True, "primary": False}]), \
             patch.object(duoctl, "helper") as helper:
            duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_not_called()

    def test_missed_switch_retries_via_ninety_degrees(self):
        clock = [0.0]
        cover, inner = {"active": True, "primary": True}, {"active": True, "primary": False}
        def display(_):
            return [inner if clock[0] > 9 else cover]
        with patch.object(duoctl, "hinge_angle", return_value=0), \
             patch.object(duoctl, "displays", side_effect=display), \
             patch.object(duoctl, "helper") as helper, \
             patch.object(duoctl.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(duoctl.time, "sleep", side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            duoctl.set_hinge("synthetic-simulator", 180)
        self.assertEqual(helper.call_count, 3)
        self.assertEqual(helper.call_args_list[1].args[1:], ("hinge-sweep", 0, 90, 0.5))
        self.assertEqual(helper.call_args_list[2].args[1:], ("hinge-sweep", 90, 180, 0.5))

    def test_unreadable_angle_uses_the_screen_and_never_jumps(self):
        inner = {"active": True, "primary": False}
        with patch.object(duoctl, "hinge_angle", return_value=None), \
             patch.object(duoctl, "displays", side_effect=[[{"active": True, "primary": True}], [inner]]), \
             patch.object(duoctl, "helper") as helper, patch.object(duoctl.time, "sleep"):
            duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_called_once_with("synthetic-simulator", "hinge-sweep", 0, 180, duoctl.MIN_SWEEP_SECONDS)

    def test_unreadable_angle_and_inactive_screen_never_send_a_guessed_sweep(self):
        with patch.object(duoctl, "hinge_angle", return_value=None), \
             patch.object(duoctl, "displays", return_value=[]), \
             patch.object(duoctl, "helper", side_effect=AssertionError("unsafe guessed sweep")) as helper:
            with self.assertRaisesRegex(duoctl.DuoError, "cannot infer the hinge angle safely"):
                duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_not_called()

    def test_retry_rechecks_a_late_success_and_does_not_resweep(self):
        clock = [0.0]
        with patch.object(duoctl, "hinge_angle", side_effect=[0, 180]) as angle, \
             patch.object(duoctl, "displays", side_effect=lambda _: [
                 {"active": True, "primary": angle.call_count == 1}]), \
             patch.object(duoctl, "helper") as helper, \
             patch.object(duoctl.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(duoctl.time, "sleep", side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_called_once_with("synthetic-simulator", "hinge-sweep", 0, 180, duoctl.MIN_SWEEP_SECONDS)

    def test_retry_never_reuses_a_stale_angle_when_the_panel_is_inactive(self):
        clock = [0.0]
        with patch.object(duoctl, "hinge_angle", side_effect=[0, None]), \
             patch.object(duoctl, "displays", return_value=[]), \
             patch.object(duoctl, "helper") as helper, \
             patch.object(duoctl.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(duoctl.time, "sleep", side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            with self.assertRaisesRegex(duoctl.DuoError, "cannot infer the hinge angle safely"):
                duoctl.set_hinge("synthetic-simulator", 180)
        helper.assert_called_once()

    def test_slow_polls_get_at_least_four_checks_before_retrying(self):
        clock = [0.0]
        def display(_):
            clock[0] += 5
            return []
        with patch.object(duoctl, "hinge_angle", return_value=0), \
             patch.object(duoctl, "displays", side_effect=display) as displays, \
             patch.object(duoctl, "helper"), \
             patch.object(duoctl.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(duoctl.time, "sleep"):
            with self.assertRaises(duoctl.DuoError):
                duoctl.set_hinge("synthetic-simulator", 180)
        self.assertEqual(displays.call_count, 3 * (1 + 4))

    def test_external_call_timeout_becomes_duo_error(self):
        with patch.object(duoctl.subprocess, "run", side_effect=subprocess.TimeoutExpired(["synthetic"], 30)) as run:
            with self.assertRaisesRegex(duoctl.DuoError, "timed out"):
                duoctl.run(["synthetic"])
        self.assertEqual(run.call_args.kwargs["timeout"], 30)

    def test_real_timed_out_child_is_killed_and_joined_promptly(self):
        started = time.monotonic()
        with self.assertRaisesRegex(duoctl.DuoError, "timed out"):
            duoctl.run([sys.executable, "-c", "import time; time.sleep(10)"], timeout=0.02)
        self.assertLess(time.monotonic() - started, 2)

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


class PoseRequestTests(unittest.TestCase):
    shell_binary = "bash"
    token = "11111111-1111-4111-8111-111111111111"
    next_token = "22222222-2222-4222-8222-222222222222"

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory(prefix="duo-pose-")
        self.addCleanup(self.folder.cleanup)
        self.request = Path(self.folder.name) / "pose-request"
        self.trace = Path(self.folder.name) / "commands"

    def shell(self, body):
        script = f"""
source {shlex.quote(str(ROOT / "duo-poses.sh"))}
stamp() {{ :; }}
timed() {{ shift; "$@"; }}
sleep() {{ :; }}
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

    def test_failed_host_action_gets_a_failed_result_not_a_successful_ack(self):
        self.request.write_text(self.token + "\nlandscape")
        result = self.shell("apply_duo_pose() { return 1; }; process_duo_pose_request")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(Path(str(self.request) + "." + self.token + ".result").read_text().strip(), "failed")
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
        self.assertIn("| duo-grid | 0 | 0 | 0 | 0 | 0 | 0 | 0 |",
                      duo_recovery_summary(self.folder.name))
        with timing.open("a") as events:
            events.write("duo-grid\tduo.call-timeout\t101\nduo-grid\tduo.call-timeout\t102\n")
        self.assertIn("| duo-grid | 0 | 2 | 0 | 0 | 0 | 0 | 0 |",
                      duo_recovery_summary(self.folder.name))

    def test_abandoned_unclaimed_request_discards_cancel_marker_and_late_result(self):
        marker = Path(str(self.request) + "." + self.token + ".cancel")
        reply = Path(str(self.request) + "." + self.token + ".result")
        marker.touch()
        reply.write_text("ok")
        result = self.shell("discard_duo_cancellations; discard_duo_cancellations")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists())
        self.assertFalse(reply.exists())


@unittest.skipUnless(shutil.which("zsh"), "macOS pose watcher requires zsh")
class ZshPoseRequestTests(PoseRequestTests):
    shell_binary = "zsh"
