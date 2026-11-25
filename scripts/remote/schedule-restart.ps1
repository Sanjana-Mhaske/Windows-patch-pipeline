# Schedules a controlled restart. $Config: DelaySeconds, Reason. ASCII only.
# The restart is delayed so the SSM command can finish and report success first.
$ErrorActionPreference = 'Continue'
$delay = [int]$Config.DelaySeconds
$msg = [string]$Config.Reason
& shutdown.exe /r /t $delay /c $msg
$code = $LASTEXITCODE
$r = [ordered]@{ ComputerName = $env:COMPUTERNAME; ExitCode = $code; DelaySeconds = $delay; ScheduledAt = (Get-Date).ToString('s') }
Write-Output '###JSON_START###'
$r | ConvertTo-Json -Compress
Write-Output '###JSON_END###'
exit 0
