#Requires -Version 5.1
<#
.SYNOPSIS
  Silently upgrade every installed Chocolatey package. Intended for Task Scheduler (SYSTEM).

.DESCRIPTION
  Runs `choco upgrade all -y --no-progress` with logging under
  C:\ProgramData\ChocolateyAutoUpdate\logs. No interactive prompts. Exit code from choco
  is preserved (or a distinct code when choco itself is missing / cannot start).

.PARAMETER DryRun
  Log what would run and verify choco is reachable; do not upgrade packages.

.PARAMETER LogDir
  Override log directory (default: C:\ProgramData\ChocolateyAutoUpdate\logs).
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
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
    Write-Log "Begin Chocolatey upgrade (DryRun=$DryRun user=$env:USERNAME computer=$env:COMPUTERNAME pid=$PID)"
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

    $argList = @('upgrade', 'all', '-y', '--no-progress', '--limit-output')
    Write-Log ("Command: `"{0}`" {1}" -f $choco, ($argList -join ' '))

    if ($DryRun) {
        Write-Log 'DryRun requested; skipping upgrade.'
        Copy-Item -LiteralPath $script:LogFile -Destination $latest -Force -ErrorAction SilentlyContinue
        exit 0
    }

    $stdoutLog = Join-Path $LogDir ("choco-upgrade-{0}.stdout.log" -f $stamp)
    $stderrLog = Join-Path $LogDir ("choco-upgrade-{0}.stderr.log" -f $stamp)

    $proc = Start-Process -FilePath $choco `
        -ArgumentList $argList `
        -WorkingDirectory (Split-Path -Parent $choco) `
        -RedirectStandardOutput $stdoutLog `
        -RedirectStandardError $stderrLog `
        -WindowStyle Hidden `
        -Wait `
        -PassThru `
        -ErrorAction Stop

    $exitCode = $proc.ExitCode
    Write-Log ("choco exited with code {0}" -f $exitCode)

    foreach ($side in @(@{Path=$stdoutLog; Label='stdout'}, @{Path=$stderrLog; Label='stderr'})) {
        if (Test-Path -LiteralPath $side.Path) {
            $tail = Get-Content -LiteralPath $side.Path -Tail 80 -ErrorAction SilentlyContinue
            if ($tail) {
                Write-Log ("--- {0} (tail) ---" -f $side.Label)
                foreach ($t in $tail) { Write-Log ("  {0}" -f $t) }
            }
        }
    }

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
