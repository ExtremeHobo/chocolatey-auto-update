@echo off
:: Double-click (or right-click Run as administrator) to install Chocolatey if needed
:: and register the silent SYSTEM scheduled task.
setlocal
net session >nul 2>&1
if not %errorlevel%==0 (
  echo Requesting elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

set "ROOT=%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%ROOT%Register-ChocolateyUpdateTask.ps1"
if errorlevel 1 (
  echo Registration failed.
  pause
  exit /b 1
)

echo.
echo Smoke-test DryRun (silent)...
wscript //B //Nologo "%ProgramData%\ChocolateyAutoUpdate\scripts\Invoke-ChocolateyUpdateSilent.vbs" -DryRun
echo DryRun exit=%ERRORLEVEL%
echo Logs: %ProgramData%\ChocolateyAutoUpdate\logs\latest.log
echo.
schtasks /Query /TN "Chocolatey Auto Update" /V /FO LIST | findstr /I /C:"Task Name" /C:"Run As User" /C:"Task To Run" /C:"Start Time" /C:"Status" /C:"Run Level" /C:"Schedule Type"
echo.
pause
