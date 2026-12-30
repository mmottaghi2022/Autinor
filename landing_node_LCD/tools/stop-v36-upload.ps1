#
#  stop-v36-upload.ps1 -- stop the V3.6 CAN-upload backend (port 8092), whatever started it.
#
#      powershell -ExecutionPolicy Bypass -File tools\stop-v36-upload.ps1
#
#  Why by command line and not by port: the server is an HttpListener, which is served by HTTP.sys, so
#  Get-NetTCPConnection reports the owner as pid 4 (System) and Stop-Process on the port owner does nothing -
#  that mistake once left an old server answering while a new one silently failed to bind.
#
param([switch]$Quiet)
$ErrorActionPreference = 'SilentlyContinue'
$me = $PID
# V4.4 (additive guard): a V4.4 batch must not be stopped from here.  Its uploader cannot confirm an abort
# and killing it leaves the attempt counter in "allocating" -> RECOVERY REQUIRED.  Legacy kinds unchanged.
$lockF = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\out\upload-lock.txt'
if (Test-Path -LiteralPath $lockF) {
    $lkTxt = [string](Get-Content -LiteralPath $lockF -Raw -ErrorAction SilentlyContinue)
    $lkKind = ''; $lkPid = 0
    if ($lkTxt -match 'kind=([^\r\n]+)') { $lkKind = $Matches[1].Trim() }
    if ($lkTxt -match 'pid=(\d+)') { $lkPid = [int]$Matches[1] }
    if ($lkKind -eq 'v44' -and $lkPid -gt 0 -and (Get-Process -Id $lkPid -ErrorAction SilentlyContinue)) {
        Write-Host ('stop-v36-upload: a V4.4 batch is running (pid ' + $lkPid + ') and cannot be stopped safely - ' +
                    'let it finish; killing it leaves the attempt counter in "allocating" (RECOVERY REQUIRED)')
        exit 1
    }
}
$procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
           Where-Object { $_.CommandLine -and $_.CommandLine -like '*lcd-v36-upload-server*' -and $_.ProcessId -ne $me })
if ($procs.Count) {
    foreach ($p in $procs) {
        if (-not $Quiet) { Write-Host ('stop-v36-upload: stopping pid ' + $p.ProcessId) }
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 600
} elseif (-not $Quiet) {
    Write-Host 'stop-v36-upload: no upload server was running'
}
# A sender outlives the server that started it unless it is told (node lcd-can-v36/v44/v46-upload.js,
# lcd-can-identify.js, the plan helpers).  A sender left alive is what makes the next server answer
# "a run is already in progress" / "check session" for ever - and a V4.6 senders' journal 'running'
# (RECOVERY REQUIRED).
# The V4.4 and V4.6 uploaders watch their PARENT: when the server is gone they stop THEMSELVES - the V4.4
# one aborts the attempt it holds with ABORT2 (counter back to idle), the V4.6 one clears the SIDs it
# assigned and closes its journal.  Killing them outright skips all that, so they get a moment first;
# whatever is still there after it is stopped here.  (The legacy V3.6 sender has no such watchdog: it is
# simply killed, as before.)
function Get-Senders {
    @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object {
        $_.CommandLine -and ($_.CommandLine -match 'lcd-can-v36-upload|lcd-can-v44-upload|lcd-can-v46-upload|lcd-can-identify|v44-batch-plan|v46-batch-plan') })
}
$snd = @(Get-Senders)
$watched = @($snd | Where-Object { $_.CommandLine -match 'lcd-can-v44-upload|lcd-can-v46-upload' })
if ($watched.Count) {
    $until = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $until) {
        Start-Sleep -Milliseconds 250
        $snd = @(Get-Senders)
        if (-not $snd.Count) { break }
    }
    if (-not $Quiet -and $snd.Count) { Write-Host ('stop-v36-upload: sender(s) still running after the graceful stop - stopping them: ' + (($snd | ForEach-Object { $_.ProcessId }) -join ' ')) }
}
foreach ($n in $snd) {
    if (-not $Quiet) { Write-Host ('stop-v36-upload: stopping sender pid ' + $n.ProcessId) }
    Stop-Process -Id $n.ProcessId -Force -ErrorAction SilentlyContinue
}
# and the state files the next server would otherwise trust (run flags, stop flags + the shared upload lock)
$nodeDir = Split-Path -Parent $PSScriptRoot
foreach ($sf in @((Join-Path $nodeDir 'tools\out\v36-running.txt'), (Join-Path $nodeDir 'tools\out\v44-running.txt'),
                  (Join-Path $nodeDir 'tools\out\v46-running.txt'), (Join-Path $nodeDir 'tools\out\v44-stop.txt'),
                  (Join-Path $nodeDir 'tools\out\v46-stop.txt'), (Join-Path $nodeDir 'tools\out\upload-lock.txt'))) {
    if (Test-Path -LiteralPath $sf) {
        Remove-Item -LiteralPath $sf -ErrorAction SilentlyContinue
        if (-not $Quiet) { Write-Host ('stop-v36-upload: removed ' + $sf) }
    }
}
if (-not $Quiet) {
    $left = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
              Where-Object { $_.CommandLine -and $_.CommandLine -like '*lcd-v36-upload-server*' -and $_.ProcessId -ne $me })
    if ($left.Count) { Write-Host 'stop-v36-upload: STILL RUNNING - stop it by hand' }
    else { Write-Host 'stop-v36-upload: stopped, port 8092 is free' }
}
exit 0
