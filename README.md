# Chocolatey Auto Update (SYSTEM, silent)

Silently upgrades every installed [Chocolatey](https://chocolatey.org/) package on a schedule, running as **SYSTEM** with highest privileges and **no visible window**.

Designed for always-on Windows boxes (homelab / servers) where a flashing PowerShell window would steal focus.

## What you get

| Piece | Role |
| --- | --- |
| `Update-ChocolateyPackages.ps1` | Upgrades each outdated package individually with `choco upgrade <name> -y --no-progress --ignore-dependencies` (dependency constraints never block an upgrade; one failure never blocks the rest; an app that blocks its own upgrade is closed and retried). Sets Chocolatey `webRequestTimeoutSeconds` to **600** (10 minutes) for the run, then restores the previous value. Logs under ProgramData. |
| `Invoke-ChocolateyUpdateSilent.vbs` | `wscript` launcher (WindowStyle 0) so PowerShell never flashes |
| `Register-ChocolateyUpdateTask.ps1` | Copies scripts to ProgramData and registers the scheduled task |
| `ChocolateyAutoUpdate.task.xml` | Optional raw Task Scheduler XML (SYSTEM / Hidden / daily 03:00) |

**Install layout (SYSTEM-safe):**

- Scripts: `C:\ProgramData\ChocolateyAutoUpdate\scripts\`
- Logs: `C:\ProgramData\ChocolateyAutoUpdate\logs\` (`latest.log` + timestamped files)

No API keys or machine secrets belong in this repo.

## Prerequisites

1. Windows with Task Scheduler
2. [Chocolatey](https://chocolatey.org/install) installed system-wide (default: `C:\ProgramData\chocolatey`)
3. An elevated PowerShell session to register the task

### Install Chocolatey (if needed)

From an **elevated** PowerShell:

```powershell
Set-ExecutionPolicy Bypass -Scope Process -Force
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072
iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
```

## Install / register (any Windows box)

1. Copy this folder somewhere convenient (or clone the repo).
2. Easiest: double-click **`Install-AsAdmin.cmd`** and approve the one UAC prompt (registers the SYSTEM task and immediately starts a real upgrade run).

Or open **elevated** PowerShell:

```powershell
cd path\to\chocolatey-auto-update
.\Register-ChocolateyUpdateTask.ps1
```

Defaults:

- Task name: `Chocolatey Auto Update`
- Schedule: **daily at 03:00 local**
- Principal: **SYSTEM**, **HighestAvailable**, **Hidden**
- Action: `wscript //B //Nologo …\Invoke-ChocolateyUpdateSilent.vbs`

Optional time override:

```powershell
.\Register-ChocolateyUpdateTask.ps1 -DailyTime '04:30'
```

### Manual XML import (alternative)

```powershell
Copy-Item .\Update-ChocolateyPackages.ps1,.\Invoke-ChocolateyUpdateSilent.vbs `
  C:\ProgramData\ChocolateyAutoUpdate\scripts\ -Force
New-Item -ItemType Directory -Path C:\ProgramData\ChocolateyAutoUpdate\logs -Force | Out-Null
schtasks /Create /TN "Chocolatey Auto Update" /XML .\ChocolateyAutoUpdate.task.xml /F
```

## Smoke test (silent)

Run the task once (silent / no window):

```powershell
schtasks /Run /TN "Chocolatey Auto Update"
schtasks /Query /TN "Chocolatey Auto Update" /V /FO LIST
Get-Content C:\ProgramData\ChocolateyAutoUpdate\logs\latest.log -Tail 40
```

## Verify the task

```powershell
schtasks /Query /TN "Chocolatey Auto Update" /V /FO LIST
Get-ScheduledTask -TaskName 'Chocolatey Auto Update' |
  Select-Object TaskName, State, @{n='User';e={$_.Principal.UserId}}, @{n='RunLevel';e={$_.Principal.RunLevel}}, @{n='Hidden';e={$_.Settings.Hidden}}
```

Expect: **SYSTEM** (or `S-1-5-18`), **Highest**, **Hidden = True**, trigger daily ~03:00.

## Uninstall

```powershell
schtasks /Delete /TN "Chocolatey Auto Update" /F
Remove-Item -Recurse -Force C:\ProgramData\ChocolateyAutoUpdate
```

## Exit codes

| Code | Meaning |
| --- | --- |
| (choco's code) | Passed through from `choco upgrade` |
| 60 | `choco.exe` not found |
| 61 | Failed to start choco |
| 62 | Unexpected script error |

## Notes

- Every `choco upgrade` uses `--ignore-dependencies`, so upgrades proceed even when dependency constraints fail. The script does not repair broken constraints or retry without that flag.
- Chocolatey has no CLI flag for web request timeout (`--execution-timeout` is the command execution timeout). For each run the updater sets `webRequestTimeoutSeconds` to `600` and restores the previous value afterward so `choco --version`, `choco outdated`, and `choco upgrade` all use a 10-minute web timeout.
- Packages that require interactive reboot prompts are still non-interactive (`-y`); pending reboots may leave some upgrades for a later run.
- The task allows start when a run was missed (`StartWhenAvailable`) and ignores overlapping instances.
- Do not put Chocolatey API keys or private feed credentials in these scripts; configure those via Chocolatey's own config under ProgramData if needed.
