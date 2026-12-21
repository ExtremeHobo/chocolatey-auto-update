#Requires -Version 5.1
<#
.SYNOPSIS
  Silently upgrade every installed Chocolatey package. Intended for Task Scheduler (SYSTEM).

.DESCRIPTION
  Finds outdated packages with `choco outdated --limit-output --no-progress`, then
  upgrades each one with `choco upgrade <name> -y --no-progress --ignore-dependencies`.
  Dependency constraints are skipped so an upgrade always proceeds. For the duration
  of the run, Chocolatey `webRequestTimeoutSeconds` is set to 600 (10 minutes) and
  restored afterward. Logging is under C:\ProgramData\ChocolateyAutoUpdate\logs.
  No interactive prompts. Exit code is 0 on success, 1 if any package failed, or a
  distinct code when choco itself is missing / cannot start.

.PARAMETER LogDir
  Override log directory (default: C:\ProgramData\ChocolateyAutoUpdate\logs).
#>
[CmdletBinding()]
param(
    [string]$LogDir = 'C:\ProgramData\ChocolateyAutoUpdate\logs'
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# Distinct codes when we fail before choco returns one.
$EXIT_CHOCO_MISSING = 60
$EXIT_CHOCO_START_FAILED = 61
$EXIT_UNEXPECTED = 62

# Chocolatey has no per-command web-timeout flag; override the config setting for this run.
$WEB_REQUEST_TIMEOUT_SECONDS = 600

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0:yyyy-MM-dd HH:mm:ss}  [{1}]  {2}' -f (Get-Date), $Level, $Message
    try {
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        # Last resort: nothing interactive.
    }
}

function Resolve-ChocoPath {
    $candidates = @()
    if ($env:ChocolateyInstall) {
        $candidates += (Join-Path $env:ChocolateyInstall 'bin\choco.exe')
        $candidates += (Join-Path $env:ChocolateyInstall 'choco.exe')
    }
    $candidates += 'C:\ProgramData\chocolatey\bin\choco.exe'
    $candidates += 'C:\ProgramData\chocolatey\choco.exe'

    foreach ($path in $candidates) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            return (Resolve-Path -LiteralPath $path).Path
        }
    }

    $cmd = Get-Command choco.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) {
        return $cmd.Source
    }
    return $null
}

function Get-ChocoConfigValue {
    param([string]$Choco, [string]$Name)
    $raw = & $Choco config get --name=$Name --limit-output 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    foreach ($line in ($raw -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -match '^\d+$') {
            return $t
        }
        if ($t -match '=\s*(\d+)\s*$') {
            return $Matches[1]
        }
    }
    return $null
}

function Set-ChocoConfigValue {
    param([string]$Choco, [string]$Name, [string]$Value)
    $out = & $Choco config set --name=$Name --value=$Value 2>&1 | Out-String
    # 0 = updated; 2 = already set (enhanced exit codes).
    return @{ Code = $LASTEXITCODE; Text = $out.Trim(); Ok = ($LASTEXITCODE -eq 0 -or $LASTEXITCODE -eq 2) }
}

$script:RestoreWebTimeout = $false
$script:PreviousWebTimeout = $null
$script:ChocoPath = $null

function Restore-ChocoWebRequestTimeout {
    if (-not $script:RestoreWebTimeout -or -not $script:ChocoPath) {
        return
    }
    $script:RestoreWebTimeout = $false
    if ([string]::IsNullOrWhiteSpace($script:PreviousWebTimeout)) {
        Write-Log 'Skipping webRequestTimeoutSeconds restore; previous value was unknown.' 'WARN'
        return
    }
    if ($script:PreviousWebTimeout -eq "$WEB_REQUEST_TIMEOUT_SECONDS") {
        return
    }
    try {
        $restored = Set-ChocoConfigValue $script:ChocoPath 'webRequestTimeoutSeconds' $script:PreviousWebTimeout
        if ($restored.Ok) {
            Write-Log ("Restored webRequestTimeoutSeconds={0}" -f $script:PreviousWebTimeout)
        }
        else {
            Write-Log ("Failed to restore webRequestTimeoutSeconds={0}: {1}" -f $script:PreviousWebTimeout, $restored.Text) 'WARN'
        }
    }
    catch {
        Write-Log ("Failed to restore webRequestTimeoutSeconds: {0}" -f $_.Exception.Message) 'WARN'
    }
}

try {
    if (-not (Test-Path -LiteralPath $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:LogFile = Join-Path $LogDir ("choco-upgrade-{0}-{1}.log" -f $stamp, $PID)
    $latest = Join-Path $LogDir 'latest.log'

    # Also mirror into latest.log for easy tailing.
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($script:LogFile, '', $utf8NoBom)
    Write-Log "Begin Chocolatey upgrade (user=$env:USERNAME computer=$env:COMPUTERNAME pid=$PID)"
    Write-Log ("Identity: {0}" -f [Security.Principal.WindowsIdentity]::GetCurrent().Name)

    $choco = Resolve-ChocoPath
    if (-not $choco) {
        Write-Log 'Chocolatey not found (checked ChocolateyInstall and C:\ProgramData\chocolatey).' 'ERROR'
        Copy-Item -LiteralPath $script:LogFile -Destination $latest -Force -ErrorAction SilentlyContinue
        exit $EXIT_CHOCO_MISSING
    }

    $script:ChocoPath = $choco
    Write-Log "Using choco: $choco"

    try {
        $script:PreviousWebTimeout = Get-ChocoConfigValue $choco 'webRequestTimeoutSeconds'
        Write-Log ("Current webRequestTimeoutSeconds={0}" -f $(if ($script:PreviousWebTimeout) { $script:PreviousWebTimeout } else { '(unknown)' }))
        $setTimeout = Set-ChocoConfigValue $choco 'webRequestTimeoutSeconds' "$WEB_REQUEST_TIMEOUT_SECONDS"
        if ($setTimeout.Ok) {
            $script:RestoreWebTimeout = $true
            Write-Log ("Set webRequestTimeoutSeconds={0} for this run" -f $WEB_REQUEST_TIMEOUT_SECONDS)
        }
        else {
            Write-Log ("Failed to set webRequestTimeoutSeconds={0}: {1}" -f $WEB_REQUEST_TIMEOUT_SECONDS, $setTimeout.Text) 'WARN'
        }
    }
    catch {
        Write-Log ("Could not set webRequestTimeoutSeconds={0}: {1}" -f $WEB_REQUEST_TIMEOUT_SECONDS, $_.Exception.Message) 'WARN'
    }

    try {
        $verOut = & $choco --version 2>&1 | Out-String
        Write-Log ("choco --version => {0}" -f $verOut.Trim())
    }
    catch {
        Write-Log ("choco --version failed: {0}" -f $_.Exception.Message) 'WARN'
    }

    # Upgrade packages ONE AT A TIME so a single broken package
    # can't block every other upgrade. --ignore-dependencies skips
    # constraint checks so each upgrade always proceeds.
    $outdatedRaw = & $choco outdated --limit-output --no-progress 2>&1
    $outdated = @()
    foreach ($line in $outdatedRaw) {
        $p = "$line".Split('|')
        if ($p.Count -ge 4 -and $p[0] -and $p[3].Trim() -ne 'true') {
            $outdated += [pscustomobject]@{ Name = $p[0].Trim(); From = $p[1]; To = $p[2] }
        }
    }
    Write-Log ("Outdated packages: {0}" -f $outdated.Count)
    foreach ($o in $outdated) { Write-Log ("  {0} {1} -> {2}" -f $o.Name, $o.From, $o.To) }

    function Invoke-Choco([string]$Name) {
        $o = & $choco upgrade $Name -y --no-progress --ignore-dependencies 2>&1
        return @{ Code = $LASTEXITCODE; Out = $o; Text = ($o | Out-String) }
    }

    # Close the app a package installs (e.g. KeePass.exe for keepass.install) so its
    # installer can replace files. Only used after a normal attempt has already failed.
    function Stop-PackageApp([string]$Name) {
        $base = $Name -replace '\.(install|portable|app)$', ''
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.Id -ne $PID -and $_.ProcessName -notmatch '^(choco|powershell|pwsh|wscript|cmd|conhost)$' -and
            ($_.ProcessName -like "$base*" -or ($_.Path -and $_.Path -like "*\$base*\*"))
        }
        foreach ($pr in $procs) {
            Write-Log ("  closing running app {0} (pid {1}) so {2} can upgrade" -f $pr.ProcessName, $pr.Id, $Name) 'WARN'
            Stop-Process -Id $pr.Id -Force -ErrorAction SilentlyContinue
        }
        if ($procs) { Start-Sleep -Seconds 3 }
        return [bool]$procs
    }

    # Upgrade one package. Dependency checks are always skipped.
    # If the installer fails because the app is running, close it and retry.
    function Update-Package([string]$Name) {
        $r = Invoke-Choco $Name
        $log = @($r.Out)
        if ($r.Code -ne 0 -and $r.Code -ne 3010 -and (Stop-PackageApp $Name)) {
            $r = Invoke-Choco $Name; $log += $r.Out
        }
        return @{ Code = $r.Code; Out = $log }
    }

    $upgraded = @(); $failed = @()
    foreach ($o in $outdated) {
        $pkgLog = Join-Path $LogDir ("choco-upgrade-{0}-{1}.out.log" -f $stamp, $o.Name)
        Write-Log ("Upgrading {0} ..." -f $o.Name)
        $res = Update-Package $o.Name
        $res.Out | Out-File -LiteralPath $pkgLog -Encoding UTF8
        if ($res.Code -eq 0 -or $res.Code -eq 3010) {
            $upgraded += $o
            Write-Log ("  OK   {0} {1} -> {2}" -f $o.Name, $o.From, $o.To)
        }
        else {
            $failed += $o
            Write-Log ("  FAIL {0} (exit {1}) - see {2}" -f $o.Name, $res.Code, $pkgLog) 'ERROR'
            $res.Out | Select-Object -Last 15 | ForEach-Object { Write-Log ("       {0}" -f $_) 'ERROR' }
        }
    }

    Write-Log '================ SUMMARY ================'
    Write-Log ("Upgraded: {0}" -f $upgraded.Count)
    foreach ($o in $upgraded) { Write-Log ("  {0} {1} -> {2}" -f $o.Name, $o.From, $o.To) }
    Write-Log ("Failed:   {0}" -f $failed.Count)
    foreach ($o in $failed) { Write-Log ("  {0}" -f $o.Name) 'ERROR' }
    $exitCode = if ($failed.Count -gt 0) { 1 } else { 0 }

    Restore-ChocoWebRequestTimeout
    Copy-Item -LiteralPath $script:LogFile -Destination $latest -Force -ErrorAction SilentlyContinue
    exit $exitCode
}
catch {
    try {
        Write-Log ("UNEXPECTED: {0}" -f $_.Exception.Message) 'ERROR'
        Restore-ChocoWebRequestTimeout
        if ($script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) {
            $latest = Join-Path $LogDir 'latest.log'
            Copy-Item -LiteralPath $script:LogFile -Destination $latest -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
    if ($_.Exception.Message -match 'cannot find|not found|Start-Process') {
        exit $EXIT_CHOCO_START_FAILED
    }
    exit $EXIT_UNEXPECTED
}
