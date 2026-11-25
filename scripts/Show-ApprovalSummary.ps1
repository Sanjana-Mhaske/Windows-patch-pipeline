# Stage 3 helper: show exactly what WILL and WILL NOT be installed, write state/_gate.txt (count).
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

function Get-KbList {
    param($Text)
    return @(([string]$Text -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

try {
    $approval = Get-ApprovedPatchConfig
    Write-Log "=== Approval summary (approval $($approval.ApprovalId), approved by $($approval.ApprovedBy), valid until $($approval.ValidUntil)) ==="
    Write-Log ('Approved KBs: ' + ($approval.ApprovedKBs -join ', '))
    Write-Log ('Blocked KBs : ' + ($approval.BlockedKBs -join ', '))

    $total = 0
    foreach ($s in @(Get-AllServerStates | Where-Object { $_.FinalStatus -eq 'PENDING' })) {
        $will = @()
        $ignored = @()
        foreach ($u in $s.PreCheck.AvailableUpdates) {
            $kbs = Get-KbList $u.KB
            $isBlocked = (@($kbs | Where-Object { $approval.BlockedKBs -contains $_ }).Count -gt 0)
            $isApproved = (@($kbs | Where-Object { $approval.ApprovedKBs -contains $_ }).Count -gt 0)
            if ($isApproved -and -not $isBlocked) { $will += $u } else { $ignored += $u }
        }
        $total += $will.Count
        Write-Log ("{0} update(s) WILL be installed, {1} offered update(s) are NOT approved and will be ignored" -f $will.Count, $ignored.Count) -Server $s.Server
        foreach ($u in $will) { Write-Log ("  INSTALL  {0}  {1}" -f $u.KB, $u.Title) -Server $s.Server }
        foreach ($u in $ignored) { Write-Log ("  IGNORED  {0}  {1}" -f $u.KB, $u.Title) -Server $s.Server }
    }
    Set-Content -LiteralPath (Get-ProjectPath 'state/_gate.txt') -Value $total -Encoding Ascii
    Write-Log "Total approved updates to install across all servers: $total"
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
