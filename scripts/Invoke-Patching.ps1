# Stage 4: install ONLY approved patches (or just report them in dry-run mode).
[CmdletBinding()]
param([switch]$DryRun)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

try {
    $settings = Get-PatchSettings
    $approval = Get-ApprovedPatchConfig
    if (-not $DryRun -and -not $approval.IsValid) { throw ('Approval file is not valid: ' + ($approval.Problems -join '; ')) }

    $states = @(Get-AllServerStates | Where-Object { $_.FinalStatus -eq 'PENDING' })
    Write-Log "=== Patch stage (DryRun=$([bool]$DryRun)): $($states.Count) server(s) ==="

    foreach ($s in $states) {
        $name = $s.Server
        $cfg = @{
            ApprovedKBs  = @($approval.ApprovedKBs)
            BlockedKBs   = @($approval.BlockedKBs)
            DryRun       = [bool]$DryRun
            RemoteLogDir = [string]$settings.logging.remoteLogDir
        }
        Write-Log 'Running patch script on server' -Server $name
        $r = $null
        $err = $null
        try {
            $r = Invoke-SsmScript -InstanceId $s.InstanceId -ScriptFile '02-install-patches.ps1' -Config $cfg `
                -TimeoutSeconds ([int]$settings.ssm.patchTimeoutSeconds) -Server $name -Stage 'patch'
        }
        catch { $err = $_.Exception.Message }

        if (-not $r -or -not $r.Success -or -not $r.Json) {
            if ($r) { $why = "SSM status $($r.Status) $($r.StdErr)" } else { $why = $err }
            Set-StateProp $s 'Patch' ([pscustomobject]@{ Status = 'Failed'; Error = $why; Updates = @(); RebootRequired = $false })
            Set-ServerFinal $s 'FAILED' "Patch command failed: $why"
            continue
        }

        $p = $r.Json
        Set-StateProp $s 'Patch' $p
        Save-ServerState $s
        $approvedRows = @($p.Updates | Where-Object { $_.Approval -eq 'Approved' })
        $kbText = (@($approvedRows | ForEach-Object { $_.KB }) -join ', ')

        switch ($p.Status) {
            'NoUpdateNeeded' {
                Set-ServerFinal $s 'NO_UPDATE_NEEDED' ("No approved update is pending (already installed: {0}; not applicable: {1})" -f @($p.ApprovedAlreadyInstalled).Count, @($p.ApprovedNotApplicable).Count)
            }
            'DryRun' {
                Set-ServerFinal $s 'DRY_RUN' ("{0} approved update(s) would be installed: {1}" -f $approvedRows.Count, $kbText)
            }
            'Installed' {
                Write-Log "Installed $($p.InstalledCount) update(s): $kbText (reboot required: $($p.RebootRequired))" -Level OK -Server $name
            }
            'PartiallyFailed' {
                Write-Log "Some updates failed - continuing to restart/verification. Installed=$($p.InstalledCount) Failed=$($p.FailedCount)" -Level WARN -Server $name
            }
            default {
                $failedKbs = (@($approvedRows | Where-Object { $_.Result -ne 'Installed' } | ForEach-Object { $_.KB }) -join ', ')
                $why = $p.Error
                if (-not $why) { $why = "Installation failed for: $failedKbs" }
                Set-ServerFinal $s 'FAILED' $why
            }
        }
    }
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
