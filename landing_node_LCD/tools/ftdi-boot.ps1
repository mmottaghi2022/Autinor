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
#  The ONLY difference is DTR, held for the whole RTS pulse. For an FT232, FT_SetDtr() drives the pin
#  LOW and FT_ClrDtr() releases it HIGH. Measured on this lead (ftdi-flash.ps1 discovers the same mapping
#  and prints "armed with BOOT0=DTR level 0"):
#
#      DTR asserted (pin LOW)  = BOOT0 HIGH = ST ROM loader
#      DTR released (pin HIGH) = BOOT0 LOW  = application
#      RTS asserted (pin LOW)  = RESET asserted (pulse it to restart the MCU)
#
#  The first version of this file had DTR inverted, so "-Mode app" left the node in the loader: no console,
#  no CAN, and it looked exactly like a bad flash.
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
#
# POLARITY - decoded from tools\ftdi-flash.ps1, which discovers it at run time and prints
# "armed with BOOT0=DTR level 0, RESET=RTS idle 0". That code drives BOOT0 with FT_ClrDtr for level 0, i.e.
#
#      DTR RELEASED (pin HIGH) = BOOT0 HIGH = ST ROM loader
#      DTR ASSERTED (pin LOW)  = BOOT0 LOW  = application
#      RTS asserted = RESET pulsed
#
# (FT_SetDtr asserts DTR -> pin LOW on an FT232.) Verifying this the other way round parks the node in the
# loader: silent console at 921600, silent bus, and it looks exactly like a bad flash.
if ($Mode -eq 'loader') {
    [void][FtdiB.N]::FT_ClrDtr($h)          # DTR released (pin HIGH) -> BOOT0 = 1 -> ROM loader
    W 'BOOT0 high (DTR released) -> ROM loader'
} else {
    [void][FtdiB.N]::FT_SetDtr($h)          # DTR asserted (pin LOW) -> BOOT0 = 0 -> application
    W 'BOOT0 low (DTR asserted) -> application'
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
