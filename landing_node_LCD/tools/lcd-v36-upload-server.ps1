#
#  lcd-v36-upload-server.ps1 -- backend for the "CAN upload (V3.6)" window in /lcdui.
#
#  WHY A SEPARATE SERVER. The existing pack upload (/panel/lcd -> tools/lcd-upload.js) is the V2 path: no
#  session, so a V3 node answers NAK 10 to the first BEGIN. Putting a session state machine inside that route
#  would touch the code the serial path depends on. This server is additive: it runs the new sender
#  (tools/lcd-can-v36-upload.js) and nothing else, on its own port, and the main GUI stays untouched.
#
#      powershell -ExecutionPolicy Bypass -File tools\lcd-v36-upload-server.ps1 [-Port 8092] [-Dongle 192.168.1.52]
#
#  ROUTES
#      GET  /                       -> { ok, port, tool, host, kbps }   NO socket is opened here
#      GET  /uid                    -> the UID already known, from the cache - again, nothing on the bus
#      GET  /gui                    -> what the GUI says about the dongle (/api/can/status)
#      GET  /log                    -> { ok, lines[] }        tail of the running/last upload log
#      GET  /identify?kbps=500      -> READ-ONLY: identity request 0x7E0 'I', no session, nothing written.
#                                      Returns uid10 (the 10 of 12 UID bytes the wire carries), floor, flags
#                                      and uid (24 hex) when the tail of 4 hex is cached.
#      GET  /remember?uid=<24 hex>  -> cache the last two UID bytes, keyed by the ten the bus can carry
#      POST /upload?uid=&sid=&gen=&kbps=&host=   body = base64 pack
#                                   -> (blocks) { ok, exit, session, committed, lines[] }
#      POST /probe?uid=&sid=&gen=&kbps=          -> session only, no object is sent
#
#  The window therefore needs no typing: it calls /identify on load, the field fills itself, and only the
#  very first board needs its two off-bus bytes pasted once (/remember makes that permanent).
#
#  It never opens COM5 and never runs the serial sender. It talks to the dongle on TCP 8090 like every other
#  CAN tool, so the dongle must be free (close the CAN link in the main GUI first).
#
param([int]$Port = 8092, [string]$Dongle = '')

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$node = Split-Path $here -Parent
$tool = Join-Path $node 'tools\lcd-can-v36-upload.js'
$outD = Join-Path $here 'out'
New-Item -ItemType Directory -Path $outD -Force | Out-Null
$log = Join-Path $outD 'v36-upload.log'

function W([string]$s) {
    try { Add-Content -LiteralPath $log -Value ((Get-Date).ToString('HH:mm:ss') + '  ' + $s) } catch { }
}
function DongleIp {
    if ($Dongle) { return $Dongle }
    if ($env:ICAN_DONGLE_IP) { return $env:ICAN_DONGLE_IP }
    $f = Join-Path $node 'tools\out\ican-wifi.txt'
    if (Test-Path -LiteralPath $f) {
        $m = [regex]::Match((Get-Content -LiteralPath $f -Raw), '(\d{1,3}(?:\.\d{1,3}){3})')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return '192.168.1.52'
}

$listener = New-Object System.Net.HttpListener
$prefix = "http://127.0.0.1:$Port/"
try { $listener.Prefixes.Add($prefix); $listener.Start() }
catch {
    Write-Host ('cannot listen on ' + $prefix + ': ' + $_.Exception.Message)
    exit 1
}
#  so the window is identifiable in the taskbar, and it stops with start-gui.cmd (see the end of that file).
try { $Host.UI.RawUI.WindowTitle = 'LCD V3.6 CAN upload (8092) - closes with start-gui' } catch { }

Write-Host ('v3.6 upload server on ' + $prefix + '   tool=' + $tool + '   dongle=' + (DongleIp))
Write-Host ('pid ' + $PID + ' - this window is the server. Close it (or run tools\stop-v36-upload.ps1) to stop.')
W ('server start on ' + $prefix)

function Json($obj) { $obj | ConvertTo-Json -Depth 5 -Compress }

# ---------------------------------------------------------------------------------------------------
# OWNERSHIP. The GUI server (port 8088) owns the dongle's single SLCAN socket ($script:CanStream): every
# module - canlab, the CAN doctor, the designer - talks to it through routes, and it leases the link with
# CanBusyUntil while a watch or an upload runs. A tool that opens TCP 8090 itself therefore competes with
# it, and the loser sees "no answer from the dongle".
#
# So this server does not compete: it asks the GUI to RELEASE the link before it runs, and again afterwards,
# through the GUI's own API. Nothing has to be clicked in the main page, and the GUI reopens the link on its
# next poll by itself.
#
function GuiApi([string]$path) {
    foreach ($p in @(8088, 8080)) {
        try {
            $r = Invoke-WebRequest ("http://127.0.0.1:$p" + $path) -UseBasicParsing -TimeoutSec 6
            return @{ ok = $true; port = $p; body = [string]$r.Content }
        } catch { }
    }
    return @{ ok = $false; port = 0; body = '' }
}
function GuiRelease([string]$why, [int]$holdSecs = 0) {
    # hold=SECONDS is the HANDOVER, not just a close: the GUI keeps CanBusyUntil set, so none of its polling
    # routes reopen the dongle while the tool owns it. Without the hold the GUI takes the single client slot
    # back within a poll and the node's answers land in the GUI's stream instead of the tool's.
    $r = GuiApi ('/api/can/close?hold=' + $holdSecs)
    if ($r.ok) { W ('gui[' + $r.port + '] released the link, hold ' + $holdSecs + ' s (' + $why + '): ' + $r.body); return $true }
    W ('gui not reachable for /api/can/close (' + $why + ') - the dongle may already be free')
    return $false
}


# ---- asynchronous run state -------------------------------------------------------------------------
# The listener loop serves ONE request at a time. A run used to execute INSIDE the /upload request
# (blocking while($proc.HasExited)), so every /log poll queued behind it and the window could not show
# progress at all until the whole transfer was over. Now /upload just STARTS the sender, and a later
# /log poll finalises it (exit code, session verdict, committed count) via Complete-Run.
$script:RunProc   = $null
$script:RunMeta   = $null
$script:RunDone   = $null
$script:RunHoldAt = [datetime]::MinValue

function Complete-Run {
    $p = $script:RunProc
    $m = $script:RunMeta
    if (-not $p -or -not $m) { return }
    if (-not $p.HasExited) { return }
    $p.Refresh()                                # ExitCode is only trustworthy after a refresh
    $exit = [int]$p.ExitCode
    Remove-Item -LiteralPath $m.runningFlag -ErrorAction SilentlyContinue
    $out = @()
    if (Test-Path -LiteralPath $m.runLog) { $out += @(Get-Content -LiteralPath $m.runLog -ErrorAction SilentlyContinue) }
    if (Test-Path -LiteralPath $m.runErr) { $out += @(Get-Content -LiteralPath $m.runErr -ErrorAction SilentlyContinue) }
    foreach ($ln in $out) { W ('  ' + [string]$ln) }
    $lines = @($out | ForEach-Object { [string]$_ })
    $text = $lines -join "`n"
    $ses = if ($text -match '8B 00 SES_ACCEPT') { 'accepted' }
           elseif ($text -match 'session open')  { 'accepted' }
           elseif ($text -match 'SES_NET')       { 'net' }
           elseif ($text -match 'SES_STALE_GEN') { 'stale-gen' }
           elseif ($text -match 'SES_UID_BAD')   { 'uid-bad' }
           elseif ($text -match 'SES_UID\)')     { 'uid-wanted' }
           elseif ($text -match 'SES_BAD_ID')    { 'bad-id' }
           elseif ($text -match 'NAK 10')        { 'no-session' }
           elseif ($text -match 'no IDENT')      { 'no-node' }
           else                                  { 'unknown' }
    $committed = 0
    $mm = [regex]::Match($text, 'RESULT: (\d+) committed, (\d+) failed')
    if ($mm.Success) { $committed = [int]$mm.Groups[1].Value }
    $null = GuiRelease ($m.name + ' done') 0    # hand the bus back at once
    $script:RunDone = @{ ok = ($exit -eq 0); done = $true; running = $false; exit = $exit; session = $ses
                         committed = $committed; uid = $m.u; kbps = $m.kbps; host = $m.ip
                         gui = $(if ($m.released) { 'released the link' } else { 'GUI not reachable - ran alone' })
                         lines = $lines }
    $script:RunProc = $null
    $script:RunMeta = $null
}

while ($listener.IsListening) {
    $ctx = $null
    try { $ctx = $listener.GetContext() } catch { break }
    $req = $ctx.Request
    $res = $ctx.Response
    $res.Headers['Access-Control-Allow-Origin'] = '*'
    $res.Headers['Access-Control-Allow-Headers'] = 'Content-Type'
    $res.Headers['Access-Control-Allow-Methods'] = 'GET,POST,OPTIONS'
    if ($req.HttpMethod -eq 'OPTIONS') { $res.StatusCode = 204; $res.Close(); continue }

    $q = $req.Url.Query
    $path = $req.Url.AbsolutePath.ToLower()
    # /probe/ and /probe must be the same route: the window built '/probe' + '/?uid=...' and every click
    # answered "unknown route" while the identify button (no query builder) kept working.
    if ($path.Length -gt 1 -and $path.EndsWith('/')) { $path = $path.TrimEnd('/') }

    function Send([string]$body) {
        try {
            if ($null -eq $body -or $body -eq '') { $body = '{"ok":false,"error":"handler produced no body"}' }
            $b = [Text.Encoding]::UTF8.GetBytes($body)
            $res.ContentType = 'application/json'
            $res.ContentLength64 = $b.Length
            $res.OutputStream.Write($b, 0, $b.Length)
            $res.Close()
            W ('SEND ' + $b.Length + ' B  ' + $body.Substring(0, [Math]::Min(90, $body.Length)))
        } catch { W ('SEND FAILED: ' + $_.Exception.Message) }
    }
    function Q([string]$k, [string]$d) {
        $m = [regex]::Match($q, '[?&]' + $k + '=([^&]*)')
        if ($m.Success) { return [Uri]::UnescapeDataString($m.Groups[1].Value) }
        return $d
    }

    if ($path -eq '/') {
        # NO SOCKET IS OPENED HERE, ON PURPOSE.
        # The dongle serves ONE client. This route used to do a TcpClient connect to 8090 as a "reachability"
        # check, and the /lcdui panel calls it on every load - so the page itself took the dongle's single
        # client slot away from the GUI (whose own startup sweep then reports "its listener is taken by one
        # client"), and a connect/abandon cycle per page load is what upsets the bridge.
        # The link state is read through the GUI's API instead: GET /gui.
        Send (Json @{ ok = $true; port = $Port; tool = $tool; host = (DongleIp); kbps = 500
                      link = 'read GET /gui - this server never opens 8090 unless you run a session' })
        continue
    }

    if ($path -eq '/uid') {
        # The UID that is already known, WITHOUT touching the bus. Keyed by the ten bytes the identity answer
        # carries, so the window can fill the field on load and never connect to the dongle just to be useful.
        $cache = Join-Path $outD 'v36-uid-cache.json'
        $first = ''
        $tail = ''
        if (Test-Path -LiteralPath $cache) {
            try {
                $o = Get-Content -LiteralPath $cache -Raw | ConvertFrom-Json
                foreach ($p in $o.PSObject.Properties) { if (-not $first) { $first = [string]$p.Name; $tail = [string]$p.Value } }
            } catch { }
        }
        Send (Json @{ ok = [bool]$first; uid10 = $first; tail = $tail
                      uid = $(if ($first) { $first + $tail } else { '' })
                      source = 'tools\out\v36-uid-cache.json - nothing was sent to the node' })
        continue
    }

    if ($path -eq '/gui') {
        # separate on purpose: asking the GUI costs up to its own timeout, and a status line must not stall
        $g = GuiApi '/api/can/status'
        Send (Json @{ ok = $g.ok; port = $g.port; body = $g.body })
        continue
    }
    if ($path -eq '/log') {
        # LIVE view of the run. A run is started by /upload (which returns at once now); this route tails the
        # sender's stdout file while it runs and, once the process has exited, answers with the final result
        # (exit code, session verdict, committed count, full lines) so the window can finish the transaction.
        if ($script:RunProc -and $script:RunProc.HasExited) { Complete-Run }
        if ($script:RunProc) {
            # RENEW THE GUI HOLD while the run is going. The hold is what stops the GUI's polling routes from
            # reopening the link and taking the dongle's single client slot back mid-upload (that is exactly
            # what happened when an 18-object pack outlived the initial 300 s hold: every answer went to the
            # GUI and the uploader saw "BEGIN unanswered").
            if (((Get-Date) - $script:RunHoldAt).TotalSeconds -gt 20) {
                $null = GuiRelease 'hold renew' 120
                $script:RunHoldAt = Get-Date
            }
            $runLog = Join-Path $outD 'v36-run.log'
            $lines = @()
            if (Test-Path -LiteralPath $runLog) {
                $lines = @(Get-Content -LiteralPath $runLog -Tail 200 -ErrorAction SilentlyContinue | ForEach-Object { [string]$_ })
            }
            Send (Json @{ ok = $true; running = $true; done = $false; lines = $lines })
            continue
        }
        if ($script:RunDone) {
            Send (Json $script:RunDone)
            continue
        }
        $runLog = Join-Path $outD 'v36-run.log'
        $lines = @()
        if (Test-Path -LiteralPath $runLog) {
            $lines = @(Get-Content -LiteralPath $runLog -Tail 120 -ErrorAction SilentlyContinue | ForEach-Object { [string]$_ })
        }
        $running = Test-Path -LiteralPath (Join-Path $outD 'v36-running.txt')
        Send (Json @{ ok = $true; running = $running; done = $false; lines = $lines })
        continue
    }

    if ($path -eq '/identify') {
        # ASK THE NODE WHO IT IS - no UID needed from the operator. The identity request (0x7E0 'I') is
        # read-only: no session, no object, nothing written to the node.
        # The wire carries TEN of the twelve UID bytes (proto.h:65: part 1 = uid[6..9] + floor + flags).
        # The last two are completed from a cache keyed by those ten, so the SECOND run needs no typing at
        # all. The first run gets them from the console "id: uid=" line (/remember stores them).
        $kbps = Q 'kbps' '500'
        $ip   = Q 'host' (DongleIp)
        Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  /identify  ' + $kbps + 'k') -Encoding utf8
        $argv = @($tool, '--identify', '--host', $ip, '--port', '8090', '--kbps', $kbps)
        $released = GuiRelease 'identify' 60
        if ($released) { Start-Sleep -Milliseconds 700 }
        W ('running: node ' + ($argv -join ' '))
        $out = & node @argv 2>&1
        $exit = $LASTEXITCODE
        foreach ($ln in $out) { W ('  ' + [string]$ln) }
        $lines = @($out | ForEach-Object { [string]$_ })
        $text = $lines -join "`n"
        $null = GuiRelease 'identify done' 0          # hand the bus straight back
        $uid10 = ''
        $floor = ''
        $flags = ''
        $m = [regex]::Match($text, 'IDENT10\s+([0-9A-Fa-f]{20})')
        if ($m.Success) { $uid10 = $m.Groups[1].Value.ToUpper() }
        $m = [regex]::Match($text, 'FLOOR\s+(\d+)')
        if ($m.Success) { $floor = $m.Groups[1].Value }
        $m = [regex]::Match($text, 'FLAGS\s+0x([0-9A-Fa-f]{2})')
        if ($m.Success) { $flags = $m.Groups[1].Value.ToUpper() }
        $uid = ''
        $tail = ''
        if ($uid10) {
            $cache = Join-Path $outD 'v36-uid-cache.json'
            $map = @{}
            if (Test-Path -LiteralPath $cache) {
                try {
                    $o = Get-Content -LiteralPath $cache -Raw | ConvertFrom-Json
                    foreach ($p in $o.PSObject.Properties) { $map[$p.Name] = [string]$p.Value }
                } catch { }
            }
            if ($map.ContainsKey($uid10)) { $tail = $map[$uid10]; $uid = $uid10 + $tail }
        }
        Send (Json @{ ok = ($exit -eq 0); exit = $exit; uid10 = $uid10; tail = $tail; uid = $uid
                      floor = $floor; flags = $flags; kbps = $kbps; host = $ip
                      dongle = $(if ($exit -eq 0) { 'answered' } else { 'no answer' })
                      gui = $(if ($released) { 'released the link' } else { 'GUI not reachable - ran alone' })
                      lines = $lines })
        continue
    }
    if ($path -eq '/remember') {
        # store the two bytes the bus cannot carry, keyed by the ten it can: 92B94754313835014132 -> 3433
        $uid = (Q 'uid' '')
        $uid = $uid -replace '[^0-9A-Fa-f]', ''
        $uid = $uid.ToUpper()
        if ($uid.Length -ne 24) { Send (Json @{ ok = $false; error = 'uid must be 24 hex characters' }); continue }
        $cache = Join-Path $outD 'v36-uid-cache.json'
        $map = [ordered]@{}
        if (Test-Path -LiteralPath $cache) {
            try {
                $o = Get-Content -LiteralPath $cache -Raw | ConvertFrom-Json
                foreach ($p in $o.PSObject.Properties) { $map[$p.Name] = [string]$p.Value }
            } catch { }
        }
        $map[$uid.Substring(0, 20)] = $uid.Substring(20, 4)
        (($map | ConvertTo-Json -Compress)) | Set-Content -LiteralPath $cache -Encoding utf8
        W ('remembered uid tail for ' + $uid.Substring(0, 20) + ' -> ' + $uid.Substring(20, 4))
        Send (Json @{ ok = $true; uid = $uid })
        continue
    }

    if ($path -eq '/upload' -or $path -eq '/probe') {
        $uid  = Q 'uid' ''
        $sid  = Q 'sid' '1'
        $gen  = Q 'gen' ''
        $kbps = Q 'kbps' '500'
        $ip   = Q 'host' (DongleIp)
        $u    = ($uid -replace '[^0-9A-Fa-f]', '')
        if ($u.Length -ne 24) {
            Send (Json @{ ok = $false; session = 'no-uid'
                          error = ('uid must be 24 hex characters, got ' + $u.Length +
                                   ' - take it from the node console "id: uid=" line') })
            continue
        }
        if ($path -eq '/upload' -and $req.HttpMethod -ne 'POST') {
            Send (Json @{ ok = $false; error = 'POST required' }); continue
        }
        if ($script:RunProc -and -not $script:RunProc.HasExited) {
            Send (Json @{ ok = $false; error = 'a run is already in progress - wait for it to finish' }); continue
        }

        Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $path +
                                              '  uid=' + $u + '  ' + $kbps + 'k') -Encoding utf8
        $packFile = Join-Path $outD 'v36-upload-pack.bin'
        if ($path -eq '/upload') {
            $ms = New-Object IO.MemoryStream
            $req.InputStream.CopyTo($ms)
            $b64 = [Text.Encoding]::UTF8.GetString($ms.ToArray())
            try { $bytes = [Convert]::FromBase64String($b64) }
            catch { Send (Json @{ ok = $false; error = 'body is not base64' }); continue }
            [IO.File]::WriteAllBytes($packFile, $bytes)
            W ('pack ' + $bytes.Length + ' B')
            $argv = @($tool, $packFile)
        } else {
            # probe = open the session and send nothing: an empty PK02 pack has zero objects
            $empty = Join-Path $outD 'v36-empty.pkr'
            [IO.File]::WriteAllBytes($empty, [byte[]]@(0x50, 0x4B, 0x30, 0x32, 0x00))
            $argv = @($tool, $empty)
        }
        $argv += @('--uid', $u, '--sid', $sid, '--host', $ip, '--port', '8090', '--kbps', $kbps)
        if ($gen) { $argv += @('--gen', $gen) }
        if ((Q 'raw' '0') -eq '1') { $argv += @('--raw') }      # every SLCAN line in and out, verbatim
        $onlyIdx = Q 'obj' ''
        if ($onlyIdx -match '^\d+$' -and [int]$onlyIdx -gt 0) { $argv += @('--only-index', $onlyIdx, '--tries', '4') }
        $onlyList = ((Q 'only' '') -replace '[^0-9,]', '').Trim(',')
        if ($onlyList -match '\d') {
            $argv += @('--only-list', $onlyList, '--tries', '4')
            W ('chosen objects: ' + $onlyList)
        }
        $settle = Q 'settle' ''
        if ($settle -match '^\d+$') { $argv += @('--settle', $settle) }   # ms after each commit (default 3500)

        # hand the dongle over through the GUI's own API, so nothing has to be clicked in the main page.
        # The HOLD is what makes the handover stick: without it the GUI's next poll reopens the link and the
        # node's answers go to the GUI, which reads on the bus as "the node did not answer".
        $holdSecs = $(if ($path -eq '/upload') { 300 } else { 60 })
        $released = GuiRelease $path.TrimStart('/') $holdSecs
        if ($released) { Start-Sleep -Milliseconds 700 }

        W ('running: node ' + ($argv -join ' '))
        # stdout/stderr go to a FILE, not a captured variable: the window polls /log while the run is going, so
        # the operator sees frames moving (and which object is in flight) instead of a blank "working …".
        $runLog = Join-Path $outD 'v36-run.log'
        $runErr = Join-Path $outD 'v36-run.err'
        $runningFlag = Join-Path $outD 'v36-running.txt'
        Remove-Item -LiteralPath $runLog, $runErr -ErrorAction SilentlyContinue
        Set-Content -LiteralPath $runningFlag -Value (Get-Date).ToString('HH:mm:ss') -Encoding ascii
        $proc = Start-Process -FilePath 'node' -ArgumentList $argv -NoNewWindow -PassThru `
                -RedirectStandardOutput $runLog -RedirectStandardError $runErr
        # ASYNCHRONOUS. This route answers at once; /log follows the run and finalises it (Complete-Run).
        # That is what makes the window's log and progress bar live: the listener loop is free to answer
        # /log polls while the sender is running.
        $script:RunProc = $proc
        $script:RunMeta = @{ u = $u; kbps = $kbps; ip = $ip; name = $path.TrimStart('/'); released = $released
                             runLog = $runLog; runErr = $runErr; runningFlag = $runningFlag }
        $script:RunDone = $null
        $script:RunHoldAt = Get-Date
        W ('started pid ' + $proc.Id + ' - /log polls it')
        Send (Json @{ ok = $true; started = $true; running = $true; done = $false; pid = $proc.Id })
        continue
    }

    Send (Json @{ ok = $false; error = 'unknown route' })
}
