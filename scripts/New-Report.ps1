# Stage 7: compliance + reports (JSON, CSV, HTML). Exit code 2 = at least one server FAILED.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

function E {
    param($Value)
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-Compliance {
    param($S)
    switch ($S.FinalStatus) {
        'SUCCESS' { return 'Compliant' }
        'NO_UPDATE_NEEDED' { return 'Compliant' }
        'DRY_RUN' { return 'NonCompliant' }
        'FAILED' { if ($S.Patch) { return 'NonCompliant' } else { return 'Unknown' } }
        default { return 'Unknown' }
    }
}

try {
    $run = Get-RunInfo
    $states = @(Get-AllServerStates)
    if ($states.Count -eq 0) { throw 'No server state files found' }
    foreach ($s in $states) {
        if ($s.FinalStatus -eq 'PENDING') { Set-ServerFinal $s 'FAILED' 'Pipeline ended before this server completed all stages' }
    }
    Write-Log '=== Compliance and reporting ==='

    # ---------- summary rows
    $summary = @(foreach ($s in $states) {
            $approvedRows = @($s.Patch.Updates | Where-Object { $_.Approval -eq 'Approved' })
            $notApproved = @($s.Patch.Updates | Where-Object { $_.Approval -ne 'Approved' })
            if (-not $s.Patch -and $s.PreCheck.AvailableUpdates) { $notApproved = @($s.PreCheck.AvailableUpdates) }
            if (-not $s.Restart) { $restart = 'N/A' }
            elseif (-not $s.Restart.Required) { $restart = 'NotRequired' }
            elseif (-not $s.Restart.Performed) { $restart = 'RequiredNotPerformed' }
            elseif ($s.Restart.Success) { $restart = 'Performed' }
            else { $restart = 'Failed' }
            if (-not $s.PostCheck) { $post = 'NotRun' } elseif ($s.PostCheck.Passed) { $post = 'Passed' } else { $post = 'Failed' }
            if ($s.PreCheck) { if ($s.PreCheck.Passed) { $pre = 'Passed' } else { $pre = 'Failed' } } else { $pre = 'NotRun' }
            $osAfter = $s.PostCheck.OS.FullBuild
            if (-not $osAfter) { $osAfter = $s.PreCheck.OS.FullBuild }
            $verified = @($s.PostCheck.Verification | Where-Object { $_.Installed } | ForEach-Object { $_.KB })

            [pscustomobject][ordered]@{
                RunId                = $run.RunId
                Server               = $s.Server
                InstanceId           = $s.InstanceId
                Environment          = $s.Environment
                FinalStatus          = $s.FinalStatus
                Reason               = $s.Reason
                Compliance           = (Get-Compliance $s)
                PreCheck             = $pre
                DiskFreeGB           = $s.PreCheck.Disk.FreeGB
                OSBefore             = $s.PreCheck.OS.FullBuild
                OSAfter              = $osAfter
                ApprovedApplicable   = $approvedRows.Count
                Installed            = @($approvedRows | Where-Object { $_.Result -in @('Installed', 'InstalledWithErrors') }).Count
                Failed               = @($approvedRows | Where-Object { $_.Result -in @('Failed', 'Aborted', 'Unknown') }).Count
                WouldInstall         = @($approvedRows | Where-Object { $_.Result -eq 'WouldInstall' }).Count
                NotApprovedAvailable = $notApproved.Count
                RestartStatus        = $restart
                RestartSeconds       = $s.Restart.DurationSeconds
                PostCheck            = $post
                VerifiedKBs          = ($verified -join ' ')
                StartedAt            = $s.StartedAt
                EndedAt              = $s.EndedAt
            }
        })

    # ---------- detail rows (one row per patch per server)
    $details = @(foreach ($s in $states) {
            $verMap = @{}
            foreach ($v in $s.PostCheck.Verification) { $verMap[[string]$v.KB] = [bool]$v.Installed }
            if ($s.Patch) {
                foreach ($u in $s.Patch.Updates) {
                    if ($u.Approval -eq 'Approved') { $action = $u.Result }
                    elseif ($u.Approval -eq 'Blocked') { $action = 'Blocked (not installed)' }
                    else { $action = 'NotApproved (not installed)' }
                    $ver = ''
                    if ($u.Approval -eq 'Approved' -and $verMap.Count -gt 0) {
                        $kbs = @(([string]$u.KB -split ',') | Where-Object { $_ })
                        $bad = @($kbs | Where-Object { -not $verMap[$_] })
                        if ($kbs.Count -gt 0 -and $bad.Count -eq 0) { $ver = 'Yes' } else { $ver = 'No' }
                    }
                    [pscustomobject][ordered]@{ Server = $s.Server; KB = $u.KB; Title = $u.Title; Approval = $u.Approval; Action = $action; HResult = $u.HResult; VerifiedAfterPatch = $ver }
                }
                foreach ($k in $s.Patch.ApprovedAlreadyInstalled) {
                    [pscustomobject][ordered]@{ Server = $s.Server; KB = $k; Title = ''; Approval = 'Approved'; Action = 'AlreadyInstalled'; HResult = ''; VerifiedAfterPatch = '' }
                }
                foreach ($k in $s.Patch.ApprovedNotApplicable) {
                    [pscustomobject][ordered]@{ Server = $s.Server; KB = $k; Title = ''; Approval = 'Approved'; Action = 'NotApplicable (not offered by Windows Update)'; HResult = ''; VerifiedAfterPatch = '' }
                }
            }
            else {
                foreach ($u in $s.PreCheck.AvailableUpdates) {
                    [pscustomobject][ordered]@{ Server = $s.Server; KB = $u.KB; Title = $u.Title; Approval = ''; Action = 'NotProcessed'; HResult = ''; VerifiedAfterPatch = '' }
                }
            }
        })

    # ---------- totals
    $count = { param($st) @($summary | Where-Object { $_.FinalStatus -eq $st }).Count }
    $compliant = @($summary | Where-Object { $_.Compliance -eq 'Compliant' }).Count
    $nonCompliant = @($summary | Where-Object { $_.Compliance -eq 'NonCompliant' }).Count
    $pct = $null
    if (($compliant + $nonCompliant) -gt 0) { $pct = [math]::Round(100 * $compliant / ($compliant + $nonCompliant), 1) }
    $totals = [ordered]@{
        Total = $summary.Count
        Success = (& $count 'SUCCESS')
        Failed = (& $count 'FAILED')
        Skipped = (& $count 'SKIPPED')
        NoUpdateNeeded = (& $count 'NO_UPDATE_NEEDED')
        DryRun = (& $count 'DRY_RUN')
        Compliant = $compliant
        NonCompliant = $nonCompliant
        CompliancePercent = $pct
    }

    # ---------- write CSV + JSON
    $repDir = Get-ProjectPath 'reports'
    if (-not (Test-Path $repDir)) { New-Item -ItemType Directory -Path $repDir -Force | Out-Null }
    $summary | Export-Csv -LiteralPath (Join-Path $repDir 'patch-summary.csv') -NoTypeInformation -Encoding UTF8
    if ($details.Count -gt 0) { $details | Export-Csv -LiteralPath (Join-Path $repDir 'patch-details.csv') -NoTypeInformation -Encoding UTF8 }
    else { Set-Content -LiteralPath (Join-Path $repDir 'patch-details.csv') -Value 'Server,KB,Title,Approval,Action,HResult,VerifiedAfterPatch' -Encoding UTF8 }
    $report = [ordered]@{ Run = $run; Totals = $totals; Summary = $summary; Details = $details; Servers = $states }
    $report | ConvertTo-Json -Depth 14 | Set-Content -LiteralPath (Join-Path $repDir 'patch-report.json') -Encoding UTF8

    # ---------- HTML
    $css = @'
body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#1b1f23;background:#fafbfc}
h1{margin-bottom:4px}.meta{color:#586069;margin-bottom:14px}
.cards{display:flex;gap:12px;flex-wrap:wrap;margin:16px 0}
.card{border-radius:8px;padding:10px 18px;min-width:110px;color:#fff;background:#57606a}
.card .n{font-size:28px;font-weight:700}
table{border-collapse:collapse;width:100%;background:#fff;margin:8px 0 18px}
th,td{border:1px solid #d0d7de;padding:6px 10px;text-align:left;font-size:13px;vertical-align:top}
th{background:#f0f3f6}
.b{display:inline-block;padding:2px 8px;border-radius:10px;color:#fff;font-size:12px;font-weight:600}
.SUCCESS{background:#1a7f37}.FAILED{background:#cf222e}.SKIPPED{background:#bf8700}.NO_UPDATE_NEEDED{background:#0969da}.DRY_RUN{background:#6e7781}
details{background:#fff;border:1px solid #d0d7de;border-radius:6px;padding:8px 12px;margin:10px 0}
summary{cursor:pointer;font-weight:600}
'@
    $sb = New-Object System.Text.StringBuilder
    function L { param([string]$t) [void]$sb.AppendLine($t) }
    function Badge { param($t) return ("<span class='b {0}'>{1}</span>" -f (E $t), (E $t)) }

    L '<!DOCTYPE html><html><head><meta charset="utf-8"><title>Windows Patch Report</title><style>'
    L $css
    L '</style></head><body>'
    L "<h1>Windows Patch Compliance Report</h1>"
    L ("<div class='meta'>Run {0} | job {1} | started {2} | region {3} | DryRun={4} | AllowReboot={5}<br>Approval {6} by {7} (valid until {8})</div>" -f (E $run.RunId), (E $run.JobName), (E $run.StartedAt), (E $run.Region), (E $run.DryRun), (E $run.AllowReboot), (E $run.Approval.ApprovalId), (E $run.Approval.ApprovedBy), (E $run.Approval.ValidUntil))
    L "<div class='cards'>"
    L ("<div class='card'><div class='n'>{0}</div>Servers</div>" -f $totals.Total)
    L ("<div class='card SUCCESS'><div class='n'>{0}</div>Successful</div>" -f $totals.Success)
    L ("<div class='card FAILED'><div class='n'>{0}</div>Failed</div>" -f $totals.Failed)
    L ("<div class='card SKIPPED'><div class='n'>{0}</div>Skipped</div>" -f $totals.Skipped)
    L ("<div class='card NO_UPDATE_NEEDED'><div class='n'>{0}</div>No update needed</div>" -f $totals.NoUpdateNeeded)
    L ("<div class='card DRY_RUN'><div class='n'>{0}</div>Dry run</div>" -f $totals.DryRun)
    L ("<div class='card'><div class='n'>{0}</div>Compliance %</div>" -f (E $totals.CompliancePercent))
    L '</div>'

    L '<h2>Server summary</h2><table><tr><th>Server</th><th>Instance</th><th>Status</th><th>Reason</th><th>Pre-check</th><th>Approved / Installed / Failed</th><th>Restart</th><th>Post-check</th><th>OS build (before &rarr; after)</th><th>Compliance</th></tr>'
    foreach ($r in $summary) {
        L ("<tr><td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td>{5} / {6} / {7}</td><td>{8}</td><td>{9}</td><td>{10} &rarr; {11}</td><td>{12}</td></tr>" -f (E $r.Server), (E $r.InstanceId), (Badge $r.FinalStatus), (E $r.Reason), (E $r.PreCheck), $r.ApprovedApplicable, $r.Installed, $r.Failed, (E $r.RestartStatus), (E $r.PostCheck), (E $r.OSBefore), (E $r.OSAfter), (E $r.Compliance))
    }
    L '</table><h2>Server details</h2>'

    foreach ($s in $states) {
        L ("<details><summary>{0} - {1}</summary>" -f (E $s.Server), (Badge $s.FinalStatus))
        L ("<p>{0}</p>" -f (E $s.Reason))
        if ($s.PreCheck.OS) {
            L ("<p><b>Pre-check:</b> {0} build {1}; disk {2} GB free of {3} GB; pending reboot: {4}; Windows Update service: {5}/{6}; installed updates: {7}</p>" -f (E $s.PreCheck.OS.Caption), (E $s.PreCheck.OS.FullBuild), (E $s.PreCheck.Disk.FreeGB), (E $s.PreCheck.Disk.SizeGB), (E $s.PreCheck.PendingReboot.Pending), (E $s.PreCheck.WindowsUpdateService.State), (E $s.PreCheck.WindowsUpdateService.StartMode), @($s.PreCheck.InstalledUpdates).Count)
        }
        elseif ($s.PreCheck.Failures) { L ("<p><b>Pre-check failures:</b> {0}</p>" -f (E (@($s.PreCheck.Failures) -join '; '))) }
        $mine = @($details | Where-Object { $_.Server -eq $s.Server })
        if ($mine.Count -gt 0) {
            L '<table><tr><th>KB</th><th>Title</th><th>Approval</th><th>Action</th><th>HResult</th><th>Verified</th></tr>'
            foreach ($d in $mine) { L ("<tr><td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td>{5}</td></tr>" -f (E $d.KB), (E $d.Title), (E $d.Approval), (E $d.Action), (E $d.HResult), (E $d.VerifiedAfterPatch)) }
            L '</table>'
        }
        if ($s.Restart) { L ("<p><b>Restart:</b> required={0}, performed={1}, success={2}, took {3}s {4}</p>" -f (E $s.Restart.Required), (E $s.Restart.Performed), (E $s.Restart.Success), (E $s.Restart.DurationSeconds), (E $s.Restart.Note)) }
        if ($s.PostCheck) {
            L ("<p><b>Post-check:</b> passed={0}; failures: {1}</p>" -f (E $s.PostCheck.Passed), (E (@($s.PostCheck.Failures) -join '; ')))
            L ("<p><b>Pre/post comparison:</b> {0} &rarr; {1} installed updates; newly installed: {2}; removed: {3}</p>" -f $s.Comparison.PreCount, $s.Comparison.PostCount, (E (@($s.Comparison.NewlyInstalled) -join ', ')), (E (@($s.Comparison.Removed) -join ', ')))
        }
        L '</details>'
    }
    L '</body></html>'
    Set-Content -LiteralPath (Join-Path $repDir 'patch-report.html') -Value $sb.ToString() -Encoding UTF8

    Write-Log ("Totals: success={0} failed={1} skipped={2} no-update-needed={3} dry-run={4}; compliance={5}%" -f $totals.Success, $totals.Failed, $totals.Skipped, $totals.NoUpdateNeeded, $totals.DryRun, $totals.CompliancePercent) -Level OK
    Write-Log "Reports written to $repDir (patch-report.html / .json, patch-summary.csv, patch-details.csv)" -Level OK
    if ($totals.Failed -gt 0) { exit 2 }
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
