# Returns the last boot time (used to detect that a restart really happened). ASCII only.
$ErrorActionPreference = 'Stop'
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$r = [ordered]@{ ComputerName = $env:COMPUTERNAME; BootTime = $os.LastBootUpTime.ToString('s'); Now = (Get-Date).ToString('s') }
Write-Output '###JSON_START###'
$r | ConvertTo-Json -Compress
Write-Output '###JSON_END###'
exit 0
