"""pull_robot_logs.py — Unattended pull of recent roboRIO logs when the laptop is tethered
to the robot over Ethernet (the pit systems-check setup).

Designed to be run on a schedule (Windows Task Scheduler, see
scripts/install-pull-robot-logs-task.ps1) or from the command line.

What it does:

  1. Reachability guard. Task Scheduler fires this on every network change and at logon, so
     the script probes the roboRIO's SSH port first and exits 0 with a single log line when
     the robot is not reachable ("not on the robot network"). This is the normal path on
     home/office Wi-Fi and must not look like an error.
  2. Tether guard. The robot is reachable two ways: the pit Ethernet tether (systems checks)
     and the robot's Wi-Fi radio (field). Multi-megabyte log pulls are not wanted over the
     radio, so the script only pulls when the route to the roboRIO leaves through a wired
     Ethernet adapter. Wireless connections are skipped with exit code 0; --allow-wireless
     or --force overrides this. Fail-closed if the adapter cannot be identified.
  3. SSH check: `ssh -o BatchMode=yes lvuser@10.3.60.2 true`. A failure here is a real
     problem (missing key, unknown host key) -> logged as ERROR, exit 1.
  4. Fetch: finds `.wpilog` / `.hoot` logs modified in the last --hours in the roboRIO's log
     directory (/home/lvuser/logs) and on its USB stick (/U), skips files already present
     in the destination with the same size, and scp's the rest into the destination folder
     preserving subfolders. Each file is written to a `.partial` name and renamed into place
     only after scp succeeds, so the USB log sync never copies a half-written file. The
     whole run stays inside a fixed time budget (well under the scheduled task's 10-minute
     kill limit), so a slow robot or a stalled transfer cannot leave the task half-done.
  5. A timestamped log file (size-capped), because a scheduled run has no console to look at.

Logs land in --dest (default C:\\RobotLogs) - the same folder the USB log-sync stick
exchanges (scripts/usb-log-sync.ps1) - so once a laptop pulls logs over SSH they can be
carried to another laptop on a USB stick.

Usage:
    python scripts/pull_robot_logs.py                        # last 48 hours
    python scripts/pull_robot_logs.py --hours 12
    python scripts/pull_robot_logs.py --dry-run              # list what would be downloaded
    python scripts/pull_robot_logs.py --force                # skip the guards (off-network/radio)
    python scripts/pull_robot_logs.py --allow-wireless       # allow pulling over the radio
    python scripts/pull_robot_logs.py --identity-file C:\\Keys\\roborio     # pin a private key
    python scripts/pull_robot_logs.py --dest D:\\Logs --log /tmp/pull.log

Exit codes:
    0 = pulled (or nothing to pull), robot not reachable, or robot only reachable over Wi-Fi
    1 = real failure (SSH refused/failed, or a download failed)
"""

import argparse
import math
import os
import socket
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

ROBORIO_HOST = "lvuser@10.3.60.2"
ROBORIO_LOG_DIR = "/home/lvuser/logs"
ROBORIO_USB_LOG_DIR = "/U"

DEFAULT_LOOKBACK_HOURS = 48
PROBE_TIMEOUT_SECONDS = 2.5
SSH_PORT = 22
SSH_CONNECT_TIMEOUT_SECONDS = 3
SSH_COMMAND_TIMEOUT_SECONDS = 20
FIND_TIMEOUT_SECONDS = 60
SCP_TIMEOUT_SECONDS = 300
# Task Scheduler kills the pull task at 10 minutes (see install-pull-robot-logs-task.ps1),
# so the whole Python run keeps to this budget; each scp is capped to what is left of it.
RUN_BUDGET_SECONDS = 480
# Do not start an scp that has less than this much of the budget left - it would only time
# out. The log is counted as failed and picked up again on the next run.
MIN_SCP_SECONDS = 5
# Phoenix writes hoot files into dated subfolders, so search a few levels deep.
MAX_SEARCH_DEPTH = 3
LOG_EXTENSIONS = ("wpilog", "hoot")
PARTIAL_SUFFIX = ".partial"
BYTES_PER_MEGABYTE = 1024 * 1024
MINUTES_PER_HOUR = 60
# Keep the append-only log from growing without bound on a machine that runs this forever.
MAX_LOG_BYTES = 2 * 1024 * 1024
LOG_TRIM_KEEP_BYTES = 1024 * 1024

EXIT_OK = 0
EXIT_FAILURE = 1

SSH_OPTIONS = ["-o", f"ConnectTimeout={SSH_CONNECT_TIMEOUT_SECONDS}", "-o", "BatchMode=yes"]

DEFAULT_DEST = Path("C:\\RobotLogs") if os.name == "nt" else Path.home() / "RobotLogs"
DEFAULT_LOG_PATH = (
    Path(os.environ.get("ProgramData", os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local" / "state"))))
    / "RobotLogPull"
    / "robot-log-pull.log"
)


class Logger:
    """Writes timestamped lines to stdout and appends them to the log file."""

    def __init__(self, log_path):
        self.log_path = Path(log_path)

    def __call__(self, message, level="INFO"):
        line = f"{datetime.now():%Y-%m-%d %H:%M:%S} [{level}] {message}"
        print(line, flush=True)
        try:
            self.log_path.parent.mkdir(parents=True, exist_ok=True)
            self._trim_if_too_large()
            with open(self.log_path, "a", encoding="utf-8") as log_file:
                log_file.write(line + "\n")
        except OSError as exc:
            print(f"Could not write to log '{self.log_path}': {exc}", file=sys.stderr)

    def _trim_if_too_large(self):
        """Keeps only the newest tail once the log passes MAX_LOG_BYTES (best effort)."""
        if not self.log_path.is_file() or self.log_path.stat().st_size <= MAX_LOG_BYTES:
            return
        try:
            with open(self.log_path, "rb") as log_file:
                log_file.seek(-LOG_TRIM_KEEP_BYTES, os.SEEK_END)
                kept = log_file.read()
            # Drop the first, probably partial, line so the kept log starts on a line boundary.
            newline = kept.find(b"\n")
            if newline != -1:
                kept = kept[newline + 1 :]
            temp_path = self.log_path.with_name(self.log_path.name + ".tmp")
            with open(temp_path, "wb") as temp_file:
                temp_file.write(kept)
            os.replace(temp_path, self.log_path)
        except OSError:
            pass


# ── Guards ───────────────────────────────────────────────────────────────────


def parse_host(host_string):
    """Splits 'user@host' into (ssh_target, address). Works without a user@ prefix."""
    _, _, address = host_string.rpartition("@")
    return host_string, address


def probe_tcp(address, port=SSH_PORT, timeout=PROBE_TIMEOUT_SECONDS):
    """True if the roboRIO's SSH port accepts a TCP connection within timeout."""
    try:
        with socket.create_connection((address, port), timeout=timeout):
            return True
    except OSError:
        return False


def local_address_for(address, port=SSH_PORT):
    """Returns the local IPv4 address the OS would use to reach address (sends no packets)."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect((address, port))
            return sock.getsockname()[0]
    except OSError:
        return None


def interface_media_type(local_address):
    """Returns "<MediaType>|<PhysicalMediaType>" for the adapter owning an IPv4 address.

    Windows-only (Get-NetAdapter via PowerShell); returns None elsewhere or when the lookup
    fails. Python's stdlib has no portable way to ask which adapter a route leaves through.
    """
    if sys.platform != "win32":
        return None

    command = (
        "$addr = Get-NetIPAddress -IPAddress $env:PIT_PROBE_ADDRESS -AddressFamily IPv4 -ErrorAction SilentlyContinue "
        "| Select-Object -First 1; "
        "if ($addr) { $adapter = Get-NetAdapter -InterfaceIndex $addr.InterfaceIndex -ErrorAction SilentlyContinue "
        "| Select-Object -First 1; if ($adapter) { \"$($adapter.MediaType)|$($adapter.PhysicalMediaType)\" } }"
    )
    try:
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command],
            capture_output=True,
            text=True,
            timeout=15,
            env=dict(os.environ, PIT_PROBE_ADDRESS=local_address),
        )
    except (OSError, subprocess.SubprocessError):
        return None
    media = result.stdout.strip()
    return media or None


def tether_check(address, port, log):
    """True only when the route to the robot leaves through a wired Ethernet adapter.

    Fail-closed: if the adapter cannot be identified the pull is skipped, so logs are never
    pulled over the robot's radio by accident. Systems checks happen on the pit tether, so
    that is the connection this automation is for.
    """
    local = local_address_for(address, port)
    if not local:
        log("Could not determine the local address used to reach the robot; skipping pull.", "WARN")
        return False

    media = interface_media_type(local)
    if media is None:
        log(
            f"Could not determine the adapter type for {local}; skipping pull so logs are not "
            "pulled over the radio. Pass --allow-wireless to override.",
            "WARN",
        )
        return False

    lowered = media.lower()
    if "802.11" in lowered or "wireless" in lowered or "wi-fi" in lowered:
        log(
            f"Robot is reachable over a wireless adapter ({media}); skipping pull. Tether via "
            "Ethernet for systems checks, or pass --allow-wireless to override."
        )
        return False
    if "802.3" in lowered or "ethernet" in lowered:
        log(f"Robot reachable over wired adapter ({media}); tether confirmed.")
        return True

    log(
        f"Unrecognised adapter type '{media}' for {local}; skipping pull. Pass --allow-wireless to override.",
        "WARN",
    )
    return False


def build_ssh_options(identity_file=None):
    """SSH options for every ssh/scp call, optionally pinning one private key."""
    options = list(SSH_OPTIONS)
    if identity_file:
        options += ["-o", "IdentitiesOnly=yes", "-i", str(identity_file)]
    return options


def ssh_ready(host, ssh_options=None):
    """Runs a trivial command over SSH to prove non-interactive login works.

    Returns (ok, error_text). BatchMode=yes means a missing key or an unknown host key
    fails immediately instead of hanging on a password/prompt in a headless task.
    """
    options = SSH_OPTIONS if ssh_options is None else ssh_options
    try:
        result = subprocess.run(
            ["ssh", *options, host, "true"],
            capture_output=True,
            text=True,
            timeout=SSH_COMMAND_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired:
        return False, f"ssh timed out after {SSH_COMMAND_TIMEOUT_SECONDS} s"
    except OSError as exc:
        return False, f"could not run ssh: {exc}"
    return result.returncode == 0, result.stderr.strip()


# ── Fetching ─────────────────────────────────────────────────────────────────


def find_recent_logs(host, remote_dir, lookback_minutes, ssh_options=None):
    """Returns [(remote_path, relative_path, size_bytes)] for recent logs under remote_dir.

    Returns None if the directory could not be searched (e.g. no USB drive), the find
    command timed out, or ssh could not be run at all.
    """
    options = SSH_OPTIONS if ssh_options is None else ssh_options
    name_filter = " -o ".join(f"-name '*.{ext}'" for ext in LOG_EXTENSIONS)
    # -H follows remote_dir itself if it is a symlink (/U -> /media/sda1)
    command = (
        f'[ -d "{remote_dir}" ] || exit 2; '
        f'find -H "{remote_dir}" -maxdepth {MAX_SEARCH_DEPTH} -type f '
        f"\\( {name_filter} \\) -mmin -{lookback_minutes} "
        "-exec stat -c '%n|%s' {} + 2>/dev/null; true"
    )
    try:
        result = subprocess.run(
            ["ssh", *options, host, command],
            capture_output=True,
            text=True,
            timeout=FIND_TIMEOUT_SECONDS,
        )
    except (subprocess.TimeoutExpired, OSError):
        return None
    if result.returncode != 0:
        return None

    prefix = remote_dir.rstrip("/") + "/"
    logs = []
    for line in result.stdout.splitlines():
        # rpartition keeps filenames containing '|' intact.
        path_text, _, size_text = line.rpartition("|")
        if not size_text.isdigit() or not path_text.startswith(prefix):
            continue
        relative_path = path_text[len(prefix) :]
        logs.append((path_text, relative_path, int(size_text)))
    return logs


def is_already_downloaded(dest_root, relative_path, size_bytes):
    local_path = Path(dest_root, *relative_path.split("/"))
    return local_path.is_file() and local_path.stat().st_size == size_bytes


def discard_file(path):
    """Removes a leftover .partial file, ignoring errors (it may already be gone)."""
    try:
        path.unlink()
    except OSError:
        pass


def download_logs(host, dest_root, logs, ssh_options=None, deadline=None):
    """SCP logs into dest_root one file at a time. Returns the number that failed.

    Each file lands as "<name>.partial" in its destination folder and is renamed into place
    only after scp succeeds. The USB log sync copies C:\\RobotLogs, so it can never pick up
    a half-written log; leftover ".partial" files never match LOG_EXTENSIONS and are ignored.

    A single file that fails (scp error, timeout, a locked destination that refuses the
    rename) is counted and cleaned up without aborting the rest of the run.

    deadline (a time.monotonic() value matching run()'s budget) caps how long a transfer
    may take: each scp gets the smaller of SCP_TIMEOUT_SECONDS and the time left, and files
    that no longer fit are counted as failed so the next run retries them.
    """
    options = SSH_OPTIONS if ssh_options is None else ssh_options
    failed_count = 0
    for remote_path, relative_path, _ in logs:
        local_path = Path(dest_root, *relative_path.split("/"))
        partial_path = local_path.with_name(local_path.name + PARTIAL_SUFFIX)
        # Deliberately unquoted: paths come from find under the fixed ASCII log
        # directories, and OpenSSH >= 9 defaults to the SFTP protocol where a
        # quoted path would be taken literally (quotes become part of the name).
        source = f"{host}:{remote_path}"

        timeout = SCP_TIMEOUT_SECONDS
        if deadline is not None:
            timeout = min(SCP_TIMEOUT_SECONDS, deadline - time.monotonic())
            if timeout < MIN_SCP_SECONDS:
                failed_count += 1
                print(
                    f"download of {relative_path} skipped: the {RUN_BUDGET_SECONDS} s run budget is spent",
                    file=sys.stderr,
                )
                continue

        error_detail = None
        try:
            local_path.parent.mkdir(parents=True, exist_ok=True)
            result = subprocess.run(
                ["scp", *options, source, str(partial_path)],
                capture_output=True,
                text=True,
                timeout=timeout,
            )
        except subprocess.TimeoutExpired:
            error_detail = f"timed out after {timeout:.0f} s"
        except OSError as exc:
            error_detail = f"could not run scp: {exc}"
        else:
            if result.returncode != 0:
                error_detail = result.stderr.strip() or f"exit code {result.returncode}"
            else:
                try:
                    os.replace(partial_path, local_path)
                except OSError as exc:
                    # Locked destination (antivirus, Explorer preview, the USB sync reading
                    # it): treat it like any other failed download, not a fatal error.
                    error_detail = f"could not move the downloaded file into place: {exc}"

        if error_detail is not None:
            failed_count += 1
            discard_file(partial_path)
            print(f"download of {relative_path} failed: {error_detail}", file=sys.stderr)
    return failed_count


def collect_recent_logs(host, hours, log, ssh_options=None):
    """Returns {relative_path: (remote_path, relative_path, size_bytes)} for both sources."""
    lookback_minutes = max(1, round(hours * MINUTES_PER_HOUR))
    recent = {}
    # Keyed by relative path so a log present on both the roboRIO and its USB drive is
    # only fetched once (roboRIO wins).
    for source_name, remote_dir in (("roboRIO", ROBORIO_LOG_DIR), ("USB", ROBORIO_USB_LOG_DIR)):
        log(f"Searching {source_name} ({remote_dir}) for logs from the last {hours:g}h...")
        logs = find_recent_logs(host, remote_dir, lookback_minutes, ssh_options)
        if logs is None:
            log(f"  {source_name} unavailable (path missing, not readable, or search timed out)", "WARN")
            continue
        log(f"  Found {len(logs)} log(s)")
        for entry in logs:
            recent.setdefault(entry[1], entry)
    return recent


def positive_hours(text):
    """argparse type for --hours: a positive, finite number of hours."""
    try:
        hours = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"invalid number of hours: {text!r}") from None
    if not math.isfinite(hours) or not hours > 0:
        raise argparse.ArgumentTypeError(f"hours must be a positive, finite number: {text!r}")
    return hours


def run(args, log):
    # One budget for everything the run does, so a slow robot or a stalled transfer cannot
    # push the process into Task Scheduler's 10-minute kill.
    deadline = time.monotonic() + RUN_BUDGET_SECONDS
    host, address = parse_host(args.host)
    dest_root = Path(args.dest)
    ssh_options = build_ssh_options(args.identity_file)

    if not args.force and not probe_tcp(address, args.port, args.probe_timeout):
        log(f"Robot {address} not reachable on port {args.port}; not on the robot network. Nothing to do.")
        return EXIT_OK

    # Checked only once the robot is (or may be) reachable, so an off-network task fire
    # still exits 0 quietly even if the key file has gone missing.
    if args.identity_file and not args.identity_file.exists():
        log(f"Identity file not found: {args.identity_file}", "ERROR")
        return EXIT_FAILURE

    if not args.force and not args.allow_wireless and not tether_check(address, args.port, log):
        return EXIT_OK

    ready, error_text = ssh_ready(host, ssh_options)
    if not ready:
        log(f"SSH to {host} failed: {error_text or 'unknown error'}", "ERROR")
        log("Check the SSH key and that the roboRIO host key is in known_hosts (see docs/RobotLogPull.md).", "ERROR")
        return EXIT_FAILURE

    recent = collect_recent_logs(host, args.hours, log, ssh_options)
    if not recent:
        log("No logs found in that window.")
        return EXIT_OK

    to_download = []
    for entry in sorted(recent.values(), key=lambda candidate: candidate[1]):
        if is_already_downloaded(dest_root, entry[1], entry[2]):
            continue
        to_download.append(entry)

    total_megabytes = sum(entry[2] for entry in to_download) / BYTES_PER_MEGABYTE
    log(
        f"{len(to_download)} new log(s) to download ({total_megabytes:.1f} MB), "
        f"{len(recent) - len(to_download)} already downloaded"
    )
    for _, relative_path, size_bytes in to_download:
        log(f"  {relative_path}  ({size_bytes / BYTES_PER_MEGABYTE:.1f} MB)")

    if args.dry_run or not to_download:
        return EXIT_OK

    failed_count = download_logs(host, dest_root, to_download, ssh_options, deadline)
    if failed_count:
        log(f"{failed_count} log(s) failed to download.", "ERROR")
        return EXIT_FAILURE

    log(f"Downloaded {len(to_download)} log(s) to {dest_root}")
    return EXIT_OK


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Pull recent roboRIO .wpilog/.hoot logs into a local folder when tethered to the robot."
    )
    parser.add_argument(
        "--hours",
        type=positive_hours,
        default=DEFAULT_LOOKBACK_HOURS,
        help=f"how far back to look, in hours (default {DEFAULT_LOOKBACK_HOURS})",
    )
    parser.add_argument(
        "--dest",
        default=str(DEFAULT_DEST),
        help=f"local folder to download into (default {DEFAULT_DEST})",
    )
    parser.add_argument(
        "--identity-file",
        type=Path,
        default=None,
        help="SSH private key to use (ssh -i ... with IdentitiesOnly=yes)",
    )
    parser.add_argument("--host", default=ROBORIO_HOST, help=f"roboRIO SSH target (default {ROBORIO_HOST})")
    parser.add_argument("--port", type=int, default=SSH_PORT, help=f"SSH port to probe (default {SSH_PORT})")
    parser.add_argument(
        "--probe-timeout",
        type=float,
        default=PROBE_TIMEOUT_SECONDS,
        help=f"seconds to wait for the SSH port probe (default {PROBE_TIMEOUT_SECONDS})",
    )
    parser.add_argument("--log", type=Path, default=DEFAULT_LOG_PATH, help="log file to append to")
    parser.add_argument("--dry-run", action="store_true", help="list logs that would be downloaded and exit")
    parser.add_argument(
        "--force",
        action="store_true",
        help="skip both guards (reachability and tether) and try SSH anyway",
    )
    parser.add_argument(
        "--allow-wireless",
        action="store_true",
        help="pull even when the robot is reachable over Wi-Fi/radio instead of the wired tether",
    )
    args = parser.parse_args(argv)

    log = Logger(args.log)
    log(f"=== robot-log-pull start (pid {os.getpid()}) ===")
    log(
        f"Args: host={args.host} hours={args.hours:g} dest={args.dest} identity_file={args.identity_file} "
        f"dry_run={args.dry_run} force={args.force} allow_wireless={args.allow_wireless} "
        f"probe_timeout={args.probe_timeout:g}"
    )

    exit_code = EXIT_FAILURE
    try:
        exit_code = run(args, log)
    except Exception as exc:  # noqa: BLE001 - the scheduled task needs a logged failure, not a traceback
        log(f"Unhandled error: {exc}", "ERROR")
        exit_code = EXIT_FAILURE
    finally:
        log(f"=== robot-log-pull end (exit {exit_code}) ===")

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
