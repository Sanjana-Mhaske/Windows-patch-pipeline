# Stage 5: restart servers that need it (only if -AllowReboot) and wait until they are back.
[CmdletBinding()]
param([switch]$AllowReboot)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

try {
    $states = @(Get-AllServerStates | Where-Object { $_.FinalStatus -eq 'PENDING' })
    Write-Log "=== Restart management: $($states.Count) server(s) ==="

    foreach ($s in $states) {
        $name = $s.Server
        $needed = [bool]$s.Patch.RebootRequired

        if (-not $needed) {
            Set-StateProp $s 'Restart' ([pscustomobject]@{ Required = $false; Performed = $false; Success = $true; Note = 'No restart required' })
            Save-ServerState $s
            Write-Log 'No restart required' -Server $name
            continue
        }
        if (-not $AllowReboot) {
            Set-StateProp $s 'Restart' ([pscustomobject]@{ Required = $true; Performed = $false; Success = $false; Note = 'Restart required but ALLOW_REBOOT is false' })
            Save-ServerState $s
            Write-Log 'Restart is required but ALLOW_REBOOT=false - server NOT restarted' -Level WARN -Server $name
            continue
        }

        Write-Log 'Restart required - performing controlled restart' -Server $name
        $rr = Restart-ManagedServer -InstanceId $s.InstanceId -ServerName $name
        Set-StateProp $s 'Restart' ([pscustomobject]@{
                Required = $true; Performed = $rr.Performed; Success = $rr.Success
                BootTimeBefore = $rr.BootTimeBefore; BootTimeAfter = $rr.BootTimeAfter
                DurationSeconds = $rr.DurationSeconds; Note = $rr.Error
            })
        Save-ServerState $s
        if (-not $rr.Success) { Set-ServerFinal $s 'FAILED' "Restart failed: $($rr.Error)" }
    }
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
