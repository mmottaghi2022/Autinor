#
#  dongle-wifi.ps1 -- set the dongle's WiFi credentials over its USB serial port (SLCAN "W" commands).
#
#  Why this exists: the credentials live in the dongle's NVS (wifi_bridge.c: nvs_get_str("ssid"))
#  and are written with    WS<hex ssid>   WP<hex pass>   WC (connect)   W? (status)   W0 (off)
#  A reflash of the dongle erases NVS, so the dongle comes up with no SSID and never joins the LAN -
#  the tools then report "no answer" for everything, because the dongle is not on the network at all.
#
#  It ALSO leaves UART bridge mode first: with "B" active the dongle forwards every byte to its UART0
#  pads and parses NO SLCAN at all (slcan.c:435-441 - only ESC followed by 'b' leaves the bridge).
#
#  The GUI server keeps COM4 open while it runs, so stop it first:
#      powershell -ExecutionPolicy Bypass -File D:\Projects\Autinor\tools\stop-gui.ps1
#      powershell -ExecutionPolicy Bypass -File ...\work\dongle-wifi.ps1 -Com COM4 -Ssid "MyWifi" -Pass "secret"
#      powershell -ExecutionPolicy Bypass -File D:\Projects\Autinor\tools\start-gui.ps1
#
#  Status only:  -StatusOnly
#
param(
    [string] $Com  = 'COM4',
    [string] $Ssid = '',
    [string] $Pass = '',
    [int]    $Baud = 115200,
    [switch] $StatusOnly,
    [switch] $Cycle                      # W0 -> wait -> WC -> poll: a clean association attempt
)

$ErrorActionPreference = 'Stop'

function HexOf([string]$s) {
    -join ([Text.Encoding]::ASCII.GetBytes($s) | ForEach-Object { $_.ToString('X2') })
}

try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout  = 400
    $sp.WriteTimeout = 1000
    $sp.DtrEnable    = $false      # ESP32-S3: DTR/RTS are the reset straps - leave them alone
    $sp.RtsEnable    = $false
    $sp.Open()
} catch {
    Write-Host ('cannot open ' + $Com + ': ' + $_.Exception.Message)
    Write-Host '  is the GUI server still running? stop it first (tools\stop-gui.ps1)'
    exit 2
}

function Send([string]$cmd, [int]$waitMs = 500) {
    try { $sp.DiscardInBuffer() } catch { }
    $sp.Write($cmd)
    Start-Sleep -Milliseconds $waitMs
    try { return ([string]$sp.ReadExisting()) } catch { return '' }
}
function Show([string]$what, [string]$reply) {
    $r = ($reply -replace "`r", '' ) -replace "`n", ' | '
    Write-Host ('  ' + $what.PadRight(16) + '-> ' + $r)
}

try {
    Write-Host ('dongle on ' + $Com + ' at ' + $Baud + ' 8N1')

    # 1) make sure we are talking SLCAN, not the UART bridge
    Show 'ESC b'  (Send ([string][char]27 + "b`r") 700)
    Show 'V'      (Send "V`r" 400)
    Show 'P'      (Send "P`r" 400)

    # 2) status before
    Show 'W? before' (Send "W?`r" 700)

    if ($StatusOnly) { $sp.Close(); exit 0 }

    if ($Cycle) {
        Write-Host ''
        Write-Host '--- clean cycle: W0 (off) -> 2 s -> WC (connect) -> poll'
        Show 'W0'      (Send "W0`r" 800)
        Start-Sleep -Milliseconds 2000
        Show 'W? off'  (Send "W?`r" 600)
        Show 'WC'      (Send "WC`r" 1500)
        for ($i = 1; $i -le 8; $i++) {
            Start-Sleep -Milliseconds 1500
            $r = Send "W?`r" 600
            Show ('W? +' + ([math]::Round($i * 1.5, 1)) + 's') $r
            if ($r -match 'Wup,') { Write-Host '    joined.'; break }
        }
        $sp.Close()
        Write-Host ''
        Write-Host 'reason 8 = the STA left / was torn down; 15 or 204 = wrong password;'
        Write-Host '201 = AP not found (5 GHz-only SSID?); 202/203 = AP refused the client.'
        exit 0
    }

    if (-not $Ssid) {
        Write-Host '  no -Ssid given: status only. Pass -Ssid "..." [-Pass "..."] to provision.'
        $sp.Close(); exit 0
    }

    # 3) provision
    Show 'WS (ssid)' (Send ('WS' + (HexOf $Ssid) + "`r") 800)
    if ($Pass) { Show 'WP (pass)' (Send ('WP' + (HexOf $Pass) + "`r") 800) }

    # 4) connect, then give the DHCP lease time to arrive
    Show 'WC (connect)' (Send "WC`r" 4000)
    for ($i = 1; $i -le 4; $i++) {
        Start-Sleep -Milliseconds 1500
        Show ('W? +' + ($i * 1.5) + 's') (Send "W?`r" 700)
    }
}
finally {
    try { $sp.Close() } catch { }
}

Write-Host ''
Write-Host 'look for a line starting "Wup," - that is Wup,<ip>,<port>,<ssid>; the CAN (SLCAN) side is 8090.'
Write-Host 'That IP is what tools\out\ican-wifi.txt must hold for the uploader and the doctor.'
