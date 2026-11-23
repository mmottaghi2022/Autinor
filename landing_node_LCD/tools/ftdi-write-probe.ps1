#
#  ftdi-write-probe.ps1 -- what block size does this loader accept for 0x31?
#
#  The full flasher always fails at the data phase of a 256-byte page, whatever the checksum. This
#  probe changes ONLY the block size and writes to flash, plus SRAM writes as a control (a real ST
#  loader also accepts a RAM write, so SRAM-ok + flash-NAK means protection, both-NAK means framing).
#  Each attempt logs the three answers separately: write command, address, data.
#
$log = 'D:\Projects\Autinor\tools\out\write-probe.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

$ACK = 0x79
$NAK = 0x1F

Add-Type -Namespace FtdiP -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wl, byte sb, byte par);
[DllImport("ftd2xx.dll")] public static extern int FT_SetTimeouts(IntPtr h, uint rd, uint wr);
[DllImport("ftd2xx.dll")] public static extern int FT_SetLatencyTimer(IntPtr h, byte ms);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Write(IntPtr h, byte[] buf, uint len, out uint written);
[DllImport("ftd2xx.dll")] public static extern int FT_Read(IntPtr h, byte[] buf, uint len, out uint read);
'@

$h = [IntPtr]::Zero
$rc = [FtdiP.N]::FT_Open(0, [ref]$h)
if ($rc -ne 0) { W ('FT_Open rc=' + $rc + ' (busy?)'); exit 1 }
W 'device open'

[void][FtdiP.N]::FT_ResetDevice($h)
[void][FtdiP.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiP.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiP.N]::FT_SetLatencyTimer($h, 1)
[void][FtdiP.N]::FT_SetBaudRate($h, 115200)
[void][FtdiP.N]::FT_SetDataCharacteristics($h, 8, 0, 2)
[void][FtdiP.N]::FT_SetTimeouts($h, 200, 2000)

function Send([byte[]]$b) { $w = 0; [void][FtdiP.N]::FT_Write($h, $b, [uint32]$b.Length, [ref]$w) }
function Clean { [void][FtdiP.N]::FT_Purge($h, 3) }
function RxByte([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 1
        $n = 0
        [void][FtdiP.N]::FT_Read($h, $rx, 1, [ref]$n)
        if ($n -ge 1) { return $rx[0] }
    }
    return -1
}
function Txt([int]$a) { if ($a -eq $ACK) { 'ACK' } elseif ($a -eq $NAK) { 'NAK' } elseif ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') } }
function XorR([byte[]]$b, [int]$from, [int]$count) {
    $x = 0
    for ($k = $from; $k -lt ($from + $count); $k++) { $x = $x -bxor $b[$k] }
    return [byte]$x
}

# ---- arm: BOOT0 = RTS low, RESET = DTR pulse; fall back to the other polarity ----
$sync = -1
foreach ($combo in @(@('RTS-', 'DTR+'), @('DTR-', 'RTS+'))) {
    if ($sync -ge 0) { break }
    if ($combo[0] -eq 'RTS-') {
        [void][FtdiP.N]::FT_ClrRts($h); Start-Sleep -Milliseconds 40
        [void][FtdiP.N]::FT_ClrDtr($h); Start-Sleep -Milliseconds 60
        [void][FtdiP.N]::FT_SetDtr($h)
    } else {
        [void][FtdiP.N]::FT_ClrDtr($h); Start-Sleep -Milliseconds 40
        [void][FtdiP.N]::FT_ClrRts($h); Start-Sleep -Milliseconds 60
        [void][FtdiP.N]::FT_SetRts($h)
    }
    Start-Sleep -Milliseconds 120
    Clean
    for ($i = 0; $i -lt 10 -and $sync -lt 0; $i++) {
        Send ([byte[]]@(0x7F))
        $b = RxByte 250
        if ($b -eq $ACK -or $b -eq $NAK) { $sync = $b; W ('armed with ' + ($combo -join ' ') + ' -> ' + (Txt $b)) }
    }
}
if ($sync -lt 0) { W 'RESULT: cannot get the loader'; [void][FtdiP.N]::FT_Close($h); exit 1 }
Clean



# ---- the size table ----
$cases = @(
    @{ len = 4;   addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 8;   addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 16;  addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 32;  addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 64;  addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 128; addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 256; addr = [uint32]0x08000000; what = 'flash' },
    @{ len = 4;   addr = [uint32]0x20000000; what = 'SRAM ' },
    @{ len = 64;  addr = [uint32]0x20000000; what = 'SRAM ' }
)

W '--- 0x31: command / address / data answers per block size ---'
foreach ($c in $cases) {
    Clean
    Send ([byte[]]@(0x7F)); [void](RxByte 200)      # nudge it back into command mode
    Clean
    Send ([byte[]]@(0x31, 0xCE))
    $a1 = RxByte 2500
    if ($a1 -ne $ACK) { W ('  ' + $c.what + ' ' + $c.len + 'B: write cmd -> ' + (Txt $a1)); continue }

    $ab = [byte[]]@((($c.addr -shr 24) -band 0xFF), (($c.addr -shr 16) -band 0xFF), (($c.addr -shr 8) -band 0xFF), ($c.addr -band 0xFF))
    Send ($ab + [byte[]]@((XorR $ab 0 4)))
    $a2 = RxByte 2500
    if ($a2 -ne $ACK) { W ('  ' + $c.what + ' ' + $c.len + 'B: address -> ' + (Txt $a2)); continue }

    $payload = New-Object byte[] $c.len
    for ($k = 0; $k -lt $c.len; $k++) { $payload[$k] = [byte]($k -band 0xFF) }
    $cks = XorR $payload 0 $c.len
    Send ($payload + [byte[]]@($cks))
    $a3 = RxByte 5000
    W ('  ' + $c.what + ' ' + $c.len + 'B: cmd ACK, addr ACK, data -> ' + (Txt $a3) + '   (cks 0x' + $cks.ToString('X2') + ')')
}

W 'RESULT: probe finished'
[void][FtdiP.N]::FT_Close($h)
