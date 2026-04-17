# ============================================================
# Fix-KubeVirtGuestAgent.ps1
# 1. Removes VMware Tools remnants
# 2. Ensures QEMU-GA is running without --retry-path
# 3. Reboots if VMware services were removed
# Run as Administrator - safe to run multiple times
# ============================================================

$ErrorActionPreference = "SilentlyContinue"
$vmwareServicesRemoved = $false

function Write-Step($m) { Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Write-OK($m)   { Write-Host "  [OK]   $m" -ForegroundColor Green }
function Write-FIX($m)  { Write-Host "  [FIX]  $m" -ForegroundColor Yellow }
function Write-WARN($m) { Write-Host "  [WARN] $m" -ForegroundColor Red }
function Write-SKIP($m) { Write-Host "  [--]   $m" -ForegroundColor Gray }
function Write-INFO($m) { Write-Host "  [INFO] $m" -ForegroundColor White }

# ============================================================
Write-Step "1. Stop and delete VMware services"
# ============================================================
foreach ($svc in @("VMTools","VGAuthService","VM3DService","vmvss","vmstorfl","vstor2")) {
    if (Get-Service $svc -ErrorAction SilentlyContinue) {
        Stop-Service $svc -Force -ErrorAction SilentlyContinue
        sc.exe delete $svc | Out-Null
        $vmwareServicesRemoved = $true
        Write-FIX "Deleted service: $svc"
    } else {
        Write-SKIP "Not present: $svc"
    }
}

# ============================================================
Write-Step "2. Remove VMware registry keys"
# ============================================================
foreach ($path in @(
    "HKLM:\SOFTWARE\VMware, Inc.",
    "HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.",
    "HKLM:\SYSTEM\CurrentControlSet\Services\VMTools",
    "HKLM:\SYSTEM\CurrentControlSet\Services\VGAuthService",
    "HKLM:\SYSTEM\CurrentControlSet\Services\VM3DService"
)) {
    if (Test-Path $path) {
        Remove-Item $path -Recurse -Force -ErrorAction SilentlyContinue
        $vmwareServicesRemoved = $true
        Write-FIX "Removed: $path"
    } else {
        Write-SKIP "Not present: $path"
    }
}

# ============================================================
Write-Step "3. Remove VMware from Add/Remove Programs"
# ============================================================
foreach ($base in @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
)) {
    Get-ChildItem $base -ErrorAction SilentlyContinue |
        Where-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DisplayName -like "*VMware*" } |
        ForEach-Object {
            Remove-Item $_.PSPath -Recurse -Force -ErrorAction SilentlyContinue
            $vmwareServicesRemoved = $true
            Write-FIX "Removed uninstall entry: $($_.PSPath)"
        }
}

$rem = Get-Service | Where-Object { $_.DisplayName -like "*VMware*" }
if ($rem) {
    Write-WARN "VMware services still present - will clear on reboot:"
    $rem | ForEach-Object { Write-Host "         $($_.Name) - $($_.Status)" -ForegroundColor Red }
} else {
    Write-OK "No VMware services remaining"
}

# ============================================================
Write-Step "4. Verify QEMU-GA is installed"
# ============================================================
$qemuSvc = Get-Service "QEMU-GA" -ErrorAction SilentlyContinue
if (-not $qemuSvc) {
    Write-WARN "QEMU-GA not found - not installed!"
    Write-Host "         Download: https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/latest-virtio/virtio-win-guest-tools.exe" -ForegroundColor Yellow
    exit 1
}
Write-OK "QEMU-GA service exists"

# ============================================================
Write-Step "5. Check and fix QEMU-GA ImagePath (remove --retry-path)"
# ============================================================
$currentPath = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\QEMU-GA").ImagePath
Write-INFO "Current ImagePath: $currentPath"

if ($currentPath -like "*--retry-path*") {
    Write-FIX "--retry-path detected - fixing..."

    $proc = Get-WmiObject Win32_Process -Filter "name='qemu-ga.exe'"
    if ($proc) {
        $proc.Terminate() | Out-Null
        Write-FIX "Terminated qemu-ga.exe (PID $($proc.ProcessId))"
        Start-Sleep -Seconds 3
    }

    $exePath = if (Test-Path "C:\Program Files\QEMU-GA\qemu-ga.exe") {
        "C:\Program Files\QEMU-GA\qemu-ga.exe"
    } elseif (Test-Path "C:\Program Files\Qemu-ga\qemu-ga.exe") {
        "C:\Program Files\Qemu-ga\qemu-ga.exe"
    } else {
        ($currentPath -split '"')[1]
    }

    $cleanPath = "`"$exePath`" -d"
    Set-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\QEMU-GA" -Name "ImagePath" -Value $cleanPath
    Write-FIX "ImagePath updated to: $cleanPath"
} else {
    Write-OK "ImagePath already clean - no --retry-path present"
}

# ============================================================
Write-Step "6. Start QEMU-GA and verify"
# ============================================================
Start-Service "QEMU-GA" -ErrorAction SilentlyContinue
Start-Sleep -Seconds 3

$finalSvc  = Get-Service "QEMU-GA"
$finalPath = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\QEMU-GA").ImagePath
$exeFile   = ($finalPath -split '"')[1]
$version   = if (Test-Path $exeFile) { (Get-Item $exeFile).VersionInfo.FileVersion } else { "unknown" }

if ($finalSvc.Status -eq "Running") {
    Write-OK "QEMU-GA is Running"
} else {
    Write-WARN "QEMU-GA status: $($finalSvc.Status)"
}
Write-INFO "ImagePath : $finalPath"
Write-INFO "Version   : $version"

# ============================================================
Write-Step "7. Verify VirtIO Serial driver"
# ============================================================
$vs = Get-PnpDevice | Where-Object { $_.FriendlyName -like "*VirtIO Serial*" }
if ($vs -and $vs.Status -eq "OK") {
    Write-OK "VirtIO Serial Driver: OK"
} else {
    Write-WARN "VirtIO Serial Driver not found or not OK"
    Write-INFO "QEMU-GA cannot report IPs without this device"
}

# ============================================================
Write-Step "8. Network summary"
# ============================================================
Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notlike "127.*" } |
    ForEach-Object { Write-INFO "$($_.InterfaceAlias): $($_.IPAddress)/$($_.PrefixLength)" }

# ============================================================
Write-Step "9. Reboot decision"
# ============================================================
if ($vmwareServicesRemoved) {
    Write-WARN "VMware remnants were removed - reboot required to unload VMware kernel drivers"
    Write-Host "  Rebooting in 30 seconds - Ctrl+C to cancel..." -ForegroundColor Yellow
    Start-Sleep -Seconds 30
    Restart-Computer -Force
} else {
    Write-OK "No VMware remnants found - reboot not required"
    Write-INFO "Verify in OpenShift: oc get vmi -n cet <vmname> -o jsonpath='{.status.interfaces}'"
}
