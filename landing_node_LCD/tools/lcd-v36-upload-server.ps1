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
#      GET  /status                 -> { ok, running, mine, kind, pid, started, ageSecs } - what runs NOW
#      GET  /cancel (or POST)       -> { ok, cancelled, killed[] } - stop the run (own, serial or leftover)
#
#  The window therefore needs no typing: it calls /identify on load, the field fills itself, and only the
#  very first board needs its two off-bus bytes pasted once (/remember makes that permanent).
#
#  It never opens COM5 and never runs the serial sender. It talks to the dongle on TCP 8090 like every other
#  CAN tool, so the dongle must be free (close the CAN link in the main GUI first).
#
param(
    [int]$Port = 8092,
    [string]$Dongle = '',
    # V4.7 (start-gui.cmd): the pid of the launcher window that started this server.  The server checks
    # it once a second and, when it is gone (window closed with X, Ctrl+C, crash - none of which runs
    # any cleanup), stops its node senders and exits by itself.  Without it the server outlives the
    # window for ever and the next start finds "upload server 8092 is already running" with the OLD
    # code still listening.  0 = watch nobody (started by hand).
    [int]$OwnerPid = 0,
    # Test hooks only (defaults are the production paths): the offline V4.4 GUI/server test starts its own
    # instance on a free port with a mock uploader, a temporary out directory and no GUI hand-over, so it
    # touches neither tools\out, the real uploader, the GUI nor the dongle.
    [string]$OutDir = '',
    [switch]$NoGuiRelease
)

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$node = Split-Path $here -Parent
# 2026-12-26: the V3.6 uploader (lcd-can-v36-upload.js), the V4.4 uploader (lcd-can-v44-upload.js) and its
# request->plan helper (v44-batch-plan.js) were REMOVED together with their routes (/upload, /probe,
# /v44/*): two uploaders competing for the dongle's single SLCAN client - and for the shared upload lock -
# was one more way for a V4.6 batch to be refused with "an upload is already in progress (v44, pid ...)".
# The V4.6 broadcast batch is the only uploader left; v44-core.js and v44-attempt.js stay (libraries the
# V4.6 engine requires: frame builders, attempt counter, shared lock).
$tool = Join-Path $node 'tools\lcd-can-v46-upload.js'
# identity scan: every node on the bus, not just the first answer (tools\lcd-can-identify.js)
$identifyTool = Join-Path $node 'tools\lcd-can-identify.js'
$outD = if ($OutDir) { $OutDir } else { Join-Path $here 'out' }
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

Write-Host ('upload server on ' + $prefix + '   tool=' + $tool + '   dongle=' + (DongleIp))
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
    if ($NoGuiRelease) { W ('gui hand-over skipped (-NoGuiRelease, ' + $why + ')'); return $false }
    # hold=SECONDS is the HANDOVER, not just a close: the GUI keeps CanBusyUntil set, so none of its polling
    # routes reopen the dongle while the tool owns it. Without the hold the GUI takes the single client slot
    # back within a poll and the node's answers land in the GUI's stream instead of the tool's.
    $r = GuiApi ('/api/can/close?hold=' + $holdSecs)
    if ($r.ok) { W ('gui[' + $r.port + '] released the link, hold ' + $holdSecs + ' s (' + $why + '): ' + $r.body); return $true }
    W ('gui not reachable for /api/can/close (' + $why + ') - the dongle may already be free')
    return $false
}


# ---- ONE UPLOAD AT A TIME ---------------------------------------------------------------------------
# The GUI server (tools\icangui-web.ps1, route /panel/lcd -> tools\lcd-upload-uart.ps1) and this server both
# put a pack on the SAME node: one over the PROGRAM lead (COM5), one over the dongle's CAN link. Left free
# to overlap they also destroy each other's session (the COM5 sender runs ftdi-boot -> the node reboots ->
# the CAN session answers NAK_NO_SESSION / SES_STALE_GEN), which is what happened on 2026-12-19. So both
# servers obey ONE lock file, in the folder every tool already shares:
#
#     landing_node_LCD\tools\out\upload-lock.txt    kind=can|serial|v2can|identify   pid=<child pid>   started=<time>
#
# A lock whose pid is gone is stale and is removed on sight; /cancel kills by the pid in the lock, so it can
# also stop a upload that a serial sender (or an earlier server instance) left behind.
# The shared upload lock lives in the server's own out dir.  With the default -OutDir that IS
# tools\out, where both uploaders take it; -OutDir <temp> (the mock test instances) keeps its lock
# there too, so a real upload running in tools\out can never disturb a test instance.
$lockFile = Join-Path $outD 'upload-lock.txt'

function Stop-Tree([int]$procId) {
    # kill the children first (powershell lcd-upload-uart.ps1 -> ftdi-boot.ps1), then the process itself
    try {
        foreach ($k in @(Get-CimInstance Win32_Process -Filter ('ParentProcessId=' + $procId) -ErrorAction SilentlyContinue)) {
            Stop-Tree ([int]$k.ProcessId)
        }
    } catch { }
    try { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue } catch { }
}

function Read-UploadLock {
    if (-not (Test-Path -LiteralPath $lockFile)) { return $null }
    $kind = ''; $lpid = 0; $started = ''
    try {
        foreach ($ln in @(Get-Content -LiteralPath $lockFile -ErrorAction SilentlyContinue)) {
            if ($ln -match '^kind=(.*)$') { $kind = $Matches[1].Trim() }
            elseif ($ln -match '^pid=(\d+)') { $lpid = [int]$Matches[1] }
            elseif ($ln -match '^started=(.*)$') { $started = $Matches[1].Trim() }
        }
    } catch { }
    if ($lpid -le 0) { Remove-Item -LiteralPath $lockFile -ErrorAction SilentlyContinue; return $null }
    $alive = $false
    try { $alive = [bool](Get-Process -Id $lpid -ErrorAction SilentlyContinue) } catch { }
    if (-not $alive) { Remove-Item -LiteralPath $lockFile -ErrorAction SilentlyContinue; return $null }
    return @{ kind = $kind; pid = $lpid; started = $started }
}

function Write-UploadLock([string]$kind, [int]$lpid) {
    try {
        New-Item -ItemType Directory -Path (Split-Path -Path $lockFile -Parent) -Force | Out-Null
        @('kind=' + $kind, 'pid=' + $lpid, 'started=' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) |
            Set-Content -LiteralPath $lockFile -Encoding ascii
    } catch { W ('lock write failed: ' + $_.Exception.Message) }
}

function Clear-UploadLock([int]$lpid) {
    try {
        $cur = Read-UploadLock
        if ($cur -and $cur.pid -eq $lpid) { Remove-Item -LiteralPath $lockFile -ErrorAction SilentlyContinue }
    } catch { }
}

# The run flag (v36-running.txt) now carries the pid: a run left behind by a server that was killed is still
# recognised as running, and a flag whose process is gone is never reported as "running" for ever.
function Read-RunFlag {
    $f = Join-Path $outD 'v36-running.txt'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    $raw = ''
    try { $raw = [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch { }
    $fpid = 0; $fstart = ''
    if ($raw -match 'pid=(\d+)') { $fpid = [int]$Matches[1] }
    if ($raw -match 'started=([0-9:]+)') { $fstart = $Matches[1] }
    if ($fpid -le 0) { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue; return $null }
    $alive = $false
    try { $alive = [bool](Get-Process -Id $fpid -ErrorAction SilentlyContinue) } catch { }
    if (-not $alive) { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue; return $null }
    return @{ pid = $fpid; started = $fstart }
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
$script:RunStart  = [datetime]::MinValue   # when the run started (RunHoldAt is renewed every 20 s by /log)

function Complete-Run {
    $p = $script:RunProc
    $m = $script:RunMeta
    if (-not $p -or -not $m) { return }
    if (-not $p.HasExited) { return }
    $p.Refresh()                                # ExitCode is only trustworthy after a refresh
    $exit = [int]$p.ExitCode
    Remove-Item -LiteralPath $m.runningFlag -ErrorAction SilentlyContinue
    Clear-UploadLock ([int]$p.Id)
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

# ---- V4.4 batch run state (additive; the legacy run state above is untouched) -----------------------
# The V4.4 uploader takes the shared upload lock itself (tools\out\upload-lock.txt, kind=v44) for its own
# pid: this server never writes a lock for a V4.4 run (it would block the uploader out of its own lock).
# The server only starts the process, tails its log and reports its exit - it never cancels it (the
# uploader cannot confirm an abort; killing it leaves the attempt counter in 'allocating', which the next
# run reports as RECOVERY REQUIRED).
$script:V44Proc   = $null
$script:V44Meta   = $null
$script:V44Done   = $null
$script:V44Start  = [datetime]::MinValue
$script:V44HoldAt = [datetime]::MinValue
$v44RunLog   = Join-Path $outD 'v44-run.log'
$v44RunErr   = Join-Path $outD 'v44-run.err'
$v44RunFlag  = Join-Path $outD 'v44-running.txt'
# Graceful stop request for the V4.4 uploader (POST /v44/stop, the "stop V4.4 batch" button).  The
# uploader reads it between bursts and aborts the attempt it holds with ABORT2, so the counter goes
# back to idle and no operator recovery is needed.  It is NEVER a kill: killing the uploader mid-object
# is exactly what leaves the counter 'allocating' -> RECOVERY REQUIRED.
$v44StopFlag = Join-Path $outD 'v44-stop.txt'

function Quote-Arg([string]$a) {
    if ($a -match '[\s"]') { return '"' + ($a -replace '"', '\"') + '"' }
    return $a
}

function Read-V44Flag {
    if (-not (Test-Path -LiteralPath $v44RunFlag)) { return $null }
    $raw = ''
    try { $raw = [string](Get-Content -LiteralPath $v44RunFlag -Raw -ErrorAction SilentlyContinue) } catch { }
    $fpid = 0
    if ($raw -match 'pid=(\d+)') { $fpid = [int]$Matches[1] }
    if ($fpid -le 0) { Remove-Item -LiteralPath $v44RunFlag -ErrorAction SilentlyContinue; return $null }
    $alive = $false
    try { $alive = [bool](Get-Process -Id $fpid -ErrorAction SilentlyContinue) } catch { }
    if (-not $alive) { Remove-Item -LiteralPath $v44RunFlag -ErrorAction SilentlyContinue; return $null }
    return @{ pid = $fpid }
}

# Only COMPLETE lines of the V4.4 run log: an incomplete tail (a line node has not finished writing yet)
# is withheld so the client's "from" line number never counts half a line.  The next poll returns it whole.
function Read-V44LogLines {
    if (-not (Test-Path -LiteralPath $v44RunLog)) { return @() }
    $raw = ''
    try { $raw = [string](Get-Content -LiteralPath $v44RunLog -Raw -ErrorAction SilentlyContinue) } catch { $raw = '' }
    if (-not $raw) { return @() }
    $parts = @($raw -split "`n")
    $parts = @($parts | Select-Object -First ($parts.Count - 1))     # drop '' (ended on \n) or the partial tail
    return @($parts | ForEach-Object { $_.TrimEnd("`r") })
}

# READ-ONLY view of the V4.4 attempt counter (tools\out\v44-attempt.txt).  The server never writes,
# provisions, retires or repairs it - it only reports what the uploader's own state is, so the window
# can say whether a stopped batch left the counter 'allocating' (operator recovery required) or 'idle'
# (nothing to recover: the next batch may start).  Mirrors tools/v44-attempt.js load(): format 1,
# series, last 0..65535, state idle|allocating|recovery; anything else is 'corrupt'.
function Read-V44Counter {
    $f = Join-Path $outD 'v44-attempt.txt'
    if (-not (Test-Path -LiteralPath $f)) { return @{ status = 'unprovisioned'; last = 0; state = ''; series = '' } }
    $raw = ''
    try { $raw = [string](Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue) } catch { }
    $k = @{}
    foreach ($ln in ($raw -split "`r?`n")) {
        $t = $ln.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -gt 0) { $k[$t.Substring(0, $i)] = $t.Substring($i + 1) }
    }
    $st = [string]$k['state']
    if ($k['format'] -ne '1' -or -not $k['series'] -or ($k['last'] -notmatch '^\d+$') -or
        ($st -ne 'idle' -and $st -ne 'allocating' -and $st -ne 'recovery')) {
        return @{ status = 'corrupt'; last = 0; state = ''; series = '' }
    }
    $s = if ($st -eq 'idle') { 'ok' } else { $st }
    return @{ status = $s; last = [int]$k['last']; state = $st; series = [string]$k['series'] }
}

# A V4.4 UID is 24 hex; the identity scan can only hear the first 20 (the bus carries 10 of the 12
# bytes).  Every full UID submitted with a batch is remembered here, so the next "detect node" can
# complete that node's row by itself.  Same cache file and format as GET /remember.
function Remember-UidTails($nodes) {
    $cache = Join-Path $outD 'v36-uid-cache.json'
    $map = [ordered]@{}
    if (Test-Path -LiteralPath $cache) {
        try {
            $o = Get-Content -LiteralPath $cache -Raw | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) { $map[$p.Name] = [string]$p.Value }
        } catch { }
    }
    $changed = $false
    foreach ($n in @($nodes)) {
        $u = (([string]$n.uid) -replace '[^0-9A-Fa-f]', '').ToUpper()
        if ($u.Length -ne 24) { continue }
        $k = $u.Substring(0, 20); $t = $u.Substring(20, 4)
        if ($map[$k] -ne $t) { $map[$k] = $t; $changed = $true; W ('remembered uid tail ' + $k + ' -> ' + $t) }
    }
    if ($changed) { (($map | ConvertTo-Json -Compress)) | Set-Content -LiteralPath $cache -Encoding utf8 }
}

function Complete-V44Run {
    $p = $script:V44Proc
    $m = $script:V44Meta
    if (-not $p -or -not $m) { return }
    if (-not $p.HasExited) { return }
    $p.Refresh()
    $exit = [int]$p.ExitCode
    Remove-Item -LiteralPath $m.runningFlag -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $v44StopFlag -ErrorAction SilentlyContinue
    $out = @()
    if (Test-Path -LiteralPath $m.runLog) { $out += @(Read-V44LogLines) }
    if (Test-Path -LiteralPath $m.runErr) { $out += @(Get-Content -LiteralPath $m.runErr -ErrorAction SilentlyContinue) }
    $lines = @($out | ForEach-Object { [string]$_ })
    $text = $lines -join "`n"
    $recovery = [bool]($text -match 'RECOVERY REQUIRED')
    $provision = [bool]($text -match 'PROVISIONING REQUIRED')
    $cm = 0; $fl = 0; $uk = 0
    $mm = [regex]::Match($text, 'RESULT: (\d+) committed, (\d+) failed, (\d+) unknown')
    if ($mm.Success) { $cm = [int]$mm.Groups[1].Value; $fl = [int]$mm.Groups[2].Value; $uk = [int]$mm.Groups[3].Value }
    $null = GuiRelease 'v44 batch done' 0
    $script:V44Done = @{ ok = ($exit -eq 0); done = $true; running = $false; exit = $exit
                         recovery = $recovery; provision = $provision; committed = $cm; failed = $fl; unknown = $uk
                         lines = $lines; nodes = $m.nodes }
    $script:V44Proc = $null
    $script:V44Meta = $null
    W ('v44 run finished exit ' + $exit + ' recovery=' + $recovery + ' lines=' + $lines.Count)
}

# =============================== V4.6 broadcast batch state (additive) =============================
# Same process-management pattern as V4.4 and SEPARATE state: the two modes never share a run slot, a
# log or a status, and neither route changes the other's files.  tools\lcd-can-v46-upload.js is a CLI
# like the V4.4 uploader; the server only starts it, tails its log and reports its exit.
# The V4.6 batch journal (tools\out\v46-journal.json) is written by the uploader.  A journal whose state
# is still 'running' means the batch did not close (host restart, killed process): the server refuses a
# new batch and offers /v46/recover, which re-runs the SAME plan through a fresh reconciliation
# (SID re-assignment + session re-open + OP_BATCH check of every node before any DATA is sent).
$v46Tool     = Join-Path $node 'tools\lcd-can-v46-upload.js'
$v46PlanTool = Join-Path $node 'tools\v46-batch-plan.js'
$script:V46Proc   = $null
$script:V46Meta   = $null
$script:V46Done   = $null
$script:V46Start  = [datetime]::MinValue
$script:V46HoldAt = [datetime]::MinValue
$v46RunLog   = Join-Path $outD 'v46-run.log'
$v46RunErr   = Join-Path $outD 'v46-run.err'
$v46RunFlag  = Join-Path $outD 'v46-running.txt'
$v46StopFlag = Join-Path $outD 'v46-stop.txt'
$v46Journal  = Join-Path $outD 'v46-journal.json'

function Read-V46Flag {
    if (-not (Test-Path -LiteralPath $v46RunFlag)) { return $null }
    $raw = ''
    try { $raw = [string](Get-Content -LiteralPath $v46RunFlag -Raw -ErrorAction SilentlyContinue) } catch { }
    $fpid = 0
    if ($raw -match 'pid=(\d+)') { $fpid = [int]$Matches[1] }
    if ($fpid -le 0) { Remove-Item -LiteralPath $v46RunFlag -ErrorAction SilentlyContinue; return $null }
    $alive = $false
    try { $alive = [bool](Get-Process -Id $fpid -ErrorAction SilentlyContinue) } catch { }
    if (-not $alive) { Remove-Item -LiteralPath $v46RunFlag -ErrorAction SilentlyContinue; return $null }
    return @{ pid = $fpid }
}

function Read-V46LogLines {
    if (-not (Test-Path -LiteralPath $v46RunLog)) { return @() }
    $raw = ''
    try { $raw = [string](Get-Content -LiteralPath $v46RunLog -Raw -ErrorAction SilentlyContinue) } catch { $raw = '' }
    if (-not $raw) { return @() }
    $parts = @($raw -split "`n")
    $parts = @($parts | Select-Object -First ($parts.Count - 1))
    return @($parts | ForEach-Object { $_.TrimEnd("`r") })
}

# READ-ONLY view of the V4.6 journal (the uploader owns the file).
function Read-V46Journal {
    if (-not (Test-Path -LiteralPath $v46Journal)) { return $null }
    try { return (Get-Content -LiteralPath $v46Journal -Raw | ConvertFrom-Json) } catch { return $null }
}

# SELF-HEALING JOURNAL (2026-12-26).  A journal that still says state=running while NO uploader process
# exists is STALE: the sender was killed - server restart, stop-v36-upload.ps1, a crash - and a killed
# process cannot close its own journal.  Left alone it blocks every later start with
# "a previous V4.6 batch did not close ... POST /v46/recover" until somebody presses recover.
# So: when no sender is alive, close it here as failed and let the next start go ahead.  Nothing is lost by
# that - a V4.6 batch always begins from scratch (SID re-assignment, new generation, an OP_BATCH check of
# every node before any DATA), which IS the reconciliation the recover button performs.
# Returns $true when it closed a stale journal.
function Close-StaleV46Journal {
    $j = Read-V46Journal
    if (-not $j) { return $false }
    if ([string]$j.state -ne 'running') { return $false }
    $live = $false
    if ($script:V46Proc -and -not $script:V46Proc.HasExited) { $live = $true }
    else {
        $f = Read-V46Flag                       # removed when its pid is gone; non-null only while alive
        if ($f -and $f.pid) { $live = $true }
    }
    if ($live) { return $false }
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $j.state  = 'closed'
    $j.ok     = $false
    $j.error  = 'the uploader process was gone (server restart, kill or crash) - this journal was closed automatically; nothing was resumed'
    $j.closed = $now
    try {
        # UTF-8 WITHOUT BOM: the uploader reads it with JSON.parse(fs.readFileSync(file,'utf8')), and a BOM
        # would make that throw ("Unexpected token") - Set-Content -Encoding utf8 writes one in PowerShell 5.1.
        $txt = ($j | ConvertTo-Json -Depth 8)
        [System.IO.File]::WriteAllText($v46Journal, $txt, (New-Object System.Text.UTF8Encoding($false)))
    } catch { return $false }
    W ('stale journal ' + [string]$j.batch + ' (phase ' + [string]$j.phase + ') closed automatically - no uploader process was alive')
    return $true
}

function Complete-V46Run {
    $p = $script:V46Proc
    $m = $script:V46Meta
    if (-not $p -or -not $m) { return }
    if (-not $p.HasExited) { return }
    $p.Refresh()
    $exit = [int]$p.ExitCode
    Remove-Item -LiteralPath $m.runningFlag -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $v46StopFlag -ErrorAction SilentlyContinue
    $out = @()
    if (Test-Path -LiteralPath $m.runLog) { $out += @(Read-V46LogLines) }
    if (Test-Path -LiteralPath $m.runErr) { $out += @(Get-Content -LiteralPath $m.runErr -ErrorAction SilentlyContinue) }
    $lines = @($out | ForEach-Object { [string]$_ })
    $ok = ($exit -eq 0)
    $null = GuiRelease 'v46 batch done' 0
    $script:V46Done = @{ ok = $ok; done = $true; running = $false; exit = $exit; lines = $lines
                         nodes = $m.nodes; pack = $m.pack; journal = (Read-V46Journal) }
    $script:V46Proc = $null
    $script:V46Meta = $null
    W ('v46 run finished exit ' + $exit + ' lines=' + $lines.Count)
}

# V4.7: the server must not outlive the window that started it.  Closing the console runs no cleanup
# code at all, so the launcher passes its own pid (-OwnerPid) and this loop checks it once a second.
# GetContext() blocks for ever, so the accept is done through BeginGetContext + WaitOne(1000): the
# wait wakes up every second, the owner is checked, and the SAME pending accept is waited on again.
function Owner-Alive {
    if ($OwnerPid -le 0) { return $true }
    return [bool](Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue)
}
function Stop-ByOwner {
    W ('owner pid ' + $OwnerPid + ' is gone (the window was closed) - stopping the senders and exiting')
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object {
            $_.CommandLine -and ($_.CommandLine -match 'lcd-can-v46-upload|lcd-can-v46-floor|lcd-can-identify|v46-batch-plan') })) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
    }
    try { $null = GuiRelease 'owner gone' 0 } catch { }
    try { $listener.Stop(); $listener.Close() } catch { }
    exit 0
}

while ($listener.IsListening) {
    $ctx = $null
    if ($OwnerPid -gt 0) {
        $iar = $null
        try { $iar = $listener.BeginGetContext($null, $null) } catch { break }
        $signalled = $false
        while (-not $signalled) {
            if ($iar.AsyncWaitHandle.WaitOne(1000)) { $signalled = $true; break }
            if (-not (Owner-Alive)) { Stop-ByOwner }
        }
        try { $ctx = $listener.EndGetContext($iar) } catch { break }
    } else {
        try { $ctx = $listener.GetContext() } catch { break }
    }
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
    if ($path -eq '/status') {
        # WHAT IS UPLOADING RIGHT NOW - answered from memory and the lock file, never from the bus. The window
        # polls it every second, so an upload started before the page was refreshed (or left behind by an
        # earlier server instance) is still shown, with its kind, pid and age, and the Cancel button stays up.
        if ($script:RunProc -and $script:RunProc.HasExited) { Complete-Run }
        $mine = [bool]($script:RunProc -and -not $script:RunProc.HasExited)
        $lk = Read-UploadLock
        $kind = ''; $rpid = 0; $started = ''; $age = 0
        if ($mine) {
            $kind = $(if ($script:RunMeta) { [string]$script:RunMeta.name } else { 'upload' })
            $rpid = [int]$script:RunProc.Id
            $t0s = $(if ($script:RunStart -ne [datetime]::MinValue) { $script:RunStart } else { $script:RunHoldAt })
            $started = $t0s.ToString('yyyy-MM-dd HH:mm:ss')
            $age = [int]((Get-Date) - $t0s).TotalSeconds
        } elseif ($lk) {
            $kind = [string]$lk.kind; $rpid = [int]$lk.pid; $started = [string]$lk.started
            try { $age = [int]((Get-Date) - [datetime]::ParseExact($started, 'yyyy-MM-dd HH:mm:ss', $null)).TotalSeconds } catch { }
        }
        Send (Json @{ ok = $true; running = ($mine -or [bool]$lk); mine = $mine; kind = $kind; pid = $rpid
                      started = $started; ageSecs = $age })
        continue
    }

    if ($path -eq '/cancel') {
        # V4.4 (additive guard): a V4.4 batch is NOT cancelled here.  The uploader cannot confirm an abort
        # (no ABORT2 unless it decides to send one), and killing the process leaves the attempt counter in
        # 'allocating' -> the next run reports RECOVERY REQUIRED.  Legacy kinds below are unchanged.
        $lkv = Read-UploadLock
        if (($lkv -and $lkv.kind -eq 'v44') -or ($script:V44Proc -and -not $script:V44Proc.HasExited)) {
            Send (Json @{ ok = $false; cancelled = $false
                          error = 'a V4.4 batch is running and cannot be cancelled safely: the uploader cannot confirm an abort, and killing it leaves the attempt counter in "allocating" (RECOVERY REQUIRED). Let the batch finish.' })
            continue
        }
        # CANCEL UPLOAD. Stops whatever is running: this server's own sender, a serial upload started from
        # the GUI (its pid is in the shared lock), or a run left behind by an earlier server instance. Then
        # the flag and the lock are removed and the dongle is handed back to the GUI. Safe to press when
        # nothing runs (answers ok / killed []).
        $killed = @()
        if ($script:RunProc) {
            $rp = $script:RunProc
            if (-not $rp.HasExited) {
                Stop-Tree ([int]$rp.Id)
                $killed += [int]$rp.Id
                for ($w = 0; $w -lt 20; $w++) {
                    try { $rp.Refresh() } catch { }
                    if ($rp.HasExited) { break }
                    Start-Sleep -Milliseconds 100
                }
            }
            if ($rp.HasExited) {
                Complete-Run
                if ($script:RunDone) { $script:RunDone['cancelled'] = $true }
            } else {
                Clear-UploadLock ([int]$rp.Id)
                Remove-Item -LiteralPath (Join-Path $outD 'v36-running.txt') -ErrorAction SilentlyContinue
                $null = GuiRelease 'cancel' 0
                $script:RunDone = @{ ok = $false; done = $true; running = $false; cancelled = $true; exit = -1
                                     lines = @('cancelled by the operator') }
                $script:RunProc = $null
                $script:RunMeta = $null
            }
        }
        $lk = Read-UploadLock
        if ($lk) {
            Stop-Tree ([int]$lk.pid)
            $killed += [int]$lk.pid
            Clear-UploadLock ([int]$lk.pid)
            Remove-Item -LiteralPath (Join-Path $outD 'v36-running.txt') -ErrorAction SilentlyContinue
            $null = GuiRelease 'cancel' 0
            if (-not $script:RunDone -or -not $script:RunDone['cancelled']) {
                $script:RunDone = @{ ok = $false; done = $true; running = $false; cancelled = $true; exit = -1
                                     lines = @('cancelled by the operator') }
            }
        }
        W ('cancel: killed ' + $(if ($killed.Count) { $killed -join ', ' } else { 'nothing' }))
        Send (Json @{ ok = $true; cancelled = $true; killed = $killed })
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
            # FOLLOW BY ABSOLUTE LINE NUMBER. The window asks ?from=N and receives lines N.. of the run log plus
            # `from` and `total`. It used to get only the LAST 200 lines while the page compared ls.length with
            # its own `seen` counter: past 200 lines every poll returned the same window and the progress bar
            # and the log box froze. Without ?from the tail (200 lines) is returned, as before.
            $runLog = Join-Path $outD 'v36-run.log'
            $all = @()
            if (Test-Path -LiteralPath $runLog) {
                $all = @(Get-Content -LiteralPath $runLog -ErrorAction SilentlyContinue | ForEach-Object { [string]$_ })
            }
            $total = $all.Count
            $fromQ = Q 'from' ''
            if ($fromQ -match '^\d+$') { $from = [int]$fromQ } else { $from = [Math]::Max(0, $total - 200) }
            if ($from -lt 0) { $from = 0 }
            $lines = @()
            if ($from -lt $total) { $lines = @($all[$from..($total - 1)]) }
            Send (Json @{ ok = $true; running = $true; done = $false; lines = $lines; from = $from; total = $total })
            continue
        }
        if ($script:RunDone) {
            Send (Json $script:RunDone)
            continue
        }
        $runLog = Join-Path $outD 'v36-run.log'
        $all = @()
        if (Test-Path -LiteralPath $runLog) {
            $all = @(Get-Content -LiteralPath $runLog -ErrorAction SilentlyContinue | ForEach-Object { [string]$_ })
        }
        $total = $all.Count
        $fromQ = Q 'from' ''
        if ($fromQ -match '^\d+$') { $from = [int]$fromQ } else { $from = [Math]::Max(0, $total - 120) }
        if ($from -lt 0) { $from = 0 }
        $lines = @()
        if ($from -lt $total) { $lines = @($all[$from..($total - 1)]) }
        $running = [bool](Read-RunFlag)
        Send (Json @{ ok = $true; running = $running; done = $false; lines = $lines; from = $from; total = $total })
        continue
    }

    if ($path -eq '/identify') {
        # ASK THE NODE WHO IT IS - no UID needed from the operator. The identity request (0x7E0 'I') is
        # read-only: no session, no object, nothing written to the node.
        # The wire carries TEN of the twelve UID bytes (proto.h:65: part 1 = uid[6..9] + floor + flags).
        # The last two are completed from a cache keyed by those ten, so the SECOND run needs no typing at
        # all. The first run gets them from the console "id: uid=" line (/remember stores them).
        # V4.5: nodes live at 100 kbit/s (the iCan field bus) and are identified at that rate
        $kbps = Q 'kbps' '100'
        $ip   = Q 'host' (DongleIp)
        if ($script:RunProc -and -not $script:RunProc.HasExited) {
            Send (Json @{ ok = $false; running = $true; kind = 'can'
                          error = 'a CAN upload is already running - press "cancel upload" or wait for it to finish' }); continue
        }
        $lki = Read-UploadLock
        if ($script:V44Proc -and -not $script:V44Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; kind = 'v44'
                          error = ('a V4.4 batch is running (pid ' + $script:V44Proc.Id + ') - only one upload can run at a time') }); continue
        }
        if ($lki) {
            Send (Json @{ ok = $false; running = $true; kind = $lki.kind
                          error = ('an upload is already in progress (' + $lki.kind + ', pid ' + $lki.pid +
                                   ') - only one upload can run at a time') }); continue
        }
        Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  /identify  ' + $kbps + 'k') -Encoding utf8
        $argv = @($identifyTool, '--host', $ip, '--port', '8090', '--kbps', $kbps)
        $released = GuiRelease 'identify' 60
        if ($released) { Start-Sleep -Milliseconds 700 }
        W ('running: node ' + ($argv -join ' '))
        Write-UploadLock 'identify' $PID
        $out = & node @argv 2>&1
        $exit = $LASTEXITCODE
        foreach ($ln in $out) { W ('  ' + [string]$ln) }
        $lines = @($out | ForEach-Object { [string]$_ })
        $text = $lines -join "`n"
        Clear-UploadLock $PID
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
        # the cache holds the two UID bytes the bus cannot carry, per uid10 (GET /remember fills it)
        $cache = Join-Path $outD 'v36-uid-cache.json'
        $map = @{}
        if (Test-Path -LiteralPath $cache) {
            try {
                $co = Get-Content -LiteralPath $cache -Raw | ConvertFrom-Json
                foreach ($p in $co.PSObject.Properties) { $map[$p.Name] = [string]$p.Value }
            } catch { }
        }
        $uid = ''
        $tail = ''
        if ($uid10 -and $map.ContainsKey($uid10)) { $tail = $map[$uid10]; $uid = $uid10 + $tail }
        # EVERY node the scan reported: NODE <uid10> floor <n> flags 0x<hh> round <r>
        $nodesOut = @()
        foreach ($ln in $lines) {
            # V4.5 firmware: NODE <24 hex> (0x81 + 0x83); older firmware: NODE <20 hex> (0x81 + 0x82)
            $mn = [regex]::Match([string]$ln, '^NODE\s+([0-9A-Fa-f]{20,24})\s+floor\s+(-?\d+)\s+flags\s+(?:0x([0-9A-Fa-f]{2})|-)')
            if (-not $mn.Success) { continue }
            $u10 = $mn.Groups[1].Value.ToUpper()
            $t = ''
            if ($u10.Length -eq 24) {
                $nodesOut += @{ uid10 = $u10.Substring(0, 20); tail = $u10.Substring(20, 4); uid = $u10
                                floor = [int]$mn.Groups[2].Value; flags = $(if ($mn.Groups[3].Success) { $mn.Groups[3].Value.ToUpper() } else { '' }) }
                continue
            }
            if ($map.ContainsKey($u10)) { $t = [string]$map[$u10] }
            $nodesOut += @{ uid10 = $u10; tail = $t; uid = $(if ($t) { $u10 + $t } else { '' })
                            floor = [int]$mn.Groups[2].Value; flags = $(if ($mn.Groups[3].Success) { $mn.Groups[3].Value.ToUpper() } else { '' }) }
        }
        $foundN = 0
        $mf = [regex]::Match($text, 'FOUND\s+(\d+)\s+node')
        if ($mf.Success) { $foundN = [int]$mf.Groups[1].Value }
        Send (Json @{ ok = ($exit -eq 0); exit = $exit; uid10 = $uid10; tail = $tail; uid = $uid
                      floor = $floor; flags = $flags; found = $foundN; nodes = $nodesOut
                      kbps = $kbps; host = $ip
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




    # =============================== V4.6 broadcast batch routes (additive) =========================
    # POST /v46/batch   body = { "nodes": [ { uid, sid, packName, pack(base64) }, ... ] } - ONE shared pack
    # GET  /v46/status  -> { running, pid, started, journal }
    # GET  /v46/log?from=N -> { running, done, lines[], from, total, journal [, exit] }
    #   journal is sent on EVERY poll, also while the batch runs: the page renders the global DATA bar from
    #   it (index.html render()).  It used to be sent only in the done branch, so the bar stayed at 0 % for
    #   the whole 2-minute run and the operator stopped a working batch thinking it had hung (measured
    #   2026-12-22, batch 20261222T113953: journal sentBytes climbed to 29 241 / 41 910 while the page
    #   showed "global DATA 0 % (0 / 41910 B)").
    # POST /v46/stop    -> graceful stop flag (the uploader aborts the batch, clears the SIDs, exits 7)
    # POST /v46/recover -> re-run the plan of an UNCLOSED journal (fresh reconciliation, never a resume)
    if ($path -eq '/v46/log') {
        if ($script:V46Proc -and $script:V46Proc.HasExited) { Complete-V46Run }
        $fromQ = Q 'from' ''
        if ($fromQ -match '^\d+$') { $from = [int]$fromQ } else { $from = 0 }
        if ($from -lt 0) { $from = 0 }
        if ($script:V46Proc) {
            if (((Get-Date) - $script:V46HoldAt).TotalSeconds -gt 20) { $null = GuiRelease 'v46 hold renew' 120; $script:V46HoldAt = Get-Date }
            $all = @(Read-V46LogLines); $total = $all.Count; $lines = @()
            if ($from -lt $total) { $lines = @($all[$from..($total - 1)]) }
            Send (Json @{ ok = $true; running = $true; done = $false; lines = $lines; from = $from; total = $total
                          journal = (Read-V46Journal) })
            continue
        }
        if ($script:V46Done) {
            $all = @($script:V46Done['lines']); $total = $all.Count; $lines = @()
            if ($from -lt $total) { $lines = @($all[$from..($total - 1)]) }
            Send (Json @{ ok = $true; done = $true; running = $false; exit = $script:V46Done['exit']
                          nodes = $script:V46Done['nodes']; pack = $script:V46Done['pack']
                          journal = $script:V46Done['journal']; lines = $lines; from = $from; total = $total })
            continue
        }
        $flg = Read-V46Flag
        if ($flg) {
            $all = @(Read-V46LogLines); $total = $all.Count; $lines = @()
            if ($from -lt $total) { $lines = @($all[$from..($total - 1)]) }
            Send (Json @{ ok = $true; running = $true; done = $false; lines = $lines; from = $from; total = $total
                          journal = (Read-V46Journal)
                          note = 'run started by an earlier server instance' })
            continue
        }
        Send (Json @{ ok = $true; running = $false; done = $true; exit = -1; lines = @(); from = 0; total = 0
                      journal = (Read-V46Journal); note = 'no V4.6 run in this server session' })
        continue
    }
    if ($path -eq '/v46/stop') {
        if ($req.HttpMethod -ne 'POST') { Send (Json @{ ok = $false; error = 'POST required' }); continue }
        $live = [bool]($script:V46Proc -and -not $script:V46Proc.HasExited)
        $orphan = $null
        if (-not $live) { $orphan = Read-V46Flag }
        if (-not $live -and -not $orphan) { Send (Json @{ ok = $false; error = 'no V4.6 batch is running' }); continue }
        try { Set-Content -LiteralPath $v46StopFlag -Value ('requested ' + (Get-Date).ToString('HH:mm:ss')) -Encoding ascii }
        catch { Send (Json @{ ok = $false; error = ('cannot write the stop flag: ' + $_.Exception.Message) }); continue }
        W ('v46 stop requested (live=' + $live + ' orphan=' + [bool]$orphan + ')')
        Send (Json @{ ok = $true; stopping = $true; pid = $(if ($live) { [int]$script:V46Proc.Id } elseif ($orphan) { [int]$orphan.pid } else { 0 }) })
        continue
    }
    if ($path -eq '/v46/recover') {
        if ($req.HttpMethod -ne 'POST') { Send (Json @{ ok = $false; error = 'POST required' }); continue }
        if ($script:V46Proc -and -not $script:V46Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; error = 'a V4.6 batch is running' }); continue
        }
        $jn = Read-V46Journal
        if (-not $jn -or [string]$jn.state -ne 'running') {
            Send (Json @{ ok = $false; error = 'no unclosed V4.6 journal - nothing to recover' }); continue
        }
        $planPath = [string]$jn.plan
        if (-not $planPath -or -not (Test-Path -LiteralPath $planPath)) {
            Send (Json @{ ok = $false; error = ('the journal names no usable plan file: ' + $planPath) }); continue
        }
        if ($script:V44Proc -and -not $script:V44Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; error = 'a V4.4 batch is running' }); continue
        }
        $lkv = Read-UploadLock
        if ($lkv) {
            Send (Json @{ ok = $false; running = $true; error = ('another upload is already in progress (' + $lkv.kind + ', pid ' + $lkv.pid + ')') }); continue
        }
        $argv = @('--plan', (Quote-Arg $planPath), '--port', '8090', '--recover', '--host', (Quote-Arg (DongleIp)))
        $released = GuiRelease 'v46 recover' 600
        if ($released) { Start-Sleep -Milliseconds 700 }
        $proc = Start-Process -FilePath 'node' -ArgumentList (@((Quote-Arg $v46Tool)) + $argv) -NoNewWindow -PassThru `
                -RedirectStandardOutput $v46RunLog -RedirectStandardError $v46RunErr
        $null = $proc.Handle
        Set-Content -LiteralPath $v46RunFlag -Value ('pid=' + $proc.Id + ';started=' + (Get-Date).ToString('HH:mm:ss')) -Encoding ascii
        $script:V46Proc   = $proc
        $script:V46Meta   = @{ runLog = $v46RunLog; runErr = $v46RunErr; runningFlag = $v46RunFlag; nodes = $jn.nodes; pack = $jn.pack }
        $script:V46Done   = $null
        $script:V46Start  = Get-Date
        $script:V46HoldAt = Get-Date
        W ('v46 recover started pid ' + $proc.Id)
        Send (Json @{ ok = $true; started = $true; running = $true; recovered = $true; pid = $proc.Id; journal = $jn })
        continue
    }
    if ($path -eq '/v46/floor') {
        # SET A NODE'S FLOOR THE V4.6 WAY: SID (uid) -> wake 'P' -> TARGET_SID -> OP_APPLY(APPLY_FLOOR, n, ses).
        # The legacy broadcast APPLY (the CAN doctor's menu button / Set-LcdFloorCan) carries no session and
        # a V4.6 node refuses it on CAN (NAK_BAD_SESSION) - so this runs tools\lcd-can-v46-floor.js, which
        # does the whole SID session for one node and reports the ACK.
        $uidQ = (Q 'uid' '').ToUpper()
        $floorQ = Q 'floor' ''
        if ($uidQ -notmatch '^[0-9A-Fa-f]{24}$') { Send (Json @{ ok = $false; error = 'uid= (24 hex) required' }); continue }
        $fl = 0
        if (-not [int]::TryParse($floorQ, [ref]$fl) -or $fl -lt 0 -or $fl -gt 63) {
            Send (Json @{ ok = $false; error = 'floor= 0..63 required' }); continue
        }
        if ($script:V46Proc -and -not $script:V46Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; error = 'a V4.6 batch is running - wait for it to finish' }); continue
        }
        if ($script:V44Proc -and -not $script:V44Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; error = 'a V4.4 batch is running - wait for it to finish' }); continue
        }
        $lkf = Read-UploadLock
        if ($lkf) {
            Send (Json @{ ok = $false; running = $true; error = ('another upload is already in progress (' + $lkf.kind + ', pid ' + $lkf.pid + ')') }); continue
        }
        $floorTool = Join-Path $node 'tools\lcd-can-v46-floor.js'
        if (-not (Test-Path -LiteralPath $floorTool)) { Send (Json @{ ok = $false; error = 'tools\lcd-can-v46-floor.js is missing' }); continue }
        Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  /v46/floor  ' + $uidQ + ' -> ' + $fl) -Encoding utf8
        $released = GuiRelease 'v46 floor' 120
        if ($released) { Start-Sleep -Milliseconds 700 }
        Write-UploadLock 'v46floor' $PID
        $o = & node $floorTool --uid $uidQ --floor $fl --host (DongleIp) 2>&1
        $ex = $LASTEXITCODE
        foreach ($ln in $o) { W ('  ' + [string]$ln) }
        Clear-UploadLock $PID
        $null = GuiRelease 'v46 floor done' 0
        $lines2 = @($o | ForEach-Object { [string]$_ })
        $txt2 = $lines2 -join "`n"
        $err2 = ''
        if ($ex -ne 0) {
            $mE = [regex]::Match($txt2, 'ERROR:\s*(.+)')
            $err2 = $(if ($mE.Success) { $mE.Groups[1].Value.Trim() } else { 'floor write failed - see the lines' })
        }
        Send (Json @{ ok = ($ex -eq 0); exit = $ex; uid = $uidQ; floor = $fl; error = $err2; lines = $lines2 })
        continue
    }
    if ($path -eq '/v46/batch') {
        if ($req.HttpMethod -ne 'POST') { Send (Json @{ ok = $false; error = 'POST required' }); continue }
        if ($script:V46Proc -and -not $script:V46Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; kind = 'v46'
                          error = ('a V4.6 batch is already running (pid ' + $script:V46Proc.Id + ') - wait for it to finish') }); continue
        }
        if ($script:V44Proc -and -not $script:V44Proc.HasExited) {
            Send (Json @{ ok = $false; running = $true; kind = 'v44'
                          error = ('a V4.4 batch is already running (pid ' + $script:V44Proc.Id + ') - wait for it to finish') }); continue
        }
        if ($script:RunProc -and -not $script:RunProc.HasExited) {
            Send (Json @{ ok = $false; running = $true; kind = $script:RunMeta.name
                          error = ('a CAN upload is already running (pid ' + $script:RunProc.Id + ') - wait for it to finish') }); continue
        }
        $lkv = Read-UploadLock
        if ($lkv) {
            Send (Json @{ ok = $false; running = $true; kind = $lkv.kind
                          error = ('another upload is already in progress (' + $lkv.kind + ', pid ' + $lkv.pid + ') - only one upload can run at a time') }); continue
        }
        $jn = Read-V46Journal
        if ($jn -and ([string]$jn.state -eq 'running')) {
            # a journal left 'running' by a sender that no longer exists is stale (killed server / restart):
            # close it here instead of refusing - the new batch reconciles anyway
            if (Close-StaleV46Journal) { $jn = Read-V46Journal }
        }
        if ($jn -and ([string]$jn.state -eq 'running')) {
            Send (Json @{ ok = $false; recovery = $true; journal = $jn
                          error = 'a previous V4.6 batch is STILL RUNNING (journal state=running, its uploader process is alive) - wait for it to finish' }); continue
        }
        $ms = New-Object IO.MemoryStream
        $req.InputStream.CopyTo($ms)
        $reqFile = Join-Path $outD 'v46-request.json'
        [IO.File]::WriteAllBytes($reqFile, $ms.ToArray())
        # V4.7 SPEED KNOBS from the page: ackMult = how many 64-frame node ACKs one host pause covers
        # (1 = pause at every ACK, the V4.4 cadence; 3 = pause every 192 frames ...), everyBursts = one
        # OP_BATCH PROGRESS round every N bursts of 24 frames.  The uploader reads them from the
        # ENVIRONMENT (ICAN_V46_ACK_EVERY / ICAN_V46_EVERY) and a child process inherits it.
        # Each pause costs one dongle round trip (measured 2026-12-27: ping 118 ms, DATA ACK ~410 ms),
        # so this is the knob that trades bus quality for speed.
        $ackMult = 0; $everyBursts = 0; $ack16 = $false
        try {
            $rb = [string](Get-Content -LiteralPath $reqFile -Raw -ErrorAction Stop) | ConvertFrom-Json
            if ($rb.ackMult)    { $ackMult = [int]$rb.ackMult }
            if ($rb.everyBursts) { $everyBursts = [int]$rb.everyBursts }
            if ($rb.ack16)      { $ack16 = [bool]$rb.ack16 }
        } catch { }
        if ($ackMult -ge 1 -and $ackMult -le 16) { $env:ICAN_V46_ACK_EVERY = [string]($ackMult * 64) }
        else { Remove-Item Env:\ICAN_V46_ACK_EVERY -ErrorAction SilentlyContinue }
        if ($everyBursts -ge 1 -and $everyBursts -le 64) { $env:ICAN_V46_EVERY = [string]$everyBursts }
        else { Remove-Item Env:\ICAN_V46_EVERY -ErrorAction SilentlyContinue }
        # V5.0: the page ticked "16-bit ACK count" - the nodes run V5.0, so the uploader must verify the gate
        # on the 16-bit accepted count instead of the old one-byte detail (it also lifts the 256-frame clamp).
        if ($ack16) { $env:ICAN_V46_COUNT16 = '1' } else { Remove-Item Env:\ICAN_V46_COUNT16 -ErrorAction SilentlyContinue }
        W ('v46 pacing: ackMult=' + $ackMult + ' (' + $(if ($ackMult -ge 1) { ($ackMult * 64).ToString() + ' frames' } else { 'default' }) +
           ') everyBursts=' + $everyBursts)
        $outTxt = ''
        try { $outTxt = (& node $v46PlanTool $reqFile $outD 2>&1 | Out-String) } catch { $outTxt = '' }
        $planExit = $LASTEXITCODE
        $pr = $null
        try { $pr = $outTxt | ConvertFrom-Json } catch { $pr = $null }
        if ($planExit -ne 0 -or -not $pr -or -not $pr.ok) {
            $msg = 'V4.6 batch request refused'
            if ($pr -and $pr.error) { $msg = [string]$pr.error } elseif ($outTxt) { $msg = $outTxt.Trim() }
            Send (Json @{ ok = $false; error = $msg }); continue
        }
        Remove-Item -LiteralPath $v46RunLog, $v46RunErr, $v46RunFlag, $v46StopFlag, $v46Journal -ErrorAction SilentlyContinue
        Remember-UidTails $pr.nodes
        $argv = @()
        foreach ($a in @($pr.argv)) { $argv += (Quote-Arg ([string]$a)) }
        $argv += @('--host', (Quote-Arg (DongleIp)))
        $released = GuiRelease 'v46 batch' 600
        if ($released) { Start-Sleep -Milliseconds 700 }
        $proc = Start-Process -FilePath 'node' -ArgumentList (@((Quote-Arg $v46Tool)) + $argv) -NoNewWindow -PassThru `
                -RedirectStandardOutput $v46RunLog -RedirectStandardError $v46RunErr
        $null = $proc.Handle
        Set-Content -LiteralPath $v46RunFlag -Value ('pid=' + $proc.Id + ';started=' + (Get-Date).ToString('HH:mm:ss')) -Encoding ascii
        $script:V46Proc   = $proc
        $script:V46Meta   = @{ runLog = $v46RunLog; runErr = $v46RunErr; runningFlag = $v46RunFlag; nodes = $pr.nodes; pack = $pr.pack }
        $script:V46Done   = $null
        $script:V46Start  = Get-Date
        $script:V46HoldAt = Get-Date
        W ('v46 batch started pid ' + $proc.Id + ' nodes ' + @($pr.nodes).Count)
        Send (Json @{ ok = $true; started = $true; running = $true; done = $false; pid = $proc.Id; nodes = $pr.nodes; pack = $pr.pack })
        continue
    }
    if ($path -eq '/v46/status') {
        if ($script:V46Proc -and $script:V46Proc.HasExited) { Complete-V46Run }
        $null = Close-StaleV46Journal          # a journal whose uploader is gone is closed, not shown as running
        $myv = [bool]($script:V46Proc -and -not $script:V46Proc.HasExited)
        $vpid = 0; $vstart = ''
        if ($myv) { $vpid = [int]$script:V46Proc.Id; $vstart = $script:V46Start.ToString('yyyy-MM-dd HH:mm:ss') }
        Send (Json @{ ok = $true; running = $myv; pid = $vpid; started = $vstart; kind = 'v46'
                      stop = (Test-Path -LiteralPath $v46StopFlag); journal = (Read-V46Journal) })
        continue
    }

    Send (Json @{ ok = $false; error = 'unknown route' })
}

# ---- SHUTDOWN: no sender outlives the server ---------------------------------------------------------
# The listener loop above ends when the listener is gone (closed, port lost) and a server that is closed
# must not leave a sender behind.  A node uploader that survives keeps the dongle's single SLCAN socket
# and its run flag: the next server then answers "a batch is already running" for ever, and a V4.6
# journal stays 'running' (RECOVERY REQUIRED).  Two layers cover it:
#   - a V4.4/V4.6 uploader stops ITSELF when this process is gone (stopRequested() in
#     tools\lcd-can-v44-upload.js, serverGone() in tools\lcd-can-v46-upload.js) - that is the graceful
#     path (ABORT2 / SID cleanup + journal closed), and it also works when this process is killed;
#   - whatever this process still knows about is stopped here and the flags it wrote are removed.
# tools\stop-v36-upload.ps1 does the same from the outside: it kills this listener with Stop-Process,
# which runs no code here at all.
function Stop-ServerChildren {
    foreach ($p in @($script:RunProc, $script:V44Proc, $script:V46Proc)) {
        try { if ($p -and -not $p.HasExited) { Stop-Tree ([int]$p.Id) } } catch { }
    }
    foreach ($f in @($v44RunFlag, $v46RunFlag, $v44StopFlag, $v46StopFlag)) {
        Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue
    }
    $lkx = Read-UploadLock
    if ($lkx -and [int]$lkx.pid -gt 0) {
        try { if (Get-Process -Id ([int]$lkx.pid) -ErrorAction SilentlyContinue) { Stop-Tree ([int]$lkx.pid) } } catch { }
        try { Clear-UploadLock ([int]$lkx.pid) } catch { }
    }
}

W 'server exit - stopping the senders it started'
try { Stop-ServerChildren } catch { W ('shutdown cleanup failed: ' + $_.Exception.Message) }
try { $null = GuiRelease 'server exit' 0 } catch { }
try { $listener.Stop(); $listener.Close() } catch { }

