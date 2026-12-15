#
# start-all.ps1 -- the exact combination that works, in one command:
#   1. GUI server, protected by the login page, read-only
#   2. cloudflared with the settings proven on this link:
#        --protocol http2        (UDP 7844 blocked by the ISP, QUIC impossible)
#        --edge-ip-version 4     (broken IPv6 path caused a reset loop)
#        --ha-connections 2      (survives one drop; more starves the single-threaded origin)
#        --metrics 127.0.0.1:20241   (/ready is the health signal the watchdog uses)
#   3. the watchdog, which restarts the connector within seconds when /ready fails
#
#   powershell -ExecutionPolicy Bypass -File tools\start-all.ps1 -Auth 'ican:mehdi'
#
param(
    [string] $Auth       = 'ican:mehdi',
    [switch] $AllowWrite,
    [string] $Dongle     = '',                 # '' = the GUI finds the ESP32 dongle's own COM port
    [string] $BoardVia   = 'dongle',
    [int]    $HttpPort   = 8088,
    [string] $TunnelName = 'cognika-dongle',
    [string] $Protocol   = 'http2',
    [string] $EdgeIp     = '4',
    [int]    $HaConnections = 1,               # 1 is right for this link: with 2+, requests routed
                                               # to a half-dead connector returned 502; the watchdog
                                               # handles the case where the single one drops
    [int]    $MetricsPort = 20241,
    [switch] $NoWatchdog
)

$ErrorActionPreference = 'Continue'
$tools = $PSScriptRoot
$exe   = Join-Path $tools 'bin\cloudflared.exe'
$cfg   = Join-Path $tools 'out\cloudflared-config.yml'
$logDir = Join-Path $tools 'out'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

Write-Host '--- 1/3 GUI server ---'
& (Join-Path $tools 'stop-gui.ps1') -Quiet
Start-Sleep -Seconds 2
$ro = if ($AllowWrite) { '' } else { ' -ReadOnly' }
$dongleArg = if ($Dongle) { ' -Dongle "' + $Dongle + '"' } else { '' }   # no hardcoded port: see start-gui.ps1
$argline = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $tools 'icangui-web.ps1') +
           '" -HttpPort ' + $HttpPort + ' -Auth "' + $Auth + '"' + $ro + $dongleArg + ' -BoardVia ' + $BoardVia
Start-Process powershell.exe -ArgumentList $argline -WindowStyle Minimized
$up = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $HttpPort); $up = $c.Connected; $c.Close() } catch { $up = $false }
    if ($up) { break }
}
Write-Host ('    local GUI up: ' + $up + '   login ' + $Auth + $(if ($AllowWrite) { '   WRITES ENABLED' } else { '   read-only' }))
if (-not $up) { Write-Host '    the GUI did not start - stopping'; return }

Write-Host '--- 2/3 cloudflared ---'
Get-Process cloudflared -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2
if (-not (Test-Path -LiteralPath $cfg)) {
    Write-Host ('    missing ' + $cfg + ' - run tools\setup-tunnel.ps1 once')
    return
}
Start-Process -FilePath $exe -ArgumentList @('tunnel', '--config', $cfg, '--no-autoupdate',
    '--protocol', $Protocol, '--edge-ip-version', $EdgeIp, '--ha-connections', $HaConnections,
    '--metrics', ('127.0.0.1:' + $MetricsPort), 'run', $TunnelName) `
    -RedirectStandardError (Join-Path $logDir 'cloudflared.log') `
    -RedirectStandardOutput (Join-Path $logDir 'cloudflared.out') -WindowStyle Hidden
Start-Sleep -Seconds 8
$rd = ''
try { $rd = (Invoke-WebRequest ('http://127.0.0.1:' + $MetricsPort + '/ready') -UseBasicParsing -TimeoutSec 5).Content } catch { $rd = 'not ready yet' }
Write-Host ('    /ready: ' + $rd)

if (-not $NoWatchdog) {
    Write-Host '--- 3/3 watchdog ---'
    Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $tools 'tunnel-watchdog.ps1') +
        '" -MetricsPort ' + $MetricsPort + ' -IntervalSec 4 -FailThreshold 2') -WindowStyle Minimized
    Write-Host '    watchdog started (restarts the connector after 2 failed /ready checks, ~8 s)'
}

Write-Host ''
Write-Host ('Open https://gui.cognika.tech   user ' + ($Auth -split ':')[0] + '   pass ' + ($Auth -split ':')[1])