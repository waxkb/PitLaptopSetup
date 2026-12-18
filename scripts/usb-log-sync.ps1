#requires -Version 5.1
<#
.SYNOPSIS
    Syncs log files between this computer and a specific USB stick when it is
    inserted, then ejects it.

.DESCRIPTION
    Designed to be started by Windows Task Scheduler from an "On an event" trigger
    (System log, Microsoft-Windows-UserPnp, Event ID 20001). Because Task Scheduler
    cannot filter events by device, this script decides whether the stick that just
    arrived is the one we care about by matching the USB vendor/product ID
    (VID_xxxx&PID_xxxx) and, optionally, the serial number.

    Flow:
      1. Wait up to -MountTimeoutSeconds for a matching USB disk with a ready volume.
         Disks that PnP says were already attached before this event are ignored
         (see -ArrivalGraceSeconds): the task fires for every USB arrival, and plugging
         in a mouse must not sync and eject a stick that is already in the laptop.
      2. Two-way sync between the local log folder (-LocalLogRoot) and the log folder
         on the stick (-StickFolder): logs on the stick are copied to the computer,
         logs on the computer are copied to the stick. Newest copy wins, identical
         files are skipped, relative paths are preserved.
      3. Flush and eject the drive (Shell "Eject" verb, with mountvol /p fallback).

    Exit codes: 0 = success or "not our drive", 1 = failure. A file that fails to copy
    leaves the drive mounted (no eject) and makes the script exit 1.

.EXAMPLE
    .\usb-log-sync.ps1 -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890'

.EXAMPLE
    # Sync only; leave the drive mounted
    .\usb-log-sync.ps1 -VendorProductId 'VID_090C&PID_1000' -CopyOnly

.EXAMPLE
    # Eject only (useful for testing the eject path by itself)
    .\usb-log-sync.ps1 -VendorProductId 'VID_090C&PID_1000' -EjectOnly
#>
[CmdletBinding()]
param(
    # USB hardware ID fragment, e.g. 'VID_0781&PID_5583'. Matched against the disk's PNPDeviceID.
    [Parameter(Mandatory)]
    [string]$VendorProductId,

    # Optional USB serial number. Strongly recommended when you own several drives of the
    # same model - the VID/PID alone cannot tell them apart.
    [string]$SerialNumber = '',

    # Local folder that holds the logs you want to share (e.g. your project's logs folder).
    # Relative paths from the stick are preserved underneath it.
    # Deliberately not Mandatory: PowerShell prompts for a Mandatory parameter even when
    # it has a default value, which would hang the task (and break the examples below).
    [string]$LocalLogRoot = 'C:\RobotLogs',

    # Folder name on the USB stick used as the exchange area.
    [string]$StickFolder = 'RobotLogs',

    # Path to the log file. Created if missing.
    [string]$LogPath = "$env:ProgramData\UsbLogSync\usb-log-sync.log",

    # How long to keep looking for the volume to appear and become ready.
    [int]$MountTimeoutSeconds = 60,

    # How long to wait for the drive to actually disappear after asking for an eject.
    [int]$EjectTimeoutSeconds = 30,

    # The scheduled task fires on EVERY USB arrival (mouse, keyboard, hub), so a matching
    # drive that has been attached for hours must not be touched - otherwise plugging in a
    # mouse would sync and eject the stick that is already sitting there. Only disks PnP
    # reports as having arrived within this many seconds are considered. 0 disables the check.
    [int]$ArrivalGraceSeconds = 120,

    # Do not eject after syncing.
    [switch]$CopyOnly,

    # Skip syncing; only wait for the drive and eject it.
    [switch]$EjectOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The log file types this stick is used to shuttle around: AdvantageKit (.wpilog) and
# Phoenix (.hoot). Anything else on the stick or in the local folder is ignored.
$script:LogExtensions = @('.wpilog', '.hoot')

# Hotplug events can fire before Windows finishes mounting the volume, and the
# Shell eject verb needs a moment to release the handle. A timestamped log is
# the only reliable way to debug a headless scheduled run.
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Write-Host $line
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    }
    catch {
        Write-Warning "Could not write to log '$LogPath': $($_.Exception.Message)"
    }
}

# The volume poll repeats the same checks every 1.5 s. Remember what has already been
# written so a matched drive that never becomes ready does not flood the log.
$script:reportedOnce = @{}

function Write-LogOnce {
    param(
        [string]$Key,
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )
    if ($script:reportedOnce.ContainsKey($Key)) { return }
    $script:reportedOnce[$Key] = $true
    Write-Log -Message $Message -Level $Level
}

function Normalize-Serial {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    # WMI pads serials with spaces sometimes; some vendors embed spaces.
    return ($Value -replace '\s', '').ToUpperInvariant()
}

function Get-DiskParentId {
    <#
        Best effort: returns the parent device instance ID of a disk, e.g.
        'USB\VID_0781&PID_5583\4C530001234567890' for a USB stick. The USB
        VID_xxxx&PID_xxxx fragment lives on that parent node, not on the disk's own
        instance ID (which looks like USBSTOR\DISK&VEN_...\...).
        Returns '' when PnP cannot tell us.
    #>
    param([string]$InstanceId)

    if (-not (Get-Command -Name Get-PnpDeviceProperty -ErrorAction SilentlyContinue)) { return '' }
    try {
        $parent = Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop
        if ($parent -and $parent.Data) { return [string]$parent.Data }
    }
    catch {
        # No such property or the device vanished mid-query.
    }
    return ''
}

function Get-UsbDiskInfo {
    <#
        Returns every disk Windows currently sees on a USB interface, with the
        identifiers needed to recognise our stick. Win32_DiskDrive exposes the
        instance ID ("USBSTOR\DISK&VEN_...\SERIAL") and the serial separately;
        the parent device ID is where the USB VID_xxxx&PID_xxxx fragment lives.
    #>
    Get-CimInstance -ClassName Win32_DiskDrive -Filter "InterfaceType = 'USB'" |
        ForEach-Object {
            [pscustomobject]@{
                DiskIndex      = [int]$_.Index
                Model          = [string]$_.Model
                PnpDeviceId    = [string]$_.PNPDEVICEID
                ParentDeviceId = Get-DiskParentId -InstanceId ([string]$_.PNPDEVICEID)
                SerialNumber   = [string]$_.SerialNumber
                SizeBytes      = [int64]$_.Size
            }
        }
}

function Test-DiskMatches {
    param(
        [pscustomobject]$Disk,
        [string]$VidPid,
        [string]$Serial
    )
    # Match against both the disk instance ID (USBSTOR\DISK&VEN_...&PROD_...\serial) and
    # the parent USB device ID (USB\VID_xxxx&PID_xxxx\serial), so either the VID/PID form
    # shown in Device Manager's "Hardware Ids" or the VEN_/PROD_ form from Win32_DiskDrive
    # works.
    $targets = @($Disk.PnpDeviceId, $Disk.ParentDeviceId) | Where-Object { $_ }
    $matched = $false
    foreach ($target in $targets) {
        if ($target -match [regex]::Escape($VidPid)) { $matched = $true; break }
    }
    if (-not $matched) { return $false }
    if ($Serial) {
        $want = Normalize-Serial $Serial
        $have = Normalize-Serial $Disk.SerialNumber
        # Serial is also embedded in the instance ID for USBSTOR devices; check that
        # too because Win32_DiskDrive.SerialNumber is empty for some bridges. Compare
        # against the normalized form (spaces stripped, upper-cased) here as well - WMI
        # pads serials with spaces, and a raw-space serial would never match the
        # instance ID. A trailing '&0'-style instance suffix is tolerated.
        if ($have -ne $want) {
            $pnpNormalized = ($Disk.PnpDeviceId -replace '\s', '').ToUpperInvariant()
            if ($pnpNormalized -notmatch ('\\' + [regex]::Escape($want) + '($|\\|&)')) {
                return $false
            }
        }
    }
    return $true
}

function Get-DriveLetterForDisk {
    <#
        Maps a disk number to the drive letter of its first mounted partition.
        Returns $null while the volume is not mounted yet (a normal state right
        after a hotplug event).
    #>
    param([int]$DiskIndex)

    $partition = Get-Partition -DiskNumber $DiskIndex -ErrorAction SilentlyContinue |
        Where-Object { $_.DriveLetter -and $_.DriveLetter -ne [char]0 } |
        Select-Object -First 1
    if ($partition) { return [string]$partition.DriveLetter }

    # Fallback for systems where the Storage module misbehaves (e.g. old WinPE/Win10 builds).
    try {
        $logical = Get-CimInstance -ClassName Win32_DiskDrive -Filter "Index = $DiskIndex" |
            Get-CimAssociatedInstance -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue |
            Get-CimAssociatedInstance -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($logical -and $logical.DeviceID) {
            return ([string]$logical.DeviceID).TrimEnd(':')
        }
    }
    catch {
        # Ignore: caller treats $null as "not ready yet".
    }
    return $null
}

function Get-DiskArrivalTime {
    <#
        Best effort: asks PnP when this disk instance last arrived. Returns $null when
        neither the property nor the cmdlet is available (older Windows builds), in
        which case the caller proceeds without the arrival-time check.
    #>
    param([pscustomobject]$Disk)

    if (-not (Get-Command -Name Get-PnpDeviceProperty -ErrorAction SilentlyContinue)) { return $null }
    try {
        $property = Get-PnpDeviceProperty -InstanceId $Disk.PnpDeviceId `
            -KeyName 'DEVPKEY_Device_LastArrivalDate' -ErrorAction Stop
        if ($null -eq $property -or $null -eq $property.Data) { return $null }
        $data = $property.Data
        if ($data -is [datetime]) { return $data }
        if ($data -is [uint64] -or $data -is [int64]) {
            return [datetime]::FromFileTimeUtc([int64]$data).ToLocalTime()
        }
    }
    catch {
        # No such property, or the device vanished mid-query: treat as unknown.
    }
    return $null
}

function Get-ReadyUsbVolume {
    <#
        Polls until a matching disk has a mounted, readable filesystem, or the
        timeout expires. Returns an object with Disk, DriveLetter, Volume, or $null.
    #>
    param(
        [string]$VidPid,
        [string]$Serial,
        [int]$TimeoutSeconds,
        [int]$GraceSeconds = 0
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $systemDrive = $env:SystemDrive.TrimEnd(':')

    do {
        $disks = @(Get-UsbDiskInfo | Where-Object {
            Test-DiskMatches -Disk $_ -VidPid $VidPid -Serial $Serial
        })

        $plausible = $false

        foreach ($disk in $disks) {
            Write-LogOnce -Key "match:$($disk.DiskIndex)" `
                -Message ("Matched USB disk #{0}: {1} [{2}]" -f $disk.DiskIndex, $disk.Model, $disk.PnpDeviceId)

            if ($GraceSeconds -gt 0) {
                $arrival = Get-DiskArrivalTime -Disk $disk
                if ($null -eq $arrival) {
                    Write-LogOnce -Key "arrival-unknown:$($disk.DiskIndex)" -Level 'WARN' `
                        -Message "Could not determine when disk #$($disk.DiskIndex) arrived; continuing without the arrival-time check."
                }
                elseif ($arrival -lt (Get-Date).AddSeconds(-$GraceSeconds)) {
                    Write-LogOnce -Key "stale:$($disk.DiskIndex)" -Level 'WARN' `
                        -Message ("Ignoring disk #{0}: it arrived {1:yyyy-MM-dd HH:mm:ss}, which is outside the {2} s arrival window." -f $disk.DiskIndex, $arrival, $GraceSeconds)
                    continue
                }
            }

            $plausible = $true

            $letter = Get-DriveLetterForDisk -DiskIndex $disk.DiskIndex
            if (-not $letter) { continue }

            # Never touch the drive Windows booted from, whatever the device says.
            if ($letter -ieq $systemDrive) {
                Write-LogOnce -Key "system:$letter" -Level 'WARN' -Message "Skipping drive $letter`: - it is the system drive."
                continue
            }

            $volume = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
            if (-not $volume) { continue }
            if (-not $volume.FileSystem -or $volume.FileSystem -eq 'RAW') {
                Write-LogOnce -Key "raw:$letter" -Level 'WARN' `
                    -Message "Drive $letter`: is mounted but has no usable filesystem (FileSystem='$($volume.FileSystem)')."
                continue
            }

            return [pscustomobject]@{
                Disk        = $disk
                DriveLetter = $letter
                Volume      = $volume
            }
        }

        # Matching disks exist but every one of them was already attached before this
        # event: waiting will not change anything, so give up instead of polling on.
        if ($disks.Count -gt 0 -and -not $plausible) {
            Write-Log "Ignoring this event: no matching disk arrived within the last $GraceSeconds s."
            return $null
        }

        Start-Sleep -Milliseconds 1500
    } while ((Get-Date) -lt $deadline)

    return $null
}

# =============================================================================
# Log sync
# =============================================================================
function Get-LogFiles {
    <#
        Lists the log files under $Root with paths relative to $Root. The directory walk
        is done by hand rather than with Get-ChildItem -Recurse because PowerShell 5.1
        follows directory junctions/symlinks when recursing, so a crafted stick could
        otherwise point the walk at C:\. Every reparse point - file or directory - is
        skipped here.
    #>
    param([string]$Root)

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return @() }

    $rootFull = (Resolve-Path -LiteralPath $Root).Path
    $results = New-Object System.Collections.ArrayList
    $pending = New-Object System.Collections.Stack
    $pending.Push($rootFull)

    while ($pending.Count -gt 0) {
        $dir = [string]$pending.Pop()
        try {
            $entries = (New-Object System.IO.DirectoryInfo($dir)).GetFileSystemInfos()
        }
        catch {
            continue
        }

        foreach ($entry in $entries) {
            if ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($entry -is [System.IO.DirectoryInfo]) {
                $pending.Push($entry.FullName)
                continue
            }
            if ($script:LogExtensions -notcontains $entry.Extension.ToLowerInvariant()) { continue }
            [void]$results.Add([pscustomobject]@{
                FullName         = $entry.FullName
                Relative         = $entry.FullName.Substring($rootFull.Length).TrimStart('\', '/')
                Length           = [int64]$entry.Length
                LastWriteTimeUtc = $entry.LastWriteTimeUtc
            })
        }
    }

    return $results.ToArray()
}

function Test-IdenticalFile {
    param(
        [string]$Path,
        [pscustomobject]$File
    )
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    # Time comparison is a window rather than an exact match: FAT32 stores 2 s
    # resolution and exFAT rounds, so a byte-identical copy rarely ends up with the
    # exact same ticks and would be re-copied on every insertion.
    $drift = [math]::Abs(($item.LastWriteTimeUtc - $File.LastWriteTimeUtc).TotalSeconds)
    return ($item.Length -eq $File.Length -and $drift -lt 3)
}

function Sync-LogFiles {
    <#
        Two-way sync between $LocalRoot and the stick exchange folder
        (<stick>:\$StickFolder). For each relative path:
          - on the stick only  -> copy to local   ("Pulled")
          - on the computer only -> copy to stick ("Pushed")
          - on both, identical -> skip
          - on both, different -> newest LastWriteTimeUtc wins
        Returns counters so the caller can report and decide whether to eject.
    #>
    param(
        [string]$LocalRoot,
        [string]$StickRoot,
        [string]$StickFolder
    )

    $stickDir = Join-Path $StickRoot $StickFolder
    if (-not (Test-Path -LiteralPath $stickDir)) {
        New-Item -ItemType Directory -Path $stickDir -Force | Out-Null
        Write-Log "Created exchange folder '$StickFolder' on the USB drive."
    }
    if (-not (Test-Path -LiteralPath $LocalRoot)) {
        New-Item -ItemType Directory -Path $LocalRoot -Force | Out-Null
        Write-Log "Created local log folder '$LocalRoot'."
    }

    $localMap = @{}
    foreach ($file in @(Get-LogFiles -Root $LocalRoot)) {
        $localMap[$file.Relative.ToLowerInvariant()] = $file
    }
    $stickMap = @{}
    foreach ($file in @(Get-LogFiles -Root $stickDir)) {
        $stickMap[$file.Relative.ToLowerInvariant()] = $file
    }

    $pulled = 0; $pushed = 0; $skipped = 0; $failed = 0
    $bytes = [int64]0

    $keys = @(@($localMap.Keys) + @($stickMap.Keys) | Sort-Object -Unique)

    foreach ($key in $keys) {
        $localFile = if ($localMap.ContainsKey($key)) { $localMap[$key] } else { $null }
        $stickFile = if ($stickMap.ContainsKey($key)) { $stickMap[$key] } else { $null }
        $destPath = $null

        try {
            $source = $null
            $destRoot = $null
            $direction = $null

            if ($stickFile -and -not $localFile) {
                $source = $stickFile; $destRoot = $LocalRoot; $direction = 'pulled'
            }
            elseif ($localFile -and -not $stickFile) {
                $source = $localFile; $destRoot = $stickDir; $direction = 'pushed'
            }
            else {
                $localPath = Join-Path $LocalRoot $localFile.Relative
                if (Test-IdenticalFile -Path $localPath -File $stickFile) {
                    Write-Log "Skip (identical): $($localFile.Relative)"
                    $skipped++
                    continue
                }
                if ($stickFile.LastWriteTimeUtc -gt $localFile.LastWriteTimeUtc) {
                    $source = $stickFile; $destRoot = $LocalRoot; $direction = 'pulled'
                }
                else {
                    $source = $localFile; $destRoot = $stickDir; $direction = 'pushed'
                }
            }

            $destPath = Join-Path $destRoot $source.Relative
            $destDir = Split-Path -Parent $destPath
            if (-not (Test-Path -LiteralPath $destDir)) {
                New-Item -ItemType Directory -Path $destDir -Force | Out-Null
            }

            Copy-Item -LiteralPath $source.FullName -Destination $destPath -Force -ErrorAction Stop
            if ($direction -eq 'pulled') { $pulled++ } else { $pushed++ }
            $bytes += $source.Length
            Write-Log ("{0}: {1} ({2} bytes)" -f (Get-Culture).TextInfo.ToTitleCase($direction), $source.Relative, $source.Length)
        }
        catch {
            $failed++
            Write-Log "Failed to sync '$key': $($_.Exception.Message)" 'ERROR'
            # A failed Copy-Item can leave a partial file behind carrying a fresh
            # timestamp, which would then look "newer" and overwrite the good copy on the
            # other side next run. Remove it so the next sync retries cleanly.
            if ($destPath -and (Test-Path -LiteralPath $destPath)) {
                Remove-Item -LiteralPath $destPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Log "Sync summary: $pulled pulled, $pushed pushed, $skipped skipped, $failed failed, $bytes bytes."
    return [pscustomobject]@{
        Pulled  = $pulled
        Pushed  = $pushed
        Skipped = $skipped
        Failed  = $failed
        Bytes   = $bytes
    }
}

function Clear-VolumeWriteCache {
    param([string]$DriveLetter)
    # Best effort: ask Windows to flush its write cache to the device before eject.
    # 'Write-VolumeCache' requires elevation; if we are not elevated, Copy-Item's
    # handle closes are usually enough for flash drives.
    try {
        Write-VolumeCache -DriveLetter $DriveLetter -ErrorAction Stop
        Write-Log "Flushed write cache for $DriveLetter`:."
    }
    catch {
        Write-Log "Could not flush write cache ($($_.Exception.Message)); continuing." 'WARN'
    }
}

function Test-DrivePresent {
    param([string]$DriveLetter)
    return [bool](Get-PSDrive -Name $DriveLetter -ErrorAction SilentlyContinue)
}

function Get-EjectVerb {
    <#
        The Shell names the drive verb in the system language ("Eject" on English
        Windows, "Auswerfen" on German, "弹出" on Chinese, ...), so a literal match on
        'Eject' silently finds nothing on non-English installs and drops through to
        mountvol. Try the known names first, then fall back to a substring match.
    #>
    param($Item)

    $knownNames = @(
        'Eject', 'Auswerfen', 'Éjecter', 'Expulsar', 'Espelli', 'Uitwerpen',
        'Wysuń', 'Извлечь', '取り出す', '꺼내기', '弹出', '退出'
    )

    $verbs = @($Item.Verbs() | ForEach-Object {
        [pscustomobject]@{ Name = ($_.Name -replace '&', '').Trim(); Verb = $_ }
    })

    $hit = $verbs | Where-Object { $knownNames -contains $_.Name } | Select-Object -First 1
    if ($hit) { return $hit.Verb }

    $hit = $verbs | Where-Object { $_.Name -match 'eject' } | Select-Object -First 1
    if ($hit) { return $hit.Verb }

    return $null
}

function Dismount-UsbDrive {
    <#
        Ejects the drive. Order of attempts:
          1. Shell "Eject" verb - the same thing as right-click > Eject. Safe for
             Flash drives, does not require elevation, asks apps to release handles.
          2. mountvol <letter>: /p - removes the mount point and dismounts the
             volume. Requires elevation, works on drives that have no Eject verb
             (e.g. USB HDDs / some card readers).
    #>
    param(
        [string]$DriveLetter,
        [int]$TimeoutSeconds
    )

    $drive = "$DriveLetter`:"

    try {
        $shell = New-Object -ComObject Shell.Application
        $namespace = $shell.Namespace(17)   # 17 = ssfDRIVES ("This PC")
        $item = $namespace.ParseName($drive)
        if ($item) {
            $ejectVerb = Get-EjectVerb -Item $item
            if ($ejectVerb) {
                $ejectVerb.DoIt()
                Write-Log "Sent Shell 'Eject' verb to $drive."
            }
            else {
                # Log the actual verb names: that is what a localized Windows needs to
                # be added to $knownNames in Get-EjectVerb.
                $verbNames = (@($item.Verbs() | ForEach-Object { ($_.Name -replace '&', '').Trim() }) -join ', ')
                Write-Log "No 'Eject' verb available for $drive (verbs seen: $verbNames); will try mountvol." 'WARN'
            }
        }
        else {
            Write-Log "Shell could not find $drive in 'This PC'." 'WARN'
        }
    }
    catch {
        Write-Log "Shell eject threw: $($_.Exception.Message)" 'WARN'
    }

    # Give Windows time to release handles and tear the volume down.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-DrivePresent -DriveLetter $DriveLetter)) {
            Write-Log "Drive $drive disappeared - eject confirmed."
            return $true
        }
        Start-Sleep -Seconds 1
    }

    Write-Log "Drive $drive is still mounted after $TimeoutSeconds s; trying mountvol /p." 'WARN'

    try {
        $output = & mountvol.exe $drive /p 2>&1
        Write-Log "mountvol output: $($output -join ' | ')"
    }
    catch {
        Write-Log "mountvol /p failed: $($_.Exception.Message)" 'ERROR'
    }

    Start-Sleep -Seconds 3
    if (-not (Test-DrivePresent -DriveLetter $DriveLetter)) {
        Write-Log "Drive $drive disappeared after mountvol - eject confirmed."
        return $true
    }

    Write-Log "Could not eject $drive. A file on the drive is probably still open, or another process holds a handle." 'ERROR'
    return $false
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
if ($CopyOnly -and $EjectOnly) {
    Write-Log "-CopyOnly and -EjectOnly are mutually exclusive; refusing to run." 'ERROR'
    exit 1
}

$exitCode = 0

try {
    Write-Log "=== usb-log-sync start (PID $PID) ==="
    Write-Log "Args: VID/PID='$VendorProductId' Serial='$SerialNumber' LocalLogRoot='$LocalLogRoot' StickFolder='$StickFolder' CopyOnly=$CopyOnly EjectOnly=$EjectOnly ArrivalGraceSeconds=$ArrivalGraceSeconds"

    $usb = Get-ReadyUsbVolume -VidPid $VendorProductId -Serial $SerialNumber `
        -TimeoutSeconds $MountTimeoutSeconds -GraceSeconds $ArrivalGraceSeconds
    if (-not $usb) {
        # This is the normal path for every USB insertion that is not our stick.
        Write-Log "No matching USB volume became ready within $MountTimeoutSeconds s. Nothing to do."
        exit 0
    }

    $driveLetter = $usb.DriveLetter
    $sourceRoot = "$driveLetter`:\"
    Write-Log "Target volume: $driveLetter`: ($($usb.Volume.FileSystemLabel)) Size=$($usb.Volume.Size) FileSystem=$($usb.Volume.FileSystem)"

    $syncFailed = $false

    if (-not $EjectOnly) {
        $sync = Sync-LogFiles -LocalRoot $LocalLogRoot -StickRoot $sourceRoot -StickFolder $StickFolder
        if ($sync.Failed -gt 0) {
            $syncFailed = $true
            Write-Log "$($sync.Failed) file(s) failed to sync." 'ERROR'
        }
        Clear-VolumeWriteCache -DriveLetter $driveLetter
    }

    if ($syncFailed) {
        # Never eject after a partial sync: the user would assume the logs are safely
        # copied. Leave the drive mounted so the failure can be inspected and retried.
        # This takes precedence over -CopyOnly so a failed sync is never reported as success.
        Write-Log "Not ejecting $driveLetter`: because at least one file failed to sync." 'ERROR'
        $exitCode = 1
    }
    elseif ($CopyOnly) {
        Write-Log "-CopyOnly set; leaving $driveLetter`: mounted."
    }
    elseif (-not (Dismount-UsbDrive -DriveLetter $driveLetter -TimeoutSeconds $EjectTimeoutSeconds)) {
        $exitCode = 1
    }
}
catch {
    Write-Log "Unhandled error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" 'ERROR'
    $exitCode = 1
}
finally {
    Write-Log "=== usb-log-sync end (exit $exitCode) ==="
}

exit $exitCode
