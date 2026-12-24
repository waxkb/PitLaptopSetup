@echo off
setlocal

rem One-shot pit laptop installer. Double-click to run; it asks for UAC elevation and
rem then runs scripts\install-all.ps1. Any arguments you pass to this file are forwarded
rem (use double quotes, e.g. -VendorProductId "VID_0781&PID_5583").

set "PS1=%~dp0scripts\install-all.ps1"
set "PIT_SELF=%~f0"
rem Keep this assignment unquoted: the set "PIT_ARGS=%*" form adds outer quotes that
rem break the quote parity of a forwarded -VendorProductId "VID_0781&PID_5583", and cmd
rem then splits the line at the ampersand. The user's own quotes are enough.
set PIT_ARGS=%*

if not exist "%PS1%" (
    echo install-all.ps1 not found at "%PS1%".
    pause
    exit /b 1
)

fltmc >nul 2>&1
if not errorlevel 1 goto run

echo Requesting administrator privileges...
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { $a = '/s /c \"\"' + $env:PIT_SELF + '\" ' + $env:PIT_ARGS + '\"'; Start-Process -FilePath 'cmd.exe' -Verb RunAs -ArgumentList $a -ErrorAction Stop } catch { Write-Host 'Elevation was cancelled or failed.'; exit 1 }" || goto elevfail
exit /b 0

:elevfail
echo.
pause
exit /b 1

:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "RC=%ERRORLEVEL%"
echo.
pause
exit /b %RC%
