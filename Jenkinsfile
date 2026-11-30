// =====================================================================
// Windows Server patch pipeline (AWS Systems Manager + Jenkins)
// Transport: WinRM over HTTPS (config/settings.json -> "transport": "winrm").
// Required Jenkins credential (kind: Username with password), id: windows-admin
//   username = Administrator (built-in local admin of the Windows server), password = its password
// No AWS keys are needed in WinRM mode.
// Windows Jenkins uses the "powershell" step; Linux Jenkins uses "pwsh" (install PowerShell 7).
// =====================================================================

def runPs(String cmd, boolean returnStatus = false) {
    def rc = 0
    def full = '$global:LASTEXITCODE = 0; $ErrorActionPreference = "Stop"; ' + cmd + '; exit $LASTEXITCODE'
    withCredentials([
        usernamePassword(credentialsId: 'aws-winrm-credentials', usernameVariable: 'WIN_USER', passwordVariable: 'WIN_PASS')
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

        stage('Test AWS WinRM Connection') {
    steps {
        withCredentials([
            usernamePassword(
                credentialsId: 'aws-winrm-credentials',
                usernameVariable: 'WIN_USER',
                passwordVariable: 'WIN_PASS'
            )
        ]) {
            powershell '''
                $securePassword = ConvertTo-SecureString `
                    $env:WIN_PASS -AsPlainText -Force

                $cred = New-Object System.Management.Automation.PSCredential(
                    $env:WIN_USER,
                    $securePassword
                )

                Invoke-Command `
                    -ComputerName "EC2AMAZ-ANUM3I8" `
                    -Port 5986 `
                    -UseSSL `
                    -Credential $cred `
                    -ScriptBlock {
                        Write-Output "AWS Windows Server Connected"
                        hostname
                    } `
                    -ErrorAction Stop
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
