#
#  flush-probe.ps1 -- the dongle delivers answers late/duplicated; does the ACCEPT arrive on a flush?
#
#  Measured 2026-11-29 on COM4: a frame's answer consistently appears in the window of the NEXT write, and
#  duplicated. If that also applies to the session ACCEPT, then the session completes and every host tool so
#  far has been throwing the ACCEPT away (Clear-Acks before the next send).
#
#  Sequence: TARGET -> UID_LO -> UID_HI -> (flush: PING) -> read 4 s with no clearing in between.
#
param([string] $Com = 'COM4', [int] $Baud = 115200,
      [string] $Uid = '92B947543138350141323433', [int] $Sid = 1,
      [int[]] $Gens = @(21000, 15000, 22000, 5000, 30000), [string] $Out = 'C:/Temp/flush.txt')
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
function All {
    $f = @()
    while ($true) {
        $m = [regex]::Match($script:rx, 't(2A1|7E0)([0-9A-Fa-f])([0-9A-Fa-f]{2,16})')
        if (-not $m.Success) { break }
        $f += ($m.Groups[1].Value + ' ' + $m.Groups[2].Value + ' ' + $m.Groups[3].Value)
        $script:rx = $script:rx.Substring($m.Index + $m.Length)
    }
    return $f
}

W ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  flush probe')
foreach ($c in @('C', 'S6', 'O')) { Raw ($c + "`r"); Pump 200 }

$ping = 't2A0' + '8' + '0100000000000000'
$tag  = $Uid.Substring(0, 8)
$sidH = ('{0:X2}' -f ($Sid -band 0x7F))
$lo   = 't2A0' + '8' + '0C' + $Uid.Substring(0, 12) + $sidH
$hi   = 't2A0' + '8' + '0D' + $Uid.Substring(12, 12) + $sidH

foreach ($g in $Gens) {
    $gl = '{0:X2}' -f ($g -band 0xFF); $gh = '{0:X2}' -f (($g -shr 8) -band 0xFF)
    $tgt = 't2A0' + '8' + '0B' + $tag + $sidH + $gl + $gh
    W ('-- gen ' + $g)

    # TARGET, then flush by sending a PING, then read: the answer may only be released by the next write
    $script:rx = ''
    Raw ($tgt + "`r"); Pump 300
    Raw ($ping + "`r"); Pump 900
    $f = All
    W ('   target+flush -> ' + $(if ($f.Count) { $f -join ' | ' } else { 'nothing' }))
    $uid = $false
    foreach ($x in $f) { if ($x -like '2A1*' -and $x.Substring(4, 2) -eq '8B' -and $x.Substring(6, 2) -eq '01') { $uid = $true } }
    if (-not $uid) {
        W '   no SES_UID yet (either not newer, or the answer has not come out)'
        Pump 600
        $f = All
        if ($f.Count) { W ('   late         -> ' + ($f -join ' | ')) }
        continue
    }

    # halves, then flush, then keep reading
    $script:rx = ''
    Raw ($lo + "`r"); Pump 250
    Raw ($hi + "`r"); Pump 250
    Raw ($ping + "`r")                       # the flush
    W '   halves sent + flush, reading 5 s'
    for ($i = 0; $i -lt 10; $i++) {
        Pump 500
        $f = All
        if ($f.Count) { W ('   [' + ($i * 500 + 500) + ' ms] ' + ($f -join ' | ')) }
    }
    break
}

Raw "C`r"; Pump 150
try { $sp.Close() } catch { }
