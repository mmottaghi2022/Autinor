#
#  ftdi-arm-now.ps1 -- put the target into the ST ROM loader and let go of the adapter.
#
#  The PROGRAM header is GND, VUSB, RXD, TXD, BOOT0, RESET (docs\lcd-node-flashing.md). BOOT0 = 1
#  while RESET is released selects the system-memory (ROM) loader. On this cable the two lines are
#  the FT232's modem outputs - brute-forced by tools\ftdi-arm.ps1:
#
#      BOOT0 = RTS, driven LOW      (FT_ClrRts)
#      RESET = DTR, pulsed LOW 40 ms then HIGH, idle HIGH
#
#  BOOT0 is only sampled at reset, so once the chip is in the loader the handle can be closed and
#  BOOT0 allowed to fall again - the chip STAYS in the loader until the next reset. That lets the
#  proven COM5 protocol (tools\lcd-flash-romloader.ps1) do the actual programming with clean reads.
#
param([switch]$Release)
$p = 'D:\Projects\Autinor\tools\out\ftdi-arm-now.txt'
Set-Content -LiteralPath $p -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))

Add-Type -Namespace FtdiA -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wl, byte sb, byte par);
[DllImport("ftd2xx.dll")] public static extern int FT_SetTimeouts(IntPtr h, uint rd, uint wr);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
[DllImport("ftd2xx.dll")] public static extern int FT_Write(IntPtr h, byte[] buf, uint len, out uint written);
[DllImport("ftd2xx.dll")] public static extern int FT_Read(IntPtr h, byte[] buf, uint len, out uint read);
'@

$h = [IntPtr]::Zero
$rc = [FtdiA.N]::FT_Open(0, [ref]$h)
if ($rc -ne 0) { Add-Content -LiteralPath $p -Value ('FT_Open rc=' + $rc + ' - close the vendor programmer first'); exit 1 }
Add-Content -LiteralPath $p -Value 'opened'

[void][FtdiA.N]::FT_ResetDevice($h)
[void][FtdiA.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiA.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiA.N]::FT_SetBaudRate($h, 115200)
[void][FtdiA.N]::FT_SetDataCharacteristics($h, 8, 0, 2)
[void][FtdiA.N]::FT_SetTimeouts($h, 60, 500)
[void][FtdiA.N]::FT_Purge($h, 3)

# Put both modem lines back to idle and reset the board so the APPLICATION runs: BOOT0 low, RESET
# asserted for ~30 ms and then released. This exists because a failed arming sweep used to end on
# whatever the last combination left, and one of those holds NRST asserted - the board is then silent
# to every protocol, which looks exactly like a dead/frozen node ("it answered a minute ago").
function Restore-Lines {
    [void][FtdiA.N]::FT_SetRts($h)          # BOOT0 = 0 -> normal boot
    Start-Sleep -Milliseconds 20
    [void][FtdiA.N]::FT_SetDtr($h)          # assert RESET
    Start-Sleep -Milliseconds 30
    [void][FtdiA.N]::FT_ClrDtr($h)          # release -> the application starts
    Start-Sleep -Milliseconds 30
    [void][FtdiA.N]::FT_Purge($h, 3)
}

if ($Release) {
    # No probing, no arming - just get a stranded board running again.
    Restore-Lines
    Add-Content -LiteralPath $p -Value 'released: BOOT0 low, RESET released, board reset into the application'
    [void][FtdiA.N]::FT_Close($h)
    exit 0
}

# BOOT0 and RESET are two dedicated pins on the PROGRAM header (schematic: BOOT0 = MCU pin 60 with a
# 10k pull-down, RESET = NRST pin 7 with a 10k pull-up) and on this cable they are RTS and DTR.
#
# Arming is now VERIFIED instead of assumed: after the pulse we send 0x7F on the same handle and look
# for the loader's ACK. Only a combination that actually answers is left in place - and if the first
# one does not answer, the opposite polarity of both lines is tried once, because "deasserted" on an
# FT232R is the pin HIGH and it is easy to be inverted by one step. This is what makes the later
# stm32flash run reliable: the chip is known to be in the loader before the handle is closed.
function Write-Bytes([byte[]]$b) { $w = 0; [void][FtdiA.N]::FT_Write($h, $b, [uint32]$b.Length, [ref]$w) }
function Read-Byte([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 1
        $n = 0
        [void][FtdiA.N]::FT_Read($h, $rx, 1, [ref]$n)
        if ($n -ge 1) { return $rx[0] }
    }
    return -1
}

function Arm([bool]$rtsHigh, [bool]$resetLowFirst) {
    if ($rtsHigh) { [void][FtdiA.N]::FT_ClrRts($h) } else { [void][FtdiA.N]::FT_SetRts($h) }   # BOOT0
    Start-Sleep -Milliseconds 40
    if ($resetLowFirst) { [void][FtdiA.N]::FT_ClrDtr($h) } else { [void][FtdiA.N]::FT_SetDtr($h) }
    Start-Sleep -Milliseconds 60
    if ($resetLowFirst) { [void][FtdiA.N]::FT_SetDtr($h) } else { [void][FtdiA.N]::FT_ClrDtr($h) }
    Start-Sleep -Milliseconds 120
    [void][FtdiA.N]::FT_Purge($h, 3)
}

function ProbeLoader([int]$tries = 8) {
    for ($i = 0; $i -lt $tries; $i++) {
        Write-Bytes ([byte[]]@(0x7F))
        $b = Read-Byte 200
        if ($b -eq 0x79 -or $b -eq 0x1F) { return $b }
    }
    return -1
}

$winner = $null
# The winning order is tried first: BOOT0 via FT_ClrRts (pin HIGH = BOOT0 = 1), then the RESET pulse as
# SetDtr -> ClrDtr (assert, then release and leave it released). Verified on the board 2026-11-08.
foreach ($combo in @(@($true, $false), @($true, $true), @($false, $false), @($false, $true))) {
    $rtsHigh = $combo[0]; $resetLow = $combo[1]
    Arm $rtsHigh $resetLow
    $r = ProbeLoader 8
    $label = 'RTS=' + $(if ($rtsHigh) { 'ClrRts' } else { 'SetRts' }) + ', DTR ' + $(if ($resetLow) { 'ClrDtr->SetDtr' } else { 'SetDtr->ClrDtr' })
    if ($r -eq 0x79 -or $r -eq 0x1F) {
        Add-Content -LiteralPath $p -Value ('armed: ' + $label + '  -> loader answered ' + $(if ($r -eq 0x79) { 'ACK' } else { 'NAK' }))
        $winner = $label
        break
    }
    Add-Content -LiteralPath $p -Value ('tried: ' + $label + '  -> no answer')
}

if (-not $winner) {
    Restore-Lines
    Add-Content -LiteralPath $p -Value 'sync: silence - the loader never answered, arming FAILED'
    Add-Content -LiteralPath $p -Value 'lines restored: BOOT0 low, RESET released, board reset into the application'
    Add-Content -LiteralPath $p -Value 'note: if no polarity answers, BOOT0 is probably not wired on this lead - set the BOOT0 jumper, power-cycle, then flash with -NoArm'
} else {
    Add-Content -LiteralPath $p -Value ('sync: ' + $(if ($r -eq 0x79) { 'ACK' } else { 'NAK' }) + ' (verified in the loader)')
    Add-Content -LiteralPath $p -Value 'adapter released; the chip stays in the loader until the next reset'
}

[void][FtdiA.N]::FT_Close($h)
if (-not $winner) { exit 1 }
