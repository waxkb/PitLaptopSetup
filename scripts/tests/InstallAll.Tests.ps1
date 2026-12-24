#requires -Version 5.1
<#
    Pester tests for the helpers inside scripts/install-all.ps1: scheduled-task argument
    matching, the SSH key / known_hosts / public-key-setup helpers, USB stick identity
    parsing, disk selection, confirm prompts and uninstall.

    install-all.ps1 returns early when dot-sourced, so the test reaches its functions
    without running the installer. Windows-only cmdlets, COM, Task Scheduler and the
    network are mocked or stubbed; the SSH key tests use a real ssh-keygen against a
    throw-away $env:USERPROFILE and are skipped when Python 3 or ssh-keygen is missing.

    Run from the repo root:  Invoke-Pester -Path scripts/tests
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Initialize-WindowsCmdletStubs

    $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
    $script:Tmp = New-TempDir -Prefix 'pit-installall'

    . (Join-Path $script:ScriptsDir 'install-all.ps1')

    $script:Python = Resolve-PythonInterpreter
    if ($script:Python -and -not (Test-PythonIs3 -Interpreter $script:Python)) { $script:Python = $null }

    $script:SshKeygen = ''
    $keygenCommand = Get-Command 'ssh-keygen' -ErrorAction SilentlyContinue
    if ($keygenCommand) {
        $script:SshKeygen = $keygenCommand.Source
    }
    elseif ($env:WINDIR) {
        $candidate = Join-Path $env:WINDIR 'System32\OpenSSH\ssh-keygen.exe'
        if (Test-Path -LiteralPath $candidate) { $script:SshKeygen = $candidate }
    }

    function New-TestSshKey {
        <#
            Creates a key with real ssh-keygen. Spawned through Python so an empty
            passphrase survives PowerShell 5.1's dropped empty arguments ('-' = empty).
        #>
        param([string]$KeyPath, [string]$Passphrase = '')
        $sentinel = if ($Passphrase) { $Passphrase } else { '-' }
        $code = 'import subprocess,sys; p = "" if sys.argv[2] == "-" else sys.argv[2]; ' +
                'sys.exit(subprocess.call(["ssh-keygen","-t","ed25519","-N",p,"-C","pit-test","-f",sys.argv[1]], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))'
        $pyArgs = @('-c', $code, $KeyPath, $sentinel)
        $res = Invoke-Native -FilePath $script:Python.Exe -ArgumentList $pyArgs -CaptureOutput
        if ($res.ExitCode -ne 0) { throw "ssh-keygen failed to create '$KeyPath': $($res.Output)" }
    }

    function Test-KeyHasEmptyPassphrase {
        <# Independent check (via Python) that ssh-keygen can read the key with -P ''. #>
        param([string]$KeyPath)
        $code = 'import subprocess,sys; sys.exit(subprocess.call(["ssh-keygen","-y","-P","","-f",sys.argv[1]], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))'
        $pyArgs = @('-c', $code, $KeyPath)
        $res = Invoke-Native -FilePath $script:Python.Exe -ArgumentList $pyArgs -CaptureOutput
        return ($res.ExitCode -eq 0)
    }
}

AfterAll {
    Remove-TempDir -Path $script:Tmp
}

Describe 'Get-TaskArgumentValue' {
    It 'extracts a single-quoted argument value' {
        $text = "-NoProfile -File `"C:\repo\pull-robot-logs.ps1`" -Hours 48 -Dest 'C:\RobotLogs' -LogPath 'C:\logs\pull.log'"
        Get-TaskArgumentValue -Text $text -Name 'Dest' | Should -Be 'C:\RobotLogs'
        Get-TaskArgumentValue -Text $text -Name 'LogPath' | Should -Be 'C:\logs\pull.log'
    }

    It 'extracts the vendor/product id containing an ampersand' {
        $text = "-VendorProductId 'VID_0781&PID_5583' -SerialNumber '4C530001'"
        Get-TaskArgumentValue -Text $text -Name 'VendorProductId' | Should -Be 'VID_0781&PID_5583'
    }

    It 'returns an empty string when the argument or the text is missing' {
        Get-TaskArgumentValue -Text "-Hours 48" -Name 'Dest' | Should -Be ''
        Get-TaskArgumentValue -Text '' -Name 'Dest' | Should -Be ''
    }
}

Describe 'Test-TaskArguments' {
    BeforeEach {
        Mock Get-ScheduledTask {
            [pscustomobject]@{
                Actions = @([pscustomobject]@{
                    Arguments = "-NoProfile -File `"x.ps1`" -Hours 48 -Dest 'C:\RobotLogs' -VendorProductId 'VID_0781&PID_5583'"
                })
            }
        } -ParameterFilter { $TaskName -eq 'ExistingTask' }
        Mock Get-ScheduledTask { return $null }
    }

    It 'accepts a task whose action contains every required argument' {
        Test-TaskArguments -TaskName 'ExistingTask' -RequiredArguments @(
            '-Hours 48', "-Dest 'C:\RobotLogs'", "-VendorProductId 'VID_0781&PID_5583'"
        ) | Should -BeTrue
    }

    It 'does not match a prefix of a numeric argument' {
        Test-TaskArguments -TaskName 'ExistingTask' -RequiredArguments @('-Hours 4') | Should -BeFalse
    }

    It 'rejects a task that has a forbidden argument' {
        Test-TaskArguments -TaskName 'ExistingTask' -RequiredArguments @('-Hours 48') -ForbiddenArguments @('-SerialNumber') | Should -BeTrue
        Test-TaskArguments -TaskName 'ExistingTask' -RequiredArguments @('-Hours 48') -ForbiddenArguments @('-Dest') | Should -BeFalse
    }

    It 'is false for a missing task' {
        Test-TaskArguments -TaskName 'NoSuchTask' -RequiredArguments @('-Hours 48') | Should -BeFalse
    }
}

Describe 'Get-TaskActionText' {
    It 'joins the arguments of all actions' {
        Mock Get-ScheduledTask {
            [pscustomobject]@{
                Actions = @(
                    [pscustomobject]@{ Arguments = '-First one' }
                    [pscustomobject]@{ Arguments = '-Second two' }
                )
            }
        } -ParameterFilter { $TaskName -eq 'MultiAction' }

        Get-TaskActionText -TaskName 'MultiAction' | Should -Be '-First one -Second two'
    }

    It 'returns an empty string when the task does not exist' {
        Get-TaskActionText -TaskName 'MissingTask' | Should -Be ''
    }
}

Describe 'Test-TaskPrincipal' {
    It 'matches the configured user case-insensitively' {
        Mock Get-ScheduledTask {
            [pscustomobject]@{ Principal = [pscustomobject]@{ UserId = 'PIT\PitUser' } }
        } -ParameterFilter { $TaskName -eq 'UserTask' }

        Test-TaskPrincipal -TaskName 'UserTask' -RunAsUser 'pit\pituser' | Should -BeTrue
        Test-TaskPrincipal -TaskName 'UserTask' -RunAsUser 'PIT\otheruser' | Should -BeFalse
    }

    It 'accepts the SYSTEM account under any of its spellings' {
        Mock Get-ScheduledTask {
            [pscustomobject]@{ Principal = [pscustomobject]@{ UserId = 'NT AUTHORITY\SYSTEM' } }
        } -ParameterFilter { $TaskName -eq 'SystemTask' }

        Test-TaskPrincipal -TaskName 'SystemTask' -RunAsUser 'SYSTEM' | Should -BeTrue
        Test-TaskPrincipal -TaskName 'SystemTask' -RunAsUser 'S-1-5-18' | Should -BeTrue
        Test-TaskPrincipal -TaskName 'SystemTask' -RunAsUser 'PIT\pituser' | Should -BeFalse
    }

    It 'is false for a missing task' {
        Test-TaskPrincipal -TaskName 'MissingTask' -RunAsUser 'PIT\pituser' | Should -BeFalse
    }
}

Describe 'Test-UsbTaskTriggers' {
    It 'accepts a task XML with the USB arrival event trigger' {
        Mock Export-ScheduledTask {
            '<Task><Triggers><EventTrigger><Subscription>&lt;QueryList&gt;*[System[Provider[@Name=''Microsoft-Windows-UserPnp''] and EventID=20001]]&lt;/QueryList&gt;</Subscription></EventTrigger></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'UsbTask' }

        Test-UsbTaskTriggers -TaskName 'UsbTask' | Should -BeTrue
    }

    It 'rejects a task without the event trigger or with the wrong event id' {
        Mock Export-ScheduledTask {
            '<Task><Triggers><LogonTrigger /></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'NoEventTask' }
        Mock Export-ScheduledTask {
            '<Task><Triggers><EventTrigger><Subscription>Microsoft-Windows-UserPnp EventID=9999</Subscription></EventTrigger></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'WrongIdTask' }
        Mock Export-ScheduledTask {
            '<Task><Triggers><EventTrigger><Subscription>Microsoft-Windows-Kernel-PnP EventID=20001</Subscription></EventTrigger></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'WrongProviderTask' }

        Test-UsbTaskTriggers -TaskName 'NoEventTask' | Should -BeFalse
        Test-UsbTaskTriggers -TaskName 'WrongIdTask' | Should -BeFalse
        Test-UsbTaskTriggers -TaskName 'WrongProviderTask' | Should -BeFalse
    }

    It 'is false when the task cannot be exported' {
        Mock Export-ScheduledTask { throw 'Task not found' } -ParameterFilter { $TaskName -eq 'BrokenTask' }

        Test-UsbTaskTriggers -TaskName 'BrokenTask' | Should -BeFalse
    }
}

Describe 'Test-PullTaskTriggers' {
    BeforeAll {
        $script:GoodPullXml = @'
<Task><Triggers>
  <EventTrigger><Subscription>*[System[Provider[@Name='Microsoft-Windows-NetworkProfile'] and EventID=10000]]</Subscription></EventTrigger>
  <LogonTrigger><Repetition><Interval>PT15M</Interval></Repetition></LogonTrigger>
</Triggers></Task>
'@
    }

    It 'accepts a task XML with the network event, the logon trigger and the repeat interval' {
        Mock Export-ScheduledTask { $script:GoodPullXml } -ParameterFilter { $TaskName -eq 'PullTask' }

        Test-PullTaskTriggers -TaskName 'PullTask' -RepeatMinutes 15 | Should -BeTrue
    }

    It 'rejects a different repeat interval' {
        Mock Export-ScheduledTask { $script:GoodPullXml } -ParameterFilter { $TaskName -eq 'PullTask' }

        Test-PullTaskTriggers -TaskName 'PullTask' -RepeatMinutes 5 | Should -BeFalse
    }

    It 'rejects a task without the network event or the logon trigger' {
        Mock Export-ScheduledTask {
            '<Task><Triggers><LogonTrigger><Repetition><Interval>PT5M</Interval></Repetition></LogonTrigger></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'NoEvent' }
        Mock Export-ScheduledTask {
            '<Task><Triggers><EventTrigger><Subscription>Microsoft-Windows-NetworkProfile EventID=10000</Subscription></EventTrigger></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'NoLogon' }
        Mock Export-ScheduledTask {
            '<Task><Triggers><EventTrigger><Subscription>Microsoft-Windows-NetworkProfile EventID=10001</Subscription></EventTrigger><LogonTrigger><Repetition><Interval>PT5M</Interval></Repetition></LogonTrigger></Triggers></Task>'
        } -ParameterFilter { $TaskName -eq 'WrongId' }

        Test-PullTaskTriggers -TaskName 'NoEvent' -RepeatMinutes 5 | Should -BeFalse
        Test-PullTaskTriggers -TaskName 'NoLogon' -RepeatMinutes 5 | Should -BeFalse
        Test-PullTaskTriggers -TaskName 'WrongId' -RepeatMinutes 5 | Should -BeFalse
    }
}

Describe 'Get-StickIdentity' {
    It 'reads the VID/PID and serial from a plain USB disk' {
        $identity = Get-StickIdentity -Disk (New-FakeUsbDisk)

        $identity.VendorProductId | Should -Be 'VID_0781&PID_5583'
        $identity.SerialNumber | Should -Be '4C530001234567890'
    }

    It 'prefers the USB device node of a UASP drive over its SCSI ids' {
        $disk = New-FakeUsbDisk -PnpDeviceId 'SCSI\DISK&VEN_SANDISK&PROD_EXTREME&REV_1.00\0001' `
            -ParentDeviceId 'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001' `
            -UsbDeviceId 'USB\VID_090C&PID_1000\ABC123' -SerialNumber ' ab cd '

        $identity = Get-StickIdentity -Disk $disk

        $identity.VendorProductId | Should -Be 'VID_090C&PID_1000'
        $identity.SerialNumber | Should -Be 'ABCD'
    }

    It 'falls back to the VEN_xxx&PROD_xxx form and upper-cases it' {
        $disk = New-FakeUsbDisk -PnpDeviceId 'SCSI\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\0001' `
            -ParentDeviceId '' -UsbDeviceId '' -SerialNumber ''

        $identity = Get-StickIdentity -Disk $disk

        $identity.VendorProductId | Should -Be 'VEN_SANDISK&PROD_ULTRA'
        $identity.SerialNumber | Should -Be ''
    }

    It 'returns an empty vendor/product id for a disk with no USB ids at all' {
        $disk = New-FakeUsbDisk -PnpDeviceId 'IDE\DISK_ST1000\0000' -ParentDeviceId '' -UsbDeviceId ''

        (Get-StickIdentity -Disk $disk).VendorProductId | Should -Be ''
    }
}

Describe 'Select-DiskFromList' {
    It 'returns the only disk without prompting' {
        $disk = New-FakeUsbDisk -DiskIndex 4
        $picked = Select-DiskFromList -Disks @($disk) -Prompt 'pick one'
        $picked.DiskIndex | Should -Be 4
    }

    It 'returns the disk the user picked when several are connected' {
        $disks = @((New-FakeUsbDisk -DiskIndex 2), (New-FakeUsbDisk -DiskIndex 5))
        Mock Read-Host { '2' }

        $picked = Select-DiskFromList -Disks $disks -Prompt 'pick one'

        $picked.DiskIndex | Should -Be 5
    }

    It 're-prompts after an invalid answer' {
        $disks = @((New-FakeUsbDisk -DiskIndex 2), (New-FakeUsbDisk -DiskIndex 5))
        $script:replies = New-Object System.Collections.Queue
        $script:replies.Enqueue('99')
        $script:replies.Enqueue('1')
        Mock Read-Host { $script:replies.Dequeue() }

        $picked = Select-DiskFromList -Disks $disks -Prompt 'pick one'

        $picked.DiskIndex | Should -Be 2
    }

    It 'returns null when the user asks to rescan (0)' {
        $disks = @((New-FakeUsbDisk -DiskIndex 2), (New-FakeUsbDisk -DiskIndex 5))
        Mock Read-Host { '0' }

        Select-DiskFromList -Disks $disks -Prompt 'pick one' | Should -BeNullOrEmpty
    }
}

Describe 'Read-YesNo' {
    It 'returns the default for an empty answer' {
        Mock Read-Host { '' }
        Read-YesNo -Prompt 'Continue?' -Default $true | Should -BeTrue
        Read-YesNo -Prompt 'Continue?' -Default $false | Should -BeFalse
    }

    It 'accepts yes and no in any case' {
        Mock Read-Host { 'Y' }
        Read-YesNo -Prompt 'Continue?' -Default $false | Should -BeTrue
        Mock Read-Host { 'no' }
        Read-YesNo -Prompt 'Continue?' -Default $false | Should -BeFalse
    }

    It 're-prompts until the answer is understood' {
        $script:replies = New-Object System.Collections.Queue
        $script:replies.Enqueue('maybe')
        $script:replies.Enqueue('yes')
        Mock Read-Host { $script:replies.Dequeue() }

        Read-YesNo -Prompt 'Continue?' -Default $false | Should -BeTrue
    }
}

Describe 'Test-RobotReachable' {
    It 'is true when something listens on the address and port' {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try {
            $port = $listener.LocalEndpoint.Port
            Test-RobotReachable -Address '127.0.0.1' -Port $port -TimeoutMilliseconds 2000 | Should -BeTrue
        }
        finally {
            $listener.Stop()
        }
    }

    It 'is false for a port nothing listens on' {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $listener.Stop()

        Test-RobotReachable -Address '127.0.0.1' -Port $port -TimeoutMilliseconds 1000 | Should -BeFalse
    }
}

Describe 'Test-IsAdmin' {
    It 'returns a boolean without throwing' {
        $result = Test-IsAdmin
        $result | Should -BeOfType [bool]
    }
}

Describe 'Find-OpenSsh' {
    It 'reports the ssh/scp paths when the OpenSSH client is installed' {
        if ($env:OS -ne 'Windows_NT') {
            Set-ItResult -Skipped -Because 'Find-OpenSsh looks for the Windows ssh.exe/scp.exe pair'
            return
        }
        if (-not (Get-Command 'ssh' -ErrorAction SilentlyContinue)) {
            Set-ItResult -Skipped -Because 'OpenSSH client is not installed here'
            return
        }

        $ssh = Find-OpenSsh

        $ssh.Ok | Should -BeTrue
        $ssh.Ssh | Should -Not -BeNullOrEmpty
        $ssh.Scp | Should -Not -BeNullOrEmpty
    }
}

Describe 'Get-ReadyDriveLetter' {
    BeforeEach {
        $script:previousSystemDrive = $env:SystemDrive
        Mock Start-Sleep { }
    }
    AfterEach {
        $env:SystemDrive = $script:previousSystemDrive
    }

    It 'returns the drive letter once the volume is usable' {
        Mock Get-DriveLetterForDisk { 'E' }
        Mock Get-MountedVolume { [pscustomobject]@{ FileSystem = 'FAT32'; FileSystemLabel = 'LOGS'; Size = 1 } }

        Get-ReadyDriveLetter -DiskIndex 2 -TimeoutSeconds 0 | Should -Be 'E'
    }

    It 'skips the system drive' {
        $env:SystemDrive = 'E:'
        Mock Get-DriveLetterForDisk { 'E' }
        Mock Get-MountedVolume { [pscustomobject]@{ FileSystem = 'FAT32'; FileSystemLabel = 'LOGS'; Size = 1 } }

        Get-ReadyDriveLetter -DiskIndex 2 -TimeoutSeconds 0 | Should -BeNullOrEmpty
    }

    It 'waits when the volume has no filesystem yet' {
        Mock Get-DriveLetterForDisk { 'E' }
        Mock Get-MountedVolume { [pscustomobject]@{ FileSystem = 'RAW'; FileSystemLabel = ''; Size = 0 } }

        Get-ReadyDriveLetter -DiskIndex 2 -TimeoutSeconds 0 | Should -BeNullOrEmpty
    }
}

Describe 'known_hosts helpers' {
    BeforeEach {
        $script:KnownHostsDir = New-TempDir -Prefix 'pit-sshhome'
        $script:KnownHosts = Join-Path $script:KnownHostsDir '.ssh\known_hosts'
        Write-TestFile -Path $script:KnownHosts -Content (@(
            '# comment line mentioning 10.3.60.2'
            '10.3.60.2 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIrobotkey'
            '10.3.60.20 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIotherkey'
            '10.3.60.2,10.3.60.3 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIlistkey'
        ) -join "`n") | Out-Null
    }
    AfterEach {
        Remove-TempDir -Path $script:KnownHostsDir
    }

    It 'finds an exact host entry' {
        Test-KnownHostEntry -KnownHostsPath $script:KnownHosts -Address '10.3.60.2' | Should -BeTrue
    }

    It 'does not confuse 10.3.60.2 with 10.3.60.20' {
        Write-TestFile -Path $script:KnownHosts -Content '10.3.60.20 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIotherkey' | Out-Null
        Test-KnownHostEntry -KnownHostsPath $script:KnownHosts -Address '10.3.60.2' | Should -BeFalse
    }

    It 'ignores comments and missing files' {
        Write-TestFile -Path $script:KnownHosts -Content '# 10.3.60.2 ssh-ed25519 fake' | Out-Null
        Test-KnownHostEntry -KnownHostsPath $script:KnownHosts -Address '10.3.60.2' | Should -BeFalse
        Test-KnownHostEntry -KnownHostsPath (Join-Path $script:KnownHostsDir 'no-such-file') -Address '10.3.60.2' | Should -BeFalse
    }

    It 'adds only the robot key line from ssh-keyscan output and does not duplicate it' {
        $previousProfile = $env:USERPROFILE
        $env:USERPROFILE = $script:KnownHostsDir
        try {
            $knownHosts = Join-Path $env:USERPROFILE '.ssh\known_hosts'
            Remove-Item -LiteralPath $knownHosts -Force -ErrorAction SilentlyContinue
            Mock Invoke-Native {
                # ssh-keyscan can exit non-zero when one of the key types fails, and merged
                # stderr shows up in the output - neither may end up in known_hosts.
                [pscustomobject]@{
                    ExitCode = 0
                    Output   = @(
                        '@@ WARNING: something odd happened'
                        '10.3.60.2 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIrobotkey'
                        '10.9.9.9 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIunrelated'
                    ) -join "`n"
                }
            }

            Add-KnownHostKey -SshKeyscanExe 'ssh-keyscan' -Address '10.3.60.2' | Should -BeTrue
            $lines = @(Get-Content -LiteralPath $knownHosts | Where-Object { $_.Trim() })
            $lines.Count | Should -Be 1
            $lines[0] | Should -Match '^10\.3\.60\.2 ssh-ed25519 '
            Test-KnownHostEntry -KnownHostsPath $knownHosts -Address '10.3.60.2' | Should -BeTrue

            # A second run sees the existing entry and leaves the file alone.
            Add-KnownHostKey -SshKeyscanExe 'ssh-keyscan' -Address '10.3.60.2' | Should -BeTrue
            @(Get-Content -LiteralPath $knownHosts | Where-Object { $_.Trim() }).Count | Should -Be 1
        }
        finally {
            $env:USERPROFILE = $previousProfile
        }
    }

    It 'reports failure when ssh-keyscan fails' {
        $previousProfile = $env:USERPROFILE
        $env:USERPROFILE = $script:KnownHostsDir
        try {
            $knownHosts = Join-Path $env:USERPROFILE '.ssh\known_hosts'
            Remove-Item -LiteralPath $knownHosts -Force -ErrorAction SilentlyContinue
            Mock Invoke-Native {
                [pscustomobject]@{ ExitCode = 1; Output = 'ssh-keyscan: connection refused' }
            }

            Add-KnownHostKey -SshKeyscanExe 'ssh-keyscan' -Address '10.3.60.2' | Should -BeFalse
            Test-Path -LiteralPath $knownHosts | Should -BeFalse
        }
        finally {
            $env:USERPROFILE = $previousProfile
        }
    }

    It 'removes only the robot entry, keeping other hosts' {
        $previousProfile = $env:USERPROFILE
        $env:USERPROFILE = $script:KnownHostsDir
        try {
            $removed = Remove-KnownHostEntry -KeygenExe 'pit-no-such-ssh-keygen' -Address '10.3.60.2'

            $removed | Should -BeTrue
            Test-KnownHostEntry -KnownHostsPath $script:KnownHosts -Address '10.3.60.2' | Should -BeFalse
            Test-KnownHostEntry -KnownHostsPath $script:KnownHosts -Address '10.3.60.20' | Should -BeTrue
            (Get-Content -LiteralPath $script:KnownHosts -Raw) | Should -Match '# comment line'
        }
        finally {
            $env:USERPROFILE = $previousProfile
        }
    }

    It 'reports success when there is no known_hosts file to clean' {
        $previousProfile = $env:USERPROFILE
        $env:USERPROFILE = $script:KnownHostsDir
        try {
            Remove-Item -LiteralPath $script:KnownHosts -Force
            Remove-KnownHostEntry -KeygenExe 'pit-no-such-ssh-keygen' -Address '10.3.60.2' | Should -BeTrue
        }
        finally {
            $env:USERPROFILE = $previousProfile
        }
    }
}

Describe 'Test-SshKeyUnprotected' {
    It 'passes the empty-passphrase argument spelled for this PowerShell version' {
        Mock Invoke-Native { [pscustomobject]@{ ExitCode = 0; Output = '' } }

        $result = Test-SshKeyUnprotected -KeygenExe (Get-TestHostExe) -PrivateKeyPath 'C:\keys\id_ed25519'

        $result | Should -BeTrue
        Should -Invoke Invoke-Native -Times 1 -ParameterFilter {
            ($ArgumentList -contains '-P') -and ($ArgumentList -contains (Get-EmptyNativeArgument))
        }
    }

    It 'treats a key ssh-keygen rejects as protected' {
        Mock Invoke-Native { [pscustomobject]@{ ExitCode = 1; Output = 'incorrect passphrase' } }

        Test-SshKeyUnprotected -KeygenExe (Get-TestHostExe) -PrivateKeyPath 'C:\keys\id_ed25519' | Should -BeFalse
    }
}

Describe 'Get-SshKeyPair' {
    BeforeEach {
        if (-not $script:SshKeygen -or -not $script:Python) {
            Set-ItResult -Skipped -Because 'ssh-keygen or Python 3 is not available here'
            return
        }
        $script:previousProfile = $env:USERPROFILE
        $script:ProfileDir = New-TempDir -Prefix 'pit-sshprofile'
        $env:USERPROFILE = $script:ProfileDir
        $script:SshDir = Join-Path $script:ProfileDir '.ssh'
    }
    AfterEach {
        $env:USERPROFILE = $script:previousProfile
        Remove-TempDir -Path $script:ProfileDir
    }

    It 'creates a dedicated unprotected key when no default key exists' {
        $pair = Get-SshKeyPair -KeygenExe $script:SshKeygen

        Test-Path -LiteralPath $pair.Private | Should -BeTrue
        Test-Path -LiteralPath $pair.Public | Should -BeTrue
        $pair.Private | Should -Be (Join-Path $script:SshDir 'pit_laptop_ed25519')
        $pair.IdentityFile | Should -Be $pair.Private
        Test-KeyHasEmptyPassphrase -KeyPath $pair.Private | Should -BeTrue
    }

    It 'reuses an existing unprotected default key' {
        New-Item -ItemType Directory -Path $script:SshDir -Force | Out-Null
        $defaultKey = Join-Path $script:SshDir 'id_ed25519'
        New-TestSshKey -KeyPath $defaultKey

        $pair = Get-SshKeyPair -KeygenExe $script:SshKeygen

        $pair.Private | Should -Be $defaultKey
        $pair.IdentityFile | Should -Be ''
        Test-Path -LiteralPath (Join-Path $script:SshDir 'pit_laptop_ed25519') | Should -BeFalse
    }

    It 'skips a passphrase-protected default key and creates the dedicated key' {
        New-Item -ItemType Directory -Path $script:SshDir -Force | Out-Null
        New-TestSshKey -KeyPath (Join-Path $script:SshDir 'id_ed25519') -Passphrase 'secret'

        $pair = Get-SshKeyPair -KeygenExe $script:SshKeygen

        $pair.Private | Should -Be (Join-Path $script:SshDir 'pit_laptop_ed25519')
        $pair.IdentityFile | Should -Be $pair.Private
        Test-KeyHasEmptyPassphrase -KeyPath $pair.Private | Should -BeTrue
    }

    It 'refuses to use a passphrase-protected dedicated key' {
        New-Item -ItemType Directory -Path $script:SshDir -Force | Out-Null
        New-TestSshKey -KeyPath (Join-Path $script:SshDir 'pit_laptop_ed25519') -Passphrase 'secret'

        { Get-SshKeyPair -KeygenExe $script:SshKeygen } | Should -Throw '*passphrase-protected*'
    }
}

Describe 'Invoke-Uninstall' {
    BeforeEach {
        Mock Get-ScheduledTask {
            [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' }
        } -ParameterFilter { $TaskName -in @('UsbLogSync', 'PullRobotLogs') }
        Mock Get-ScheduledTask { return $null }
        Mock Unregister-ScheduledTask { }
    }

    It 'only reports what it would remove with -DryRun' {
        $DryRun = $true

        Invoke-Uninstall

        Should -Invoke Unregister-ScheduledTask -Times 0
    }

    It 'removes both tasks when elevated' {
        Mock Test-IsAdmin { $true }
        $DryRun = $false

        Invoke-Uninstall

        Should -Invoke Unregister-ScheduledTask -Times 2 -Exactly
        Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'UsbLogSync' }
        Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'PullRobotLogs' }
    }

    It 'skips tasks that are not registered' {
        Mock Get-ScheduledTask { return $null } -ParameterFilter { $TaskName -in @('UsbLogSync', 'PullRobotLogs') }
        Mock Test-IsAdmin { $true }
        $DryRun = $false

        Invoke-Uninstall

        Should -Invoke Unregister-ScheduledTask -Times 0
    }

    It 'refuses to uninstall without administrator rights' {
        Mock Test-IsAdmin { $false }
        $DryRun = $false

        { Invoke-Uninstall } | Should -Throw '*administrator*'
    }
}
