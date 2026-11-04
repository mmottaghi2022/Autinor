#
# cf-api-setup.ps1 -- create the named tunnel + the gui.cognika.tech DNS record with a
# Cloudflare API token, so nobody has to click through the browser login.
#
#   powershell -ExecutionPolicy Bypass -File tools\cf-api-setup.ps1 -Token '<api token>'
#
# Token needs exactly two permissions (My Profile -> API Tokens -> Create Custom Token):
#   Zone    -> DNS              -> Edit      (zone: cognika.tech)
#   Account -> Cloudflare Tunnel-> Edit      (your account)
# Nothing else. Revoke it when done if you prefer.
#
# Effect: creates tunnel 'cognika-dongle' (local config), writes
# tools\out\cf-tunnel-token.txt, and upserts CNAME gui -> <uuid>.cfargotunnel.com (proxied).
#
param(
    [Parameter(Mandatory = $true)][string] $Token,
    [string] $ZoneName   = 'cognika.tech',
    [string] $Hostname   = 'gui.cognika.tech',
    [string] $TunnelName = 'cognika-dongle'
)

$ErrorActionPreference = 'Stop'
$out = 'D:\Projects\Autinor\tmp\cf-api.txt'
"== cf-api-setup $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Set-Content -LiteralPath $out -Encoding utf8
function W($t) { Write-Host $t; Add-Content -LiteralPath $out -Encoding utf8 $t }

$api = 'https://api.cloudflare.com/client/v4'
$hdr = @{ 'Authorization' = "Bearer $Token"; 'Content-Type' = 'application/json' }

function Api($method, $url, $body) {
    try {
        if ($body) { return Invoke-RestMethod -Method $method -Uri $url -Headers $hdr -Body $body -TimeoutSec 40 }
        else       { return Invoke-RestMethod -Method $method -Uri $url -Headers $hdr -TimeoutSec 40 }
    } catch {
        $msg = $_.Exception.Message
        $r = $_.Exception.Response
        if ($r) {
            try {
                $sr = New-Object System.IO.StreamReader($r.GetResponseStream())
                $txt = $sr.ReadToEnd(); $sr.Close()
                W ('  API error: ' + $txt)
            } catch { }
        }
        throw $msg
    }
}

# 1. token check
$v = Api 'GET' "$api/user/tokens/verify" $null
W ('token status : ' + $v.result.status)
if ($v.result.status -ne 'active') { throw 'token is not active' }

# 2. zone -> id + account id
$z = Api 'GET' "$api/zones?name=$ZoneName" $null
if (-not $z.result -or $z.result.Count -eq 0) { throw "zone $ZoneName not visible to this token (needs Zone.DNS Edit on it)" }
$zoneId = $z.result[0].id
$acctId = $z.result[0].account.id
W ('zone         : ' + $ZoneName + '  (' + $zoneId + ')')
W ('account      : ' + $acctId)

# 3. tunnel: reuse if it exists, create otherwise
$tid = ''; $ttoken = ''
$list = Api 'GET' "$api/accounts/$acctId/cfd_tunnel?is_deleted=false" $null
foreach ($t in @($list.result)) {
    if ($t -and $t.name -eq $TunnelName) { $tid = $t.id }
}
if ($tid) {
    W ('tunnel       : exists  ' + $tid)
} else {
    $body = @{ name = $TunnelName; config_src = 'local' } | ConvertTo-Json
    $c = Api 'POST' "$api/accounts/$acctId/cfd_tunnel" $body
    $tid = $c.result.id
    $ttoken = $c.result.token
    W ('tunnel       : created ' + $tid)
}
if (-not $ttoken) {
    $tk = Api 'GET' "$api/accounts/$acctId/cfd_tunnel/$tid/token" $null
    $ttoken = $tk.result
}
if ($ttoken) {
    $tokFile = Join-Path 'D:\Projects\Autinor\tools\out' 'cf-tunnel-token.txt'
    Set-Content -LiteralPath $tokFile -Value $ttoken -Encoding utf8
    W ('tunnel token : saved to ' + $tokFile)
} else { W 'tunnel token : NOT returned by the API' }

# 4. DNS record (upsert CNAME -> <uuid>.cfargotunnel.com, proxied)
$target = $tid + '.cfargotunnel.com'
$existing = Api 'GET' ("$api/zones/$zoneId/dns_records?name=" + $Hostname) $null
if ($existing.result -and $existing.result.Count -gt 0) {
    $rid = $existing.result[0].id
    $body = @{ type = 'CNAME'; name = $Hostname; content = $target; proxied = $true; ttl = 1 } | ConvertTo-Json
    $u = Api 'PUT' "$api/zones/$zoneId/dns_records/$rid" $body
    W ('dns          : updated  ' + $Hostname + ' -> ' + $target)
} else {
    $body = @{ type = 'CNAME'; name = $Hostname; content = $target; proxied = $true; ttl = 1 } | ConvertTo-Json
    $u = Api 'POST' "$api/zones/$zoneId/dns_records" $body
    W ('dns          : created  ' + $Hostname + ' -> ' + $target)
}

# 5. local ingress config (with --token there is no cert.pem, so the ingress must be local)
$cfg = Join-Path 'D:\Projects\Autinor\tools\out' 'cf-config.yml'
@(
    'ingress:'
    "  - hostname: $Hostname"
    '    service: http://127.0.0.1:8088'
    '  - service: http_status:404'
) | Set-Content -LiteralPath $cfg -Encoding utf8
W ('config       : ' + $cfg)

W ''
W 'Next (no browser needed any more):'
W ('  $tk = (Get-Content D:\Projects\Autinor\tools\out\cf-tunnel-token.txt -Raw).Trim()')
W ('  & D:\Projects\Autinor\tools\bin\cloudflared.exe tunnel --config ' + $cfg + ' --protocol http2 --edge-ip-version 4 run --token $tk')