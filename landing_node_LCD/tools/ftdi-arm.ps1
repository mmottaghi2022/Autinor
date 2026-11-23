#
#  ftdi-arm.ps1 -- find out which FT232 pin the vendor programmer uses for BOOT0 and for RESET.
#
#  Background: the vendor tool (Programmer 1400-08-20) drives those two lines as GPIO through the
#  FTDI D2XX API (bit-bang), which is why nothing of it ever appears on COM5 and why the COM-port
#  DTR/RTS attempts had no effect. This script does the same thing and then brute-forces the wiring:
#
#      CBUS bit-bang : FT_SetBitMode(mask, FT_BITMODE_CBUS_BITBANG) drives CBUS0..3 as GPIO and the
#                      UART keeps working, so we can arm the chip and immediately speak the loader
#                      protocol on the same handle.
#      DTR / RTS     : the classic pair, tried with both polarities.
#
#  For every candidate it pulses the reset line and then sends 0x7F; an answer of 0x79 (ACK) or
#  0x1F (NAK) proves the chip fell into the ROM loader, i.e. that pair is the right one.
#
param([switch]$LeaveArmed)

$p = 'D:\Projects\Autinor\tools\out\ftdi-arm.txt'
$L = @()
function W([string]$s) { $script:L += $s; Add-Content -LiteralPath $p $s }
Set-Content -LiteralPath $p -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))

Add-Type -Namespace Ftdi -Name Native -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wordLen, byte stopBits, byte parity);
[DllImport("ftd2xx.dll")] public static extern int FT_SetTimeouts(IntPtr h, uint rd, uint wr);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Write(IntPtr h, byte[] buf, uint len, out uint written);
[DllImport("ftd2xx.dll")] public static extern int FT_Read(IntPtr h, byte[] buf, uint len, out uint read);
[DllImport("ftd2xx.dll charset=Unicode")] public static extern int FT_GetDeviceInfoDetail(int index, out uint flags, out uint type, out uint id, out uint locId, byte[] serial, byte[] desc, out IntPtr h);
'@

$FT_BITMODE_RESET       = 0x00
$FT_BITMODE_ASYNC       = 0x01
$FT_BITMODE_CBUS        = 0x20
$FT_PARITY_EVEN         = 0x02
$FT_STOP_BITS_1         = 0x00
$FT_BITS_8              = 0x08
$FT_PURGE_RX            = 0x01
$FT_PURGE_TX            = 0x02

# ---- open the first FTDI device ----
# COM5 is an FT232R (VID_0403&PID_6001, driver FTSER2K 2.12.36.20), so the D2XX interface exists.
# List first (non-fatal: a failing list must never stop us trying to open), then just call FT_Open.
$h = [IntPtr]::Zero
$opened = $false
W '--- devices ---'
for ($i = 0; $i -lt 4; $i++) {
    $flags = 0; $type = 0; $id = 0; $loc = 0
    $ser = New-Object byte[] 16
    $des = New-Object byte[] 64
    $hh = [IntPtr]::Zero
    $rc = [Ftdi.Native]::FT_GetDeviceInfoDetail($i, [ref]$flags, [ref]$type, [ref]$id, [ref]$loc, $ser, $des, [ref]$hh)
    if ($rc -ne 0) { W ('  info(' + $i + ') rc=' + $rc); break }
    $desc = ([System.Text.Encoding]::ASCII.GetString($des)).Split([char]0)[0]
    $sn = ([System.Text.Encoding]::ASCII.GetString($ser)).Split([char]0)[0]
    W ('  [' + $i + '] type=' + $type + ' id=0x' + $id.ToString('X8') + ' desc="' + $desc + '" sn="' + $sn + '"')
}
for ($i = 0; $i -lt 4 -and -not $opened; $i++) {
    $hh = [IntPtr]::Zero
    $rc = [Ftdi.Native]::FT_Open($i, [ref]$hh)
    if ($rc -eq 0) {
        $opened = $true
        $h = $hh
        W ('  FT_Open(' + $i + ') OK')
    } else {
        W ('  FT_Open(' + $i + ') rc=' + $rc + $(if ($rc -eq 3) { '  FT_DEVICE_NOT_OPENED - another program (the vendor programmer?) holds the device' } elseif ($rc -eq 2) { '  FT_DEVICE_NOT_FOUND' } else { '' }))
    }
}
if (-not $opened) { W 'RESULT: no FTDI device could be opened - close the vendor programmer and retry'; Get-Content -LiteralPath $p; exit 1 }

[void][Ftdi.Native]::FT_ResetDevice($h)
[void][Ftdi.Native]::FT_SetBaudRate($h, 115200)
[void][Ftdi.Native]::FT_SetDataCharacteristics($h, $FT_BITS_8, $FT_STOP_BITS_1, $FT_PARITY_EVEN)
[void][Ftdi.Native]::FT_SetTimeouts($h, 40, 200)
[void][Ftdi.Native]::FT_Purge($h, ($FT_PURGE_RX -bor $FT_PURGE_TX))

function Probe {
    [void][Ftdi.Native]::FT_Purge($h, ($FT_PURGE_RX -bor $FT_PURGE_TX))
    $tx = [byte[]]@(0x7F)
    $n = 0
    [void][Ftdi.Native]::FT_Write($h, $tx, 1, [ref]$n)
    Start-Sleep -Milliseconds 90
    $rx = New-Object byte[] 8
    $got = 0
    [void][Ftdi.Native]::FT_Read($h, $rx, 8, [ref]$got)
    if ($got -le 0) { return 'silence' }
    return (($rx[0..($got - 1)] | ForEach-Object { '0x{0:X2}' -f $_ }) -join ' ')
}

W '--- baseline (no pin change; if this answers, the chip is already armed) ---'
$base = Probe
W ('  ' + $base)

$armed = $false
$found = ''

# ---- 1) CBUS bit-bang: CBUS0..3 as GPIO, UART stays usable ----
# FT_SetBitMode(mask, FT_BITMODE_CBUS_BITBANG): the low nibble holds the pin states, the high nibble
# the direction - so both conventions are tried (0xF0 = "all four are outputs", 0x00 = "value only").
W '--- 1) CBUS bit-bang search (BOOT0 on one CBUS pin, RESET on another) ---'
$tries = 0
foreach ($dir in 0xF0, 0x00) {
    foreach ($b0 in 0, 1, 2, 3) {
        foreach ($rst in 0, 1, 2, 3) {
            if ($rst -eq $b0) { continue }
            foreach ($lvl in 1, 0) {
                foreach ($idle in 1, 0) {
                    if ($armed) { break }
                    $tries++
                    if (($tries % 16) -eq 0) { W ('  ... ' + $tries + ' combinations tried, still no answer') }
                    $v1 = ($lvl -shl $b0) -bor ($idle -shl $rst)
                    $v2 = ($lvl -shl $b0) -bor (((1 - $idle) -shl $rst))
                    [void][Ftdi.Native]::FT_SetBitMode($h, [byte]($dir -bor $v1), [byte]$FT_BITMODE_CBUS)
                    Start-Sleep -Milliseconds 15
                    [void][Ftdi.Native]::FT_SetBitMode($h, [byte]($dir -bor $v2), [byte]$FT_BITMODE_CBUS)  # pulse reset
                    Start-Sleep -Milliseconds 25
                    [void][Ftdi.Native]::FT_SetBitMode($h, [byte]($dir -bor $v1), [byte]$FT_BITMODE_CBUS)
                    Start-Sleep -Milliseconds 25
                    $r = Probe
                    if ($r -ne 'silence') {
                        $armed = $true
                        $found = ('CBUS  BOOT0=CBUS' + $b0 + ' (level ' + $lvl + '), RESET=CBUS' + $rst + ' (idle ' + $idle + '), dir=0x' + $dir.ToString('X2'))
                        W ('  *** ' + $found + '  -> ' + $r)
                    }
                }
            }
        }
    }
}
if (-not $armed) { W '  no CBUS combination armed the chip' }

# ---- 2) DTR / RTS, both polarities ----
if (-not $armed) {
    W '--- 2) DTR / RTS search ---'
    [void][Ftdi.Native]::FT_SetBitMode($h, 0, [byte]$FT_BITMODE_RESET)      # back to plain UART
    Start-Sleep -Milliseconds 60
    foreach ($boot0OnRts in $true, $false) {
        foreach ($blvl in 1, 0) {
            foreach ($ridle in 1, 0) {
                if ($armed) { break }
                # steady BOOT0 level
                if ($boot0OnRts) {
                    if ($blvl -eq 1) { [void][Ftdi.Native]::FT_SetRts($h) } else { [void][Ftdi.Native]::FT_ClrRts($h) }
                } else {
                    if ($blvl -eq 1) { [void][Ftdi.Native]::FT_SetDtr($h) } else { [void][Ftdi.Native]::FT_ClrDtr($h) }
                }
                Start-Sleep -Milliseconds 25
                # pulse the other line as RESET
                if ($boot0OnRts) {
                    if ($ridle -eq 1) { [void][Ftdi.Native]::FT_ClrDtr($h); Start-Sleep -Milliseconds 40; [void][Ftdi.Native]::FT_SetDtr($h) }
                    else { [void][Ftdi.Native]::FT_SetDtr($h); Start-Sleep -Milliseconds 40; [void][Ftdi.Native]::FT_ClrDtr($h) }
                } else {
                    if ($ridle -eq 1) { [void][Ftdi.Native]::FT_ClrRts($h); Start-Sleep -Milliseconds 40; [void][Ftdi.Native]::FT_SetRts($h) }
                    else { [void][Ftdi.Native]::FT_SetRts($h); Start-Sleep -Milliseconds 40; [void][Ftdi.Native]::FT_ClrRts($h) }
                }
                Start-Sleep -Milliseconds 50
                $r = Probe
                if ($r -ne 'silence') {
                    $armed = $true
                    $found = ('DTR/RTS  BOOT0=' + $(if ($boot0OnRts) { 'RTS' } else { 'DTR' }) + ' (level ' + $blvl + '), RESET=' + $(if ($boot0OnRts) { 'DTR' } else { 'RTS' }) + ' (idle ' + $ridle + ')')
                    W ('  *** ' + $found + '  -> ' + $r)
                }
            }
        }
    }
    if (-not $armed) { W '  no DTR/RTS combination armed the chip' }
}

# ---- leave the adapter usable for COM5 ----
if (-not $LeaveArmed) {
    [void][Ftdi.Native]::FT_SetBitMode($h, 0, [byte]$FT_BITMODE_RESET)
}
[void][Ftdi.Native]::FT_Close($h)
W ('RESULT: ' + $(if ($armed) { $found } else { 'the FT232 pins could not arm the chip (CBUS not enabled in the EEPROM, or BOOT0/RESET are not wired to this adapter)' }))
