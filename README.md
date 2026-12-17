# USB Auto-Copy and Auto-Eject

Watches for **one specific USB drive** being plugged in, copies the files you care about off it, and then ejects it safely.

It uses Windows' own plumbing — no third-party software, no service, no tray icon:

| Piece | Role |
|---|---|
| **Event Viewer** (System log, `Microsoft-Windows-UserPnp`, Event ID `20001`) | Windows logs a "device install requested" event every time a USB device is attached. That event is the signal. |
| **Task Scheduler** ("On an event" trigger) | Turns that log entry into running a script. |
| **`scripts/usb-autocopy.ps1`** | Decides whether the drive is *yours* (USB VID/PID + serial), waits for the volume to be mounted, copies files, flushes and ejects. |
| **`scripts/install-usb-autocopy-task.ps1`** | Optional helper that registers the scheduled task for you (otherwise do it once in the Task Scheduler GUI, see below). |

> **Why the script has to check the drive:** Windows cannot filter the hotplug event by which device was plugged in, and the event fires for keyboards, mice, hubs, everything. So the task runs on *every* USB arrival and the script exits almost immediately (exit code 0, a couple of lines in the log) unless the attached disk matches your configured VID/PID/serial — and, even then, only if PnP reports that the disk *just* arrived (within `-ArrivalGraceSeconds`, 120 s by default). Without that second check, plugging in a mouse while your stick sits in the laptop would copy and eject the stick.

---

## Contents

```
README.md
scripts/
  usb-autocopy.ps1              # the worker: match drive -> copy -> eject
  install-usb-autocopy-task.ps1 # registers the scheduled task (optional, one-shot)
```

---

## Prerequisites

- Windows 10 or 11, PowerShell 5.1 (built in).
- Administrator rights once, to register the scheduled task (and to test-run it elevated if you want).
- A destination folder for the copied files (default `C:\UsbCopy`, created on demand).
- Write access for the account the task runs as.

Nothing in `scripts/` needs to be in a special location. This README assumes the repo lives at `C:\PitLaptopSetup`, so the worker script is `C:\PitLaptopSetup\scripts\usb-autocopy.ps1`.

---

## Step 1 — Find your USB drive's hardware ID

The script identifies the drive by its **USB vendor/product ID** (`VID_xxxx&PID_xxxx`) and, ideally, its **serial number**. Two identical flash drives share a VID/PID, so the serial is what tells them apart.

Plug the drive in, then in PowerShell:

```powershell
Get-CimInstance Win32_DiskDrive -Filter "InterfaceType = 'USB'" |
    Select-Object Index, Model, PNPDeviceID, SerialNumber
```

Example output:

```
Index Model                    PNPDeviceID                                              SerialNumber
----- -----                    -----------                                              ------------
    2 SanDisk Ultra USB Device  USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C530001234567890 4C530001234567890
```

- **VID/PID** — from the model/PNPDeviceID. Here it is `VID_0781&PID_5583`, which you can also read straight from Device Manager: right-click the disk under *Disk drives* → *Properties* → *Details* → *Hardware Ids*.
- **Serial** — the `SerialNumber` column (or the part after the last `\` of `PNPDeviceID`). Spaces are ignored by the script.

You will pass these as `-VendorProductId` and `-SerialNumber`.

> Leave `-SerialNumber` out and **any** drive of that model will be copied and ejected. Fine for a dedicated "data stick", risky otherwise.

---

## Step 2 — Find the USB arrival event in Event Viewer

Open **Event Viewer** → **Windows Logs** → **System**, and look at what gets logged when you plug the drive in. The usual event is:

- **Log:** System
- **Provider (Source):** `Microsoft-Windows-UserPnp` (shown as *UserPnp* in the Source column)
- **Event ID:** `20001`
- **Message:** "Device install requested" — with the device instance ID (`USB\VID_0781&PID_5583\...`) in the details.

Confirm it on *your* machine (and find out what your drive logs) before wiring the trigger:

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
- `Id` — becomes `-EventId` if your drive logs something else (some USB storage stacks log `20003` or a Kernel-PnP event; the script does not care which event the task fires on, only that the task fires when *some* USB arrives).

To test the script without waiting for a hotplug, you can just run it by hand (Step 3).

---

## Step 3 — Try the script by hand first

Do this before touching Task Scheduler. Open an elevated PowerShell prompt:

```powershell
cd C:\PitLaptopSetup

# 1) Dry-ish run, copy only, nothing ejected, verbose log on the console
.\scripts\usb-autocopy.ps1 `
    -VendorProductId 'VID_0781&PID_5583' `
    -SerialNumber    '4C530001234567890' `
    -DestinationRoot 'C:\UsbCopy' `
    -LogPath         'C:\Users\Public\usb-autocopy-test.log' `
    -CopyOnly

# 2) Full run: copy then eject
.\scripts\usb-autocopy.ps1 `
    -VendorProductId 'VID_0781&PID_5583' `
    -SerialNumber    '4C530001234567890' `
    -DestinationRoot 'C:\UsbCopy' `
    -LogPath         'C:\Users\Public\usb-autocopy-test.log'
```

Expected result: the log shows `Matched USB disk #...`, `Copied: ...`, `Copy summary: ...`, then `Drive E: disappeared - eject confirmed.`

If the drive is not attached the script logs `No matching USB volume became ready within 60 s. Nothing to do.` and exits 0 — that is the correct behavior for "not my drive", not an error.

### Where the copy logic lives (placeholder)

Open `scripts/usb-autocopy.ps1` and edit **`Select-FilesToCopy`** (it is clearly marked with `PLACEHOLDER`). It receives the drive root (e.g. `E:\`) and must return file objects, e.g.:

```powershell
function Select-FilesToCopy {
    param([string]$SourceRoot)

    Get-ChildItem -LiteralPath $SourceRoot -Recurse -File |
        Where-Object { $_.Extension -in '.csv', '.xlsx', '.pdf' }
}
```

The shipped placeholder selects every `.csv`, `.xlsx` and `.txt` in the tree and logs a warning so it is obvious the default is still in place. Swap in your rule (extension filter, `LastWriteTime` cutoff, a particular subfolder, exclude `\Archive\`, etc.). `Copy-SelectedFiles` preserves the relative folder structure under `-DestinationRoot`, skips files whose size and last-write timestamp already match, and never touches the boot drive.

You can also delete the `Write-Log "Using placeholder..." 'WARN'` line once you have real logic.

> **Handles:** the script closes every file it opens, then calls `Write-VolumeCache` (needs elevation) and asks the Shell to eject. If *another* program sits on a file on the drive, the eject can fail — the script retries for `-EjectTimeoutSeconds` (default 30) and then falls back to `mountvol <letter>: /p`. A failure is logged and returns exit code 1.

---

## Step 4 — Create the scheduled task

You have two options. Pick one.

### Option A — one command with the helper script (recommended)

From an elevated PowerShell prompt:

```powershell
cd C:\PitLaptopSetup

.\scripts\install-usb-autocopy-task.ps1 `
    -VendorProductId 'VID_0781&PID_5583' `
    -SerialNumber    '4C530001234567890' `
    -DestinationRoot 'C:\UsbCopy' `
    -LogPath         'C:\ProgramData\UsbAutoCopy\usb-autocopy.log'
```

It prints the full task XML it registered; re-run with `-Force` to replace an existing `UsbAutoCopy` task. Optional switches: `-TaskName`, `-EventLog`, `-EventProvider`, `-EventId`, `-RunAsUser` (use `SYSTEM` only if the machine must work with nobody logged in — see Troubleshooting), `-ScriptPath`, and the worker's own knobs passed straight through: `-MountTimeoutSeconds`, `-EjectTimeoutSeconds`, `-ArrivalGraceSeconds`, `-CopyOnly`, `-EjectOnly`. Add `-DryRun` to print the generated task XML and exit without registering anything (no admin needed — handy for checking the XML first).

### Option B — Task Scheduler GUI, click by click

Open **Task Scheduler** → **Task Scheduler Library** → **Create Task…** (not *Create Basic Task*).

**General** tab
- Name: `UsbAutoCopy`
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
  -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\PitLaptopSetup\scripts\usb-autocopy.ps1" -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890' -DestinationRoot 'C:\UsbCopy' -LogPath 'C:\ProgramData\UsbAutoCopy\usb-autocopy.log'
  ```

- Start in (optional): `C:\PitLaptopSetup\scripts`

**Conditions** tab
- Untick **Start the task only if the computer is on AC power** (otherwise nothing happens on battery).

**Settings** tab
- Allow task to be run on demand ✔
- If the task is already running: **Do not start a new instance** (overlapping hotplugs don't stomp on each other).
- Stop the task if it runs longer than: **10 minutes**.

Click OK, sign out/in (or just plug the drive) — the task takes effect immediately.

### Option C — one-line schtasks alternative

```cmd
schtasks /create /tn UsbAutoCopy /sc onevent /ec System ^
  /mo "*[System[Provider[@Name='Microsoft-Windows-UserPnp'] and EventID=20001]]" ^
  /tr "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"C:\PitLaptopSetup\scripts\usb-autocopy.ps1\" -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890' -DestinationRoot 'C:\UsbCopy' -LogPath 'C:\ProgramData\UsbAutoCopy\usb-autocopy.log'" ^
  /ru "%USERDOMAIN%\%USERNAME%" /rl HIGHEST /f
```

No delay and no "ignore new instance" policy this way — fine for a quick test, prefer A or B for the real thing.

### Exported task XML (for reference)

The helper script registers this shape; you can also save it as `usb-autocopy-task.xml` and use **Action → Import Task…** in Task Scheduler:

```xml
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Runs usb-autocopy.ps1 when Microsoft-Windows-UserPnp event 20001 appears in the System log. Copies files from the matching USB drive and ejects it.</Description>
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
      <Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\PitLaptopSetup\scripts\usb-autocopy.ps1" -VendorProductId 'VID_0781&amp;PID_5583' -SerialNumber '4C530001234567890' -DestinationRoot 'C:\UsbCopy' -LogPath 'C:\ProgramData\UsbAutoCopy\usb-autocopy.log'</Arguments>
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
Get-ScheduledTask -TaskName UsbAutoCopy | Get-ScheduledTaskInfo |
    Format-List LastRunTime, LastTaskResult, NextRunTime, NumberOfMissedRuns

# TaskScheduler operational log, most recent 20 entries
Get-WinEvent -LogName 'Microsoft-Windows-TaskScheduler/Operational' -MaxEvents 20 |
    Select-Object TimeCreated, Id, LevelDisplayName, Message | Format-Table -Wrap
```

`LastTaskResult` / exit code `0` means success (including "drive not present, nothing to do"); `1` means the copy or eject failed.

### Did the script do the right thing?

The script writes a timestamped line per step to `-LogPath` (default `C:\ProgramData\UsbAutoCopy\usb-autocopy.log`):

```
2026-01-14 09:12:44 [INFO] === usb-autocopy start (PID 8124) ===
2026-01-14 09:12:44 [INFO] Args: VID/PID='VID_0781&PID_5583' Serial='4C530001234567890' ...
2026-01-14 09:12:46 [INFO] Matched USB disk #2: SanDisk Ultra USB Device [USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C530001234567890]
2026-01-14 09:12:47 [INFO] Target volume: E: (MYSTICK) Size=31250000000 FileSystem=exFAT
2026-01-14 09:12:47 [INFO] Selection returned 3 file(s).
2026-01-14 09:12:47 [INFO] Copied: \Exports\report.csv (18234 bytes)
2026-01-14 09:12:48 [INFO] Copy summary: 3 copied, 0 skipped, 412334 bytes.
2026-01-14 09:12:48 [INFO] Flushed write cache for E:.
2026-01-14 09:12:49 [INFO] Sent Shell 'Eject' verb to E:.
2026-01-14 09:12:51 [INFO] Drive E: disappeared - eject confirmed.
2026-01-14 09:12:51 [INFO] === usb-autocopy end (exit 0) ===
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
- Quick check that the action itself works: `Start-ScheduledTask -TaskName UsbAutoCopy` with the drive plugged in.

**Task runs, but the script says "No matching USB volume became ready".**
- The drive letter hadn't been assigned yet: raise the event trigger delay (5 s → 10 s) or `-MountTimeoutSeconds` (default 60).
- VID/PID or serial mismatch: compare the log's `Args:` line with Step 1 output. Serial comparison ignores spaces and case but nothing else. Some cheap bridges report an empty serial — in that case omit `-SerialNumber`.
- The log says `Ignoring disk #N: it arrived ... outside the 120 s arrival window`. The drive was already attached before the event that started the task — this is the guard that stops unrelated hotplugs from ejecting a stick that is already in. Replug the drive, or raise `-ArrivalGraceSeconds` (0 disables the check). `Could not determine when disk #N arrived` means `DEVPKEY_Device_LastArrivalDate` isn't available on this Windows build; the script then falls back to the old behaviour.
- The volume is mounted as RAW/unformatted, or only has unallocated space: the script logs `no usable filesystem` and refuses to touch it (by design).

**The drive matched but nothing was copied.**
- You are still on the placeholder filter (`.csv`, `.xlsx`, `.txt`). Edit `Select-FilesToCopy`.
- Files were already in the destination with the same size and timestamp → logged as `Skip (identical)`.
- Check the log for `Failed to copy ...` lines; permissions on `-DestinationRoot` are the usual culprit. **A failed copy is not silent:** the script then logs `Not ejecting E: because at least one file failed to copy`, leaves the drive mounted so you can retry, and exits `1`. Task Scheduler's `LastTaskResult` shows the failure too.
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
- `MultipleInstancesPolicy: IgnoreNew` means a second insertion while the first copy is still running is skipped. If that matters, use `-SerialNumber` to keep drives distinct and keep the timeout generous but bounded.
- Windows can emit several USB events for one insertion (hub, disk, volume). The script is idempotent: it skips files already copied with the same size/timestamp, and once ejected the volume is gone so later runs find nothing.

**I need this to work when nobody is logged in.**
- Register the task as `SYSTEM` (`-RunAsUser SYSTEM`) and set `LogonType` to `ServiceAccount` (the helper script detects `SYSTEM`). Copying and `mountvol /p` work; the Shell eject verb does not, so the log will show the fallback path. Accept that the drive is dismounted but may still be powered.

**Windows shows "This device is currently in use" dialog on eject.**
- That is the Shell's own prompt, usually triggered by an open Explorer window on the drive. The task runs with `-NonInteractive` so it won't hang on the dialog; the fallback handles it. Close Explorer windows on removable drives habitually.

---

## Reference

### Worker script parameters (`scripts/usb-autocopy.ps1`)

| Parameter | Required | Default | Meaning |
|---|---|---|---|
| `-VendorProductId` | yes | — | USB `VID_xxxx&PID_xxxx` fragment matched against the disk's `PNPDeviceID`. |
| `-SerialNumber` | no | `''` | Matched against disk serial (spaces/case ignored). Omit to match any drive of that model. |
| `-DestinationRoot` | no | `C:\UsbCopy` | Destination folder; relative paths from the drive are preserved underneath. Created on first match, not on every hotplug. |
| `-LogPath` | no | `%ProgramData%\UsbAutoCopy\usb-autocopy.log` | Timestamped log. |
| `-MountTimeoutSeconds` | no | `60` | How long to wait for a matching volume to be mounted and ready. |
| `-EjectTimeoutSeconds` | no | `30` | How long to wait for the drive to disappear after the eject request. |
| `-ArrivalGraceSeconds` | no | `120` | Ignore a matching disk that PnP says arrived longer ago than this, so unrelated hotplugs cannot eject a drive that was already attached. `0` disables the check. |
| `-CopyOnly` | no | off | Copy and leave the drive mounted. |
| `-EjectOnly` | no | off | Skip the copy and just eject. |

Exit codes: `0` success or "not my drive"; `1` copy/eject/unhandled failure. If any file fails to copy the drive is **not** ejected and the exit code is `1`. `-CopyOnly` and `-EjectOnly` together are rejected.

### Trigger reference

| Item | Value |
|---|---|
| Log | `System` |
| Provider | `Microsoft-Windows-UserPnp` |
| Event ID | `20001` |
| Suggested trigger delay | 5 seconds |
| Task name | `UsbAutoCopy` |
| Account | Logged-on user, `HighestAvailable` (`InteractiveToken`) |
| Settings | Ignore new instances; 10-minute limit; allowed on battery |

### Useful commands

```powershell
# Re-register after changing the drive configuration
.\scripts\install-usb-autocopy-task.ps1 -VendorProductId 'VID_xxxx&PID_xxxx' -SerialNumber 'SERIAL' -Force

# Inspect the registered task
Get-ScheduledTask -TaskName UsbAutoCopy | Format-List *
schtasks /query /tn UsbAutoCopy /xml

# Run it now (drive plugged in), then check the result
Start-ScheduledTask -TaskName UsbAutoCopy
Get-ScheduledTaskInfo -TaskName UsbAutoCopy

# Disable / remove
Disable-ScheduledTask -TaskName UsbAutoCopy
Unregister-ScheduledTask -TaskName UsbAutoCopy -Confirm:$false

# Tail the log in a second window while testing
Get-Content 'C:\ProgramData\UsbAutoCopy\usb-autocopy.log' -Wait -Tail 20
```

---

## Notes and limitations

- The script refuses to operate on the drive Windows booted from, whatever its hardware ID.
- Only disks that PnP reports as having arrived within `-ArrivalGraceSeconds` are acted on. That check needs `Get-PnpDeviceProperty` and `DEVPKEY_Device_LastArrivalDate`; if either is missing the script logs a warning and behaves as if the check were off.
- `Get-ChildItem -Recurse` in PowerShell 5.1 walks junctions/symlinks, so the placeholder filter skips every reparse point. Keep that guard if you rewrite `Select-FilesToCopy` — a crafted drive can otherwise point the walk at `C:\`.
- The placeholder filter is deliberately simple and logs a warning each run until you replace it.
- The copy is a plain `Copy-Item` per file with no retry; a partially copied file is simply overwritten on the next insertion (same size/timestamp check) — if you need atomicity, copy to `*.partial` and rename in `Select-FilesToCopy`/`Copy-SelectedFiles`.
- The "already copied" check compares size and a ±3 s timestamp window (FAT32 stores 2 s resolution, exFAT rounds), so a byte-identical file is skipped even though its ticks differ.
- The task runs as whichever account registered it; the destination folder and log path must be writable by that account.
- All device matching is by VID/PID/serial only — no mounting by label, no volume GUIDs, no encryption or BitLocker handling.
