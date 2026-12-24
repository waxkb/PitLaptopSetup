# Pit Laptop Setup

Setup for the pit laptops. Two things, both sharing the folder `C:\RobotLogs`:

| Part | What it does | Where the setup lives |
|---|---|---|
| **1. Robot log pull** | Automatically pulls recent roboRIO `.wpilog` / `.hoot` logs over SSH into `C:\RobotLogs` whenever the laptop is tethered to the robot over Ethernet (wired-only — never over the robot's radio). | [docs/RobotLogPull.md](docs/RobotLogPull.md) |
| **2. USB log sharing** | Syncs `C:\RobotLogs` with a USB stick on insert (both directions) and ejects it, to move logs between laptops. | This README |

Every laptop runs both: logs pulled over SSH land in `C:\RobotLogs`, and the next stick
insertion carries them to another laptop.

---

## One-shot installer (both parts at once)

`install-pit-laptop.cmd` (repo root) runs `scripts/install-all.ps1`, which sets up both
parts in one guided pass. Clone the repo onto the laptop's disk first (not a USB stick —
the scheduled tasks embed the repo path).

```
install-pit-laptop.cmd        # double-click: prompts for UAC, then walks through everything
```

or from an elevated PowerShell prompt:

```powershell
cd C:\PitLaptopSetup
.\scripts\install-all.ps1
```

What it does, in order:

1. **Prerequisites** — admin, Python 3 (auto-detected, pinned in the task), Windows
   OpenSSH client (installs the `OpenSSH.Client` capability if missing), repo files.
2. **Shared log folder** — creates `C:\RobotLogs`.
3. **Robot SSH key** — tests non-interactive login; if that is not set up yet, pauses so
   you can tether the robot ("press Enter when tethered"), picks an unprotected SSH key
   (an existing `id_ed25519`/`id_rsa` without a passphrase, or creates a dedicated
   `~/.ssh/pit_laptop_ed25519` and pins it in the task with `-IdentityFile`), seeds
   `known_hosts`, offers to remove a stale entry when the roboRIO's host key changed (after
   a re-image), appends the public key to `/home/lvuser/.ssh/authorized_keys` once in one
   `ssh` call (which may ask for the lvuser password), then re-tests.
4. **USB stick** — reuses the stick already configured in `UsbLogSync`, or uses
   `-VendorProductId`/`-SerialNumber`, or prompts **"Insert the USB log stick now"** and
   reads its VID/PID and serial from PnP (it also waits for the drive letter and creates
   the exchange folder on the stick).
5. **Scheduled tasks** — registers `PullRobotLogs` and `UsbLogSync`. Tasks whose
   configuration already matches are left alone (unless `-Force`); disabled tasks are
   re-enabled.
6. **Verify** — both tasks exist and are enabled, the robot pull worker runs with
   `-DryRun`, and the USB worker runs once with `-CopyOnly` (syncs both ways, does not
   eject).

Re-running is safe: existing configuration is reused, the SSH key step is skipped when
passwordless login already works, and nothing is re-registered when it already matches.

| Switch | Meaning |
|---|---|
| `-DryRun` | Print every planned action and change nothing (read-only probes; no admin needed; never prompts — an unknown USB stick is reported as "would prompt", and a missing Python/OpenSSH as a plan line). |
| `-Uninstall` | Remove both scheduled tasks; logs and folders are left alone. |
| `-Force` | Re-register both tasks even when they are already configured. |
| `-VendorProductId`, `-SerialNumber` | Configure the stick without the insert prompt (e.g. `-VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890'`). |
| `-LocalLogRoot`, `-StickFolder`, `-Hours`, `-RepeatMinutes`, `-PythonExe`, `-RunAsUser` | Passed through to the two tasks (defaults match the sections below). `-LocalLogRoot` must be an absolute path, `-StickFolder` a single folder name, `-Hours` greater than 0. |

Preview on any machine (no changes, no prompts):

```powershell
.\scripts\install-all.ps1 -DryRun
```

`-RunAsUser` must be the logged-on interactive user: the robot pull needs that user's
SSH key and `known_hosts`, and the USB Shell eject verb needs an interactive desktop.
`-RunAsUser SYSTEM` is rejected by `install-all.ps1`; to run only `UsbLogSync` as SYSTEM
(no user logged on), register it directly with
`scripts\install-usb-log-sync-task.ps1 -RunAsUser SYSTEM` (see Troubleshooting).

When passing arguments through `install-pit-laptop.cmd`, use double quotes
(`-VendorProductId "VID_0781&PID_5583"`); in a PowerShell prompt single quotes work too.
The two parts are still documented step by step below if you want to see, or redo, one of
them by hand.

---

## Part 1 — Automatic robot log pull

The robot pull setup lives in [`docs/RobotLogPull.md`](docs/RobotLogPull.md). Short version:

```powershell
# One-time: prove non-interactive SSH to the robot works while tethered
ssh lvuser@10.3.60.2 true

# Register the scheduled task (elevated) - pulls when tethered, skips otherwise
cd C:\PitLaptopSetup
.\scripts\install-pull-robot-logs-task.ps1

# Try it by hand
python scripts\pull_robot_logs.py --dry-run
```

Files:

```
scripts/
  pull_robot_logs.py              # the worker: reachability guard -> tether guard -> SSH -> fetch
  pull-robot-logs.ps1             # Task Scheduler wrapper (finds Python)
  install-pull-robot-logs-task.ps1# registers the PullRobotLogs task
scripts/tests/
  test_pull_robot_logs.py         # unit tests for pull_robot_logs.py (guards, fetch, logging, CLI)
  PitCommon.Tests.ps1             # Pester tests for scripts/lib/PitCommon.ps1
  UsbLogSync.Tests.ps1            # Pester tests for usb-log-sync.ps1 (sync rules, eject, exit codes)
  PullRobotLogs.Tests.ps1         # Pester tests for pull-robot-logs.ps1 (argument forwarding, logging)
  InstallTasks.Tests.ps1          # Pester tests for the two install-*-task.ps1 scripts (-DryRun)
  InstallAll.Tests.ps1            # Pester tests for the install-all.ps1 helpers
  TestHelpers.ps1                 # shared Pester test helpers
```

Run the unit tests from the repo root.

The Python tests run on any OS with Python 3:

```powershell
python -m unittest discover -s scripts/tests
```

The PowerShell tests are Pester tests. They need Pester 5 or later and run on any OS with
PowerShell 7 (or Windows PowerShell 5.1). Nothing Windows-specific is required: the disks, CIM/PnP
queries, COM eject verb, Task Scheduler cmdlets and native commands are mocked or stubbed, and no
scheduled task is registered, no USB stick is touched and no robot is contacted.

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path scripts/tests"
# Windows PowerShell instead of pwsh:
# powershell -NoProfile -Command "Invoke-Pester -Path scripts\tests"
```

Windows PowerShell 5.1 ships Pester 3.x, which cannot run these files - install Pester 5+ once
(`Install-Module Pester -Scope CurrentUser`) if that is the shell you use.

---

## Part 2 — USB log sharing

Shares log files (AdvantageKit `.wpilog` and Phoenix `.hoot`) between laptops with **one specific USB stick**.

Plug the stick into a laptop and its logs are copied onto the stick; plug it into the next laptop and those logs appear in that laptop's log folder. Then the stick is ejected safely so it can be pulled out right away.

It uses Windows' own plumbing — no third-party software, no service, no tray icon:

| Piece | Role |
|---|---|
| **Event Viewer** (System log, `Microsoft-Windows-UserPnp`, Event ID `20001`) | Windows logs a "device install requested" event every time a USB device is attached. That event is the signal. |
| **Task Scheduler** ("On an event" trigger) | Turns that log entry into running a script. |
| **`scripts/usb-log-sync.ps1`** | Decides whether the stick is *yours* (USB VID/PID + serial), waits for the volume to be mounted, syncs the logs both ways, flushes and ejects. |
| **`scripts/install-usb-log-sync-task.ps1`** | Optional helper that registers the scheduled task for you (otherwise do it once in the Task Scheduler GUI, see below). |

> **Why the script has to check the drive:** Windows cannot filter the hotplug event by which device was plugged in, and the event fires for keyboards, mice, hubs, everything. So the task runs on *every* USB arrival and the script exits almost immediately (exit code 0, a couple of lines in the log) unless the attached disk matches your configured VID/PID/serial — and, even then, only if PnP reports that the disk *just* arrived (within `-ArrivalGraceSeconds`, 120 s by default). Without that second check, plugging in a mouse while your stick sits in the laptop would sync and eject the stick.

---

## Contents

```
README.md
install-pit-laptop.cmd           # double-click wrapper: UAC elevation -> scripts\install-all.ps1
scripts/
  install-all.ps1               # one-shot guided installer for both parts
  lib/
    PitCommon.ps1                # shared helpers dot-sourced by installer, workers and wrapper
  usb-log-sync.ps1              # the worker: match stick -> sync logs both ways -> eject
  install-usb-log-sync-task.ps1 # registers the UsbLogSync task (optional, one-shot)
  pull_robot_logs.py            # robot log pull worker (see docs/RobotLogPull.md)
  pull-robot-logs.ps1           # robot log pull Task Scheduler wrapper
  install-pull-robot-logs-task.ps1 # registers the PullRobotLogs task
  tests/
    test_pull_robot_logs.py     # unit tests for pull_robot_logs.py
    PitCommon.Tests.ps1         # Pester tests for lib/PitCommon.ps1
    UsbLogSync.Tests.ps1        # Pester tests for usb-log-sync.ps1
    PullRobotLogs.Tests.ps1     # Pester tests for pull-robot-logs.ps1
    InstallTasks.Tests.ps1      # Pester tests for the install-*-task.ps1 scripts
    InstallAll.Tests.ps1        # Pester tests for install-all.ps1
    TestHelpers.ps1             # shared Pester test helpers
docs/
  RobotLogPull.md               # setup for automatic robot log pull
```

---

## How the sync works

The stick carries a single exchange folder (`-StickFolder`, default `RobotLogs` at the root of the stick). The laptop side is a local log folder (`-LocalLogRoot`, default `C:\RobotLogs`) — point it at the `logs` folder of whatever project produced the logs.

For every `.wpilog` / `.hoot` file found on either side, matched by relative path:

| Situation | Result |
|---|---|
| Only on the stick | Copied to the laptop — logged as `Pulled: ...` |
| Only on the laptop | Copied to the stick — logged as `Pushed: ...` |
| On both, same size and timestamp (±3 s) | Skipped — logged as `Skip (identical): ...` |
| On both, different | The newer `LastWriteTimeUtc` wins (copied over the older copy) |

The stick can be used in any order: laptop A pushes its logs and picks up whatever was already there; laptop B does the same; both end up with the union of the logs. Relative paths are preserved, existing files are never deleted, and every file that is opened is closed before the eject.

---

## Prerequisites

- Windows 10 or 11, PowerShell 5.1 (built in).
- Administrator rights once, to register the scheduled task (and to test-run it elevated if you want).
- A destination folder for the shared logs (default `C:\RobotLogs`, created on demand).
- Write access for the account the task runs as.

Nothing in `scripts/` needs to be in a special location. This README assumes the repo lives at `C:\PitLaptopSetup`, so the worker script is `C:\PitLaptopSetup\scripts\usb-log-sync.ps1`.

---

## Step 1 — Find your USB stick's hardware ID

The script identifies the stick by its **USB vendor/product ID** (`VID_xxxx&PID_xxxx`) and, ideally, its **serial number**. Two identical flash drives share a VID/PID, so the serial is what tells them apart.

Plug the stick in, then in PowerShell:

```powershell
Get-CimInstance Win32_DiskDrive |
    Select-Object Index, Model, InterfaceType, PNPDeviceID, SerialNumber
```

Most USB sticks report `InterfaceType` `USB` and a `USBSTOR\...` `PNPDeviceID`. USB 3.x
sticks that enumerate through the UASP stack report `InterfaceType` `SCSI` with a `SCSI\...`
ID instead — the worker walks the PnP parent chain to the USB device node, so both kinds
are matched; just find the right row here.

Example output:

```
Index Model                    PNPDeviceID                                              SerialNumber
----- -----                    -----------                                              ------------
    2 SanDisk Ultra USB Device  USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C530001234567890 4C530001234567890
```

- **Vendor/product ID** — either form works:
  - `VID_0781&PID_5583` — the **parent USB device**'s hardware ID (what Device Manager shows under the disk's *Properties* → *Details* → *Hardware Ids*; the script matches the parent node of the disk). To read it from PowerShell:

    ```powershell
    Get-PnpDeviceProperty -InstanceId 'USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C530001234567890' `
        -KeyName 'DEVPKEY_Device_Parent' | Select-Object -ExpandProperty Data
    # -> USB\VID_0781&PID_5583\4C530001234567890
    ```

  - `VEN_SANDISK&PROD_ULTRA` — the fragment shown right in the `PNPDeviceID` column above.
- **Serial** — the `SerialNumber` column (or the part after the last `\` of `PNPDeviceID`). Spaces are ignored by the script.

You will pass these as `-VendorProductId` and `-SerialNumber`.

> Leave `-SerialNumber` out and **any** drive of that model will be used as the exchange stick. Fine for a dedicated "data stick", risky otherwise.

---

## Step 2 — Find the USB arrival event in Event Viewer

Open **Event Viewer** → **Windows Logs** → **System**, and look at what gets logged when you plug the stick in. The usual event is:

- **Log:** System
- **Provider (Source):** `Microsoft-Windows-UserPnp` (shown as *UserPnp* in the Source column)
- **Event ID:** `20001`
- **Message:** "Device install requested" — with the device instance ID (`USB\VID_0781&PID_5583\...`) in the details.

Confirm it on *your* machine (and find out what your stick logs) before wiring the trigger:

```powershell
# Show recent System events that mention a USB VID, newest first
Get-WinEvent -LogName System -MaxEvents 300 |
    Where-Object { $_.Message -match 'VID_' } |
    Select-Object TimeCreated, Id, ProviderName, @{
        n = 'Device'; e = { if ($_.Message -match 'USB\\VID_[^\s"]+') { $Matches[0] } }
    } |
    Format-Table -AutoSize | Out-String -Width 200
```

Then verify the canonical arrival event exists and view its XML (which is where the device ID you matched in Step 1 lives):

```powershell
Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 20001 } -MaxEvents 3 |
    Format-List TimeCreated, ProviderName, Message

# XML of the newest one, to see the raw fields
(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 20001 } -MaxEvents 1).ToXml()
```

Note the values you get back:

- `ProviderName` — becomes `-EventProvider` if it is not `Microsoft-Windows-UserPnp`.
- `Id` — becomes `-EventId` if your stick logs something else (some USB storage stacks log `20003` or a Kernel-PnP event; the script does not care which event the task fires on, only that the task fires when *some* USB arrives).

To test the script without waiting for a hotplug, you can just run it by hand (Step 3).

---

## Step 3 — Try the script by hand first

Do this before touching Task Scheduler. Put a couple of `.wpilog` files in your local log folder (or on the stick's `RobotLogs` folder). Open an elevated PowerShell prompt:

```powershell
cd C:\PitLaptopSetup

# 1) Dry-ish run: sync both ways, nothing ejected, verbose log on the console
.\scripts\usb-log-sync.ps1 `
    -VendorProductId 'VID_0781&PID_5583' `
    -SerialNumber    '4C530001234567890' `
    -LocalLogRoot    'C:\RobotLogs' `
    -LogPath         'C:\Users\Public\usb-log-sync-test.log' `
    -CopyOnly

# 2) Full run: sync then eject
.\scripts\usb-log-sync.ps1 `
    -VendorProductId 'VID_0781&PID_5583' `
    -SerialNumber    '4C530001234567890' `
    -LocalLogRoot    'C:\RobotLogs' `
    -LogPath         'C:\Users\Public\usb-log-sync-test.log'
```

Expected result: the log shows `Matched USB disk #...`, `Pulled: ...` / `Pushed: ...`, `Sync summary: ...`, then `Drive E: disappeared - eject confirmed.`

If the stick is not attached the script logs `No matching USB volume became ready within 60 s. Nothing to do.` and exits 0 — that is the correct behavior for "not our stick", not an error.

Area of the stick that is used: `E:\RobotLogs` (created on first run). Anything else on the stick is left alone. The local side is `-LocalLogRoot` (created on first run). Only `.wpilog` and `.hoot` files are considered, on both sides.

> **Handles:** the script closes every file it opens, then calls `Write-VolumeCache` (needs elevation) and asks the Shell to eject. If *another* program sits on a file on the stick, the eject can fail — the script retries for `-EjectTimeoutSeconds` (default 30) and then falls back to `mountvol <letter>: /p`. A failure is logged and returns exit code 1.

---

## Step 4 — Create the scheduled task

You have two options. Pick one.

### Option A — one command with the helper script (recommended)

From an elevated PowerShell prompt:

```powershell
cd C:\PitLaptopSetup

.\scripts\install-usb-log-sync-task.ps1 `
    -VendorProductId 'VID_0781&PID_5583' `
    -SerialNumber    '4C530001234567890' `
    -LocalLogRoot    'C:\RobotLogs' `
    -LogPath         'C:\ProgramData\UsbLogSync\usb-log-sync.log'
```

It prints the full task XML it registered; re-run with `-Force` to replace an existing `UsbLogSync` task. Optional switches: `-TaskName`, `-StickFolder`, `-EventLog`, `-EventProvider`, `-EventId`, `-RunAsUser` (use `SYSTEM` only if the machine must work with nobody logged in — see Troubleshooting), `-ScriptPath`, and the worker's own knobs passed straight through: `-MountTimeoutSeconds`, `-EjectTimeoutSeconds`, `-ArrivalGraceSeconds`, `-CopyOnly`, `-EjectOnly`. Add `-DryRun` to print the generated task XML and exit without registering anything (no admin needed — handy for checking the XML first).

### Option B — Task Scheduler GUI, click by click

Open **Task Scheduler** → **Task Scheduler Library** → **Create Task…** (not *Create Basic Task*).

**General** tab
- Name: `UsbLogSync`
- Security options: **Run only when user is logged on** ← required for the Shell "Eject" verb to work. (Choosing "whether user is logged on or not" makes ejection rely on the mountvol fallback and usually breaks it at the lock screen.)
- **Run with highest privileges** (lets the script flush the write cache and use `mountvol /p`).

**Triggers** tab → **New…**
- Begin the task: **On an event**
- Settings: **Custom** → **New Event Filter…**
  - **XML** tab → tick **Edit query manually** → paste:

    ```xml
    <QueryList>
      <Query Id="0" Path="System">
        <Select Path="System">*[System[Provider[@Name='Microsoft-Windows-UserPnp'] and EventID=20001]]</Select>
      </Query>
    </QueryList>
    ```

    (If `Get-WinEvent` in Step 2 returned a different provider name or ID, change them here — the XML tab needs the raw provider name, not the friendly "Source" label from the Basic tab.)
- Advanced settings: **Delay task for: 5 seconds** — gives Windows time to finish mounting the volume before the script starts looking for it.
- Enabled, OK.

**Actions** tab → **New…**
- Action: **Start a program**
- Program/script: `powershell.exe`
- Add arguments (single line):

  ```
  -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\PitLaptopSetup\scripts\usb-log-sync.ps1" -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890' -LocalLogRoot 'C:\RobotLogs' -StickFolder 'RobotLogs' -LogPath 'C:\ProgramData\UsbLogSync\usb-log-sync.log'
  ```

- Start in (optional): `C:\PitLaptopSetup\scripts`

**Conditions** tab
- Untick **Start the task only if the computer is on AC power** (otherwise nothing happens on battery).

**Settings** tab
- Allow task to be run on demand ✔
- If the task is already running: **Do not start a new instance** (overlapping hotplugs don't stomp on each other).
- Stop the task if it runs longer than: **10 minutes**.

Click OK, sign out/in (or just plug the stick) — the task takes effect immediately.

### Option C — one-line schtasks alternative

```cmd
schtasks /create /tn UsbLogSync /sc onevent /ec System ^
  /mo "*[System[Provider[@Name='Microsoft-Windows-UserPnp'] and EventID=20001]]" ^
  /tr "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"C:\PitLaptopSetup\scripts\usb-log-sync.ps1\" -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890' -LocalLogRoot 'C:\RobotLogs' -StickFolder 'RobotLogs' -LogPath 'C:\ProgramData\UsbLogSync\usb-log-sync.log'" ^
  /ru "%USERDOMAIN%\%USERNAME%" /rl HIGHEST /f
```

No delay and no "ignore new instance" policy this way — fine for a quick test, prefer A or B for the real thing.

### Exported task XML (for reference)

The helper script registers this shape; you can also save it as `usb-log-sync-task.xml` and use **Action → Import Task…** in Task Scheduler:

```xml
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Runs usb-log-sync.ps1 when Microsoft-Windows-UserPnp event 20001 appears in the System log. Syncs log files between this computer and the matching USB stick, then ejects it.</Description>
    <Author>DOMAIN\User</Author>
  </RegistrationInfo>
  <Triggers>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-UserPnp'] and EventID=20001]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
      <Delay>PT5S</Delay>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>DOMAIN\User</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>false</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>powershell.exe</Command>
      <Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\PitLaptopSetup\scripts\usb-log-sync.ps1" -VendorProductId 'VID_0781&amp;PID_5583' -SerialNumber '4C530001234567890' -LocalLogRoot 'C:\RobotLogs' -StickFolder 'RobotLogs' -LogPath 'C:\ProgramData\UsbLogSync\usb-log-sync.log'</Arguments>
    </Exec>
  </Actions>
</Task>
```

---

## Step 5 — Verify it in Event Viewer

### Did the task run?

**Event Viewer** → **Applications and Services Logs** → **Microsoft** → **Windows** → **TaskScheduler** → **Operational**. Look for:

| Event ID | Meaning |
|---|---|
| 106 | Task registered / created |
| 100 | Task started |
| 102 | Task completed (includes the exit code) |
| 129 / 201 | Task action started / completed |
| 203 | Action failed to start (bad path, bad arguments) |
| 332 | Task could not start for the stated reason (e.g. user not logged on) |

Or from PowerShell:

```powershell
Get-ScheduledTask -TaskName UsbLogSync | Get-ScheduledTaskInfo |
    Format-List LastRunTime, LastTaskResult, NextRunTime, NumberOfMissedRuns

# TaskScheduler operational log, most recent 20 entries
Get-WinEvent -LogName 'Microsoft-Windows-TaskScheduler/Operational' -MaxEvents 20 |
    Select-Object TimeCreated, Id, LevelDisplayName, Message | Format-Table -Wrap
```

`LastTaskResult` / exit code `0` means success (including "stick not present, nothing to do"); `1` means the sync or eject failed.

### Did the script do the right thing?

The script writes a timestamped line per step to `-LogPath` (default `C:\ProgramData\UsbLogSync\usb-log-sync.log`):

```
2026-01-14 09:12:44 [INFO] === usb-log-sync start (PID 8124) ===
2026-01-14 09:12:44 [INFO] Args: VID/PID='VID_0781&PID_5583' Serial='4C530001234567890' LocalLogRoot='C:\RobotLogs' ...
2026-01-14 09:12:46 [INFO] Matched USB disk #2: SanDisk Ultra USB Device [USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C530001234567890]
2026-01-14 09:12:47 [INFO] Target volume: E: (MYSTICK) Size=31250000000 FileSystem=exFAT
2026-01-14 09:12:47 [INFO] Pulled: 2026-01-13_18-22-05.wpilog (4821003 bytes)
2026-01-14 09:12:47 [INFO] Skip (identical): 2026-01-12_09-01-11.wpilog
2026-01-14 09:12:48 [INFO] Pushed: 2026-01-14_09-15-30.hoot (812340 bytes)
2026-01-14 09:12:48 [INFO] Sync summary: 1 pulled, 1 pushed, 1 skipped, 0 failed, 5633343 bytes.
2026-01-14 09:12:48 [INFO] Flushed write cache for E:.
2026-01-14 09:12:49 [INFO] Sent Shell 'Eject' verb to E:.
2026-01-14 09:12:51 [INFO] Drive E: disappeared - eject confirmed.
2026-01-14 09:12:51 [INFO] === usb-log-sync end (exit 0) ===
```

You can also see the same arrival event in the **System** log that the trigger listened for, and a task-start record in **TaskScheduler/Operational** milliseconds later.

### Eject evidence

- Explorer: the drive disappears from **This PC**.
- `Get-PSDrive` no longer lists the letter.
- Device Manager: the disk device disappears (the USB device is removed, not just dismounted).
- Event Viewer System log: a `Kernel-PnP` / `UserPnp` removal event around the same second.

---

## Troubleshooting

**The task never fires.**
- Check the trigger's provider name. Task Scheduler's XML subscription wants the raw provider name (`Microsoft-Windows-UserPnp`); if your machine's event came from another provider, use what `Get-WinEvent` printed in Step 2.
- Open **TaskScheduler/Operational** and look for event 203/332 — they say why the task didn't start.
- Run the event query by hand to prove the subscription matches:
  ```powershell
  Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-UserPnp'; Id=20001 } -MaxEvents 3
  ```
- Make sure the task is **Enabled** and you are the same user that's logged on (an `InteractiveToken` task does not run at the sign-in screen).
- Quick check that the action itself works: `Start-ScheduledTask -TaskName UsbLogSync` with the stick plugged in.

**Task runs, but the script says "No matching USB volume became ready".**
- The drive letter hadn't been assigned yet: raise the event trigger delay (5 s → 10 s) or `-MountTimeoutSeconds` (default 60).
- VID/PID or serial mismatch: compare the log's `Args:` line with Step 1 output. Serial comparison ignores spaces and case but nothing else. Some cheap bridges report an empty serial — in that case omit `-SerialNumber`.
- The log says `Ignoring disk #N: it arrived ... outside the 120 s arrival window`. The stick was already attached before the event that started the task — this is the guard that stops unrelated hotplugs from ejecting a stick that is already in. Replug the stick, or raise `-ArrivalGraceSeconds` (0 disables the check). `Could not determine when disk #N arrived` means `DEVPKEY_Device_LastArrivalDate` isn't available on this Windows build; the script then falls back to the old behaviour.
- The volume is mounted as RAW/unformatted, or only has unallocated space: the script logs `no usable filesystem` and refuses to touch it (by design).

**The stick matched but nothing was synced.**
- There were no `.wpilog` / `.hoot` files in `-LocalLogRoot` or on the stick's `RobotLogs` folder. Check that `-LocalLogRoot` points at the folder where your logs actually live.
- Files were already on both sides with the same size and timestamp → logged as `Skip (identical)`.
- A file exists on both sides with different content: the newer one wins and overwrites the older one on the other side. If neither side looks right, check the two timestamps.
- Check the log for `Failed to sync ...` lines; permissions on `-LocalLogRoot` or a write-protected stick are the usual culprit. **A failed copy is not silent:** the script then logs `Not ejecting E: because at least one file failed to sync`, leaves the drive mounted so you can retry, and exits `1`. Task Scheduler's `LastTaskResult` shows the failure too.
- `-EjectOnly` was passed by mistake, or the drive is the system drive (logged and skipped on purpose).

**Eject fails / the drive stays mounted.**
- The log says `Shell eject threw` or `still mounted after ... s; trying mountvol /p`, then `Could not eject`.
- Something has a handle open on the drive: close Explorer windows showing it, antivirus scans, or `Sync`-style utilities. `Resource Monitor` → **CPU** → **Associated Handles** (search for the letter) finds it; Sysinternals `handle.exe E:\` also works.
- "Safe Removal" for USB hard disks often lacks the Shell *Eject* verb; the `mountvol /p` fallback handles that but **requires elevation** — hence "Run with highest privileges".
- On a non-English Windows the verb name is localized ("Auswerfen", "Éjecter", "弹出", ...). The script knows the common ones and falls back to a substring match; when it still finds nothing it logs every verb name it saw (`verbs seen: ...`) so you can add yours to `Get-EjectVerb`.
- Running the task as `SYSTEM` or "whether user is logged on or not" removes the interactive desktop that the Shell verb needs; use the mountvol fallback or stay with the logged-on user.
- Removing power to the device physically (a USB hub with per-port power switching) is out of scope for Windows APIs.

**It works at my desk but not on the laptop / on battery.**
- Conditions tab: untick "Start the task only if the computer is on AC power".
- Untick "Start the task only if the computer is idle" (it isn't set by default here).
- If the machine sleeps on insertion, `StartWhenAvailable` won't help for a missed trigger; the task will run on the next matching event instead.

**Multiple drives / repeated runs.**
- `MultipleInstancesPolicy: IgnoreNew` means a second insertion while the first sync is still running is skipped. If that matters, use `-SerialNumber` to keep drives distinct and keep the timeout generous but bounded.
- Windows can emit several USB events for one insertion (hub, disk, volume). The script is idempotent: files already on both sides with the same size/timestamp are skipped, and once ejected the volume is gone so later runs find nothing.

**I need this to work when nobody is logged in.**
- For the USB sync: register the `UsbLogSync` task as `SYSTEM` (`install-usb-log-sync-task.ps1 -RunAsUser SYSTEM`; the helper sets `LogonType` to `ServiceAccount`). Copying and `mountvol /p` work; the Shell eject verb does not, so the log will show the fallback path. Accept that the drive is dismounted but may still be powered. `install-all.ps1` rejects `-RunAsUser SYSTEM` because the robot pull needs the logged-on user's SSH key.
- The robot pull (`PullRobotLogs`) cannot run as `SYSTEM`: unattended SSH uses the SSH key and `known_hosts` from the running account's profile, and the helper rejects `SYSTEM`. It runs as the logged-on interactive user, so it is active whenever that user is logged on (including at the lock screen).

**Windows shows "This device is currently in use" dialog on eject.**
- That is the Shell's own prompt, usually triggered by an open Explorer window on the drive. The task runs with `-NonInteractive` so it won't hang on the dialog; the fallback handles it. Close Explorer windows on removable drives habitually.

---

## Reference

### Worker script parameters (`scripts/usb-log-sync.ps1`)

| Parameter | Required | Default | Meaning |
|---|---|---|---|
| `-VendorProductId` | yes | — | USB `VID_xxxx&PID_xxxx` fragment matched against the disk's `PNPDeviceID`. |
| `-SerialNumber` | no | `''` | Matched against disk serial (spaces/case ignored). Omit to match any drive of that model. |
| `-LocalLogRoot` | no | `C:\RobotLogs` | Local folder holding the logs to share. Relative paths from the stick's exchange folder are preserved underneath it. Created on first match, not on every hotplug. |
| `-StickFolder` | no | `RobotLogs` | Folder name at the root of the stick used as the exchange area. Created on first match. Nothing outside it is touched. |
| `-LogPath` | no | `%ProgramData%\UsbLogSync\usb-log-sync.log` | Timestamped log. |
| `-MountTimeoutSeconds` | no | `60` | How long to wait for a matching volume to be mounted and ready. |
| `-EjectTimeoutSeconds` | no | `30` | How long to wait for the drive to disappear after the eject request. |
| `-ArrivalGraceSeconds` | no | `120` | Ignore a matching disk that PnP says arrived longer ago than this, so unrelated hotplugs cannot eject a stick that was already attached. `0` disables the check. |
| `-CopyOnly` | no | off | Sync and leave the drive mounted. |
| `-EjectOnly` | no | off | Skip the sync and just eject. |

Exit codes: `0` success or "not our stick"; `1` sync/eject/unhandled failure. If any file fails to copy the drive is **not** ejected and the exit code is `1` (even with `-CopyOnly`). `-CopyOnly` and `-EjectOnly` together are rejected.

### Trigger reference

| Item | Value |
|---|---|
| Log | `System` |
| Provider | `Microsoft-Windows-UserPnp` |
| Event ID | `20001` |
| Suggested trigger delay | 5 seconds |
| Task name | `UsbLogSync` |
| Account | Logged-on user, `HighestAvailable` (`InteractiveToken`) |
| Settings | Ignore new instances; 10-minute limit; allowed on battery |

### Useful commands

```powershell
# Re-register after changing the stick configuration
.\scripts\install-usb-log-sync-task.ps1 -VendorProductId 'VID_xxxx&PID_xxxx' -SerialNumber 'SERIAL' -Force

# Inspect the registered task
Get-ScheduledTask -TaskName UsbLogSync | Format-List *
schtasks /query /tn UsbLogSync /xml

# Run it now (stick plugged in), then check the result
Start-ScheduledTask -TaskName UsbLogSync
Get-ScheduledTaskInfo -TaskName UsbLogSync

# Disable / remove
Disable-ScheduledTask -TaskName UsbLogSync
Unregister-ScheduledTask -TaskName UsbLogSync -Confirm:$false

# Tail the log in a second window while testing
Get-Content 'C:\ProgramData\UsbLogSync\usb-log-sync.log' -Wait -Tail 20
```

---

## Notes and limitations

- The script refuses to operate on the drive Windows booted from, whatever its hardware ID.
- Only disks that PnP reports as having arrived within `-ArrivalGraceSeconds` are acted on. That check needs `Get-PnpDeviceProperty` and `DEVPKEY_Device_LastArrivalDate`; if either is missing the script logs a warning and behaves as if the check were off.
- Only `.wpilog` and `.hoot` files anywhere under `-LocalLogRoot` and `<stick>:\<StickFolder>` (subfolders included, relative paths preserved) are considered. Everything else on either side is left alone, and nothing is ever deleted.
- The tree walks are done by hand and skip every reparse point — file or directory — because PowerShell 5.1's `Get-ChildItem -Recurse` follows junctions/symlinks and a crafted stick could otherwise point the walk at `C:\`.
- The sync is a plain `Copy-Item` per file with no retry. If a copy fails part-way, the partial destination file is removed so the next insertion retries it cleanly (instead of the fresh timestamp making the half-written copy look "newer"). If you need atomicity, copy to `*.partial` and rename.
- The "identical" check compares size and a ±3 s timestamp window (FAT32 stores 2 s resolution, exFAT rounds), so a byte-identical file is skipped even though its ticks differ.
- The task runs as whichever account registered it; `-LocalLogRoot` and `-LogPath` must be writable by that account.
- `UsbLogSync` has only the USB-arrival event trigger, no logon trigger: a stick left inserted across a reboot/logon is processed on the next plug-in, not at logon. (The 120 s arrival window intentionally ignores sticks that were already attached.)
- The timestamped logs (`usb-log-sync.log`, `robot-log-pull.log`) are capped: once a log passes ~2 MB it is trimmed to its newest lines (~1 MB / last 2000 lines) on the next write.
- All device matching is by VID/PID/serial only — no mounting by label, no volume GUIDs, no encryption or BitLocker handling.
