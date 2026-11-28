# Manual test from the Jenkins machine (PowerShell):
#   .\scripts\Test-WinRMSetup.ps1 -HostName 13.x.x.x
# Asks for the Administrator password if WIN_USER / WIN_PASS are not set.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$HostName)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force
try {
    if ((Get-Transport) -ne 'winrm') { throw 'config/settings.json must contain "transport": "winrm"' }
    if (-not $env:WIN_USER -or -not $env:WIN_PASS) {
        $c = Get-Credential -Message 'Windows Administrator on the EC2 server'
        $env:WIN_USER = $c.UserName
        $env:WIN_PASS = $c.GetNetworkCredential().Password
    }
    Write-Log "Step 1/3: TCP port 5986 on $HostName"
    $t = Test-NetConnection -ComputerName $HostName -Port 5986 -WarningAction SilentlyContinue
    if (-not $t.TcpTestSucceeded) { throw 'Port 5986 is not reachable. Check security group (your public IP /32), Windows firewall and that the instance is running.' }
    Write-Log 'Step 2/3: WinRM login' 
    $ping = Test-SsmOnline -InstanceId $HostName
    if (-not $ping.Online) { throw $ping.PingStatus }
    Write-Log "Connected: $($ping.Platform)" -Level OK
    Write-Log 'Step 3/3: remote job (scheduled task as SYSTEM)'
    $r = Invoke-SsmScript -InstanceId $HostName -ScriptFile '00-hello.ps1' -TimeoutSeconds 120 -Stage 'hello'
    if ($r.Success -and $r.Json) { Write-Log "Remote host: $($r.Json.ComputerName) | $($r.Json.OS) | PowerShell $($r.Json.PSVersion)" -Level OK }
    else { throw "Remote job failed: $($r.Status) $($r.StdOut)" }
    Write-Log 'ALL CHECKS PASSED' -Level OK
    exit 0
}
catch { Write-Log $_.Exception.Message -Level ERROR; exit 1 }
