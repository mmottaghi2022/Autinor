# tools\can-floor.ps1 -- put iCAN floor frames on the bus through the dongle (SLCAN).
#
#   powershell -File tools\can-floor.ps1 -Code 2                   # WiFi dongle, address discovered
#   powershell -File tools\can-floor.ps1 -Code 2 -Arrows 1         # floor "2" + up arrow
#   powershell -File tools\can-floor.ps1 -Code 37 -Repeat 3        # the "GF" code, three times
#   powershell -File tools\can-floor.ps1 -Code 2 -Com COM4         # dongle on a serial port instead
#   ... -DryRun                                                    # print the frame, send nothing
#
# What the node accepts (firmware\app\proto.c, PROTO_OnFrame):
#     ID 0x010, DLC **8**  ->  code   = (data[1] & 0x3F) | ((data[4] & 0x30) << 2)
#                              arrows = (data[4] >> 4) & 0x03     (0 none, 1 up, 2 down, 3 both)
#     ID 0x02C/0x02D, DLC 8 ->  this landing's call lamps (8-byte bit map, bit n = floor n)
#     ID ID_UP (0x2A0)      ->  the PC frame protocol (PING/BEGIN/DATA/...)
# so a floor is the frame  t0108 00 02 00 00 00 00 00 00
# (data[0] is the hall lantern, data[1] the CREP code the node maps to a label and a design).
#
# The dongle serves SLCAN both on its serial port and on TCP <ip>:8090 (tools\can\cansniff.ps1 -NetHost);
# the address is discovered on this PC's subnets (tools\can\dongle-ip.ps1, never typed here) and the bus
# runs 100 kbit/s = SLCAN "S3".
[CmdletBinding()]
param(
    [int]    $Code     = 2,
    [int]    $Arrows   = 0,
    [string] $Ip       = '',          # '' = discover (tools\can\dongle-ip.ps1) - never hardcoded
    [int]    $TcpPort  = 8090,
    [string] $Com      = '',
    [string] $Speed    = 'S3',
    [int]    $Repeat   = 1,
    [int]    $GapMs    = 300,
    [int]    $ListenMs = 1500,
    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'
$log = Join-Path $PSScriptRoot 'out\can-floor.txt'
"=== can-floor " + (Get-Date).ToString('HH:mm:ss') | Set-Content -LiteralPath $log -Encoding utf8
function W([string]$s) { Add-Content -LiteralPath $log $s -Encoding utf8 }

# The dongle's address is not written into this file: it is discovered from this PC's own subnets by
# tools\can\dongle-ip.ps1 (cache in tools\out\ican-wifi.txt). -Com uses a serial adapter instead and
# needs no address at all.
if (-not $Com -and -not $Ip) {
    $Ip = & (Join-Path $PSScriptRoot 'can\dongle-ip.ps1') -Port $TcpPort
    if (-not $Ip) { W 'RESULT: no dongle answered on this network (plug it in, or pass -Com COMx)'; exit 1 }
    W ('discovered : ' + $Ip)
}

$code   = $Code -band 0x3F
$arrows = $Arrows -band 0x03
$data   = New-Object byte[] 8
$data[0] = 0                                    # hall lantern: leave at 0
$data[1] = [byte]$code                          # the CREP code the node displays
$data[4] = [byte](($arrows -shl 4) -band 0x30)  # arrows in bits 4-5

$line = 't0108' + (($data | ForEach-Object { $_.ToString('X2') }) -join '')
W ('frame      : 0x010 DLC 8  data ' + (($data | ForEach-Object { $_.ToString('X2') }) -join ' '))
W ('slcan      : ' + $line)
W ('meaning    : CREP code ' + $code + ', arrows ' + $arrows +
   '  (the node maps the code through MAP1 -> label + design)')

if ($DryRun) { W 'dry run: nothing sent'; exit 0 }

# --- transport: the dongle's SLCAN link, TCP first, serial only if asked -------------------------
$stream = $null; $client = $null; $sp = $null
if ($Com) {
    W ('transport  : serial ' + $Com)
    $sp = New-Object System.IO.Ports.SerialPort $Com, 115200, 'None', 8, 'One'
    $sp.ReadTimeout = 200
    $sp.DtrEnable = $false          # ESP32 straps: leave them alone
    $sp.RtsEnable = $false
    $sp.Open()
    Start-Sleep -Milliseconds 250
} else {
    W ('transport  : ' + $Ip + ':' + $TcpPort)
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($Ip, $TcpPort, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(1500)) { throw ('no answer from ' + $Ip + ':' + $TcpPort + ' within 1.5 s') }
        $client.EndConnect($ar)
        $client.NoDelay = $true
        $stream = $client.GetStream()
        $stream.ReadTimeout = 200
    } catch {
        W ('cannot reach the dongle: ' + $_.Exception.Message)
        W 'check: is the dongle on the WiFi, and is it in SLCAN mode (not the iCAN bridge)?'
        exit 1
    }
}

function Drain([int]$ms = 300) {
    $sb = New-Object System.Text.StringBuilder
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $ms) {
        try {
            $c = if ($stream) { $stream.ReadByte() } else { $sp.ReadByte() }
            if ($c -lt 0) { break }
            if ($c -eq 7)  { [void]$sb.Append('<BEL>') }      # SLCAN: error / bad command
            elseif ($c -eq 13) { [void]$sb.Append('<CR>') }   # SLCAN: ok
            elseif ($c -ge 32 -and $c -lt 127) { [void]$sb.Append([char]$c) }
        } catch { break }
    }
    return $sb.ToString()
}
function Send([string]$text) {
    $b = [Text.Encoding]::ASCII.GetBytes($text + "`r")
    if ($stream) { $stream.Write($b, 0, $b.Length); $stream.Flush() }
    else { $sp.DiscardInBuffer(); $sp.Write($b, 0, $b.Length) }
}

# version first: proves the link parses SLCAN at all (Vxx back = dongle alive)
Send 'V'
W ('V            -> "' + (Drain 400) + '"')

# open the channel at the bus speed: C = close, S3 = 100 kbit/s, O = open, L = listen-only off
foreach ($cmd in @('C', $Speed, 'O')) {
    Send $cmd
    W (('{0,-12} -> "{1}"' -f $cmd, (Drain 200)))
}

for ($i = 1; $i -le $Repeat; $i++) {
    if ($i -gt 1) { Start-Sleep -Milliseconds $GapMs }
    Send $line
    W (('tx #{0,-2}      -> "{1}"' -f $i, (Drain 200)))
    # the dongle echoes nothing on success; a BEL here means it refused the frame
}

# what crosses the bus in the next moment (the controller keeps talking, the node may answer)
$heard = Drain $ListenMs
if ($heard) {
    $ids = [regex]::Matches($heard, '[tT]([0-9A-Fa-f]{3})') | ForEach-Object { $_.Groups[1].Value }
    W ('heard        : ' + ($heard.Length) + ' chars, ids: ' + (($ids | Select-Object -Unique) -join ' '))
} else {
    W 'heard        : nothing (bus quiet or the dongle is listen-only)'
}

if ($sp) { $sp.Close(); $sp.Dispose() }
if ($client) { $client.Close() }
W 'sent'
