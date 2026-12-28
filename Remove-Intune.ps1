#Requires -RunAsAdministrator
# Constrained Language Mode safe (PowerShell 5.1+): cmdlets and native tools only
$ErrorActionPreference = 'Continue'
$Hostname   = $env:COMPUTERNAME
$TimeStamp  = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$BackupPath = "C:\Temp\INTUNE-BACKUP-$TimeStamp"
New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null
Start-Transcript -Path "$BackupPath\cleanup.log" | Out-Null

Write-Host "Intune / Entra / Domain Cleanup - $Hostname" -ForegroundColor Cyan
Write-Host "Language mode: $($ExecutionContext.SessionState.LanguageMode)" -ForegroundColor Gray
Write-Host ""

# ---------------- VERIFY ELEVATION AND LOCAL ADMIN ----------------
if (-not (whoami /groups | Select-String 'S-1-16-12288')) {
    Write-Host "STOP: Run this from an elevated PowerShell." -ForegroundColor Red
    Stop-Transcript | Out-Null; exit 1
}

$raw   = @(net localgroup Administrators)
$dash  = ($raw | Select-String '^-{5,}' | Select-Object -First 1).LineNumber
$members = @()
if ($dash) {
    $members = $raw | Select-Object -Skip $dash |
        Where-Object { $_ -and $_ -notmatch 'command completed' } |
        ForEach-Object { $_.Trim() }
}
Write-Host "Administrators group members: $($members -join ', ')" -ForegroundColor Gray

$LocalAdmins = @()
foreach ($name in $members) {
    $parts = $name.Split('\')
    if ($parts.Count -gt 1 -and $parts[0] -ne $Hostname) { continue }   # skip domain / Entra entries
    $u = Get-LocalUser -Name $parts[-1] -ErrorAction SilentlyContinue
    if ($u -and $u.Enabled) { $LocalAdmins += $u.Name }
}

if ($LocalAdmins.Count -eq 0) {
    Write-Host "STOP: No ENABLED local administrator account exists." -ForegroundColor Red
    Write-Host '  net user LocalAdmin <password> /add ; net localgroup Administrators LocalAdmin /add' -ForegroundColor Yellow
    Stop-Transcript | Out-Null; exit 1
}

Write-Host "Enabled local administrators: $($LocalAdmins -join ', ')" -ForegroundColor Green
$ok = Read-Host "Type YES if you know the password for one of these accounts"
if ($ok -ne 'YES') { Write-Host "Aborted - nothing changed." -ForegroundColor Red; Stop-Transcript | Out-Null; exit 1 }

# ---------------- CURRENT STATE ----------------
$ds = dsregcmd /status
$AADJoined    = [bool]($ds | Select-String 'AzureAdJoined\s*:\s*YES')
$DomainJoined = (Get-CimInstance Win32_ComputerSystem).PartOfDomain
Write-Host "AzureAdJoined: $AADJoined   DomainJoined: $DomainJoined" -ForegroundColor Cyan
Write-Host ""

# ---------------- PSEXEC (used only when a key resists deletion) ----------------
$PSToolsPath = "C:\Temp\PSTools"
$PsExec = "$PSToolsPath\PsExec.exe"
if (-not (Test-Path $PsExec)) {
    Write-Host "Downloading PsExec (SYSTEM fallback)..." -ForegroundColor Yellow
    New-Item -ItemType Directory -Path $PSToolsPath -Force | Out-Null
    try {
        Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/PSTools.zip' -OutFile "$PSToolsPath\PSTools.zip" -UseBasicParsing -ErrorAction Stop
        Expand-Archive -Path "$PSToolsPath\PSTools.zip" -DestinationPath $PSToolsPath -Force -ErrorAction Stop
    } catch { Write-Host "  PsExec download failed - SYSTEM fallback unavailable" -ForegroundColor Red }
}
$HavePsExec = Test-Path $PsExec

function Test-RegKey([string]$Sub) {
    & reg.exe query "HKLM\$Sub" 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Invoke-AsSystem([string]$CmdLine) {
    & $PsExec -accepteula -nobanner -s cmd.exe /c $CmdLine 2>&1 | Out-Null
}

function Remove-RegKey([string]$Sub) {   # relative to HKLM, e.g. SOFTWARE\Microsoft\...
    if (-not (Test-RegKey $Sub)) { return }

    & reg.exe delete "HKLM\$Sub" /f 2>&1 | Out-Null
    if (-not (Test-RegKey $Sub)) { Write-Host "  Removed $Sub" -ForegroundColor Green; return }

    if (-not $HavePsExec) { Write-Host "  FAILED $Sub (access denied, no PsExec)" -ForegroundColor Red; return }

    Invoke-AsSystem "reg delete `"HKLM\$Sub`" /f"
    if (-not (Test-RegKey $Sub)) { Write-Host "  Removed (as SYSTEM) $Sub" -ForegroundColor Green; return }

    # Grant Administrators [1] + SYSTEM [17] full control on key and all subkeys, then delete
    $list = "C:\Temp\regq_$TimeStamp.txt"
    $ini  = "C:\Temp\regini_$TimeStamp.txt"
    Invoke-AsSystem "reg query `"HKLM\$Sub`" /s > `"$list`""
    $keys = @("HKEY_LOCAL_MACHINE\$Sub")
    if (Test-Path $list) { $keys += Get-Content $list | Where-Object { $_ -like 'HKEY_LOCAL_MACHINE\*' } }
    $keys | Sort-Object -Unique |
        ForEach-Object { '\Registry\Machine\' + $_.Substring(19) + ' [1 17]' } |
        Set-Content -Path $ini -Encoding Ascii
    Invoke-AsSystem "regini.exe `"$ini`""
    Invoke-AsSystem "reg delete `"HKLM\$Sub`" /f"
    Remove-Item $list, $ini -Force -ErrorAction SilentlyContinue

    if (-not (Test-RegKey $Sub)) { Write-Host "  Removed (after permission reset) $Sub" -ForegroundColor Green }
    else { Write-Host "  FAILED $Sub" -ForegroundColor Red }
}

function Remove-RegValue([string]$Sub, [string]$Value) {
    & reg.exe query "HKLM\$Sub" /v $Value 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return }
    & reg.exe delete "HKLM\$Sub" /v $Value /f 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0 -and $HavePsExec) { Invoke-AsSystem "reg delete `"HKLM\$Sub`" /v $Value /f" }
    & reg.exe query "HKLM\$Sub" /v $Value 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host "  Removed value $Sub\$Value" -ForegroundColor Green }
    else { Write-Host "  FAILED value $Sub\$Value" -ForegroundColor Red }
}

# ---------------- BACKUP ----------------
Write-Host "Backing up..." -ForegroundColor Yellow
$Exports = @{
    Enrollments     = 'SOFTWARE\Microsoft\Enrollments'
    OMADM           = 'SOFTWARE\Microsoft\Provisioning\OMADM'
    Tracked         = 'SOFTWARE\Microsoft\EnterpriseResourceManager\Tracked'
    PolicyProviders = 'SOFTWARE\Microsoft\PolicyManager\Providers'
    AdmxInstalled   = 'SOFTWARE\Microsoft\PolicyManager\AdmxInstalled'
    IME             = 'SOFTWARE\Microsoft\IntuneManagementExtension'
    CloudDomainJoin = 'SYSTEM\CurrentControlSet\Control\CloudDomainJoin'
}
foreach ($k in $Exports.Keys) {
    & reg.exe export "HKLM\$($Exports[$k])" "$BackupPath\$k.reg" /y 2>&1 | Out-Null
}
$Certs = @(Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object {
    $_.Issuer -match 'Microsoft Intune MDM Device CA|SC_Online_Issuing|MS-Organization-Access|MS-Organization-P2P' })
New-Item -ItemType Directory "$BackupPath\Certificates" -Force | Out-Null
foreach ($c in $Certs) {
    Export-Certificate -Cert $c -FilePath "$BackupPath\Certificates\$($c.Thumbprint).cer" -Force -ErrorAction SilentlyContinue | Out-Null
}
Write-Host "Backup: $BackupPath" -ForegroundColor Green
Write-Host ""

# ---------------- STOP INTUNE ----------------
Get-Service IntuneManagementExtension, dmwappushservice -ErrorAction SilentlyContinue | Stop-Service -Force -ErrorAction SilentlyContinue
Get-Process -Name AgentExecutor, Microsoft.Management.Services.IntuneWindowsAgent -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

# ---------------- LEAVE ENTRA AND DOMAIN ----------------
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

# ---------------- FIND MDM ENROLLMENT IDS (keep built-in Windows ones) ----------------
Write-Host "Locating MDM enrollment IDs..." -ForegroundColor Yellow
$Guid = '^\{?[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\}?$'

$BuiltIn = @()
$Cand    = @()
foreach ($e in @(Get-ChildItem HKLM:\SOFTWARE\Microsoft\Enrollments -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match $Guid })) {
    $prov = (Get-ItemProperty -Path $e.PSPath -ErrorAction SilentlyContinue).ProviderID
    if ($prov -eq 'MS DM Server') { $Cand += $e.PSChildName } else { $BuiltIn += $e.PSChildName.ToUpper() }
}
$cur = (Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger -ErrorAction SilentlyContinue).CurrentEnrollmentId
if ($cur) { $Cand += $cur }
foreach ($p in 'Provisioning\OMADM\Accounts','Provisioning\OMADM\Sessions','Provisioning\OMADM\Logger',
               'EnterpriseResourceManager\Tracked','PolicyManager\Providers','PolicyManager\AdmxInstalled','Enrollments\Status') {
    $Cand += @(Get-ChildItem "HKLM:\SOFTWARE\Microsoft\$p" -ErrorAction SilentlyContinue |
               Where-Object { $_.PSChildName -match $Guid } | ForEach-Object { $_.PSChildName })
}
$EnrollIds = @($Cand | ForEach-Object { $_.Trim('{','}').ToUpper() } | Sort-Object -Unique | Where-Object { $BuiltIn -notcontains $_ })
Write-Host "  MDM IDs: $(if ($EnrollIds.Count) { $EnrollIds -join ', ' } else { 'none' })" -ForegroundColor Cyan

# ---------------- REMOVE TASKS AND REGISTRY ----------------
Write-Host "Removing EnterpriseMgmt tasks..." -ForegroundColor Yellow
$mgmtTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -like '\Microsoft\Windows\EnterpriseMgmt\*' })
foreach ($t in $mgmtTasks) {
    $folderId = $t.TaskPath.Split('\')[4]
    if ($folderId -and $BuiltIn -contains $folderId.ToUpper()) { continue }
    try { Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
          Write-Host "  Removed task $($t.TaskPath)$($t.TaskName)" -ForegroundColor Green }
    catch { Write-Host "  Task removal failed $($t.TaskPath)$($t.TaskName)" -ForegroundColor Red }
}
foreach ($id in $EnrollIds) {
    $dir = "C:\Windows\System32\Tasks\Microsoft\Windows\EnterpriseMgmt\$id"
    if (Test-Path $dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($mgmtTasks.Count -eq 0) { Write-Host "  No EnterpriseMgmt tasks" -ForegroundColor Gray }

Write-Host "Removing MDM registry keys..." -ForegroundColor Yellow
foreach ($id in $EnrollIds) {
    foreach ($p in "Enrollments\$id","Enrollments\Status\$id","Enrollments\Ownership\$id",
                   "EnterpriseResourceManager\Tracked\$id","PolicyManager\AdmxInstalled\$id","PolicyManager\Providers\$id",
                   "Provisioning\OMADM\Accounts\$id","Provisioning\OMADM\Logger\$id","Provisioning\OMADM\Sessions\$id") {
        Remove-RegKey "SOFTWARE\Microsoft\$p"
    }
}
Remove-RegValue 'SOFTWARE\Microsoft\Provisioning\OMADM\Logger'      'CurrentEnrollmentId'
Remove-RegValue 'SOFTWARE\Microsoft\Provisioning\OMADM\MDMDeviceID' 'DeviceClientId'
Remove-RegValue 'SOFTWARE\Microsoft\Enrollments'                    'MmpcEnrollmentFlag'
Remove-RegKey   'SOFTWARE\Microsoft\IntuneManagementExtension'

# ---------------- FILES AND CERTIFICATES ----------------
Remove-Item "C:\ProgramData\Microsoft\IntuneManagementExtension\*" -Recurse -Force -ErrorAction SilentlyContinue
foreach ($c in $Certs) {
    try { Remove-Item -Path "Cert:\LocalMachine\My\$($c.Thumbprint)" -Force -ErrorAction Stop
          Write-Host "  Removed cert $($c.Subject)" -ForegroundColor Green }
    catch { Write-Host "  Cert removal failed $($c.Thumbprint)" -ForegroundColor Red }
}

# ---------------- RE-ENABLE WORKPLACE JOIN TASKS ----------------
Get-ScheduledTask -TaskPath "\Microsoft\Windows\Workplace Join\" -ErrorAction SilentlyContinue |
    Where-Object { $_.State -eq 'Disabled' } |
    ForEach-Object { Enable-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath | Out-Null
                     Write-Host "  Enabled $($_.TaskName)" -ForegroundColor Green }

# ---------------- VERIFY ----------------
Write-Host ""
Write-Host "Post-cleanup state:" -ForegroundColor Cyan
dsregcmd /status | Select-String 'AzureAdJoined|DomainJoined|WorkplaceJoined'
$left = @(Get-ChildItem HKLM:\SOFTWARE\Microsoft\Enrollments -ErrorAction SilentlyContinue | Where-Object {
    $_.PSChildName -match $Guid -and (Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue).ProviderID -eq 'MS DM Server' })
$color = 'Green'; if ($left.Count) { $color = 'Red' }
Write-Host "Remaining MDM enrollments: $($left.Count)" -ForegroundColor $color
$curLeft = (Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Provisioning\OMADM\Logger -ErrorAction SilentlyContinue).CurrentEnrollmentId
if ($curLeft) { Write-Host "CurrentEnrollmentId still present: $curLeft" -ForegroundColor Red }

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