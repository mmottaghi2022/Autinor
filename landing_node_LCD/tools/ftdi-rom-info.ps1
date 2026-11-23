#
#  ftdi-rom-info.ps1 -- interrogate the ST ROM loader over D2XX: identity, protocol version and,
#  critically, the readout/write protection state that decides whether 0x31 will ever be accepted.
#
#      powershell -File tools\ftdi-rom-info.ps1 [-Baud 115200] [-Erase]
#
#  Why D2XX and not COM5: the FTDI VCP driver re-initialises the chip when stm32flash opens the port,
#  which drops BOOT0 and the chip boots the application instead of the loader (that is exactly why
#  stm32flash says "Failed to init device" while this probe gets an ACK to 0x7F). Holding the D2XX
#  handle keeps BOOT0/RESET under our control for the whole conversation.
#
#  Command set used here (AN3155):
#      0x00 0xFF  Get         -> N, version, command list
#      0x01 0xFE  GetVersion  -> version, N, option bytes (RDP, WRP..)
#      0x02 0xFD  GetID       -> N, PID
#      0x21 0xDE  ReadOption  -> n, option bytes
#      0x43 0xBC  Erase       (only with -Erase: it is a mass erase, i.e. destructive)
#
param(
    [int]$Baud = 115200,
    [switch]$Erase,
    [switch]$Boot0Low
)

$log = 'D:\Projects\Autinor\tools\out\rom-info.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

Add-Type -Namespace FtdiR -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wl, byte sb, byte par);
[DllImport("ftd2xx.dll")] public static extern int FT_SetTimeouts(IntPtr h, uint rd, uint wr);
[DllImport("ftd2xx.dll")] public static extern int FT_SetLatencyTimer(IntPtr h, byte ms);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
[DllImport("ftd2xx.dll")] public static extern int FT_Write(IntPtr h, byte[] buf, uint len, out uint written);
[DllImport("ftd2xx.dll")] public static extern int FT_Read(IntPtr h, byte[] buf, uint len, out uint read);
'@

$ACK = 0x79
$NAK = 0x1F

$h = [IntPtr]::Zero
$rc = [FtdiR.N]::FT_Open(0, [ref]$h)
if ($rc -ne 0) { W ('RESULT: FT_Open rc=' + $rc + ' - is another tool holding the adapter?'); exit 1 }

[void][FtdiR.N]::FT_ResetDevice($h)
[void][FtdiR.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiR.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiR.N]::FT_SetLatencyTimer($h, 1)
[void][FtdiR.N]::FT_SetBaudRate($h, [uint32]$Baud)
[void][FtdiR.N]::FT_SetDataCharacteristics($h, 8, 0, 2)          # 8 data, 1 stop, EVEN parity

function Send([byte[]]$b) { $w = 0; [void][FtdiR.N]::FT_Write($h, $b, [uint32]$b.Length, [ref]$w) }
function Clean { [void][FtdiR.N]::FT_Purge($h, 3) }
function RxByte([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 1
        $n = 0
        [void][FtdiR.N]::FT_Read($h, $rx, 1, [ref]$n)
        if ($n -ge 1) { return $rx[0] }
    }
    return -1
}
function RxN([int]$count, [int]$ms) {
    $list = New-Object System.Collections.Generic.List[byte]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($list.Count -lt $count -and $sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 64
        $n = 0
        [void][FtdiR.N]::FT_Read($h, $rx, 64, [ref]$n)
        for ($k = 0; $k -lt $n; $k++) { $list.Add($rx[$k]) }
    }
    return , $list.ToArray()
}
function Txt([int]$a) { if ($a -eq $ACK) { 'ACK' } elseif ($a -eq $NAK) { 'NAK' } elseif ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') } }
function Burst([int]$ms) { return , (RxN 256 $ms) }   # whatever arrives in the window, as-is
function Hex([byte[]]$b) { ($b | ForEach-Object { $_.ToString('X2') }) -join ' ' }

# ---- arm: RESET is DTR (pulse low then high); RTS is driven HIGH by default ----
# Driving RTS LOW (FT_ClrRts, what the older tools did) is enough to get the 0x7F/ACK handshake
# but the replies then come back truncated and offset, i.e. half the interface is disabled rather
# than the chip being in the wrong mode. Asserting RTS (HIGH) is the sequence that produced the
# complete, documented answers (0x22 + 11 commands 00 01 02 11 21 31 43 63 73 82 92).
if ($Boot0Low) {
    [void][FtdiR.N]::FT_ClrRts($h)
    W 'arming   : RTS LOW (legacy polarity)'
} else {
    [void][FtdiR.N]::FT_SetRts($h)
    W 'arming   : RTS HIGH (enabled)'
}
Start-Sleep -Milliseconds 40
[void][FtdiR.N]::FT_ClrDtr($h)                                   # RESET asserted
Start-Sleep -Milliseconds 60
[void][FtdiR.N]::FT_SetDtr($h)                                   # RESET released -> loader
Start-Sleep -Milliseconds 120
Clean

# ---- sync ----
$sync = -1
for ($i = 0; $i -lt 12 -and $sync -lt 0; $i++) { Send ([byte[]]@(0x7F)); $b = RxByte 250; if ($b -eq $ACK -or $b -eq $NAK) { $sync = $b } }
W ('sync     : ' + (Txt $sync))
if ($sync -ne $ACK) { W 'RESULT: the loader did not answer - check BOOT0/RESET wiring'; [void][FtdiR.N]::FT_Close($h); exit 1 }

# ---- 0x00 Get: the documented answer is 0x22 followed by 11 commands, ending in a trailing 0x79 ----
Clean
Send ([byte[]]@(0x00, 0xFF))
$b = Burst 500
W ('get      : ' + (Hex $b))

# ---- 0x01 GetVersion: version plus the protection bytes (this is the interesting one) ----
Clean
Send ([byte[]]@(0x01, 0xFE))
$a = RxByte 1000
if ($a -eq $ACK) {
    $r = RxN 2 1000
    if ($r.Length -ge 2) {
        $cnt = $r[1] + 1
        W ('version  : 0x' + $r[0].ToString('X2'))
        if ($cnt -ge 2) {
            $opt = RxN $cnt 1500
            W ('options  : ' + (Hex $opt))
            $rdp = $opt[0]
            $lvl = if ($rdp -eq 0xAA) { '0 (unprotected)' } elseif ($rdp -eq 0xCC) { '1 (writes blocked!)' } elseif ($rdp -eq 0x55) { '2 (permanent)' } else { 'unknown' }
            W ('RDP      : 0x' + $rdp.ToString('X2') + ' = level ' + $lvl)
            if ($opt.Length -ge 3) {
                $wrp = $opt[1] -bor ($opt[2] -shl 8)
                W ('WRP      : 0x' + $wrp.ToString('X4') + '  (0 = none)')
            }
        }
    } else { W 'version  : ACK but no payload' }
} else { W ('version  : ' + (Txt $a)) }

# ---- 0x02 GetID ----
Clean
Send ([byte[]]@(0x02, 0xFD))
$a = RxByte 1000
if ($a -eq $ACK) {
    $r = RxN 1 1000
    if ($r.Length -ge 1) { W ('chip id  : ' + (Hex (RxN ($r[0] + 1) 1500))) }
} else { W ('chip id  : ' + (Txt $a)) }

# ---- 0x21 ReadOption: the same protection from the option-byte side ----
Clean
Send ([byte[]]@(0x21, 0xDE))
$a = RxByte 1000
if ($a -eq $ACK) {
    $r = RxN 1 1000
    if ($r.Length -ge 1) { W ('optbytes : ' + (Hex (RxN ($r[0] + 1) 1500)) + '   (byte0 = RDP: AA = open, CC = level 1)') }
} else { W ('optbytes : ' + (Txt $a)) }

# ---- does the loader accept the write command at all? (no address, no data: nothing is changed) ----
Clean
Send ([byte[]]@(0x31, 0xCE))
W ('0x31 cmd : ' + (Txt (RxByte 1500)))

if ($Erase) {
    Clean
    Send ([byte[]]@(0x43, 0xBC))
    W ('0x43 erase: ' + (Txt (RxByte 30000)))
}

W 'RESULT: info gathered - the chip stays in the loader until the next reset'
[void][FtdiR.N]::FT_Close($h)
