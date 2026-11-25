# =====================================================================
# 03-postcheck.ps1 - runs ON the target server through AWS SSM.
# $Config: ExpectedKBs, MustBeRunning, MustNotBeDisabled, IgnorePendingFileRename.  ASCII only.
# =====================================================================
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Get-PendingReboot {
    $src = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $src += 'CBS' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $src += 'WindowsUpdate' }
    if (-not [bool]$Config.IgnorePendingFileRename) {
        $p = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
        if ($p -and $p.PendingFileRenameOperations) { $src += 'PendingFileRename' }
    }
    return [ordered]@{ Pending = ($src.Count -gt 0); Sources = @($src) }
}

function Test-ServiceRule {
    param([string]$Name, [string]$Rule)
    $svc = Get-CimInstance -ClassName Win32_Service -Filter ("Name='{0}'" -f $Name)
    if (-not $svc) { return [ordered]@{ Name = $Name; Rule = $Rule; State = 'NotFound'; StartMode = $null; Ok = $false } }
    if ($Rule -eq 'MustBeRunning') { $ok = ($svc.State -eq 'Running') } else { $ok = ($svc.StartMode -ne 'Disabled') }
    return [ordered]@{ Name = $Name; Rule = $Rule; State = $svc.State; StartMode = $svc.StartMode; Ok = [bool]$ok }
}

$result = [ordered]@{
    Stage        = 'PostCheck'
    ComputerName = $env:COMPUTERNAME
    Timestamp    = (Get-Date).ToString('s')
    Error        = $null
}

try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $result['OS'] = [ordered]@{
        Caption   = $os.Caption
        Version   = $os.Version
        Build     = $os.BuildNumber
        UBR       = $cv.UBR
        FullBuild = ('{0}.{1}' -f $os.Version, $cv.UBR)
        LastBoot  = $os.LastBootUpTime.ToString('s')
    }
    $result['PendingReboot'] = Get-PendingReboot

    # Windows Update + essential services
    $wuSvc = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
    if ($wuSvc -and $wuSvc.Status -ne 'Running' -and $wuSvc.StartType -ne 'Disabled') {
        try { Start-Service -Name wuauserv } catch { }
    }
    $result['WindowsUpdateService'] = Test-ServiceRule -Name 'wuauserv' -Rule 'MustNotBeDisabled'
    $svc = @()
    foreach ($n in $Config.MustBeRunning) { $svc += (Test-ServiceRule -Name $n -Rule 'MustBeRunning') }
    foreach ($n in $Config.MustNotBeDisabled) { $svc += (Test-ServiceRule -Name $n -Rule 'MustNotBeDisabled') }
    $result['Services'] = @($svc)

    # Installed updates (same method as pre-check so the lists can be compared)
    $hot = @()
    $set = @{}
    foreach ($h in (Get-HotFix)) {
        $id = [string]$h.HotFixID
        if (-not $id) { continue }
        $set[$id.ToUpper()] = 'Get-HotFix'
        $on = $null
        if ($h.InstalledOn) { $on = ([datetime]$h.InstalledOn).ToString('yyyy-MM-dd') }
        $hot += [ordered]@{ KB = $id; InstalledOn = $on; Description = [string]$h.Description }
    }
    $result['InstalledUpdates'] = @($hot)

    # Windows Update history (successful entries) as a second source for verification
    try {
        $session  = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $count = $searcher.GetTotalHistoryCount()
        if ($count -gt 0) {
            $hist = $searcher.QueryHistory(0, [math]::Min($count, 200))
            foreach ($e in $hist) {
                if ($e.ResultCode -eq 2 -and ([string]$e.Title) -match '(KB\d{6,8})') {
                    $kb = $Matches[1].ToUpper()
                    if (-not $set.ContainsKey($kb)) { $set[$kb] = 'WU-History' }
                }
            }
        }
    }
    catch { }

    $ver = @()
    foreach ($k in $Config.ExpectedKBs) {
        if (-not $k) { continue }
        $kb = ([string]$k).ToUpper()
        $ver += [ordered]@{ KB = $kb; Installed = $set.ContainsKey($kb); Source = $set[$kb] }
    }
    $result['Verification'] = @($ver)
}
catch {
    $result['Error'] = $_.Exception.Message
}

Write-Output '###JSON_START###'
$result | ConvertTo-Json -Depth 8 -Compress
Write-Output '###JSON_END###'
exit 0
