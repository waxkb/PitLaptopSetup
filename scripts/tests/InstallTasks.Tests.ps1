#requires -Version 5.1
<#
    Pester tests for the two scheduled-task installers:
      scripts/install-usb-log-sync-task.ps1
      scripts/install-pull-robot-logs-task.ps1

    Each installer is run as a child PowerShell process with -DryRun, so the real Task
    Scheduler / CIM cmdlets are never used and nothing is registered. That exercises the
    argument and XML building, the validation guards and the existing-task guard.

    Run from the repo root:  Invoke-Pester -Path scripts/tests
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')

    $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
    $script:UsbInstaller = Join-Path $script:ScriptsDir 'install-usb-log-sync-task.ps1'
    $script:PullInstaller = Join-Path $script:ScriptsDir 'install-pull-robot-logs-task.ps1'
    $script:UsbWorker = Join-Path $script:ScriptsDir 'usb-log-sync.ps1'
    $script:PullWrapper = Join-Path $script:ScriptsDir 'pull-robot-logs.ps1'

    function Get-UsbInstallerArguments {
        param(
            [string]$VendorProductId = 'VID_0781&PID_5583',
            [string]$SerialNumber = '4C530001234567890',
            [string]$StickFolder = 'RobotLogs',
            [string]$RunAsUser = 'PIT\pituser',
            [string[]]$Extra = @()
        )
        $result = @(
            '-VendorProductId', $VendorProductId
            '-LocalLogRoot', 'C:\RobotLogs'
            '-StickFolder', $StickFolder
            '-LogPath', 'C:\logs\usb.log'
            '-RunAsUser', $RunAsUser
        )
        if ($SerialNumber) { $result += @('-SerialNumber', $SerialNumber) }
        $result += $Extra
        $result += '-DryRun'
        return $result
    }

    function Get-PullInstallerArguments {
        param(
            [string]$Dest = 'C:\RobotLogs',
            [string]$LogPath = 'C:\logs\pull.log',
            [string]$RunAsUser = 'PIT\pituser',
            [string[]]$Extra = @()
        )
        $result = @('-Dest', $Dest, '-LogPath', $LogPath, '-RunAsUser', $RunAsUser)
        $result += $Extra
        $result += '-DryRun'
        return $result
    }

    function Get-ActionLine {
        param($Result)
        return (@($Result.Lines | Where-Object { $_ -match 'Action\s+:' }) | Select-Object -First 1)
    }

    function Get-TaskXmlFromDryRun {
        param([string]$Output)
        $match = [regex]::Match($Output, '(?s)<\?xml.*?</Task>')
        if (-not $match.Success) { return $null }
        return [xml]$match.Value
    }
}

Describe 'install-usb-log-sync-task.ps1' {
    It 'prints a well-formed task XML with the expected action and event trigger' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments)

        $res.ExitCode | Should -Be 0
        $res.Output | Should -Match 'XML parses OK'

        $taskXml = Get-TaskXmlFromDryRun -Output $res.Output
        $taskXml | Should -Not -BeNullOrEmpty

        $subscription = $taskXml.Task.Triggers.EventTrigger.Subscription
        $subscription | Should -Match 'Microsoft-Windows-UserPnp'
        $subscription | Should -Match 'EventID=20001'
        $taskXml.Task.Triggers.EventTrigger.Delay | Should -Be 'PT5S'

        $taskXml.Task.Actions.Exec.Command | Should -Be 'powershell.exe'
        $arguments = [string]$taskXml.Task.Actions.Exec.Arguments
        $filePattern = '-File "' + [regex]::Escape($script:UsbWorker) + '"'
        $arguments | Should -Match $filePattern
        $arguments | Should -Match "-VendorProductId 'VID_0781&PID_5583'"
        $arguments | Should -Match "-SerialNumber '4C530001234567890'"
        $arguments | Should -Match "-LocalLogRoot 'C:\\RobotLogs'"
        $arguments | Should -Match "-StickFolder 'RobotLogs'"
        $arguments | Should -Match "-LogPath 'C:\\logs\\usb.log'"

        $principal = $taskXml.Task.Principals.Principal
        $principal.UserId | Should -Be 'PIT\pituser'
        $principal.LogonType | Should -Be 'InteractiveToken'
        $principal.RunLevel | Should -Be 'HighestAvailable'

        $settings = $taskXml.Task.Settings
        $settings.MultipleInstancesPolicy | Should -Be 'IgnoreNew'
        $settings.ExecutionTimeLimit | Should -Be 'PT10M'
        $settings.DisallowStartIfOnBatteries | Should -Be 'false'
        $settings.StopIfGoingOnBatteries | Should -Be 'false'
        $settings.Enabled | Should -Be 'true'
    }

    It 'omits -SerialNumber when no serial is configured' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments -SerialNumber '')

        $res.ExitCode | Should -Be 0
        $taskXml = Get-TaskXmlFromDryRun -Output $res.Output
        ([string]$taskXml.Task.Actions.Exec.Arguments) | Should -Not -Match '-SerialNumber'
    }

    It 'passes the timeouts and the copy/eject mode flags through' {
        $arguments = Get-UsbInstallerArguments -Extra @('-MountTimeoutSeconds', '35', '-EjectTimeoutSeconds', '12', '-ArrivalGraceSeconds', '7', '-CopyOnly')

        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments $arguments

        $res.ExitCode | Should -Be 0
        $actionArgs = [string](Get-TaskXmlFromDryRun -Output $res.Output).Task.Actions.Exec.Arguments
        $actionArgs | Should -Match '-MountTimeoutSeconds 35'
        $actionArgs | Should -Match '-EjectTimeoutSeconds 12'
        $actionArgs | Should -Match '-ArrivalGraceSeconds 7'
        $actionArgs | Should -Match '-CopyOnly'
        $actionArgs | Should -Not -Match '-EjectOnly'
    }

    It 'uses the ServiceAccount logon type for SYSTEM' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments -RunAsUser 'SYSTEM')

        $res.ExitCode | Should -Be 0
        $taskXml = Get-TaskXmlFromDryRun -Output $res.Output
        $taskXml.Task.Principals.Principal.LogonType | Should -Be 'ServiceAccount'
        $taskXml.Task.Principals.Principal.UserId | Should -Be 'SYSTEM'
    }

    It 'rejects -CopyOnly together with -EjectOnly' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments @(
            '-VendorProductId', 'VID_0781&PID_5583', '-RunAsUser', 'PIT\pituser', '-CopyOnly', '-EjectOnly', '-DryRun'
        )

        $res.ExitCode | Should -Not -Be 0
        $res.Output | Should -Match 'mutually exclusive'
    }

    It 'rejects a single quote in a quoted argument value' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments -VendorProductId "VID_0781&PID_5583'")

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'single quote'
    }

    It 'rejects a -StickFolder that is not a plain folder name' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments -StickFolder '..\evil')

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'StickFolder must be a single folder name'
    }

    It 'rejects XML special characters in the event provider' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments -Extra @('-EventProvider', 'A&B'))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'must not contain quotes or XML special characters'
    }

    It 'fails when the worker script does not exist' {
        $res = Invoke-TestPwsh -ScriptPath $script:UsbInstaller -Arguments (Get-UsbInstallerArguments -Extra @('-ScriptPath', (Join-Path $script:ScriptsDir 'no-such-script.ps1')))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'Script not found'
    }

    It 'refuses to overwrite an existing task without -Force' {
        $installer = $script:UsbInstaller.Replace("'", "''")
        $simulated = "function global:Get-ScheduledTask { [CmdletBinding()] param([string]`$TaskName) [pscustomobject]@{ TaskName = `$TaskName } }; " +
                     "& '$installer' -VendorProductId 'VID_0781&PID_5583' -RunAsUser 'PIT\pituser'"

        $res = Invoke-TestPwsh -Command $simulated

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'already exists'
    }
}

Describe 'install-pull-robot-logs-task.ps1' {
    It 'prints the planned action, principal and both triggers' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments)

        $res.ExitCode | Should -Be 0
        $res.Output | Should -Match 'Dry run - nothing registered'
        $res.Output | Should -Match 'Task name : PullRobotLogs'
        $res.Output | Should -Match 'Runs as   : PIT\\pituser \(InteractiveToken, HighestAvailable\)'
        $res.Output | Should -Match 'Settings  : IgnoreNew, 10-minute limit, allowed on battery'
        $res.Output | Should -Match 'Trigger 1 : event 10000 from Microsoft-Windows-NetworkProfile in Microsoft-Windows-NetworkProfile/Operational'
        $res.Output | Should -Match 'subscription: <QueryList>'
        $res.Output | Should -Match 'EventID=10000'
        $res.Output | Should -Match 'Trigger 2 : at logon, repeating every 5 minute\(s\)'

        $actionLine = Get-ActionLine -Result $res
        $actionLine | Should -Not -BeNullOrEmpty
        $filePattern = '-File "' + [regex]::Escape($script:PullWrapper) + '"'
        $actionLine | Should -Match $filePattern
        $actionLine | Should -Match '-Hours 48'
        $actionLine | Should -Match "-Dest 'C:\\RobotLogs'"
        $actionLine | Should -Match "-LogPath 'C:\\logs\\pull\.log'"
        $actionLine | Should -Not -Match '-PythonExe|-IdentityFile'
    }

    It 'passes -PythonExe and -IdentityFile through to the wrapper' {
        $arguments = Get-PullInstallerArguments -Extra @('-PythonExe', 'C:\Python311\python.exe', '-IdentityFile', 'C:\keys\id_ed25519')
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments $arguments

        $res.ExitCode | Should -Be 0
        $actionLine = Get-ActionLine -Result $res
        $actionLine | Should -Match "-PythonExe 'C:\\Python311\\python\.exe'"
        $actionLine | Should -Match "-IdentityFile 'C:\\keys\\id_ed25519'"
    }

    It 'formats -Hours and -RepeatMinutes into the action' {
        $arguments = Get-PullInstallerArguments -Extra @('-Hours', '1.5', '-RepeatMinutes', '15')
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments $arguments

        $res.ExitCode | Should -Be 0
        $actionLine = Get-ActionLine -Result $res
        $actionLine | Should -Match '-Hours 1\.5'
        $res.Output | Should -Match 'repeating every 15 minute\(s\)'
    }

    It 'omits the network trigger with -NoNetworkTrigger' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-NoNetworkTrigger'))

        $res.ExitCode | Should -Be 0
        $res.Output | Should -Not -Match 'Trigger 1 :'
        $res.Output | Should -Not -Match 'subscription:'
        $res.Output | Should -Match 'Trigger 2 :'
    }

    It 'omits the logon trigger with -NoLogonTrigger' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-NoLogonTrigger'))

        $res.ExitCode | Should -Be 0
        $res.Output | Should -Match 'Trigger 1 :'
        $res.Output | Should -Not -Match 'Trigger 2 :'
    }

    It 'rejects both -NoLogonTrigger and -NoNetworkTrigger' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-NoLogonTrigger', '-NoNetworkTrigger'))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'without any trigger'
    }

    It 'rejects -RepeatMinutes below 1' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-RepeatMinutes', '0'))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'at least 1'
    }

    It 'rejects -Hours of 0 or less' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-Hours', '0'))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'greater than 0'
    }

    It 'rejects SYSTEM as the task account' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -RunAsUser 'SYSTEM')

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'cannot run as SYSTEM'
    }

    It 'rejects a single quote in a quoted argument value' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Dest "C:\Robot's")

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'single quote'
    }

    It 'rejects XML special characters in the event log name' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-EventLog', 'System&x'))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'must not contain quotes or XML special characters'
    }

    It 'fails when the wrapper script does not exist' {
        $res = Invoke-TestPwsh -ScriptPath $script:PullInstaller -Arguments (Get-PullInstallerArguments -Extra @('-ScriptPath', (Join-Path $script:ScriptsDir 'no-such-script.ps1')))

        $res.ExitCode | Should -Not -Be 0
        $res.Flat | Should -Match 'Script not found'
    }

    It 'refuses to overwrite an existing task without -Force' {
        $installer = $script:PullInstaller.Replace("'", "''")
        $simulated = "function global:Get-ScheduledTask { [CmdletBinding()] param([string]`$TaskName) [pscustomobject]@{ TaskName = `$TaskName } }; " +
                     "& '$installer' -Dest 'C:\RobotLogs' -LogPath 'C:\logs\pull.log' -RunAsUser 'PIT\pituser'"

        $res = Invoke-TestPwsh -Command $simulated

        $res.ExitCode | Should -Not -Be 0
        $res.Output | Should -Match 'already exists'
    }
}
