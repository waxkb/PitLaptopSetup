#requires -Version 5.1
<#
    Pester tests for scripts/lib/PitCommon.ps1 - the helpers shared by the installer, the
    USB sync worker and the robot-log-pull wrapper.

    Windows-only cmdlets (CIM, PnP, Storage) and native commands are mocked or replaced by
    local stubs, so this file runs on any OS with PowerShell 7 (or Windows PowerShell 5.1)
    and Pester 5+.

    Run from the repo root:  Invoke-Pester -Path scripts/tests
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Initialize-WindowsCmdletStubs

    $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
    $script:Tmp = New-TempDir -Prefix 'pit-common'

    . (Join-Path $script:ScriptsDir 'lib/PitCommon.ps1')

    # A real Python 3 interpreter for the tests that execute native commands. The repo
    # already needs one for pull_robot_logs.py; the tests are skipped when it is missing.
    $script:Python = Resolve-PythonInterpreter
    if ($script:Python -and -not (Test-PythonIs3 -Interpreter $script:Python)) { $script:Python = $null }
}

AfterAll {
    Remove-TempDir -Path $script:Tmp
}

function Get-PythonPrefixArgs {
    return @($script:Python.Prefix)
}

Describe 'Normalize-SerialValue' {
    It 'strips whitespace and upper-cases the serial' {
        Normalize-SerialValue '  a1 b2 c3 ' | Should -Be 'A1B2C3'
    }

    It 'returns an empty string for null or empty input' {
        Normalize-SerialValue '' | Should -Be ''
        Normalize-SerialValue $null | Should -Be ''
    }
}

Describe 'Get-SystemDriveLetter' {
    BeforeEach {
        $script:previousSystemDrive = $env:SystemDrive
    }
    AfterEach {
        $env:SystemDrive = $script:previousSystemDrive
    }

    It 'returns the system drive letter without the colon' {
        $env:SystemDrive = 'C:'
        Get-SystemDriveLetter | Should -Be 'C'
    }

    It 'normalizes case and a trailing backslash' {
        $env:SystemDrive = 'd:\'
        Get-SystemDriveLetter | Should -Be 'D'
    }

    It 'returns an empty string when the system drive is unknown' {
        $env:SystemDrive = ''
        Get-SystemDriveLetter | Should -Be ''
    }
}

Describe 'Get-EmptyNativeArgument' {
    It 'returns the spelling the host PowerShell needs for an empty native argument' {
        $expected = '""'
        if ($PSVersionTable.PSVersion -ge [version]'7.3') {
            if ((Test-Path -Path Variable:\PSNativeCommandArgumentPassing) -and
                ($PSNativeCommandArgumentPassing -eq 'Standard' -or $PSNativeCommandArgumentPassing -eq 'Windows')) {
                $expected = ''
            }
        }
        Get-EmptyNativeArgument | Should -Be $expected
    }

    It 'returns the two-quote workaround under Legacy argument passing' {
        if (-not (Test-Path -Path Variable:\PSNativeCommandArgumentPassing)) {
            Set-ItResult -Skipped -Because 'this host has no argument-passing switch (Windows PowerShell 5.1 always needs the workaround)'
            return
        }
        $previous = $PSNativeCommandArgumentPassing
        try {
            $PSNativeCommandArgumentPassing = 'Legacy'
            Get-EmptyNativeArgument | Should -Be '""'
        }
        finally {
            $PSNativeCommandArgumentPassing = $previous
        }
    }

    It 'is passed to a native command as a truly empty argument' {
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'no Python 3 interpreter was found'; return }

        $pyArgs = @()
        $pyArgs += @($script:Python.Prefix)
        $pyArgs += @('-c', 'import sys; print(len(sys.argv[1]))', (Get-EmptyNativeArgument))
        $res = Invoke-Native -FilePath $script:Python.Exe -ArgumentList $pyArgs -CaptureOutput

        $res.ExitCode | Should -Be 0
        $res.Output.Trim() | Should -Be '0'
    }
}

Describe 'Invoke-Native' {
    BeforeEach {
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'no Python 3 interpreter was found' }
    }

    It 'captures the output and exit code of a successful command' {
        $pyArgs = @()
        $pyArgs += @($script:Python.Prefix)
        $pyArgs += @('-c', 'print("hello from python")')
        $res = Invoke-Native -FilePath $script:Python.Exe -ArgumentList $pyArgs -CaptureOutput

        $res.ExitCode | Should -Be 0
        $res.Output.Trim() | Should -Be 'hello from python'
    }

    It 'merges stderr into the output and reports a non-zero exit code without throwing' {
        $PreviousPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Stop'
            $pyArgs = @()
            $pyArgs += @($script:Python.Prefix)
            $pyArgs += @('-c', 'import sys; print("to stdout"); sys.stderr.write("to stderr\n"); sys.exit(3)')
            $res = Invoke-Native -FilePath $script:Python.Exe -ArgumentList $pyArgs -CaptureOutput
        }
        finally {
            $ErrorActionPreference = $PreviousPreference
        }

        $res.ExitCode | Should -Be 3
        $res.Output | Should -Match 'to stdout'
        $res.Output | Should -Match 'to stderr'
    }

    It 'discards the output when -CaptureOutput is not set but still reports the exit code' {
        $pyArgs = @()
        $pyArgs += @($script:Python.Prefix)
        $pyArgs += @('-c', 'print("hidden"); import sys; sys.exit(4)')
        $res = Invoke-Native -FilePath $script:Python.Exe -ArgumentList $pyArgs

        $res.ExitCode | Should -Be 4
        $res.Output | Should -Be ''
    }

    It 'reports exit code 1 and the error message when the command cannot be started' {
        $res = Invoke-Native -FilePath 'pit-definitely-not-a-real-executable' -CaptureOutput

        $res.ExitCode | Should -Be 1
        $res.Output | Should -Not -BeNullOrEmpty
    }
}

Describe 'Limit-LogFileSize' {
    It 'replaces an oversized log with its last lines' {
        $log = Write-TestFile -Path (Join-Path $script:Tmp 'big.log') -Content ((1..10 | ForEach-Object { "line $_" }) -join "`n")

        Limit-LogFileSize -Path $log -MaxBytes 10 -KeepLines 3

        $lines = @(Get-Content -LiteralPath $log)
        $lines.Count | Should -Be 3
        $lines[0].Trim() | Should -Be 'line 8'
        $lines[2].Trim() | Should -Be 'line 10'
    }

    It 'leaves a log below the size limit alone' {
        $log = Write-TestFile -Path (Join-Path $script:Tmp 'small.log') -Content 'still here'

        Limit-LogFileSize -Path $log -MaxBytes 100000 -KeepLines 1

        (Get-Content -LiteralPath $log -Raw).Trim() | Should -Be 'still here'
    }

    It 'does nothing for a missing file, a directory or an empty path' {
        { Limit-LogFileSize -Path (Join-Path $script:Tmp 'missing.log') } | Should -Not -Throw
        { Limit-LogFileSize -Path $script:Tmp } | Should -Not -Throw
        { Limit-LogFileSize -Path '' } | Should -Not -Throw
    }
}

Describe 'Get-PnpAncestorIds' {
    It 'returns the USB device node as the parent of a USBSTOR disk' {
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = 'USB\VID_0781&PID_5583\4C530001234567890' }
        } -ParameterFilter { $InstanceId -eq 'USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C53&0' -and $KeyName -eq 'DEVPKEY_Device_Parent' }

        $chain = @(Get-PnpAncestorIds -InstanceId 'USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C53&0')

        $chain.Count | Should -Be 1
        $chain[0] | Should -Be 'USB\VID_0781&PID_5583\4C530001234567890'
    }

    It 'walks through the SCSI adapter node of a UASP drive and stops at the USB node' {
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = 'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001' }
        } -ParameterFilter { $InstanceId -eq 'SCSI\DISK&VEN_SANDISK&PROD_EXTREME&REV_1.00\0001' }
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = 'USB\VID_0781&PID_5581\ABC123' }
        } -ParameterFilter { $InstanceId -eq 'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001' }
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = 'PCI\VEN_8086&DEV_A1B1&SUBSYS_00000000&REV_00\3&11583659&0&A0' }
        } -ParameterFilter { $InstanceId -eq 'USB\VID_0781&PID_5581\ABC123' }

        $chain = @(Get-PnpAncestorIds -InstanceId 'SCSI\DISK&VEN_SANDISK&PROD_EXTREME&REV_1.00\0001')

        $chain.Count | Should -Be 2
        $chain[0] | Should -Be 'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001'
        $chain[1] | Should -Be 'USB\VID_0781&PID_5581\ABC123'
    }

    It 'stops at a PCI root' {
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = 'PCI\VEN_8086&DEV_A1B1\3&11583659&0&A0' }
        } -ParameterFilter { $InstanceId -eq 'USB\VID_0781&PID_5583\4C530001' }

        $chain = @(Get-PnpAncestorIds -InstanceId 'USB\VID_0781&PID_5583\4C530001')

        $chain.Count | Should -Be 1
        $chain[0] | Should -Be 'PCI\VEN_8086&DEV_A1B1\3&11583659&0&A0'
    }

    It 'respects the depth limit' {
        Mock Get-PnpDeviceProperty { [pscustomobject]@{ Data = 'LEVEL2' } } -ParameterFilter { $InstanceId -eq 'LEVEL1' }
        Mock Get-PnpDeviceProperty { [pscustomobject]@{ Data = 'LEVEL3' } } -ParameterFilter { $InstanceId -eq 'LEVEL2' }
        Mock Get-PnpDeviceProperty { [pscustomobject]@{ Data = 'LEVEL4' } } -ParameterFilter { $InstanceId -eq 'LEVEL3' }

        $chain = @(Get-PnpAncestorIds -InstanceId 'LEVEL1' -MaxDepth 2)

        $chain.Count | Should -Be 2
        $chain[0] | Should -Be 'LEVEL2'
        $chain[1] | Should -Be 'LEVEL3'
    }

    It 'stops when the parent property is unavailable' {
        Mock Get-PnpDeviceProperty { return $null } -ParameterFilter { $InstanceId -eq 'USB\VID_0781&PID_5583\SOMETHING' }

        @(Get-PnpAncestorIds -InstanceId 'USB\VID_0781&PID_5583\SOMETHING').Count | Should -Be 0
    }

    It 'returns nothing for an empty instance id' {
        @(Get-PnpAncestorIds -InstanceId '').Count | Should -Be 0
    }
}

Describe 'Get-UsbDisks' {
    It 'treats a disk with InterfaceType USB as a USB disk' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                Index         = 2
                Model         = 'USB DISK 3.0'
                InterfaceType = 'USB'
                PNPDEVICEID   = 'USBSTOR\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\4C53&0'
                SerialNumber  = '4C530001234567890'
                Size            = 31000000000
            }
        } -ParameterFilter { $ClassName -eq 'Win32_DiskDrive' }

        $disks = @(Get-UsbDisks)

        $disks.Count | Should -Be 1
        $disks[0].DiskIndex | Should -Be 2
        $disks[0].SerialNumber | Should -Be '4C530001234567890'
        $disks[0].SizeBytes | Should -Be 31000000000
    }

    It 'finds a UASP drive reported as SCSI through the PnP parent chain' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                Index         = 3
                Model         = 'Extreme SSD'
                InterfaceType = 'SCSI'
                PNPDEVICEID   = 'SCSI\DISK&VEN_SANDISK&PROD_EXTREME&REV_1.00\0001'
                SerialNumber  = ' abc123 '
                Size            = 500000000000
            }
        } -ParameterFilter { $ClassName -eq 'Win32_DiskDrive' }
        Mock Get-PnpDeviceProperty {
            switch ($InstanceId) {
                'SCSI\DISK&VEN_SANDISK&PROD_EXTREME&REV_1.00\0001' { return [pscustomobject]@{ Data = 'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001' } }
                'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001' { return [pscustomobject]@{ Data = 'USB\VID_0781&PID_5581\ABC123' } }
                default { return $null }
            }
        }

        $disks = @(Get-UsbDisks)

        $disks.Count | Should -Be 1
        $disks[0].UsbDeviceId | Should -Be 'USB\VID_0781&PID_5581\ABC123'
        $disks[0].ParentDeviceId | Should -Be 'SCSI\ADAPTER&VEN_SANDISK&PROD_EXTREME\0001'
        $disks[0].SerialNumber | Should -Be 'abc123'
    }

    It 'ignores an internal disk that is not on a USB branch' {
        Mock Get-CimInstance {
            [pscustomobject]@{
                Index         = 0
                Model         = 'PC SN730 NVMe'
                InterfaceType = 'SCSI'
                PNPDEVICEID   = 'SCSI\DISK&VEN_NVME&PROD_SN730\0000'
                SerialNumber  = '0000'
                Size            = 512000000000
            }
        } -ParameterFilter { $ClassName -eq 'Win32_DiskDrive' }
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = 'PCI\VEN_144D&DEV_A808\4&2B3B&0&00E0' }
        } -ParameterFilter { $InstanceId -eq 'SCSI\DISK&VEN_NVME&PROD_SN730\0000' }

        @(Get-UsbDisks).Count | Should -Be 0
    }

    It 'returns nothing when there are no disks at all' {
        Mock Get-CimInstance { return @() } -ParameterFilter { $ClassName -eq 'Win32_DiskDrive' }

        @(Get-UsbDisks).Count | Should -Be 0
    }
}

Describe 'Test-UsbDiskMatches' {
    It 'matches by VID/PID when no serial is required' {
        $disk = New-FakeUsbDisk
        Test-UsbDiskMatches -Disk $disk -VidPid 'VID_0781&PID_5583' | Should -BeTrue
    }

    It 'matches the serial case-insensitively and ignoring whitespace' {
        $disk = New-FakeUsbDisk
        Test-UsbDiskMatches -Disk $disk -VidPid 'VID_0781&PID_5583' -Serial ' 4c53 0001 2345 6789 0 ' | Should -BeTrue
    }

    It 'rejects a different serial number' {
        $disk = New-FakeUsbDisk
        Test-UsbDiskMatches -Disk $disk -VidPid 'VID_0781&PID_5583' -Serial 'DEADBEEF' | Should -BeFalse
    }

    It 'rejects a different VID/PID' {
        $disk = New-FakeUsbDisk
        Test-UsbDiskMatches -Disk $disk -VidPid 'VID_090C&PID_1000' | Should -BeFalse
    }

    It 'finds the serial inside the device instance id when Win32 reports none' {
        $disk = New-FakeUsbDisk -SerialNumber '' -UsbDeviceId 'USB\VID_0781&PID_5583\4C530001234567890'
        Test-UsbDiskMatches -Disk $disk -VidPid 'VID_0781&PID_5583' -Serial '4C530001234567890' | Should -BeTrue
    }

    It 'matches the VEN_xxx&PROD_xxx form used by SCSI-style ids' {
        $disk = New-FakeUsbDisk -PnpDeviceId 'SCSI\DISK&VEN_SANDISK&PROD_ULTRA&REV_1.00\0001' `
            -ParentDeviceId '' -UsbDeviceId ''
        Test-UsbDiskMatches -Disk $disk -VidPid 'VEN_SANDISK&PROD_ULTRA' | Should -BeTrue
    }
}

Describe 'Get-DriveLetterForDisk' {
    It 'returns the drive letter reported by Get-Partition' {
        Mock Get-Partition { [pscustomobject]@{ DriveLetter = [char]'E' } } -ParameterFilter { $DiskNumber -eq 2 }

        Get-DriveLetterForDisk -DiskIndex 2 | Should -Be 'E'
    }

    It 'falls back to the Win32_DiskDrive association when Get-Partition fails' {
        Mock Get-Partition { throw 'Storage module unavailable' }
        Mock Get-CimInstance { [pscustomobject]@{ Index = 2 } } -ParameterFilter { $ClassName -eq 'Win32_DiskDrive' }
        # A pipeline-aware stand-in for the association walk (Mock does not always keep
        # the pipeline binding of the command it replaces).
        function Get-CimAssociatedInstance {
            [CmdletBinding()]
            param(
                [Parameter(ValueFromPipeline = $true)]$InputObject,
                [string]$ResultClassName
            )
            process {
                if ($ResultClassName -eq 'Win32_LogicalDisk') { [pscustomobject]@{ DeviceID = 'F:' } }
                else { [pscustomobject]@{ DeviceID = 'Disk #2, Partition #0' } }
            }
        }

        Get-DriveLetterForDisk -DiskIndex 2 | Should -Be 'F'
    }

    It 'returns null when no drive letter can be determined' {
        Mock Get-Partition { return @() }
        Mock Get-CimInstance { return @() } -ParameterFilter { $ClassName -eq 'Win32_DiskDrive' }

        Get-DriveLetterForDisk -DiskIndex 9 | Should -BeNullOrEmpty
    }
}

Describe 'Get-MountedVolume' {
    It 'returns the volume for the drive letter' {
        Mock Get-Volume {
            [pscustomobject]@{ FileSystem = 'FAT32'; FileSystemLabel = 'LOGS'; Size = 123456 }
        } -ParameterFilter { $DriveLetter -eq 'E' }

        $volume = Get-MountedVolume -DriveLetter 'E'

        $volume.FileSystem | Should -Be 'FAT32'
        $volume.FileSystemLabel | Should -Be 'LOGS'
    }

    It 'returns null when the volume is not ready' {
        Mock Get-Volume { return $null } -ParameterFilter { $DriveLetter -eq 'Z' }

        Get-MountedVolume -DriveLetter 'Z' | Should -BeNullOrEmpty
    }

    It 'returns null instead of throwing when the cmdlet is unavailable' {
        Mock Get-Volume { throw 'Get-Volume is not recognized' }

        Get-MountedVolume -DriveLetter 'E' | Should -BeNullOrEmpty
    }
}

Describe 'Get-DiskArrivalTime' {
    It 'returns the DateTime reported by PnP' {
        $arrival = [datetime]'2024-05-01T12:00:00'
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = $arrival }
        } -ParameterFilter { $KeyName -eq 'DEVPKEY_Device_LastArrivalDate' }

        $result = Get-DiskArrivalTime -Disk (New-FakeUsbDisk)
        $result | Should -Be $arrival
    }

    It 'converts a FILETIME value to local time' {
        Mock Get-PnpDeviceProperty {
            [pscustomobject]@{ Data = [uint64]([datetime]::UtcNow.AddMinutes(-5).ToFileTimeUtc()) }
        } -ParameterFilter { $KeyName -eq 'DEVPKEY_Device_LastArrivalDate' }

        $result = Get-DiskArrivalTime -Disk (New-FakeUsbDisk)

        $result | Should -Not -BeNullOrEmpty
        $result.Kind | Should -Be ([System.DateTimeKind]::Local)
        [math]::Abs(($result.ToUniversalTime() - [datetime]::UtcNow.AddMinutes(-5)).TotalSeconds) | Should -BeLessThan 5
    }

    It 'returns null when the property is unavailable' {
        Mock Get-PnpDeviceProperty { return $null } -ParameterFilter { $KeyName -eq 'DEVPKEY_Device_LastArrivalDate' }

        Get-DiskArrivalTime -Disk (New-FakeUsbDisk) | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-PythonInterpreter' {
    It 'returns null for a requested interpreter that does not exist' {
        Resolve-PythonInterpreter -Requested 'pit-no-such-python-interpreter' | Should -BeNullOrEmpty
    }

    It 'returns the requested interpreter when it exists' {
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'no Python 3 interpreter was found'; return }

        $resolved = Resolve-PythonInterpreter -Requested $script:Python.Exe

        $resolved | Should -Not -BeNullOrEmpty
        $resolved.Exe | Should -Be $script:Python.Exe
        @($resolved.Prefix).Count | Should -Be 0
    }

    It 'skips the Microsoft Store app alias for python and prefers python3' {
        Mock Get-Command {
            param($Name)
            if ($Name -eq 'python') {
                return [pscustomobject]@{ Source = 'C:\Users\pit\AppData\Local\Microsoft\WindowsApps\python.exe' }
            }
            if ($Name -eq 'python3') { return [pscustomobject]@{ Source = 'C:\Python311\python3.exe' } }
            return $null
        } -ParameterFilter { $Name -in @('python', 'python3', 'py') }

        $resolved = Resolve-PythonInterpreter

        $resolved | Should -Not -BeNullOrEmpty
        $resolved.Exe | Should -Be 'C:\Python311\python3.exe'
    }

    It 'falls back to the py launcher with the -3 prefix' {
        Mock Get-Command {
            param($Name)
            if ($Name -eq 'py') { return [pscustomobject]@{ Source = 'C:\Windows\py.exe' } }
            return $null
        } -ParameterFilter { $Name -in @('python', 'python3', 'py') }

        $resolved = Resolve-PythonInterpreter

        $resolved | Should -Not -BeNullOrEmpty
        $resolved.Exe | Should -Be 'C:\Windows\py.exe'
        @($resolved.Prefix) -join ' ' | Should -Be '-3'
    }
}

Describe 'Test-PythonIs3' {
    It 'accepts a real Python 3 interpreter' {
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'no Python 3 interpreter was found'; return }

        Test-PythonIs3 -Interpreter $script:Python | Should -BeTrue
    }

    It 'rejects an interpreter that cannot be started' {
        $fake = [pscustomobject]@{ Exe = 'pit-definitely-not-a-real-executable'; Prefix = @() }
        Test-PythonIs3 -Interpreter $fake | Should -BeFalse
    }
}

Describe 'Get-PythonExePath' {
    It 'returns the interpreter path unchanged when there is no launcher prefix' {
        $fake = [pscustomobject]@{ Exe = 'C:\Python311\python.exe'; Prefix = @() }
        Get-PythonExePath -Interpreter $fake | Should -Be 'C:\Python311\python.exe'
    }

    It 'resolves the real executable behind a launcher' {
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'no Python 3 interpreter was found'; return }

        $launcher = [pscustomobject]@{ Exe = $script:Python.Exe; Prefix = @('-3') }
        $exe = Get-PythonExePath -Interpreter $launcher

        $exe | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath $exe | Should -BeTrue
    }
}
