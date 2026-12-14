#Requires -Version 5.1
<#
.SYNOPSIS
  Install scripts under ProgramData and register a daily SYSTEM Chocolatey upgrade task.

.DESCRIPTION
  Copies updater scripts to C:\ProgramData\ChocolateyAutoUpdate\scripts, ensures the log
  folder exists, and creates/updates scheduled task "Chocolatey Auto Update" that runs
  daily at 03:00 local time as SYSTEM with highest privileges, launching via wscript so
  PowerShell never flashes a window.

  Must be run elevated (Administrators). Prefer:
    powershell -NoProfile -ExecutionPolicy Bypass -File Register-ChocolateyUpdateTask.ps1
#>
[CmdletBinding()]
param(
    [string]$SourceDir = $PSScriptRoot,
    [string]$InstallRoot = 'C:\ProgramData\ChocolateyAutoUpdate',
    [string]$TaskName = 'Chocolatey Auto Update',
    [string]$DailyTime = '03:00',
    [switch]$SkipCopy
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot can be empty in param defaults on Windows PowerShell 5.1; fall back.
if ([string]::IsNullOrWhiteSpace($SourceDir)) {
    $SourceDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath }
                 else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
}
if ([string]::IsNullOrWhiteSpace($SourceDir)) {
    throw "Could not determine script folder. Pass -SourceDir explicitly."
}

function Test-IsElevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsElevated)) {
    throw "Elevation required. Re-run from an elevated PowerShell (Run as administrator)."
}

$scriptsDir = Join-Path $InstallRoot 'scripts'
$logsDir = Join-Path $InstallRoot 'logs'

New-Item -ItemType Directory -Path $scriptsDir -Force | Out-Null
New-Item -ItemType Directory -Path $logsDir -Force | Out-Null

$required = @(
    'Update-ChocolateyPackages.ps1',
    'Invoke-ChocolateyUpdateSilent.vbs'
)

if (-not $SkipCopy) {
    foreach ($name in $required) {
        $src = Join-Path $SourceDir $name
        if (-not (Test-Path -LiteralPath $src)) {
            throw "Missing source file: $src"
        }
        Copy-Item -LiteralPath $src -Destination (Join-Path $scriptsDir $name) -Force
    }
    Write-Host "Installed scripts to $scriptsDir"
}

$vbs = Join-Path $scriptsDir 'Invoke-ChocolateyUpdateSilent.vbs'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
if (-not (Test-Path -LiteralPath $wscript)) {
    throw "wscript.exe not found at $wscript"
}
if (-not (Test-Path -LiteralPath $vbs)) {
    throw "Silent launcher not found at $vbs"
}

# schtasks XML gives Hidden + SYSTEM + Highest reliably across Windows builds.
$xmlPath = Join-Path $env:TEMP 'ChocolateyAutoUpdate-task.xml'
$startBoundary = (Get-Date).Date.AddHours(3).ToString("yyyy-MM-ddTHH:mm:ss")

# Parse DailyTime HH:mm
if ($DailyTime -notmatch '^\d{1,2}:\d{2}$') {
    throw "DailyTime must be HH:mm (got '$DailyTime')"
}
$parts = $DailyTime.Split(':')
$hh = [int]$parts[0]
$mm = [int]$parts[1]
$startBoundary = (Get-Date).Date.AddHours($hh).AddMinutes($mm).ToString('yyyy-MM-ddTHH:mm:ss')

$vbsXml = [System.Security.SecurityElement]::Escape($vbs)
$wscriptXml = [System.Security.SecurityElement]::Escape($wscript)

$xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Silently upgrade all Chocolatey packages as SYSTEM (no visible window).</Description>
    <URI>\$TaskName</URI>
  </RegistrationInfo>
  <Triggers>
    <CalendarTrigger>
      <StartBoundary>$startBoundary</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByDay>
        <DaysInterval>1</DaysInterval>
      </ScheduleByDay>
    </CalendarTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT4H</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$wscriptXml</Command>
      <Arguments>//B //Nologo "$vbsXml"</Arguments>
      <WorkingDirectory>$([System.Security.SecurityElement]::Escape($scriptsDir))</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@

Set-Content -LiteralPath $xmlPath -Value $xml -Encoding Unicode

& schtasks.exe /Create /TN $TaskName /XML $xmlPath /F | Out-Host
if ($LASTEXITCODE -ne 0) {
    throw "schtasks /Create failed with exit code $LASTEXITCODE"
}

Remove-Item -LiteralPath $xmlPath -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Registered task '$TaskName'"
Write-Host "  Principal : SYSTEM (S-1-5-18), HighestAvailable"
Write-Host "  Schedule  : Daily at $DailyTime local"
Write-Host "  Action    : wscript //B //Nologo `"$vbs`""
Write-Host "  Hidden    : true"
Write-Host "  Logs      : $logsDir"
Write-Host ""
Write-Host "Verify:"
Write-Host "  schtasks /Query /TN `"$TaskName`" /V /FO LIST"
Write-Host "  Get-ScheduledTask -TaskName `"$TaskName`" | Get-ScheduledTaskInfo"
