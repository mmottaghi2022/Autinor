#
# tunnel-watchdog.ps1 -- keep the Cloudflare connector healthy on a link that drops it.
#
#   powershell -ExecutionPolicy Bypass -File tools\tunnel-watchdog.ps1
#
# Every few seconds it asks cloudflared's own metrics endpoint for /ready (200 = at least one
# connector is registered and serving; 503 = not). After N consecutive failures it restarts
# cloudflared with the same settings, turning a 20-60 s outage into a ~3 s one.
# Log: tools\out\watchdog.log
#
param(
    [string] $Exe         = '',
    [string] $TunnelName  = 'cognika-dongle',
    [string] $Config      = 'D:\Projects\Autinor\tools\out\cloudflared-config.yml',
    [int]    $MetricsPort = 20241,
    [int]    $IntervalSec = 5,
    [int]    $FailThreshold = 3,
    [string] $Protocol    = 'http2',
    [string] $EdgeIp      = '4',
    [int]    $HaConnections = 1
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

Log ('watchdog start  exe=' + $Exe + '  tunnel=' + $TunnelName + '  every ' + $IntervalSec + 's, restart after ' + $FailThreshold + ' fails')

$fails = 0
$restarts = 0
while ($true) {
    $proc = Get-Process cloudflared -ErrorAction SilentlyContinue
    if (-not $proc) {
        Log 'cloudflared not running -> starting'
        Start-Connector
        Start-Sleep -Seconds 12
        $fails = 0
        continue
    }
    if (Ready) {
        if ($fails -gt 0) { Log ('recovered (was ' + $fails + ' failed check(s))') }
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
            Start-Sleep -Seconds 12
            $fails = 0
            continue
        }
    }
    Start-Sleep -Seconds $IntervalSec
}