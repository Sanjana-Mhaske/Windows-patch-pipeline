# Smoke test used by Test-AwsSetup.ps1. ASCII only.
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$r = [ordered]@{ ComputerName = $env:COMPUTERNAME; OS = $os.Caption; PSVersion = $PSVersionTable.PSVersion.ToString(); Time = (Get-Date).ToString('s') }
Write-Output '###JSON_START###'
$r | ConvertTo-Json -Compress
Write-Output '###JSON_END###'
exit 0
