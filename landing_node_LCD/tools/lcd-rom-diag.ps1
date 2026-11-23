#
#  lcd-rom-diag.ps1 -- find out why the STM32 ROM loader refuses ERASE.
#
#      powershell -File tools\lcd-rom-diag.ps1 -Port COM5 [-Unprotect]
#
#  Evidence that shaped this sequence (measured on the real board):
#      0x7F          -> NAK  (already in command mode, sync fine)
#      0x00 (GET)    -> bootloader 0x22, commands 00 01 02 11 21 31 43 63 73 82 92
#      0x43 alone    -> SILENCE (the loader is waiting for the argument byte, not refusing)
#      0x43 BC       -> NAK     <-- every framing refused = signature of WRITE-PROTECTED flash
#
#  So: ask for the protection status first (0x01, non-destructive), report the chip ID (0x02) and do a
#  16-byte read, then -- only with -Unprotect -- clear write protection (0x73) and retry erase (0x43).
#  0x73 touches the option bytes only; it never writes the application area.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200,
    [switch]$Unprotect,
    [int]$WaitSec = 60
)

$ErrorActionPreference = 'Continue'
$f = 'D:\Projects\Autinor\tools\out\rom-diag.txt'
Set-Content -LiteralPath $f -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + ' ' + $Port) -Encoding utf8
$ACK = 0x79
$NAK = 0x1F

$sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::Even, 8, [System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 400
$sp.WriteTimeout = 800
$sp.DtrEnable = $false
$sp.RtsEnable = $false
try { $sp.Open() } catch { Add-Content -LiteralPath $f ('cannot open: ' + $_.Exception.Message); exit 3 }

function Rd([int]$ms) {
    $end = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $end) {
        if ($sp.BytesToRead -gt 0) { return $sp.ReadByte() }
        Start-Sleep -Milliseconds 2
    }
    return -1
}
function Name([int]$b) { if ($b -eq $ACK) { 'ACK' } elseif ($b -eq $NAK) { 'NAK' } elseif ($b -lt 0) { 'silence' } else { '0x' + $b.ToString('X2') } }
function Send([byte[]]$b) { $sp.Write($b, 0, $b.Length); $sp.BaseStream.Flush(); Start-Sleep -Milliseconds 2 }
function Log([string]$s) { Add-Content -LiteralPath $f $s }
function Xor4([uint32]$a) { return [byte](($a -shr 24) -bxor (($a -shr 16) -band 0xFF) -bxor (($a -shr 8) -band 0xFF) -bxor ($a -band 0xFF)) }

# ---- sync (patient: arm the board with the vendor programmer while this waits) ----
$synced = $false
$deadline = (Get-Date).AddSeconds($WaitSec)
Log ('waiting up to ' + $WaitSec + ' s for the loader...')
while (-not $synced -and (Get-Date) -lt $deadline) {
    $sp.DiscardInBuffer()
    Send ([byte[]](0x7F))
    $b = Rd 300
    if ($b -eq $ACK -or $b -eq $NAK) { $synced = $true; Log ('sync  : ' + (Name $b)) }
}
if (-not $synced) { Log 'sync  : silence - the chip is not in the loader'; $sp.Close(); exit 1 }

# ---- 0x01 GET: version + read/write protection status (non-destructive) ----
Log '--- 0x01 Get version + protection status ---'
Send ([byte[]](0x01, 0xFE))
$a = Rd 800
Log ('  reply : ' + (Name $a))
if ($a -eq $ACK) {
    $n = Rd 800
    Log ('  N     : ' + (Name $n) + $(if ($n -ge 0) { '  (' + ($n + 1) + ' byte(s))' } else { '' }))
    $pay = @()
    for ($k = 0; $k -le $n; $k++) { $pay += (Rd 500) }
    Log ('  data  : ' + (($pay | ForEach-Object { ([int]$_).ToString('X2') }) -join ' '))
    if ($pay.Count -ge 1) { $ver = [int]$pay[0]; Log ('  version       : 0x' + $ver.ToString('X2') + '  (' + [math]::Floor($ver / 16) + '.' + ($ver % 16) + ')') }
    if ($pay.Count -ge 2) { $b0 = [int]$pay[1]; Log ('  protection[0] : 0x' + $b0.ToString('X2') + '  ' + $(if ($b0 -eq 0) { 'not read-protected' } else { 'READ PROTECTED' })) }
    if ($pay.Count -ge 3) { $b1 = [int]$pay[2]; Log ('  protection[1] : 0x' + $b1.ToString('X2') + '  ' + $(if ($b1 -eq 0) { 'not write-protected' } else { 'WRITE PROTECTED -> erase refused, needs 0x73' })) }
    Log ('  trailing      : ' + (Name (Rd 500)))
}

# ---- 0x02 GET-ID ----
Log '--- 0x02 Get ID ---'
Send ([byte[]](0x02, 0xFD))
$a = Rd 800
Log ('  reply : ' + (Name $a))
if ($a -eq $ACK) {
    $n = Rd 800
    $pidB = @()
    for ($k = 0; $k -le $n; $k++) { $pidB += (Rd 500) }
    if ($pidB.Count -ge 2) {
        $pid = ([int]$pidB[0] -shl 8) -bor [int]$pidB[1]
        $name = switch ($pid) {
            0x0410 { 'STM32F10x medium density (F103R8/RB, 64-128 KB)' }
            0x0414 { 'STM32F10x high density (F103Rx, 256-512 KB)' }
            default { 'unknown - not a medium-density F103' }
        }
        Log ('  PID   : 0x' + $pid.ToString('X4') + '  ' + $name)
    } else { Log ('  data  : ' + (($pidB | ForEach-Object { ([int]$_).ToString('X2') }) -join ' ')) }
}

# ---- 0x11 READ 16 bytes at 0x08000000 (does the flash answer at all?) ----
Log '--- 0x11 Read 16 B @0x08000000 ---'
$addr = [uint32]0x08000000
Send ([byte[]](0x11, 0xEE))
$a = Rd 800
if ($a -eq $ACK) {
    Send ([byte[]]@((($addr -shr 24) -band 0xFF), (($addr -shr 16) -band 0xFF), (($addr -shr 8) -band 0xFF), ($addr -band 0xFF)) + [byte[]]@((Xor4 $addr)))
    $a = Rd 800
    if ($a -eq $ACK) {
        Send ([byte[]]@(0x0F, 0xF0))
        $a = Rd 800
        if ($a -eq $ACK) {
            $data = @()
            for ($k = 0; $k -lt 16; $k++) { $data += (Rd 500) }
            Log ('  data  : ' + (($data | ForEach-Object { ([int]$_).ToString('X2') }) -join ' '))
        }
    }
}
Log ('  status: ' + (Name $a) + $(if ($a -eq $ACK) { ' (read works)' } else { '' }))

# ---- 0x73 WRITE-UNPROTECT (option bytes only, never the application area) ----
if ($Unprotect) {
    Log '--- 0x73 Write unprotect ---'
    $sp.DiscardInBuffer()
    Send ([byte[]](0x73, 0x8C))
    Log ('  reply : ' + (Name (Rd 3000)))
}

# ---- 0x43 ERASE, byte by byte so the answer is unambiguous ----
Log '--- 0x43 Erase ---'
$erased = $false
$sp.DiscardInBuffer()
Send ([byte[]](0x43, 0xBC))
$a1 = Rd 1500
Log ('  "43 BC"  -> ' + (Name $a1))
if ($a1 -eq $ACK) {
    Send ([byte[]](0xFF, 0x00))
    $a2 = Rd 3000
    Log ('  "FF 00"  -> ' + (Name $a2))
    if ($a2 -eq $ACK) {
        $a3 = Rd 20000
        Log ('  finished -> ' + (Name $a3))
        if ($a3 -eq $ACK) { $erased = $true }
    }
}
if (-not $erased -and $a1 -ne $ACK) {
    Log '  (retry with a clean buffer: "43" then "FF 00")'
    $sp.DiscardInBuffer()
    Send ([byte[]](0x43))
    $b1 = Rd 1500
    Log ('  "43"     -> ' + (Name $b1))
    Send ([byte[]](0xFF, 0x00))
    $b2 = Rd 3000
    Log ('  "FF 00"  -> ' + (Name $b2))
    if ($b2 -eq $ACK) {
        $b3 = Rd 20000
        Log ('  finished -> ' + (Name $b3))
        if ($b3 -eq $ACK) { $erased = $true }
    }
}
Log ('RESULT: ' + $(if ($erased) { 'ERASE ACCEPTED - the flash is blank, a write can proceed' } else { 'erase still refused' }))

$sp.Close()
Log 'done'
