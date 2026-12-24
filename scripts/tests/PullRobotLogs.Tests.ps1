#requires -Version 5.1
<#
    Pester tests for scripts/pull-robot-logs.ps1 - the Task Scheduler wrapper around
    pull_robot_logs.py: argument building, interpreter discovery, exit-code propagation
    and wrapper logging.

    The wrapper itself is tested by running it in a child PowerShell process with a fake
    Python script, so the real pull_robot_logs.py (and its network/SSH code) is never
    touched. Runs on any OS with PowerShell 7 (or Windows PowerShell 5.1) and Pester 5+.

    Run from the repo root:  Invoke-Pester -Path scripts/tests
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')

    $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
    $script:Wrapper = Join-Path $script:ScriptsDir 'pull-robot-logs.ps1'
    $script:Tmp = New-TempDir -Prefix 'pit-pullwrapper'

    # Loads the wrapper's functions only (it returns early when dot-sourced).
    . $script:Wrapper

    $script:Python = Resolve-PythonInterpreter
    if ($script:Python -and -not (Test-PythonIs3 -Interpreter $script:Python)) { $script:Python = $null }

    # A stand-in "worker" that records its arguments and exits with $env:PIT_FAKE_EXIT.
    $script:FakeWorker = Join-Path $script:Tmp 'fake_pull_robot_logs.py'
    Set-Content -LiteralPath $script:FakeWorker -Encoding ASCII -Value @'
import json, os, sys
print("ARGS:" + json.dumps(sys.argv[1:]))
print("2026-01-01 00:00:00 [INFO] already timestamped by the worker")
print("untimestamped noise line")
sys.exit(int(os.environ.get("PIT_FAKE_EXIT", "0")))
'@
}

AfterAll {
    Remove-TempDir -Path $script:Tmp
}

Describe 'Get-PullWorkerArguments' {
    BeforeAll {
        $script:Interpreter = [pscustomobject]@{ Exe = 'C:\Python311\python.exe'; Prefix = @() }
    }

    It 'passes the worker script, hours, destination and log path' {
        $workerArgs = Get-PullWorkerArguments -Interpreter $script:Interpreter -ScriptPath 'C:\repo\pull_robot_logs.py' `
            -Hours 12 -Dest 'C:\RobotLogs' -LogPath 'C:\logs\pull.log'

        ($workerArgs -join '|') | Should -Be 'C:\repo\pull_robot_logs.py|--hours|12|--dest|C:\RobotLogs|--log|C:\logs\pull.log'
    }

    It 'adds the optional flags only when they are set' {
        $plain = Get-PullWorkerArguments -Interpreter $script:Interpreter -ScriptPath 'x.py' `
            -Hours 48 -Dest 'C:\RobotLogs' -LogPath 'C:\logs\pull.log'
        ($plain -join ' ') | Should -Not -Match '--dry-run|--force|--allow-wireless|--identity-file'

        $flagged = Get-PullWorkerArguments -Interpreter $script:Interpreter -ScriptPath 'x.py' `
            -Hours 48 -Dest 'C:\RobotLogs' -LogPath 'C:\logs\pull.log' -DryRun -Force -AllowWireless `
            -IdentityFile 'C:\keys\id_ed25519'

        ($flagged -join ' ') | Should -Match '--dry-run'
        ($flagged -join ' ') | Should -Match '--force'
        ($flagged -join ' ') | Should -Match '--allow-wireless'
        ($flagged -join ' ') | Should -Match '--identity-file C:\\keys\\id_ed25519'
    }

    It 'prefixes the launcher arguments of the py launcher' {
        $launcher = [pscustomobject]@{ Exe = 'C:\Windows\py.exe'; Prefix = @('-3') }
        $workerArgs = Get-PullWorkerArguments -Interpreter $launcher -ScriptPath 'x.py' `
            -Hours 1 -Dest 'd' -LogPath 'l'

        $workerArgs[0] | Should -Be '-3'
        $workerArgs[1] | Should -Be 'x.py'
    }

    It 'formats -Hours with the invariant culture' {
        $previous = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            $commaCulture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE')
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $commaCulture
            if ((1.5).ToString() -ne '1,5') {
                Set-ItResult -Skipped -Because 'the de-DE culture formatting is not available on this host'
                return
            }

            $workerArgs = Get-PullWorkerArguments -Interpreter $script:Interpreter -ScriptPath 'x.py' `
                -Hours 1.5 -Dest 'd' -LogPath 'l'

            ($workerArgs -join ' ') | Should -Match '--hours 1\.5 '
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $previous
        }
    }
}

Describe 'pull-robot-logs.ps1 wrapper process' {
    BeforeEach {
        if (-not $script:Python) { Set-ItResult -Skipped -Because 'no Python 3 interpreter was found' }
        $script:Dest = Join-Path $script:Tmp 'dest'
        $script:Log = Join-Path $script:Tmp ('wrapper-' + [guid]::NewGuid().ToString('N') + '.log')
        $script:previousFakeExit = $env:PIT_FAKE_EXIT
    }
    AfterEach {
        $env:PIT_FAKE_EXIT = $script:previousFakeExit
    }

    It 'runs the worker and forwards every argument' {
        $res = Invoke-TestPwsh -ScriptPath $script:Wrapper -Arguments @(
            '-ScriptPath', $script:FakeWorker
            '-PythonExe', $script:Python.Exe
            '-Hours', '12'
            '-Dest', $script:Dest
            '-LogPath', $script:Log
            '-IdentityFile', 'C:/keys/id_ed25519'
            '-DryRun', '-Force', '-AllowWireless'
        )

        $res.ExitCode | Should -Be 0
        $res.Output | Should -Match '"--hours", "12"'
        $res.Output | Should -Match ('"--dest", "' + [regex]::Escape($script:Dest) + '"')
        $res.Output | Should -Match ('"--log", "' + [regex]::Escape($script:Log) + '"')
        $res.Output | Should -Match '"--identity-file", "C:/keys/id_ed25519"'
        $res.Output | Should -Match '"--dry-run"'
        $res.Output | Should -Match '"--force"'
        $res.Output | Should -Match '"--allow-wireless"'
    }

    It 'returns the worker exit code' {
        $env:PIT_FAKE_EXIT = '3'

        $res = Invoke-TestPwsh -ScriptPath $script:Wrapper -Arguments @(
            '-ScriptPath', $script:FakeWorker
            '-PythonExe', $script:Python.Exe
            '-Dest', $script:Dest
            '-LogPath', $script:Log
        )

        $res.ExitCode | Should -Be 3
    }

    It 'echoes the worker output and logs only the lines the worker did not timestamp' {
        $res = Invoke-TestPwsh -ScriptPath $script:Wrapper -Arguments @(
            '-ScriptPath', $script:FakeWorker
            '-PythonExe', $script:Python.Exe
            '-Dest', $script:Dest
            '-LogPath', $script:Log
        )

        $res.ExitCode | Should -Be 0
        $res.Output | Should -Match 'already timestamped by the worker'
        $res.Output | Should -Match 'untimestamped noise line'

        $logText = Get-Content -LiteralPath $script:Log -Raw
        $logText | Should -Match 'python: untimestamped noise line'
        $logText | Should -Not -Match 'already timestamped by the worker'
    }

    It 'exits 1 with a log line when the worker script is missing' {
        $res = Invoke-TestPwsh -ScriptPath $script:Wrapper -Arguments @(
            '-ScriptPath', (Join-Path $script:Tmp 'no-such-worker.py')
            '-PythonExe', $script:Python.Exe
            '-Dest', $script:Dest
            '-LogPath', $script:Log
        )

        $res.ExitCode | Should -Be 1
        $res.Output | Should -Match 'not found'
        (Get-Content -LiteralPath $script:Log -Raw) | Should -Match '\[ERROR\].*not found'
    }

    It 'exits 1 with a log line when the requested interpreter does not exist' {
        $res = Invoke-TestPwsh -ScriptPath $script:Wrapper -Arguments @(
            '-ScriptPath', $script:FakeWorker
            '-PythonExe', 'pit-no-such-python-interpreter'
            '-Dest', $script:Dest
            '-LogPath', $script:Log
        )

        $res.ExitCode | Should -Be 1
        $res.Output | Should -Match 'was not found on PATH'
        (Get-Content -LiteralPath $script:Log -Raw) | Should -Match '\[ERROR\]'
    }
}
