# icanwifi.ps1 -- put the dongle on your WiFi and prove the iCAN is reachable over it
#
#   powershell -File tools\icanwifi.ps1 -Ssid "MyNetwork" -Password "secret"     # provision + test
#   powershell -File tools\icanwifi.ps1 -Status                                 # just ask the dongle
#   ... -Port COM4        dongle port (default COM4)
#
# How it works: the dongle firmware exposes the iCAN byte stream on TCP 8089 once it has joined
# a network, and its credentials are set over the SLCAN link with
#     WS<hex ssid>   WP<hex pass>   WC   (connect)   W?  (status)
# hex is used so spaces / accents / symbols survive the ASCII command channel.
#
# Exit code 0 = the dongle reported an IP and answered the iCAN identify over TCP.
[CmdletBinding()]
param(
    [string] $Ssid,
    [string] $Password,
    [string] $Port = 'COM4',
    [switch] $Status,
    [int]    $WaitSeconds = 30
)

$ErrorActionPreference = 'Stop'

function Hex([string]$s) {
    -join ([Text.Encoding]::ASCII.GetBytes($s) | ForEach-Object { $_.ToString('X2') })
}

if (-not $Status -and -not $Ssid) { throw 'give -Ssid (and -Password), or -Status' }

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort $Port, 115200, 'None', 8, 'One'
    $sp.ReadTimeout = 400
    $sp.DtrEnable = $false      # ESP32-S3 straps: leave them alone
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    throw ("cannot open {0}: {1}  (is the GUI using it? stop it with 'Serial off')" -f $Port, $_.Exception.Message)
}
Start-Sleep -Milliseconds 300
$sp.DiscardInBuffer()

function Ask([string]$cmd, [int]$ms = 500) {
    try { $sp.Write($cmd) } catch { }
    Start-Sleep -Milliseconds $ms
    try { return ([string]$sp.ReadExisting()) } catch { return '' }
}

# leave bridge mode if we are in it (ESC b is handled by the bridge; the CR flushes the
# SLCAN line buffer when we are not)
$null = Ask ([string][char]27 + "b`r") 400

if (-not $Status) {
    Write-Output ('setting ssid  : ' + $Ssid)
    Write-Output ('  -> ' + ((Ask ("WS" + (Hex $Ssid) + "`r") 400) -replace "`r|`n", ' ').Trim())
    if ($Password) {
        Write-Output 'setting password: (hidden)'
        Write-Output ('  -> ' + ((Ask ("WP" + (Hex $Password) + "`r") 400) -replace "`r|`n", ' ').Trim())
    }
    Write-Output ('connecting    : ' + ((Ask "WC`r" 800) -replace "`r|`n", ' ').Trim())
}

# poll for the address
$ip = ''
$deadline = (Get-Date).AddSeconds($WaitSeconds)
while ((Get-Date) -lt $deadline) {
    $r = (Ask "W?`r" 600) -replace "`r|`n", ' '
    $r = $r.Trim()
    if ($r) { Write-Output ('  W? ' + $r) }
    if ($r -match 'Wup,([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+),(\d+)') { $ip = $matches[1]; $tcpPort = [int]$matches[2]; break }
    Start-Sleep -Seconds 2
}

$sp.Close(); $sp.Dispose(); $sp = $null

if (-not $ip) { Write-Output 'RESULT: no address - check ssid/password (W? says what it is doing)'; exit 1 }
Write-Output ('RESULT: dongle is on ' + $ip + ':' + $tcpPort)

# ---- prove it: speak the iCAN protocol over the network -------------------
try {
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect($ip, $tcpPort)
    $stream = $client.GetStream()
    $stream.ReadTimeout = 1500
    $frame = [byte[]](0x02, 0x35, 0x30, 0x03)          # STX '50' ETX = identify
    $stream.Write($frame, 0, $frame.Length)
    Start-Sleep -Milliseconds 500

    $buf = New-Object byte[] 128
    $n = 0
    try { $n = $stream.Read($buf, 0, $buf.Length) } catch { }
    $text = ''
    if ($n -gt 0) { $text = -join ($buf[0..($n - 1)] | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } }) }
    Write-Output ('identify over TCP -> "' + $text + '"')
    $client.Close()
    if ($text -match 'ICAN') { Write-Output 'OK: the iCAN answers over WiFi'; exit 0 }
    Write-Output 'the socket opened but the controller did not answer'
    exit 1
} catch {
    Write-Output ('TCP error: ' + $_.Exception.Message)
    exit 1
}
