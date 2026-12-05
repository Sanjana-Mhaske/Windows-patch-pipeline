# =====================================================================
# PatchLib.psm1 - shared helpers for the Windows patch pipeline
# Runs on the Jenkins machine. Compatible with Windows PowerShell 5.1 and PowerShell 7.
# Keep this file ASCII only (PowerShell 5.1 reads BOM-less files as ANSI).
# =====================================================================

$script:ProjectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:Settings    = $null
$env:AWS_PAGER      = ''

function Get-ProjectPath {
    param([Parameter(Mandatory)][string]$Relative)
    Join-Path $script:ProjectRoot $Relative
}

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO',
        [string]$Server
    )
    $prefix = ''
    if ($Server) { $prefix = "[$Server] " }
    $line = '{0} [{1}] {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $prefix, $Message
    Write-Host $line
    try {
        $logDir = Get-ProjectPath 'logs'
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        Add-Content -LiteralPath (Join-Path $logDir 'pipeline.log') -Value $line
        if ($Server) {
            $serverDir = Join-Path $logDir $Server
            if (-not (Test-Path $serverDir)) { New-Item -ItemType Directory -Path $serverDir -Force | Out-Null }
            Add-Content -LiteralPath (Join-Path $serverDir 'server.log') -Value $line
        }
    }
    catch { }
}

function Get-PatchSettings {
    if (-not $script:Settings) {
        $path = Get-ProjectPath 'config/settings.json'
        if (-not (Test-Path $path)) { throw "Missing settings file: $path" }
        $script:Settings = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    }
    return $script:Settings
}

# ---------------------------------------------------------------------
# AWS CLI wrapper (stdout and stderr kept apart, exit code checked)
# ---------------------------------------------------------------------
function Invoke-Aws {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFailure,
        [switch]$NoRegion
    )
    $allArgs = @($Arguments)
    if (-not $NoRegion) {
        $region = (Get-PatchSettings).region
        if (-not $region) { throw 'region is not set in config/settings.json' }
        $allArgs += @('--region', $region)
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw  = & aws @allArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previous }

    $stdout = @()
    $stderr = @()
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Management.Automation.ErrorRecord]) { $stderr += $item.ToString() }
        else { $stdout += [string]$item }
    }
    $result = [pscustomobject]@{
        ExitCode = $code
        Output   = ($stdout -join "`n")
        Error    = ($stderr -join "`n")
    }
    if ($code -ne 0 -and -not $AllowFailure) {
        throw ("aws {0} failed (exit {1}): {2}" -f ($allArgs -join ' '), $code, ($result.Error + ' ' + $result.Output).Trim())
    }
    return $result
}

# ---------------------------------------------------------------------
# Patch approval
# ---------------------------------------------------------------------
function ConvertTo-KbId {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    return ('KB' + (($Value.Trim() -replace '(?i)^KB', '').Trim()))
}

function Get-ApprovedPatchConfig {
    $path = Get-ProjectPath 'config/approved-patches.json'
    if (-not (Test-Path $path)) { throw "Missing approval file: $path" }
    $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $problems = New-Object System.Collections.ArrayList

    $approved = @()
    foreach ($k in $cfg.approvedKBs) {
        $id = ConvertTo-KbId $k
        if (-not $id) { continue }
        if ($id -match '^KB\d{6,8}$') { $approved += $id }
        else { [void]$problems.Add("Invalid KB id '$k' in approvedKBs") }
    }
    $blocked = @()
    foreach ($k in $cfg.blockedKBs) {
        $id = ConvertTo-KbId $k
        if (-not $id) { continue }
        if ($id -match '^KB\d{6,8}$') { $blocked += $id }
        else { [void]$problems.Add("Invalid KB id '$k' in blockedKBs") }
    }
    $approved = @($approved | Select-Object -Unique)
    $blocked  = @($blocked | Select-Object -Unique)

    if ($approved.Count -eq 0) { [void]$problems.Add('approvedKBs is empty - nothing is approved for installation') }

    if ($cfg.validUntil) {
        try {
            $until = [datetime]$cfg.validUntil
            if ((Get-Date).Date -gt $until.Date) { [void]$problems.Add("Approval expired on $($until.ToString('yyyy-MM-dd'))") }
        }
        catch { [void]$problems.Add("validUntil '$($cfg.validUntil)' is not a valid date (use yyyy-MM-dd)") }
    }
    else { [void]$problems.Add('validUntil is missing') }

    return [pscustomobject]@{
        ApprovalId  = [string]$cfg.approvalId
        ApprovedBy  = [string]$cfg.approvedBy
        ApprovedOn  = [string]$cfg.approvedOn
        ValidUntil  = [string]$cfg.validUntil
        ApprovedKBs = $approved
        BlockedKBs  = $blocked
        Problems    = @($problems)
        IsValid     = ($problems.Count -eq 0)
    }
}

# ---------------------------------------------------------------------
# Server inventory
# ---------------------------------------------------------------------
function Get-ServerInventory {
    $path = Get-ProjectPath 'config/servers.json'
    if (-not (Test-Path $path)) { throw "Missing inventory file: $path" }
    $inv = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $seen = @{}
    $list = @()
    foreach ($s in $inv.servers) {
        if (-not $s.name) { throw 'A server entry in servers.json has no name' }
        if ($s.name -notmatch '^[A-Za-z0-9_.-]+$') { throw "Invalid server name '$($s.name)' (use letters, digits, - _ . only)" }
        if ((Get-Transport) -eq 'winrm') {
            if (-not $s.host) { throw "Server '$($s.name)' needs a 'host' (public IP or DNS name) in servers.json for WinRM" }
        }
        elseif ($s.instanceId -notmatch '^i-[0-9a-f]{8,17}$') { throw "Server '$($s.name)' has an invalid instanceId '$($s.instanceId)' - replace it with the real EC2 instance id" }
        if ($seen.ContainsKey($s.name)) { throw "Duplicate server name '$($s.name)' in servers.json" }
        $seen[$s.name] = $true
        $list += $s
    }
    return $list
}

# ---------------------------------------------------------------------
# Per-server state (one JSON file per server in /state)
# ---------------------------------------------------------------------
function Save-ServerState {
    param([Parameter(Mandatory)]$State)
    $dir = Get-ProjectPath 'state'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $State | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $dir ("{0}.json" -f $State.Server)) -Encoding UTF8
}

function Get-AllServerStates {
    $dir = Get-ProjectPath 'state'
    if (-not (Test-Path $dir)) { return @() }
    $files = Get-ChildItem -LiteralPath $dir -Filter '*.json' | Where-Object { $_.Name -notlike '_*' } | Sort-Object Name
    foreach ($f in $files) { Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json }
}

function Set-StateProp {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Name, $Value)
    $State | Add-Member -MemberType NoteProperty -Name $Name -Value $Value -Force
}

function Set-ServerFinal {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Status, [string]$Reason)
    Set-StateProp $State 'FinalStatus' $Status
    Set-StateProp $State 'Reason' $Reason
    Set-StateProp $State 'EndedAt' ((Get-Date).ToString('s'))
    Save-ServerState $State
    $level = 'OK'
    if ($Status -eq 'FAILED') { $level = 'ERROR' }
    elseif ($Status -eq 'SKIPPED') { $level = 'WARN' }
    Write-Log -Message "Final status: $Status - $Reason" -Level $level -Server $State.Server
}

function Save-RunInfo {
    param([Parameter(Mandatory)]$Info)
    $Info | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Get-ProjectPath 'state/_run.json') -Encoding UTF8
}

function Get-RunInfo {
    $p = Get-ProjectPath 'state/_run.json'
    if (-not (Test-Path $p)) { throw 'state/_run.json not found - run Initialize-Run.ps1 first' }
    Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
}

# ---------------------------------------------------------------------
# AWS Systems Manager helpers
# ---------------------------------------------------------------------
function Test-SsmOnlineSsm {
    param([Parameter(Mandatory)][string]$InstanceId)
    $r = Invoke-Aws @('ssm', 'describe-instance-information', '--filters', "Key=InstanceIds,Values=$InstanceId", '--output', 'json') -AllowFailure
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Online = $false; PingStatus = ('AwsError: ' + $r.Error); Platform = $null; AgentVersion = $null }
    }
    $info = $r.Output | ConvertFrom-Json
    $item = $info.InstanceInformationList | Select-Object -First 1
    if (-not $item) {
        return [pscustomobject]@{ Online = $false; PingStatus = 'NotRegistered'; Platform = $null; AgentVersion = $null }
    }
    return [pscustomobject]@{
        Online       = ($item.PingStatus -eq 'Online')
        PingStatus   = [string]$item.PingStatus
        Platform     = ('{0} {1}' -f $item.PlatformName, $item.PlatformVersion)
        AgentVersion = [string]$item.AgentVersion
    }
}


function Invoke-SsmScriptSsm {
    <#
      Sends a remote PowerShell script through AWS SSM.
      Injects Config JSON and returns the remote execution result.
    #>
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$ScriptFile,
        [object]$Config = @{},
        [int]$TimeoutSeconds = 600,
        [string]$Server,
        [string]$Stage = 'stage'
    )

    $settings = Get-PatchSettings
    $scriptPath = Get-ProjectPath "scripts/remote/$ScriptFile"

    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        throw "Remote script not found: $scriptPath"
    }

    # Read the actual remote script
    $remoteScript = [System.IO.File]::ReadAllText($scriptPath)

    Write-Log -Message "Remote script loaded: $ScriptFile; Length=$($remoteScript.Length)" -Server $Server

    if ([string]::IsNullOrWhiteSpace($remoteScript)) {
        throw "Remote script is empty: $scriptPath"
    }

    # Convert configuration to JSON
    $cfgJson = ConvertTo-Json -InputObject $Config -Depth 8 -Compress

    # Inject Config at the beginning of the remote script
    $configBlock = '$Config = @''' +
        [Environment]::NewLine +
        $cfgJson +
        [Environment]::NewLine +
        "'@ | ConvertFrom-Json"

    $fullScript = $configBlock +
        [Environment]::NewLine +
        $remoteScript

    # AWS SSM commands must contain strings
    [string[]]$commands = @($fullScript)

    $params = [ordered]@{
        commands = $commands
        executionTimeout = @([string]$TimeoutSeconds)
    }

    # Validate the serialized payload
    $payloadJson = ConvertTo-Json -InputObject $params -Depth 10
    $payloadCheck = $payloadJson | ConvertFrom-Json

    if (-not $payloadCheck.commands -or
        $payloadCheck.commands[0] -isnot [string]) {
        throw "Invalid SSM payload: commands must be strings."
    }

    Write-Log -Message "SSM payload validated. Command count: $($commands.Count)" -Server $Server

    $tmp = Join-Path ([IO.Path]::GetTempPath()) (
        "ssm-{0}.json" -f [guid]::NewGuid().ToString('N')
    )

    try {
        Set-Content -LiteralPath $tmp -Value $payloadJson -Encoding Ascii

        # Use the same Windows file URI format as the successful SSM test
        $fileArg = "file://$tmp"

        $send = Invoke-Aws @(
            'ssm', 'send-command',
            '--instance-ids', $InstanceId,
            '--document-name', 'AWS-RunPowerShellScript',
            '--comment', "Jenkins-patch-$Stage",
            '--parameters', $fileArg,
            '--timeout-seconds', '90',
            '--query', 'Command.CommandId',
            '--output', 'text'
        )

        $cmdId = $send.Output.Trim()

        if ([string]::IsNullOrWhiteSpace($cmdId)) {
            throw "SSM did not return a CommandId."
        }

        Write-Log -Message "SSM command $cmdId sent (stage: $Stage)" -Server $Server

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds + 180)
        $poll = [int]$settings.ssm.pollIntervalSeconds
        $inv = $null
        $status = 'Pending'

        Start-Sleep -Seconds 3

        while ($true) {
            $g = Invoke-Aws @(
                'ssm', 'get-command-invocation',
                '--command-id', $cmdId,
                '--instance-id', $InstanceId,
                '--output', 'json'
            ) -AllowFailure

            if ($g.ExitCode -eq 0 -and $g.Output) {
                $inv = $g.Output | ConvertFrom-Json
                $status = [string]$inv.Status
            }

            if ($status -notin @('Pending', 'InProgress', 'Delayed', 'Cancelling')) {
                break
            }

            if ((Get-Date) -gt $deadline) {
                $status = 'PollTimeout'
                break
            }

            Start-Sleep -Seconds $poll
        }

        $stdout = ''
        $stderr = ''

        if ($inv) {
            $stdout = [string]$inv.StandardOutputContent
            $stderr = [string]$inv.StandardErrorContent
        }

        $json = $null

        if ($stdout -match '(?s)###JSON_START###\s*(.*?)\s*###JSON_END###') {
            try {
                $json = $Matches[1] | ConvertFrom-Json
            }
            catch {
                Write-Log -Message "Could not parse JSON returned by $ScriptFile : $($_.Exception.Message)" -Level WARN -Server $Server
            }
        }

        if ($Server) {
            $logDir = Get-ProjectPath "logs/$Server"

            if (-not (Test-Path $logDir)) {
                New-Item -ItemType Directory -Path $logDir -Force | Out-Null
            }

            $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

            $body = "CommandId: $cmdId`r`nStatus: $status`r`n----- STDOUT -----`r`n$stdout`r`n----- STDERR -----`r`n$stderr`r`n"

            Set-Content -LiteralPath (Join-Path $logDir "$Stage-$stamp.txt") -Value $body -Encoding UTF8
        }

        return [pscustomobject]@{
            CommandId = $cmdId
            Status    = $status
            Success   = ($status -eq 'Success')
            StdOut    = $stdout
            StdErr    = $stderr
            Json      = $json
        }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}


# ---------------------------------------------------------------------
# Transport selection: "ssm" (AWS Systems Manager) or "winrm" (PowerShell remoting over HTTPS)
# The stage scripts always call Test-SsmOnline / Invoke-SsmScript; these dispatch to the
# selected transport. In WinRM mode the value kept in state.InstanceId is the HOST address.
# ---------------------------------------------------------------------
function Get-Transport {
    $t = (Get-PatchSettings).transport
    if ([string]::IsNullOrWhiteSpace($t)) { return 'ssm' }
    return ([string]$t).Trim().ToLower()
}

function Get-WinRMCredential {
    if (-not $env:WIN_USER -or -not $env:WIN_PASS) {
        throw 'WIN_USER / WIN_PASS environment variables are not set (Jenkins credential id: windows-admin)'
    }
    $sec = ConvertTo-SecureString $env:WIN_PASS -AsPlainText -Force
    return (New-Object System.Management.Automation.PSCredential($env:WIN_USER, $sec))
}

function Get-WinRMParams {
    param([Parameter(Mandatory)][string]$HostName)
    $w = (Get-PatchSettings).winrm
    $port = 5986
    $ssl = $true
    $auth = 'Negotiate'
    if ($w) {
        if ($w.port) { $port = [int]$w.port }
        if ($null -ne $w.useSsl) { $ssl = [bool]$w.useSsl }
        if ($w.authentication) { $auth = [string]$w.authentication }
    }
    $opt = New-PSSessionOption -SkipCACheck -SkipCNCheck -SkipRevocationCheck -OpenTimeout 60000 -OperationTimeout 180000
    $p = @{
        ComputerName   = $HostName
        Credential     = (Get-WinRMCredential)
        Port           = $port
        Authentication = $auth
        SessionOption  = $opt
        ErrorAction    = 'Stop'
    }
    if ($ssl) { $p['UseSSL'] = $true }
    return $p
}

function Test-WinRMOnline {
    param([Parameter(Mandatory)][string]$HostName)
    try {
        $p = Get-WinRMParams -HostName $HostName
        $r = Invoke-Command @p -ScriptBlock { (Get-CimInstance -ClassName Win32_OperatingSystem).Caption + ' / ' + $env:COMPUTERNAME }
        return [pscustomobject]@{ Online = $true; PingStatus = 'Online'; Platform = [string]$r; AgentVersion = 'WinRM' }
    }
    catch {
        return [pscustomobject]@{ Online = $false; PingStatus = ('WinRMError: ' + $_.Exception.Message); Platform = $null; AgentVersion = $null }
    }
}

function Invoke-WinRMScript {
    <#
      Runs scripts/remote/<ScriptFile> on the server over WinRM. The script is executed by a temporary
      scheduled task running as SYSTEM (the Windows Update install API refuses to run in a remote session).
      Output is collected from a file, so long installs do not depend on one long-lived connection.
    #>
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$ScriptFile,
        [object]$Config = @{},
        [int]$TimeoutSeconds = 600,
        [string]$Server,
        [string]$Stage = 'stage'
    )
    $settings   = Get-PatchSettings
    $scriptPath = Get-ProjectPath "scripts/remote/$ScriptFile"
    if (-not (Test-Path $scriptPath)) { throw "Remote script not found: $scriptPath" }

    $cfgJson    = ConvertTo-Json -InputObject $Config -Depth 8 -Compress
    $body       = (@(Get-Content -LiteralPath $scriptPath)) -join "`r`n"
    $scriptText = "`$Config = @'`r`n" + $cfgJson + "`r`n'@ | ConvertFrom-Json`r`n" + $body

    $p  = Get-WinRMParams -HostName $InstanceId
    $id = [guid]::NewGuid().ToString('N').Substring(0, 12)

    $submit = {
        param($Id, $ScriptText, $TimeoutSec)
        $dir = 'C:\PatchLogs\jobs'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $job    = Join-Path $dir "$Id.ps1"
        $runner = Join-Path $dir "$Id.run.ps1"
        $out    = Join-Path $dir "$Id.out.txt"
        $done   = Join-Path $dir "$Id.done"
        Set-Content -LiteralPath $job -Value $ScriptText -Encoding Ascii
        $r = "& '$job' *> '$out'`r`nSet-Content -LiteralPath '$done' -Value 'done'"
        Set-Content -LiteralPath $runner -Value $r -Encoding Ascii
        $a  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$runner`""
        $pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $st = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSec) -StartWhenAvailable
        Register-ScheduledTask -TaskName "Patch-$Id" -Action $a -Principal $pr -Settings $st -Force | Out-Null
        Start-ScheduledTask -TaskName "Patch-$Id"
    }
    Invoke-Command @p -ScriptBlock $submit -ArgumentList $id, $scriptText, ($TimeoutSeconds + 60) | Out-Null
    Write-Log -Message "Remote job $id started over WinRM (stage: $Stage)" -Server $Server

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds + 180)
    $pollSec  = [int]$settings.ssm.pollIntervalSeconds
    $status   = 'InProgress'
    $failedPolls = 0
    Start-Sleep -Seconds 3
    while ($true) {
        try {
            $isDone = Invoke-Command @p -ScriptBlock { param($Id) Test-Path ("C:\PatchLogs\jobs\{0}.done" -f $Id) } -ArgumentList $id
            $failedPolls = 0
            if ($isDone) { $status = 'Success'; break }
        }
        catch {
            $failedPolls++
            if ($failedPolls -ge 30) { $status = 'ConnectionLost'; break }
        }
        if ((Get-Date) -gt $deadline) { $status = 'PollTimeout'; break }
        Start-Sleep -Seconds $pollSec
    }

    $stdout = ''
    try {
        $fetched = Invoke-Command @p -ScriptBlock {
            param($Id)
            $out = "C:\PatchLogs\jobs\$Id.out.txt"
            $text = ''
            if (Test-Path $out) { $text = Get-Content -LiteralPath $out -Raw }
            Unregister-ScheduledTask -TaskName "Patch-$Id" -Confirm:$false -ErrorAction SilentlyContinue
            Get-ChildItem 'C:\PatchLogs\jobs' -Filter "$Id*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            return $text
        } -ArgumentList $id
        $stdout = [string]($fetched -join "`n")
    }
    catch { Write-Log -Message "Could not fetch remote output: $($_.Exception.Message)" -Level WARN -Server $Server }

    $json = $null
    if ($stdout -match '(?s)###JSON_START###\s*(.*?)\s*###JSON_END###') {
        try { $json = $Matches[1] | ConvertFrom-Json }
        catch { Write-Log -Message "Could not parse JSON returned by $ScriptFile : $($_.Exception.Message)" -Level WARN -Server $Server }
    }
    if ($Server) {
        $logDir = Get-ProjectPath "logs/$Server"
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        Set-Content -LiteralPath (Join-Path $logDir "$Stage-$stamp.txt") -Value ("Job: $id`r`nStatus: $status`r`n----- OUTPUT -----`r`n$stdout") -Encoding UTF8
    }
    return [pscustomobject]@{ CommandId = $id; Status = $status; Success = ($status -eq 'Success'); StdOut = $stdout; StdErr = ''; Json = $json }
}

function Test-SsmOnline {
    param([Parameter(Mandatory)][string]$InstanceId)
    if ((Get-Transport) -eq 'winrm') { return (Test-WinRMOnline -HostName $InstanceId) }
    return (Test-SsmOnlineSsm @PSBoundParameters)
}

function Invoke-SsmScript {
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$ScriptFile,
        [object]$Config = @{},
        [int]$TimeoutSeconds = 600,
        [string]$Server,
        [string]$Stage = 'stage'
    )
    if ((Get-Transport) -eq 'winrm') { return (Invoke-WinRMScript @PSBoundParameters) }
    return (Invoke-SsmScriptSsm @PSBoundParameters)
}

function Restart-ManagedServer {
    <# Controlled restart: schedule shutdown /r, wait for the boot time to change and SSM to come back. #>
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$ServerName,
        [string]$Reason = 'Planned restart by Jenkins patch pipeline'
    )
    $s = Get-PatchSettings
    $result = [ordered]@{
        Performed = $false; Success = $false; BootTimeBefore = $null; BootTimeAfter = $null
        DurationSeconds = 0; Error = $null
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $before = Invoke-SsmScript -InstanceId $InstanceId -ScriptFile 'get-boottime.ps1' -TimeoutSeconds 120 -Server $ServerName -Stage 'boottime-before'
        if (-not $before.Success -or -not $before.Json) { throw "Could not read boot time before restart (SSM status $($before.Status))" }
        $result.BootTimeBefore = [string]$before.Json.BootTime

        $delay = [int]$s.restart.delaySeconds
        $rs = Invoke-SsmScript -InstanceId $InstanceId -ScriptFile 'schedule-restart.ps1' -Config @{ DelaySeconds = $delay; Reason = $Reason } -TimeoutSeconds 120 -Server $ServerName -Stage 'restart'
        if (-not $rs.Success -or -not $rs.Json) { throw "Restart command failed (SSM status $($rs.Status))" }
        if (@(0, 1190) -notcontains [int]$rs.Json.ExitCode) { throw "shutdown.exe returned exit code $($rs.Json.ExitCode)" }
        $result.Performed = $true
        Write-Log -Message "Restart scheduled in $delay s; waiting for the server to come back" -Server $ServerName

        Start-Sleep -Seconds ($delay + 45)
        $deadline = (Get-Date).AddMinutes([int]$s.restart.waitTimeoutMinutes)
        while ((Get-Date) -lt $deadline) {
            try {
                $ping = Test-SsmOnline -InstanceId $InstanceId
                if ($ping.Online) {
                    $after = Invoke-SsmScript -InstanceId $InstanceId -ScriptFile 'get-boottime.ps1' -TimeoutSeconds 120 -Server $ServerName -Stage 'boottime-after'
                    if ($after.Success -and $after.Json -and ([string]$after.Json.BootTime -ne $result.BootTimeBefore)) {
                        $result.BootTimeAfter = [string]$after.Json.BootTime
                        $result.Success = $true
                        break
                    }
                }
            }
            catch { Write-Log -Message "Waiting for server: $($_.Exception.Message)" -Level WARN -Server $ServerName }
            Start-Sleep -Seconds ([int]$s.restart.pollIntervalSeconds)
        }
        if (-not $result.Success) { throw "Server did not return within $($s.restart.waitTimeoutMinutes) minutes" }
        Write-Log -Message "Server is back online (boot time $($result.BootTimeBefore) -> $($result.BootTimeAfter))" -Level OK -Server $ServerName
    }
    catch { $result.Error = $_.Exception.Message }
    $result.DurationSeconds = [int]$sw.Elapsed.TotalSeconds
    return [pscustomobject]$result
}

Export-ModuleMember -Function *
