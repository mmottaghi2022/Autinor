#
#  lcd-can-selftest.ps1 -- ask the node what CAN1 sees (console key 'K') and turn the answer into a verdict.
#
#      powershell -File landing_node_LCD\tools\lcd-can-selftest.ps1                # the app as it runs now
#      powershell -File landing_node_LCD\tools\lcd-can-selftest.ps1 -Reset         # reset into the app first
#      powershell -File landing_node_LCD\tools\lcd-can-selftest.ps1 -Port COM7 -Baud 921600
#
#  The node prints two lines (firmware\app\proto.c, key 'K'; docs\lcd-node-protocol.md §4.4):
#
#      can: rec=N tec=N lec=N ok|warning|error-passive|BUS-OFF     straight out of CAN1->ESR / CAN1->MSR
#      can loopback: TX+RX ok, id=0x0010 code=2 | NO RETURN        internal SILM+LBKM, pin disconnected
#
#  and this tool reads them as:
#
#      loopback ok + rec=0 + quiet bus      -> the MCU side is fine and the segment is idle: good
#      loopback ok + rec climbing           -> it HEARS a bus it cannot decode: bit rate, or CANH/CANL
#                                              swapped, or a transceiver with no termination / supply
#      loopback ok + tec climbing / BUS-OFF -> it transmits and nobody acknowledges
#      NO RETURN                            -> the MCU side itself (CAN1, filter, RX0 IRQ, queue)
#
#  One timing rule: the application only reads the console once its init has finished (the banner ends
#  with "blink start t=<ms>", ~9 s after reset), so a 'K' sent earlier is lost. -Reset waits for that
#  line before asking; without -Reset the node is already running and the key is sent at once.
#
#  Line settings match the rest of these tools: DTR = BOOT0 (true = pin low = application),
#  RTS = RESET (false = released). Opening with DTR low would park the chip in the ROM loader.
#
param(
    [string]$Port = '',
    [int]$Baud    = 921600,
    [switch]$Reset,
    [int]$WaitSec = 6
)

$nodeDir = Split-Path $PSScriptRoot -Parent                  # ...\landing_node_LCD
$repo    = Split-Path $nodeDir -Parent                       # ...\Autinor
$logDir  = Join-Path $repo 'tools\out'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir 'lcd-can-selftest.txt'
Set-Content -LiteralPath $log -Value ('=== lcd-can-selftest ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

# The COM number changes when the adapter is replugged, so find the FTDI bridge by identity.
function Find-FtdiPort {
    foreach ($d in (Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)) {
        if ($d.InstanceId -like 'FTDIBUS*' -and $d.FriendlyName -match '\((COM\d+)\)') { return $matches[1] }
    }
    return ''
}

$present = [System.IO.Ports.SerialPort]::GetPortNames()
W ('ports present: ' + ($present -join ', '))
if ($Port -and ($present -contains $Port)) {
    W ('using -Port ' + $Port)
} else {
    $f = Find-FtdiPort
    if ($f) {
        if ($Port) { W ('-Port ' + $Port + ' is not there; the FTDI adapter is on ' + $f) }
        $Port = $f
    }
}
if (-not $Port) {
    W 'RESULT: no FTDI adapter found and no -Port given'
    exit 3
}

if ($Reset) {
    $boot = Join-Path $PSScriptRoot 'ftdi-boot.ps1'
    W '--- reset into the application (D2XX) ---'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $boot -Mode app *>&1 | ForEach-Object { W ('  boot: ' + $_) }
    Start-Sleep -Milliseconds 400
}

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 100
    $sp.WriteTimeout = 500
    $sp.DtrEnable = $true           # BOOT0 low  -> the application
    $sp.RtsEnable = $false          # RESET released
    $sp.Open()
} catch {
    W ('cannot open ' + $Port + ' @ ' + $Baud + ': ' + $_.Exception.Message)
    exit 3
}
W ('open ' + $Port + ' @ ' + $Baud + ' 8N1')

$rx = New-Object System.Text.StringBuilder
function Drain([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $ms) {
        try { $t = $sp.ReadExisting(); if ($t) { [void]$rx.Append($t) } } catch { }
        Start-Sleep -Milliseconds 40
    }
}

# after a reset: wait for the banner to finish ("blink start"), then ask
if ($Reset) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 30 -and $rx.ToString() -notmatch 'blink start') { Drain 200 }
    W ('banner seen: ' + $(if ($rx.ToString() -match 'blink start') { 'yes' } else { 'NO (timeout)' }))
} else {
    Drain 300
}

# ask twice: the first 'K' also proves the console still reads keys
$sp.Write("K`r"); Start-Sleep -Milliseconds 250
$sp.Write("K`r")
W 'sent K x2'

$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt $WaitSec) {
    Drain 200
    if ($rx.ToString() -match 'can loopback:') { break }
}
$sp.Close()

$all = $rx.ToString()
W ('--- console: ' + $all.Length + ' byte(s) ---')
foreach ($line in ($all -split "`r?`n")) { if ($line -and $line.Trim()) { W ('  | ' + $line.TrimEnd()) } }

# ---------------------------------------------------------------- verdict ----
$m      = [regex]::Match($all, 'can:\s*rec=(\d+)\s*tec=(\d+)\s*lec=(\d+)\s+([A-Za-z\-]+)')
$loopOk = ($all -match 'can loopback: TX\+RX ok')
$loopNo = ($all -match 'can loopback: NO RETURN')

if (-not $m.Success -and -not $loopOk -and -not $loopNo) {
    W 'RESULT: no answer to K - the console is not reached (wrong port/rate, board in the loader, or the app is still booting; try -Reset)'
    exit 1
}
if ($loopNo) {
    W 'RESULT: NO LOOPBACK - the MCU side is the fault (CAN1 init, filter, RX0 interrupt or queue); wiring cannot fix this'
    exit 1
}

$rec   = [int]$m.Groups[1].Value
$tec   = [int]$m.Groups[2].Value
$lec   = [int]$m.Groups[3].Value
$state = $m.Groups[4].Value
W ('read: rec=' + $rec + ' tec=' + $tec + ' lec=' + $lec + ' state=' + $state + '  loopback=ok')

# The RX pin measurement the firmware prints with 'K' (proto.c): level + edges in 20 ms. It separates
# "nothing is arriving" from "something arrives that cannot be decoded", which the counters cannot.
$pin  = [regex]::Match($all, 'can rx pin: PB8=(\d)[^\r\n]*edges in 20 ms=(\d+)')
if ($pin.Success) {
    $lvl = [int]$pin.Groups[1].Value
    $edges = [int]$pin.Groups[2].Value
    W ('rx pin: PB8=' + $lvl + '  edges/20ms=' + $edges)
    if ($edges -eq 0) {
        W 'RESULT: the RX line is IDLE - the transceiver is delivering nothing (CANH/CANL not on this'
        W '        segment, U7 unpowered, or RXD not reaching PB8). No traffic arrives, so no frame can'
        W '        be decoded; a leftover BUS-OFF/rec=255 from boot says nothing about the current wire.'
        exit 0
    }
    W ('RESULT: ' + $edges + ' edges in 20 ms on PB8 = activity the decoder rejects (bit rate, or CANH/CANL swapped)')
    exit 0
}

if ($rec -eq 0 -and $tec -eq 0 -and $state -eq 'ok') {
    W 'RESULT: MCU side ok and the segment is idle - put 0x010 traffic on it (tools\can-floor.ps1 -Code 2) and watch for "can 010:"'
    exit 0
}
if ($tec -gt 0 -or $state -eq 'BUS-OFF') {
    W 'RESULT: it transmits and nobody acknowledges - check the pair (CANH/CANL), the 120 ohm, and that another node is powered'
    exit 0
}
W ('RESULT: it hears traffic it cannot decode (lec=' + $lec + ' = form/stuff/bit error) - bit rate (100 kbit/s) or CANH/CANL swapped')
exit 0
