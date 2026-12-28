$ErrorActionPreference = 'Stop'

Write-Host "Azure AD Cloud-Only Join & Intune Enrollment" -ForegroundColor Cyan
Write-Host ""

$Hostname = $env:COMPUTERNAME
$AADJoinCheck = dsregcmd /status | Select-String -Pattern 'AzureAdJoined\s*:\s*YES'

if ($AADJoinCheck) {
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

$Certs = Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object { $_.Issuer -like '*Intune*' -or $_.Issuer -like '*MS-Organization*' }
$CertBackupPath = "$BackupPath\Certificates"
New-Item -ItemType Directory -Path $CertBackupPath -Force | Out-Null

foreach ($cert in $Certs) {
    Export-Certificate -Cert $cert -FilePath "$CertBackupPath\$($cert.Thumbprint).cer" -Type CERT -Force -ErrorAction SilentlyContinue | Out-Null
}

Write-Host "Backup complete: $BackupPath" -ForegroundColor Green
Write-Host ""

Get-Service *intune* -ErrorAction SilentlyContinue | Stop-Service -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3

if ($AADJoinCheck) {
    Write-Host "Leaving Entra ID..." -ForegroundColor Yellow
    dsregcmd /leave
}

Write-Host "Removing enrollment traces..." -ForegroundColor Yellow
$RegPaths = @("HKLM:\SOFTWARE\Microsoft\Enrollments", "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM")
foreach ($path in $RegPaths) {
    if (Test-Path $path) {
        $acl = Get-Acl $path
        $acl.SetOwner([System.Security.Principal.NTAccount]"Administrators")
        Set-Acl -Path $path -AclObject $acl -ErrorAction SilentlyContinue
    }
}

Get-ScheduledTask | Where-Object { $_.TaskPath -like "\Microsoft\Windows\EnterpriseMgmt\*" } |
    ForEach-Object { Unregister-ScheduledTask -InputObject $_ -Confirm:$false -ErrorAction SilentlyContinue }

$TaskFolder = "C:\Windows\System32\Tasks\Microsoft\Windows\EnterpriseMgmt"
if (Test-Path $TaskFolder) { Remove-Item -Path $TaskFolder -Force -Recurse -ErrorAction SilentlyContinue }

@("HKLM:\SOFTWARE\Microsoft\Enrollments",
  "HKLM:\SOFTWARE\Microsoft\EnterpriseResourceManager\Tracked",
  "HKLM:\SOFTWARE\Microsoft\PolicyManager\AdmxInstalled",
  "HKLM:\SOFTWARE\Microsoft\PolicyManager\Providers",
  "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Accounts",
  "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger",
  "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Sessions") | ForEach-Object {
    if (Test-Path $_) { Remove-Item -Path $_ -Recurse -Force -ErrorAction SilentlyContinue }
}

Remove-Item -Path "C:\ProgramData\Microsoft\IntuneManagementExtension\*" -Recurse -Force -ErrorAction SilentlyContinue
if ($Certs) { $Certs | Remove-Item -Force -ErrorAction SilentlyContinue }

Write-Host "Cleanup complete" -ForegroundColor Green
Write-Host ""

Write-Host "Enabling disabled Workplace Join tasks..." -ForegroundColor Yellow
Get-ScheduledTask -TaskPath "\Microsoft\Windows\Workplace Join\" -ErrorAction SilentlyContinue |
    Where-Object { $_.State -eq 'Disabled' } |
    ForEach-Object {
        Enable-ScheduledTask -InputObject $_ -ErrorAction SilentlyContinue | Out-Null
        Write-Host "Enabled: $($_.TaskName)" -ForegroundColor Green
    }

Write-Host ""
Write-Host "MANUAL STEPS REQUIRED for: $Hostname" -ForegroundColor Red
Write-Host ""
Write-Host "1. Delete $Hostname from Intune admin center" -ForegroundColor Cyan
Write-Host "2. Delete $Hostname from Entra ID devices" -ForegroundColor Cyan
Write-Host "3. Permanently delete $Hostname from Entra ID deleted devices" -ForegroundColor Cyan
Write-Host ""

Read-Host "Press Enter to continue with re-enrollment" | Out-Null
Write-Host ""

$PSToolsPath = "C:\Temp\PSTools"
$PSExecPath = "$PSToolsPath\psexec.exe"

if (-not (Test-Path $PSExecPath)) {
    Write-Host "Downloading PSTools..." -ForegroundColor Yellow
    New-Item -ItemType Directory -Path $PSToolsPath -Force | Out-Null
    try {
        Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/PSTools.zip' -OutFile "$PSToolsPath\PSTools.zip"
        Expand-Archive -Path "$PSToolsPath\PSTools.zip" -DestinationPath $PSToolsPath -Force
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

if ($PSExecPath -and (Test-Path $PSExecPath)) {
    $Process = Start-Process -FilePath $PSExecPath -ArgumentList "-i -s -accepteula cmd /c `"deviceenroller.exe /c /AutoEnrollMDM`"" -Wait -NoNewWindow -PassThru
    Write-Host "deviceenroller exit code: $($Process.ExitCode)" -ForegroundColor Gray
}

Write-Host ""
Write-Host "Restart and try to sign in with the email." -ForegroundColor Cyan
Write-Host "If that fails, manually join with the GUI: Access work or school > Connect." -ForegroundColor Cyan
Start-Sleep -Seconds 30
Restart-Computer -Force