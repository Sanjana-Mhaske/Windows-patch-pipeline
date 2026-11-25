# =====================================================================
# 01-precheck.ps1 - runs ON the target server through AWS SSM.
# $Config is injected by Jenkins above this line. ASCII only.
# Output: one JSON document between ###JSON_START### and ###JSON_END###.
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

$failures = New-Object System.Collections.ArrayList
$result = [ordered]@{
    Stage        = 'PreCheck'
    ComputerName = $env:COMPUTERNAME
    Timestamp    = (Get-Date).ToString('s')
    Passed       = $false
    Error        = $null
}

try {
    # ---- 1. OS information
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

    # ---- 2. Disk space
    $drive = '{0}:' -f $Config.DriveLetter
    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $drive)
    if (-not $disk) { throw "Drive $drive not found" }
    $freeGB = [math]::Round($disk.FreeSpace / 1GB, 2)
    $needGB = [double]$Config.MinFreeDiskGB
    $diskOk = ($freeGB -ge $needGB)
    $result['Disk'] = [ordered]@{ Drive = $drive; FreeGB = $freeGB; SizeGB = [math]::Round($disk.Size / 1GB, 2); RequiredGB = $needGB; Passed = $diskOk }
    if (-not $diskOk) { [void]$failures.Add(("Low disk space on {0}: {1} GB free, {2} GB required" -f $drive, $freeGB, $needGB)) }

    # ---- 3. Pending reboot
    $pr = Get-PendingReboot
    $result['PendingReboot'] = $pr
    if ($pr.Pending) { [void]$failures.Add(('Pending reboot detected (' + ($pr.Sources -join ', ') + ')')) }

    # ---- 4. Windows Update service (try to start it if stopped but not disabled)
    $wuSvc = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
    if ($wuSvc -and $wuSvc.Status -ne 'Running' -and $wuSvc.StartType -ne 'Disabled') {
        try { Start-Service -Name wuauserv } catch { }
    }
    $wu = Test-ServiceRule -Name 'wuauserv' -Rule 'MustNotBeDisabled'
    $result['WindowsUpdateService'] = $wu
    if (-not $wu.Ok) { [void]$failures.Add(("Windows Update service is not usable (state {0}, start mode {1})" -f $wu.State, $wu.StartMode)) }

    # ---- 5. Essential services
    $svcResults = @()
    foreach ($n in $Config.MustBeRunning) { $svcResults += (Test-ServiceRule -Name $n -Rule 'MustBeRunning') }
    foreach ($n in $Config.MustNotBeDisabled) { $svcResults += (Test-ServiceRule -Name $n -Rule 'MustNotBeDisabled') }
    $result['Services'] = @($svcResults)
    foreach ($x in $svcResults) {
        if (-not $x.Ok) { [void]$failures.Add(("Service {0} failed rule {1} (state {2}, start mode {3})" -f $x.Name, $x.Rule, $x.State, $x.StartMode)) }
    }

    # ---- 6. Installed updates (inventory used later for pre/post comparison)
    $hot = @()
    foreach ($h in (Get-HotFix)) {
        $on = $null
        if ($h.InstalledOn) { $on = ([datetime]$h.InstalledOn).ToString('yyyy-MM-dd') }
        $hot += [ordered]@{ KB = [string]$h.HotFixID; InstalledOn = $on; Description = [string]$h.Description }
    }
    $result['InstalledUpdates'] = @($hot)

    # ---- 7. Updates currently offered by Windows Update (approved or not)
    $avail = @()
    try {
        $session  = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $sr = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
        foreach ($u in $sr.Updates) {
            $kbs = @()
            foreach ($k in $u.KBArticleIDs) { $kbs += ('KB' + $k) }
            $cats = @()
            foreach ($c in $u.Categories) { $cats += $c.Name }
            $title = [string]$u.Title
            if ($title.Length -gt 110) { $title = $title.Substring(0, 110) }
            $avail += [ordered]@{
                KB         = ($kbs -join ',')
                Title      = $title
                Categories = ($cats -join ', ')
                Severity   = [string]$u.MsrcSeverity
                SizeMB     = [math]::Round($u.MaxDownloadSize / 1MB, 1)
            }
        }
    }
    catch {
        [void]$failures.Add('Windows Update search failed: ' + $_.Exception.Message)
    }
    $result['AvailableUpdates'] = @($avail)
}
catch {
    $result['Error'] = $_.Exception.Message
}

$result['Failures'] = @($failures)
$result['Passed'] = (($failures.Count -eq 0) -and (-not $result['Error']))

Write-Output '###JSON_START###'
$result | ConvertTo-Json -Depth 8 -Compress
Write-Output '###JSON_END###'
exit 0
