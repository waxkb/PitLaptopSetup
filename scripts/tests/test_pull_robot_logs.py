"""Tests for pull_robot_logs.py — guards, SSH check and fetch hand-off.

No real network or SSH is used: the reachability probe is tested against a closed local
port, and the SSH/scp helpers are mocked.
"""

import argparse
import contextlib
import io
import os
import socket
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

# Add scripts/ to the import path so we can import from the parent directory
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import pull_robot_logs as pull


def closed_local_port():
    """Returns a TCP port on 127.0.0.1 that nothing is listening on."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class PullRobotLogsTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.log_path = Path(self.temp_dir.name) / "robot-log-pull.log"
        self.dest = Path(self.temp_dir.name) / "RobotLogs"

    def run_main(self, *extra_args):
        """Runs main() with a temp log/dest and captured stdout. Returns (exit_code, log_text)."""
        args = ["--log", str(self.log_path), "--dest", str(self.dest), *extra_args]
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            exit_code = pull.main(args)
        return exit_code, self.log_path.read_text(encoding="utf-8")

    # ── small helpers ────────────────────────────────────────────────────────

    def test_parse_host_splits_user_and_address(self):
        self.assertEqual(pull.parse_host("lvuser@10.3.60.2"), ("lvuser@10.3.60.2", "10.3.60.2"))

    def test_parse_host_accepts_bare_address(self):
        self.assertEqual(pull.parse_host("10.3.60.2"), ("10.3.60.2", "10.3.60.2"))

    def test_probe_tcp_false_for_closed_port(self):
        self.assertFalse(pull.probe_tcp("127.0.0.1", closed_local_port(), timeout=0.5))

    def test_is_already_downloaded_checks_presence_and_size(self):
        self.assertFalse(pull.is_already_downloaded(self.dest, "a.wpilog", 4))

        self.dest.mkdir(parents=True)
        (self.dest / "a.wpilog").write_bytes(b"1234")

        self.assertTrue(pull.is_already_downloaded(self.dest, "a.wpilog", 4))
        self.assertFalse(pull.is_already_downloaded(self.dest, "a.wpilog", 5))

    # ── tether guard ─────────────────────────────────────────────────────────

    def test_tether_check_allows_wired_adapter(self):
        lines = []
        with mock.patch.object(pull, "local_address_for", return_value="10.3.60.5"), mock.patch.object(
            pull, "interface_media_type", return_value="802.3|802.3"
        ):
            wired = pull.tether_check("10.3.60.2", 22, lambda message, level="INFO": lines.append(message))

        self.assertTrue(wired)
        self.assertTrue(any("tether confirmed" in line for line in lines))

    def test_tether_check_rejects_wireless_adapter(self):
        lines = []
        with mock.patch.object(pull, "local_address_for", return_value="10.3.60.5"), mock.patch.object(
            pull, "interface_media_type", return_value="Native 802.11|Native 802.11"
        ):
            wired = pull.tether_check("10.3.60.2", 22, lambda message, level="INFO": lines.append(message))

        self.assertFalse(wired)
        self.assertTrue(any("wireless adapter" in line and "skipping pull" in line for line in lines))

    def test_tether_check_fails_closed_when_adapter_unknown(self):
        lines = []
        with mock.patch.object(pull, "local_address_for", return_value="10.3.60.5"), mock.patch.object(
            pull, "interface_media_type", return_value=None
        ):
            wired = pull.tether_check("10.3.60.2", 22, lambda message, level="INFO": lines.append(message))

        self.assertFalse(wired)
        self.assertTrue(any("skipping pull" in line for line in lines))

    # ── guard orchestration through main() ───────────────────────────────────

    def test_not_on_robot_network_exits_zero_without_ssh(self):
        port = closed_local_port()
        with mock.patch.object(pull, "ssh_ready") as ssh_ready, mock.patch.object(
            pull, "find_recent_logs"
        ) as find_logs:
            exit_code, log_text = self.run_main(
                "--host", "lvuser@127.0.0.1", "--port", str(port), "--probe-timeout", "0.5"
            )

        self.assertEqual(exit_code, pull.EXIT_OK)
        self.assertIn("not on the robot network. Nothing to do.", log_text)
        self.assertIn("robot-log-pull end (exit 0)", log_text)
        ssh_ready.assert_not_called()
        find_logs.assert_not_called()

    def test_wireless_connection_skips_pull_without_ssh(self):
        with mock.patch.object(pull, "probe_tcp", return_value=True), mock.patch.object(
            pull, "tether_check", return_value=False
        ), mock.patch.object(pull, "ssh_ready") as ssh_ready:
            exit_code, _ = self.run_main()

        self.assertEqual(exit_code, pull.EXIT_OK)
        ssh_ready.assert_not_called()

    def test_wired_connection_proceeds_to_ssh(self):
        with mock.patch.object(pull, "probe_tcp", return_value=True), mock.patch.object(
            pull, "tether_check", return_value=True
        ), mock.patch.object(pull, "ssh_ready", return_value=(True, "")) as ssh_ready, mock.patch.object(
            pull, "find_recent_logs", return_value=None
        ):
            exit_code, _ = self.run_main()

        self.assertEqual(exit_code, pull.EXIT_OK)
        ssh_ready.assert_called_once()

    def test_allow_wireless_skips_tether_check(self):
        with mock.patch.object(pull, "probe_tcp", return_value=True), mock.patch.object(
            pull, "tether_check", side_effect=AssertionError("tether check should be skipped")
        ) as tether_check, mock.patch.object(pull, "ssh_ready", return_value=(True, "")), mock.patch.object(
            pull, "find_recent_logs", return_value=None
        ):
            exit_code, _ = self.run_main("--allow-wireless")

        self.assertEqual(exit_code, pull.EXIT_OK)
        tether_check.assert_not_called()

    def test_force_skips_probe_and_reports_ssh_failure(self):
        port = closed_local_port()
        with mock.patch.object(pull, "probe_tcp") as probe_tcp, mock.patch.object(
            pull, "ssh_ready", return_value=(False, "Permission denied (publickey)")
        ):
            exit_code, log_text = self.run_main("--force", "--host", "lvuser@127.0.0.1", "--port", str(port))

        self.assertEqual(exit_code, pull.EXIT_FAILURE)
        probe_tcp.assert_not_called()
        self.assertIn("SSH to lvuser@127.0.0.1 failed: Permission denied", log_text)
        self.assertIn("robot-log-pull end (exit 1)", log_text)

    def test_no_logs_returns_ok(self):
        with mock.patch.object(pull, "ssh_ready", return_value=(True, "")), mock.patch.object(
            pull, "find_recent_logs", return_value=None
        ):
            exit_code, log_text = self.run_main("--force")

        self.assertEqual(exit_code, pull.EXIT_OK)
        self.assertIn("No logs found in that window.", log_text)

    # ── fetching ─────────────────────────────────────────────────────────────

    def test_downloads_only_new_logs_and_skips_existing(self):
        robo_logs = [
            ("/home/lvuser/logs/new.wpilog", "new.wpilog", 4 * 1024 * 1024),
            ("/home/lvuser/logs/old.wpilog", "old.wpilog", 4),
        ]
        # old.wpilog is already present locally with the same size
        self.dest.mkdir(parents=True)
        (self.dest / "old.wpilog").write_bytes(b"1234")

        downloaded = []

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            if remote_dir == pull.ROBORIO_LOG_DIR:
                return robo_logs
            return None

        def fake_download(host, dest_root, logs, ssh_options=None, deadline=None):
            downloaded.extend(logs)
            return 0

        with mock.patch.object(pull, "ssh_ready", return_value=(True, "")), mock.patch.object(
            pull, "find_recent_logs", side_effect=fake_find
        ) as find_logs, mock.patch.object(pull, "download_logs", side_effect=fake_download) as download_logs:
            exit_code, log_text = self.run_main("--force")

        self.assertEqual(exit_code, pull.EXIT_OK)
        self.assertEqual([entry[1] for entry in downloaded], ["new.wpilog"])
        self.assertEqual(download_logs.call_args.args[1], self.dest)
        self.assertIn("1 new log(s) to download", log_text)
        self.assertIn("1 already downloaded", log_text)
        self.assertIn("Downloaded 1 log(s) to", log_text)
        # roboRIO + USB sources both searched; USB missing is a warning, not a failure
        self.assertEqual(find_logs.call_count, 2)
        self.assertIn("USB unavailable", log_text)

    def test_hours_are_converted_to_lookback_minutes(self):
        seen_minutes = []

        with mock.patch.object(pull, "ssh_ready", return_value=(True, "")), mock.patch.object(
            pull, "find_recent_logs", side_effect=lambda host, remote, minutes, *args: seen_minutes.append(minutes) or []
        ):
            exit_code, _ = self.run_main("--force", "--hours", "6")

        self.assertEqual(exit_code, pull.EXIT_OK)
        self.assertEqual(seen_minutes, [360, 360])

    def test_dry_run_lists_logs_without_downloading(self):
        robo_logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 2048)]

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            return robo_logs if remote_dir == pull.ROBORIO_LOG_DIR else []

        with mock.patch.object(pull, "ssh_ready", return_value=(True, "")), mock.patch.object(
            pull, "find_recent_logs", side_effect=fake_find
        ), mock.patch.object(pull, "download_logs") as download_logs:
            exit_code, log_text = self.run_main("--force", "--dry-run")

        self.assertEqual(exit_code, pull.EXIT_OK)
        download_logs.assert_not_called()
        self.assertIn("a.wpilog", log_text)

    def test_download_failure_returns_failure(self):
        robo_logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 2048)]

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            return robo_logs if remote_dir == pull.ROBORIO_LOG_DIR else []

        with mock.patch.object(pull, "ssh_ready", return_value=(True, "")), mock.patch.object(
            pull, "find_recent_logs", side_effect=fake_find
        ), mock.patch.object(pull, "download_logs", return_value=1):
            exit_code, log_text = self.run_main("--force")

        self.assertEqual(exit_code, pull.EXIT_FAILURE)
        self.assertIn("1 log(s) failed to download.", log_text)

    # ── failure handling in the SSH/scp helpers ──────────────────────────────

    def test_ssh_ready_reports_missing_ssh_binary(self):
        error = FileNotFoundError(2, "No such file or directory", "ssh")
        with mock.patch.object(pull.subprocess, "run", side_effect=error):
            ready, error_text = pull.ssh_ready("lvuser@10.3.60.2")

        self.assertFalse(ready)
        self.assertIn("could not run ssh", error_text)

    def test_find_recent_logs_returns_none_when_ssh_missing(self):
        error = FileNotFoundError(2, "No such file or directory", "ssh")
        with mock.patch.object(pull.subprocess, "run", side_effect=error):
            logs = pull.find_recent_logs("lvuser@10.3.60.2", pull.ROBORIO_LOG_DIR, 60)

        self.assertIsNone(logs)

    def test_positive_hours_rejects_non_positive_and_non_finite(self):
        for bad in ("0", "-1", "nan", "inf"):
            with self.assertRaises(argparse.ArgumentTypeError):
                pull.positive_hours(bad)

        self.assertEqual(pull.positive_hours("1.5"), 1.5)

    def test_download_logs_renames_partial_into_place(self):
        logs = [("/home/lvuser/logs/sub/a.wpilog", "sub/a.wpilog", 4)]
        seen_destinations = []

        def fake_run(command, **kwargs):
            destination = Path(command[-1])
            seen_destinations.append(destination)
            destination.write_bytes(b"1234")
            return mock.Mock(returncode=0, stderr="")

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs)

        self.assertEqual(failed, 0)
        self.assertEqual((self.dest / "sub" / "a.wpilog").read_bytes(), b"1234")
        self.assertTrue(str(seen_destinations[0]).endswith(pull.PARTIAL_SUFFIX))
        self.assertFalse(list((self.dest / "sub").glob("*.partial")))

    def test_download_logs_cleans_up_partial_on_failure(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]

        def fake_run(command, **kwargs):
            Path(command[-1]).write_bytes(b"12")
            return mock.Mock(returncode=1, stderr="Permission denied")

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run), mock.patch.object(
            sys, "stderr", io.StringIO()
        ):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs)

        self.assertEqual(failed, 1)
        self.assertFalse((self.dest / "a.wpilog").exists())
        self.assertFalse((self.dest / "a.wpilog.partial").exists())

    def test_download_logs_counts_locked_destination_without_raising(self):
        logs = [
            ("/home/lvuser/logs/a.wpilog", "a.wpilog", 4),
            ("/home/lvuser/logs/b.wpilog", "b.wpilog", 4),
        ]
        real_replace = os.replace

        def fake_run(command, **kwargs):
            Path(command[-1]).write_bytes(b"1234")
            return mock.Mock(returncode=0, stderr="")

        def fake_replace(source, destination):
            if Path(destination).name == "a.wpilog":
                raise PermissionError(13, "file in use")
            return real_replace(source, destination)

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run), mock.patch.object(
            pull.os, "replace", side_effect=fake_replace
        ), mock.patch.object(sys, "stderr", io.StringIO()):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs)

        # The locked file is counted as failed; the next file still lands.
        self.assertEqual(failed, 1)
        self.assertFalse((self.dest / "a.wpilog").exists())
        self.assertFalse((self.dest / "a.wpilog.partial").exists())
        self.assertEqual((self.dest / "b.wpilog").read_bytes(), b"1234")

    def test_download_logs_skips_when_run_budget_is_spent(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]
        with mock.patch.object(pull.subprocess, "run") as run, mock.patch.object(sys, "stderr", io.StringIO()):
            failed = pull.download_logs(
                "lvuser@10.3.60.2", self.dest, logs, deadline=pull.time.monotonic() - 1
            )

        self.assertEqual(failed, 1)
        run.assert_not_called()

    def test_download_logs_caps_scp_timeout_to_remaining_budget(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]
        seen_timeouts = []

        def fake_run(command, **kwargs):
            seen_timeouts.append(kwargs["timeout"])
            Path(command[-1]).write_bytes(b"1234")
            return mock.Mock(returncode=0, stderr="")

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run):
            failed = pull.download_logs(
                "lvuser@10.3.60.2", self.dest, logs, deadline=pull.time.monotonic() + 30
            )

        self.assertEqual(failed, 0)
        self.assertLessEqual(seen_timeouts[0], 30)
        self.assertGreater(seen_timeouts[0], pull.MIN_SCP_SECONDS)

    def test_host_is_passed_to_ssh_helpers(self):
        seen_hosts = []

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            seen_hosts.append(host)
            return []

        with mock.patch.object(pull, "ssh_ready", return_value=(True, "")) as ssh_ready, mock.patch.object(
            pull, "find_recent_logs", side_effect=fake_find
        ):
            self.run_main("--force", "--host", "lvuser@10.9.9.9")

        self.assertEqual(ssh_ready.call_args.args[0], "lvuser@10.9.9.9")
        self.assertEqual(set(seen_hosts), {"lvuser@10.9.9.9"})


if __name__ == "__main__":
    unittest.main()
