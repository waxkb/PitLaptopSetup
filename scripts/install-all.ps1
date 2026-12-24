#requires -Version 5.1
<#
.SYNOPSIS
    Guided one-shot installer for a pit laptop: sets up both the roboRIO log pull
    and the USB log sharing.

.DESCRIPTION
    Orchestrates the two setup parts described in README.md and docs/RobotLogPull.md:

      1. Prerequisite checks: admin, Python 3, Windows OpenSSH client (installs the
         capability if it is missing), repo scripts.
      2. Shared log folder (default C:\RobotLogs).
      3. Robot log pull: tests non-interactive SSH to lvuser@10.3.60.2. If that is
         not set up yet, pauses so you can tether the robot, finds an existing
         unprotected SSH key or creates a dedicated ~/.ssh/pit_laptop_ed25519 key,
         seeds known_hosts (offering to replace a stale host key after a roboRIO
         re-image), appends the public key to the roboRIO's
         /home/lvuser/.ssh/authorized_keys (one interactive ssh call, which may ask
         for the lvuser password), then re-tests. When a dedicated key is used its
         path is pinned in the PullRobotLogs task (-IdentityFile).
      4. USB log sharing: reuses the stick already configured in the UsbLogSync
         task, or uses -VendorProductId / -SerialNumber, or prompts "insert the USB
         stick now" and reads its VID/PID and serial from PnP.
      5. Registers the PullRobotLogs and UsbLogSync scheduled tasks (re-registers
         only when the configuration changed, unless -Force is passed).
      6. Verification: both tasks exist and are enabled, the robot pull worker runs
         with --dry-run, and the USB worker runs once with -CopyOnly (stick left
         mounted).

    Re-running is safe: an existing USB stick configuration is reused, tasks whose
    arguments already match are left alone, and the SSH key install is skipped when
    non-interactive SSH already works.

.PARAMETER VendorProductId
    USB stick VID/PID (e.g. 'VID_0781&PID_5583'). Skips the "insert the stick"
    prompt. The VEN_xxx&PROD_xxx form works too.

.PARAMETER SerialNumber
    USB stick serial number. Optional; omit it to match any stick of that model.

.PARAMETER LocalLogRoot
    Log folder shared by both parts (default C:\RobotLogs).

.PARAMETER StickFolder
    Exchange folder name on the stick (default RobotLogs).

.PARAMETER Hours
    Lookback window, in hours, for the robot pull task (default 48).

.PARAMETER RepeatMinutes
    Repeat interval for the robot pull's logon trigger, in minutes (default 5).

.PARAMETER PythonExe
    Python 3 interpreter to pin in the task. Auto-detected when empty.

.PARAMETER RunAsUser
    Account both scheduled tasks run as (default: the current user). Must be the
    logged-on interactive user: the robot pull needs that user's SSH key and
    known_hosts, and the USB Shell eject verb needs an interactive desktop. 'SYSTEM'
    is rejected here - register UsbLogSync as SYSTEM separately with
    install-usb-log-sync-task.ps1 if it must work with nobody logged on.

.PARAMETER Force
    Re-register both tasks even when their configuration is already correct.

.PARAMETER DryRun
    Print planned actions and make no changes (read-only probes only, never
    prompts). Does not need administrator rights. A missing Python or OpenSSH is
    reported as a plan line instead of stopping the preview, and the USB stick is
    not prompted for: an unknown stick is reported as "would prompt".

.PARAMETER Uninstall
    Remove both scheduled tasks and exit. Logs and log folders are left alone.

.EXAMPLE
    .\scripts\install-all.ps1

.EXAMPLE
    .\scripts\install-all.ps1 -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890'

.EXAMPLE
    .\scripts\install-all.ps1 -DryRun

.EXAMPLE
    .\scripts\install-all.ps1 -Uninstall

.NOTES
    Requires administrator rights except with -DryRun. The interactive SSH step
    needs a normal console window, which install-pit-laptop.cmd provides.
#>
[CmdletBinding()]
param(
    # USB stick hardware ID. When empty the stick is read from the existing task or
    # discovered by prompting for insertion.
    [string]$VendorProductId = '',

    # USB stick serial. Optional: omit to match any stick of the same model.
    [string]$SerialNumber = '',

    # Local folder shared by both parts.
    [string]$LocalLogRoot = 'C:\RobotLogs',

    # Exchange folder name on the stick.
    [string]$StickFolder = 'RobotLogs',

    # Robot log pull lookback window in hours.
    [double]$Hours = 48,

    # Robot log pull logon-trigger repeat interval in minutes.
    [int]$RepeatMinutes = 5,

    # Python 3 interpreter to pin in the task. Auto-detected when empty.
    [string]$PythonExe = '',

    # Account both scheduled tasks run as.
    [string]$RunAsUser = "$env:USERDOMAIN\$env:USERNAME",

    [switch]$Force,
    [switch]$DryRun,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

# ---- Script-level state ------------------------------------------------------
$script:ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:RepoRoot = Split-Path -Parent $script:ScriptDir
$script:StepNumber = 0
$script:FailureCount = 0

$usbTaskName = 'UsbLogSync'
$pullTaskName = 'PullRobotLogs'
$robotTarget = 'lvuser@10.3.60.2'
$robotAddress = '10.3.60.2'
$usbLogPath = "$env:ProgramData\UsbLogSync\usb-log-sync.log"
$pullLogPath = "$env:ProgramData\RobotLogPull\robot-log-pull.log"

# Shared helpers (Invoke-Native, Get-UsbDisks, Get-DriveLetterForDisk, ... live in
# scripts/lib/PitCommon.ps1 and are also used by the worker scripts).
$commonLibPath = Join-Path $script:ScriptDir 'lib\PitCommon.ps1'
if (-not (Test-Path -LiteralPath $commonLibPath -PathType Leaf)) {
    throw "Shared helper library not found: $commonLibPath (the repo is incomplete - re-clone it)."
}
. $commonLibPath
$usbWorkerPath = Join-Path $script:ScriptDir 'usb-log-sync.ps1'
$pullWrapperPath = Join-Path $script:ScriptDir 'pull-robot-logs.ps1'
$usbHelperPath = Join-Path $script:ScriptDir 'install-usb-log-sync-task.ps1'
$pullHelperPath = Join-Path $script:ScriptDir 'install-pull-robot-logs-task.ps1'

# ---- Console output helpers --------------------------------------------------
function Write-Step {
    param([string]$Title)
    $script:StepNumber++
    Write-Host ''
    Write-Host ("[{0}] {1}" -f $script:StepNumber, $Title) -ForegroundColor Cyan
}

function Write-Info {
    param([string]$Message)
    Write-Host "    $Message"
}

function Write-Ok {
    param([string]$Message)
    Write-Host "    [OK]   $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "    [WARN] $Message" -ForegroundColor Yellow
}

function Write-Plan {
    param([string]$Message)
    Write-Host "    [PLAN] $Message" -ForegroundColor DarkYellow
}

function Write-Fail {
    param([string]$Message)
    $script:FailureCount++
    Write-Host "    [FAIL] $Message" -ForegroundColor Red
}

function Write-IndentedTail {
    param([string]$Text, [int]$Lines = 10)
    if (-not $Text) { return }
    $all = @($Text -split "`r?`n" | Where-Object { $_.Trim() })
    if ($all.Count -eq 0) { return }
    $start = [Math]::Max(0, $all.Count - $Lines)
    for ($i = $start; $i -lt $all.Count; $i++) {
        Write-Host "        $($all[$i])" -ForegroundColor DarkGray
    }
}

function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $true)
    $suffix = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = Read-Host "$Prompt $suffix"
        if ($null -eq $answer) { return $Default }
        $text = $answer.Trim()
        if ($text -eq '') { return $Default }
        if ($text -match '^(y|yes)$') { return $true }
        if ($text -match '^(n|no)$') { return $false }
        Write-Host '    Please answer y or n.'
    }
}

# ---- Generic helpers ---------------------------------------------------------
function Test-IsAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch {
        return $false
    }
}

function Invoke-ChildPowerShell {
    <#
        Runs a script in a fresh powershell.exe process (the same way Task Scheduler does)
        and returns its exit code and captured output. Needed because the worker scripts
        end with 'exit', which must not terminate the installer.
    #>
    param(
        [string]$ScriptPath,
        [string[]]$Arguments = @()
    )
    return Invoke-Native -FilePath 'powershell.exe' `
        -ArgumentList (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $Arguments) `
        -CaptureOutput
}

# ---- OpenSSH client detection ------------------------------------------------
function Find-OpenSsh {
    $sshPath = ''
    $cmd = Get-Command 'ssh' -ErrorAction SilentlyContinue
    if ($cmd) { $sshPath = $cmd.Source }
    else {
        $candidate = Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe'
        if (Test-Path -LiteralPath $candidate) { $sshPath = $candidate }
    }

    if (-not $sshPath) {
        return [pscustomobject]@{
            Ok = $false; OnPath = $false
            Ssh = ''; Scp = ''; Keygen = ''; Keyscan = ''
        }
    }

    $dir = Split-Path -Parent $sshPath
    $scpPath = Join-Path $dir 'scp.exe'
    $keygenPath = Join-Path $dir 'ssh-keygen.exe'
    $keyscanPath = Join-Path $dir 'ssh-keyscan.exe'
    $ok = (Test-Path -LiteralPath $sshPath) -and (Test-Path -LiteralPath $scpPath)
    $onPath = [bool](Get-Command 'ssh' -ErrorAction SilentlyContinue) -and [bool](Get-Command 'scp' -ErrorAction SilentlyContinue)

    return [pscustomobject]@{
        Ok      = $ok
        OnPath  = $onPath
        Ssh     = $sshPath
        Scp     = $scpPath
        Keygen  = $(if (Test-Path -LiteralPath $keygenPath) { $keygenPath } else { '' })
        Keyscan = $(if (Test-Path -LiteralPath $keyscanPath) { $keyscanPath } else { '' })
    }
}

# ---- Robot SSH helpers -------------------------------------------------------
function Test-RobotReachable {
    param(
        [string]$Address,
        [int]$Port = 22,
        [int]$TimeoutMilliseconds = 2500
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($Address, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMilliseconds)) { return $false }
        $client.EndConnect($iar)
        return $true
    }
    catch {
        return $false
    }
    finally {
        $client.Close()
    }
}

function Get-RobotSshProbe {
    <#
        Runs `ssh -o BatchMode=yes <target> true` and returns an object with Ok, Output
        (stderr merged into stdout) and HostKeyFailed. HostKeyFailed marks the case where
        ssh refused because known_hosts is out of date ("Host key verification failed" /
        "REMOTE HOST IDENTIFICATION HAS CHANGED") - typical after a roboRIO re-image - so
        the caller can offer to forget the stale entry instead of looping forever.
    #>
    param([string]$SshExe, [string]$Target, [string]$IdentityFile = '')
    if (-not $SshExe) { return [pscustomobject]@{ Ok = $false; Output = ''; HostKeyFailed = $false } }
    if (-not (Test-RobotReachable -Address $robotAddress)) {
        return [pscustomobject]@{ Ok = $false; Output = ''; HostKeyFailed = $false }
    }
    $sshArgs = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=3')
    if ($IdentityFile) {
        $sshArgs += @('-o', 'IdentitiesOnly=yes', '-i', $IdentityFile)
    }
    $sshArgs += @($Target, 'true')
    $res = Invoke-Native -FilePath $SshExe -ArgumentList $sshArgs -CaptureOutput
    $text = [string]$res.Output
    $hostKeyFailed = ($res.ExitCode -ne 0) -and (
        $text -match 'Host key verification failed' -or
        $text -match 'REMOTE HOST IDENTIFICATION HAS CHANGED' -or
        $text -match 'No matching host key' -or
        $text -match 'Host key for .* has changed'
    )
    return [pscustomobject]@{ Ok = ($res.ExitCode -eq 0); Output = $text.Trim(); HostKeyFailed = $hostKeyFailed }
}

function Test-RobotSshReady {
    param([string]$SshExe, [string]$Target, [string]$IdentityFile = '')
    return (Get-RobotSshProbe -SshExe $SshExe -Target $Target -IdentityFile $IdentityFile).Ok
}

function Test-SshKeyUnprotected {
    <#
        True when ssh-keygen can read the private key with an empty passphrase, i.e. the
        scheduled task can use it without a prompt. Returns $true when ssh-keygen is not
        available (cannot tell - trust the key).
    #>
    param([string]$KeygenExe, [string]$PrivateKeyPath)
    $keygen = if ($KeygenExe) { $KeygenExe } else { 'ssh-keygen' }
    if (-not (Get-Command $keygen -ErrorAction SilentlyContinue)) { return $true }
    $res = Invoke-Native -FilePath $keygen -ArgumentList @('-y', '-P', (Get-EmptyNativeArgument), '-f', $PrivateKeyPath) -CaptureOutput
    return ($res.ExitCode -eq 0)
}

function Get-SshKeyPair {
    <#
        Returns an unprotected key pair the scheduled task can use without a prompt:
          1. an existing ~/.ssh/id_ed25519 or ~/.ssh/id_rsa whose private key has no
             passphrase (ssh's default identity, so IdentityFile = '' and no -i needed);
          2. else the dedicated ~/.ssh/pit_laptop_ed25519, created with an empty
             passphrase if needed (IdentityFile = its path; the task pins it with
             -IdentityFile and ssh/scp are called with '-i').
        A default key that is passphrase-protected is skipped: ssh would prompt for the
        passphrase and hang the unattended task.
    #>
    param([string]$KeygenExe = 'ssh-keygen')

    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    foreach ($name in @('id_ed25519', 'id_rsa')) {
        $private = Join-Path $sshDir $name
        $public = "$private.pub"
        if (-not ((Test-Path -LiteralPath $private) -and (Test-Path -LiteralPath $public))) { continue }
        if (Test-SshKeyUnprotected -KeygenExe $KeygenExe -PrivateKeyPath $private) {
            return [pscustomobject]@{ Private = $private; Public = $public; IdentityFile = '' }
        }
    }

    if (-not (Test-Path -LiteralPath $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    }
    $keyPath = Join-Path $sshDir 'pit_laptop_ed25519'
    $publicPath = "$keyPath.pub"
    if ((Test-Path -LiteralPath $keyPath) -and (Test-Path -LiteralPath $publicPath)) {
        if (Test-SshKeyUnprotected -KeygenExe $KeygenExe -PrivateKeyPath $keyPath) {
            return [pscustomobject]@{ Private = $keyPath; Public = $publicPath; IdentityFile = $keyPath }
        }
        throw "$keyPath exists but is passphrase-protected; the scheduled task cannot use it. Remove it (and $publicPath) and re-run, or delete its passphrase with ssh-keygen -p -f '$keyPath'."
    }
    if (Test-Path -LiteralPath $keyPath) {
        throw "$keyPath exists but $publicPath is missing. Restore the .pub file (ssh-keygen -y -f '$keyPath') or remove the key, then re-run."
    }
    # Get-EmptyNativeArgument picks the right spelling for an empty passphrase on this
    # PowerShell version ('""' on 5.1 where empty arguments are dropped, '' on 7.3+).
    $res = Invoke-Native -FilePath $KeygenExe `
        -ArgumentList @('-t', 'ed25519', '-N', (Get-EmptyNativeArgument), '-C', 'pit-laptop', '-f', $keyPath) `
        -CaptureOutput
    if (-not (Test-Path -LiteralPath $keyPath) -or -not (Test-Path -LiteralPath $publicPath)) {
        throw "ssh-keygen failed (exit $($res.ExitCode)): $($res.Output.Trim())"
    }
    return [pscustomobject]@{ Private = $keyPath; Public = $publicPath; IdentityFile = $keyPath }
}

function Test-KnownHostEntry {
    <#
        Exact host match in known_hosts (a host list may be comma-separated; hashed
        entries never match, which is fine: the caller then just records the key again).
    #>
    param([string]$KnownHostsPath, [string]$Address)
    if (-not (Test-Path -LiteralPath $KnownHostsPath)) { return $false }
    foreach ($line in @(Get-Content -LiteralPath $KnownHostsPath -ErrorAction SilentlyContinue)) {
        $trimmed = ([string]$line).Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        $first = ($trimmed -split '\s+', 2)[0]
        foreach ($hostName in ($first -split ',')) {
            if ($hostName -ieq $Address) { return $true }
        }
    }
    return $false
}

function Add-KnownHostKey {
    param([string]$SshKeyscanExe, [string]$Address)
    if (-not $SshKeyscanExe) { return $false }

    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    if (-not (Test-Path -LiteralPath $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    }
    $knownHosts = Join-Path $sshDir 'known_hosts'
    if (Test-KnownHostEntry -KnownHostsPath $knownHosts -Address $Address) {
        return $true
    }

    $res = Invoke-Native -FilePath $SshKeyscanExe -ArgumentList @($Address) -CaptureOutput
    if ($res.ExitCode -ne 0) { return $false }
    # Keep real key lines for this address only: merged stderr from Invoke-Native renders as
    # ErrorRecord text, which must never end up in known_hosts.
    $addressPattern = '^' + [regex]::Escape($Address) + '\s'
    $lines = @($res.Output -split "`r?`n" | Where-Object { $_ -match '^\S+\s+(ssh-|ecdsa-|sk-)' -and $_ -match $addressPattern })
    if ($lines.Count -eq 0) { return $false }
    Add-Content -LiteralPath $knownHosts -Value $lines -Encoding ASCII
    return $true
}

function Remove-KnownHostEntry {
    <#
        Forgets the robot's known_hosts entry after its host key changed (roboRIO
        re-image). Uses ssh-keygen -R (which also keeps a .old backup), and falls back
        to filtering the file directly when ssh-keygen is unavailable.
    #>
    param([string]$KeygenExe, [string]$Address)

    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    $knownHosts = Join-Path $sshDir 'known_hosts'
    if (-not (Test-Path -LiteralPath $knownHosts)) { return $true }

    $keygen = if ($KeygenExe) { $KeygenExe } else { 'ssh-keygen' }
    $removed = $false
    if (Get-Command $keygen -ErrorAction SilentlyContinue) {
        $res = Invoke-Native -FilePath $keygen -ArgumentList @('-R', $Address) -CaptureOutput
        if ($res.ExitCode -eq 0) { $removed = $true }
    }
    if (-not $removed) {
        try {
            $kept = @(Get-Content -LiteralPath $knownHosts -ErrorAction Stop | Where-Object {
                $trimmed = ([string]$_).Trim()
                if (-not $trimmed -or $trimmed.StartsWith('#')) { return $true }
                $first = ($trimmed -split '\s+', 2)[0]
                foreach ($hostName in ($first -split ',')) {
                    if ($hostName -ieq $Address) { return $false }
                }
                return $true
            })
            Set-Content -LiteralPath $knownHosts -Value $kept -Encoding ASCII
            $removed = $true
        }
        catch {
            $removed = $false
        }
    }
    if ($removed) { return (-not (Test-KnownHostEntry -KnownHostsPath $knownHosts -Address $Address)) }
    return $false
}

function Install-PublicKeyOnRobot {
    <#
        One ssh call that appends the public key to the roboRIO's authorized_keys, unless
        the same key is already there (grep -qxF), so retries do not duplicate lines.
        The public key goes in on stdin; if ssh needs a password it prompts on the
        console, so this call must not redirect stdout/stderr.
        StrictHostKeyChecking=accept-new means a missing known_hosts entry cannot turn
        into a stdin prompt that would eat the piped key.
    #>
    param([string]$SshExe, [string]$Target, [string]$PublicKeyPath, [string]$IdentityFile = '')

    $pub = (Get-Content -LiteralPath $PublicKeyPath -Raw).Trim()
    if (-not $pub) { return $false }

    $remote = 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && KEY=$(cat) && (grep -qxF -- "$KEY" ~/.ssh/authorized_keys 2>/dev/null || printf ''%s\n'' "$KEY" >> ~/.ssh/authorized_keys) && chmod 600 ~/.ssh/authorized_keys'
    $sshArgs = @('-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=accept-new')
    if ($IdentityFile) {
        $sshArgs += @('-o', 'IdentitiesOnly=yes', '-i', $IdentityFile)
    }
    $sshArgs += @($Target, $remote)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = 1
    try {
        $pub | & $SshExe @sshArgs
        if ($null -ne $LASTEXITCODE) { $code = $LASTEXITCODE }
    }
    catch {
        $code = 1
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return ($code -eq 0)
}

function Invoke-RobotSshSetup {
    <#
        Ensures non-interactive SSH to the robot works. Returns an object with Status
        ('ok', 'skipped' or 'failed') and IdentityFile ('' for ssh's default identity,
        otherwise the dedicated private key path to pin in the task). The interactive
        pause is the only step that may ask for a password.
    #>
    param([pscustomobject]$Ssh)

    $probe = Get-RobotSshProbe -SshExe $Ssh.Ssh -Target $robotTarget
    if ($probe.Ok) {
        Write-Ok "Non-interactive SSH to $robotTarget already works."
        return [pscustomobject]@{ Status = 'ok'; IdentityFile = '' }
    }

    Write-Info "Non-interactive SSH to $robotTarget is not set up yet."
    Write-Info 'The PullRobotLogs task needs a passwordless SSH login, so the installer will'
    Write-Info 'install your public key on the roboRIO (one ssh call, which may ask for the lvuser password).'
    Write-Info 'Tether the laptop to the robot over Ethernet now.'
    Write-Host ''

    $keygen = if ($Ssh.Keygen) { $Ssh.Keygen } else { 'ssh-keygen' }
    $keyPair = $null
    try {
        $keyPair = Get-SshKeyPair -KeygenExe $keygen
    }
    catch {
        Write-Fail "Could not create or find an SSH key: $($_.Exception.Message)"
        return [pscustomobject]@{ Status = 'failed'; IdentityFile = '' }
    }
    $identityFile = [string]$keyPair.IdentityFile
    if ($identityFile) {
        Write-Info "Local SSH key: $($keyPair.Private) (dedicated key; pinned in the task with -IdentityFile)"
        $keyProbe = Get-RobotSshProbe -SshExe $Ssh.Ssh -Target $robotTarget -IdentityFile $identityFile
        if ($keyProbe.Ok) {
            Write-Ok "Non-interactive SSH to $robotTarget already works with $($keyPair.Private)."
            return [pscustomobject]@{ Status = 'ok'; IdentityFile = $identityFile }
        }
        $probe = $keyProbe
    }
    else {
        Write-Info "Local SSH key: $($keyPair.Private)"
    }

    if ($probe.HostKeyFailed) {
        Write-Warn "ssh rejected the robot's host key: the roboRIO's key changed (typical after a re-image) or known_hosts is out of date."
        Write-Warn "ssh said: $($probe.Output)"
    }

    while ($true) {
        $answer = Read-Host 'Press Enter to install the key now (or type s to skip)'
        if ($answer -match '^\s*s(kip)?\s*$') { return [pscustomobject]@{ Status = 'skipped'; IdentityFile = $identityFile } }

        Write-Info "Waiting for the roboRIO at ${robotAddress}:22 (up to 90 s)..."
        $deadline = (Get-Date).AddSeconds(90)
        $reachable = $false
        while ((Get-Date) -lt $deadline) {
            if (Test-RobotReachable -Address $robotAddress) { $reachable = $true; break }
            Start-Sleep -Seconds 2
        }
        if (-not $reachable) {
            Write-Warn "No answer from ${robotAddress}:22. Check the Ethernet tether (the laptop should get a 10.3.60.x address), then try again."
            continue
        }
        Write-Ok "Robot reachable at ${robotAddress}:22."

        $current = Get-RobotSshProbe -SshExe $Ssh.Ssh -Target $robotTarget -IdentityFile $identityFile
        if ($current.HostKeyFailed) {
            Write-Warn "ssh rejects the robot's host key: $($current.Output)"
            if (Read-YesNo -Prompt "Remove the stale known_hosts entry for $robotAddress and record the robot's current host key?" -Default $true) {
                $removed = Remove-KnownHostEntry -KeygenExe $Ssh.Keygen -Address $robotAddress
                if ($removed) { Write-Ok "Removed the old known_hosts entry for $robotAddress." }
                else { Write-Warn "Could not remove the known_hosts entry for $robotAddress. Remove it by hand with: ssh-keygen -R $robotAddress" }
            }
        }

        if ($Ssh.Keyscan) {
            $seeded = Add-KnownHostKey -SshKeyscanExe $Ssh.Keyscan -Address $robotAddress
            if ($seeded) { Write-Info "Host key recorded in $(Join-Path $env:USERPROFILE '.ssh\known_hosts')." }
            else { Write-Info 'Could not pre-record the host key (ssh-keyscan failed); the key install accepts it on first connect.' }
        }
        else {
            Write-Info 'ssh-keyscan not found; the key install accepts the robot host key on first connect.'
        }

        Write-Host ''
        Write-Host '    Copying your public key to the roboRIO.'
        Write-Host '    If ssh asks for a password, type the lvuser password (a default roboRIO image has none - just press Enter).'
        Write-Host ''
        $copied = Install-PublicKeyOnRobot -SshExe $Ssh.Ssh -Target $robotTarget -PublicKeyPath $keyPair.Public -IdentityFile $identityFile
        Write-Host ''

        $probe = Get-RobotSshProbe -SshExe $Ssh.Ssh -Target $robotTarget -IdentityFile $identityFile
        if ($probe.Ok) {
            Write-Ok "Non-interactive SSH to $robotTarget now works."
            return [pscustomobject]@{ Status = 'ok'; IdentityFile = $identityFile }
        }
        if ($probe.HostKeyFailed) {
            Write-Warn "ssh still rejects the robot's host key: $($probe.Output)"
        }
        elseif (-not $probe.Output) {
            Write-Warn 'The robot did not answer when SSH was re-tested; check the Ethernet tether.'
        }
        elseif (-not $copied) { Write-Warn "Copying the public key to the roboRIO failed. ssh said: $($probe.Output)" }
        else { Write-Warn "The key was copied but passwordless login still does not work. ssh said: $($probe.Output)" }
        if (-not (Read-YesNo -Prompt 'Try the SSH key setup again?' -Default $true)) {
            return [pscustomobject]@{ Status = 'failed'; IdentityFile = $identityFile }
        }
    }
}

# ---- USB disk helpers --------------------------------------------------------
function Get-MatchingUsbDisks {
    param([string]$VidPid, [string]$Serial)
    return @(Get-UsbDisks | Where-Object { Test-UsbDiskMatches -Disk $_ -VidPid $VidPid -Serial $Serial })
}

function Get-StickIdentity {
    param([pscustomobject]$Disk)
    $vidPid = ''
    # UsbDeviceId is the USB node (VID_xxxx&PID_yyyy) - the only place it appears for a
    # UASP drive, whose disk PNPDeviceID is a SCSI\ one.
    foreach ($target in @($Disk.UsbDeviceId, $Disk.ParentDeviceId, $Disk.PnpDeviceId)) {
        if ($target -and $target -match '(VID_[0-9A-Fa-f]{4}&PID_[0-9A-Fa-f]{4})') {
            $vidPid = $Matches[1]
            break
        }
    }
    if (-not $vidPid) {
        foreach ($target in @($Disk.UsbDeviceId, $Disk.ParentDeviceId, $Disk.PnpDeviceId)) {
            if ($target -and $target -match '(VEN_[^&\\]+&PROD_[^&\\]+)') {
                $vidPid = $Matches[1]
                break
            }
        }
    }
    $serial = ([string]$Disk.SerialNumber) -replace '\s', ''
    return [pscustomobject]@{
        VendorProductId = $vidPid.ToUpperInvariant()
        SerialNumber    = $serial.Trim()
    }
}

function Get-ReadyDriveLetter {
    param([int]$DiskIndex, [int]$TimeoutSeconds = 20)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $systemDrive = Get-SystemDriveLetter
    do {
        $letter = Get-DriveLetterForDisk -DiskIndex $DiskIndex
        if ($letter -and ($letter -ine $systemDrive)) {
            $volume = Get-MountedVolume -DriveLetter $letter
            if ($volume -and $volume.FileSystem -and $volume.FileSystem -ne 'RAW') { return $letter }
        }
        Start-Sleep -Milliseconds 1000
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Select-DiskFromList {
    param([pscustomobject[]]$Disks, [string]$Prompt)
    if ($Disks.Count -eq 1) { return $Disks[0] }
    while ($true) {
        Write-Host "    $Prompt"
        for ($i = 0; $i -lt $Disks.Count; $i++) {
            $disk = $Disks[$i]
            $serialText = if ($disk.SerialNumber) { $disk.SerialNumber } else { 'none' }
            Write-Host ("      [{0}] {1} (serial: {2})" -f ($i + 1), $disk.Model, $serialText)
        }
        $pick = Read-Host '    Enter the number of the stick (or 0 to rescan)'
        if ($pick -match '^\s*0\s*$') { return $null }
        $index = 0
        if ([int]::TryParse($pick, [ref]$index) -and $index -ge 1 -and $index -le $Disks.Count) {
            return $Disks[$index - 1]
        }
        Write-Warn 'Please enter one of the numbers shown.'
    }
}

function Find-UsbStick {
    <#
        Prompts for the stick to be inserted and returns the disk object it belongs to.
        Disks that were not present before the prompt are preferred; if nothing new
        showed up, any connected USB disk is offered instead (the stick may already be
        plugged in).
    #>
    $before = @(Get-UsbDisks)
    $beforeIds = @($before | ForEach-Object { $_.PnpDeviceId })

    while ($true) {
        Write-Host ''
        Write-Host '    Insert the USB log stick into the laptop now, then press Enter.'
        Write-Host '    (It only reads the stick hardware ID - nothing is written to it yet.)'
        $null = Read-Host 'Press Enter when the stick is inserted'

        $after = @(Get-UsbDisks)
        if ($after.Count -eq 0) {
            Write-Warn 'No USB disk is connected. Insert the stick and try again (Ctrl+C to abort).'
            continue
        }

        $new = @($after | Where-Object { $beforeIds -notcontains $_.PnpDeviceId })
        if ($new.Count -gt 0) {
            $disk = Select-DiskFromList -Disks @($new) -Prompt 'New USB disk(s) detected - pick the log stick:'
            if ($disk) { return $disk }
            continue
        }

        Write-Info 'No new USB disk appeared - checking the USB disks already connected.'
        $disk = Select-DiskFromList -Disks @($after) -Prompt 'Connected USB disk(s) - pick the log stick:'
        if ($disk) { return $disk }
    }
}

# ---- Scheduled task helpers --------------------------------------------------
function Get-TaskActionText {
    param([string]$TaskName)
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { return '' }
    $texts = @()
    foreach ($action in @($task.Actions)) { $texts += [string]$action.Arguments }
    return ($texts -join ' ')
}

function Get-TaskArgumentValue {
    param([string]$Text, [string]$Name)
    if (-not $Text) { return '' }
    $pattern = '-' + [regex]::Escape($Name) + "\s+'([^']*)'"
    $match = [regex]::Match($Text, $pattern)
    if ($match.Success) { return $match.Groups[1].Value }
    return ''
}

function Test-TaskArguments {
    param(
        [string]$TaskName,
        [string[]]$RequiredArguments = @(),
        [string[]]$ForbiddenArguments = @()
    )
    $text = Get-TaskActionText -TaskName $TaskName
    if (-not $text) { return $false }
    # A trailing boundary keeps '-Hours 4' from matching an existing '-Hours 48'.
    foreach ($needle in $RequiredArguments) {
        $pattern = [regex]::Escape($needle) + '(?=\s|$)'
        if (-not [regex]::IsMatch($text, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return $false }
    }
    foreach ($needle in $ForbiddenArguments) {
        if ($text.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $false }
    }
    return $true
}

function Test-TaskPrincipal {
    param([string]$TaskName, [string]$RunAsUser)
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { return $false }
    $principal = $task.Principal
    if (-not $principal) { return $false }
    $userText = [string]$principal.UserId
    if ($RunAsUser -match '^(SYSTEM|NT AUTHORITY\\SYSTEM|S-1-5-18)$') {
        return ($userText -match '(?i)(SYSTEM|S-1-5-18)')
    }
    return ($userText -ieq $RunAsUser)
}

function Test-UsbTaskTriggers {
    <#
        Checks the exported task XML for the USB arrival event trigger. A task with matching
        arguments but a wrong or missing event subscription would never fire.
    #>
    param([string]$TaskName)
    try {
        $xml = Export-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if (-not $xml) { return $false }
        if ($xml -notmatch '<EventTrigger>') { return $false }
        if ($xml -notmatch 'Microsoft-Windows-UserPnp') { return $false }
        if ($xml -notmatch 'EventID=20001') { return $false }
        return $true
    }
    catch {
        return $false
    }
}

function Test-PullTaskTriggers {
    <#
        Checks the exported task XML for the network-connected event trigger, the logon
        trigger and its repetition interval (serialised as an xs:duration, e.g. PT5M or PT1H).
    #>
    param([string]$TaskName, [int]$RepeatMinutes)
    try {
        $xml = Export-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if (-not $xml) { return $false }
        if ($xml -notmatch '<EventTrigger>') { return $false }
        if ($xml -notmatch 'Microsoft-Windows-NetworkProfile') { return $false }
        if ($xml -notmatch 'EventID=10000') { return $false }
        if ($xml -notmatch '<LogonTrigger>') { return $false }
        $match = [regex]::Match($xml, '<Interval>([^<]+)</Interval>')
        if (-not $match.Success) { return $false }
        $span = [System.Xml.XmlConvert]::ToTimeSpan($match.Groups[1].Value)
        return ([int][Math]::Round($span.TotalMinutes) -eq $RepeatMinutes)
    }
    catch {
        return $false
    }
}

function Set-ScheduledTaskFromHelper {
    <#
        Registers (or leaves alone) one scheduled task by calling its install-*-task.ps1
        helper. When the task already has the expected arguments, principal and triggers
        it is only checked and, if disabled, re-enabled.
    #>
    param(
        [string]$TaskName,
        [string]$HelperScript,
        [hashtable]$HelperParameters,
        [string[]]$RequiredArguments = @(),
        [string[]]$ForbiddenArguments = @(),
        [bool]$AlreadyConfigured = $false,
        [switch]$ForceRegister,
        [switch]$PlanOnly
    )

    if ($AlreadyConfigured -and -not $ForceRegister) {
        Write-Ok "Scheduled task '$TaskName' is already configured."
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task -and $task.State -eq 'Disabled') {
            if ($PlanOnly) {
                Write-Plan "Would re-enable the disabled task '$TaskName'."
            }
            else {
                Enable-ScheduledTask -TaskName $TaskName | Out-Null
                Write-Ok "Re-enabled the disabled task '$TaskName'."
            }
        }
        return
    }

    $params = @{}
    foreach ($key in $HelperParameters.Keys) { $params[$key] = $HelperParameters[$key] }
    $params['Force'] = $true
    $helperName = Split-Path -Leaf $HelperScript

    if ($PlanOnly) {
        Write-Plan "Would register scheduled task '$TaskName' via $helperName"
        $params['DryRun'] = $true
        $out = & $HelperScript @params 6>&1
        foreach ($line in @($out)) {
            $text = [string]$line
            if ($text) { Write-Host "        $text" -ForegroundColor DarkGray }
        }
        return
    }

    Write-Info "Registering scheduled task '$TaskName'..."
    & $HelperScript @params 6>&1 | Out-Null

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { throw "Scheduled task '$TaskName' was not registered (helper: $helperName)." }
    if ($RequiredArguments.Count -gt 0) {
        if (-not (Test-TaskArguments -TaskName $TaskName -RequiredArguments $RequiredArguments -ForbiddenArguments $ForbiddenArguments)) {
            throw "Scheduled task '$TaskName' was registered but its arguments do not match the expected configuration."
        }
    }
    Write-Ok "Registered scheduled task '$TaskName'."
}

# ---- Uninstall ---------------------------------------------------------------
function Invoke-Uninstall {
    Write-Step 'Removing scheduled tasks'
    if (-not $DryRun -and -not (Test-IsAdmin)) {
        throw 'Uninstall needs administrator rights. Double-click install-pit-laptop.cmd, or run this from an elevated PowerShell prompt.'
    }
    foreach ($name in @($usbTaskName, $pullTaskName)) {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if (-not $task) {
            Write-Info "Scheduled task '$name' is not registered."
            continue
        }
        if ($DryRun) {
            Write-Plan "Would remove scheduled task '$name'."
            continue
        }
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Ok "Removed scheduled task '$name'."
    }
    if (-not $DryRun) { Write-Info 'Logs and log folders were left in place.' }
}

# ---- Main flow ---------------------------------------------------------------
function Invoke-Main {
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host '  Pit Laptop Setup - one-shot installer' -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host ("  Repo    : {0}" -f $script:RepoRoot)
    Write-Host ("  Account : {0}" -f $RunAsUser)
    if ($DryRun) { Write-Host '  Mode    : DRY RUN - no changes will be made' -ForegroundColor Yellow }
    if ($Uninstall) { Write-Host '  Mode    : UNINSTALL' -ForegroundColor Yellow }

    if ($Uninstall) {
        Invoke-Uninstall
        if ($script:FailureCount -gt 0) { exit 1 }
        exit 0
    }

    if ($RunAsUser -match '^(SYSTEM|NT AUTHORITY\\SYSTEM|S-1-5-18)$') {
        throw "-RunAsUser SYSTEM is not supported by this installer: the robot pull needs the logged-on user's SSH key and known_hosts, and the USB Shell eject verb needs an interactive desktop. Register UsbLogSync as SYSTEM separately with .\scripts\install-usb-log-sync-task.ps1 -RunAsUser SYSTEM -VendorProductId '<vid>'."
    }

    if (-not $DryRun -and -not (Test-IsAdmin)) {
        throw 'Administrator rights are required. Double-click install-pit-laptop.cmd (it asks for elevation), or run this from an elevated PowerShell prompt.'
    }

    # ---------------------------------------------------------------- [1] prereqs
    Write-Step 'Checking prerequisites'

    if ($DryRun -and -not (Test-IsAdmin)) {
        Write-Info 'Administrator rights: not elevated (fine for -DryRun; the real run needs elevation).'
    }
    else {
        Write-Ok 'Administrator rights: OK.'
    }

    if (-not $DryRun) {
        try {
            # UAC over-the-shoulder elevation runs as the admin who typed the credentials,
            # not the logged-on pit user. Both tasks and the SSH key follow this account.
            $consoleUser = [string](Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
            $currentUser = "$env:USERDOMAIN\$env:USERNAME"
            if ($consoleUser -and ($consoleUser -ine $currentUser)) {
                Write-Warn "This shell is elevated as '$currentUser' but the logged-on user is '$consoleUser'."
                Write-Warn "The SSH key and both tasks belong to the elevated account. If the laptop is used as '$consoleUser', re-run with -RunAsUser '$consoleUser' (and set up the SSH key from that account)."
            }
        }
        catch {
            # Best-effort check only.
        }
    }

    $requiredFiles = @(
        'usb-log-sync.ps1'
        'install-usb-log-sync-task.ps1'
        'pull-robot-logs.ps1'
        'pull_robot_logs.py'
        'install-pull-robot-logs-task.ps1'
        'lib\PitCommon.ps1'
    )
    $missing = @()
    foreach ($file in $requiredFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $script:ScriptDir $file) -PathType Leaf)) { $missing += $file }
    }
    if ($missing.Count -gt 0) {
        throw "Repo is incomplete - missing: $($missing -join ', ') (expected in $($script:ScriptDir))."
    }
    Write-Ok 'Repo files: OK.'

    try {
        $qualifier = Split-Path -Qualifier $script:ScriptDir
        $logical = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID = '" + $qualifier + "'") -ErrorAction SilentlyContinue
        if ($logical -and $logical.DriveType -eq 2) {
            Write-Warn "This repo is on a removable drive ($qualifier). The scheduled tasks point at it, so it must stay plugged in - clone the repo onto the laptop's disk instead."
        }
    }
    catch {
        # Best-effort sanity check only.
    }

    $pythonExePinned = ''
    $python = Resolve-PythonInterpreter -Requested $PythonExe
    if ($python -and -not (Test-PythonIs3 -Interpreter $python)) {
        if ($DryRun) {
            Write-Plan "Python at '$($python.Exe)' is not Python 3 (a real run would stop here)."
            $python = $null
        }
        else {
            throw "Python 3 was not found ('$($python.Exe)' is not Python 3). Install Python 3 or pass -PythonExe with the full path to python.exe."
        }
    }
    if ($python) {
        $pythonExePinned = Get-PythonExePath -Interpreter $python
        Write-Ok "Python 3: $pythonExePinned"
    }
    elseif ($DryRun) {
        Write-Plan 'Python 3 was not found; a real run needs Python 3 (install it or pass -PythonExe with the full path to python.exe).'
    }
    else {
        throw 'Python 3 was not found. Install Python 3, or pass -PythonExe with the full path to python.exe.'
    }

    $ssh = Find-OpenSsh
    if (-not $ssh.Ok) {
        if ($DryRun) {
            Write-Plan 'OpenSSH client is missing; a real run would install the Windows capability OpenSSH.Client.'
        }
        else {
            Write-Info 'OpenSSH client not found - installing the Windows OpenSSH.Client capability...'
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' | Out-Null
            }
            catch {
                Write-Warn "Add-WindowsCapability failed: $($_.Exception.Message)"
            }
            finally {
                $ErrorActionPreference = $previous
            }
            $ssh = Find-OpenSsh
            if (-not $ssh.Ok) {
                throw 'The Windows OpenSSH client is not installed. Install it (Settings > Optional features > OpenSSH Client, or: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0) and re-run.'
            }
        }
    }
    if ($ssh.Ok) {
        if ($ssh.OnPath) {
            Write-Ok "OpenSSH client: $($ssh.Ssh)"
        }
        else {
            Write-Warn "OpenSSH client found at $($ssh.Ssh) but 'ssh'/'scp' are not on PATH. The robot pull task needs them on PATH."
        }
    }
    elseif ($DryRun) {
        Write-Warn 'OpenSSH client: not installed. The robot pull task will log an SSH error until it is installed.'
    }

    # ---------------------------------------------------------------- [2] folders
    Write-Step 'Preparing shared log folder'
    if (Test-Path -LiteralPath $LocalLogRoot) {
        Write-Ok "Shared log folder exists: $LocalLogRoot"
    }
    elseif ($DryRun) {
        Write-Plan "Would create $LocalLogRoot"
    }
    else {
        New-Item -ItemType Directory -Path $LocalLogRoot -Force | Out-Null
        Write-Ok "Created $LocalLogRoot"
    }

    # ------------------------------------------------------------ [3] robot SSH
    Write-Step 'Robot log pull - SSH key setup'
    $robotSshOk = $false
    $robotSshPlanned = $false
    $identityFile = ''
    if ($DryRun) {
        $existingPullArgs = Get-TaskActionText -TaskName $pullTaskName
        $identityFile = Get-TaskArgumentValue -Text $existingPullArgs -Name 'IdentityFile'
        $sshWorks = $false
        if ($ssh.Ok -and $ssh.OnPath) {
            if (Test-RobotSshReady -SshExe $ssh.Ssh -Target $robotTarget) {
                Write-Ok "Non-interactive SSH to $robotTarget already works."
                $sshWorks = $true
            }
            elseif ($identityFile -and (Test-RobotSshReady -SshExe $ssh.Ssh -Target $robotTarget -IdentityFile $identityFile)) {
                Write-Ok "Non-interactive SSH to $robotTarget already works with $identityFile."
                $sshWorks = $true
            }
        }
        if ($sshWorks) {
            $robotSshOk = $true
        }
        else {
            Write-Plan "Would prompt to tether the robot at $robotAddress and install the SSH key (if needed)."
            $robotSshPlanned = $true
        }
    }
    else {
        $sshSetup = Invoke-RobotSshSetup -Ssh $ssh
        if ($sshSetup.Status -eq 'ok') {
            $robotSshOk = $true
            $identityFile = [string]$sshSetup.IdentityFile
        }
        elseif ($sshSetup.Status -eq 'skipped') {
            $identityFile = [string]$sshSetup.IdentityFile
            Write-Warn 'SSH key setup skipped - the PullRobotLogs task will keep logging an SSH error until it is set up (see docs/RobotLogPull.md).'
        }
        else {
            Write-Fail 'SSH key setup did not succeed.'
        }
    }

    # ------------------------------------------------------------- [4] USB stick
    Write-Step 'USB log sharing - identifying the stick'

    $usbIdentity = $null
    $usbSource = ''

    if ($VendorProductId) {
        $vidPid = $VendorProductId.Trim().ToUpperInvariant()
        $serial = (($SerialNumber -replace '\s', '')).Trim()
        if ($vidPid -notmatch '(?i)^(VID_[0-9A-F]{4}&PID_[0-9A-F]{4}|VEN_[^&]+&PROD_[^&]+)$') {
            Write-Warn "'$vidPid' does not look like 'VID_xxxx&PID_xxxx' or 'VEN_xxx&PROD_xxx'. Continuing anyway."
        }
        $usbIdentity = [pscustomobject]@{
            VendorProductId = $vidPid
            SerialNumber    = $serial
            Model           = '(from -VendorProductId)'
            DiskIndex       = $null
        }
        $usbSource = 'command-line arguments'
    }
    else {
        $existingArgs = Get-TaskActionText -TaskName $usbTaskName
        $existingVid = Get-TaskArgumentValue -Text $existingArgs -Name 'VendorProductId'
        if ($existingVid) {
            $usbIdentity = [pscustomobject]@{
                VendorProductId = $existingVid
                SerialNumber    = (Get-TaskArgumentValue -Text $existingArgs -Name 'SerialNumber')
                Model           = "(existing '$usbTaskName' task)"
                DiskIndex       = $null
            }
            $usbSource = "existing '$usbTaskName' task"
        }
        elseif (-not $DryRun) {
            $disk = Find-UsbStick
            $discovered = Get-StickIdentity -Disk $disk
            if (-not $discovered.VendorProductId) {
                throw "Could not read a USB VID/PID from '$($disk.PnpDeviceId)'. Compare the hardware ID in Device Manager (README Step 1) and pass -VendorProductId."
            }
            $usbIdentity = [pscustomobject]@{
                VendorProductId = $discovered.VendorProductId
                SerialNumber    = $discovered.SerialNumber
                Model           = $disk.Model
                DiskIndex       = $disk.DiskIndex
            }
            $usbSource = 'USB insertion prompt'
        }
        else {
            Write-Plan 'No existing UsbLogSync task and no -VendorProductId: a real run would prompt "insert the USB log stick now" and read its VID/PID and serial from PnP.'
        }
    }

    $serialText = 'any serial (matched by model only)'
    if ($usbIdentity) {
        if ($usbIdentity.SerialNumber) { $serialText = "serial $($usbIdentity.SerialNumber)" }
        Write-Ok ("USB stick: {0}, {1} [{2}]" -f $usbIdentity.VendorProductId, $serialText, $usbSource)

        if (-not $usbIdentity.SerialNumber) {
            Write-Warn 'This stick has no serial number (some cheap bridges report none). Any stick of the same model will be used - keep the log stick in a drawer or use another stick.'
        }
        if ($usbSource -like "existing*" -and -not $VendorProductId) {
            Write-Info "Re-run with -VendorProductId '<vid>' -SerialNumber '<serial>' to point at a different stick."
        }
    }

    $usbMounted = $false
    if (-not $usbIdentity) {
        Write-Plan 'Would check whether the stick is connected and create the exchange folder on it.'
    }
    elseif ($DryRun) {
        $matching = @(Get-MatchingUsbDisks -VidPid $usbIdentity.VendorProductId -Serial $usbIdentity.SerialNumber)
        if ($matching.Count -gt 0) {
            $letter = Get-DriveLetterForDisk -DiskIndex $matching[0].DiskIndex
            if ($letter) {
                Write-Ok "Matching USB stick is connected at ${letter}:."
                Write-Plan "Would make sure the exchange folder ${letter}:\$StickFolder exists."
            }
            else {
                Write-Info 'Matching USB stick is connected but no drive letter is mounted yet.'
            }
        }
        else {
            Write-Info 'No matching USB stick is connected right now.'
        }
    }
    else {
        $matching = @(Get-MatchingUsbDisks -VidPid $usbIdentity.VendorProductId -Serial $usbIdentity.SerialNumber)
        if ($matching.Count -eq 0) {
            Write-Warn "No matching USB stick is connected right now ($($usbIdentity.VendorProductId), $serialText)."
            Write-Warn 'That is fine: the scheduled task runs whenever the stick is inserted later.'
        }
        else {
            $letter = Get-ReadyDriveLetter -DiskIndex $matching[0].DiskIndex -TimeoutSeconds 20
            if ($letter) {
                $usbMounted = $true
                Write-Ok "USB stick connected and mounted at ${letter}: ($($matching[0].Model))."
                $stickRoot = "${letter}:\$StickFolder"
                if (-not (Test-Path -LiteralPath $stickRoot)) {
                    New-Item -ItemType Directory -Path $stickRoot -Force | Out-Null
                }
                Write-Ok "Exchange folder ready: $stickRoot"
            }
            else {
                Write-Warn 'USB stick is connected but no usable drive letter appeared within 20 s (RAW volume?). The task will wait for it on insert.'
            }
        }
    }

    # ------------------------------------------------------- [5] register tasks
    Write-Step 'Registering scheduled tasks'

    $hoursText = $Hours.ToString([System.Globalization.CultureInfo]::InvariantCulture)

    $pullRequired = @(
        "-Hours $hoursText"
        "-Dest '$LocalLogRoot'"
        "-LogPath '$pullLogPath'"
    )
    $pullForbidden = @()
    if ($pythonExePinned) {
        $pullRequired += "-PythonExe '$pythonExePinned'"
    }
    else {
        $pullForbidden += '-PythonExe'
    }
    if ($identityFile) {
        $pullRequired += "-IdentityFile '$identityFile'"
    }
    else {
        $pullForbidden += '-IdentityFile'
    }

    $pullConfigured = (Test-TaskArguments -TaskName $pullTaskName -RequiredArguments $pullRequired -ForbiddenArguments $pullForbidden) -and
                      (Test-TaskPrincipal -TaskName $pullTaskName -RunAsUser $RunAsUser) -and
                      (Test-PullTaskTriggers -TaskName $pullTaskName -RepeatMinutes $RepeatMinutes)

    $pullHelperParams = @{
        Hours         = $Hours
        Dest          = $LocalLogRoot
        RepeatMinutes = $RepeatMinutes
        LogPath       = $pullLogPath
        RunAsUser     = $RunAsUser
    }
    if ($pythonExePinned) { $pullHelperParams['PythonExe'] = $pythonExePinned }
    if ($identityFile) { $pullHelperParams['IdentityFile'] = $identityFile }

    Set-ScheduledTaskFromHelper -TaskName $pullTaskName -HelperScript $pullHelperPath `
        -HelperParameters $pullHelperParams `
        -RequiredArguments $pullRequired -ForbiddenArguments $pullForbidden `
        -AlreadyConfigured $pullConfigured -ForceRegister:$Force -PlanOnly:$DryRun

    if ($usbIdentity) {
        $usbRequired = @(
            "-VendorProductId '$($usbIdentity.VendorProductId)'"
            "-LocalLogRoot '$LocalLogRoot'"
            "-StickFolder '$StickFolder'"
            "-LogPath '$usbLogPath'"
        )
        $usbForbidden = @()
        if ($usbIdentity.SerialNumber) {
            $usbRequired += "-SerialNumber '$($usbIdentity.SerialNumber)'"
        }
        else {
            $usbForbidden += '-SerialNumber'
        }

        $usbConfigured = (Test-TaskArguments -TaskName $usbTaskName -RequiredArguments $usbRequired -ForbiddenArguments $usbForbidden) -and
                         (Test-TaskPrincipal -TaskName $usbTaskName -RunAsUser $RunAsUser) -and
                         (Test-UsbTaskTriggers -TaskName $usbTaskName)

        $usbHelperParams = @{
            VendorProductId = $usbIdentity.VendorProductId
            LocalLogRoot    = $LocalLogRoot
            StickFolder     = $StickFolder
            LogPath         = $usbLogPath
            RunAsUser       = $RunAsUser
        }
        if ($usbIdentity.SerialNumber) { $usbHelperParams['SerialNumber'] = $usbIdentity.SerialNumber }

        Set-ScheduledTaskFromHelper -TaskName $usbTaskName -HelperScript $usbHelperPath `
            -HelperParameters $usbHelperParams `
            -RequiredArguments $usbRequired -ForbiddenArguments $usbForbidden `
            -AlreadyConfigured $usbConfigured -ForceRegister:$Force -PlanOnly:$DryRun
    }
    else {
        Write-Plan "Would register scheduled task '$usbTaskName' once the USB stick is known (-VendorProductId or the insert prompt)."
    }

    # ------------------------------------------------------------- [6] verify
    Write-Step 'Verifying'
    if ($DryRun) {
        Write-Info 'Dry run: nothing was registered, skipping verification.'
    }
    else {
        foreach ($name in @($pullTaskName, $usbTaskName)) {
            $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if (-not $task) {
                Write-Fail "Scheduled task '$name' is not registered."
            }
            elseif ($task.State -eq 'Disabled') {
                Write-Fail "Scheduled task '$name' is disabled."
            }
            else {
                Write-Ok "Scheduled task '$name' is registered and enabled."
            }
        }

        Write-Info 'Running the robot pull worker with -DryRun...'
        $pullTestArgs = @('-Hours', $hoursText, '-Dest', $LocalLogRoot, '-LogPath', $pullLogPath, '-DryRun')
        if ($pythonExePinned) { $pullTestArgs += @('-PythonExe', $pythonExePinned) }
        if ($identityFile) { $pullTestArgs += @('-IdentityFile', $identityFile) }
        $pullRes = Invoke-ChildPowerShell -ScriptPath $pullWrapperPath -Arguments $pullTestArgs
        if ($pullRes.ExitCode -eq 0) {
            Write-Ok 'Robot pull dry-run exited 0 (robot ready, or not tethered - both are normal).'
        }
        else {
            Write-Fail "Robot pull dry-run exited $($pullRes.ExitCode)."
            Write-IndentedTail -Text $pullRes.Output
        }

        if ($usbMounted) {
            Write-Info 'Running the USB sync worker once with -CopyOnly (syncs both ways, does not eject)...'
            $usbTestArgs = @(
                '-VendorProductId', $usbIdentity.VendorProductId
                '-LocalLogRoot', $LocalLogRoot
                '-StickFolder', $StickFolder
                '-LogPath', $usbLogPath
                '-ArrivalGraceSeconds', '0'
                '-MountTimeoutSeconds', '15'
                '-CopyOnly'
            )
            if ($usbIdentity.SerialNumber) { $usbTestArgs += @('-SerialNumber', $usbIdentity.SerialNumber) }
            $usbRes = Invoke-ChildPowerShell -ScriptPath $usbWorkerPath -Arguments $usbTestArgs
            if ($usbRes.ExitCode -eq 0) {
                Write-Ok 'USB copy-only sync test passed (stick left mounted; it is ejected on the next insertion).'
                $summary = @($usbRes.Output -split "`r?`n" | Where-Object { $_ -match 'Sync summary' }) | Select-Object -First 1
                if ($summary) { Write-Info $summary.Trim() }
            }
            else {
                Write-Fail "USB copy-only sync test exited $($usbRes.ExitCode)."
                Write-IndentedTail -Text $usbRes.Output
            }
        }
        else {
            Write-Info 'Skipping the USB copy-only sync test: the stick is not mounted right now.'
            Write-Info 'Plug the stick in and run:  Start-ScheduledTask -TaskName UsbLogSync'
        }
    }

    # ------------------------------------------------------------- summary
    Write-Host ''
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host '  Summary' -ForegroundColor Cyan
    Write-Host '=========================================================' -ForegroundColor Cyan
    Write-Host ("  Shared log folder : {0}" -f $LocalLogRoot)
    $robotSummary = 'SSH not verified'
    if ($robotSshOk) {
        $robotSummary = 'SSH ready'
        if ($identityFile) { $robotSummary = "SSH ready (key: $identityFile)" }
    }
    elseif ($robotSshPlanned) {
        $robotSummary = 'dry run: the SSH key would be installed if needed'
    }
    Write-Host ("  Robot pull        : task '{0}', {1}" -f $pullTaskName, $robotSummary)
    $identitySummary = 'not detected (dry run)'
    if ($usbIdentity) {
        $identitySummary = $usbIdentity.VendorProductId
        if ($usbIdentity.SerialNumber) { $identitySummary = "$identitySummary, serial $($usbIdentity.SerialNumber)" }
    }
    Write-Host ("  USB stick         : {0}" -f $identitySummary)
    $tasksSummary = "$pullTaskName, $usbTaskName"
    if (-not $usbIdentity) { $tasksSummary = "$pullTaskName, $usbTaskName (once the stick is known)" }
    Write-Host ("  Tasks             : {0}" -f $tasksSummary)
    Write-Host ("  Logs              : {0}" -f $pullLogPath)
    Write-Host ("                      {0}" -f $usbLogPath)

    if ($DryRun) {
        Write-Host ''
        Write-Host '  DRY RUN - nothing was changed.' -ForegroundColor Yellow
    }
    elseif ($script:FailureCount -gt 0) {
        Write-Host ''
        Write-Host ("  {0} check(s) failed - see the [FAIL] lines above." -f $script:FailureCount) -ForegroundColor Red
    }
    else {
        Write-Host ''
        Write-Host '  Setup complete.' -ForegroundColor Green
        Write-Host '  Next: tether the robot and watch the pull log; plug in the stick and it syncs and ejects.' -ForegroundColor Gray
    }

    if ($script:FailureCount -gt 0) { exit 1 }
    exit 0
}

# ---- Entry point -------------------------------------------------------------
# The Pester tests dot-source this file to reach the functions above; running it normally
# (double-click wrapper, or by hand) still executes the installer flow underneath.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if ($env:OS -ne 'Windows_NT') {
        throw 'This installer only runs on Windows.'
    }
    if ($RepeatMinutes -lt 1) {
        throw '-RepeatMinutes must be at least 1.'
    }
    if (-not ($Hours -gt 0)) {
        throw '-Hours must be greater than 0.'
    }
    if (-not $LocalLogRoot -or -not [System.IO.Path]::IsPathRooted($LocalLogRoot)) {
        throw "-LocalLogRoot must be an absolute path (e.g. C:\RobotLogs), got '$LocalLogRoot'."
    }
    if (-not $StickFolder -or $StickFolder -eq '.' -or $StickFolder -eq '..' -or $StickFolder -match '[\\/:*?"<>|]') {
        throw "-StickFolder must be a single folder name (no path separators, '..' or reserved characters), got '$StickFolder'."
    }
    Invoke-Main
}
catch {
    Write-Host ''
    Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
