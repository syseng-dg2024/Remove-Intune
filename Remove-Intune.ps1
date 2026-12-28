$ErrorActionPreference = 'Stop'

Write-Host "Azure AD Cloud-Only Join & Intune Enrollment" -ForegroundColor Cyan
Write-Host ""

$DSREGCMD = dsregcmd /status
$AADJoinCheck = $DSREGCMD | Select-String -Pattern 'AzureAdJoined : YES'

if ($null -ne $AADJoinCheck) {
    Write-Host "Mode: RE-JOIN (cleanup + re-enroll)" -ForegroundColor Green
} else {
    Write-Host "Mode: FRESH JOIN" -ForegroundColor Green
}

Write-Host ""
Write-Host "Backing up enrollment data..." -ForegroundColor Yellow

$TimeStamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$BackupPath = "C:\Temp\INTUNE-BACKUP-$TimeStamp"
New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null

reg export "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Enrollments" "$BackupPath\Enrollments.reg" /y 2>$null
reg export "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\IntuneManagementExtension" "$BackupPath\IntuneManagementExtension.reg" /y 2>$null

$Certs = Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object { $_.Issuer -like '*Intune*' -or $_.Issuer -like '*Microsoft*' }
$CertBackupPath = "$BackupPath\Certificates"
New-Item -ItemType Directory -Path $CertBackupPath -Force | Out-Null

foreach ($cert in $Certs) {
    Export-PfxCertificate -Cert $cert -FilePath "$CertBackupPath\$($cert.Thumbprint).pfx" -ErrorAction SilentlyContinue
    Export-Certificate -Cert $cert -FilePath "$CertBackupPath\$($cert.Thumbprint).cer" -Type CERT -Force -ErrorAction SilentlyContinue
}

Write-Host "Backup complete: $BackupPath" -ForegroundColor Green
Write-Host ""

Get-Service *intune* -ErrorAction SilentlyContinue | Stop-Service -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3

Write-Host "Removing enrollment traces..." -ForegroundColor Yellow
$RegPaths = @("HKLM:\SOFTWARE\Microsoft\Enrollments", "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM")
foreach ($path in $RegPaths) {
    if (Test-Path $path) {
        $acl = Get-Acl $path
        $acl.SetOwner([System.Security.Principal.NTAccount]"Administrators")
        Set-Acl -Path $path -AclObject $acl -ErrorAction SilentlyContinue
    }
}

$AllTasks = Get-ScheduledTask | Where-Object { $_.TaskPath -like "\Microsoft\Windows\EnterpriseMgmt\*" }
$AllTasks | ForEach-Object { Unregister-ScheduledTask -InputObject $_ -Confirm:$false -ErrorAction SilentlyContinue }

$TaskFolder = "C:\windows\System32\Tasks\Microsoft\Windows\EnterpriseMgmt"
if (Test-Path $TaskFolder) { Remove-Item -Path $TaskFolder -Force -Recurse -ErrorAction SilentlyContinue }

@("HKLM:\SOFTWARE\Microsoft\Enrollments", "HKLM:\SOFTWARE\Microsoft\Enrollments\Status", "HKLM:\SOFTWARE\Microsoft\EnterpriseResourceManager\Tracked", "HKLM:\SOFTWARE\Microsoft\PolicyManager\AdmxInstalled", "HKLM:\SOFTWARE\Microsoft\PolicyManager\Providers", "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Accounts", "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger", "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Sessions") | ForEach-Object { 
    if (Test-Path $_) { Remove-Item -Path $_ -Recurse -Force -ErrorAction SilentlyContinue } 
}

reg delete "HKLM\SOFTWARE\Microsoft\Enrollments" /v "MmpcEnrollmentFlag" /f 2>$null

Remove-Item -Path "C:\ProgramData\Microsoft\IntuneManagementExtension\*" -Recurse -Force -ErrorAction SilentlyContinue
if ($null -ne $Certs) { $Certs | Remove-Item -Force -ErrorAction SilentlyContinue }

Write-Host "Cleanup complete" -ForegroundColor Green
Write-Host ""

Write-Host "Enabling scheduled tasks..." -ForegroundColor Yellow
$TasksToEnable = @(
    "\Microsoft\Windows\EnterpriseMgmt\Automatic-Device-Join",
    "\Microsoft\Windows\EnterpriseMgmt\Device-Sync",
    "\Microsoft\Windows\EnterpriseMgmt\Recovery-Check"
)

foreach ($taskPath in $TasksToEnable) {
    try {
        $taskName = Split-Path $taskPath -Leaf
        $taskDir = Split-Path $taskPath
        $task = Get-ScheduledTask -TaskPath $taskDir -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task -and $task.State -eq "Disabled") {
            Enable-ScheduledTask -InputObject $task -ErrorAction SilentlyContinue
            Write-Host "Enabled: $taskName" -ForegroundColor Green
        }
    } catch {
        Write-Host "Failed to enable: $taskPath" -ForegroundColor Yellow
    }
}

Write-Host ""
Write-Host "MANUAL STEPS REQUIRED" -ForegroundColor Red
Write-Host ""
Write-Host "1. Delete device from Intune admin center" -ForegroundColor Cyan
Write-Host "2. Delete device from Azure AD" -ForegroundColor Cyan
Write-Host "3. Permanently delete from Azure AD deleted devices" -ForegroundColor Cyan
Write-Host ""

$confirmation = Read-Host "Press Enter to continue with re-enrollment"

Write-Host ""

$PSToolsPath = "C:\Temp\PSTools"
$PSExecPath = "$PSToolsPath\psexec.exe"

if (-not (Test-Path $PSExecPath)) {
    Write-Host "Downloading PSTools..." -ForegroundColor Yellow
    New-Item -ItemType Directory -Path $PSToolsPath -Force | Out-Null
    try {
        Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/PSTools.zip' -OutFile "$PSToolsPath\PSTools.zip" -ErrorAction SilentlyContinue
        Expand-Archive -Path "$PSToolsPath\PSTools.zip" -DestinationPath $PSToolsPath -Force -ErrorAction SilentlyContinue
    } catch {
        Write-Host "PSExec download failed" -ForegroundColor Red
        $PSExecPath = $null
    }
}

Write-Host "Starting enrollment..." -ForegroundColor Yellow
Set-Service -Name "IntuneManagementExtension" -StartupType Automatic -ErrorAction SilentlyContinue

$DsregProcess = Start-Process -FilePath "dsregcmd.exe" -ArgumentList "/join" -Wait -PassThru
Write-Host "dsregcmd exit code: $($DsregProcess.ExitCode)" -ForegroundColor Green
Start-Sleep -Seconds 5

if (Test-Path $PSExecPath) {
    $Process = Start-Process -FilePath $PSExecPath -ArgumentList "-i -s -accepteula cmd /c `"deviceenroller.exe /c /AutoEnrollMDM`"" -Wait -NoNewWindow -PassThru
    Write-Host "deviceenroller exit code: $($Process.ExitCode)" -ForegroundColor Gray
}

Write-Host ""
Write-Host "Try and restart and see if you can login with the email," -ForegroundColor Cyan
Write-Host "If not, manually join with GUI to Entra ID in Add Work and School." -ForegroundColor Cyan
Start-Sleep -Seconds 30
Restart-Computer -Force