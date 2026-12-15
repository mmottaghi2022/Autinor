#
#  dongle-bridge-diag.ps1 -- diagnose the dongle's USB <-> UART0 bridge to the iCAN over COM4.
#
#  It answers three questions in order, and prints every byte:
#     1. does the SLCAN side answer at all (V, P)?
#     2. which GPIOs are EXTERNALLY DRIVEN?  ("G" = GPIO sense: pull-down level / pull-up level.
#        A driven line reads pd=1 pu=1 when high, pd=0 pu=0 when low; a floating pin reads pd=0 pu=1.)
#        The iCAN's TXD is driven, so this names the pin that must be the bridge RX.
#     3. does the iCAN answer its own identity probe at 9600 / 19200 / 38400?
#        The probe is the 4-byte sequence from docs\ican-serial-protocol.md: 02 35 30 03.
#
#  Firmware facts this relies on (can_dongle_v2/main/slcan.c):
#     "G"          GPIO sense, requires the CAN bus closed ("C" first)
#     "B<rate>"    enter the bridge; digits set the UART rate, default DONGLE_BRIDGE_BAUD = 9600
#     ESC + "b"    leave the bridge (only this exits it)
#     bridge pins  compile-time: DONGLE_BRIDGE_TX_GPIO 13 / RX_GPIO 14  (dongle_config.h:58-64)
#
#  Stop the GUI first - it holds COM4:
#     powershell -ExecutionPolicy Bypass -File D:\Projects\Autinor\tools\stop-gui.ps1
#     powershell -ExecutionPolicy Bypass -File ...\work\dongle-bridge-diag.ps1 -Com COM4
#
param(
    [string] $Com  = 'COM4',
    [int]    $UsbBaud = 115200,       # irrelevant for USB-CDC, kept for a UART-based adapter
    [int[]]  $Rates = @(9600, 19200, 38400),
    [int]    $SettleMs = 700
)
$ErrorActionPreference = 'Stop'

try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $UsbBaud, 'None', 8, 'One'
    $sp.ReadTimeout = 400
    $sp.WriteTimeout = 1500
    $sp.DtrEnable = $false
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Write-Host ('cannot open ' + $Com + ': ' + $_.Exception.Message)
    Write-Host '  the GUI server holds COM4 while it runs - stop it first (tools\stop-gui.ps1)'
    exit 2
}

function Send([string]$s, [int]$ms = 400) {
    try { $sp.DiscardInBuffer() } catch { }
    $sp.Write($s); Start-Sleep -Milliseconds $ms
    try { return ([string]$sp.ReadExisting()) } catch { return '' }
}
function SendBytes([byte[]]$b, [int]$ms = 700) {
    try { $sp.DiscardInBuffer() } catch { }
    $sp.Write($b, 0, $b.Length); Start-Sleep -Milliseconds $ms
    try { return ([string]$sp.ReadExisting()) } catch { return '' }
}
function Ascii([string]$s) {
    -join ($s.ToCharArray() | ForEach-Object { if ([int]$_ -ge 32 -and [int]$_ -lt 127) { $_ } else { '.' } })
}
function HexOf([string]$s) {
    if (-not $s) { return '' }
    (([Text.Encoding]::GetEncoding(28591).GetBytes($s)) | ForEach-Object { $_.ToString('X2') }) -join ' '
}

try {
    Write-Host ('=== ' + $Com + ' : dongle bridge diagnosis')
    Write-Host ''
    Write-Host '--- 1. SLCAN side'
    [void](Send ([string][char]27 + "b`r") 600)          # leave the bridge, whatever state it was in
    Write-Host ('  V : ' + (Send "V`r" 400).Trim())
    Write-Host ('  P : ' + (Send "P`r" 400).Trim())
    Write-Host ('  C : ' + (Send "C`r" 250).Trim())

    Write-Host ''
    Write-Host '--- 2. GPIO sense ("G"): pins that are externally driven'
    $g = Send "G`r" 2500
    ($g -split "`n") | Where-Object { $_ -match 'GPIO|gpio sense' } | ForEach-Object { Write-Host ('  ' + $_.Trim()) }
    Write-Host '  (driven high = pd=1 pu=1 ; driven low = pd=0 pu=0 ; nothing attached = pd=0 pu=1, not listed)'
    Write-Host '  the iCAN TXD must appear here; today the bridge RX is GPIO14 (dongle_config.h:62)'

    Write-Host ''
    Write-Host '--- 3. iCAN identity probe at each bridge rate (02 35 30 03)'
    foreach ($r in $Rates) {
        [void](Send ([string][char]27 + "b`r") 500)      # SLCAN again before changing the rate
        $banner = Send ("B$r`r") 500
        $banner = ($banner -replace "`r", '' ) -replace "`n", ' | '
        Write-Host ('  B' + $r + ' -> ' + $banner.Trim())

        $ans = SendBytes ([byte[]](0x02, 0x35, 0x30, 0x03)) $SettleMs
        Write-Host ('    reply hex : ' + (HexOf $ans))
        Write-Host ('    reply asc : ' + (Ascii $ans))
        if ($ans -match 'ICAN|V4\.') { Write-Host '    ^^ ASCII identity - wiring AND baud are correct at this rate' }
    }
    [void](Send ([string][char]27 + "b`r") 500)
    Write-Host ''
    Write-Host '--- verdict'
    Write-Host '  V answered          -> the USB/SLCAN side is healthy (this is not a USB problem).'
    Write-Host '  a pin listed by G   -> that is where the iCAN drives its TXD; compare with GPIO14 above.'
    Write-Host '  ASCII at 9600       -> the bridge works; anything else is the GUI/identity path, not the dongle.'
    Write-Host '  garbage at every rate -> the bridge is listening on the wrong pin pair; rebuild with'
    Write-Host '        idf.py -DDONGLE_BRIDGE_TX_GPIO=42 -DDONGLE_BRIDGE_RX_GPIO=43 build'
    Write-Host '        (that pair is the Phoenix header the old image may have used).'
}
finally {
    try { $sp.Close() } catch { }
}
