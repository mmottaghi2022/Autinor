#
#  lcd-can-ping.ps1 -- ask the node "who are you?" over CAN only (no PROGRAM lead, no Node.js).
#
#      powershell -File landing_node_LCD\tools\lcd-can-ping.ps1
#      powershell -File landing_node_LCD\tools\lcd-can-ping.ps1 -Seconds 5 -Repeat 3
#
#  It sends the 0x2A0 PING frame (`01 00 00 00 00 00 00 00`) through the WiFi dongle's SLCAN link and
#  waits for the node's 0x2A1 answer (status 2 = IDENT: model, version, slots, objects, map rows, mode).
#
#  This is the cleanest isolation test there is: the PC -> bus direction is proven by the frame going out
#  (and by anything else the controller is saying), the bus itself is alive (0x010/0x03D/0x0E0 ...), so an
#  answer means the node's CAN input, decoder and transmit path all work - and silence means they do not,
#  with no serial lead involved at all.
#
#  The dongle keeps ONE SLCAN client, so stop the web GUI's CAN polling first if it is running
#  (tools\stop-gui.ps1), otherwise 8090 is refused.
#
param(
    [string]$Ip      = '',        # '' = discover with tools\can\dongle-ip.ps1
    [int]   $TcpPort = 8090,
    [int]   $Seconds = 3,
    [int]   $Repeat  = 3,
    [switch]$Quiet
)

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent    # ...\Autinor
$out  = Join-Path $repo 'tools\out\lcd-can-ping.txt'
New-Item -ItemType Directory -Path (Split-Path $out -Parent) -Force | Out-Null
function W([string]$s) { Add-Content -LiteralPath $out $s; if (-not $Quiet) { Write-Host $s } }
Set-Content -LiteralPath $out -Value ('=== lcd-can-ping ' + (Get-Date -Format 'HH:mm:ss'))

if (-not $Ip) {
    $Ip = & (Join-Path $repo 'tools\can\dongle-ip.ps1') -Quiet | Select-Object -Last 1
    if (-not $Ip) { W 'RESULT: no dongle found on this network'; exit 1 }
}
W ('dongle : ' + $Ip + ':' + $TcpPort)

$c = New-Object System.Net.Sockets.TcpClient
try {
    $ar = $c.BeginConnect($Ip, $TcpPort, $null, $null)
    if (-not $ar.AsyncWaitHandle.WaitOne(2000)) { throw 'connect timeout' }
    $c.EndConnect($ar)
    $c.NoDelay = $true
} catch {
    W ('RESULT: cannot reach ' + $Ip + ':' + $TcpPort + ' - ' + $_.Exception.Message)
    W '        (the dongle serves one client: stop the GUI or wait for its poll to finish)'
    exit 2
}
$s = $c.GetStream()
$s.ReadTimeout = 300

function Cmd([string]$t) {
    $b = [Text.Encoding]::ASCII.GetBytes($t + "`r")
    $s.Write($b, 0, $b.Length); $s.Flush()
    Start-Sleep -Milliseconds 200
    $r = ''
    try {
        while ($s.DataAvailable) {
            $buf = New-Object byte[] 256
            $k = $s.Read($buf, 0, $buf.Length)
            for ($i = 0; $i -lt $k; $i++) {
                $v = $buf[$i]
                if ($v -eq 13) { $r += '<CR>' } elseif ($v -eq 7) { $r += '<BEL>' }
                elseif ($v -ge 32 -and $v -lt 127) { $r += [char]$v } else { $r += ('<' + $v.ToString('X2') + '>') }
            }
        }
    } catch { }
    W (('  {0,-4} -> "{1}"' -f $t, $r))
}
Cmd 'C'; Cmd 'S3'; Cmd 'O'          # close, 100 kbit/s, open (a BEL here means the channel was refused)

$ping = 't2A08' + '0100000000000000'
$got  = $false
for ($n = 1; $n -le $Repeat; $n++) {
    $b = [Text.Encoding]::ASCII.GetBytes($ping + "`r")
    $s.Write($b, 0, $b.Length); $s.Flush()
    W ('--- PING #' + $n + ' sent: ' + $ping + ' ---')

    $sb = New-Object System.Text.StringBuilder
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
        try {
            if ($s.DataAvailable) {
                $buf = New-Object byte[] 2048
                $k = $s.Read($buf, 0, $buf.Length)
                [void]$sb.Append([Text.Encoding]::ASCII.GetString($buf, 0, $k))
            } else { Start-Sleep -Milliseconds 40 }
        } catch { Start-Sleep -Milliseconds 40 }
    }
    $text = $sb.ToString()

    # SLCAN: 't' + id(3 hex) + dlc(1 hex) + data(2*dlc hex). The answer id is 0x2A1.
    # No '^' anchor: SLCAN terminates lines with CR alone, so a multiline ^ would miss them.
    $answer = [regex]::Matches($text, 't2A1([0-9A-Fa-f])([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{12})')
    $other  = [regex]::Matches($text, 't([0-9A-Fa-f]{3})([0-9A-Fa-f])')
    $ids = @{}
    foreach ($f in $other) { $ids[$f.Groups[1].Value.ToUpper()] = 1 }
    W ('  seen: ' + $other.Count + ' frame(s), ids: ' + (($ids.Keys | Sort-Object) -join ' '))
    if ($text.Trim()) {
        W '  first lines:'
        ($text -split "`r?`n" | Where-Object { $_ } | Select-Object -First 8) | ForEach-Object { W ('    | ' + $_) }
    }

    if ($answer.Count) {
        foreach ($m in $answer) {
            $st  = [Convert]::ToInt32($m.Groups[2].Value, 16)
            $det = [Convert]::ToInt32($m.Groups[3].Value, 16)
            $pay = $m.Groups[4].Value
            W ('  answer 0x2A1: status=' + $st + ' detail=' + $det + ' payload=' + $pay)
            if ($st -eq 2) {
                $ver = [Convert]::ToInt32($pay.Substring(2, 2), 16)
                W ('  IDENT: model=' + [Convert]::ToInt32($pay.Substring(0, 2), 16) +
                   '  version=' + [math]::Floor($ver / 16) + '.' + ($ver % 16) +
                   '  fonts=' + [Convert]::ToInt32($pay.Substring(4, 2), 16) +
                   '  objects=0x' + $pay.Substring(6, 2) +
                   '  map=' + [Convert]::ToInt32($pay.Substring(8, 2), 16) + ' rows' +
                   '  mode=' + [Convert]::ToInt32($pay.Substring(10, 2), 16))
            }
        }
        $got = $true
        break
    }
}
Cmd 'C'
$c.Close()

if ($got) { W 'RESULT: the node answered over CAN - its receiver, decoder and transmitter all work'; exit 0 }
W 'RESULT: no answer to PING over CAN. The bus itself is fine (frames above), so the node either'
W '        is not running the application, or its CAN input is dead (transceiver/pair/RXD).'
W '        Cross-check without the bus: land lcd-can-selftest.ps1 -Reset and read "K".'
exit 1
