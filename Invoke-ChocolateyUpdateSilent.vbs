' Silent launcher for Update-ChocolateyPackages.ps1
' Avoids a visible PowerShell / console window (wscript, WindowStyle 0).
' Optional args after the script path are forwarded to PowerShell (e.g. -DryRun).

Option Explicit

Dim sh, fso, scriptDir, ps1, ps, args, i, extra
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = scriptDir & "\Update-ChocolateyPackages.ps1"

If Not fso.FileExists(ps1) Then
  ' Prefer ProgramData copy when the VBS lives next to a missing script (misdeploy).
  ps1 = "C:\ProgramData\ChocolateyAutoUpdate\scripts\Update-ChocolateyPackages.ps1"
End If

If Not fso.FileExists(ps1) Then
  WScript.Quit 60
End If

extra = ""
If WScript.Arguments.Count > 0 Then
  For i = 0 To WScript.Arguments.Count - 1
    extra = extra & " " & WScript.Arguments(i)
  Next
End If

ps = sh.ExpandEnvironmentStrings("%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe")
args = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """" & extra

' 0 = hidden window; True = wait for completion so Task Scheduler sees the exit code.
WScript.Quit sh.Run("""" & ps & """ " & args, 0, True)
