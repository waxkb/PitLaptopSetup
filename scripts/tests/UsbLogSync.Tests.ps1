#requires -Version 5.1
<#
    Pester tests for scripts/usb-log-sync.ps1 - disk matching, mount detection, two-way
    log sync, the Shell eject-verb lookup and the sync/eject exit-code decisions.

    Nothing here touches a real USB stick, drive letter or COM object: the disk, volume
    and eject helpers are mocked. Runs on any OS with PowerShell 7 (or Windows PowerShell
    5.1) and Pester 5+.

    Run from the repo root:  Invoke-Pester -Path scripts/tests
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Initialize-WindowsCmdletStubs

    $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
    $script:Tmp = New-TempDir -Prefix 'pit-usbsync'
    $script:SyncLog = Join-Path $script:Tmp 'usb-log-sync.log'

    # The script returns early when dot-sourced, so only its functions (and the
    # $LogPath/-VendorProductId defaults) are loaded here.
    . (Join-Path $script:ScriptsDir 'usb-log-sync.ps1') -VendorProductId 'VID_0781&PID_5583' -LogPath $script:SyncLog

    function New-SyncCase {
        <# A local log folder and a "stick" root with an empty exchange folder. #>
        $base = Join-Path $script:Tmp ("case-" + [guid]::NewGuid().ToString('N'))
        $local = Join-Path $base 'local'
        $stick = Join-Path $base 'stick'
        New-Item -ItemType Directory -Path $local, (Join-Path $stick 'RobotLogs') -Force | Out-Null
        return [pscustomobject]@{ Base = $base; Local = $local; Stick = $stick }
    }

    function New-FakeShellItem {
        <# Stands in for a Shell namespace item: Verbs() returns fake verb objects. #>
        param([string[]]$VerbNames = @())
        $item = [pscustomobject]@{ VerbNames = $VerbNames }
        $item | Add-Member -MemberType ScriptMethod -Name Verbs -Value {
            $list = @()
            foreach ($name in $this.VerbNames) { $list += [pscustomobject]@{ Name = $name } }
            return $list
        }
        return $item
    }

    function New-ReadyUsbVolume {
        <# What Get-ReadyUsbVolume returns for a matched, mounted stick. #>
        param([string]$Letter = 'E')
        return [pscustomobject]@{
            Disk        = New-FakeUsbDisk
            DriveLetter = $Letter
            Volume      = [pscustomobject]@{ FileSystem = 'FAT32'; FileSystemLabel = 'LOGS'; Size = 8000000000 }
        }
    }

    function New-SyncResult {
        param([int]$Pulled = 0, [int]$Pushed = 0, [int]$Skipped = 0, [int]$Failed = 0, [int64]$Bytes = 0)
        return [pscustomobject]@{
            Pulled = $Pulled; Pushed = $Pushed; Skipped = $Skipped; Failed = $Failed; Bytes = $Bytes
        }
    }
}

AfterAll {
    Remove-TempDir -Path $script:Tmp
}

Describe 'Write-Log' {
    It 'appends a timestamped line with the level to the log file' {
        $log = Join-Path $script:Tmp 'write-log.log'
        $LogPath = $log

        Write-Log -Message 'synced something' -Level 'WARN'

        $lines = @(Get-Content -LiteralPath $log)
        $lines.Count | Should -Be 1
        $lines[0] | Should -Match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \[WARN\] synced something$'
    }

    It 'creates the log directory when it does not exist' {
        $log = Join-Path $script:Tmp 'nested/dir/usb.log'
        $LogPath = $log

        Write-Log -Message 'created'

        Test-Path -LiteralPath $log | Should -BeTrue
    }

    It 'never throws when the log path cannot be written' {
        $LogPath = $script:Tmp   # a directory, not a file
        { Write-Log -Message 'nope' } | Should -Not -Throw
    }
}

Describe 'Write-LogOnce' {
    It 'logs a repeated message only once per key' {
        $log = Join-Path $script:Tmp 'write-log-once.log'
        $LogPath = $log
        $key = 'once-' + [guid]::NewGuid().ToString('N')

        Write-LogOnce -Key $key -Message 'first message'
        Write-LogOnce -Key $key -Message 'second message'

        $matches = @(Get-Content -LiteralPath $log | Where-Object { $_ -match 'first message|second message' })
        $matches.Count | Should -Be 1
        $matches[0] | Should -Match 'first message'
    }
}

Describe 'Get-LogFiles' {
    It 'lists only .wpilog and .hoot files with root-relative paths' {
        $root = Join-Path $script:Tmp 'get-log-files'
        Write-TestFile -Path (Join-Path $root 'a.wpilog') -Content 'a' | Out-Null
        Write-TestFile -Path (Join-Path $root 'sub/b.HOOT') -Content 'b' | Out-Null
        Write-TestFile -Path (Join-Path $root 'sub/notes.txt') -Content 'c' | Out-Null

        $files = @(Get-LogFiles -Root $root)
        $relatives = @($files | ForEach-Object { $_.Relative -replace '\\', '/' } | Sort-Object)

        $files.Count | Should -Be 2
        ($relatives -join ',') | Should -Be 'a.wpilog,sub/b.HOOT'
        $files[0].Length | Should -BeGreaterThan 0
        $files[0].LastWriteTimeUtc | Should -Not -BeNullOrEmpty
    }

    It 'returns nothing for a root that does not exist' {
        @(Get-LogFiles -Root (Join-Path $script:Tmp 'not-there')).Count | Should -Be 0
    }

    It 'does not follow directory symlinks / reparse points' {
        $root = Join-Path $script:Tmp ('get-log-files-link-' + [guid]::NewGuid().ToString('N'))
        $outside = Join-Path $script:Tmp ('get-log-files-outside-' + [guid]::NewGuid().ToString('N'))
        Write-TestFile -Path (Join-Path $outside 'secret.wpilog') -Content 'secret' | Out-Null
        Write-TestFile -Path (Join-Path $root 'ok.wpilog') -Content 'ok' | Out-Null
        try {
            New-Item -ItemType SymbolicLink -Path (Join-Path $root 'link') -Target $outside -ErrorAction Stop | Out-Null
        }
        catch {
            Set-ItResult -Skipped -Because 'creating a symlink is not permitted here'
            return
        }

        $files = @(Get-LogFiles -Root $root)

        $files.Count | Should -Be 1
        $files[0].Relative | Should -Match '^ok\.wpilog$'
    }
}

Describe 'Test-IdenticalFile' {
    BeforeEach {
        $script:file = Write-TestFile -Path (Join-Path $script:Tmp ('identical-' + [guid]::NewGuid().ToString('N') + '.wpilog')) -Content 'same content'
        $item = Get-Item -LiteralPath $script:file
        $script:meta = [pscustomobject]@{
            Length           = [int64]$item.Length
            LastWriteTimeUtc = $item.LastWriteTimeUtc
        }
    }

    It 'treats a file as identical when size and timestamp match' {
        Test-IdenticalFile -Path $script:file -File $script:meta | Should -BeTrue
    }

    It 'tolerates the timestamp rounding of FAT32/exFAT drives' {
        $script:meta.LastWriteTimeUtc = $script:meta.LastWriteTimeUtc.AddSeconds(2)
        Test-IdenticalFile -Path $script:file -File $script:meta | Should -BeTrue
    }

    It 'is false when the size differs' {
        $script:meta.Length = $script:meta.Length + 1
        Test-IdenticalFile -Path $script:file -File $script:meta | Should -BeFalse
    }

    It 'is false when the timestamp differs by more than the rounding window' {
        $script:meta.LastWriteTimeUtc = $script:meta.LastWriteTimeUtc.AddSeconds(10)
        Test-IdenticalFile -Path $script:file -File $script:meta | Should -BeFalse
    }
}

Describe 'Sync-LogFiles' {
    It 'pulls a log that exists only on the stick, keeping its relative path' {
        $case = New-SyncCase
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs/sub/from-stick.wpilog') -Content 'stick data' | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Pulled | Should -Be 1
        $result.Pushed | Should -Be 0
        $result.Failed | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $case.Local 'sub/from-stick.wpilog') -Raw).Trim() | Should -Be 'stick data'
    }

    It 'pushes a log that exists only on the computer' {
        $case = New-SyncCase
        Write-TestFile -Path (Join-Path $case.Local 'sub/from-laptop.hoot') -Content 'laptop data' | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Pushed | Should -Be 1
        $result.Pulled | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $case.Stick 'RobotLogs/sub/from-laptop.hoot') -Raw).Trim() | Should -Be 'laptop data'
    }

    It 'copies the newer copy when both sides have the same log' {
        $case = New-SyncCase
        $older = [datetime]::UtcNow.AddMinutes(-30)
        $newer = [datetime]::UtcNow.AddMinutes(-1)
        Write-TestFile -Path (Join-Path $case.Local 'both.wpilog') -Content 'older local copy' -LastWriteUtc $older | Out-Null
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs/both.wpilog') -Content 'newer stick copy' -LastWriteUtc $newer | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Pulled | Should -Be 1
        $result.Pushed | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $case.Local 'both.wpilog') -Raw).Trim() | Should -Be 'newer stick copy'
    }

    It 'pushes the newer local copy when the computer copy is newer' {
        $case = New-SyncCase
        $older = [datetime]::UtcNow.AddMinutes(-30)
        $newer = [datetime]::UtcNow.AddMinutes(-1)
        Write-TestFile -Path (Join-Path $case.Local 'both.hoot') -Content 'newer local copy' -LastWriteUtc $newer | Out-Null
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs/both.hoot') -Content 'older stick copy' -LastWriteUtc $older | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Pushed | Should -Be 1
        (Get-Content -LiteralPath (Join-Path $case.Stick 'RobotLogs/both.hoot') -Raw).Trim() | Should -Be 'newer local copy'
    }

    It 'skips a log that is identical on both sides' {
        $case = New-SyncCase
        $stamp = [datetime]::UtcNow.AddMinutes(-10)
        Write-TestFile -Path (Join-Path $case.Local 'same.wpilog') -Content 'identical content' -LastWriteUtc $stamp | Out-Null
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs/same.wpilog') -Content 'identical content' -LastWriteUtc $stamp | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Pulled | Should -Be 0
        $result.Pushed | Should -Be 0
        $result.Skipped | Should -Be 1
        $result.Failed | Should -Be 0
    }

    It 'ignores files that are not log files' {
        $case = New-SyncCase
        Write-TestFile -Path (Join-Path $case.Local 'notes.txt') -Content 'local' | Out-Null
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs/readme.md') -Content 'stick' | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Pulled | Should -Be 0
        $result.Pushed | Should -Be 0
        Test-Path -LiteralPath (Join-Path $case.Stick 'RobotLogs/notes.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $case.Local 'readme.md') | Should -BeFalse
    }

    It 'creates the local log folder and the stick exchange folder when they are missing' {
        $case = New-SyncCase
        $newLocal = Join-Path $case.Base 'new-local'
        $stickFolder = 'Logs-' + [guid]::NewGuid().ToString('N').Substring(0, 8)

        $result = Sync-LogFiles -LocalRoot $newLocal -StickRoot $case.Stick -StickFolder $stickFolder

        Test-Path -LiteralPath $newLocal | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $case.Stick $stickFolder) | Should -BeTrue
        $result.Failed | Should -Be 0
    }

    It 'counts a log it cannot copy as failed' {
        $case = New-SyncCase
        Write-TestFile -Path (Join-Path $case.Local 'x.wpilog') -Content 'cannot be pushed' | Out-Null
        # The exchange folder path is a regular file, so the copy destination is not a folder.
        Remove-Item -LiteralPath (Join-Path $case.Stick 'RobotLogs') -Recurse -Force
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs') -Content 'not a folder' | Out-Null

        $result = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $result.Failed | Should -Be 1
        $result.Pushed | Should -Be 0
    }

    It 'is idempotent: a second run copies nothing' {
        $case = New-SyncCase
        Write-TestFile -Path (Join-Path $case.Local 'l1.wpilog') -Content 'local' | Out-Null
        Write-TestFile -Path (Join-Path $case.Stick 'RobotLogs/s1.wpilog') -Content 'stick' | Out-Null

        $first = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'
        $second = Sync-LogFiles -LocalRoot $case.Local -StickRoot $case.Stick -StickFolder 'RobotLogs'

        $first.Pulled | Should -Be 1
        $first.Pushed | Should -Be 1
        $second.Pulled | Should -Be 0
        $second.Pushed | Should -Be 0
        $second.Skipped | Should -Be 2
        $second.Failed | Should -Be 0
    }
}

Describe 'Get-EjectVerb' {
    It 'returns the English Eject verb' {
        $item = New-FakeShellItem -VerbNames @('&Copy', '&Eject', 'P&roperties')
        $verb = Get-EjectVerb -Item $item
        $verb | Should -Not -BeNullOrEmpty
        (($verb.Name -replace '&', '').Trim()) | Should -Be 'Eject'
    }

    It 'recognizes a localized Eject verb' {
        $item = New-FakeShellItem -VerbNames @('&Auswerfen', 'Eigenschaften')
        $verb = Get-EjectVerb -Item $item
        $verb | Should -Not -BeNullOrEmpty
        (($verb.Name -replace '&', '').Trim()) | Should -Be 'Auswerfen'
    }

    It 'falls back to a case-insensitive substring match' {
        $item = New-FakeShellItem -VerbNames @('Eject this drive', 'Properties')
        $verb = Get-EjectVerb -Item $item
        $verb | Should -Not -BeNullOrEmpty
        $verb.Name | Should -Be 'Eject this drive'
    }

    It 'returns null when the item has no eject-ish verb' {
        $item = New-FakeShellItem -VerbNames @('&Copy', 'P&roperties', '&Rename')
        Get-EjectVerb -Item $item | Should -BeNullOrEmpty
    }
}

Describe 'Dismount-UsbDrive' {
    BeforeEach {
        $LogPath = Join-Path $script:Tmp ('eject-' + [guid]::NewGuid().ToString('N') + '.log')
        Mock Start-Sleep { }
        Mock Get-EjectVerb { $null }   # never invoke a real Shell eject verb
        Mock Invoke-Native { [pscustomobject]@{ ExitCode = 0; Output = '' } }
    }

    It 'reports success when the drive disappears' {
        Mock Test-DrivePresent { $false }

        Dismount-UsbDrive -DriveLetter 'E' -TimeoutSeconds 5 | Should -BeTrue
        Should -Invoke Invoke-Native -Times 0
    }

    It 'falls back to mountvol and reports failure when the drive stays mounted' {
        Mock Test-DrivePresent { $true }

        Dismount-UsbDrive -DriveLetter 'E' -TimeoutSeconds 0 | Should -BeFalse
        Should -Invoke Invoke-Native -Times 1
    }
}

Describe 'Get-ReadyUsbVolume' {
    BeforeEach {
        $LogPath = Join-Path $script:Tmp ('ready-' + [guid]::NewGuid().ToString('N') + '.log')
        $script:previousSystemDrive = $env:SystemDrive
        Mock Start-Sleep { }
        Mock Get-UsbDisks { New-FakeUsbDisk }
        Mock Get-DiskArrivalTime { (Get-Date).AddSeconds(-5) }
        Mock Get-DriveLetterForDisk { 'E' }
        Mock Get-MountedVolume { [pscustomobject]@{ FileSystem = 'FAT32'; FileSystemLabel = 'LOGS'; Size = 8000000000 } }
    }
    AfterEach {
        $env:SystemDrive = $script:previousSystemDrive
    }

    It 'returns the matched disk once its volume is ready' {
        $usb = Get-ReadyUsbVolume -VidPid 'VID_0781&PID_5583' -TimeoutSeconds 0 -GraceSeconds 120

        $usb | Should -Not -BeNullOrEmpty
        $usb.DriveLetter | Should -Be 'E'
        $usb.Volume.FileSystem | Should -Be 'FAT32'
        $usb.Disk.DiskIndex | Should -Be 2
    }

    It 'returns nothing for a disk that does not match the VID/PID' {
        $usb = Get-ReadyUsbVolume -VidPid 'VID_090C&PID_1000' -TimeoutSeconds 0 -GraceSeconds 0

        $usb | Should -BeNullOrEmpty
        Should -Invoke Get-DriveLetterForDisk -Times 0
    }

    It 'ignores a matching disk that arrived before the arrival window' {
        Mock Get-DiskArrivalTime { (Get-Date).AddSeconds(-500) }

        $usb = Get-ReadyUsbVolume -VidPid 'VID_0781&PID_5583' -TimeoutSeconds 0 -GraceSeconds 120

        $usb | Should -BeNullOrEmpty
        Should -Invoke Get-DriveLetterForDisk -Times 0
    }

    It 'continues when the arrival time cannot be determined' {
        Mock Get-DiskArrivalTime { $null }

        $usb = Get-ReadyUsbVolume -VidPid 'VID_0781&PID_5583' -TimeoutSeconds 0 -GraceSeconds 120

        $usb | Should -Not -BeNullOrEmpty
        $usb.DriveLetter | Should -Be 'E'
    }

    It 'never picks the system drive' {
        $env:SystemDrive = 'E:'

        $usb = Get-ReadyUsbVolume -VidPid 'VID_0781&PID_5583' -TimeoutSeconds 0 -GraceSeconds 120

        $usb | Should -BeNullOrEmpty
    }

    It 'skips a volume that is mounted but has no usable filesystem' {
        Mock Get-MountedVolume { [pscustomobject]@{ FileSystem = 'RAW'; FileSystemLabel = ''; Size = 0 } }

        $usb = Get-ReadyUsbVolume -VidPid 'VID_0781&PID_5583' -TimeoutSeconds 0 -GraceSeconds 120

        $usb | Should -BeNullOrEmpty
    }

    It 'waits when the disk has no drive letter yet' {
        Mock Get-DriveLetterForDisk { $null }

        $usb = Get-ReadyUsbVolume -VidPid 'VID_0781&PID_5583' -TimeoutSeconds 0 -GraceSeconds 120

        $usb | Should -BeNullOrEmpty
        Should -Invoke Get-MountedVolume -Times 0
    }
}

Describe 'Invoke-UsbLogSync' {
    BeforeEach {
        $script:RunLog = Join-Path $script:Tmp ('run-' + [guid]::NewGuid().ToString('N') + '.log')
        $LogPath = $script:RunLog
        Mock Get-ReadyUsbVolume { New-ReadyUsbVolume -Letter 'E' }
        Mock Sync-LogFiles { New-SyncResult -Pulled 1 -Bytes 100 }
        Mock Clear-VolumeWriteCache { }
        Mock Dismount-UsbDrive { $true }
    }

    It 'refuses to run with both -CopyOnly and -EjectOnly' {
        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LogPath $script:RunLog -CopyOnly -EjectOnly

        $code | Should -Be 1
        Should -Invoke Get-ReadyUsbVolume -Times 0
    }

    It 'exits 0 and does nothing when no matching volume appears' {
        Mock Get-ReadyUsbVolume { $null }

        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LogPath $script:RunLog

        $code | Should -Be 0
        Should -Invoke Sync-LogFiles -Times 0
        Should -Invoke Dismount-UsbDrive -Times 0
    }

    It 'syncs and ejects on success' {
        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LocalLogRoot $script:Tmp -LogPath $script:RunLog

        $code | Should -Be 0
        Should -Invoke Sync-LogFiles -Times 1
        Should -Invoke Clear-VolumeWriteCache -Times 1
        Should -Invoke Dismount-UsbDrive -Times 1
    }

    It 'leaves the drive mounted with -CopyOnly' {
        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LocalLogRoot $script:Tmp -LogPath $script:RunLog -CopyOnly

        $code | Should -Be 0
        Should -Invoke Sync-LogFiles -Times 1
        Should -Invoke Dismount-UsbDrive -Times 0
    }

    It 'does not eject and exits 1 when a file failed to sync' {
        Mock Sync-LogFiles { New-SyncResult -Failed 2 }

        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LocalLogRoot $script:Tmp -LogPath $script:RunLog

        $code | Should -Be 1
        Should -Invoke Dismount-UsbDrive -Times 0
        (Get-Content -LiteralPath $script:RunLog -Raw) | Should -Match 'Not ejecting E:'
    }

    It 'exits 1 when the eject fails' {
        Mock Dismount-UsbDrive { $false }

        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LocalLogRoot $script:Tmp -LogPath $script:RunLog

        $code | Should -Be 1
        Should -Invoke Dismount-UsbDrive -Times 1
    }

    It 'only ejects with -EjectOnly' {
        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LogPath $script:RunLog -EjectOnly

        $code | Should -Be 0
        Should -Invoke Sync-LogFiles -Times 0
        Should -Invoke Clear-VolumeWriteCache -Times 0
        Should -Invoke Dismount-UsbDrive -Times 1
    }

    It 'exits 1 and logs the error on an unexpected exception' {
        Mock Get-ReadyUsbVolume { throw 'CIM exploded' }

        $code = Invoke-UsbLogSync -VendorProductId 'VID_0781&PID_5583' -LogPath $script:RunLog

        $code | Should -Be 1
        (Get-Content -LiteralPath $script:RunLog -Raw) | Should -Match 'Unhandled error: CIM exploded'
    }
}
