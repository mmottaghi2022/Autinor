#
#  lcd-can-watch.ps1 -- live SLCAN view that highlights the frames this node CAN produce.
#
#      powershell -File landing_node_LCD\tools\lcd-can-watch.ps1              (20 s)
#      powershell -File landing_node_LCD\tools\lcd-can-watch.ps1 -Seconds 60
#
#  A landing call leaves the node as  **DLC 1, StdId = the node's floor address, D0 = mask**
#  (bit0 up, bit1 down) - ican.c ICAN_SendButton(); the vendor's uio.c does the same. So:
#
#      t<id>1<mask>        a call, or its release (mask 0)      <- what we are looking for
#      t2A1...             the node answering a PING (IDENT)
#
#  Everything else is the controller's own traffic (0x010 floor, 0x023 doors, 0x03D handshake ...).
#
#  IMPORTANT: the node sends only when the mask CHANGES (uio.c: `if (m != last)`), so a call input that
#  is held all the time produced its single frame at power-on. To see one, release and press the input
#  while this runs - the release also sends (mask 0).
#
param(
    [string]$Ip      = '',
    [int]   $TcpPort = 8090,
    [int]   $Seconds = 20
)

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$out  = Join-Path $repo 'tools\out\lcd-can-watch.txt'
New-Item -ItemType Directory -Path (Split-Path $out -Parent) -Force | Out-Null
Set-Content -LiteralPath $out -Value ('=== lcd-can-watch ' + (Get-Date -Format 'HH:mm:ss'))

if (-not $Ip) { $Ip = & (Join-Path $repo 'tools\can\dongle-ip.ps1') -Quiet | Select-Object -Last 1 }
if (-not $Ip) { Write-Host 'no dongle found'; exit 1 }

$c = New-Object System.Net.Sockets.TcpClient
try {
    $ar = $c.BeginConnect($Ip, $TcpPort, $null, $null)
    if (-not $ar.AsyncWaitHandle.WaitOne(2000)) { throw 'timeout' }
    $c.EndConnect($ar); $c.NoDelay = $true
} catch { Write-Host ('cannot reach ' + $Ip + ':' + $TcpPort); exit 2 }
$s = $c.GetStream()
$s.ReadTimeout = 300
foreach ($cmd in @("C`r", "S3`r", "O`r")) {
    $b = [Text.Encoding]::ASCII.GetBytes($cmd); $s.Write($b, 0, $b.Length); $s.Flush()
    Start-Sleep -Milliseconds 180
}

Write-Host ('watching ' + $Ip + ':' + $TcpPort + ' for ' + $Seconds + ' s - release/press the call input now')
$calls = 0
$answers = 0
$all = 0
$sw = [Diagnostics.Stopwatch]::StartNew()
$tail = New-Object System.Text.StringBuilder
while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
    try {
        if ($s.DataAvailable) {
            $buf = New-Object byte[] 4096
            $k = $s.Read($buf, 0, $buf.Length)
            [void]$tail.Append([Text.Encoding]::ASCII.GetString($buf, 0, $k))
        } else { Start-Sleep -Milliseconds 40 }
    } catch { Start-Sleep -Milliseconds 40 }

    # a frame line may arrive split; only complete lines (ending in CR) are consumed
    $txt = $tail.ToString()
    $i = $txt.IndexOf([char]13)
    while ($i -ge 0) {
        $line = $txt.Substring(0, $i).Trim()
        $txt = $txt.Substring($i + 1)
        $i = $txt.IndexOf([char]13)
        if (-not $line) { continue }
        $m = [regex]::Match($line, '^t([0-9A-Fa-f]{3})([0-9A-Fa-f])([0-9A-Fa-f]*)$')
        if ($m.Success) {
            $all++
            $id = $m.Groups[1].Value.ToUpper(); $dlc = [Convert]::ToInt32($m.Groups[2].Value, 16)
            $data = $m.Groups[3].Value.ToUpper()
            if ($id -eq '2A1') {
                $answers++
                $msg = 'NODE ANSWER  ' + $line
            } elseif ($dlc -eq 1) {
                $calls++
                $msg = 'CALL FRAME   ' + $line + '   (id 0x' + $id + ', mask 0x' + $data + ')'
            } else {
                $msg = '             ' + $line
            }
            Add-Content -LiteralPath $out $msg
            Write-Host $msg
        }
        $tail = New-Object System.Text.StringBuilder
        [void]$tail.Append($txt)
    }
}
foreach ($cmd in @("C`r")) { $b = [Text.Encoding]::ASCII.GetBytes($cmd); $s.Write($b, 0, $b.Length) }
$c.Close()

$res = ('--- ' + $all + ' frame(s), ' + $calls + ' with DLC 1 (call/release), ' + $answers + ' from 0x2A1 ---')
Add-Content -LiteralPath $out $res
Write-Host $res
if ($calls -eq 0) {
    Write-Host 'no call frame: either the node''s floor address is 0 (ICAN_SendButton returns at once),'
    Write-Host 'the input never changed during the window, or the input is not reaching PA6/PA3.'
}
