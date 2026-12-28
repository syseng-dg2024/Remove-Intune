$ErrorActionPreference = 'Stop'

Write-Host "Azure AD Cloud-Only Join & Intune Enrollment Cleanup" -ForegroundColor Cyan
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
New-Item -ItemType Directory -Path "$BackupPath\Certificates" -Force | Out-Null
foreach ($cert in $Certs) {
    Export-Certificate -Cert $cert -FilePath "$BackupPath\Certificates\$($cert.Thumbprint).cer" -Type CERT -Force -ErrorAction SilentlyContinue | Out-Null
}

Write-Host "Backup complete: $BackupPath" -ForegroundColor Green
Write-Host ""

Get-Service *intune* -ErrorAction SilentlyContinue | Stop-Service -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3

if ($AADJoinCheck) {
    Write-Host "Leaving Entra ID..." -ForegroundColor Yellow
    dsregcmd /leave
}

Write-Host "Removing stale MDM enrollments..." -ForegroundColor Yellow
$GuidPattern = '^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$'
$EnrollIds = @()

Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Enrollments" -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -match $GuidPattern } |
    ForEach-Object {
        $provider = (Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue).ProviderID
        if ($provider -eq 'MS DM Server') {
            $EnrollIds += $_.PSChildName
            try {
                Remove-Item -Path $_.PSPath -Recurse -Force
                Write-Host "Removed enrollment: $($_.PSChildName)" -ForegroundColor Green
            } catch {
                Write-Host "Could not remove: $($_.PSChildName)" -ForegroundColor Red
            }
        }
    }

foreach ($id in $EnrollIds) {
    foreach ($p in @("HKLM:\SOFTWARE\Microsoft\Enrollments\Status\$id",
                     "HKLM:\SOFTWARE\Microsoft\Enrollments\Ownership\$id",
                     "HKLM:\SOFTWARE\Microsoft\EnterpriseResourceManager\Tracked\$id",
                     "HKLM:\SOFTWARE\Microsoft\PolicyManager\Providers\$id",
                     "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Accounts\$id",
                     "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger\$id",
                     "HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Sessions\$id")) {
        if (Test-Path $p) { Remove-Item -Path $p -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Get-ScheduledTask | Where-Object { $_.TaskPath -like "\Microsoft\Windows\EnterpriseMgmt\*" } |
    ForEach-Object { Unregister-ScheduledTask -InputObject $_ -Confirm:$false -ErrorAction SilentlyContinue }

$TaskFolder = "C:\Windows\System32\Tasks\Microsoft\Windows\EnterpriseMgmt"
if (Test-Path $TaskFolder) { Remove-Item -Path $TaskFolder -Force -Recurse -ErrorAction SilentlyContinue }

reg delete "HKLM\SOFTWARE\Microsoft\Enrollments" /v "MmpcEnrollmentFlag" /f 2>$null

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

Set-Service -Name "IntuneManagementExtension" -StartupType Automatic -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "MANUAL STEPS REQUIRED for: $Hostname" -ForegroundColor Red
Write-Host "1. Delete $Hostname from Intune admin center" -ForegroundColor Cyan
Write-Host "2. Delete $Hostname from Entra ID devices" -ForegroundColor Cyan
Write-Host "3. Permanently delete $Hostname from Entra ID deleted devices" -ForegroundColor Cyan
Write-Host ""

Read-Host "Press Enter to reboot" | Out-Null

Write-Host "After reboot, join with the GUI: Access work or school > Connect > Join this device to Microsoft Entra ID." -ForegroundColor Cyan
Start-Sleep -Seconds 10
Restart-Computer -Force