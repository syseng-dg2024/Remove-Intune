#Requires -RunAsAdministrator
$ErrorActionPreference = 'Continue'
$Hostname  = $env:COMPUTERNAME
$TimeStamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$BackupPath = "C:\Temp\INTUNE-BACKUP-$TimeStamp"
New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null
Start-Transcript -Path "$BackupPath\cleanup.log" | Out-Null

Write-Host "Intune / Entra / Domain Cleanup - $Hostname" -ForegroundColor Cyan
Write-Host ""

# ---------------- 1. VERIFY LOCAL ADMIN BEFORE ANYTHING ----------------
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "STOP: Run this from an elevated PowerShell." -ForegroundColor Red; Stop-Transcript; exit 1
}

# ADSI works even when the group contains orphaned Entra SIDs (Get-LocalGroupMember can fail there)
$LocalAdmins = @()
$grp = [ADSI]"WinNT://$Hostname/Administrators,group"
foreach ($m in @($grp.Invoke("Members"))) {
    $path = $m.GetType().InvokeMember("ADsPath","GetProperty",$null,$m,$null)
    $name = $m.GetType().InvokeMember("Name","GetProperty",$null,$m,$null)
    if ($path -like "WinNT://$Hostname/*") {
        $u = Get-LocalUser -Name $name -ErrorAction SilentlyContinue
        if ($u -and $u.Enabled) { $LocalAdmins += $u.Name }
    }
}

if ($LocalAdmins.Count -eq 0) {
    Write-Host "STOP: No ENABLED local administrator account exists." -ForegroundColor Red
    Write-Host "Create one first, e.g.:" -ForegroundColor Yellow
    Write-Host '  net user LocalAdmin <password> /add ; net localgroup Administrators LocalAdmin /add' -ForegroundColor Yellow
    Stop-Transcript; exit 1
}

Write-Host "Enabled local administrators: $($LocalAdmins -join ', ')" -ForegroundColor Green
$ok = Read-Host "Type YES if you know the password for one of these accounts"
if ($ok -ne 'YES') { Write-Host "Aborted - nothing changed." -ForegroundColor Red; Stop-Transcript; exit 1 }

# ---------------- 2. CURRENT STATE ----------------
$ds = dsregcmd /status
$AADJoined    = [bool]($ds | Select-String 'AzureAdJoined\s*:\s*YES')
$DomainJoined = (Get-CimInstance Win32_ComputerSystem).PartOfDomain
Write-Host "AzureAdJoined: $AADJoined   DomainJoined: $DomainJoined" -ForegroundColor Cyan
Write-Host ""

# ---------------- 3. PRIVILEGES + KEY UNLOCK HELPERS ----------------
Add-Type @"
using System; using System.Runtime.InteropServices;
public class TokPriv {
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr h, uint a, out IntPtr t);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool LookupPrivilegeValue(string s, string n, out long l);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr t, bool d, ref TP n, int l, IntPtr p, IntPtr r);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [StructLayout(LayoutKind.Sequential, Pack=1)] struct TP { public int Count; public long Luid; public int Attr; }
  public static bool Enable(string name) {
    IntPtr t; if (!OpenProcessToken(GetCurrentProcess(), 0x28, out t)) return false;
    TP tp; tp.Count = 1; tp.Attr = 2;
    if (!LookupPrivilegeValue(null, name, out tp.Luid)) return false;
    return AdjustTokenPrivileges(t, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
  }
}
"@
'SeTakeOwnershipPrivilege','SeRestorePrivilege','SeBackupPrivilege' | ForEach-Object { [void][TokPriv]::Enable($_) }

$AdminsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
$RW  = [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree
$HKLM = [Microsoft.Win32.Registry]::LocalMachine

function Unlock-RegKey([string]$Sub) {
    try {
        $k = $HKLM.OpenSubKey($Sub, $RW, [Security.AccessControl.RegistryRights]::TakeOwnership)
        if (-not $k) { return }
        $acl = $k.GetAccessControl([Security.AccessControl.AccessControlSections]::None)
        $acl.SetOwner($AdminsSid); $k.SetAccessControl($acl); $k.Close()

        $k = $HKLM.OpenSubKey($Sub, $RW, [Security.AccessControl.RegistryRights]::ChangePermissions)
        $acl = $k.GetAccessControl()
        $acl.SetAccessRule((New-Object Security.AccessControl.RegistryAccessRule($AdminsSid,'FullControl','ContainerInherit','None','Allow')))
        $k.SetAccessControl($acl); $k.Close()

        $k = $HKLM.OpenSubKey($Sub); $subs = $k.GetSubKeyNames(); $k.Close()
        foreach ($s in $subs) { Unlock-RegKey "$Sub\$s" }
    } catch { Write-Host "  Unlock failed: $Sub - $($_.Exception.Message)" -ForegroundColor Red }
}

function Remove-RegKey([string]$Sub) {   # $Sub is relative to HKLM, e.g. SOFTWARE\Microsoft\...
    $ps = "HKLM:\$Sub"
    if (-not (Test-Path $ps)) { return }
    try { Remove-Item $ps -Recurse -Force -ErrorAction Stop; Write-Host "  Removed $Sub" -ForegroundColor Green; return } catch {}
    Unlock-RegKey $Sub
    try { Remove-Item $ps -Recurse -Force -ErrorAction Stop; Write-Host "  Removed (after unlock) $Sub" -ForegroundColor Green }
    catch { Write-Host "  FAILED $Sub - $($_.Exception.Message)" -ForegroundColor Red }
}

# ---------------- 4. BACKUP ----------------
Write-Host "Backing up..." -ForegroundColor Yellow
@{ Enrollments='SOFTWARE\Microsoft\Enrollments'; OMADM='SOFTWARE\Microsoft\Provisioning\OMADM'
   Tracked='SOFTWARE\Microsoft\EnterpriseResourceManager\Tracked'; PolicyProviders='SOFTWARE\Microsoft\PolicyManager\Providers'
   AdmxInstalled='SOFTWARE\Microsoft\PolicyManager\AdmxInstalled'; IME='SOFTWARE\Microsoft\IntuneManagementExtension'
   CloudDomainJoin='SYSTEM\CurrentControlSet\Control\CloudDomainJoin' }.GetEnumerator() | ForEach-Object {
    reg export "HKLM\$($_.Value)" "$BackupPath\$($_.Key).reg" /y 2>$null | Out-Null
}
$Certs = Get-ChildItem Cert:\LocalMachine\My | Where-Object {
    $_.Issuer -match 'Microsoft Intune MDM Device CA|SC_Online_Issuing|MS-Organization-Access|MS-Organization-P2P' }
New-Item -ItemType Directory "$BackupPath\Certificates" -Force | Out-Null
$Certs | ForEach-Object { Export-Certificate -Cert $_ -FilePath "$BackupPath\Certificates\$($_.Thumbprint).cer" -Force | Out-Null }
Write-Host "Backup: $BackupPath" -ForegroundColor Green
Write-Host ""

# ---------------- 5. STOP INTUNE ----------------
Get-Service IntuneManagementExtension, dmwappushservice -ErrorAction SilentlyContinue | Stop-Service -Force -ErrorAction SilentlyContinue
Get-Process -Name AgentExecutor, Microsoft.Management.Services.IntuneWindowsAgent -ErrorAction SilentlyContinue | Stop-Process -Force

# ---------------- 6. LEAVE ENTRA + DOMAIN ----------------
if ($AADJoined) {
    Write-Host "Leaving Entra ID..." -ForegroundColor Yellow
    dsregcmd /leave
}
if ($DomainJoined) {
    Write-Host "Removing from AD domain (to WORKGROUP)..." -ForegroundColor Yellow
    try { Remove-Computer -WorkgroupName WORKGROUP -Force -ErrorAction Stop; Write-Host "  Domain removed" -ForegroundColor Green }
    catch {
        Write-Host "  Needs domain credentials: $($_.Exception.Message)" -ForegroundColor Yellow
        $cred = Get-Credential -Message "Domain account allowed to unjoin $Hostname"
        try { Remove-Computer -UnjoinDomainCredential $cred -WorkgroupName WORKGROUP -Force -ErrorAction Stop; Write-Host "  Domain removed" -ForegroundColor Green }
        catch { Write-Host "  Domain unjoin FAILED: $($_.Exception.Message)" -ForegroundColor Red }
    }
}
Write-Host ""

# ---------------- 7. FIND MDM ENROLLMENT IDS (skip built-in Windows ones) ----------------
Write-Host "Locating MDM enrollment IDs..." -ForegroundColor Yellow
$Guid = '^\{?[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}?$'

$BuiltIn = @(Get-ChildItem HKLM:\SOFTWARE\Microsoft\Enrollments -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -match $Guid -and (Get-ItemProperty $_.PSPath).ProviderID -ne 'MS DM Server' } |
    ForEach-Object { $_.PSChildName.ToUpper() })

$Cand = @()
$Cand += Get-ChildItem HKLM:\SOFTWARE\Microsoft\Enrollments -ErrorAction SilentlyContinue |
         Where-Object { $_.PSChildName -match $Guid -and (Get-ItemProperty $_.PSPath).ProviderID -eq 'MS DM Server' } | ForEach-Object PSChildName
$cur = (Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger -ErrorAction SilentlyContinue).CurrentEnrollmentId
if ($cur) { $Cand += $cur }
foreach ($p in 'Provisioning\OMADM\Accounts','Provisioning\OMADM\Sessions','Provisioning\OMADM\Logger',
               'EnterpriseResourceManager\Tracked','PolicyManager\Providers','PolicyManager\AdmxInstalled','Enrollments\Status') {
    $Cand += Get-ChildItem "HKLM:\SOFTWARE\Microsoft\$p" -ErrorAction SilentlyContinue |
             Where-Object PSChildName -match $Guid | ForEach-Object PSChildName
}
$EnrollIds = $Cand | ForEach-Object { $_.Trim('{}').ToUpper() } | Sort-Object -Unique | Where-Object { $_ -notin $BuiltIn }
Write-Host "  MDM IDs: $(if ($EnrollIds) { $EnrollIds -join ', ' } else { 'none' })" -ForegroundColor Cyan

# ---------------- 8. REMOVE TASKS + REGISTRY ----------------
Write-Host "Removing EnterpriseMgmt tasks..." -ForegroundColor Yellow
$sched = New-Object -ComObject Schedule.Service; $sched.Connect()
try {
    $root = $sched.GetFolder("\Microsoft\Windows\EnterpriseMgmt")
    foreach ($f in @($root.GetFolders(0))) {
        if ($f.Name.ToUpper() -in $BuiltIn) { continue }
        foreach ($t in @($f.GetTasks(1))) { $f.DeleteTask($t.Name, 0) }
        $root.DeleteFolder($f.Name, 0); Write-Host "  Removed task folder $($f.Name)" -ForegroundColor Green
    }
} catch { Write-Host "  No EnterpriseMgmt task folder" -ForegroundColor Gray }

Write-Host "Removing MDM registry keys..." -ForegroundColor Yellow
foreach ($id in $EnrollIds) {
    foreach ($p in "Enrollments\$id","Enrollments\Status\$id","Enrollments\Ownership\$id",
                   "EnterpriseResourceManager\Tracked\$id","PolicyManager\AdmxInstalled\$id","PolicyManager\Providers\$id",
                   "Provisioning\OMADM\Accounts\$id","Provisioning\OMADM\Logger\$id","Provisioning\OMADM\Sessions\$id") {
        Remove-RegKey "SOFTWARE\Microsoft\$p"
    }
}
Remove-ItemProperty HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger -Name CurrentEnrollmentId -ErrorAction SilentlyContinue
Remove-ItemProperty HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\MDMDeviceID -Name DeviceClientId -ErrorAction SilentlyContinue
Remove-ItemProperty HKLM:\SOFTWARE\Microsoft\Enrollments -Name MmpcEnrollmentFlag -ErrorAction SilentlyContinue
Remove-RegKey "SOFTWARE\Microsoft\IntuneManagementExtension"

# ---------------- 9. FILES + CERTS ----------------
Remove-Item "C:\ProgramData\Microsoft\IntuneManagementExtension\*" -Recurse -Force -ErrorAction SilentlyContinue
foreach ($c in $Certs) {
    try { Remove-Item $c.PSPath -Force -ErrorAction Stop; Write-Host "  Removed cert $($c.Subject)" -ForegroundColor Green }
    catch { Write-Host "  Cert removal failed $($c.Thumbprint)" -ForegroundColor Red }
}

# ---------------- 10. RE-ENABLE WORKPLACE JOIN TASKS ----------------
Get-ScheduledTask -TaskPath "\Microsoft\Windows\Workplace Join\" -ErrorAction SilentlyContinue |
    Where-Object State -eq 'Disabled' | ForEach-Object { Enable-ScheduledTask -InputObject $_ | Out-Null; Write-Host "  Enabled $($_.TaskName)" -ForegroundColor Green }

# ---------------- 11. VERIFY ----------------
Write-Host ""
Write-Host "Post-cleanup state:" -ForegroundColor Cyan
dsregcmd /status | Select-String 'AzureAdJoined|DomainJoined|WorkplaceJoined'
$left = Get-ChildItem HKLM:\SOFTWARE\Microsoft\Enrollments | Where-Object { $_.PSChildName -match $Guid -and (Get-ItemProperty $_.PSPath).ProviderID -eq 'MS DM Server' }
Write-Host "Remaining MDM enrollments: $(@($left).Count)" -ForegroundColor $(if (@($left).Count) {'Red'} else {'Green'})

Write-Host ""
Write-Host "MANUAL STEPS REQUIRED for: $Hostname" -ForegroundColor Red
Write-Host "1. Delete $Hostname from Intune admin center" -ForegroundColor Cyan
Write-Host "2. Delete $Hostname from Entra ID devices" -ForegroundColor Cyan
Write-Host "3. Permanently delete $Hostname from Entra ID deleted devices" -ForegroundColor Cyan
if ($DomainJoined) { Write-Host "4. Remove/disable $Hostname in Active Directory if needed" -ForegroundColor Cyan }
Write-Host "Sign in afterwards with local admin: $($LocalAdmins -join ', ')" -ForegroundColor Yellow
Write-Host ""
Stop-Transcript | Out-Null

Read-Host "Press Enter to REBOOT now (Ctrl+C to cancel)" | Out-Null
Restart-Computer -Force