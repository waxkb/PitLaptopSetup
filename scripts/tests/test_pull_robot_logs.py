"""Tests for pull_robot_logs.py — guards, SSH check, fetch hand-off, and logging.

No real network or SSH is used: the reachability probe is tested against local loopback
sockets and the SSH/scp helpers are mocked.
"""

import argparse
import contextlib
import io
import os
import socket
import subprocess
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

    def test_probe_tcp_true_for_listening_port(self):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
            server.bind(("127.0.0.1", 0))
            server.listen(1)
            self.assertTrue(
                pull.probe_tcp("127.0.0.1", server.getsockname()[1], timeout=0.5)
            )

    def test_local_address_for_uses_loopback_route(self):
        self.assertEqual(pull.local_address_for("127.0.0.1", 22), "127.0.0.1")

    def test_local_address_for_returns_none_when_socket_fails(self):
        with mock.patch.object(pull.socket, "socket", side_effect=OSError("no route")):
            self.assertIsNone(pull.local_address_for("10.3.60.2", 22))

    def test_interface_media_type_returns_none_off_windows(self):
        with mock.patch.object(sys, "platform", "linux"), mock.patch.object(
            pull.subprocess, "run"
        ) as run:
            self.assertIsNone(pull.interface_media_type("10.3.60.5"))

        run.assert_not_called()

    def test_interface_media_type_parses_powershell_output(self):
        completed = mock.Mock(stdout="802.3|802.3\n")
        with mock.patch.object(sys, "platform", "win32"), mock.patch.object(
            pull.subprocess, "run", return_value=completed
        ) as run:
            media = pull.interface_media_type("10.3.60.5")

        self.assertEqual(media, "802.3|802.3")
        command = run.call_args.args[0]
        self.assertEqual(command[0], "powershell.exe")
        self.assertIn("PIT_PROBE_ADDRESS", command[-1])
        self.assertNotIn("10.3.60.5", command[-1])
        self.assertEqual(run.call_args.kwargs["timeout"], 15)
        self.assertEqual(run.call_args.kwargs["env"]["PIT_PROBE_ADDRESS"], "10.3.60.5")

    def test_interface_media_type_returns_none_on_empty_output(self):
        completed = mock.Mock(stdout="  \n")
        with mock.patch.object(sys, "platform", "win32"), mock.patch.object(
            pull.subprocess, "run", return_value=completed
        ):
            self.assertIsNone(pull.interface_media_type("10.3.60.5"))

    def test_interface_media_type_returns_none_when_powershell_fails(self):
        errors = [
            OSError("powershell missing"),
            pull.subprocess.TimeoutExpired("powershell.exe", 15),
        ]
        for error in errors:
            with self.subTest(error=type(error).__name__), mock.patch.object(
                sys, "platform", "win32"
            ), mock.patch.object(pull.subprocess, "run", side_effect=error):
                self.assertIsNone(pull.interface_media_type("10.3.60.5"))

    def test_discard_file_removes_existing_and_ignores_missing(self):
        partial = Path(self.temp_dir.name) / "a.wpilog.partial"
        partial.write_bytes(b"partial")

        pull.discard_file(partial)
        self.assertFalse(partial.exists())

        pull.discard_file(partial)  # missing file is ignored

    # ── logging ──────────────────────────────────────────────────────────────

    def test_logger_appends_timestamped_line_to_file_and_stdout(self):
        log_path = Path(self.temp_dir.name) / "nested" / "logs" / "run.log"
        logger = pull.Logger(log_path)
        stdout = io.StringIO()

        with mock.patch.object(sys, "stdout", stdout):
            logger("hello", "WARN")

        contents = log_path.read_text(encoding="utf-8")
        self.assertEqual(stdout.getvalue(), contents)
        self.assertRegex(
            contents, r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \[WARN\] hello\n$"
        )

    def test_logger_reports_write_errors_without_raising(self):
        bad_log_path = Path(self.temp_dir.name) / "logdir"
        bad_log_path.mkdir()
        logger = pull.Logger(bad_log_path)
        stdout = io.StringIO()
        stderr = io.StringIO()

        with mock.patch.object(sys, "stdout", stdout), mock.patch.object(sys, "stderr", stderr):
            logger("oops")

        self.assertIn("oops", stdout.getvalue())
        self.assertIn("Could not write to log", stderr.getvalue())

    def test_logger_trims_large_log_to_newest_lines(self):
        old_lines = [f"old-{index:02d} payload\n" for index in range(20)]
        self.log_path.write_bytes("".join(old_lines).encode("utf-8"))
        logger = pull.Logger(self.log_path)

        with mock.patch.object(pull, "MAX_LOG_BYTES", 100), mock.patch.object(
            pull, "LOG_TRIM_KEEP_BYTES", 60
        ), mock.patch.object(sys, "stdout", io.StringIO()):
            logger("newest line")

        content = self.log_path.read_text(encoding="utf-8")
        lines = content.splitlines()
        self.assertGreaterEqual(len(lines), 2)
        self.assertTrue(lines[-1].endswith("[INFO] newest line"))
        self.assertTrue(all(line.startswith("old-") for line in lines[:-1]))
        self.assertNotIn("old-00", content)
        self.assertFalse(self.log_path.with_name(self.log_path.name + ".tmp").exists())

    def test_logger_trim_keeps_tail_without_newline(self):
        self.log_path.write_bytes(b"x" * 30)
        logger = pull.Logger(self.log_path)

        with mock.patch.object(pull, "MAX_LOG_BYTES", 20), mock.patch.object(
            pull, "LOG_TRIM_KEEP_BYTES", 10
        ), mock.patch.object(sys, "stdout", io.StringIO()):
            logger("newest line")

        content = self.log_path.read_text(encoding="utf-8")
        self.assertTrue(content.startswith("x" * 10))
        self.assertFalse(content.startswith("x" * 11))
        self.assertIn("newest line", content)

    def test_logger_trim_is_best_effort_on_replacement_error(self):
        self.log_path.write_bytes(b"x" * 30)
        logger = pull.Logger(self.log_path)

        with mock.patch.object(pull, "MAX_LOG_BYTES", 20), mock.patch.object(
            pull, "LOG_TRIM_KEEP_BYTES", 10
        ), mock.patch.object(
            pull.os, "replace", side_effect=PermissionError("locked")
        ), mock.patch.object(sys, "stdout", io.StringIO()):
            logger("after trim failure")

        content = self.log_path.read_text(encoding="utf-8")
        self.assertIn("after trim failure", content)
        self.assertIn("x" * 30, content)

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

    def test_tether_check_fails_closed_when_local_address_unknown(self):
        entries = []
        with mock.patch.object(pull, "local_address_for", return_value=None), mock.patch.object(
            pull, "interface_media_type"
        ) as interface_media_type:
            wired = pull.tether_check(
                "10.3.60.2", 22, lambda message, level="INFO": entries.append((level, message))
            )

        self.assertFalse(wired)
        interface_media_type.assert_not_called()
        self.assertTrue(any("Could not determine the local address" in message for _, message in entries))
        self.assertEqual(entries[0][0], "WARN")

    def test_tether_check_rejects_unrecognised_adapter_type(self):
        entries = []
        with mock.patch.object(pull, "local_address_for", return_value="10.3.60.5"), mock.patch.object(
            pull, "interface_media_type", return_value="UnknownMedia|Foo"
        ):
            wired = pull.tether_check(
                "10.3.60.2", 22, lambda message, level="INFO": entries.append((level, message))
            )

        self.assertFalse(wired)
        self.assertEqual(entries[0][0], "WARN")
        self.assertIn("Unrecognised adapter type 'UnknownMedia|Foo'", entries[0][1])
        self.assertIn("--allow-wireless", entries[0][1])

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
        for bad in ("0", "-1", "nan", "inf", "abc", ""):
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

    # ── SSH options and ssh_ready ────────────────────────────────────────────

    def test_build_ssh_options_defaults_and_identity(self):
        default_options = pull.build_ssh_options()
        self.assertEqual(default_options, pull.SSH_OPTIONS)
        self.assertIsNot(default_options, pull.SSH_OPTIONS)

        key_path = Path(self.temp_dir.name) / "roborio"
        options = pull.build_ssh_options(key_path)
        self.assertEqual(options[: len(pull.SSH_OPTIONS)], pull.SSH_OPTIONS)
        self.assertEqual(
            options[len(pull.SSH_OPTIONS) :],
            ["-o", "IdentitiesOnly=yes", "-i", str(key_path)],
        )
        self.assertNotIn("-i", pull.SSH_OPTIONS)

    def test_ssh_ready_runs_ssh_and_reports_success(self):
        completed = mock.Mock(returncode=0, stderr="")
        with mock.patch.object(pull.subprocess, "run", return_value=completed) as run:
            ready, error_text = pull.ssh_ready("lvuser@10.3.60.2")

        self.assertEqual((ready, error_text), (True, ""))
        command = run.call_args.args[0]
        self.assertEqual(command, ["ssh", *pull.SSH_OPTIONS, "lvuser@10.3.60.2", "true"])
        self.assertEqual(run.call_args.kwargs["timeout"], pull.SSH_COMMAND_TIMEOUT_SECONDS)

    def test_ssh_ready_reports_remote_failure_stderr(self):
        completed = mock.Mock(returncode=255, stderr=" Host key verification failed \n")
        with mock.patch.object(pull.subprocess, "run", return_value=completed):
            ready, error_text = pull.ssh_ready("lvuser@10.3.60.2")

        self.assertFalse(ready)
        self.assertEqual(error_text, "Host key verification failed")

    def test_ssh_ready_passes_custom_options(self):
        options = [*pull.SSH_OPTIONS, "-o", "IdentitiesOnly=yes", "-i", "/keys/roborio"]
        completed = mock.Mock(returncode=0, stderr="")
        with mock.patch.object(pull.subprocess, "run", return_value=completed) as run:
            pull.ssh_ready("lvuser@10.3.60.2", options)

        self.assertEqual(
            run.call_args.args[0],
            ["ssh", *options, "lvuser@10.3.60.2", "true"],
        )

    def test_ssh_ready_reports_timeout(self):
        timeout = pull.subprocess.TimeoutExpired("ssh", pull.SSH_COMMAND_TIMEOUT_SECONDS)
        with mock.patch.object(pull.subprocess, "run", side_effect=timeout):
            ready, error_text = pull.ssh_ready("lvuser@10.3.60.2")

        self.assertFalse(ready)
        self.assertEqual(
            error_text, f"ssh timed out after {pull.SSH_COMMAND_TIMEOUT_SECONDS} s"
        )

    # ── find_recent_logs and collect_recent_logs ─────────────────────────────

    def test_find_recent_logs_parses_entries_and_ignores_noise(self):
        stdout = "\n".join(
            [
                "/home/lvuser/logs/a.wpilog|123",
                "/home/lvuser/logs/sub/b.hoot|456",
                "/home/lvuser/logs/name|with|pipe.wpilog|789",
                "/other/x.wpilog|10",
                "/home/lvuser/logs/bad|size",
                "",
            ]
        )
        completed = mock.Mock(returncode=0, stdout=stdout, stderr="")
        with mock.patch.object(pull.subprocess, "run", return_value=completed) as run:
            logs = pull.find_recent_logs("lvuser@10.3.60.2", "/home/lvuser/logs", 90)

        self.assertEqual(
            logs,
            [
                ("/home/lvuser/logs/a.wpilog", "a.wpilog", 123),
                ("/home/lvuser/logs/sub/b.hoot", "sub/b.hoot", 456),
                ("/home/lvuser/logs/name|with|pipe.wpilog", "name|with|pipe.wpilog", 789),
            ],
        )
        command = run.call_args.args[0]
        self.assertEqual(command[0], "ssh")
        self.assertEqual(command[-2], "lvuser@10.3.60.2")
        self.assertIn("-maxdepth 3", command[-1])
        self.assertIn("-mmin -90", command[-1])
        self.assertIn("-name '*.wpilog'", command[-1])
        self.assertIn("-name '*.hoot'", command[-1])

    def test_find_recent_logs_strips_trailing_slash_from_remote_dir(self):
        completed = mock.Mock(returncode=0, stdout="/U/a.wpilog|5\n", stderr="")
        with mock.patch.object(pull.subprocess, "run", return_value=completed):
            logs = pull.find_recent_logs("lvuser@10.3.60.2", "/U/", 60)

        self.assertEqual(logs, [("/U/a.wpilog", "a.wpilog", 5)])

    def test_find_recent_logs_returns_none_on_nonzero_exit(self):
        completed = mock.Mock(returncode=2, stdout="", stderr="")
        with mock.patch.object(pull.subprocess, "run", return_value=completed):
            self.assertIsNone(pull.find_recent_logs("lvuser@10.3.60.2", "/U", 60))

    def test_find_recent_logs_returns_none_on_timeout(self):
        timeout = pull.subprocess.TimeoutExpired("ssh", pull.FIND_TIMEOUT_SECONDS)
        with mock.patch.object(pull.subprocess, "run", side_effect=timeout):
            self.assertIsNone(pull.find_recent_logs("lvuser@10.3.60.2", "/U", 60))

    def test_find_recent_logs_passes_custom_ssh_options(self):
        options = [*pull.SSH_OPTIONS, "-i", "/keys/roborio"]
        completed = mock.Mock(returncode=0, stdout="", stderr="")
        with mock.patch.object(pull.subprocess, "run", return_value=completed) as run:
            pull.find_recent_logs("lvuser@10.3.60.2", "/U", 60, options)

        command = run.call_args.args[0]
        self.assertEqual(command[: len(options) + 1], ["ssh", *options])

    def test_collect_recent_logs_merges_sources_with_roborio_winning(self):
        robo_logs = [
            ("/home/lvuser/logs/same.wpilog", "same.wpilog", 10),
            ("/home/lvuser/logs/only-robo.hoot", "only-robo.hoot", 20),
        ]
        usb_logs = [
            ("/U/same.wpilog", "same.wpilog", 99),
            ("/U/usb/only-usb.wpilog", "usb/only-usb.wpilog", 30),
        ]
        calls = []
        entries = []

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            calls.append((host, remote_dir, lookback_minutes, ssh_options))
            return robo_logs if remote_dir == pull.ROBORIO_LOG_DIR else usb_logs

        with mock.patch.object(pull, "find_recent_logs", side_effect=fake_find):
            recent = pull.collect_recent_logs(
                "lvuser@10.3.60.2",
                2,
                lambda message, level="INFO": entries.append((level, message)),
                ssh_options=["-i", "/key"],
            )

        self.assertEqual(
            recent,
            {
                "same.wpilog": robo_logs[0],
                "only-robo.hoot": robo_logs[1],
                "usb/only-usb.wpilog": usb_logs[1],
            },
        )
        self.assertEqual(
            [call[1] for call in calls], [pull.ROBORIO_LOG_DIR, pull.ROBORIO_USB_LOG_DIR]
        )
        self.assertTrue(all(call[2] == 120 for call in calls))
        self.assertTrue(all(call[3] == ["-i", "/key"] for call in calls))
        self.assertTrue(any("Found 2 log(s)" in message for _, message in entries))

    def test_collect_recent_logs_clamps_lookback_to_one_minute(self):
        seen_minutes = []

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            seen_minutes.append(lookback_minutes)
            return []

        with mock.patch.object(pull, "find_recent_logs", side_effect=fake_find):
            pull.collect_recent_logs("lvuser@10.3.60.2", 0.001, lambda *args, **kwargs: None)

        self.assertEqual(seen_minutes, [1, 1])

    # ── download_logs edge cases ─────────────────────────────────────────────

    def test_download_logs_reports_missing_scp_binary(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]
        self.dest.mkdir(parents=True)
        partial = self.dest / "a.wpilog.partial"
        partial.write_bytes(b"stale")
        stderr = io.StringIO()
        error = FileNotFoundError(2, "No such file or directory", "scp")

        with mock.patch.object(pull.subprocess, "run", side_effect=error), mock.patch.object(
            sys, "stderr", stderr
        ):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs)

        self.assertEqual(failed, 1)
        self.assertIn("could not run scp", stderr.getvalue())
        self.assertFalse(partial.exists())

    def test_download_logs_handles_scp_timeout(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]
        stderr = io.StringIO()

        def fake_run(command, **kwargs):
            Path(command[-1]).write_bytes(b"12")
            raise pull.subprocess.TimeoutExpired(command, kwargs["timeout"])

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run), mock.patch.object(
            sys, "stderr", stderr
        ):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs)

        self.assertEqual(failed, 1)
        self.assertIn(f"timed out after {pull.SCP_TIMEOUT_SECONDS} s", stderr.getvalue())
        self.assertFalse((self.dest / "a.wpilog").exists())
        self.assertFalse((self.dest / "a.wpilog.partial").exists())

    def test_download_logs_falls_back_to_exit_code_without_stderr(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]
        stderr = io.StringIO()

        def fake_run(command, **kwargs):
            Path(command[-1]).write_bytes(b"12")
            return mock.Mock(returncode=2, stderr="")

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run), mock.patch.object(
            sys, "stderr", stderr
        ):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs)

        self.assertEqual(failed, 1)
        self.assertIn("exit code 2", stderr.getvalue())
        self.assertFalse((self.dest / "a.wpilog.partial").exists())

    def test_download_logs_passes_ssh_options_and_unquoted_source(self):
        logs = [("/home/lvuser/logs/sub/a.wpilog", "sub/a.wpilog", 4)]
        options = [*pull.SSH_OPTIONS, "-o", "IdentitiesOnly=yes", "-i", "/keys/roborio"]
        seen_commands = []

        def fake_run(command, **kwargs):
            seen_commands.append(command)
            Path(command[-1]).write_bytes(b"1234")
            return mock.Mock(returncode=0, stderr="")

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run):
            failed = pull.download_logs("lvuser@10.3.60.2", self.dest, logs, options)

        self.assertEqual(failed, 0)
        partial = self.dest / "sub" / "a.wpilog.partial"
        self.assertEqual(
            seen_commands[0],
            [
                "scp",
                *options,
                "lvuser@10.3.60.2:/home/lvuser/logs/sub/a.wpilog",
                str(partial),
            ],
        )

    def test_download_logs_caps_timeout_to_scp_limit_with_large_budget(self):
        logs = [("/home/lvuser/logs/a.wpilog", "a.wpilog", 4)]
        seen_timeouts = []

        def fake_run(command, **kwargs):
            seen_timeouts.append(kwargs["timeout"])
            Path(command[-1]).write_bytes(b"1234")
            return mock.Mock(returncode=0, stderr="")

        with mock.patch.object(pull.subprocess, "run", side_effect=fake_run):
            failed = pull.download_logs(
                "lvuser@10.3.60.2",
                self.dest,
                logs,
                deadline=pull.time.monotonic() + 3600,
            )

        self.assertEqual(failed, 0)
        self.assertEqual(seen_timeouts[0], pull.SCP_TIMEOUT_SECONDS)

    # ── run/main integration and CLI ─────────────────────────────────────────

    def test_missing_identity_file_fails_after_robot_is_reachable(self):
        missing_key = Path(self.temp_dir.name) / "missing-key"
        with mock.patch.object(pull, "probe_tcp", return_value=True), mock.patch.object(
            pull, "tether_check"
        ) as tether_check, mock.patch.object(pull, "ssh_ready") as ssh_ready:
            exit_code, log_text = self.run_main("--identity-file", str(missing_key))

        self.assertEqual(exit_code, pull.EXIT_FAILURE)
        self.assertIn(f"Identity file not found: {missing_key}", log_text)
        tether_check.assert_not_called()
        ssh_ready.assert_not_called()

    def test_missing_identity_file_is_quiet_when_robot_unreachable(self):
        port = closed_local_port()
        missing_key = Path(self.temp_dir.name) / "missing-key"
        exit_code, log_text = self.run_main(
            "--host",
            "lvuser@127.0.0.1",
            "--port",
            str(port),
            "--probe-timeout",
            "0.5",
            "--identity-file",
            str(missing_key),
        )

        self.assertEqual(exit_code, pull.EXIT_OK)
        self.assertIn("not on the robot network. Nothing to do.", log_text)
        self.assertNotIn("Identity file not found", log_text)

    def test_identity_file_is_passed_to_ssh_and_find_options(self):
        key_path = Path(self.temp_dir.name) / "roborio"
        key_path.write_text("dummy-key", encoding="utf-8")
        captured_find_options = []

        def fake_find(host, remote_dir, lookback_minutes, ssh_options=None):
            captured_find_options.append(ssh_options)
            return []

        with mock.patch.object(
            pull, "ssh_ready", return_value=(True, "")
        ) as ssh_ready, mock.patch.object(pull, "find_recent_logs", side_effect=fake_find):
            exit_code, _ = self.run_main("--force", "--identity-file", str(key_path))

        self.assertEqual(exit_code, pull.EXIT_OK)
        options = ssh_ready.call_args.args[1]
        self.assertIn("IdentitiesOnly=yes", options)
        self.assertEqual(options[options.index("-i") + 1], str(key_path))
        self.assertEqual(captured_find_options, [options, options])

    def test_force_skips_tether_check(self):
        with mock.patch.object(pull, "probe_tcp") as probe_tcp, mock.patch.object(
            pull, "tether_check"
        ) as tether_check, mock.patch.object(
            pull, "ssh_ready", return_value=(True, "")
        ), mock.patch.object(pull, "find_recent_logs", return_value=None):
            exit_code, _ = self.run_main("--force")

        self.assertEqual(exit_code, pull.EXIT_OK)
        probe_tcp.assert_not_called()
        tether_check.assert_not_called()

    def test_main_logs_start_and_arguments(self):
        with mock.patch.object(pull, "run", return_value=pull.EXIT_OK) as run:
            exit_code, log_text = self.run_main()

        self.assertEqual(exit_code, pull.EXIT_OK)
        self.assertIn("=== robot-log-pull start", log_text)
        self.assertIn("Args: host=lvuser@10.3.60.2 hours=48 dest=", log_text)
        self.assertIn("dry_run=False force=False allow_wireless=False", log_text)
        args = run.call_args.args[0]
        self.assertEqual(args.hours, pull.DEFAULT_LOOKBACK_HOURS)
        self.assertIsNone(args.identity_file)

    def test_main_logs_unhandled_exception_and_returns_failure(self):
        with mock.patch.object(pull, "run", side_effect=RuntimeError("boom")):
            exit_code, log_text = self.run_main("--force")

        self.assertEqual(exit_code, pull.EXIT_FAILURE)
        self.assertIn("Unhandled error: boom", log_text)
        self.assertIn("robot-log-pull end (exit 1)", log_text)

    def test_script_entry_point_help(self):
        script_path = Path(__file__).resolve().parent.parent / "pull_robot_logs.py"
        result = subprocess.run(
            [sys.executable, str(script_path), "--help"],
            capture_output=True,
            text=True,
            timeout=30,
        )

        self.assertEqual(result.returncode, 0)
        self.assertIn("--allow-wireless", result.stdout)
        self.assertIn("--identity-file", result.stdout)


if __name__ == "__main__":
    unittest.main()
