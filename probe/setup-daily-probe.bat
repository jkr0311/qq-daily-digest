@echo off
setlocal
set "PROBE_DIR=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$a=New-ScheduledTaskAction -Execute 'cmd.exe' -Argument ('/c \"'+$env:PROBE_DIR+'run-probe-en.bat\"') -WorkingDirectory $env:PROBE_DIR; $t=New-ScheduledTaskTrigger -Daily -At 06:20; $s=New-ScheduledTaskSettingsSet -StartWhenAvailable -WakeToRun -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1); Register-ScheduledTask -TaskName 'QQDailyProbe' -Action $a -Trigger $t -Settings $s -Force | Out-Null; Write-Host 'QQDailyProbe re-registered: daily 06:20, catch-up on, wake on'"
echo.
echo Done. Press any key to close.
pause >nul
