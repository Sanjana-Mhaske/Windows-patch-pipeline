# =====================================================================
# 02-install-patches.ps1 - runs ON the target server through AWS SSM.
# Installs ONLY updates whose KB is in $Config.ApprovedKBs (and not in BlockedKBs).
# Uses the built-in Windows Update Agent COM API (no extra modules needed).
# $Config: ApprovedKBs, BlockedKBs, DryRun, RemoteLogDir.  ASCII only.
# =====================================================================
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$logDir = [string]$Config.RemoteLogDir
if (-not $logDir) { $logDir = 'C:\PatchLogs' }
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$logFile = Join-Path $logDir ('patch-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-RLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 's'), $Message
    Add-Content -Path $logFile -Value $line
    Write-Host $line
}

function ConvertTo-Kb {
    param([string]$Value)
    return ('KB' + (($Value -replace '(?i)^KB', '').Trim()))
}

$approved = @()
foreach ($k in $Config.ApprovedKBs) { if ($k) { $approved += (ConvertTo-Kb $k) } }
$blocked = @()
foreach ($k in $Config.BlockedKBs) { if ($k) { $blocked += (ConvertTo-Kb $k) } }
$dryRun = [bool]$Config.DryRun

$result = [ordered]@{
    Stage                   = 'Patch'
    ComputerName            = $env:COMPUTERNAME
    DryRun                  = $dryRun
    Status                  = 'Unknown'
    Error                   = $null
    StartedAt               = (Get-Date).ToString('s')
    EndedAt                 = $null
    RemoteLogFile           = $logFile
    RebootRequired          = $false
    InstalledCount          = 0
    FailedCount             = 0
    Updates                 = @()
    ApprovedAlreadyInstalled = @()
    ApprovedNotApplicable   = @()
}

try {
    Write-RLog ("Approved KBs: " + ($approved -join ', '))
    Write-RLog ("Blocked KBs : " + ($blocked -join ', '))

    $installedKBs = @()
    foreach ($h in (Get-HotFix)) { $installedKBs += [string]$h.HotFixID }

    $session  = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    Write-RLog 'Searching Windows Update...'
    $sr = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    Write-RLog ("Windows Update offers {0} update(s)" -f $sr.Updates.Count)

    $toInstall    = New-Object -ComObject Microsoft.Update.UpdateColl
    $rows         = @()
    $approvedRows = @()
    $offeredKBs   = @()

    foreach ($u in $sr.Updates) {
        $kbs = @()
        foreach ($k in $u.KBArticleIDs) { $kbs += ('KB' + $k) }
        $offeredKBs += $kbs
        $isBlocked = $false
        $isApproved = $false
        foreach ($k in $kbs) {
            if ($blocked -contains $k) { $isBlocked = $true }
            if ($approved -contains $k) { $isApproved = $true }
        }
        if ($isBlocked) { $approval = 'Blocked' }
        elseif ($isApproved) { $approval = 'Approved' }
        else { $approval = 'NotApproved' }

        $title = [string]$u.Title
        if ($title.Length -gt 110) { $title = $title.Substring(0, 110) }
        $row = [ordered]@{
            KB = ($kbs -join ','); Title = $title; Approval = $approval
            Result = 'NotAttempted'; ResultCode = $null; HResult = $null; RebootRequired = $false
        }
        if ($approval -eq 'Approved') {
            if (-not $u.EulaAccepted) { $u.AcceptEula() }
            [void]$toInstall.Add($u)
            $approvedRows += , $row
        }
        $rows += , $row
    }

    foreach ($k in $approved) {
        if ($offeredKBs -notcontains $k) {
            if ($installedKBs -contains $k) { $result['ApprovedAlreadyInstalled'] += $k }
            elseif ($blocked -notcontains $k) { $result['ApprovedNotApplicable'] += $k }
        }
    }

    if ($approvedRows.Count -eq 0) {
        $result['Status'] = 'NoUpdateNeeded'
        Write-RLog 'No approved update is pending on this server.'
    }
    elseif ($dryRun) {
        foreach ($r in $approvedRows) { $r['Result'] = 'WouldInstall' }
        $result['Status'] = 'DryRun'
        Write-RLog ("DRY RUN: {0} approved update(s) would be installed." -f $approvedRows.Count)
    }
    else {
        Write-RLog ("Downloading {0} approved update(s)..." -f $approvedRows.Count)
        $dl = $session.CreateUpdateDownloader()
        $dl.Updates = $toInstall
        $dres = $dl.Download()
        Write-RLog ("Download result code: {0}" -f $dres.ResultCode)

        Write-RLog 'Installing...'
        $inst = $session.CreateUpdateInstaller()
        $inst.Updates = $toInstall
        $inst.AllowSourcePrompts = $false
        $ires = $inst.Install()

        for ($i = 0; $i -lt $approvedRows.Count; $i++) {
            $ur = $ires.GetUpdateResult($i)
            $code = [int]$ur.ResultCode
            $approvedRows[$i]['ResultCode'] = $code
            $approvedRows[$i]['HResult'] = ('0x{0:X8}' -f [int]$ur.HResult)
            $approvedRows[$i]['RebootRequired'] = [bool]$ur.RebootRequired
            switch ($code) {
                2 { $approvedRows[$i]['Result'] = 'Installed' }
                3 { $approvedRows[$i]['Result'] = 'InstalledWithErrors' }
                4 { $approvedRows[$i]['Result'] = 'Failed' }
                5 { $approvedRows[$i]['Result'] = 'Aborted' }
                default { $approvedRows[$i]['Result'] = 'Unknown' }
            }
            Write-RLog ("{0} -> {1} ({2})" -f $approvedRows[$i]['KB'], $approvedRows[$i]['Result'], $approvedRows[$i]['HResult'])
        }

        $ok = 0
        $bad = 0
        foreach ($r in $approvedRows) {
            if ($r['Result'] -in @('Installed', 'InstalledWithErrors')) { $ok++ } else { $bad++ }
        }
        $result['InstalledCount'] = $ok
        $result['FailedCount'] = $bad
        $sysInfo = New-Object -ComObject Microsoft.Update.SystemInfo
        $result['RebootRequired'] = ([bool]$ires.RebootRequired -or [bool]$sysInfo.RebootRequired)

        if ($bad -eq 0) { $result['Status'] = 'Installed' }
        elseif ($ok -gt 0) { $result['Status'] = 'PartiallyFailed' }
        else { $result['Status'] = 'Failed' }
        Write-RLog ("Finished: installed={0} failed={1} rebootRequired={2}" -f $ok, $bad, $result['RebootRequired'])
    }
    $result['Updates'] = @($rows)
}
catch {
    $result['Status'] = 'Failed'
    $result['Error'] = $_.Exception.Message
    Write-RLog ('ERROR: ' + $_.Exception.Message)
}

$result['EndedAt'] = (Get-Date).ToString('s')
Write-Output '###JSON_START###'
$result | ConvertTo-Json -Depth 8 -Compress
Write-Output '###JSON_END###'
exit 0
