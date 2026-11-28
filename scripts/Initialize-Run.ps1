# Stage 1: validate tools, AWS identity, config files and create one state file per server.
[CmdletBinding()]
param(
    [string]$ServerNames = 'ALL',
    [switch]$DryRun,
    [switch]$AllowReboot
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/PatchLib.psm1') -Force

try {
    # Fresh working folders for every run
    foreach ($d in 'state', 'reports', 'logs') {
        $p = Get-ProjectPath $d
        if (Test-Path $p) { Get-ChildItem -LiteralPath $p -Force | Where-Object { $_.Name -ne '.gitkeep' } | Remove-Item -Recurse -Force }
        else { New-Item -ItemType Directory -Path $p -Force | Out-Null }
    }

    Write-Log '=== Windows patch pipeline: initialisation ==='
    $settings = Get-PatchSettings
    $transport = Get-Transport
    Write-Log "Transport: $transport"
    $id = [pscustomobject]@{ Account = 'n/a'; Arn = 'n/a' }
    if ($transport -eq 'winrm') {
        $null = Get-WinRMCredential
        Write-Log "WinRM credentials found (user $($env:WIN_USER))"
    }
    else {
        $ver = Invoke-Aws @('--version') -NoRegion
        Write-Log ('AWS CLI: ' + (($ver.Output + ' ' + $ver.Error).Trim()))
        $idRes = Invoke-Aws @('sts', 'get-caller-identity', '--output', 'json')
        $id = $idRes.Output | ConvertFrom-Json
        Write-Log "AWS account $($id.Account), identity $($id.Arn), region $($settings.region)"
        if ($id.Arn -match ':root$') {
            Write-Log 'Running with ROOT credentials. Protect the keys, enable MFA, and delete the access key when the project ends.' -Level WARN
        }
    }

    $approval = Get-ApprovedPatchConfig
    if ($approval.IsValid) {
        Write-Log ("Approval {0} by {1}, valid until {2}: {3} KB(s) approved, {4} blocked" -f $approval.ApprovalId, $approval.ApprovedBy, $approval.ValidUntil, $approval.ApprovedKBs.Count, $approval.BlockedKBs.Count)
    }
    elseif ($DryRun) {
        Write-Log ('Approval file problems (ignored in dry run): ' + ($approval.Problems -join '; ')) -Level WARN
    }
    else {
        throw ('Approval file is not valid: ' + ($approval.Problems -join '; '))
    }

    $inv = @(Get-ServerInventory)
    if ($inv.Count -eq 0) { throw 'config/servers.json contains no servers' }

    $wanted = $null
    if ($ServerNames -and $ServerNames.Trim().ToUpper() -ne 'ALL') {
        $wanted = @($ServerNames -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        foreach ($w in $wanted) {
            if (-not ($inv | Where-Object { $_.name -eq $w })) { throw "Server '$w' is not in config/servers.json" }
        }
    }

    foreach ($srv in $inv) {
        if ($wanted -and ($wanted -notcontains $srv.name)) { continue }
        $enabled = $true
        if ($null -ne $srv.enabled) { $enabled = [bool]$srv.enabled }
        $target = [string]$srv.instanceId
        if ($transport -eq 'winrm') { $target = [string]$srv.host }
        $state = [pscustomobject]@{
            Server      = [string]$srv.name
            InstanceId  = $target
            AwsInstanceId = [string]$srv.instanceId
            Environment = [string]$srv.environment
            Group       = [string]$srv.group
            Enabled     = $enabled
            FinalStatus = 'PENDING'
            Reason      = $null
            StartedAt   = (Get-Date).ToString('s')
            EndedAt     = $null
            PreCheck    = $null
            Patch       = $null
            Restart     = $null
            PostCheck   = $null
            Comparison  = $null
        }
        Save-ServerState $state
        if (-not $enabled) { Set-ServerFinal $state 'SKIPPED' 'Disabled in config/servers.json (enabled=false)' }
        else { Write-Log "Target registered ($target)" -Server $srv.name }
    }

    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    if ($env:BUILD_NUMBER) { $runId = "build-$($env:BUILD_NUMBER)" }
    Save-RunInfo ([pscustomobject]@{
            RunId       = $runId
            StartedAt   = (Get-Date).ToString('s')
            JobName     = $env:JOB_NAME
            BuildUrl    = $env:BUILD_URL
            DryRun      = [bool]$DryRun
            AllowReboot = [bool]$AllowReboot
            Region      = $settings.region
            Transport   = $transport
            AccountId   = $id.Account
            CallerArn   = $id.Arn
            Approval    = $approval
        })
    Write-Log "Initialisation complete (run $runId, DryRun=$([bool]$DryRun), AllowReboot=$([bool]$AllowReboot))" -Level OK
    exit 0
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    exit 1
}
