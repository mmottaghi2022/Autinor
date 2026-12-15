#
#  bus-liveness.ps1 -- 0x7E0 versus 0x2A0, back to back, with the dongle's own counters.
#
#  The receive ring treats the two ids DIFFERENTLY when it is full (ican_ring.c:25-39):
#      0x2A0  -> the arriving frame is DROPPED        (ican_ring.c:25-31)
#      other  -> the newest queued frame is REPLACED  (ican_ring.c:36-39)
#  So a full or stalled ring answers 0x7E0 (doctor / NODE ALIVE) while every 0x2A0 (PING, TARGET,
#  UID_LO/HI) disappears. If that asymmetry shows up here, the ring is the culprit and the frame path is
#  fine.
#
#  0x7E0 request form (proto.c:1250): dlc 8, data[0] != 'N', data[2] bit0 = 1, data[3] = floor (0 = all)
#  0x7E0 answer  form:                d0 = 'N', d1 floor, d2 ver major, d3 ver minor, d4 flags, ...
#
param([string] $Com = 'COM4', [int] $Baud = 115200, [int] $Rounds = 3, [string] $Out = 'C:/Temp/live.txt')
$ErrorActionPreference = 'Continue'
$log = New-Object System.Collections.Generic.List[string]
function W([string]$s) { $log.Add($s); $log | Set-Content -LiteralPath $Out -Encoding utf8 }

$sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 60; $sp.WriteTimeout = 1500
$sp.DtrEnable = $false; $sp.RtsEnable = $false
$sp.Open()

$script:rx = ''
function In { try { $script:rx += [string]$sp.ReadExisting() } catch { } }
function Pump([int]$ms) { $t0 = Get-Date; while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) { In; Start-Sleep -Milliseconds 5 } }
function Raw([string]$s) { $sp.Write($s) }
function Frames {
    $f = @()
    while ($true) {
        $m = [regex]::Match($script:rx, 't(7E0|2A1)([0-9A-Fa-f])([0-9A-Fa-f]{2,16})')
        if (-not $m.Success) { break }
        $f += ($m.Groups[1].Value + ' dlc' + $m.Groups[2].Value + ' ' + $m.Groups[3].Value)
        $script:rx = $script:rx.Substring($m.Index + $m.Length)
    }
    return $f
}
function ShowP([string]$label) {
    $script:rx = ''
    Raw "P`r"; Pump 350
    $m = [regex]::Match($script:rx, 'P([0-9A-Fa-f]{21})')
    if ($m.Success) {
        $s = $m.Groups[1].Value
        W ('  ' + $label.PadRight(9) + 'state ' + $s.Substring(0, 1) + ' TEC ' + $s.Substring(1, 2) + ' REC ' + $s.Substring(3, 2) +
           ' buserr ' + $s.Substring(7, 2) + ' txfail ' + $s.Substring(9, 4) +
           ' rxmissed ' + $s.Substring(13, 4) + ' rxoverrun ' + $s.Substring(17, 4))
    } else { W ('  ' + $label.PadRight(9) + 'P -> ' + $script:rx) }
}
function Shot([string]$label, [string]$frame, [int]$ms) {
    $script:rx = ''
    Raw ($frame + "`r"); Pump $ms
    $f = Frames
    W ('  ' + $label.PadRight(14) + '-> ' + $(if ($f.Count) { $f -join ' | ' } else { 'no answer' }))
    return $f
}

W ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  0x7E0 vs 0x2A0 on ' + $Com)
foreach ($c in @('C', 'S6', 'O')) { Raw ($c + "`r"); Pump 220 }
ShowP 'start'

W '  -- passive listen 2 s (does the node transmit anything on its own?)'
$script:rx = ''
Pump 2000
$f = Frames
W ('  listen        -> ' + $(if ($f.Count) { $f -join ' | ' } else { 'no frame on the bus' }))

$alive = 't2A0' + '8' + '0100000000000000'          # PING on 0x2A0
$doc   = 't7E0' + '8' + '0000010000000000'          # NODE ALIVE / doctor on 0x7E0
$unk   = 't2A0' + '8' + 'EE00000000000000'          # unknown opcode on 0x2A0 -> must be NAKed if it arrives

for ($r = 1; $r -le $Rounds; $r++) {
    W ('  -- round ' + $r)
    [void](Shot 'doctor 0x7E0' $doc   1200)
    [void](Shot 'opcode 0xEE'  $unk   1200)          # transport test: frame arrives -> NAK 1/1
    [void](Shot 'PING   0x2A0' $alive 1200)          # handler test: frame arrives -> status 2
}

ShowP 'end'
Raw "C`r"; Pump 150
try { $sp.Close() } catch { }
