# Automatic Robot Log Pull

Pulls recent `.wpilog` / `.hoot` logs off the roboRIO over SSH into `C:\RobotLogs`
**automatically whenever a laptop is tethered to the robot over Ethernet** (the pit
systems-check setup), with no manual step. Pulls are **wired-only**: connecting through
the robot's Wi-Fi radio (field) does not pull logs.

Once the logs are in `C:\RobotLogs` they can be carried to another laptop on a USB stick
using the USB log sync in this repo (`scripts/usb-log-sync.ps1`, see the main
[README](../README.md)) — both tools share the same local log folder.

Pieces (all in `scripts/`):

| Piece | Role |
|---|---|
| `scripts/pull_robot_logs.py` | The worker. Reachability guard → tether guard → SSH check → fetch recent logs into `-Dest`. |
| `scripts/pull-robot-logs.ps1` | Windows wrapper for Task Scheduler; finds Python and runs the worker, logging failures to the same file. |
| `scripts/install-pull-robot-logs-task.ps1` | Optional helper that registers the `PullRobotLogs` scheduled task (otherwise create it once in Task Scheduler). |
| `scripts/lib/PitCommon.ps1` | Shared PowerShell helpers (Python/OpenSSH lookup, `Invoke-Native`, log trimming) dot-sourced by the installer, wrapper and workers. |

---

## How it decides to pull

The scheduled task fires on **any** network change and repeatedly after logon, so the worker
must be cheap and quiet when the laptop is not at the robot — and must never pull logs over
the robot's radio:

1. **Reachability guard** — TCP connect to `10.3.60.2:22` with a 2.5 s timeout. If it fails,
   the script logs one line (`Robot 10.3.60.2 not reachable on port 22; not on the robot
   network. Nothing to do.`) and exits `0`. This is the normal outcome at home/on office
   Wi-Fi and is not an error.
2. **Tether guard (wired-only)** — the robot can be reached two ways: the pit Ethernet tether
   and the robot's radio (Wi-Fi). Systems checks happen on the tether, and pulling
   multi-megabyte logs over the radio (especially at an event) is not wanted, so the script
   works out which local adapter the route to the robot uses (`Get-NetIPAddress` /
   `Get-NetAdapter`) and only continues when that adapter is wired (`802.3`). Wireless
   (`802.11`), unidentified adapters, or a failed lookup all skip the pull and exit `0`
   (`Robot is reachable over a wireless adapter (...); skipping pull.`). Override for a
   manual pull with `--allow-wireless`, or `--force` to skip both guards.
3. **SSH check** — `ssh -o BatchMode=yes ... lvuser@10.3.60.2 true`. A failure here is a
   real problem (missing key, unknown host key) → logged as `ERROR`, exit `1`.
4. **Fetch** — searches `/home/lvuser/logs` and the roboRIO's USB log directory (`/U`) for
   logs modified in the last `--hours` (default 48), skips files already present in
   `-Dest` with the same size, and scp's the rest into `-Dest` preserving subfolders. Each
   file is downloaded to `<name>.partial` and renamed into place only when scp succeeds, so
   the USB log sync never sees a half-written log. Running it repeatedly is free —
   already-downloaded files are skipped, so the repeat trigger (every 5 minutes) does
   nothing until a new log appears.

Every `ssh`/`scp` call has a timeout (ssh check 20 s, directory search 60 s, scp 300 s per
file), and the whole run keeps to an 8-minute budget under Task Scheduler's 10-minute limit:
each scp is capped to whatever time is left of the budget, and a log that no longer fits is
reported as failed (exit `1`) and picked up again on the next run, like any other failed
download. A wedged robot or a stalled transfer therefore fails the run cleanly instead of
being killed mid-transfer.

Note: pull is read-only on the robot; it only lists and scp's files. It does not install
anything on the roboRIO and does not touch the robot's USB stick.

---

## Trigger setup

The installer registers one task with two triggers:

| Trigger | Why |
|---|---|
| **On an event**: `Microsoft-Windows-NetworkProfile/Operational`, provider `Microsoft-Windows-NetworkProfile`, Event ID `10000` ("network connected"), 5 s delay | Fires the moment a network comes up (Ethernet tether plugged in, or Wi-Fi joined). The tether guard inside the script makes radio joins a no-op. |
| **At log on**, repeating every 5 minutes (`-RepeatMinutes`) | Safety net: catches the laptop already being tethered at logon, or a missed network-profile event. Exits instantly when the robot is unreachable or not wired. |

Task settings: `IgnoreNew` (a slow pull is never overlapped by the next repeat),
10-minute limit, allowed on battery, no AC/idle requirement, runs as the logged-on user
(`InteractiveToken`, `HighestAvailable`) so the SSH key in that user's profile is used.
Because of that it only runs while that user is logged on, and `-RunAsUser SYSTEM` is
rejected: unattended SSH needs the key and `known_hosts` from the user's profile.

---

## One-time setup per laptop

1. **SSH key + known_hosts.** The task runs unattended, so `ssh` must not prompt. With the
   laptop tethered to the robot:

   ```powershell
   # Seed known_hosts and prove non-interactive login works
   ssh lvuser@10.3.60.2 true
   ```

   If that asks for a password, copy your public key to the roboRIO (`ssh-copy-id` from a
   shell, or append to `/home/lvuser/.ssh/authorized_keys`), then re-test until it returns
   silently. `ssh-keyscan 10.3.60.2 >> $env:USERPROFILE\.ssh\known_hosts` can pre-seed the
   host key without an interactive prompt.

   `install-all.ps1` does all of this for you: it prefers an existing unprotected
   `~/.ssh/id_ed25519` or `id_rsa`, otherwise creates a dedicated
   `~/.ssh/pit_laptop_ed25519` (empty passphrase) and pins it in the task with
   `-IdentityFile` (the worker then passes `-o IdentitiesOnly=yes -i <key>` to ssh/scp). A
   default key that is passphrase-protected is skipped, because ssh would prompt and hang
   the task. If the roboRIO was re-imaged its host key changed and `ssh` reports a host key
   failure: the installer detects that and offers to remove the stale entry
   (`ssh-keygen -R 10.3.60.2`) and record the new one. By hand:

   ```powershell
   ssh-keygen -R 10.3.60.2
   ssh-keyscan 10.3.60.2 >> $env:USERPROFILE\.ssh\known_hosts
   ```

2. **Python 3** available as `python`, `python3`, or via the `py` launcher (WPILib installs
   include one; otherwise install Python 3). The wrapper auto-detects, or pass `-PythonExe`.
   The Windows OpenSSH client (`ssh` and `scp`, built into Windows 10/11) must be on `PATH`.

3. **Register the task** from an elevated PowerShell prompt in this repo:

   ```powershell
   cd C:\PitLaptopSetup
   .\scripts\install-pull-robot-logs-task.ps1
   ```

   Useful switches: `-Hours 24` (lookback window, must be > 0), `-Dest 'C:\RobotLogs'`
   (where logs land — keep it equal to the USB sync's `-LocalLogRoot`), `-RepeatMinutes 5`,
   `-PythonExe 'C:\Python312\python.exe'`, `-IdentityFile 'C:\Users\me\.ssh\pit_laptop_ed25519'`
   (pin a specific key), `-Force` (replace an existing task), `-DryRun` (print what would be
   registered without registering), `-NoLogonTrigger` / `-NoNetworkTrigger` (single trigger),
   `-TaskName`, `-LogPath`, `-RunAsUser` (the logged-on interactive user; `SYSTEM` is
   rejected).

---

## Verify

Run the worker by hand first (from this repo):

```powershell
cd C:\PitLaptopSetup
python scripts\pull_robot_logs.py --dry-run        # list what would be downloaded (tethered)
python scripts\pull_robot_logs.py                  # pull for real (tethered)
python scripts\pull_robot_logs.py --allow-wireless # manual pull over the radio
python scripts\pull_robot_logs.py --force          # skip both guards
python scripts\pull_robot_logs.py --identity-file C:\Users\me\.ssh\pit_laptop_ed25519
```

- **Tethered over Ethernet**: expect `Robot reachable over wired adapter (802.3|802.3);
  tether confirmed.`, `Searching roboRIO ...`, a list of new logs, and `Downloaded N log(s)
  to C:\RobotLogs`.
- **On the robot's Wi-Fi (radio)**: expect `Robot is reachable over a wireless adapter
  (Native 802.11|Native 802.11); skipping pull. ...` and exit code `0`; no SSH/scp happens.
- **Off the robot network**: expect `Robot 10.3.60.2 not reachable on port 22; not on the
  robot network. Nothing to do.` and exit code `0`.
- **SSH broken**: expect `SSH to lvuser@10.3.60.2 failed: ...` and exit code `1`.

Then check the scheduled task:

```powershell
Get-ScheduledTask -TaskName PullRobotLogs | Format-List *
Get-ScheduledTaskInfo -TaskName PullRobotLogs | Format-List LastRunTime, LastTaskResult
Start-ScheduledTask -TaskName PullRobotLogs    # run on demand

# TaskScheduler operational log, most recent entries
Get-WinEvent -LogName 'Microsoft-Windows-TaskScheduler/Operational' -MaxEvents 20 |
    Select-Object TimeCreated, Id, LevelDisplayName, Message | Format-Table -Wrap
```

`LastTaskResult` `0` means success or "nothing to do" (off network / radio-only / no new
logs); `1` means a real failure.

Log file (written by both the Python script and the PowerShell wrapper, default
`%ProgramData%\RobotLogPull\robot-log-pull.log`), tethered case:

```
2026-01-14 18:40:12 [INFO] === robot-log-pull start (pid 9304) ===
2026-01-14 18:40:12 [INFO] Args: host=lvuser@10.3.60.2 hours=48 dest=C:\RobotLogs identity_file=None dry_run=False force=False allow_wireless=False probe_timeout=2.5
2026-01-14 18:40:12 [INFO] Robot reachable over wired adapter (802.3|802.3); tether confirmed.
2026-01-14 18:40:13 [INFO] Searching roboRIO (/home/lvuser/logs) for logs from the last 48h...
2026-01-14 18:40:14 [INFO]   Found 2 log(s)
2026-01-14 18:40:14 [INFO] Searching USB (/U) for logs from the last 48h...
2026-01-14 18:40:14 [WARN]   USB unavailable (path missing, not readable, or search timed out)
2026-01-14 18:40:14 [INFO] 1 new log(s) to download (4.2 MB), 1 already downloaded
2026-01-14 18:40:14 [INFO]   2026-01-14_18-25-00.wpilog  (4.2 MB)
2026-01-14 18:40:16 [INFO] Downloaded 1 log(s) to C:\RobotLogs
2026-01-14 18:40:16 [INFO] === robot-log-pull end (exit 0) ===
```

---

## Sharing what was pulled

Both halves of the laptop setup use the same folder by default (`C:\RobotLogs`):

- the robot log pull downloads into `-Dest` (`C:\RobotLogs`);
- the USB log sync exchanges `-LocalLogRoot` (`C:\RobotLogs`) with the stick's `RobotLogs`
  folder.

So after a systems check the logs pulled over SSH are already in the folder the next stick
insertion `Pushed` to the stick; the other laptop's stick insertion `Pulled`s them into its
own `C:\RobotLogs`. No extra configuration needed as long as both scripts keep the default
folder (or you change `-Dest` and `-LocalLogRoot` together).

---

## Reference

### `scripts/pull_robot_logs.py`

| Argument | Default | Meaning |
|---|---|---|
| `--hours` | `48` | How far back to look for logs, in hours (must be > 0). |
| `--dest` | `C:\RobotLogs` | Local folder to download into. |
| `--identity-file` | none | SSH private key to use (`-o IdentitiesOnly=yes -i <key>`); passed by the wrapper's `-IdentityFile`. |
| `--host` | `lvuser@10.3.60.2` | roboRIO SSH target. |
| `--port` | `22` | Port used for the reachability probe. |
| `--probe-timeout` | `2.5` | Seconds to wait for the probe. |
| `--log` | `%ProgramData%\RobotLogPull\robot-log-pull.log` | Timestamped log file. |
| `--dry-run` | off | List what would be downloaded and exit. |
| `--force` | off | Skip both guards (reachability and tether) and try SSH anyway. |
| `--allow-wireless` | off | Pull even when the robot is reachable over Wi-Fi/radio instead of the wired tether. |

Exit codes: `0` pulled or nothing to do (including off the robot network, or robot reachable
only over Wi-Fi); `1` SSH failure or failed download.

### Task reference

| Item | Value |
|---|---|
| Task name | `PullRobotLogs` |
| Triggers | `Microsoft-Windows-NetworkProfile/Operational` event `10000` (+5 s); at logon every 5 min |
| Action | `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\PitLaptopSetup\scripts\pull-robot-logs.ps1" -Hours 48 -Dest 'C:\RobotLogs' -LogPath '<log>' [-IdentityFile '<key>']` |
| Account | Logged-on user, `HighestAvailable` (`InteractiveToken`) |
| Settings | Ignore new instances; 10-minute limit; allowed on battery |

### Useful commands

```powershell
# Re-register after changing the lookback window, destination or Python path
.\scripts\install-pull-robot-logs-task.ps1 -Force -Hours 24 -Dest 'C:\RobotLogs'

# Disable / remove
Disable-ScheduledTask -TaskName PullRobotLogs
Unregister-ScheduledTask -TaskName PullRobotLogs -Confirm:$false

# Tail the log while testing
Get-Content "$env:ProgramData\RobotLogPull\robot-log-pull.log" -Wait -Tail 20
```

### Limitations

- The reachability guard only checks `10.3.60.2:22`; if the robot is reachable via a VPN or on a
  practice field with a different IP, pass `--host` (the tether guard still applies unless
  `--allow-wireless` / `--force`).
- The tether guard needs `Get-NetIPAddress` / `Get-NetAdapter` (built into Windows 10/11) and
  fails closed: if the adapter type cannot be determined, the pull is skipped and a warning
  is logged. Use `--allow-wireless` for a one-off manual pull in that case.
- If the laptop is tethered *and* joined to the robot's Wi-Fi at the same time, Windows picks
  the route by adapter metric; if it picks the wireless adapter the pull is skipped (safe
  direction) — unplug Wi-Fi or use `--allow-wireless`.
- Downloads are atomic (`<name>.partial` then rename), so `C:\RobotLogs` never holds a
  half-written log the USB sync could pick up. "Already downloaded" is judged by size, so
  a log that is still being written on the roboRIO is copied once and re-fetched on a later
  run when it has grown.
- The task runs as the logged-on interactive user (`InteractiveToken`) and cannot run as
  `SYSTEM` (`-RunAsUser SYSTEM` is rejected): the SSH key and `known_hosts` live in that
  user's profile, and the logon-trigger safety net only fires while the user is logged on.
- The task fires frequently by design (network change + every 5 minutes), writing one
  "not reachable" pair of lines per fire when off-network. The log is size-capped: once it
  passes ~2 MB it is trimmed to its newest ~1 MB on the next write.
