# Install Crescendo v2 Worker as a Windows Scheduled Task (runs at logon with auto-restart)
param(
  [string]$BinaryPath = "$env:LOCALAPPDATA\crescendo\crescendo-worker.exe",
  [string]$ConfigPath = "$env:USERPROFILE\.config\crescendo\worker.yml"
)

$ErrorActionPreference = "Stop"
if (!(Test-Path $BinaryPath)) { throw "Worker binary not found at $BinaryPath" }
if (!(Test-Path $ConfigPath)) { throw "Worker config not found at $ConfigPath (copy bundle from Linux Master first)" }

$action = New-ScheduledTaskAction -Execute $BinaryPath -Argument "run `"$ConfigPath`""
$trigger = New-ScheduledTaskTrigger -AtLogOn
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName "CrescendoWorker" -Action $action -Trigger $trigger -Settings $settings -Force
Start-ScheduledTask -TaskName "CrescendoWorker"
Write-Host "Crescendo v2 Windows Worker installed and started."
