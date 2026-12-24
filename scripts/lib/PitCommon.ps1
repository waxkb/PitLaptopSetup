# Shared helpers for the pit laptop scripts (install-all.ps1, usb-log-sync.ps1 and
# pull-robot-logs.ps1). This file is dot-sourced: it only defines functions and has no
# side effects.

function Invoke-Native {
    <#
        Runs a native command with stderr merged into the captured output. The caller's
        $ErrorActionPreference is temporarily relaxed so a command that writes to stderr
        does not become a terminating NativeCommandError.
    #>
    param(
        [string]$FilePath,
        [string[]]$ArgumentList = @(),
        [switch]$CaptureOutput
    )
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = ''
    $code = 1
    try {
        if ($CaptureOutput) {
            $output = (& $FilePath @ArgumentList 2>&1 | Out-String)
        }
        else {
            & $FilePath @ArgumentList 2>&1 | Out-Null
        }
        # Safe under Set-StrictMode even if a non-native command (that never sets
        # $LASTEXITCODE) is ever routed through this helper.
        if (Test-Path -Path Variable:\LASTEXITCODE) { $code = $LASTEXITCODE }
    }
    catch {
        $output = $_.Exception.Message
        $code = 1
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $output }
}

function Get-EmptyNativeArgument {
    <#
        The argument a native command needs in order to receive an empty argument (used
        for ssh-keygen -N / -P with an empty passphrase). Windows PowerShell 5.1 drops
        empty strings when it builds a native command line, so '""' is needed there.
        PowerShell 7.3+ passes empty strings correctly and would instead hand ssh-keygen a
        literal '""' passphrase - which silently makes the key passphrase-protected and
        leaves the unattended scheduled task hanging on a passphrase prompt.
    #>
    $passing = 'Legacy'
    if ($PSVersionTable.PSVersion -ge [version]'7.3') {
        if (Test-Path -Path Variable:\PSNativeCommandArgumentPassing) {
            $passing = [string]$PSNativeCommandArgumentPassing
        }
    }
    if ($passing -eq 'Standard' -or $passing -eq 'Windows') { return '' }
    return '""'
}

function Get-SystemDriveLetter {
    <#
        The drive letter Windows booted from without ':' (e.g. 'C'), or '' when it is
        unknown (non-Windows hosts). Callers compare a candidate letter against it so the
        system drive is never synced or ejected.
    #>
    $root = ''
    try { $root = [string]$env:SystemDrive } catch { $root = '' }
    if (-not $root) { return '' }
    return $root.TrimEnd(':', '\', '/').ToUpperInvariant()
}

function Limit-LogFileSize {
    <#
        Best effort: keeps a log file from growing forever by replacing it with its last
        $KeepLines lines once it is larger than $MaxBytes. Never throws - a locked or
        unreadable log must not break the caller.
    #>
    param(
        [string]$Path,
        [int]$MaxBytes = 2097152,
        [int]$KeepLines = 2000
    )
    try {
        if (-not $Path) { return }
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
        if ((Get-Item -LiteralPath $Path).Length -le $MaxBytes) { return }
        $tail = @(Get-Content -LiteralPath $Path -Tail $KeepLines)
        Set-Content -LiteralPath $Path -Value $tail -Encoding UTF8
    }
    catch {
        # Best effort only: the log is still usable, it is just not trimmed this time.
    }
}

function Normalize-SerialValue {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return ($Value -replace '\s', '').ToUpperInvariant()
}

function Get-DiskParentId {
    param([string]$InstanceId)
    if (-not $InstanceId) { return '' }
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

function Get-PnpAncestorIds {
    <#
        Returns the device instance IDs above $InstanceId, closest first. The walk stops
        after $MaxDepth steps, when the parent property is unavailable, or as soon as it
        reaches the USB bus node ("USB\VID_xxxx&PID_yyyy\...") or a bus root (PCI\,
        ACPI\, ...) - nothing above the USB node can match a USB device. A plain USB
        mass-storage disk hangs straight off the USB node; a UASP drive has a SCSI
        adapter node in between.
    #>
    param([string]$InstanceId, [int]$MaxDepth = 4)

    $chain = @()
    if (-not $InstanceId) { return $chain }
    $current = $InstanceId
    for ($depth = 0; $depth -lt $MaxDepth; $depth++) {
        $parent = Get-DiskParentId -InstanceId $current
        if (-not $parent -or $parent -ieq $current) { break }
        $chain += $parent
        if ($parent -match '^USB\\') { break }
        if ($parent -match '^(PCI|ACPI|ROOT|PCIIDE|IDE)\\') { break }
        $current = $parent
    }
    return $chain
}

function Get-UsbDisks {
    <#
        Every disk attached over USB. Win32_DiskDrive.InterfaceType alone is not enough:
        USB 3.x drives that enumerate through the UASP stack (uaspstor.sys) report
        InterfaceType = 'SCSI' with a SCSI\ PnP ID, and only the parent chain leads back
        to the USB device node that carries the VID/PID. Falls back to the InterfaceType
        / USBSTOR check when the PnP property lookup is unavailable.
    #>
    # CimCmdlets does not exist everywhere (non-Windows hosts, or a minimal Windows
    # install). -ErrorAction does not suppress the CommandNotFound error for a missing
    # cmdlet, so check for it first - the callers treat "no disks" as "no match".
    if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) { return @() }
    try {
        $disks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue)
    }
    catch {
        return @()
    }
    foreach ($disk in $disks) {
        $pnpId = [string]$disk.PNPDEVICEID
        $ancestors = @(Get-PnpAncestorIds -InstanceId $pnpId)
        $usbDeviceId = ''
        foreach ($ancestor in $ancestors) {
            if ($ancestor -match '^USB\\') { $usbDeviceId = [string]$ancestor; break }
        }
        if (-not $usbDeviceId -and $disk.InterfaceType -ne 'USB' -and $pnpId -notmatch '^USBSTOR\\') { continue }
        $parentId = ''
        if ($ancestors.Count -gt 0) { $parentId = [string]$ancestors[0] }
        [pscustomobject]@{
            DiskIndex      = [int]$disk.Index
            Model          = [string]$disk.Model
            PnpDeviceId    = $pnpId
            ParentDeviceId = $parentId
            UsbDeviceId    = $usbDeviceId
            SerialNumber   = ([string]$disk.SerialNumber).Trim()
            SizeBytes      = [int64]$disk.Size
        }
    }
}

function Test-UsbDiskMatches {
    param([pscustomobject]$Disk, [string]$VidPid, [string]$Serial)
    # UsbDeviceId is where a UASP drive's VID/PID lives; PnpDeviceId carries the
    # VEN_xxx&PROD_xxx form and (usually) the serial. Check all of them.
    $targets = @($Disk.PnpDeviceId, $Disk.ParentDeviceId, $Disk.UsbDeviceId) | Where-Object { $_ }
    $matched = $false
    foreach ($target in $targets) {
        if ($target -match [regex]::Escape($VidPid)) { $matched = $true; break }
    }
    if (-not $matched) { return $false }
    if ($Serial) {
        $want = Normalize-SerialValue $Serial
        $have = Normalize-SerialValue $Disk.SerialNumber
        if ($have -ne $want) {
            $serialPattern = '\\' + [regex]::Escape($want) + '($|\\|&)'
            $serialFound = $false
            foreach ($target in $targets) {
                if (($target -replace '\s', '').ToUpperInvariant() -match $serialPattern) { $serialFound = $true; break }
            }
            if (-not $serialFound) { return $false }
        }
    }
    return $true
}

function Get-DriveLetterForDisk {
    param([int]$DiskIndex)
    try {
        $partition = Get-Partition -DiskNumber $DiskIndex -ErrorAction SilentlyContinue |
            Where-Object { $_.DriveLetter -and $_.DriveLetter -ne [char]0 } |
            Select-Object -First 1
        if ($partition) { return [string]$partition.DriveLetter }
    }
    catch {
        # Storage module unavailable - try the WMI association below.
    }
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

function Get-MountedVolume {
    <#
        Returns the volume mounted at $DriveLetter, or $null when it is not ready.
        Get-Volume does not exist on older Windows builds: -ErrorAction only silences
        errors from the cmdlet, not the CommandNotFound error for a missing one, so the
        call is wrapped in try/catch.
    #>
    param([string]$DriveLetter)
    try {
        return Get-Volume -DriveLetter $DriveLetter -ErrorAction SilentlyContinue
    }
    catch {
        return $null
    }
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

function Resolve-PythonInterpreter {
    param([string]$Requested)

    if ($Requested) {
        $cmd = Get-Command $Requested -ErrorAction SilentlyContinue
        if (-not $cmd) { return $null }
        return [pscustomobject]@{ Exe = $cmd.Source; Prefix = @() }
    }

    # Microsoft Store app-execution aliases live in ...\Microsoft\WindowsApps\ and fail
    # when no real Python is installed. Skip them so the 'py' launcher is tried instead.
    $storeAliasPattern = '\\Microsoft\\WindowsApps\\'
    foreach ($candidate in @('python', 'python3')) {
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if (-not $cmd) { continue }
        if ($cmd.Source -match $storeAliasPattern) { continue }
        return [pscustomobject]@{ Exe = $cmd.Source; Prefix = @() }
    }

    $launcher = Get-Command 'py' -ErrorAction SilentlyContinue
    if ($launcher) { return [pscustomobject]@{ Exe = $launcher.Source; Prefix = @('-3') } }

    return $null
}

function Test-PythonIs3 {
    param([pscustomobject]$Interpreter)
    $pyArgs = @()
    $pyArgs += @($Interpreter.Prefix)
    $pyArgs += @('-c', 'import sys; print(sys.version_info[0])')
    $res = Invoke-Native -FilePath $Interpreter.Exe -ArgumentList $pyArgs -CaptureOutput
    if ($res.ExitCode -ne 0) { return $false }
    $lines = @($res.Output -split "`r?`n" | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) { return $false }
    return ($lines[$lines.Count - 1].Trim() -eq '3')
}

function Get-PythonExePath {
    <#
        Returns the absolute python.exe path, resolving the 'py' launcher via '-3'.
        Pinning an absolute path in the scheduled task avoids the launcher on run.
    #>
    param([pscustomobject]$Interpreter)
    $exe = $Interpreter.Exe
    if ($Interpreter.Prefix.Count -gt 0) {
        $pyArgs = @()
        $pyArgs += @($Interpreter.Prefix)
        $pyArgs += @('-c', 'import sys; print(sys.executable)')
        $res = Invoke-Native -FilePath $Interpreter.Exe -ArgumentList $pyArgs -CaptureOutput
        if ($res.ExitCode -eq 0) {
            $line = @($res.Output -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 1
            if ($line) { $exe = $line.Trim() }
        }
    }
    return $exe
}
