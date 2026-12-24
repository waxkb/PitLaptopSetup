#requires -Version 5.1
<#
.SYNOPSIS
    Runs scripts/pull_robot_logs.py from a Windows Task Scheduler task.

.DESCRIPTION
    Thin wrapper so Task Scheduler has something to start without caring where Python
    lives. All real work is done by pull_robot_logs.py next to this script: the
    robot-network guard, the wired-tether guard (no pulls over the robot's radio), the SSH
    check, and the fetch itself.

    The wrapper locates a Python interpreter (-PythonExe, then python/python3 on PATH, then
    the 'py' launcher), runs the Python script, and appends a line to the log if Python
    itself could not be started. The Python script writes its own timestamped lines to the
    same log (via --log). -IdentityFile is passed through to pull_robot_logs.py as
    --identity-file (an SSH private key for the robot login).

    Exit code is the Python script's exit code: 0 = pulled or nothing to do (including
    "not on the robot network"), 1 = real failure.

.EXAMPLE
    .\pull-robot-logs.ps1

.EXAMPLE
    .\pull-robot-logs.ps1 -Hours 12 -DryRun
#>
[CmdletBinding()]
param(
    # Python interpreter or command name. Auto-detected when empty.
    [string]$PythonExe = '',

    # SSH private key passed to pull_robot_logs.py --identity-file.
    [string]$IdentityFile = '',

    # Defaults to pull_robot_logs.py next to this script.
    [string]$ScriptPath = '',

    # How far back to look for logs, in hours.
    [double]$Hours = 48,

    # Local folder to download logs into. Defaults to the same folder the USB log sync uses.
    [string]$Dest = 'C:\RobotLogs',

    # Passed to pull_robot_logs.py --log.
    [string]$LogPath = "$env:ProgramData\RobotLogPull\robot-log-pull.log",

    # List what would be downloaded without downloading.
    [switch]$DryRun,

    # Skip the robot-network guard and try SSH anyway.
    [switch]$Force,

    # Pull even when the robot is reachable over Wi-Fi/radio instead of the wired tether.
    [switch]$AllowWireless
)

$ErrorActionPreference = 'Stop'

# Shared helpers (log trimming, Python detection) live in one library so this wrapper
# and the other pit laptop scripts stay in sync.
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$commonPath = Join-Path $scriptDir 'lib\PitCommon.ps1'
if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) {
    throw "Shared library not found at '$commonPath' - the repo is incomplete."
}
. $commonPath

function Write-WrapperLog {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Limit-LogFileSize -Path $LogPath
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    }
    catch {
        Write-Warning "Could not write to log '$LogPath': $($_.Exception.Message)"
    }
}

function Get-PullWorkerArguments {
    <#
        Builds the argument list handed to pull_robot_logs.py. -Hours is formatted with the
        invariant culture: a native-command argument is stringified with the current
        culture otherwise, and "1.5" would become "1,5" on comma-decimal locales.
    #>
    param(
        [pscustomobject]$Interpreter,
        [string]$ScriptPath,
        [double]$Hours = 48,
        [string]$Dest = 'C:\RobotLogs',
        [string]$LogPath = '',
        [string]$IdentityFile = '',
        [switch]$DryRun,
        [switch]$Force,
        [switch]$AllowWireless
    )

    $hoursText = $Hours.ToString([System.Globalization.CultureInfo]::InvariantCulture)

    $pythonArgs = @()
    if ($Interpreter.Prefix) { $pythonArgs += @($Interpreter.Prefix) }
    $pythonArgs += $ScriptPath
    $pythonArgs += @('--hours', $hoursText, '--dest', $Dest, '--log', $LogPath)
    if ($DryRun)        { $pythonArgs += '--dry-run' }
    if ($Force)         { $pythonArgs += '--force' }
    if ($AllowWireless) { $pythonArgs += '--allow-wireless' }
    if ($IdentityFile)  { $pythonArgs += @('--identity-file', $IdentityFile) }
    return $pythonArgs
}

# The Pester tests dot-source this file to reach the functions above; running it normally
# (Task Scheduler, or by hand) still executes the wrapper flow underneath.
if ($MyInvocation.InvocationName -eq '.') { return }

if (-not $ScriptPath) {
    $ScriptPath = Join-Path $scriptDir 'pull_robot_logs.py'
}
if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
    Write-WrapperLog "pull_robot_logs.py not found at '$ScriptPath'." 'ERROR'
    Write-Host "pull_robot_logs.py not found at '$ScriptPath'." -ForegroundColor Red
    exit 1
}
$ScriptPath = (Resolve-Path -LiteralPath $ScriptPath -ErrorAction Stop).Path

try {
    $python = Resolve-PythonInterpreter -Requested $PythonExe
    if (-not $python) {
        if ($PythonExe) {
            throw "Python interpreter '$PythonExe' was not found on PATH."
        }
        throw 'Python was not found. Install Python 3 or pass -PythonExe with the full path to python.exe.'
    }
}
catch {
    Write-WrapperLog $_.Exception.Message 'ERROR'
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}

$pythonArgs = Get-PullWorkerArguments -Interpreter $python -ScriptPath $ScriptPath `
    -Hours $Hours -Dest $Dest -LogPath $LogPath -IdentityFile $IdentityFile `
    -DryRun:$DryRun -Force:$Force -AllowWireless:$AllowWireless

# Under $ErrorActionPreference = 'Stop', any line the child writes to stderr becomes a
# terminating NativeCommandError because of 2>&1 - which would kill the wrapper before it
# can log the diagnostic. Relax the preference around the native call and restore it after.
$previousErrorAction = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$pythonExit = 1
$output = @()
try {
    $output = & $python.Exe @pythonArgs 2>&1
    if ($null -ne $LASTEXITCODE) { $pythonExit = $LASTEXITCODE }
}
catch {
    Write-WrapperLog "python: $($_.Exception.Message)" 'ERROR'
    $pythonExit = 1
}
finally {
    $ErrorActionPreference = $previousErrorAction
}

# The Python script already appended its own timestamped lines to the log; echo them to the
# console for manual runs, but only write to the log here if Python printed anything the
# script itself did not log (e.g. a syntax error or a crash before main()).
foreach ($line in @($output)) {
    $text = [string]$line
    if ($text) { Write-Host $text }
    if ($text -and $text -notmatch '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \[') {
        Write-WrapperLog "python: $text" 'ERROR'
    }
}

exit $pythonExit
