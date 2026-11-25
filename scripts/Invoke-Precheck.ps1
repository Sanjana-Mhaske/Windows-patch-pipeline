# Stage 2: connectivity, disk, pending reboot, Windows Update service, OS + installed updates.
[CmdletBinding()]
param([switch]$AllowReboot)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

try {
    $settings = Get-PatchSettings
    $states = @(Get-AllServerStates | Where-Object { $_.FinalStatus -eq 'PENDING' })
    Write-Log "=== Pre-check: $($states.Count) server(s) ==="

    foreach ($s in $states) {
        $name = $s.Server
        Write-Log 'Starting pre-checks' -Server $name

        # 1. Connectivity (SSM agent must be Online)
        $ping = Test-SsmOnline -InstanceId $s.InstanceId
        if (-not $ping.Online) {
            $msg = "SSM connectivity failed (PingStatus=$($ping.PingStatus))"
            Set-StateProp $s 'PreCheck' ([pscustomobject]@{ SsmOnline = $false; SsmPingStatus = $ping.PingStatus; Passed = $false; Failures = @($msg) })
            Set-ServerFinal $s 'FAILED' $msg
            continue
        }
        Write-Log "SSM online ($($ping.Platform), agent $($ping.AgentVersion))" -Server $name

        $cfg = @{
            DriveLetter             = [string]$settings.precheck.driveLetter
            MinFreeDiskGB           = [double]$settings.precheck.minFreeDiskGB
            IgnorePendingFileRename = [bool]$settings.precheck.ignorePendingFileRename
            MustBeRunning           = @($settings.precheck.mustBeRunning)
            MustNotBeDisabled       = @($settings.precheck.mustNotBeDisabled)
        }

        $pre = $null
        $stop = $false
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $r = $null
            $err = $null
            try {
                $r = Invoke-SsmScript -InstanceId $s.InstanceId -ScriptFile '01-precheck.ps1' -Config $cfg `
                    -TimeoutSeconds ([int]$settings.ssm.precheckTimeoutSeconds) -Server $name -Stage 'precheck'
            }
            catch { $err = $_.Exception.Message }

            if (-not $r -or -not $r.Success -or -not $r.Json -or $r.Json.Error) {
                if ($r -and $r.Json -and $r.Json.Error) { $why = $r.Json.Error }
                elseif ($r) { $why = "SSM status $($r.Status) $($r.StdErr)" }
                else { $why = $err }
                $msg = "Pre-check script failed: $why"
                Set-StateProp $s 'PreCheck' ([pscustomobject]@{ SsmOnline = $true; Passed = $false; Failures = @($msg) })
                Set-ServerFinal $s 'FAILED' $msg
                $stop = $true
                break
            }
            $pre = $r.Json
            if ($pre.Passed) { break }

            $onlyReboot = ($pre.PendingReboot.Pending -and @($pre.Failures).Count -eq 1)
            if ($onlyReboot -and $AllowReboot -and [bool]$settings.precheck.rebootIfPending -and $attempt -eq 1) {
                Write-Log 'Pending reboot found; restarting before patching (rebootIfPending=true)' -Level WARN -Server $name
                $rr = Restart-ManagedServer -InstanceId $s.InstanceId -ServerName $name -Reason 'Pre-patch restart by Jenkins patch pipeline'
                if (-not $rr.Success) {
                    Set-StateProp $s 'PreCheck' $pre
                    Set-ServerFinal $s 'FAILED' "Pre-patch restart failed: $($rr.Error)"
                    $stop = $true
                    break
                }
            }
            else { break }
        }
        if ($stop) { continue }

        Set-StateProp $pre 'SsmOnline' $true
        Set-StateProp $pre 'SsmPingStatus' $ping.PingStatus
        Set-StateProp $s 'PreCheck' $pre
        Save-ServerState $s

        Write-Log ("OS: {0} build {1}; disk free {2} GB; installed updates: {3}; available updates: {4}" -f $pre.OS.Caption, $pre.OS.FullBuild, $pre.Disk.FreeGB, @($pre.InstalledUpdates).Count, @($pre.AvailableUpdates).Count) -Server $name
        if ($pre.Passed) { Write-Log 'Pre-check PASSED' -Level OK -Server $name }
        else { Set-ServerFinal $s 'SKIPPED' ('Pre-check failed: ' + (@($pre.Failures) -join '; ')) }
    }
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
