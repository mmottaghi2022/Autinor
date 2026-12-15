#
#  half-probe.ps1 -- is the node alive at the instant the UID halves arrive?
#
#  Interleaves a PING between the two halves. A PING answer proves, at that same instant, that the
#  transport and the main loop are working; if the PING is answered and the half is not, the loss cannot
#  be "the queue was full" or "the node was busy" - it is specific to those two frames.
#
#    TARGET -> SES_UID
#    PING   -> IDENT            (node alive)
#    UID_LO -> (no answer by design; a half alone never answers)
#    PING   -> IDENT            (node alive AFTER the half)
#    UID_HI -> ACCEPT or SES_UID_BAD or silence
#    PING   -> IDENT
#
param([string] $Com = 'COM4', [int] $Baud = 115200,
      [string] $Uid = '92B947543138350141323433', [int] $Sid = 1,
      [int] $Gen = 54613, [int] $GapMs = 400, [string] $Out = 'C:/Temp/half.txt')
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
function Take {
    $o = @()
    while ($true) {
        $m = [regex]::Match($script:rx, 't2A1[0-9A-Fa-f]([0-9A-Fa-f]{16})')
        if (-not $m.Success) { break }
        $h = $m.Groups[1].Value
        $o += [pscustomobject]@{ status = [Convert]::ToInt32($h.Substring(0, 2), 16); detail = [Convert]::ToInt32($h.Substring(2, 2), 16) }
        $script:rx = $script:rx.Substring($m.Index + $m.Length)
    }
    return $o
}
function Vis([string]$s) { if (-not $s) { return '(nothing)' } return (($s -replace "`a", '\a') -replace "`r", '\r') }

# The dongle's own TWAI counters: P<state><TEC><REC><arb><buserr><txfail4><rxmissed4><rxoverrun4>
#   state 0 = running; TEC climbing means the STM32 stopped acknowledging; rxmissed/rxoverrun are the
#   dongle's own receive losses toward the host.
function ShowP([string]$label) {
    $script:rx = ''
    Raw "P`r"
    Pump 350
    $m = [regex]::Match($script:rx, 'P([0-9A-Fa-f]{21})')
    if ($m.Success) {
        $s = $m.Groups[1].Value
        W ('  ' + $label.PadRight(10) + 'state ' + $s.Substring(0, 1) + '  TEC ' + $s.Substring(1, 2) + '  REC ' + $s.Substring(3, 2) +
           '  arb ' + $s.Substring(5, 2) + '  buserr ' + $s.Substring(7, 2) +
           '  txfail ' + $s.Substring(9, 4) + '  rxmissed ' + $s.Substring(13, 4) + '  rxoverrun ' + $s.Substring(17, 4))
    } else {
        W ('  ' + $label.PadRight(10) + 'P -> ' + (Vis $script:rx))
    }
}

W ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  half probe, gen ' + $Gen + ', gap ' + $GapMs + ' ms')
foreach ($c in @('C', 'S6', 'O')) { Raw ($c + "`r"); Pump 220 }
ShowP 'start'

# helper: send one frame, report what came back
function Step([string]$label, [string]$frame, [int]$wait) {
    $script:rx = ''
    Raw ($frame + "`r")
    Pump $wait
    $acks = Take
    $desc = if ($acks.Count) { ($acks | ForEach-Object { 'status ' + $_.status + ' detail ' + $_.detail }) -join ' | ' } else { 'no answer' }
    W ('  ' + $label.PadRight(10) + '-> ' + $desc + '   [echo ' + (Vis $script:rx) + ']')
    return $acks
}

$ping  = 't2A0' + '8' + '0100000000000000'
$tag   = $Uid.Substring(0, 8)
$sidH  = ('{0:X2}' -f ($Sid -band 0x7F))
$gl    = '{0:X2}' -f ($Gen -band 0xFF); $gh = '{0:X2}' -f (($Gen -shr 8) -band 0xFF)
$tgt   = 't2A0' + '8' + '0B' + $tag + $sidH + $gl + $gh
$lo    = 't2A0' + '8' + '0C' + $Uid.Substring(0, 12) + $sidH
$hi    = 't2A0' + '8' + '0D' + $Uid.Substring(12, 12) + $sidH

[void](Step 'PING'   $ping 600)

# TARGET with retries, and two candidate generations: both are "newer" for every possible stored value in
# [43691, 54612], which is the window the bench evidence allows.
$got = $false
foreach ($g in @($Gen, 1000)) {
    $gl = '{0:X2}' -f ($g -band 0xFF); $gh = '{0:X2}' -f (($g -shr 8) -band 0xFF)
    $tgt = 't2A0' + '8' + '0B' + $tag + $sidH + $gl + $gh
    for ($t = 1; $t -le 3 -and -not $got; $t++) {
        $a = Step ("TARGET " + $g + "/" + $t) $tgt 900
        if ($a | Where-Object { $_.status -eq 0x8B -and $_.detail -eq 1 }) { $got = $true; W ('  using gen ' + $g) }
        else { Pump 150 }
    }
    if ($got) { break }
}
if (-not $got) { W '  no SES_UID from any generation - stopping'; exit 4 }
ShowP 'post-tgt'

[void](Step 'PING'   $ping $GapMs)
[void](Step 'UID_LO' $lo   $GapMs)
[void](Step 'PING'   $ping $GapMs)
$b = Step 'UID_HI' $hi   6000
ShowP 'post-half'
[void](Step 'PING'   $ping 800)

if ($b) { foreach ($x in @($b)) { if ($x.status -eq 0x8B -and $x.detail -eq 0) { $ok = $true } ; if ($x.status -eq 0x8B) { $ses = $x.detail } } }
if ($ok) { W '  RESULT: ACCEPT (8B 00) - the pair completed' }
elseif ($ses -ne $null) { W ('  RESULT: session answer, detail ' + $ses + ' - not ACCEPT') }
else { W '  RESULT: UID_HI unanswered - compare with the PINGs above' }

Raw "C`r"; Pump 150
try { $sp.Close() } catch { }
