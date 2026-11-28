# Windows Server Patch Pipeline (Jenkins + AWS Systems Manager)

AWS (EC2 t3.micro, Windows Server 2022, WIN-TEST-001) -> AWS Systems Manager -> Jenkins
Stages: Pre-check -> Approval gate -> Patch -> Restart -> Post-check -> Compliance -> Report

## Folder layout
- Jenkinsfile                      pipeline definition
- config/servers.json              server inventory (add/remove servers here)
- config/approved-patches.json     approved KB list (the patch approval control)
- config/settings.json             region, thresholds, services, timeouts
- scripts/lib/PatchLib.psm1        shared functions (AWS CLI + SSM helpers, state, logging)
- scripts/Initialize-Run.ps1 ... New-Report.ps1   one script per pipeline stage (run on Jenkins machine)
- scripts/remote/*.ps1             scripts executed ON the Windows server through SSM
- scripts/Test-AwsSetup.ps1        manual smoke test (run before Jenkins)
- reports/, logs/, state/          generated per run (archived by Jenkins)

## What you MUST change
1. config/servers.json   -> real EC2 instance id (i-...), keep name WIN-TEST-001 or rename
2. config/settings.json  -> "region" (region where the EC2 instance lives)
3. config/approved-patches.json -> approvalId, approvedBy, validUntil, approvedKBs (after a dry run)
4. Jenkins credentials   -> aws-access-key-id, aws-secret-access-key (Secret text)
5. Jenkins job           -> Pipeline script from SCM, pointing at your Git repo, script path "Jenkinsfile"

## Approval model (how only approved patches are installed)
1. Pipeline lists every update Windows Update offers (DRY_RUN=true).
2. A human picks KBs and writes them in config/approved-patches.json (change in Git, review via pull request).
3. The file has an expiry date (validUntil); expired or empty approval = build fails before patching.
4. blockedKBs always overrides approvedKBs.
5. The remote script installs an update only if one of its KB numbers is approved. Everything else is reported as NotApproved.
6. A Jenkins "Approve and patch" click is required before installation (REQUIRE_MANUAL_APPROVAL).

## Final statuses
SUCCESS | FAILED | SKIPPED (disabled server, failed pre-check, e.g. low disk / pending reboot) |
NO_UPDATE_NEEDED (nothing approved is pending) | DRY_RUN (scan only)

## Security notes (root account)
Root access keys are high risk. Store them only in Jenkins credentials, never in Git, enable MFA on root,
and delete the access key when the project is finished. Prefer an IAM role/user as soon as you are allowed.

## WinRM mode (used when AWS Systems Manager is blocked by an SCP)
- config/settings.json: "transport": "winrm" (set "ssm" to go back to Systems Manager)
- config/servers.json: each server needs "host" (public IP or DNS). Keep it stable with an Elastic IP.
- Jenkins credential id `windows-admin` (Username with password): Administrator + its password. No AWS keys needed.
- On the server run scripts/setup/Enable-WinRM-HTTPS.ps1 once; open inbound TCP 5986 in the security group for the Jenkins public IP /32 only.
- Test first: .\scripts\Test-WinRMSetup.ps1 -HostName <ip>
