// =====================================================================
// Windows Server patch pipeline (AWS Systems Manager + Jenkins)
// Transport: AWS SSM
// Region: ap-southeast-2
// Required Jenkins credentials (kind: Secret text):
//   aws-access-key-id
//   aws-secret-access-key
// No WinRM credentials are required.
// =====================================================================


def runPs(String cmd, boolean returnStatus = false) {
    def full = '$global:LASTEXITCODE = 0; $ErrorActionPreference = "Stop"; ' +
               cmd + '; exit $LASTEXITCODE'

    def rc = 0

    withCredentials([
        string(credentialsId: 'aws-access-key-id',
               variable: 'AWS_ACCESS_KEY_ID'),
        string(credentialsId: 'aws-secret-access-key',
               variable: 'AWS_SECRET_ACCESS_KEY')
    ]) {
        if (isUnix()) {
            rc = pwsh(returnStatus: true, script: full)
        } else {
            rc = powershell(returnStatus: true, script: full)
        }
    }

    if (!returnStatus && rc != 0) {
        error("PowerShell step failed with exit code ${rc}")
    }

    return rc
}


def flag(boolean value, String name) {
    return value ? " -${name}" : ''
}

pipeline {
    agent any

    options {
        timestamps()
        disableConcurrentBuilds()
        timeout(time: 8, unit: 'HOURS')
        buildDiscarder(logRotator(numToKeepStr: '30'))
    }

    parameters {
        string(name: 'SERVER_NAMES', defaultValue: 'ALL',
               description: 'ALL, or comma separated server names from config/servers.json (example: WIN-TEST-001)')
        booleanParam(name: 'DRY_RUN', defaultValue: true,
               description: 'true = scan only. Nothing is installed and nothing is restarted. Use it to discover available KBs.')
        booleanParam(name: 'ALLOW_REBOOT', defaultValue: false,
               description: 'true = restart servers automatically when the installed patches need it.')
        booleanParam(name: 'REQUIRE_MANUAL_APPROVAL', defaultValue: true,
               description: 'true = a person must click Approve before anything is installed.')
    }

    stages {
        stage('Checkout') {
            steps {
                checkout scm
            }
        }

        
stage('Test AWS SSM Connection') {
    steps {
        withCredentials([
            string(credentialsId: 'aws-access-key-id',
                   variable: 'AWS_ACCESS_KEY_ID'),
            string(credentialsId: 'aws-secret-access-key',
                   variable: 'AWS_SECRET_ACCESS_KEY')
        ]) {
            powershell '''
                $ErrorActionPreference = "Stop"
                $env:AWS_DEFAULT_REGION = "ap-southeast-2"
                $env:AWS_PAGER = ""

                $instanceId = "i-005cdaccd0506ba66"
                $paramsFile = Join-Path $env:TEMP "ssm-test-parameters.json"

                try {
                    Write-Host "Checking AWS identity..."
                    aws sts get-caller-identity
                    if ($LASTEXITCODE -ne 0) {
                        throw "AWS authentication failed."
                    }

                    Write-Host "Checking SSM instance status..."
                    $status = aws ssm describe-instance-information `
                        --filters "Key=InstanceIds,Values=$instanceId" `
                        --query "InstanceInformationList[0].PingStatus" `
                        --output text

                    if ($LASTEXITCODE -ne 0 -or $status.Trim() -ne "Online") {
                        throw "EC2 instance is not Online in SSM. Status: $status"
                    }

                    Write-Host "SSM instance is Online."

                    $parameters = @{
                        commands = @(
                            "hostname",
                            "Get-Service AmazonSSMAgent | Select-Object Name,Status"
                        )
                    } | ConvertTo-Json -Compress

                    Set-Content -LiteralPath $paramsFile `
                        -Value $parameters -Encoding ASCII

                    $fileUri = ([System.Uri]::new((Resolve-Path -LiteralPath $paramsFile).Path)).AbsoluteUri

                    Write-Host "Parameters file: $paramsFile"
Write-Host "Parameters file URI: $fileUri"

if (-not (Test-Path -LiteralPath $paramsFile)) {
    throw "SSM parameters file was not created: $paramsFile"
}

                    Write-Host "Sending remote PowerShell test..."
                    $commandId = aws ssm send-command `
                        --instance-ids $instanceId `
                        --document-name "AWS-RunPowerShellScript" `
                        --parameters $fileUri `
                        --query "Command.CommandId" `
                        --output text

                    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($commandId)) {
                        throw "Failed to submit SSM command."
                    }

                    aws ssm wait command-executed `
                        --command-id $commandId `
                        --instance-id $instanceId

                    if ($LASTEXITCODE -ne 0) {
                        throw "SSM command did not complete successfully. Command ID: $commandId"
                    }

                    $result = aws ssm get-command-invocation `
                        --command-id $commandId `
                        --instance-id $instanceId `
                        --output json

                    if ($LASTEXITCODE -ne 0) {
                        throw "Could not retrieve SSM command result."
                    }

                    $invocation = $result | ConvertFrom-Json
                    Write-Host $invocation.StandardOutputContent

                    if ($invocation.Status -ne "Success") {
                        throw "Remote SSM test failed. Status: $($invocation.Status). Error: $($invocation.StandardErrorContent)"
                    }

                    Write-Host "SSM CONNECTION TEST PASSED"
                }
                finally {
                    if (Test-Path $paramsFile) {
                        Remove-Item $paramsFile -Force
                    }
                }
            '''
        }
    }
}

        stage('Validate and Initialize') {
            steps {
                script {
                    if (!(params.SERVER_NAMES ==~ /^[A-Za-z0-9_.,\- ]+$/)) {
                        error('SERVER_NAMES may only contain letters, digits, - _ . , and spaces')
                    }
                    runPs("& ./scripts/Initialize-Run.ps1 -ServerNames '${params.SERVER_NAMES}'" + flag(params.DRY_RUN, 'DryRun') + flag(params.ALLOW_REBOOT, 'AllowReboot'))
                }
            }
        }

        stage('Pre-check') {
            steps {
                script {
                    runPs('& ./scripts/Invoke-Precheck.ps1' + flag(params.ALLOW_REBOOT, 'AllowReboot'))
                }
            }
        }

        stage('Approval Gate') {
            when { expression { !params.DRY_RUN } }
            steps {
                script {
                    runPs('& ./scripts/Show-ApprovalSummary.ps1')
                    def n = readFile('state/_gate.txt').trim() as Integer
                    if (n > 0 && params.REQUIRE_MANUAL_APPROVAL) {
                        timeout(time: 4, unit: 'HOURS') {
                            input message: "Install ${n} approved update(s)? The exact list per server is in the console log above.",
                                  ok: 'Approve and patch'
                        }
                    } else if (n == 0) {
                        echo 'No approved updates are pending on any server.'
                    }
                }
            }
        }

        stage('Patch Installation') {
            steps {
                script {
                    runPs('& ./scripts/Invoke-Patching.ps1' + flag(params.DRY_RUN, 'DryRun'))
                }
            }
        }

        stage('Restart Management') {
            when { expression { !params.DRY_RUN } }
            steps {
                script {
                    runPs('& ./scripts/Invoke-Restart.ps1' + flag(params.ALLOW_REBOOT, 'AllowReboot'))
                }
            }
        }

        stage('Post-check') {
            when { expression { !params.DRY_RUN } }
            steps {
                script {
                    runPs('& ./scripts/Invoke-Postcheck.ps1')
                }
            }
        }

        stage('Compliance and Report') {
            steps {
                script {
                    def rc = runPs('& ./scripts/New-Report.ps1', true)
                    if (rc == 2) {
                        currentBuild.result = 'UNSTABLE'
                        echo 'At least one server FAILED - see the report.'
                    } else if (rc != 0) {
                        error("Report generation failed (exit code ${rc})")
                    }
                }
            }
        }
    }

    post {
        always {
            script {
                if (fileExists('state/_run.json') && !fileExists('reports/patch-report.json')) {
                    try { runPs('& ./scripts/New-Report.ps1', true) } catch (e) { echo "Report generation failed: ${e}" }
                }
            }
            archiveArtifacts artifacts: 'reports/**, logs/**, state/**', allowEmptyArchive: true
        }
    }
}
