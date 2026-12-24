#requires -Version 5.1
<#
    Shared helpers for the Pester test files in scripts/tests. Dot-source it from a
    BeforeAll block:

        . (Join-Path $PSScriptRoot 'TestHelpers.ps1')

    Nothing here touches the real Task Scheduler, CIM/WMI, storage stack or a real USB
    stick: the tests mock or stub those so they run on any OS with PowerShell 7 (and on
    Windows PowerShell 5.1 where Pester 5+ is installed).
#>

function Get-TestHostExe {
    <# The PowerShell executable running the tests (powershell.exe or pwsh). #>
    return [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
}

function Invoke-TestPwsh {
    <#
        Runs a script (or -Command text) in a child PowerShell process - the way Task
        Scheduler does - and returns its exit code and merged stdout/stderr. Used for the
        scripts that end in 'exit' and therefore cannot be dot-sourced.
    #>
    param(
        [string]$ScriptPath = '',
        [string[]]$Arguments = @(),
        [string]$Command = ''
    )
    $exe = Get-TestHostExe
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = @()
    $code = 0
    try {
        if ($Command) {
            $output = @(& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $Command 2>&1)
        }
        else {
            $output = @(& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ScriptPath @Arguments 2>&1)
        }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    $lines = @($output | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
    })
    # Drop ANSI colour codes and the ' | ' prefixes the host adds when it wraps output.
    $text = [regex]::Replace(($lines -join "`n"), "\x1b\[[0-9;]*[A-Za-z]", '')
    $flat = ((($text -replace '\s*\|\s*', ' ') -replace '\s+', ' ')).Trim()
    return [pscustomobject]@{
        ExitCode = $code
        Output   = $text
        Lines    = @($text -split "`n")
        # One unwrapped line: use this for assertions on error messages, which the child
        # host may line-wrap.
        Flat     = $flat
    }
}

function New-TempDir {
    param([string]$Prefix = 'pit-test')
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("{0}-{1}" -f $Prefix, [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

function Remove-TempDir {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Write-TestFile {
    <# Writes $Content to $Path (creating parent folders) and optionally backdates it. #>
    param(
        [string]$Path,
        [string]$Content = '',
        [datetime]$LastWriteUtc = [datetime]::MinValue
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    Set-Content -LiteralPath $Path -Value $Content -Encoding UTF8
    if ($LastWriteUtc -ne [datetime]::MinValue) {
        (Get-Item -LiteralPath $Path).LastWriteTimeUtc = $LastWriteUtc
    }
    return $Path
}

function New-FakeUsbDisk {
    <# The disk object shape Get-UsbDisks / Test-UsbDiskMatches work with. #>
    param(
        [int]$DiskIndex = 2,
        [string]$Model = 'SanDisk Ultra',
        [string]$PnpDeviceId = 'USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C530001234567890&0',
        [string]$ParentDeviceId = 'USB\VID_0781&PID_5583\4C530001234567890',
        [string]$UsbDeviceId = 'USB\VID_0781&PID_5583\4C530001234567890',
        [string]$SerialNumber = '4C530001234567890',
        [int64]$SizeBytes = 31000000000
    )
    return [pscustomobject]@{
        DiskIndex      = $DiskIndex
        Model          = $Model
        PnpDeviceId    = $PnpDeviceId
        ParentDeviceId = $ParentDeviceId
        UsbDeviceId    = $UsbDeviceId
        SerialNumber   = $SerialNumber
        SizeBytes      = $SizeBytes
    }
}

function Initialize-WindowsCmdletStubs {
    <#
        Defines inert stand-ins for the Windows-only cmdlets the scripts call, but only
        where the real cmdlet is missing (non-Windows hosts), so the dot-sourced functions
        can be called and mocked anywhere. On Windows the real cmdlets are left alone.
    #>
    if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
        function global:Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName, [string]$Filter)
            return @()
        }
    }
    if (-not (Get-Command -Name Get-CimAssociatedInstance -ErrorAction SilentlyContinue)) {
        function global:Get-CimAssociatedInstance {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline = $true)]$InputObject, [string]$ResultClassName)
            return @()
        }
    }
    if (-not (Get-Command -Name Get-PnpDeviceProperty -ErrorAction SilentlyContinue)) {
        function global:Get-PnpDeviceProperty {
            [CmdletBinding()]
            param([string]$InstanceId, [string]$KeyName)
            return $null
        }
    }
    if (-not (Get-Command -Name Get-Volume -ErrorAction SilentlyContinue)) {
        function global:Get-Volume {
            [CmdletBinding()]
            param([string]$DriveLetter)
            return $null
        }
    }
    if (-not (Get-Command -Name Get-Partition -ErrorAction SilentlyContinue)) {
        function global:Get-Partition {
            [CmdletBinding()]
            param([int]$DiskNumber)
            return @()
        }
    }
    if (-not (Get-Command -Name Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        function global:Get-ScheduledTask {
            [CmdletBinding()]
            param([string]$TaskName)
            return $null
        }
    }
    if (-not (Get-Command -Name Export-ScheduledTask -ErrorAction SilentlyContinue)) {
        function global:Export-ScheduledTask {
            [CmdletBinding()]
            param([string]$TaskName)
            return ''
        }
    }
    if (-not (Get-Command -Name Register-ScheduledTask -ErrorAction SilentlyContinue)) {
        function global:Register-ScheduledTask {
            [CmdletBinding()]
            param([string]$TaskName, [string]$Xml, [switch]$Force)
            return $null
        }
    }
    if (-not (Get-Command -Name Unregister-ScheduledTask -ErrorAction SilentlyContinue)) {
        function global:Unregister-ScheduledTask {
            [CmdletBinding()]
            param([string]$TaskName, [switch]$Confirm)
            return $null
        }
    }
    if (-not (Get-Command -Name Enable-ScheduledTask -ErrorAction SilentlyContinue)) {
        function global:Enable-ScheduledTask {
            [CmdletBinding()]
            param([string]$TaskName)
            return $null
        }
    }
}
