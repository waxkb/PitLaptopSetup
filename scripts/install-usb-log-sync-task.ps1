#requires -Version 5.1
<#
.SYNOPSIS
    Registers the "UsbLogSync" scheduled task, triggered by a USB-arrival event.

.DESCRIPTION
    Run from an elevated PowerShell prompt. Creates a Task Scheduler task whose
    trigger is an "On an event" subscription against the System log
    (Microsoft-Windows-UserPnp, Event ID 20001 by default) and whose action runs
    usb-log-sync.ps1 for the currently logged-on user.

    The task is registered with an XML definition because New-ScheduledTaskTrigger
    cannot build event triggers.

.EXAMPLE
    .\install-usb-log-sync-task.ps1 -VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001234567890'

.EXAMPLE
    # Overwrite an existing task and log to a custom path
    .\install-usb-log-sync-task.ps1 -VendorProductId 'VID_090C&PID_1000' -Force `
        -LogPath 'C:\Logs\usb-log-sync.log'

.NOTES
    Requires administrator rights (the task is registered with HighestAvailable).
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'UsbLogSync',

    [Parameter(Mandatory)]
    [string]$VendorProductId,

    [string]$SerialNumber = '',

    # Defaults to usb-log-sync.ps1 next to this script; resolved in the body
    # because $PSScriptRoot is not yet populated when param defaults are evaluated.
    [string]$ScriptPath = '',

    [string]$LocalLogRoot = 'C:\RobotLogs',

    [string]$StickFolder = 'RobotLogs',

    [string]$LogPath = "$env:ProgramData\UsbLogSync\usb-log-sync.log",

    # Passed straight through to usb-log-sync.ps1 - see its comment-based help.
    [int]$MountTimeoutSeconds = 60,
    [int]$EjectTimeoutSeconds = 30,
    [int]$ArrivalGraceSeconds = 120,

    # Passed straight through to usb-log-sync.ps1 (mutually exclusive).
    [switch]$CopyOnly,
    [switch]$EjectOnly,

    # Event log / provider / ID of the USB arrival event. Confirm these on your own
    # machine first - see the README section "Find the USB arrival event".
    [string]$EventLog = 'System',
    [string]$EventProvider = 'Microsoft-Windows-UserPnp',
    [int]$EventId = 20001,

    # Account the task runs as. Must be a logged-on interactive user for the Shell
    # "Eject" verb to work; use 'SYSTEM' only if the machine must work at the lock screen
    # (eject then falls back to mountvol /p).
    [string]$RunAsUser = "$env:USERDOMAIN\$env:USERNAME",

    # Replace an existing task with the same name without prompting.
    [switch]$Force,

    # Print the generated task XML and exit without registering anything.
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

if (-not $ScriptPath) {
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $ScriptPath = Join-Path $scriptDir 'usb-log-sync.ps1'
}
if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
    throw "Script not found: $ScriptPath"
}
# Resolve so the registered task points at an absolute, canonical path.
$ScriptPath = (Resolve-Path -LiteralPath $ScriptPath -ErrorAction Stop).Path

if ($SerialNumber -and $SerialNumber -notmatch '^[A-Za-z0-9_\-]+$') {
    Write-Warning "SerialNumber '$SerialNumber' contains unusual characters; verify it matches the value shown in Task Scheduler history."
}

if (-not $StickFolder -or $StickFolder -eq '.' -or $StickFolder -eq '..' -or $StickFolder -match '[\\/:*?"<>|]') {
    throw "-StickFolder must be a single folder name (no path separators, '..' or reserved characters), got '$StickFolder'."
}

if ($CopyOnly -and $EjectOnly) {
    throw "-CopyOnly and -EjectOnly are mutually exclusive."
}

# The action arguments wrap each value in single quotes; an embedded quote would end the
# literal early and produce a task that starts but cannot parse its own arguments.
$singleQuotedValues = @(
    [pscustomobject]@{ Name = 'VendorProductId'; Value = $VendorProductId }
    [pscustomobject]@{ Name = 'SerialNumber'; Value = $SerialNumber }
    [pscustomobject]@{ Name = 'LocalLogRoot'; Value = $LocalLogRoot }
    [pscustomobject]@{ Name = 'StickFolder'; Value = $StickFolder }
    [pscustomobject]@{ Name = 'LogPath'; Value = $LogPath }
)
foreach ($entry in $singleQuotedValues) {
    if ($entry.Value -and $entry.Value.Contains("'")) {
        throw "-$($entry.Name) contains a single quote, which cannot be passed through the task action arguments. Pick a value without one."
    }
}

# These two are interpolated into the event-query XML, so quotes and angle brackets would
# break the subscription.
if ($EventLog -match "['`"<>&]" -or $EventProvider -match "['`"<>&]") {
    throw "-EventLog / -EventProvider must not contain quotes or XML special characters (got '$EventLog' / '$EventProvider')."
}

# ---- Build the action arguments ---------------------------------------------
$quotedScript = '"' + $ScriptPath + '"'
$argList = @(
    '-NoProfile'
    '-NonInteractive'
    '-ExecutionPolicy Bypass'
    '-File', $quotedScript
    '-VendorProductId', "'$VendorProductId'"
    '-LocalLogRoot', "'$LocalLogRoot'"
    '-StickFolder', "'$StickFolder'"
    "-LogPath '$LogPath'"
    '-MountTimeoutSeconds', $MountTimeoutSeconds
    '-EjectTimeoutSeconds', $EjectTimeoutSeconds
    '-ArrivalGraceSeconds', $ArrivalGraceSeconds
)
if ($SerialNumber) { $argList += @('-SerialNumber', "'$SerialNumber'") }
if ($CopyOnly)     { $argList += '-CopyOnly' }
if ($EjectOnly)    { $argList += '-EjectOnly' }
$arguments = $argList -join ' '

# ---- Build the event subscription -------------------------------------------
# Task Scheduler stores the subscription as XML-escaped text inside the task XML.
$subscription = @"
<QueryList><Query Id="0" Path="$EventLog"><Select Path="$EventLog">*[System[Provider[@Name='$EventProvider'] and EventID=$EventId]]</Select></Query></QueryList>
"@.Trim()

$escapedSubscription = [System.Security.SecurityElement]::Escape($subscription)
$escapedArguments    = [System.Security.SecurityElement]::Escape($arguments)
$escapedUser         = [System.Security.SecurityElement]::Escape($RunAsUser)
$logonType           = if ($RunAsUser -match '^(SYSTEM|NT AUTHORITY\\SYSTEM|S-1-5-18)$') { 'ServiceAccount' } else { 'InteractiveToken' }
$escapedDescription  = [System.Security.SecurityElement]::Escape(
    "Runs $ScriptPath when $EventProvider event $EventId appears in the $EventLog log. Syncs log files between this computer and the matching USB stick, then ejects it."
)

$taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>$escapedDescription</Description>
    <Author>$escapedUser</Author>
  </RegistrationInfo>
  <Triggers>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>$escapedSubscription</Subscription>
      <!-- Wait a few seconds so the hotplug event processing settles before we scan for the volume. -->
      <Delay>PT5S</Delay>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$escapedUser</UserId>
      <LogonType>$logonType</LogonType>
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
      <Arguments>$escapedArguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@

# The dry run happens before anything touches the Task Scheduler cmdlets, so the preview
# also works without elevation and outside Windows.
if ($DryRun) {
    Write-Host "Dry run - task XML that would be registered:"
    Write-Host $taskXml
    Write-Host ""
    # Parse it to prove the XML is well-formed before anyone pastes it into Task Scheduler.
    [void][xml]$taskXml
    Write-Host "XML parses OK."
    return
}

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing -and -not $Force) {
    throw "A task named '$TaskName' already exists. Re-run with -Force to replace it."
}

$null = Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -Force:$Force

Write-Host "Registered scheduled task '$TaskName'." -ForegroundColor Green
Write-Host "  Trigger : $EventLog / $EventProvider / Event ID $EventId (+5s delay)"
Write-Host "  Action  : powershell.exe $arguments"
Write-Host "  Runs as : $RunAsUser ($logonType, HighestAvailable)"
Write-Host ""
Write-Host "Task definition (also visible via: schtasks /query /tn $TaskName /xml):"
Write-Host $taskXml
Write-Host ""
Write-Host "Test it now without unplugging anything:"
Write-Host "  Start-ScheduledTask -TaskName '$TaskName'"
Write-Host "Or run the script directly:"
Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`" -VendorProductId '$VendorProductId' -LocalLogRoot '$LocalLogRoot' -StickFolder '$StickFolder' -CopyOnly"
