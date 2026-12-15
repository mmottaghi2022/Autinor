#
#  uid-get.ps1 -- read the node's UID off the bus with the V3.1 discovery round.
#
#  proto.h:54-56
#     host -> 0x7E0   d0='I' (0x49), d1=0x00, d2..d3 seed, d4 round, d5 mask lo, d6 flags, d7 mask hi
#     node -> 0x7E0   d0='I', d1=0x81, d2..d7 = uid[0..5]
#     node -> 0x7E0   d0='I', d1=0x82, d2..d5 = uid[6..9], d6 = floor, d7 = flags
#  A mask of 0 means "all slots". The answer is slot-timed (40 ms), so a round needs ~700 ms.
#
param([string] $Com = 'COM4', [int] $Baud = 115200, [int] $Wait = 1400)
$ErrorActionPreference = 'Stop'

$sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 60; $sp.WriteTimeout = 1500
$sp.DtrEnable = $false; $sp.RtsEnable = $false
$sp.Open()

function Vis([string]$s) {
    if (-not $s) { return '(nothing)' }
    return (($s -replace "`a", '\a') -replace "`r", '\r' -replace "`n", '\n')
}
function Grab([int]$ms) {
    $acc = ''
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) {
        try { $acc += [string]$sp.ReadExisting() } catch { }
        Start-Sleep -Milliseconds 20
    }
    return $acc
}
function Shot([string]$label, [string]$frame, [int]$ms) {
    [void](Grab 120)
    if ($frame) { $sp.Write($frame + "`r") }
    $r = Grab $ms
    Write-Host ('  ' + $label.PadRight(24) + '-> ' + (Vis $r))
    return $r
}

$lo = $null; $hi = $null; $floor = $null; $flags = $null

Write-Host '=== UID discovery, 500 kbit/s, COM4'
[void](Shot 'V' 'V' 400)
[void](Shot 'C' 'C' 300)
[void](Shot 'S6' 'S6' 300)
[void](Shot 'O' 'O' 500)
[void](Shot 'P' 'P' 400)

# Several rounds with different seeds: the slot is derived from uid+seed, so a second seed proves the answer
# is the node and not a coincidence of one slot.
$reqs = @(
    @{ name = 'round 0 seed 0';   hex = '490000000000' + '0000' },
    @{ name = 'round 1 seed 1';   hex = '490001000100' + '0000' },
    @{ name = 'round 2 seed 7F';  hex = '4900' + '7F00' + '0200' + '0000' }
)

foreach ($q in $reqs) {
    $r = Shot $q.name ('t7E08' + $q.hex) $Wait
    foreach ($m in [regex]::Matches($r, 't7E0([0-9A-Fa-f])([0-9A-Fa-f]{16})')) {
        $d = $m.Groups[2].Value
        $b = New-Object 'byte[]' 8
        for ($i = 0; $i -lt 8; $i++) { $b[$i] = [Convert]::ToByte($d.Substring($i * 2, 2), 16) }
        if ($b[0] -ne 0x49) { continue }
        if ($b[1] -eq 0x81) {
            $lo = $d.Substring(4, 12)
            Write-Host ('       ANS0 uid[0..5] = ' + $lo)
        } elseif ($b[1] -eq 0x82) {
            $hi = $d.Substring(4, 8)
            $floor = $b[6]; $flags = $b[7]
            Write-Host ('       ANS1 uid[6..9] = ' + $hi + '  floor ' + $floor + '  flags 0x' + ('{0:X2}' -f $flags))
        }
    }
}

Write-Host ''
if ($lo -and $hi) {
    $tag = $hi.Substring(0, 0)  # placeholder, computed below
    $uid10 = $lo + $hi
    # tag = UID_Word(0) = uid[0] | uid[1]<<8 | uid[2]<<16 | uid[3]<<24   (uid.c:38-50)
    $b0 = [Convert]::ToByte($lo.Substring(0, 2), 16); $b1 = [Convert]::ToByte($lo.Substring(2, 2), 16)
    $b2 = [Convert]::ToByte($lo.Substring(4, 2), 16); $b3 = [Convert]::ToByte($lo.Substring(6, 2), 16)
    $tag = [uint32]$b0 -bor ([uint32]$b1 -shl 8) -bor ([uint32]$b2 -shl 16) -bor ([uint32]$b3 -shl 24)
    Write-Host ('UID (10 of 12 bytes, as the bus reports it) = ' + $uid10)
    Write-Host ('TARGET tag  (low 32 bits, LE)                = 0x' + ('{0:X8}' -f $tag))
    Write-Host ('TARGET frame bytes: 0B ' + $uid10.Substring(0, 8) + ' <sid|op<<7> <gen lo> <gen hi>')
    Write-Host ('floor ' + $floor + '  flags 0x' + ('{0:X2}' -f $flags))
} else {
    Write-Host 'no discovery answer parsed'
}

[void](Shot 'P after' 'P' 400)
[void](Shot 'C' 'C' 200)
try { $sp.Close() } catch { }
