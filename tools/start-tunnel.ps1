#
# start-tunnel.ps1 -- publish the iCAN GUI on the internet through Cloudflare: no VPS,
# no port forwarding, no admin rights. The workshop PC dials OUT, nothing listens inbound.
#
#   powershell -ExecutionPolicy Bypass -File tools\start-tunnel.ps1 -Quick
#       ephemeral https://<random>.trycloudflare.com - needs no Cloudflare account,
#       protected by a generated password printed on screen.
#
#   powershell -ExecutionPolicy Bypass -File tools\start-tunnel.ps1
#       named tunnel -> https://gui.cognika.tech (one-time setup, see below)
#
# One-time setup for the named tunnel (browser logins, in this order):
#   1. tools\bin\cloudflared.exe tunnel login
#   2. tools\bin\cloudflared.exe tunnel create cognika-dongle
#   3. tools\bin\cloudflared.exe tunnel route dns cognika-dongle gui.cognika.tech
#
# Strongly recommended: put Cloudflare Access in front of the hostname
# (Zero Trust -> Access -> Applications -> self-hosted, policy = your e-mail) so only
# you get past the login page, before a byte reaches this PC.
#
param(
    [string] $Auth       = '',                 # 'user:pass'; empty = generate a random password
    [switch] $AllowWrite,                      # default is read-only for internet exposure
    [switch] $Quick,                           # trycloudflare.com, no account needed
    [switch] $Replace,                         # stop an existing (unprotected) local GUI instead of refusing
    [string] $Protocol   = 'http2',            # http2 = TCP/443, works when UDP 7844 (QUIC) is blocked
    [string] $EdgeIp     = '4',                # force IPv4 to the edge: a broken IPv6 path drops http2 streams every ~2 min
    [int]    $HaConnections = 1,               # 1 on purpose: with 2+ a half-dead connector keeps
                                               # /ready at 200 while requests through it fail with
                                               # cloudflared's 16-byte "error code: 502"; the watchdog
                                               # restarts the single one in ~10 s when it drops
    [int]    $Retries    = 10,                 # cloudflared's own edge-connect retries
    [string] $TunnelName = 'cognika-dongle',
    [string] $Hostname   = 'gui.cognika.tech',
    [string] $Dongle     = '',                 # '' = the GUI finds the dongle port itself
    [string] $BoardVia   = 'dongle',
    [int]    $HttpPort   = 8088
)

$ErrorActionPreference = 'Stop'
$tools  = $PSScriptRoot
$exe    = Join-Path $tools 'bin\cloudflared.exe'
$outDir = Join-Path $tools 'out'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$cfLog  = Join-Path $outDir 'cloudflared.log'
$cfOut  = Join-Path $outDir 'cloudflared.out'
$info   = Join-Path $outDir 'tunnel.txt'

function Note($t) { Write-Host $t; Add-Content -LiteralPath $info -Encoding utf8 $t }

"== start-tunnel $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Set-Content -LiteralPath $info -Encoding utf8

if (-not (Test-Path -LiteralPath $exe)) {
    throw ("cloudflared not found: $exe`n  download cloudflared-windows-amd64.exe into tools\bin as cloudflared.exe")
}

# --- credentials ------------------------------------------------------------
if (-not $Auth) {
    $alpha = 'abcdefghijkmnpqrstuvwxyz23456789'
    $pw = -join (1..4 | ForEach-Object { $alpha[(Get-Random -Maximum $alpha.Length)] })
    $pw2 = -join (1..4 | ForEach-Object { $alpha[(Get-Random -Maximum $alpha.Length)] })
    $Auth = "ican:$pw$pw2"
}
$ro = if ($AllowWrite) { '' } else { ' -ReadOnly' }
$parts = $Auth -split ':', 2
Note ('login          : ' + $parts[0] + ' / ' + $parts[1])
if (-not $AllowWrite) { Note 'mode           : READ-ONLY (no parameter writes from the internet)' }

# --- local GUI server -------------------------------------------------------
$listening = $false
try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $HttpPort); $listening = $c.Connected; $c.Close() } catch { }
if ($listening -and $Replace) {
    $k = 0
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | ForEach-Object {
        if ($_.CommandLine -and $_.CommandLine -like '*icangui-web.ps1*') {
            try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop; $k++ } catch { }
        }
    }
    Note ('server         : stopped ' + $k + ' existing instance(s) (-Replace)')
    Start-Sleep -Seconds 3
    $listening = $false
}
if ($listening) {
    Note ("server         : port $HttpPort is ALREADY in use")
    Note '                 That instance was started without -Auth/-ReadOnly, so publishing it'
    Note '                 would put an unprotected write path online. Refusing to continue.'
    Note '                 Close the running GUI server (its PowerShell window) and re-run this.'
    throw "port $HttpPort already in use by an unprotected server - stop it first"
} else {
    $dongleArg = if ($Dongle) { ' -Dongle "' + $Dongle + '"' } else { '' }
    $argline = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $tools 'icangui-web.ps1') + `
               '" -HttpPort ' + $HttpPort + ' -Auth "' + $Auth + '"' + $ro + $dongleArg + ' -BoardVia ' + $BoardVia
    Start-Process powershell.exe -ArgumentList $argline -WindowStyle Minimized
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 2
        try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $HttpPort); $listening = $c.Connected; $c.Close() } catch { $listening = $false }
        if ($listening) { break }
    }
    Note ("server         : local GUI on http://127.0.0.1:$HttpPort  (up=$listening)")
    if (-not $listening) { throw 'the local GUI did not come up - check the minimised PowerShell window' }
}


# --- tunnel -----------------------------------------------------------------
if ($Quick) {
    Note 'tunnel         : quick tunnel (ephemeral, no account)'
    if (Test-Path -LiteralPath $cfLog) { Remove-Item -LiteralPath $cfLog -Force }
    if (Test-Path -LiteralPath $cfOut) { Remove-Item -LiteralPath $cfOut -Force }
    Start-Process -FilePath $exe -ArgumentList @('tunnel', '--no-autoupdate', '--protocol', $Protocol, '--edge-ip-version', $EdgeIp, '--url', "http://127.0.0.1:$HttpPort") `
        -RedirectStandardError $cfLog -RedirectStandardOutput $cfOut -WindowStyle Hidden
    $url = ''
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 750
        $t = ''
        foreach ($f in $cfLog, $cfOut) {
            if (Test-Path -LiteralPath $f) { $t += [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) }
        }
        $m = [regex]::Match($t, 'https://[a-z0-9-]+\.trycloudflare\.com')
        if ($m.Success) { $url = $m.Value; break }
    }
    if ($url) { Note ('PUBLIC URL     : ' + $url) } else { Note ('tunnel gave no URL yet - see ' + $cfLog) }
} else {
    Note ("tunnel         : named '$TunnelName' -> https://$Hostname")
    $list = [string](& $exe tunnel list 2>&1 | Out-String)
    if ($list -match 'not logged in|no cert|Please login|failed to') {
        Note '  NOT SET UP YET - run these once, then re-run this script:'
        Note ('    "' + $exe + '" tunnel login')
        Note ('    "' + $exe + '" tunnel create ' + $TunnelName)
        Note ('    "' + $exe + '" tunnel route dns ' + $TunnelName + ' ' + $Hostname)
        return
    }
    $uuid = ''
    $m = [regex]::Match($list, '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s+([^\s]+)')
    if ($m.Success -and $m.Groups[2].Value -eq $TunnelName) { $uuid = $m.Groups[1].Value }
    if (-not $uuid) {
        Note ('  tunnel ' + $TunnelName + ' does not exist yet: "' + $exe + '" tunnel create ' + $TunnelName)
        return
    }
    $cred = Join-Path $env:USERPROFILE ('.cloudflared\' + $uuid + '.json')
    $cfg  = Join-Path $outDir 'cloudflared-config.yml'
    @(
        "tunnel: $TunnelName"
        "credentials-file: $cred"
        'ingress:'
        "  - hostname: $Hostname"
        "    service: http://127.0.0.1:$HttpPort"
        '  - service: http_status:404'
    ) | Set-Content -LiteralPath $cfg -Encoding utf8
    Note ('config         : ' + $cfg)
    Start-Process -FilePath $exe -ArgumentList @('tunnel', '--config', $cfg, '--no-autoupdate', '--protocol', $Protocol, '--edge-ip-version', $EdgeIp, '--ha-connections', $HaConnections, '--retries', $Retries, 'run', $TunnelName) `
        -RedirectStandardError $cfLog -RedirectStandardOutput $cfOut -WindowStyle Hidden
    Start-Sleep -Seconds 6
    Note ('PUBLIC URL     : https://' + $Hostname)
    Note ('status         : see ' + $cfLog)
}

Note ''
Note 'Security reminders'
Note '  - add an Access policy on this hostname (Zero Trust -> Access -> Applications)'
Note '  - keep -ReadOnly unless you are physically at the simulator'
Note '  - stop cloudflared (or close its window) to revoke access instantly'
