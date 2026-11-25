# Stage 6: verify connectivity, services, installed approved KBs; compare pre/post update lists.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

try {
    $settings = Get-PatchSettings
    $states = @(Get-AllServerStates | Where-Object { $_.FinalStatus -eq 'PENDING' })
    Write-Log "=== Post-check: $($states.Count) server(s) ==="

    foreach ($s in $states) {
        $name = $s.Server

        $ping = Test-SsmOnline -InstanceId $s.InstanceId
        if (-not $ping.Online) {
            Set-ServerFinal $s 'FAILED' "Post-patch connectivity check failed (PingStatus=$($ping.PingStatus))"
            continue
        }

        $expected = @()
        foreach ($u in $s.Patch.Updates) {
            if ($u.Approval -eq 'Approved' -and $u.Result -in @('Installed', 'InstalledWithErrors')) {
                foreach ($k in ([string]$u.KB -split ',')) { if ($k.Trim()) { $expected += $k.Trim() } }
            }
        }
        $cfg = @{
            ExpectedKBs             = @($expected)
            IgnorePendingFileRename = [bool]$settings.precheck.ignorePendingFileRename
            MustBeRunning           = @($settings.precheck.mustBeRunning)
            MustNotBeDisabled       = @($settings.precheck.mustNotBeDisabled)
        }

        $r = $null
        $err = $null
        try {
            $r = Invoke-SsmScript -InstanceId $s.InstanceId -ScriptFile '03-postcheck.ps1' -Config $cfg `
                -TimeoutSeconds ([int]$settings.ssm.postcheckTimeoutSeconds) -Server $name -Stage 'postcheck'
        }
        catch { $err = $_.Exception.Message }
        if (-not $r -or -not $r.Success -or -not $r.Json -or $r.Json.Error) {
            if ($r -and $r.Json -and $r.Json.Error) { $why = $r.Json.Error }
            elseif ($r) { $why = "SSM status $($r.Status) $($r.StdErr)" }
            else { $why = $err }
            Set-ServerFinal $s 'FAILED' "Post-check script failed: $why"
            continue
        }
        $post = $r.Json

        $failures = @()
        $failedInstall = @()
        foreach ($u in $s.Patch.Updates) {
            if ($u.Approval -eq 'Approved' -and $u.Result -in @('Failed', 'Aborted', 'Unknown')) { $failedInstall += $u.KB }
        }
        if ($failedInstall.Count -gt 0) { $failures += ('Installation failed for: ' + ($failedInstall -join ', ')) }

        $missing = @($post.Verification | Where-Object { -not $_.Installed } | ForEach-Object { $_.KB })
        if ($missing.Count -gt 0) { $failures += ('Not found after patching: ' + ($missing -join ', ')) }

        $badSvc = @($post.Services | Where-Object { -not $_.Ok } | ForEach-Object { $_.Name })
        if (-not $post.WindowsUpdateService.Ok) { $badSvc += 'wuauserv' }
        if ($badSvc.Count -gt 0) { $failures += ('Service check failed: ' + ($badSvc -join ', ')) }

        Set-StateProp $post 'Passed' ($failures.Count -eq 0)
        Set-StateProp $post 'Failures' @($failures)
        Set-StateProp $post 'SsmOnline' $true
        Set-StateProp $s 'PostCheck' $post

        # Pre vs post comparison
        $preKb = @($s.PreCheck.InstalledUpdates | ForEach-Object { $_.KB })
        $postKb = @($post.InstalledUpdates | ForEach-Object { $_.KB })
        $new = @($postKb | Where-Object { $preKb -notcontains $_ })
        $gone = @($preKb | Where-Object { $postKb -notcontains $_ })
        Set-StateProp $s 'Comparison' ([pscustomobject]@{
                PreCount = $preKb.Count; PostCount = $postKb.Count
                NewlyInstalled = $new; Removed = $gone
                OSBefore = $s.PreCheck.OS.FullBuild; OSAfter = $post.OS.FullBuild
            })
        Save-ServerState $s

        if ($failures.Count -gt 0) {
            Set-ServerFinal $s 'FAILED' ($failures -join '; ')
        }
        else {
            $reason = "Installed and verified: $($expected -join ', ')"
            if ($s.Restart.Required -and -not $s.Restart.Performed) { $reason += ' (restart still required)' }
            elseif ($post.PendingReboot.Pending) { $reason += ' (reboot pending)' }
            Set-ServerFinal $s 'SUCCESS' $reason
        }
    }
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
