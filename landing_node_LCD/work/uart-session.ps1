#
#  uart-session.ps1 -- open a V3.x session over the UART carrier (COM5 @ 921600, 0xA5 framing).
#
#  Why: over CAN, TARGET is answered (SES_UID) but UID_LO/UID_HI are dropped before they reach the
#  handler - the node's own console prints "target: tag hit, uid halves wanted" and then none of the
#  branches that follow a completed pair. The UID handler has no carrier test (proto.c:980-1021), and
#  session_net_ok() returns true for a UART frame (s_srcCan == 0), so the UART path can tell us whether
#  the 96-bit confirmation works at all.
#
param([string] $Com = 'COM5', [int] $Baud = 921600,
      [string] $Uid = '92B947543138350141323433', [int] $Sid = 1,
      [int[]] $Gens = @(40000, 45000, 50000, 55000, 60000), [string] $Out = 'C:/Temp/usess.txt')
$ErrorActionPreference = 'Continue'

$log = New-Object System.Collections.Generic.List[string]
function W([string]$s) { $log.Add($s); $log | Set-Content -LiteralPath $Out -Encoding utf8 }

$sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 60; $sp.WriteTimeout = 1500
$sp.DtrEnable = $true; $sp.RtsEnable = $false        # BOOT0 low = application
$sp.Open()

function Grab([int]$ms) {
    $acc = New-Object System.Collections.Generic.List[byte]
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) {
        try { $n = $sp.BytesToRead; if ($n -gt 0) { $tmp = New-Object byte[] $n; $k = $sp.Read($tmp, 0, $n); for ($i = 0; $i -lt $k; $i++) { $acc.Add($tmp[$i]) } } } catch { }
        Start-Sleep -Milliseconds 15
    }
    return ,$acc.ToArray()
}
function Send([byte[]]$f) {
    $buf = New-Object 'System.Collections.Generic.List[byte]'
    $buf.Add(0xA5)
    foreach ($b in $f) { $buf.Add($b) }
    $sp.Write($buf.ToArray(), 0, $buf.Count)
}
function Hex([byte[]]$b) { if (-not $b -or $b.Count -eq 0) { return '(nothing)' } return (($b | ForEach-Object { '{0:X2}' -f $_ }) -join ' ') }
# pull the 0xA5-framed answers out of a stream: A5 <8 bytes>. Returned wrapped so that the caller gets an
# ARRAY of 8-byte frames (a bare return would enumerate and hand back a single frame's bytes).
function Frames([byte[]]$b) {
    $out = @()
    if (-not $b -or $b.Count -eq 0) { return ,$out }
    $h = ($b | ForEach-Object { '{0:X2}' -f $_ }) -join ''
    foreach ($m in [regex]::Matches($h, 'A5((?:[0-9A-F]{2}){8})')) {
        $d = $m.Groups[1].Value
        $f = New-Object 'byte[]' 8
        for ($i = 0; $i -lt 8; $i++) { $f[$i] = [Convert]::ToByte($d.Substring($i * 2, 2), 16) }
        $out += ,$f
    }
    return ,$out
}

W ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Com + ' @ ' + $Baud + ' (UART carrier)')
[void](Grab 200)

$tag = @([Convert]::ToByte($Uid.Substring(0, 2), 16), [Convert]::ToByte($Uid.Substring(2, 2), 16),
         [Convert]::ToByte($Uid.Substring(4, 2), 16), [Convert]::ToByte($Uid.Substring(6, 2), 16))
$u = New-Object 'byte[]' 12
for ($i = 0; $i -lt 12; $i++) { $u[$i] = [Convert]::ToByte($Uid.Substring($i * 2, 2), 16) }

foreach ($g in $Gens) {
    $gl = [byte]($g -band 0xFF); $gh = [byte](($g -shr 8) -band 0xFF)
    W ''
    W ('-- TARGET gen ' + $g + ' sid ' + $Sid)
    Send ([byte[]]@(0x0B, $tag[0], $tag[1], $tag[2], $tag[3], [byte]$Sid, $gl, $gh))
    $r = Grab 1200
    W ('   raw  -> ' + (Hex $r))
    $fs = Frames $r
    $ses = $null
    foreach ($f in $fs) { W ('   frame -> ' + (Hex $f)); if ($f[0] -eq 0x8B) { $ses = $f[1] } }
    if ($null -eq $ses) { W '   no STS_SESSION answer'; continue }
    W ('   SES detail ' + $ses)

    # halves, on this carrier
    Send ([byte[]]@(0x0C, $u[0], $u[1], $u[2], $u[3], $u[4], $u[5], [byte]$Sid))
    Start-Sleep -Milliseconds 150
    Send ([byte[]]@(0x0D, $u[6], $u[7], $u[8], $u[9], $u[10], $u[11], [byte]$Sid))
    $r2 = Grab 4000
    W ('   halves raw -> ' + (Hex $r2))
    $done = $false
    foreach ($f in (Frames $r2)) {
        W ('   frame -> ' + (Hex $f))
        if ($f[0] -eq 0x8B) { $done = ($f[1] -eq 0); W ('   SES ' + $f[1] + $(if ($f[1] -eq 0) { ' = ACCEPT' } else { '' })) }
    }

    if ($done) {
        W '   -- BEGIN over UART to prove the session is usable'
        Send ([byte[]]@(0x02, 0x01, 0x59, 0x06, 0xA4, 0xA8, 0xA6, 0x6C))
        $r3 = Grab 2500
        W ('   BEGIN raw -> ' + (Hex $r3))
        foreach ($f in (Frames $r3)) { W ('   frame -> ' + (Hex $f)) }
        Send ([byte[]]@(0x07, [byte]$Sid, 0, 0, 0, 0, 0, 0))     # ABORT, leave the node clean
        [void](Grab 500)
        break
    }
}

try { $sp.Close() } catch { }
