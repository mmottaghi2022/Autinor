#
#  deploy-cognika-proxy.ps1 -- upload the cPanel proxy (cognika\cpanel\gui) and verify it.
#
#  The GUI itself runs on the workshop PC (it needs the serial/CAN hardware); the hosting only
#  carries the small PHP reverse proxy that gives you a stable address:
#
#      https://www.cognika.tech/gui/...   ->  https://gui.cognika.tech  ->  http://127.0.0.1:8088
#
#  So "updating the software on the host" means exactly this: copy the three files and check
#  that the live build answers. The proxy reports its own version at /gui/__version, which is
#  what makes an update verifiable instead of hopeful.
#
#      powershell -File tools\deploy-cognika-proxy.ps1
#      powershell -File tools\deploy-cognika-proxy.ps1 -DryRun
#      powershell -File tools\deploy-cognika-proxy.ps1 -Deep    # also check the 90 KB menu end-to-end
#
#  Credentials are read from cognika\cognika.txt (username:/pass: lines) and never printed.
#
param(
    [string] $FtpHost   = '5.9.176.204',
    [int]    $FtpPort   = 21,
    [string] $CredFile  = '',
    [string] $SourceDir = '',
    [string] $RemoteDir = '/public_html/gui',
    [string] $SiteUrl   = 'https://www.cognika.tech/gui',
    [string[]] $Files   = @('index.php', 'config.php', '.htaccess'),
    [switch] $DryRun,
    [switch] $Deep
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $CredFile)  { $CredFile  = Join-Path $root 'cognika\cognika.txt' }
if (-not $SourceDir) { $SourceDir = Join-Path $root 'cognika\cpanel\gui' }

if (-not (Test-Path -LiteralPath $CredFile))  { throw ('missing credentials file: ' + $CredFile) }
if (-not (Test-Path -LiteralPath $SourceDir)) { throw ('missing proxy sources: ' + $SourceDir) }

$cred = Get-Content -LiteralPath $CredFile
$user = ([regex]::Match($cred, 'username:\s*(\S+)')).Groups[1].Value
$pass = ([regex]::Match($cred, 'pass:\s*(\S+)')).Groups[1].Value
if (-not $user -or -not $pass) { throw 'could not read username/pass from the credentials file' }

Write-Output ('ftp        : ' + $user + '@' + $FtpHost + ':' + $FtpPort + $RemoteDir)

function Ftp-Put([string]$name) {
    $path  = Join-Path $SourceDir $name
    if (-not (Test-Path -LiteralPath $path)) { throw ('missing local file: ' + $path) }
    $bytes = [System.IO.File]::ReadAllBytes($path)
    if ($DryRun) { Write-Output ('  (dry-run) ' + $name + '  ' + $bytes.Length + ' bytes'); return }
    $req = [System.Net.FtpWebRequest][System.Net.WebRequest]::Create(
        'ftp://' + $FtpHost + ':' + $FtpPort + $RemoteDir + '/' + $name)
    $req.Method = [System.Net.WebRequestMethods+Ftp]::UploadFile
    $req.Credentials = New-Object System.Net.NetworkCredential($user, $pass)
    $req.UseBinary = $true; $req.UsePassive = $true
    $req.Timeout = 30000; $req.ReadWriteTimeout = 30000; $req.KeepAlive = $false
    $req.ContentLength = $bytes.Length
    $s = $req.GetRequestStream(); $s.Write($bytes, 0, $bytes.Length); $s.Close()
    $resp = $req.GetResponse(); $resp.Close()
    Write-Output ('  uploaded  ' + $name + '  ' + $bytes.Length + ' bytes')
}

foreach ($f in $Files) { Ftp-Put $f }

if ($DryRun) { return }

# --- verify what the internet now gets ---------------------------------------
Start-Sleep -Seconds 2
try {
    $v = Invoke-WebRequest ($SiteUrl + '/__version') -UseBasicParsing -TimeoutSec 20
    Write-Output ('live build : ' + $v.Content)
} catch {
    Write-Output ('live build : could not read /__version -> ' + $_.Exception.Message)
}

try {
    $p = Invoke-WebRequest ($SiteUrl + '/__ping') -UseBasicParsing -TimeoutSec 25
    $j = $p.Content | ConvertFrom-Json
    if ($j.ok) { Write-Output ('tunnel     : OK (target answered ' + $j.http + ')') }
    else        { Write-Output ('tunnel     : DOWN (target answered ' + $j.http + ') - start cloudflared / the watchdog') }
} catch {
    Write-Output ('tunnel     : /__ping failed -> ' + $_.Exception.Message)
}

if ($Deep) {
    # The failure this catches: the tunnel keeps the HTTP status but loses the stream, so a 90 KB
    # answer (the LCD menu) arrived as 4.7 KB and JSON.parse() threw -> empty tab, "link lost".
    try {
        $h = (Invoke-WebRequest ($SiteUrl + '/api/health') -UseBasicParsing -TimeoutSec 25).Content | ConvertFrom-Json
        Write-Output ('health     : web=' + $h.web + ' gzip=' + $h.gzip + ' ident=' + $h.ident)
    } catch {
        Write-Output ('health     : /api/health failed -> ' + $_.Exception.Message)
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    # curl.exe, because PowerShell 5.1 cannot ask Invoke-WebRequest for gzip
    $body = & curl.exe -s --compressed -m 90 ($SiteUrl + '/api/menu?lang=EN') 2>$null
    $txt  = ($body -join "`n")
    $ends = $txt.TrimEnd().EndsWith('}')
    $n    = ([regex]::Matches($txt, '"addr":')).Count
    Write-Output ('menu       : ' + $txt.Length + ' bytes, ' + $n + ' addresses, complete=' + $ends +
                  ', ' + [Math]::Round($sw.Elapsed.TotalSeconds, 1) + ' s')
    if (-not $ends -or $n -lt 100) {
        Write-Output 'menu       : TRUNCATED or empty -> the tunnel is losing the stream (allow outbound UDP/7844)'
    }
}
