#
#  ftdi-boot.ps1 -- start the node's APPLICATION (or put it in the ROM loader) the way the VENDOR does it.
#
#      powershell -File tools\ftdi-boot.ps1              (default: -Mode app)
#      powershell -File tools\ftdi-boot.ps1 -Mode loader
#
#  Decompiled from the vendor's own Programmer20-8-1400.exe (tools\out\vendtool.ps1 + ildump.ps1):
#
#      stm32_start_application():  SetDTR(true)   SetRTS(false) sleep 10   SetRTS(true) sleep 20   SetRTS(false)
#      stm32_start_bootloader():   SetDTR(false)  SetRTS(false) sleep 10   SetRTS(true) sleep 20   SetRTS(false) sleep 100
#
#  The ONLY difference is DTR, held for the whole RTS pulse. For an FT232, SetDTR(true) drives the pin
#  LOW. So on this cable:
#
#      DTR  = BOOT0   (pin LOW  = application,  pin HIGH = ST ROM loader)
#      RTS  = RESET   (pulse the pin LOW for 20 ms, then release)
#
#  That is the reverse of what tools\ftdi-arm-now.ps1 had assumed (it treats RTS as BOOT0), which is why
#  arming was flaky and why "reset into the application" kept leaving the chip in the loader.
#
param(
    [ValidateSet('app', 'loader')][string]$Mode = 'app'
)

$repo    = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent   # ...\Autinor
$logPath = Join-Path $repo 'tools\out\ftdi-boot.txt'
New-Item -ItemType Directory -Path (Split-Path $logPath -Parent) -Force | Out-Null
Set-Content -LiteralPath $logPath -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  mode=' + $Mode)
function W([string]$s) { Add-Content -LiteralPath $logPath $s; Write-Host $s }

# ftd2xx.dll: absent without the FTDI CDM driver, and the vendor's copy is 32-bit (see ftdi-dll.ps1,
# which may re-run this script under 32-bit PowerShell before the first FT_* call)
. (Join-Path $PSScriptRoot 'ftdi-dll.ps1') -Caller $PSCommandPath
if ($FtdiDllDir) { W ('ftd2xx.dll: ' + $FtdiDll) }

Add-Type -Namespace FtdiB -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
'@

$h = [IntPtr]::Zero
$rc = [FtdiB.N]::FT_Open(0, [ref]$h)
if ($rc -ne 0) {
    # rc 2 = no FTDI device on this PC; rc 3 = the adapter is open elsewhere (a 64-bit holder denies it)
    $hint = switch ($rc) {
        2 { ' - no FTDI adapter on this PC: plug the PROGRAM lead in' }
        3 { ' - the vendor programmer or another tool holds the adapter' }
        default { '' }
    }
    W ('FT_Open rc=' + $rc + $hint)
    exit 1
}
W 'adapter opened'

# BOOT0 first, and let it settle before the reset pulse starts (the vendor sleeps 10 ms here)
if ($Mode -eq 'loader') {
    [void][FtdiB.N]::FT_ClrDtr($h)          # DTR pin HIGH -> BOOT0 = 1 -> ROM loader
    W 'BOOT0 high (DTR pin high) -> ROM loader'
} else {
    [void][FtdiB.N]::FT_SetDtr($h)          # DTR pin LOW  -> BOOT0 = 0 -> application
    W 'BOOT0 low (DTR pin low) -> application'
}

[void][FtdiB.N]::FT_ClrRts($h)              # RTS pin HIGH: RESET released
Start-Sleep -Milliseconds 10

[void][FtdiB.N]::FT_SetRts($h)              # RTS pin LOW: RESET asserted
Start-Sleep -Milliseconds 20

[void][FtdiB.N]::FT_ClrRts($h)              # RTS pin HIGH: RESET released -> the MCU boots here
W 'reset pulsed (RTS low 20 ms), released'

if ($Mode -eq 'loader') { Start-Sleep -Milliseconds 100 }

# leave the lines in the state the mode wants, then let go
if ($Mode -eq 'loader') { [void][FtdiB.N]::FT_ClrDtr($h) } else { [void][FtdiB.N]::FT_SetDtr($h) }
Start-Sleep -Milliseconds 30
[void][FtdiB.N]::FT_Close($h)

W ('done: the MCU should now be running the ' + $(if ($Mode -eq 'loader') { 'ROM loader (115200 8E1)' } else { 'application (115200 8N1, blue LED: 7 blinks + 3 s)' }))
