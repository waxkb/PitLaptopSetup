#requires -Version 5.1
<#
.SYNOPSIS
    Registers the "PullRobotLogs" scheduled task, which pulls recent roboRIO logs whenever
    the laptop joins the robot network.

.DESCRIPTION
    Run from an elevated PowerShell prompt. Creates a Task Scheduler task with two
    triggers, both running pull-robot-logs.ps1:

      1. On an event - Microsoft-Windows-NetworkProfile/Operational, Event ID 10000
         ("network connected"). Fires whenever Windows joins a network; the Python script
         exits immediately (and quietly) unless the roboRIO answers on its SSH port.
      2. At log on, repeated every -RepeatMinutes (default 5). Catches the case where the
         laptop was already on the robot network at logon or the network-profile event was
         missed. Also exits immediately when the robot is not reachable.

    The task must run as the logged-on interactive user: unattended SSH needs the user's
    SSH key and known_hosts from their profile. -IdentityFile pins a specific SSH private
    key instead of relying on the default key discovery.

    The event trigger is built as a CIM object (New-ScheduledTaskTrigger cannot create event
    triggers) and registered together with the logon trigger and task settings via
    Register-ScheduledTask, so no hand-written task XML is involved.

.EXAMPLE
    .\install-pull-robot-logs-task.ps1

.EXAMPLE
    # Overwrite an existing task, look back 12 hours, log to a custom path
    .\install-pull-robot-logs-task.ps1 -Hours 12 -Force `
        -LogPath 'C:\Logs\robot-log-pull.log'

.NOTES
    Requires administrator rights. See docs/RobotLogPull.md for the one-time SSH key setup.
    Register the task as the logged-on interactive user (the default), not SYSTEM, because
    the SSH key and known_hosts live in that user's profile.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'PullRobotLogs',

    # Defaults to pull-robot-logs.ps1 next to this script; resolved in the body
    # because $PSScriptRoot is not yet populated when param defaults are evaluated.
    [string]$ScriptPath = '',

    # Passed through to pull-robot-logs.ps1. Empty = auto-detect python/python3/py.
    [string]$PythonExe = '',

    # Optional SSH private key passed through to pull-robot-logs.ps1 (ssh -i).
    [string]$IdentityFile = '',

    # How far back to look for logs, in hours.
    [double]$Hours = 48,

    # Local folder to download logs into. Keep it at the USB log sync's -LocalLogRoot so
    # pulled logs are picked up by the stick automatically.
    [string]$Dest = 'C:\RobotLogs',

    [string]$LogPath = "$env:ProgramData\RobotLogPull\robot-log-pull.log",

    # Repetition interval for the logon trigger, in minutes.
    [int]$RepeatMinutes = 5,

    # Event log / provider / ID of the "network connected" event.
    [string]$EventLog = 'Microsoft-Windows-NetworkProfile/Operational',
    [string]$EventProvider = 'Microsoft-Windows-NetworkProfile',
    [int]$EventId = 10000,

    # Account the task runs as. Must be the logged-on interactive user so the SSH key /
    # known_hosts in that profile are available and the log folder is writable.
    [string]$RunAsUser = "$env:USERDOMAIN\$env:USERNAME",

    # Skip the logon-trigger + repetition safety net (event trigger only).
    [switch]$NoLogonTrigger,

    # Skip the network-connected event trigger (logon + repetition only).
    [switch]$NoNetworkTrigger,

    # Replace an existing task with the same name without prompting.
    [switch]$Force,

    # Print what would be registered and exit without registering anything.
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

if (-not $ScriptPath) {
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $ScriptPath = Join-Path $scriptDir 'pull-robot-logs.ps1'
}
if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
    throw "Script not found: $ScriptPath"
}
# Resolve so the registered task points at an absolute, canonical path.
$ScriptPath = (Resolve-Path -LiteralPath $ScriptPath -ErrorAction Stop).Path

if ($NoLogonTrigger -and $NoNetworkTrigger) {
    throw "-NoLogonTrigger and -NoNetworkTrigger together would leave the task without any trigger."
}

if ($RepeatMinutes -lt 1) {
    throw "-RepeatMinutes must be at least 1."
}
if ($Hours -le 0) {
    throw "-Hours must be greater than 0."
}

if ($RunAsUser -match '^(SYSTEM|NT AUTHORITY\\SYSTEM|S-1-5-18)$') {
    throw "The PullRobotLogs task cannot run as SYSTEM: unattended SSH needs an SSH key and known_hosts from the logged-on user's profile. Use the logged-on user (the default) instead, or run as SYSTEM only the UsbLogSync task registered by install-usb-log-sync-task.ps1."
}

# The action arguments wrap each value in single quotes; an embedded quote would end the
# literal early and produce a task that starts but cannot parse its own arguments.
$singleQuotedValues = @(
    [pscustomobject]@{ Name = 'PythonExe'; Value = $PythonExe }
    [pscustomobject]@{ Name = 'IdentityFile'; Value = $IdentityFile }
    [pscustomobject]@{ Name = 'Dest'; Value = $Dest }
    [pscustomobject]@{ Name = 'LogPath'; Value = $LogPath }
)
foreach ($entry in $singleQuotedValues) {
    if ($entry.Value -and $entry.Value.Contains("'")) {
        throw "-$($entry.Name) contains a single quote, which cannot be passed through the task action arguments. Pick a value without one."
    }
}

# The event log / provider are interpolated into the event-query XML, so quotes and angle
# brackets would break the subscription.
if ($EventLog -match "['`"<>&]" -or $EventProvider -match "['`"<>&]") {
    throw "-EventLog / -EventProvider must not contain quotes or XML special characters (got '$EventLog' / '$EventProvider')."
}

# ---- Build the action arguments -----------------------------------------------
$quotedScript = '"' + $ScriptPath + '"'
# Format the double with the invariant culture: the joined argument string is written
# with the current culture otherwise, and "1.5" would become "1,5" on comma-decimal
# locales (which the task would then fail to bind).
$hoursText = $Hours.ToString([System.Globalization.CultureInfo]::InvariantCulture)
$argList = @(
    '-NoProfile'
    '-NonInteractive'
    '-ExecutionPolicy Bypass'
    '-File', $quotedScript
    '-Hours', $hoursText
    "-Dest '$Dest'"
    "-LogPath '$LogPath'"
)
if ($PythonExe) { $argList += @('-PythonExe', "'$PythonExe'") }
if ($IdentityFile) { $argList += @('-IdentityFile', "'$IdentityFile'") }
$arguments = $argList -join ' '
$logonType = 'InteractiveToken'

# ---- Build the event subscription ---------------------------------------------
$subscription = ''
if (-not $NoNetworkTrigger) {
    $subscription = "<QueryList><Query Id=`"0`" Path=`"$EventLog`"><Select Path=`"$EventLog`">*[System[Provider[@Name='$EventProvider'] and EventID=$EventId]]</Select></Query></QueryList>"
}

# The dry run happens before anything touches the Task Scheduler / CIM cmdlets, so the
# preview also works without elevation and outside Windows.
if ($DryRun) {
    Write-Host "Dry run - nothing registered."
    Write-Host "  Task name : $TaskName"
    Write-Host "  Action    : powershell.exe $arguments"
    Write-Host "  Runs as   : $RunAsUser ($logonType, HighestAvailable)"
    Write-Host "  Settings  : IgnoreNew, 10-minute limit, allowed on battery"
    if (-not $NoNetworkTrigger) {
        Write-Host "  Trigger 1 : event $EventId from $EventProvider in $EventLog (+5s delay)"
        Write-Host "              subscription: $subscription"
    }
    if (-not $NoLogonTrigger) {
        Write-Host "  Trigger 2 : at logon, repeating every $RepeatMinutes minute(s)"
    }
    return
}

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing -and -not $Force) {
    throw "A task named '$TaskName' already exists. Re-run with -Force to replace it."
}

# ---- Build the action ---------------------------------------------------------
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments

# ---- Build the triggers -------------------------------------------------------
$triggers = @()

if (-not $NoNetworkTrigger) {
    $eventTriggerClass = Get-CimClass -ClassName 'MSFT_TaskEventTrigger' -Namespace 'Root/Microsoft/Windows/TaskScheduler'
    $eventTrigger = New-CimInstance -CimClass $eventTriggerClass -ClientOnly
    $eventTrigger.Enabled = $true
    $eventTrigger.Subscription = $subscription
    # Let the adapter finish coming up before probing the robot.
    $eventTrigger.Delay = 'PT5S'
    $triggers += $eventTrigger
}

if (-not $NoLogonTrigger) {
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $RunAsUser
    # Borrow the Repetition object from a "once" trigger so the logon trigger repeats every
    # -RepeatMinutes without a stop time. There is no cmdlet switch for indefinite repetition.
    $templateTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $RepeatMinutes)
    $logonTrigger.Repetition = $templateTrigger.Repetition
    $triggers += $logonTrigger
}

# ---- Build the principal and settings ------------------------------------------
$principal = New-ScheduledTaskPrincipal -UserId $RunAsUser -LogonType $logonType -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$description = "Runs $ScriptPath when $EventProvider event $EventId appears in the $EventLog log and at logon. Pulls recent roboRIO logs over SSH when the robot is reachable."

$registerArgs = @{
    TaskName    = $TaskName
    Action      = $action
    Trigger     = $triggers
    Principal   = $principal
    Settings    = $settings
    Description = $description
}
if ($Force) { $registerArgs['Force'] = $true }

$null = Register-ScheduledTask @registerArgs

Write-Host "Registered scheduled task '$TaskName'." -ForegroundColor Green
Write-Host "  Action  : powershell.exe $arguments"
Write-Host "  Runs as : $RunAsUser ($logonType, HighestAvailable)"
if (-not $NoNetworkTrigger) {
    Write-Host "  Trigger : $EventLog / $EventProvider / Event ID $EventId (+5s delay)"
}
if (-not $NoLogonTrigger) {
    Write-Host "  Trigger : At log on, repeating every $RepeatMinutes minute(s)"
}
Write-Host ""
Write-Host "Task definition (also visible via: schtasks /query /tn $TaskName /xml):"
Write-Host ((Get-ScheduledTask -TaskName $TaskName | Export-ScheduledTask))
Write-Host ""
Write-Host "Test it now:"
Write-Host "  Start-ScheduledTask -TaskName '$TaskName'"
Write-Host "Or run the script directly (from the repo root):"
Write-Host "  python scripts\pull_robot_logs.py --hours $Hours --dry-run"
