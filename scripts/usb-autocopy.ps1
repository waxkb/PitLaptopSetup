#requires -Version 5.1
<#
.SYNOPSIS
    Copies files from a specific USB drive when it is inserted, then ejects it.

.DESCRIPTION
    Designed to be started by Windows Task Scheduler from an "On an event" trigger
    (System log, Microsoft-Windows-UserPnp, Event ID 20001). Because Task Scheduler
    cannot filter events by device, this script decides whether the drive that just
    arrived is the one we care about by matching the USB vendor/product ID
    (VID_xxxx&PID_xxxx) and, optionally, the serial number.

    Flow:
      1. Wait up to -MountTimeoutSeconds for a matching USB disk with a ready volume.
      2. Copy files chosen by Select-FilesToCopy (PLACEHOLDER - edit this function).
      3. Flush and eject the drive (Shell "Eject" verb, with mountvol /p fallback).

    Exit codes: 0 = success or "not our drive", 1 = failure.

.EXAMPLE
    .\usb-autocopy.ps1 -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890'

.EXAMPLE
    # Copy only; leave the drive mounted
    .\usb-autocopy.ps1 -VendorProductId 'VID_090C&PID_1000' -CopyOnly

.EXAMPLE
    # Eject only (useful for testing the eject path by itself)
    .\usb-autocopy.ps1 -VendorProductId 'VID_090C&PID_1000' -EjectOnly
#>
[CmdletBinding()]
param(
    # USB hardware ID fragment, e.g. 'VID_0781&PID_5583'. Matched against the disk's PNPDeviceID.
    [Parameter(Mandatory)]
    [string]$VendorProductId,

    # Optional USB serial number. Strongly recommended when you own several drives of the
    # same model - the VID/PID alone cannot tell them apart.
    [string]$SerialNumber = '',

    # Where the copied files land. Relative paths from the USB drive are preserved.
    [Parameter(Mandatory)]
    [string]$DestinationRoot = 'C:\UsbCopy',

    # Path to the log file. Created if missing.
    [string]$LogPath = "$env:ProgramData\UsbAutoCopy\usb-autocopy.log",

    # How long to keep looking for the volume to appear and become ready.
    [int]$MountTimeoutSeconds = 60,

    # How long to wait for the drive to actually disappear after asking for an eject.
    [int]$EjectTimeoutSeconds = 30,

    # Do not eject after copying.
    [switch]$CopyOnly,

    # Skip copying; only wait for the drive and eject it.
    [switch]$EjectOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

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

function Normalize-Serial {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    # WMI pads serials with spaces sometimes; some vendors embed spaces.
    return ($Value -replace '\s', '').ToUpperInvariant()
}

function Get-UsbDiskInfo {
    <#
        Returns every disk Windows currently sees on a USB interface, with the
        identifiers needed to recognise our drive. Win32_DiskDrive exposes the
        instance ID ("USBSTOR\DISK&VEN_...\SERIAL") and the serial separately.
    #>
    Get-CimInstance -ClassName Win32_DiskDrive -Filter "InterfaceType = 'USB'" |
        ForEach-Object {
            [pscustomobject]@{
                DiskIndex    = [int]$_.Index
                Model        = [string]$_.Model
                PnpDeviceId  = [string]$_.PNPDEVICEID
                SerialNumber = [string]$_.SerialNumber
                SizeBytes    = [int64]$_.Size
            }
        }
}

function Test-DiskMatches {
    param(
        [pscustomobject]$Disk,
        [string]$VidPid,
        [string]$Serial
    )
    if ($Disk.PnpDeviceId -notmatch [regex]::Escape($VidPid)) { return $false }
    if ($Serial) {
        $want = Normalize-Serial $Serial
        $have = Normalize-Serial $Disk.SerialNumber
        # Serial is also embedded in the instance ID for USBSTOR devices; check that
        # too because Win32_DiskDrive.SerialNumber is empty for some bridges.
        if ($have -ne $want -and $Disk.PnpDeviceId -notmatch ('\\' + [regex]::Escape($Serial) + '($|\\|\s)')) {
            return $false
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

function Get-ReadyUsbVolume {
    <#
        Polls until a matching disk has a mounted, readable filesystem, or the
        timeout expires. Returns an object with Disk, DriveLetter, Volume, or $null.
    #>
    param(
        [string]$VidPid,
        [string]$Serial,
        [int]$TimeoutSeconds
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $systemDrive = $env:SystemDrive.TrimEnd(':')

    do {
        $disks = @(Get-UsbDiskInfo | Where-Object {
            Test-DiskMatches -Disk $_ -VidPid $VidPid -Serial $Serial
        })

        foreach ($disk in $disks) {
            Write-Log "Matched USB disk #$($disk.DiskIndex): $($disk.Model) [$($disk.PnpDeviceId)]"
            $letter = Get-DriveLetterForDisk -DiskIndex $disk.DiskIndex
            if (-not $letter) { continue }

            # Never touch the drive Windows booted from, whatever the device says.
            if ($letter -ieq $systemDrive) {
                Write-Log "Skipping drive $letter`: - it is the system drive." 'WARN'
                continue
            }

            $volume = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
            if (-not $volume) { continue }
            if (-not $volume.FileSystem -or $volume.FileSystem -eq 'RAW') {
                Write-Log "Drive $letter`: is mounted but has no usable filesystem (FileSystem='$($volume.FileSystem)')." 'WARN'
                continue
            }

            return [pscustomobject]@{
                Disk        = $disk
                DriveLetter = $letter
                Volume      = $volume
            }
        }

        Start-Sleep -Milliseconds 1500
    } while ((Get-Date) -lt $deadline)

    return $null
}

# =============================================================================
# PLACEHOLDER: how to decide which files to copy
# =============================================================================
function Select-FilesToCopy {
    <#
        Return objects with at least FullName (and ideally Length / LastWriteTimeUtc
        so identical files can be skipped). $SourceRoot is the root of the USB
        volume, e.g. 'E:\'.

        Replace the body below with your real selection logic. Common patterns:

          # By extension
          Get-ChildItem -LiteralPath $SourceRoot -Recurse -File |
              Where-Object { $_.Extension -in '.csv', '.xlsx', '.pdf' }

          # Only files changed in the last week
          Get-ChildItem -LiteralPath $SourceRoot -Recurse -File |
              Where-Object { $_.LastWriteTime -gt (Get-Date).AddDays(-7) }

          # Only files under a specific folder, two levels deep
          Get-ChildItem -LiteralPath (Join-Path $SourceRoot 'Exports') -Recurse -Depth 2 -File

          # Everything not already archived
          Get-ChildItem -LiteralPath $SourceRoot -Recurse -File |
              Where-Object { $_.FullName -notmatch '\\Archive\\' }
    #>
    param([string]$SourceRoot)

    Write-Log "Using placeholder file selection in Select-FilesToCopy." 'WARN'

    Get-ChildItem -LiteralPath $SourceRoot -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in '.csv', '.xlsx', '.txt' } |
        Select-Object FullName, Length, LastWriteTimeUtc
}
# =============================================================================

function Copy-SelectedFiles {
    param(
        [string]$SourceRoot,
        [string]$DestinationRoot,
        [object[]]$Files
    )

    $copied = 0
    $skipped = 0
    $bytes = [int64]0

    foreach ($file in $Files) {
        try {
            $relative = $file.FullName.Substring($SourceRoot.Length).TrimStart('\', '/')
            $destPath = Join-Path $DestinationRoot $relative
            $destDir = Split-Path -Parent $destPath

            if (-not (Test-Path -LiteralPath $destDir)) {
                New-Item -ItemType Directory -Path $destDir -Force | Out-Null
            }

            # Skip files that are already there with the same size and timestamp.
            $sourceItem = Get-Item -LiteralPath $file.FullName -ErrorAction Stop
            if (Test-Path -LiteralPath $destPath) {
                $destItem = Get-Item -LiteralPath $destPath
                if ($destItem.Length -eq $sourceItem.Length -and
                    $destItem.LastWriteTimeUtc -eq $sourceItem.LastWriteTimeUtc) {
                    Write-Log "Skip (identical): $relative"
                    $skipped++
                    continue
                }
            }

            Copy-Item -LiteralPath $file.FullName -Destination $destPath -Force -ErrorAction Stop
            $copied++
            $bytes += $sourceItem.Length
            Write-Log "Copied: $relative ($($sourceItem.Length) bytes)"
        }
        catch {
            Write-Log "Failed to copy '$($file.FullName)': $($_.Exception.Message)" 'ERROR'
        }
    }

    Write-Log "Copy summary: $copied copied, $skipped skipped, $bytes bytes."
    return $copied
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
            $ejectVerb = $item.Verbs() | Where-Object { $_.Name -replace '&', '' -match '^Eject' } | Select-Object -First 1
            if ($ejectVerb) {
                $ejectVerb.DoIt()
                Write-Log "Sent Shell 'Eject' verb to $drive."
            }
            else {
                Write-Log "No 'Eject' verb available for $drive; will try mountvol." 'WARN'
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
$exitCode = 0

try {
    Write-Log "=== usb-autocopy start (PID $PID) ==="
    Write-Log "Args: VID/PID='$VendorProductId' Serial='$SerialNumber' Dest='$DestinationRoot' CopyOnly=$CopyOnly EjectOnly=$EjectOnly"

    if (-not (Test-Path -LiteralPath $DestinationRoot)) {
        New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
        Write-Log "Created destination root '$DestinationRoot'."
    }

    $usb = Get-ReadyUsbVolume -VidPid $VendorProductId -Serial $SerialNumber -TimeoutSeconds $MountTimeoutSeconds
    if (-not $usb) {
        # This is the normal path for every USB insertion that is not our drive.
        Write-Log "No matching USB volume became ready within $MountTimeoutSeconds s. Nothing to do."
        exit 0
    }

    $driveLetter = $usb.DriveLetter
    $sourceRoot = "$driveLetter`:\"
    Write-Log "Target volume: $driveLetter`: ($($usb.Volume.FileSystemLabel)) Size=$($usb.Volume.Size) FileSystem=$($usb.Volume.FileSystem)"

    if (-not $EjectOnly) {
        $files = @(Select-FilesToCopy -SourceRoot $sourceRoot)
        Write-Log "Selection returned $($files.Count) file(s)."

        if ($files.Count -gt 0) {
            [void](Copy-SelectedFiles -SourceRoot $sourceRoot -DestinationRoot $DestinationRoot -Files $files)
        }
        else {
            Write-Log "No files selected; nothing to copy."
        }
        Clear-VolumeWriteCache -DriveLetter $driveLetter
    }

    if (-not $CopyOnly) {
        if (-not (Dismount-UsbDrive -DriveLetter $driveLetter -TimeoutSeconds $EjectTimeoutSeconds)) {
            $exitCode = 1
        }
    }
    else {
        Write-Log "-CopyOnly set; leaving $driveLetter`: mounted."
    }
}
catch {
    Write-Log "Unhandled error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" 'ERROR'
    $exitCode = 1
}
finally {
    Write-Log "=== usb-autocopy end (exit $exitCode) ==="
}

exit $exitCode
