#
#  ftdi-write-probe2.ps1 -- test the framing "address, then N-1 + complement, then data".
#
#  Evidence that led here (tools\ftdi-write-probe.ps1): a write to SRAM is refused exactly like a
#  write to flash, for every block size and checksum, so it is not protection and not the size. And
#  every payload we sent began 00 01 02 .. i.e. the loader read the first byte as N-1 = 0 and the
#  second as a bad complement -> NAK. Sending 0xFF 0x00 after the address instead produced SILENCE,
#  which was misread as failure: silence there means "accepted, now send the data".
#
$log = 'D:\Projects\Autinor\tools\out\write-probe2.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

$ACK = 0x79
$NAK = 0x1F

Add-Type -Namespace FtdiQ -Name N -MemberDefinition @'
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
$rc = [FtdiQ.N]::FT_Open(0, [ref]$h)
if ($rc -ne 0) { W ('FT_Open rc=' + $rc); exit 1 }
[void][FtdiQ.N]::FT_ResetDevice($h)
[void][FtdiQ.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiQ.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiQ.N]::FT_SetLatencyTimer($h, 1)
[void][FtdiQ.N]::FT_SetBaudRate($h, 115200)
[void][FtdiQ.N]::FT_SetDataCharacteristics($h, 8, 0, 2)
[void][FtdiQ.N]::FT_SetTimeouts($h, 200, 2000)

function Send([byte[]]$b) { $w = 0; [void][FtdiQ.N]::FT_Write($h, $b, [uint32]$b.Length, [ref]$w) }
function Clean { [void][FtdiQ.N]::FT_Purge($h, 3) }
function RxByte([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 1
        $n = 0
        [void][FtdiQ.N]::FT_Read($h, $rx, 1, [ref]$n)
        if ($n -ge 1) { return $rx[0] }
    }
    return -1
}
function Txt([int]$a) { if ($a -eq $ACK) { 'ACK' } elseif ($a -eq $NAK) { 'NAK' } elseif ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') } }

# arm
[void][FtdiQ.N]::FT_ClrRts($h); Start-Sleep -Milliseconds 40
[void][FtdiQ.N]::FT_ClrDtr($h); Start-Sleep -Milliseconds 60
[void][FtdiQ.N]::FT_SetDtr($h); Start-Sleep -Milliseconds 120
Clean
$sync = -1
for ($i = 0; $i -lt 12 -and $sync -lt 0; $i++) { Send ([byte[]]@(0x7F)); $b = RxByte 250; if ($b -eq $ACK -or $b -eq $NAK) { $sync = $b } }
W ('sync: ' + (Txt $sync))
if ($sync -lt 0) { W 'RESULT: no loader'; exit 1 }
Clean


# ---- attempt A: address, then N-1/complement, then the data ----
# N-1 = 0xFF for 256 bytes, complement = 0x00. SILENCE after the pair is expected, not an error -
# that was the misreading that made the earlier runs give up right there.
function TryWrite([string]$label, [uint32]$addr, [int]$len) {
    Clean
    Send ([byte[]]@(0x7F)); [void](RxByte 200); Clean
    Send ([byte[]]@(0x31, 0xCE))
    $a1 = RxByte 2500
    if ($a1 -ne $ACK) { W ('  ' + $label + ': write cmd -> ' + (Txt $a1)); return }

    $ab = [byte[]]@((($addr -shr 24) -band 0xFF), (($addr -shr 16) -band 0xFF), (($addr -shr 8) -band 0xFF), ($addr -band 0xFF))
    $xc = 0; foreach ($v in $ab) { $xc = $xc -bxor $v }
    Send ($ab + [byte[]]@([byte]$xc))
    $a2 = RxByte 2500
    if ($a2 -ne $ACK) { W ('  ' + $label + ': address -> ' + (Txt $a2)); return }

    $n1 = $len - 1
    Send ([byte[]]@([byte]$n1, [byte]((0xFF - $n1) -band 0xFF)))
    $a3 = RxByte 1200
    W ('  ' + $label + ': length ' + $len + ' -> ' + (Txt $a3) + '   (silence is OK here)')

    $payload = New-Object byte[] $len
    for ($k = 0; $k -lt $len; $k++) { $payload[$k] = [byte](($k + 1) -band 0xFF) }   # non-zero start
    $x = 0; foreach ($b in $payload) { $x = $x -bxor $b }
    Send ($payload + [byte[]]@([byte]$x))
    $a4 = RxByte 6000
    W ('  ' + $label + ': data ' + $len + ' B + cks 0x' + $x.ToString('X2') + ' -> ' + (Txt $a4))
}

W '--- A: address, length pair, data ---'
TryWrite 'flash 256' ([uint32]0x08000000) 256
TryWrite 'sram  256' ([uint32]0x20000000) 256
TryWrite 'flash 16 ' ([uint32]0x08000000) 16

W 'RESULT: probe2 finished'
[void][FtdiQ.N]::FT_Close($h)
