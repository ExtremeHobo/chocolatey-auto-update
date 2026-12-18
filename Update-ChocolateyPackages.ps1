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

    $constraintRx = "'([\w\.\-]+) [\d\.]+ constraint: ([\w\.\-]+) \(>= ([\d\.]+)\)'"

    function Invoke-Choco([string]$Name, [string[]]$Extra) {
        $o = & $choco upgrade $Name -y --no-progress @Extra 2>&1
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

    # Upgrade one package, fixing the known failure modes automatically:
    #  1. broken lib constraint (keepass needs keepass.install >= X) -> upgrade that dep first
    #  2. unresolvable/stale dependency (kb2919442)                  -> --ignore-dependencies
    #  3. installer fails because the app is running                  -> close app, retry
    function Update-Package([string]$Name, [int]$Depth = 0) {
        $r = Invoke-Choco $Name @()
        $log = @($r.Out)
        if ($r.Code -ne 0 -and $Depth -lt 3) {
            foreach ($m in [regex]::Matches($r.Text, $constraintRx)) {
                $dep = $m.Groups[2].Value
                if ($dep -ne $Name -and -not $script:healed.ContainsKey($dep)) {
                    $script:healed[$dep] = $true
                    Write-Log ("  broken constraint: {0} needs {1} >= {2}; fixing {1} first" -f $m.Groups[1].Value, $dep, $m.Groups[3].Value) 'WARN'
                    $h = Update-Package $dep ($Depth + 1)
                    Write-Log ("  fix {0} exit {1}" -f $dep, $h.Code)
                }
            }
            if ($script:healed.Count) { $r = Invoke-Choco $Name @(); $log += $r.Out }
        }
        if ($r.Code -ne 0 -and $r.Text -match 'Unable to resolve dependenc|Unable to find a version of|constraint') {
            Write-Log ("  dependency problem; retrying {0} with --ignore-dependencies" -f $Name) 'WARN'
            $r = Invoke-Choco $Name @('--ignore-dependencies'); $log += $r.Out
        }
        if ($r.Code -ne 0 -and $r.Code -ne 3010 -and (Stop-PackageApp $Name)) {
            $r = Invoke-Choco $Name @('--ignore-dependencies'); $log += $r.Out
        }
        return @{ Code = $r.Code; Out = $log }
    }

    $script:healed = @{}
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
