#Requires -Version 5.1
<#
.SYNOPSIS
  Silently upgrade every installed Chocolatey package. Intended for Task Scheduler (SYSTEM).

.DESCRIPTION
  Runs `choco upgrade all -y --no-progress` with logging under
  C:\ProgramData\ChocolateyAutoUpdate\logs. No interactive prompts. Exit code from choco
  is preserved (or a distinct code when choco itself is missing / cannot start).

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

    Write-Log "Using choco: $choco"
    try {
        $verOut = & $choco --version 2>&1 | Out-String
        Write-Log ("choco --version => {0}" -f $verOut.Trim())
    }
    catch {
        Write-Log ("choco --version failed: {0}" -f $_.Exception.Message) 'WARN'
    }

    # Upgrade packages ONE AT A TIME so a single broken package/dependency
    # (e.g. keepass.install, KB2919355) can't block every other upgrade.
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

    # Heal broken dependency constraints in the lib folder first (e.g. keepass 2.62.0
    # needs keepass.install >= 2.62.0 but keepass.install is stuck at 2.54.0). While any
    # such constraint is unresolved, choco refuses to upgrade ANY package.
    $healed = @{}
    for ($pass = 0; $pass -lt 5; $pass++) {
        $probe = (& $choco upgrade chocolatey -y --no-progress --noop 2>&1 | Out-String)
        $ms = [regex]::Matches($probe, "'([\w\.\-]+) [\d\.]+ constraint: ([\w\.\-]+) \(>= ([\d\.]+)\)'")
        $todo = @($ms | Where-Object { -not $healed.ContainsKey($_.Groups[2].Value) })
        if ($todo.Count -eq 0) { break }
        foreach ($m in $todo) {
            $dep = $m.Groups[2].Value; $ver = $m.Groups[3].Value
            $healed[$dep] = $true
            Write-Log ("Broken constraint: {0} needs {1} >= {2}; upgrading {1} directly" -f $m.Groups[1].Value, $dep, $ver) 'WARN'
            $hOut = & $choco upgrade $dep -y --no-progress --ignore-dependencies 2>&1
            $hCode = $LASTEXITCODE
            Write-Log ("  heal {0} exit {1}" -f $dep, $hCode)
            if ($hCode -ne 0) { $hOut | Select-Object -Last 15 | ForEach-Object { Write-Log ("       {0}" -f $_) 'ERROR' } }
        }
    }

    $upgraded = @(); $failed = @()
    foreach ($o in $outdated) {
        $pkgLog = Join-Path $LogDir ("choco-upgrade-{0}-{1}.out.log" -f $stamp, $o.Name)
        Write-Log ("Upgrading {0} ..." -f $o.Name)
        $out = & $choco upgrade $o.Name -y --no-progress 2>&1
        $code = $LASTEXITCODE
        $out | Out-File -LiteralPath $pkgLog -Encoding UTF8

        # Dependency-resolution failures (stale/unlisted deps like kb2919442 or a stuck
        # keepass.install): retry without re-resolving dependencies.
        if ($code -ne 0 -and (($out | Out-String) -match 'Unable to resolve dependenc|Unable to find a version of')) {
            Write-Log ("  dependency problem; retrying {0} with --ignore-dependencies" -f $o.Name) 'WARN'
            $out = & $choco upgrade $o.Name -y --no-progress --ignore-dependencies 2>&1
            $code = $LASTEXITCODE
            $out | Out-File -LiteralPath $pkgLog -Encoding UTF8 -Append
        }

        if ($code -eq 0 -or $code -eq 3010) {
            $upgraded += $o
            Write-Log ("  OK   {0} {1} -> {2}" -f $o.Name, $o.From, $o.To)
        }
        else {
            $failed += $o
            Write-Log ("  FAIL {0} (exit {1}) - see {2}" -f $o.Name, $code, $pkgLog) 'ERROR'
            $out | Select-Object -Last 15 | ForEach-Object { Write-Log ("       {0}" -f $_) 'ERROR' }
        }
    }

    Write-Log '================ SUMMARY ================'
    Write-Log ("Upgraded: {0}" -f $upgraded.Count)
    foreach ($o in $upgraded) { Write-Log ("  {0} {1} -> {2}" -f $o.Name, $o.From, $o.To) }
    Write-Log ("Failed:   {0}" -f $failed.Count)
    foreach ($o in $failed) { Write-Log ("  {0}" -f $o.Name) 'ERROR' }
    $exitCode = if ($failed.Count -gt 0) { 1 } else { 0 }

    Copy-Item -LiteralPath $script:LogFile -Destination $latest -Force -ErrorAction SilentlyContinue
    exit $exitCode
}
catch {
    try {
        Write-Log ("UNEXPECTED: {0}" -f $_.Exception.Message) 'ERROR'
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
