# Installs libusb0 ONLY as an UpperFilter on connected Apple mobile USB devices
# (VID_05AC, PID 0x1290..0x12AF) so Apple usbmuxd keeps working alongside fast charge.
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 0
}

if (-not (Test-Path 'C:\Windows\System32\drivers\libusb0.sys')) {
    Write-Error 'libusb0.sys not found in System32\drivers.'
    exit 1
}

$devs = Get-PnpDevice -PresentOnly | Where-Object {
    $_.InstanceId -match '^USB\\VID_05AC&PID_(12[9A][0-9A-F])\\' -and $_.InstanceId -notmatch '&MI_'
}

$changed = 0
foreach ($d in $devs) {
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)"
    if (-not (Test-Path $regPath)) { continue }
    $cur = (Get-ItemProperty -Path $regPath -Name 'UpperFilters' -ErrorAction SilentlyContinue).UpperFilters
    $list = @()
    if ($cur) { $list = @($cur) }
    if ($list -notcontains 'libusb0') {
        $list += 'libusb0'
        Set-ItemProperty -Path $regPath -Name 'UpperFilters' -Type MultiString -Value $list
        Write-Host "Added libusb0 UpperFilter to $($d.InstanceId)"
        pnputil /restart-device "$($d.InstanceId)" | Out-Null
        $changed++
    } else {
        Write-Host "Already filtered: $($d.InstanceId)"
    }
}
Write-Host "Done. Updated devices: $changed"
