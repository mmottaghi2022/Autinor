 #
#  dongle-can-probe.ps1 -- the node test, over the dongle's USB SLCAN port (COM4).
#
#  Same content as bench-probe.js but on USB, because the dongle's WiFi SLCAN server (TCP 8090)
#  stops accepting after its single client is force-killed. The USB port is a separate transport and
#  is unaffected, and the CAN side is identical.
#
#  Sequence: V (alive) | P (state) | C (clean bus) | S3 (100k) | O (open) | P
#            passive 1.5 s  -> anything on the bus? (controller traffic appears here)
#            doctor 0x7E0    -> the node's identity/flags/TEC/REC answer
#            PING   0x2A0    -> 0x2A1 status 2 = IDENT
#            P               -> TEC/REC after transmitting (0 = somebody ACKed)
#            C
#
param([string] $Com = 'COM4', [int] $Baud = 115200, [int] $WaitMs = 1500)
$ErrorActionPreference = 'Stop'

try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 400; $sp.WriteTimeout = 1500
    $sp.DtrEnable = $false; $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Write-Host ('cannot open ' + $Com + ': ' + $_.Exception.Message)
    Write-Host '  the GUI server holds it while running - stop it first (node ps-run.js stopgui)'
    exit 2
}

function Send([string]$s, [int]$ms = 400) {
    try { $sp.DiscardInBuffer() } catch { }
    $sp.Write($s); Start-Sleep -Milliseconds $ms
    try { return ([string]$sp.ReadExisting()) } catch { return '' }
}
function Show([string]$what, [string]$reply) {
    $r = (($reply -replace "`r", ' ') -replace "`n", ' ').Trim()
    if (-not $r) { $r = '(nothing)' }
    Write-Host ('  ' + $what.PadRight(14) + '-> ' + $r)
}

try {
    Write-Host ('=== ' + $Com + ' : node test through the dongle (USB SLCAN)')
    [void](Send ([string][char]27 + "b`r") 500)          # leave bridge mode if it is stuck there
    Show 'V' (Send "V`r" 400)

    [void](Send "C`r" 250)                               # close the bus cleanly first
    Show 'P closed' (Send "P`r" 300)
    [void](Send "S3`r" 200)                              # 100 kbit/s
    $o = Send "O`r" 400
    Show 'O (open)' $o
    Show 'P after O' (Send "P`r" 300)

    Write-Host '  --- passive 1.5 s: is anything transmitting on the bus?'
    $seen = @{}
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt 1500) {
        $r = ''
        try { $r = ([string]$sp.ReadExisting()) } catch { }
        if ($r) {
            foreach ($line in ($r -split "`r")) {
                $m = [regex]::Match($line, '^[tT]([0-9A-Fa-f]{3})')
                if ($m.Success) {
                    $id = $m.Groups[1].Value.ToUpper()
                    if ($seen.ContainsKey($id)) { $seen[$id]++ } else { $seen[$id] = 1 }
                }
            }
        }
        Start-Sleep -Milliseconds 50
    }
    if ($seen.Count -eq 0) { Write-Host '      no frame at all in 1.5 s' }
    else { $seen.GetEnumerator() | Sort-Object Name | ForEach-Object { Write-Host ('      0x' + $_.Name + ' x' + $_.Value) } }

    Show 'doctor 0x7E0' (Send ("t7E08" + "0000010000000000" + "`r") $WaitMs)
    Show 'PING   0x2A0' (Send ("t2A08" + "0100000000000000" + "`r") $WaitMs)
    Show 'P after tx'   (Send "P`r" 300)

    [void](Send "C`r" 150)
}
finally {
    try { $sp.Close() } catch { }
}
Write-Host ''
Write-Host 'how to read it:'
Write-Host '  doctor answer starts "t7E08 4E..." -> d0 0x4E = ''N'', d1 floor, d2.d3 version, d4 flags (bit3 = not 100k)'
Write-Host '  PING answer "t2A18 02..." -> status 2 = IDENT'
Write-Host '  P after tx: TEC 00 and state 0 -> the node ACKed us'
