#
#  rom-dump.ps1 -- read the node's flash out through the ST ROM loader and save it.
#
#      powershell -File tools\rom-dump.ps1 -Port COM5 -Out backup\vendor-firmware.bin
#      ... -Size 0x10000            (64 KB, the whole STM32F103R8 flash)
#
#  READ (0x11) is a read-only command: nothing is erased, nothing is written, the chip keeps running
#  whatever it has. Do this BEFORE the first flash so the original firmware can be restored.
#
param(
    [string]$Port  = 'COM5',
    [string]$Out   = 'D:\Projects\Autinor\landing_node_LCD\firmware\out\vendor-flash-backup.bin',
    [string]$Base  = '0x08000000',
    [string]$Size  = '0x10000',
    [int]$Baud     = 115200,
    [int]$WaitSec  = 20
)

$ErrorActionPreference = 'Stop'
$ACK = 0x79

function Fail([string]$m) { Write-Output ('ERROR: ' + $m); exit 1 }

# [uint32]'0x10000' is 0 in PowerShell, not 65536: parse the prefix explicitly.
function Parse-Addr([string]$s) {
    $s = $s.Trim()
    if ($s -like '0x*' -or $s -like '0X*') { return [uint32][Convert]::ToUInt32($s.Substring(2), 16) }
    return [uint32]$s
}

$baseAddr = Parse-Addr $Base
$imgSize  = Parse-Addr $Size
if ($imgSize -eq 0 -or $imgSize -gt 0x40000) { Fail ('unreasonable size: ' + $Size) }

$sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::Even, 8, [System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 500
$sp.WriteTimeout = 500
$sp.DtrEnable = $false
$sp.RtsEnable = $false
try { $sp.Open() } catch { Fail ('cannot open ' + $Port + ': ' + $_.Exception.Message) }

function Read-N([int]$n, [int]$ms) {
    $buf = New-Object System.Collections.Generic.List[byte]
    $end = (Get-Date).AddMilliseconds($ms)
    while ($buf.Count -lt $n -and (Get-Date) -lt $end) {
        if ($sp.BytesToRead -gt 0) {
            $tmp = New-Object byte[] $sp.BytesToRead
            $got = $sp.Read($tmp, 0, $tmp.Length)
            for ($i = 0; $i -lt $got; $i++) { $buf.Add($tmp[$i]) }
        } else { Start-Sleep -Milliseconds 2 }
    }
    return $buf.ToArray()
}

function Xor4([uint32]$a) {
    return [byte](($a -shr 24) -bxor (($a -shr 16) -band 0xFF) -bxor (($a -shr 8) -band 0xFF) -bxor ($a -band 0xFF))
}

# Throw away whatever is pending. After a sync retry the loader answers the *second* 0x7F with a
# NAK (0x1F); if that byte is left in the buffer it is read as the ACK of the next command and the
# whole sequence desynchronises. That is exactly what broke the first READ.
function Drain([int]$ms) {
    $end = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $end) {
        if ($sp.BytesToRead -gt 0) {
            $t = New-Object byte[] $sp.BytesToRead
            [void]$sp.Read($t, 0, $t.Length)
        }
        Start-Sleep -Milliseconds 5
    }
}

# READ one block of up to 256 bytes, restarting the whole command if any ACK is wrong.
function Read-Block([uint32]$addr, [int]$n) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Drain 30
        $sp.Write([byte[]]@(0x11, 0xEE), 0, 2)
        $a = Read-N 1 400
        if ($a.Count -ne 1 -or $a[0] -ne $ACK) { continue }

        $ab = [byte[]]@((($addr -shr 24) -band 0xFF), (($addr -shr 16) -band 0xFF), (($addr -shr 8) -band 0xFF), ($addr -band 0xFF))
        $sp.Write($ab, 0, 4)
        $sp.Write([byte[]]@(Xor4 $addr), 0, 1)
        $a = Read-N 1 400
        if ($a.Count -ne 1 -or $a[0] -ne $ACK) { continue }

        $nm1 = [byte]($n - 1)
        $sp.Write([byte[]]@($nm1, ([byte]($nm1 -bxor 0xFF))), 0, 2)
        $a = Read-N 1 400
        if ($a.Count -ne 1 -or $a[0] -ne $ACK) { continue }

        $d = Read-N $n 1500
        if ($d.Count -eq $n) { return $d }
    }
    return $null
}

# --- sync: keep trying, so RESET can be pressed while this is running ---
Start-Sleep -Milliseconds 250
$ok = $false
$deadline = (Get-Date).AddSeconds([Math]::Max(5, $WaitSec))
$tries = 0
Write-Output ('waiting up to ' + $WaitSec + ' s for the ROM loader - set BOOT0 high and press RESET now...')
while (-not $ok -and (Get-Date) -lt $deadline) {
    $tries++
    $sp.DiscardInBuffer()
    $sp.Write([byte[]]@(0x7F), 0, 1)
    $r = Read-N 1 300
    if ($r.Count -eq 1 -and $r[0] -eq $ACK) { $ok = $true }
    else {
        # a bare 0x7F is sometimes swallowed while the auto-baud timer settles: send a second one
        $sp.Write([byte[]]@(0x7F), 0, 1)
        $r = Read-N 1 300
        if ($r.Count -eq 1 -and $r[0] -eq $ACK) { $ok = $true }
    }
    if (-not $ok) { Start-Sleep -Milliseconds 250 }
}
if (-not $ok) {
    $sp.Close()
    Fail ('no sync after ' + $tries + ' tries. BOOT0 must be HIGH while RESET is released, TX/RX crossed, GND shared, 8E1.')
}
Write-Output ('synced on ' + $Port + ' at ' + $Baud + ' 8E1 (after ' + $tries + ' tries)')
Drain 120                                    # discard the NAK a sync retry may have left behind
$failed = 0

# --- read in 256-byte blocks ---
$image = New-Object byte[] $imgSize
$got = 0
$addr = $baseAddr
while ($got -lt $imgSize) {
    $n = [Math]::Min(256, $imgSize - $got)
    $d = Read-Block $addr $n
    if ($d -eq $null) {
        $failed++
        if ($failed -gt 6) { $sp.Close(); Fail ('READ keeps failing at 0x' + $addr.ToString('X8') + ' - check the wiring and BOOT0') }
        Write-Output ('  retry block at 0x' + $addr.ToString('X8'))
        continue
    }
    [Array]::Copy($d, 0, $image, $got, $n)
    $got  += $n
    $addr += [uint32]$n
    if (($got % 8192) -eq 0) { Write-Output ('  ' + $got + ' / ' + $imgSize + ' bytes') }
}
$sp.Close()

$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
[IO.File]::WriteAllBytes($Out, $image)

# --- what did we get? ---
$sp0 = [BitConverter]::ToUInt32($image, 0)
$rv  = [BitConverter]::ToUInt32($image, 4)
$blank = ($image | Where-Object { $_ -ne 0xFF } | Select-Object -First 1) -eq $null
Write-Output ('saved ' + $image.Length + ' B to ' + $Out)
Write-Output ('  initial SP    : 0x' + $sp0.ToString('X8') + $(if ($sp0 -ge 0x20000000 -and $sp0 -le 0x20005000) { '  (plausible: in RAM)' } else { '  (<- not a valid vector table)' }))
Write-Output ('  reset vector  : 0x' + $rv.ToString('X8') + $(if ($rv -ge 0x08000000 -and $rv -lt 0x08010000) { '  (plausible: in flash)' } else { '  (<- not a valid vector table)' }))
Write-Output ('  blank (all FF): ' + $blank)
