#
#  lcd-can-upload-server.ps1 -- a tiny, SEPARATE server for the resumable CAN upload page.
#
#  Independent of tools\icangui-web.ps1 on purpose: the designer / canlab / doctor / flash pages are not
#  modified or restarted by anything here. Raw TcpListener, not HttpListener (that one needs a URL ACL), the
#  same technique the GUI server uses.
#
#      powershell -File tools\lcd-can-upload-server.ps1 [-Port 8091]
#      open http://127.0.0.1:8091/
#
#  GET  /            the page (Lcd_node_gui\can-upload.html)
#  POST /api/upload  the pack bytes + ?host=&port=&kbps=&window=&gap=&wipe=&name=  -> starts lcd-can-upload.js
#  GET  /api/log     { running, exit, lines }   (the page polls this)
param([int] $Port = 8091)

$ErrorActionPreference = 'Stop'
$nodeDir = Split-Path -Parent $PSScriptRoot
$tool    = Join-Path $nodeDir 'tools\lcd-can-upload.js'
$page    = Join-Path $nodeDir 'Lcd_node_gui\can-upload.html'
$outDir  = Join-Path $PSScriptRoot 'out'
$logFile = Join-Path $outDir 'can-upload.log'

if (-not (Test-Path -LiteralPath $tool)) { throw ('missing ' + $tool) }
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
Set-Content -LiteralPath $logFile -Value '' -Encoding utf8
Remove-Item -LiteralPath ($logFile + '.err') -Force -ErrorAction SilentlyContinue

$script:proc    = $null
$script:exit    = $null
$script:logSeen = 0
$script:errSeen = $false

function Write-Resp($stream, [string]$status, [string]$type, [byte[]]$body) {
    $head = "HTTP/1.1 $status`r`nContent-Type: $type`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length)
    if ($body.Length) { $stream.Write($body, 0, $body.Length) }
    $stream.Flush()
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
Write-Host ('CAN upload page: http://127.0.0.1:' + $Port + '/')
Write-Host '  (separate process, own port - the designer and CAN pages are untouched)'

try {
    while ($true) {
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $stream.ReadTimeout = 15000

            # --- request line + headers ---
            $buf = New-Object byte[] 16384
            $sb  = New-Object System.Text.StringBuilder
            while ($true) {
                $n = $stream.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                [void]$sb.Append([Text.Encoding]::GetEncoding(28591).GetString($buf, 0, $n))
                if ($sb.ToString().Contains("`r`n`r`n")) { break }
                if ($sb.Length -gt 65536) { break }
            }
            $head   = $sb.ToString()
            $parts  = ($head -split "`r`n")[0] -split ' '
            $method = $parts[0]
            $target = if ($parts.Length -gt 1) { $parts[1] } else { '/' }
            $len    = 0
            if ($head -match '(?im)^Content-Length:\s*(\d+)') { $len = [int]$matches[1] }

            # --- body: whatever of it arrived with the headers, then the rest ---
            $body = New-Object byte[] $len
            $have = 0
            $he   = $head.IndexOf("`r`n`r`n")
            if ($he -ge 0 -and $len -gt 0) {
                $rest = [Text.Encoding]::GetEncoding(28591).GetBytes($head.Substring($he + 4))
                if ($rest.Length -gt 0) {
                    $copy = [Math]::Min($rest.Length, $len)
                    [Array]::Copy($rest, 0, $body, 0, $copy)
                    $have = $copy
                }
            }
            while ($have -lt $len) {
                $n = $stream.Read($body, $have, $len - $have)
                if ($n -le 0) { break }
                $have += $n
            }

            $qi   = $target.IndexOf('?')
            $path = if ($qi -ge 0) { $target.Substring(0, $qi) } else { $target }
            $q    = if ($qi -ge 0) { $target.Substring($qi) } else { '' }

            switch -Regex ($path) {

                '^/$' {
                    if (Test-Path -LiteralPath $page) {
                        Write-Resp $stream '200 OK' 'text/html; charset=utf-8' ([IO.File]::ReadAllBytes($page))
                    } else {
                        Write-Resp $stream '404 Not Found' 'text/plain' ([Text.Encoding]::UTF8.GetBytes('can-upload.html missing'))
                    }
                }

                '^/api/upload$' {
                    $hostArg = ''
                    if ($q -match 'host=([^&]+)')       { $hostArg = [uri]::UnescapeDataString($matches[1]) }
                    $dport = 8090; if ($q -match 'port=(\d+)')   { $dport = [int]$matches[1] }
                    $kbps  = 500;  if ($q -match 'kbps=(\d+)')   { $kbps  = [int]$matches[1] }
                    $win   = 200;  if ($q -match 'window=(\d+)') { $win   = [int]$matches[1] }
                    $burst = 10;   if ($q -match 'burst=(\d+)')  { $burst = [int]$matches[1] }
                    $gap   = 3;    if ($q -match 'gap=(\d+)')    { $gap   = [int]$matches[1] }
                    $wipe  = ($q -match 'wipe=1')
                    $name  = 'pack.bin'
                    if ($q -match 'name=([^&]+)')       { $name = ($matches[1] -replace '[^\w\.\-]', '_') }

                    $pack = Join-Path $outDir ('can-upload-' + (Get-Date -Format 'HHmmss') + '-' + $name)
                    [IO.File]::WriteAllBytes($pack, $body)

                    $a = @($tool, $pack, '--port', "$dport", '--kbps', "$kbps", '--window', "$win",
                           '--burst', "$burst", '--gap', "$gap")
                    if ($hostArg) { $a += @('--host', $hostArg) }
                    if ($wipe)    { $a += '--wipe' }

                    Set-Content -LiteralPath $logFile -Value ('pack: ' + $name + '  ' + $len + ' B') -Encoding utf8
                    $script:exit = $null; $script:logSeen = 0; $script:errSeen = $false
                    $script:proc = Start-Process node -PassThru -WindowStyle Hidden -ArgumentList $a `
                                     -RedirectStandardOutput $logFile -RedirectStandardError ($logFile + '.err')
                    $j = @{ ok = $true; pack = $pack; pid = $script:proc.Id } | ConvertTo-Json -Compress
                    Write-Resp $stream '200 OK' 'application/json' ([Text.Encoding]::UTF8.GetBytes($j))
                }

                '^/api/log$' {
                    $running = $false
                    $code    = $script:exit
                    $pidNow  = 0
                    if ($script:proc) {
                        try { $pidNow = $script:proc.Id } catch { }
                        try { $running = -not $script:proc.HasExited } catch { $running = $false }
                        if (-not $running -and $null -eq $code) {
                            try { $code = [int]$script:proc.ExitCode } catch { $code = -1 }
                            $script:exit = $code
                        }
                    }
                    $lines = @()
                    if (Test-Path -LiteralPath $logFile) {
                        $all = @(Get-Content -LiteralPath $logFile -ErrorAction SilentlyContinue)
                        if ($all.Count -gt $script:logSeen) {
                            $lines = @($all[$script:logSeen..($all.Count - 1)] | ForEach-Object { "$_" -replace "`r", '' })
                            $script:logSeen = $all.Count
                        }
                    }
                    # the sender's stderr is where "no answer to PING" / "v2.54 cannot report progress" land
                    $errFile = $logFile + '.err'
                    if ($pidNow -ne 0 -and -not $running -and (Test-Path -LiteralPath $errFile) -and -not $script:errSeen) {
                        $e = @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue | Where-Object { "$_".Trim() } | ForEach-Object { "$_" })
                        if ($e.Count) { $lines += $e }
                        $script:errSeen = $true
                    }
                    $pidNow2 = $pidNow
                    $j = @{ running = $running; exit = $code; pid = $pidNow2; lines = @($lines) } |
                         ConvertTo-Json -Compress -Depth 3
                    Write-Resp $stream '200 OK' 'application/json' ([Text.Encoding]::UTF8.GetBytes($j))
                }

                default {
                    Write-Resp $stream '404 Not Found' 'application/json' ([Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"no such path"}'))
                }
            }
        } catch {
            # a bad request must never stop the page server
        } finally {
            try { $client.Close() } catch { }
        }
    }
} finally {
    $listener.Stop()
}
