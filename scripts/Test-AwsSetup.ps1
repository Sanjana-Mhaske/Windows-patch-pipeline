# Run this MANUALLY from a PowerShell window before using Jenkins:
#   .\scripts\Test-AwsSetup.ps1 -InstanceId i-0123456789abcdef0
# It checks: AWS CLI, credentials, SSM registration of the instance, and runs a harmless remote command.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$InstanceId)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

try {
    Write-Log 'Step 1/4: AWS CLI'
    $v = Invoke-Aws @('--version') -NoRegion
    Write-Log (($v.Output + ' ' + $v.Error).Trim())

    Write-Log 'Step 2/4: credentials (aws sts get-caller-identity)'
    $id = (Invoke-Aws @('sts', 'get-caller-identity', '--output', 'json')).Output | ConvertFrom-Json
    Write-Log "Account $($id.Account) / $($id.Arn)" -Level OK

    Write-Log 'Step 3/4: is the instance registered in Systems Manager and Online?'
    $ping = Test-SsmOnline -InstanceId $InstanceId
    Write-Log "PingStatus=$($ping.PingStatus) Platform=$($ping.Platform) Agent=$($ping.AgentVersion)"
    if (-not $ping.Online) {
        Write-Log 'Instance is NOT Online in SSM. Check: IAM instance profile / Default Host Management Configuration, outbound HTTPS (443), instance running, region in config/settings.json.' -Level ERROR
        exit 1
    }

    Write-Log 'Step 4/4: running a test command through SSM'
    $r = Invoke-SsmScript -InstanceId $InstanceId -ScriptFile '00-hello.ps1' -TimeoutSeconds 120 -Stage 'hello'
    if ($r.Success -and $r.Json) { Write-Log "Remote host: $($r.Json.ComputerName) | $($r.Json.OS) | PowerShell $($r.Json.PSVersion)" -Level OK }
    else { Write-Log "Remote command failed: $($r.Status) $($r.StdErr)" -Level ERROR; exit 1 }

    Write-Log 'ALL CHECKS PASSED - you can run the Jenkins pipeline.' -Level OK
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
