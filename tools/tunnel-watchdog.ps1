#
# tunnel-watchdog.ps1 -- keep the Cloudflare connector healthy on a link that drops it.
#
#   powershell -ExecutionPolicy Bypass -File tools\tunnel-watchdog.ps1
#
# Every 3 s it asks cloudflared's own metrics endpoint for /ready (200 = the connector is
# registered and serving; 503 = not). cloudflared heals most stream resets by itself in ~5 s, so
# the watchdog waits ~12 s (4 checks) and only then restarts it -- a restart costs a cold start.
# Before restarting it asks the *public hostname* (https://gui.cognika.tech/api/health), because
# /ready reports 0 while the tunnel is still answering; a healthy tunnel is never killed.
#
# One connector (--ha-connections 1) on purpose: with 4, /ready kept answering 200 while some
# streams were already dead, and requests through them failed with cloudflared's 16-byte
# "error code: 502" -- a healthy-looking tunnel that lost requests. With one, /ready is faithful.
#
#   powershell -ExecutionPolicy Bypass -File tools\tunnel-watchdog.ps1
#   powershell -ExecutionPolicy Bypass -File tools\tunnel-watchdog.ps1 -PublicUrl https://www.cognika.tech/gui
#
# Log: tools\out\watchdog.log
#
param(
    [string] $Exe         = '',
    [string] $TunnelName  = 'cognika-dongle',
    [string] $Config      = 'D:\Projects\Autinor\tools\out\cloudflared-config.yml',
    [int]    $MetricsPort = 20241,
    [int]    $IntervalSec = 3,
    # cloudflared re-registers by itself in ~5 s after these stream resets, so give it a few
    # checks to heal before killing it: a restart costs a cold start (~20 s on the first request)
    [int]    $FailThreshold = 4,
    [string] $Protocol    = 'http2',
    [string] $EdgeIp      = '4',
    # One connector on purpose: with --ha-connections 4 a dead stream is not visible in /ready
    # (it answers 200 as long as *one* is up), so requests kept failing with cloudflared's
    # 16-byte "error code: 502" while the watchdog saw a healthy tunnel. With 1, /ready is
    # faithful and a restart recovers the whole thing in ~10 s.
    [int]    $HaConnections = 1,
    [int]    $Retries     = 10,       # cloudflared's own edge-connect retries before it gives up
    [string] $PublicUrl   = 'https://gui.cognika.tech'   # end-to-end check before any restart
)

$ErrorActionPreference = 'Continue'
$tools = $PSScriptRoot
if (-not $Exe) { $Exe = Join-Path $tools 'bin\cloudflared.exe' }
$logDir = Join-Path $tools 'out'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$wdLog = Join-Path $logDir 'watchdog.log'
$cfLog = Join-Path $logDir 'cloudflared.log'
$cfOut = Join-Path $logDir 'cloudflared.out'

function Log($t) {
    $line = (Get-Date -Format 'HH:mm:ss') + ' ' + $t
    Write-Host $line
    Add-Content -LiteralPath $wdLog -Encoding utf8 $line
}

function Start-Connector {
    if (Test-Path -LiteralPath $Config) {
        Start-Process -FilePath $Exe -ArgumentList @('tunnel', '--config', $Config, '--no-autoupdate',
            '--protocol', $Protocol, '--edge-ip-version', $EdgeIp, '--ha-connections', $HaConnections,
            '--retries', $Retries,
            '--metrics', ('127.0.0.1:' + $MetricsPort), 'run', $TunnelName) `
            -RedirectStandardError $cfLog -RedirectStandardOutput $cfOut -WindowStyle Hidden
    } else {
        Log ('config missing: ' + $Config + ' (run start-tunnel.ps1 once)')
    }
}

function Ready {
    try {
        $r = Invoke-WebRequest ('http://127.0.0.1:' + $MetricsPort + '/ready') -UseBasicParsing -TimeoutSec 4
        return ([int]$r.StatusCode -eq 200)
    } catch { return $false }
}

function Serves {
    # /ready reports 0 while the tunnel is still answering (measured 2026-11-05: /ready=0 and
    # https://.../api/health=200 in the same second). Killing cloudflared then made things worse,
    # because every restart starts with a cold tunnel. So ask the real hostname before restarting;
    # the request also keeps the stream warm.
    try {
        $r = curl.exe -s -m 12 ($PublicUrl + '/api/health') 2>$null
        return ((($r -join '') -match '"ok":true'))
    } catch { return $false }
}

Log ('watchdog start  exe=' + $Exe + '  tunnel=' + $TunnelName + '  every ' + $IntervalSec + 's, restart after ' + $FailThreshold + ' fails')

$fails = 0
$restarts = 0
while ($true) {
    $proc = Get-Process cloudflared -ErrorAction SilentlyContinue
    if (-not $proc) {
        Log 'cloudflared not running -> starting'
        Start-Connector
        Start-Sleep -Seconds 8
        $fails = 0
        continue
    }
    if (Ready) {
        if ($fails -gt 0) { Log ('recovered (was ' + $fails + ' failed check(s))') }
        $fails = 0
    } elseif (Serves) {
        # /ready says no but the hostname answers: leave the connector alone
        if ($fails -gt 0) { Log ('/ready was ' + $fails + ' - but the tunnel still answers, leaving it') }
        $fails = 0
    } else {
        $fails++
        Log ('not ready (' + $fails + '/' + $FailThreshold + ')')
        if ($fails -ge $FailThreshold) {
            $restarts++
            Log ('restarting connector (# ' + $restarts + ')')
            try { Get-Process cloudflared -ErrorAction SilentlyContinue | Stop-Process -Force } catch { }
            Start-Sleep -Seconds 2
            if (Test-Path -LiteralPath $cfLog) { Copy-Item -LiteralPath $cfLog -Destination (Join-Path $logDir ('cloudflared.prev.' + $restarts + '.log')) -Force -ErrorAction SilentlyContinue }
            Start-Connector
            Start-Sleep -Seconds 8
            $fails = 0
            continue
        }
    }
    Start-Sleep -Seconds $IntervalSec
}