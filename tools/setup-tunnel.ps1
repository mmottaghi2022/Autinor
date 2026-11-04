#
# setup-tunnel.ps1 -- one-time Cloudflare setup for gui.cognika.tech
#
#   powershell -ExecutionPolicy Bypass -File tools\setup-tunnel.ps1
#
# Step 1 opens a browser: pick the cognika.tech zone and authorise. That writes
# %USERPROFILE%\.cloudflared\cert.pem, so afterwards everything is automatic.
# Safe to re-run: existing tunnel / DNS record are detected and skipped.
#
param(
    [string] $TunnelName = 'cognika-dongle',
    [string] $Hostname   = 'gui.cognika.tech'
)

$ErrorActionPreference = 'Stop'
$exe = Join-Path $PSScriptRoot 'bin\cloudflared.exe'
if (-not (Test-Path -LiteralPath $exe)) { throw "cloudflared not found: $exe" }

Write-Host '--- 1/3 login (a browser window opens; choose cognika.tech) ---'
Write-Host '    if no browser opens, copy the printed URL into one manually.'
& $exe tunnel login
if ($LASTEXITCODE -ne 0) { throw 'login failed - no cert.pem written' }
$cert = Join-Path $env:USERPROFILE '.cloudflared\cert.pem'
Write-Host ('    cert.pem: ' + (Test-Path -LiteralPath $cert))

Write-Host '--- 2/3 create the tunnel ---'
$list = [string](& $exe tunnel list 2>&1 | Out-String)
if ($list -match [regex]::Escape($TunnelName)) {
    Write-Host ('    ' + $TunnelName + ' already exists - skipped')
} else {
    & $exe tunnel create $TunnelName
    if ($LASTEXITCODE -ne 0) { throw 'tunnel create failed' }
    Write-Host '    created'
}

Write-Host '--- 3/3 point DNS at it ---'
& $exe tunnel route dns $TunnelName $Hostname
if ($LASTEXITCODE -ne 0) {
    Write-Host '    route dns reported an error - it may already exist, which is fine'
} else {
    Write-Host ('    https://' + $Hostname + ' -> ' + $TunnelName)
}

Write-Host ''
Write-Host 'Done. Start it with:'
Write-Host ('  powershell -ExecutionPolicy Bypass -File ' + (Join-Path $PSScriptRoot 'start-tunnel.ps1') + ' -Replace')
Write-Host ''
Write-Host 'Then add an Access policy (Zero Trust -> Access -> Applications -> self-hosted):'
Write-Host ('  domain ' + $Hostname + ', policy allow if e-mail = yours')
