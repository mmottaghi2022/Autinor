#
#  v46-pacing-bench.ps1 -- how fast can THIS bus go?  Runs the same V4.6 batch once per ACK-gate
#  multiplier and reports the time it took.
#
#      powershell -ExecutionPolicy Bypass -File tools\v46-pacing-bench.ps1
#      powershell -ExecutionPolicy Bypass -File tools\v46-pacing-bench.ps1 -Mult 1,2,4,6,10 -Every 24
#      powershell -ExecutionPolicy Bypass -File tools\v46-pacing-bench.ps1 -Plan tools\out\v46-plan.txt
#
#  WHY.  The node ACKs the DATA stream every 64 frames (firmware DATA_ACK_EVERY), and the host used to
#  stop and wait for that ACK at EVERY boundary.  Through the WiFi dongle one pause costs ~0.4 s
#  (measured 2026-12-27: PING round trip 118 ms, DATA ACK back ~410 ms), so a 43 KB pack took 110 s
#  (74 frames/s = 440 B/s) although the burst cadence itself carries ~1140 frames/s.
#  The gate is now a multiplier (--ackevery = MULT x 64 frames): the node still ACKs every 64, the
#  host only LOOKS at every MULT-th one.  A bigger multiplier is faster and less forgiving: if the bus
#  drops frames, the loss is seen later ("missing DATA ACK" -> OP_BATCH PROGRESS reconcile, or a
#  failed object).  This bench measures which multiplier this bus really carries.
#
#  The plan defaults to tools\out\v46-plan.txt - the plan of the LAST batch (same nodes, same pack),
#  so run one upload first.  The GUI server is asked to hand the dongle over for the whole bench
#  (/api/can/close?hold=...) and to take it back at the end, exactly like the 8092 upload server does.
#
#  Output: one row per multiplier (seconds, B/s, reconciles) + tools\out\v46-pacing-bench.txt
#
param(
    [string]$Plan = '',
    [string]$Pack = '',              # another pack for the same nodes (the bench writes its own plan)
    [string]$Mult = '2,4,6,10',
    [int]$Every = 24,
    [int]$HoldSecs = 3600,
    [switch]$Force,                  # run even when the pack is big (a bench on 1.2 MB takes a long time)
    [switch]$Quiet
)
$ErrorActionPreference = 'Continue'
$tools = $PSScriptRoot
$outD = Join-Path $tools 'out'
$uploader = Join-Path $tools 'lcd-can-v46-upload.js'
$journal = Join-Path $outD 'v46-journal.json'
$resultFile = Join-Path $outD 'v46-pacing-bench.txt'

if (-not $Plan) { $Plan = Join-Path $outD 'v46-plan.txt' }
if (-not (Test-Path -LiteralPath $Plan)) {
    Write-Host ('ERROR: no plan at ' + $Plan + ' - run one upload first (the plan names the nodes and the pack)')
    exit 4
}
if (-not (Test-Path -LiteralPath $uploader)) { Write-Host ('ERROR: ' + $uploader + ' is missing'); exit 4 }

$planTxt = Get-Content -LiteralPath $Plan -Raw
$packPath = ''
$m = [regex]::Match($planTxt, 'pack=(.+?)\s*(\r?\n|$)')
if ($m.Success) { $packPath = $m.Groups[1].Value.Trim() }
if (-not $packPath -or -not (Test-Path -LiteralPath $packPath)) {
    Write-Host ('ERROR: the plan names a pack that is not there: [' + $packPath + '] - build a pack and run one upload first')
    exit 4
}
$packBytes = (Get-Item -LiteralPath $packPath).Length

# --- an optional other pack for the SAME nodes (the bench writes its own plan) -------------------
if ($Pack) {
    if (-not (Test-Path -LiteralPath $Pack)) { Write-Host ('ERROR: no pack at ' + $Pack); exit 4 }
    $Pack = (Resolve-Path -LiteralPath $Pack).Path
    $uids = @([regex]::Matches($planTxt, '(?m)^uid=([0-9A-Fa-f]{24})') | ForEach-Object { $_.Groups[1].Value })
    $otherz = @([regex]::Matches($planTxt, '(?m)^other=([0-9A-Fa-f]{24})') | ForEach-Object { $_.Groups[1].Value })
    $pl = @('# V4.6 broadcast batch plan written by v46-pacing-bench.ps1 (same nodes, another pack)')
    foreach ($u in $uids) { $pl += ('uid=' + $u + ' sid=1 pack=' + $Pack) }
    foreach ($o in $otherz) { $pl += ('other=' + $o) }
    $newPlan = Join-Path $outD 'v46-bench-plan.txt'
    $pl | Set-Content -LiteralPath $newPlan -Encoding ascii
    $Plan = $newPlan
    $planTxt = Get-Content -LiteralPath $Plan -Raw
    $packPath = $Pack
    $packBytes = (Get-Item -LiteralPath $packPath).Length
}
$nodeCount = ([regex]::Matches($planTxt, '(?m)^uid=')).Count
Write-Host ('V4.6 pacing bench: ' + $nodeCount + ' node(s), pack ' + (Split-Path $packPath -Leaf) + ' (' + $packBytes + ' B)')
if ($packBytes -gt 250000 -and -not $Force) {
    $est = [math]::Round($packBytes / 2000)
    Write-Host ('WARNING: this pack is ' + [math]::Round($packBytes / 1024) + ' KB.  One pass at the fastest gate still')
    Write-Host ('         takes about ' + $est + ' s, so a 2x/4x/6x/10x bench would run for a long time.')
    Write-Host '         Pass -Pack <a small pack> (e.g. the designer-build without backgrounds) or -Force.'
    exit 4
}
Write-Host ('  plan ' + $Plan)
Write-Host ('  multipliers: ' + $Mult + '   (ACK gate = mult x 64 frames, progress round every ' + $Every + ' bursts = ' + ($Every * 24) + ' frames)')

# --- a journal left 'running' by a KILLED uploader makes the next batch refuse with
#     "RECOVERY REQUIRED ... journal state=running" (exit 9).  Nothing is alive to reconcile then, so
#     the bench drops that stale journal (the upload server does the same: Close-StaleV46Journal).
$jf = Join-Path $outD 'v46-journal.json'
$aliveUp = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object { $_.CommandLine -like '*lcd-can-v46-upload*' })
if ((Test-Path -LiteralPath $jf) -and -not $aliveUp.Count) {
    try {
        $jj = Get-Content -LiteralPath $jf -Raw | ConvertFrom-Json
        if ([string]$jj.state -eq 'running') {
            Remove-Item -LiteralPath $jf -Force -ErrorAction SilentlyContinue
            Write-Host ('  (removed a STALE journal: batch ' + $jj.batch + ' was left in phase ' + $jj.phase + ' by a killed uploader)')
        }
    } catch { }
}

# --- hand the dongle over from the GUI (it holds the single 8090 client) -------------------------
try {
    $null = Invoke-WebRequest -Uri ('http://127.0.0.1:8088/api/can/close?hold=' + $HoldSecs) -UseBasicParsing -TimeoutSec 5
} catch {
    Write-Host '  (GUI server 8088 not reachable - the dongle must be free already)'
}
Start-Sleep -Milliseconds 400

$rows = @()
foreach ($part in ($Mult -split ',')) {
    $mm = 0
    if (-not [int]::TryParse($part.Trim(), [ref]$mm) -or $mm -lt 1 -or $mm -gt 16) { Write-Host ('  skip bad multiplier ' + $part); continue }
    $ackEvery = $mm * 64
    Write-Host ('--- ' + $mm + 'x  (ACK gate every ' + $ackEvery + ' frames) ...')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $out = @(& node $uploader --plan $Plan --ackevery $ackEvery --every $Every 2>&1 | ForEach-Object { [string]$_ })
    $exit = $LASTEXITCODE
    $sw.Stop()
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    $recon = 0; $win = 0; $rtt = ''
    foreach ($ln in $out) {
        if ($ln -match 'missing DATA ACK') { $recon++ }
        if ($ln -match 'silence window') { $win++ }
        if ($ln -match 'round trip\s+(\d+)\s*ms') { $rtt = $Matches[1] }
    }
    $sent = 0; $js = 'n/a'
    if (Test-Path -LiteralPath $journal) {
        try {
            $j = Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json
            if ($j.sentBytes) { $sent = [int]$j.sentBytes }
            $js = [string]$j.state + '/' + $(if ($j.ok) { 'ok' } else { 'FAIL' })
        } catch { }
    }
    $bps = 0
    if ($secs -gt 0 -and $sent -gt 0) { $bps = [math]::Round($sent / $secs) }
    $rows += [pscustomobject]@{ Mult = $mm; Gate = $ackEvery; Secs = $secs; Bytes = $sent; Bps = $bps
                                 Windows = $win; Recon = $recon; Exit = $exit; Journal = $js; Rtt = $rtt }
    Write-Host ('    ' + $secs + ' s  ' + $bps + ' B/s  windows ' + $win + '  reconciles ' + $recon + '  exit ' + $exit + '  journal ' + $js)
    if ($exit -ne 0) { Write-Host ('    last lines: ' + (($out | Select-Object -Last 4) -join ' | ')) }
    if (-not $Quiet) { $out | Set-Content -LiteralPath (Join-Path $outD ('v46-bench-' + $mm + 'x.log')) -Encoding utf8 }
    Start-Sleep -Seconds 3
}

# --- take the dongle back ------------------------------------------------------------------------
try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:8088/api/can/close?hold=0' -UseBasicParsing -TimeoutSec 5 } catch { }

if (-not $rows.Count) { Write-Host 'no run was made'; exit 1 }

$hdr = 'mult | gate |  secs |   bytes |   B/s | windows | reconciles | exit | journal'
$sep = '-----+------+-------+---------+-------+---------+------------+------+--------'
Write-Host ''
Write-Host $hdr
Write-Host $sep
foreach ($r in $rows) {
    Write-Host (('{0,3}x | {1,4} | {2,5} | {3,7} | {4,5} | {5,7} | {6,10} | {7,4} | {8}' -f
        $r.Mult, $r.Gate, $r.Secs, $r.Bytes, $r.Bps, $r.Windows, $r.Recon, $r.Exit, $r.Journal))
}
$good = @($rows | Where-Object { $_.Exit -eq 0 })
$best = $null
if ($good.Count) { $best = ($good | Sort-Object Bps -Descending | Select-Object -First 1) }
$lines = @()
$lines += ('V4.6 pacing bench  ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
$lines += ('plan ' + $Plan)
$lines += ('pack ' + $packPath + '  ' + $packBytes + ' B   nodes ' + $nodeCount + '   progress every ' + $Every + ' bursts   ping RTT ' + $rows[0].Rtt + ' ms')
$lines += $hdr
foreach ($r in $rows) {
    $lines += (('{0,3}x | {1,4} | {2,5} | {3,7} | {4,5} | {5,7} | {6,10} | {7,4} | {8}' -f
        $r.Mult, $r.Gate, $r.Secs, $r.Bytes, $r.Bps, $r.Windows, $r.Recon, $r.Exit, $r.Journal))
}
if ($best) { $lines += ('best: ' + $best.Mult + 'x (' + $best.Gate + ' frames) = ' + $best.Bps + ' B/s, ' + $best.Recon + ' reconcile(s)') }
$lines | Set-Content -LiteralPath $resultFile -Encoding utf8
Write-Host ''
if ($best) { Write-Host ('best: ' + $best.Mult + 'x -> ' + $best.Bps + ' B/s   (written to ' + $resultFile + ')') }
exit 0
