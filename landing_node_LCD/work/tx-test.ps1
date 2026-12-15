#
#  tx-test.ps1 -- why does nothing reach the bus?
#
#  slcan.c:292   if (twai_transmit(&msg, pdMS_TO_TICKS(20)) == ESP_OK) out_ch('\r'); else out_bel();
#  So every 't' frame gets an immediate visible verdict: CR = queued, BEL(0x07) = refused.
#  A driver in TWAI_MODE_LISTEN_ONLY refuses every transmit that way and keeps TEC at 0 forever,
#  which is exactly what the 100 kbit/s and 500 kbit/s runs both showed (state 0, TEC 00, tx_failed 0000).
#
param([string] $Com = 'COM4', [int] $Baud = 115200)
$ErrorActionPreference = 'Stop'

try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 60; $sp.WriteTimeout = 1500
    $sp.DtrEnable = $false; $sp.RtsEnable = $false
    $sp.Open()
} catch { Write-Host ('cannot open ' + $Com + ': ' + $_.Exception.Message); exit 2 }

$script:rx = ''
function Flush-In { try { $script:rx += [string]$sp.ReadExisting() } catch { } }
function Pump([int]$ms) {
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) { Flush-In; Start-Sleep -Milliseconds 5 }
}
function Vis([string]$s) {
    if (-not $s) { return '(nothing)' }
    return (($s -replace "`a", '\a') -replace "`r", '\r' -replace "`n", '\n')
}
function Cmd([string]$c, [int]$ms = 350) {
    Flush-In; $script:rx = ''
    $sp.Write($c + "`r"); Pump $ms
    return (Vis $script:rx)
}
function PState([string]$label) {
    $r = Cmd 'P' 350
    $m = [regex]::Match($r, 'P(\d)([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{4})')
    if ($m.Success) {
        Write-Host ('   ' + $label.PadRight(16) + 'state ' + $m.Groups[1].Value + '  TEC ' + $m.Groups[2].Value + '  REC ' + $m.Groups[3].Value + '  arb ' + $m.Groups[4].Value + '  buserr ' + $m.Groups[5].Value + '  txfail ' + $m.Groups[6].Value)
    } else { Write-Host ('   ' + $label.PadRight(16) + 'P -> ' + $r) }
}
function TryTx([string]$label) {
    $r = Cmd ('t2A08' + '0100000000000000') 350
    if ($r -like '*\a*') { Write-Host ('   ' + $label.PadRight(16) + 't -> ' + $r + '   <-- TRANSMIT REFUSED (BEL)') }
    else { Write-Host ('   ' + $label.PadRight(16) + 't -> ' + $r + '   <-- queued') }
}

Write-Host '=== why is nothing transmitting?'
Write-Host ('   V  -> ' + (Cmd 'V' 300))
Write-Host ('   C  -> ' + (Cmd 'C' 250))
Write-Host ('   S6 -> ' + (Cmd 'S6' 200))
Write-Host ('   O  -> ' + (Cmd 'O' 400))
PState 'after O'
TryTx 'after O'
PState 'after tx'

Write-Host ''
Write-Host '   -- reopen: C then O, then transmit again'
Write-Host ('   C  -> ' + (Cmd 'C' 250))
Write-Host ('   O  -> ' + (Cmd 'O' 400))
TryTx 'after reopen'
PState 'after reopen tx'

Write-Host ''
Write-Host '   -- calibration: put it in listen-only on purpose, then come back'
[void](Cmd 'l' 300)
TryTx 'in listen-only'
PState 'listen-only'
[void](Cmd 'O' 400)
TryTx 'back to normal'
PState 'normal'

Write-Host ''
Write-Host '   -- 10 frames in a row, then the counters'
for ($i = 0; $i -lt 10; $i++) { $sp.Write('t2A08' + '0100000000000000' + "`r") }
Pump 600
PState 'after 10 tx'
try { $sp.Close() } catch { }

