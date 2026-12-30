#
#  run-qemu.ps1  --  PROPOSED REPLACEMENT for work\v36\sim\run-qemu.ps1 (not applied).
#
#  Deterministic regression run of the store harness on QEMU's mps2-an385 (Cortex-M3).
#
#  Why it replaces the old runner
#  ------------------------------
#  The old runner's gdb script does `break sim_done`.  sim_done is *data* in .bss
#  (nm -S: 20202fc8 00000004 B sim_done; .bss VMA 20000014 size 2030bc), so gdb answers
#  `Function "sim_done" not defined.` and creates NO breakpoint; the `continue` that follows then runs
#  the harness's final `for(;;)` (objdump: fd0 e7fe b.n fd0) for ever.  The run never stops, never
#  dumps and never terminates.
#
#  This version stops on CODE instead: `break harness.c:99` resolves to 0xfd0, the self-loop that is
#  only reachable after `sim_done = 1` has executed (the store is at 0xfce).  QEMU is started with -S
#  (frozen at reset) and gdb sets the breakpoint before the first `continue`, so completion is
#  deterministic: no sleep, no watchpoint, no race with the harness.
#
#  Exit codes
#     0  completed, every required assertion and state check matched, QEMU exited cleanly
#     1  completed, but an assertion or state check failed
#     2  setup problem (qemu-system-arm, the ELF or arm-none-eabi-gdb not found)
#     3  timeout (QEMU never opened its gdb port, or gdb did not finish) -- a FAILURE, never a pass
#     4  no completion marker (crash, fault, or the breakpoint was never reached)
#     5  QEMU did not exit cleanly after `monitor quit`
#
#  Reads only.  Never writes outside work\v36\sim\out\.  No COM, CAN, flash or hardware access.
#
[CmdletBinding()]
param(
    [string] $QemuDir            = '',
    [int]    $Port               = 0,      # 0 = pick a free ephemeral port
    [int]    $ConnectTimeoutSec  = 30,
    [int]    $GdbTimeoutSec      = 180,
    [int]    $QemuExitTimeoutSec = 30,
    [switch] $KeepLogs
)

$ErrorActionPreference = 'Stop'
$script:RunId  = $null
$script:Qemu   = $null
$script:Gdb    = $null
$script:LogDir = $null

function Write-Step([string] $msg) { Write-Host ('[run-qemu] ' + $msg) }
function Write-Fail([string] $msg) { Write-Host ('[run-qemu] FAIL: ' + $msg) }

# Start a process with its output captured to files.
# Start-Process -RedirectStandardOutput cannot be used here: in PowerShell 5.1 the returned object's
# ExitCode is empty in that combination (measured: Start-Process -Wait -> 42, -RedirectStandardOutput
# -> blank, ProcessStartInfo -> 45). Exit codes are part of the contract, so use ProcessStartInfo and
# drain both streams asynchronously.
function Start-Captured {
    param([string] $Exe, [string[]] $Argv, [string] $OutFile, [string] $ErrFile)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName          = $Exe
    $psi.UseShellExecute   = $false
    $psi.CreateNoWindow    = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $quoted = @()
    foreach ($a in $Argv) {
        if ($a -match '[\s"]') { $quoted += ('"' + $a + '"') } else { $quoted += $a }
    }
    $psi.Arguments = ($quoted -join ' ')
    $proc = [System.Diagnostics.Process]::Start($psi)
    $cap = @{ Proc = $proc
              OutTask = $proc.StandardOutput.ReadToEndAsync()
              ErrTask = $proc.StandardError.ReadToEndAsync()
              OutFile = $OutFile; ErrFile = $ErrFile }
    return $cap
}
function Save-Captured($cap) {
    if (-not $cap) { return }
    $outTxt = ''; $errTxt = ''
    try { if ($cap.OutTask.Wait(5000)) { $outTxt = [string]$cap.OutTask.Result } } catch { }
    try { if ($cap.ErrTask.Wait(5000)) { $errTxt = [string]$cap.ErrTask.Result } } catch { }
    try { Set-Content -LiteralPath $cap.OutFile -Value $outTxt -Encoding utf8 } catch { }
    try { Set-Content -LiteralPath $cap.ErrFile -Value $errTxt -Encoding utf8 } catch { }
}


# ---------------------------------------------------------------- paths ----
$sim  = $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $sim 'harness.c'))) {
    # when run from proposed\, the harness lives one level up
    $sim = Split-Path $sim -Parent
}
$simRoot = $sim
$root    = Split-Path (Split-Path (Split-Path $simRoot -Parent) -Parent) -Parent
$repo    = Split-Path $root -Parent
$elf     = Join-Path $simRoot 'out\store_harness_qemu.elf'
$outDir  = Join-Path $simRoot 'out'

$tc = Join-Path $repo 'tools\gcc-arm'
$gdbExe = Get-ChildItem -LiteralPath $tc -Recurse -Filter 'arm-none-eabi-gdb.exe' -ErrorAction SilentlyContinue |
          Select-Object -First 1

# ----------------------------------------------------------- preflight ----
Write-Step 'preflight'
$qemuExe = $null
foreach ($cand in @(
        $(if ($QemuDir) { Join-Path $QemuDir 'qemu-system-arm.exe' } else { $null }),
        'C:\Users\User\AppData\Local\qemu\qemu-system-arm.exe',
        'C:\Program Files\qemu\qemu-system-arm.exe')) {
    if ($cand -and (Test-Path -LiteralPath $cand)) { $qemuExe = $cand; break }
}
if (-not $qemuExe) {
    $cmd = Get-Command 'qemu-system-arm' -ErrorAction SilentlyContinue
    if ($cmd) { $qemuExe = $cmd.Source }
}
if (-not $qemuExe) {
    Write-Fail 'qemu-system-arm.exe not found (pass -QemuDir, or install QEMU)'
    exit 2
}
if (-not (Test-Path -LiteralPath $elf)) {
    Write-Fail ('harness ELF missing: ' + $elf + '  (run build.ps1 first)')
    exit 2
}
if (-not $gdbExe) {
    Write-Fail 'arm-none-eabi-gdb.exe not found under tools\gcc-arm'
    exit 2
}
$gdbExe = $gdbExe.FullName
$script:Gdb = $gdbExe
Write-Step ('qemu : ' + $qemuExe)
Write-Step ('gdb  : ' + $gdbExe)
Write-Step ('elf  : ' + $elf)


# -------------------------------------------------------------- logging ----
$script:RunId  = (Get-Date).ToString('yyyyMMdd-HHmmss')
$script:LogDir = Join-Path $outDir ('qemu-run-' + $script:RunId)
New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
$logGdb    = Join-Path $script:LogDir 'gdb.log'
$logGdbErr = Join-Path $script:LogDir 'gdb.err'
$logQemu   = Join-Path $script:LogDir 'qemu.log'
$logQemuErr= Join-Path $script:LogDir 'qemu.err'
$logCmds   = Join-Path $script:LogDir 'commands.gdb'
$logSum    = Join-Path $script:LogDir 'summary.txt'
Write-Step ('logs : ' + $script:LogDir)

# ---------------------------------------------------------- free port -----
if ($Port -le 0) {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start(); $Port = $l.LocalEndpoint.Port; $l.Stop()
}

# ------------------------------------------------- the gdb command file ----
# Stopping point: harness.c:99 (0xfd0) is reached only after `sim_done = 1` (store at 0xfce).
# The RUNNER-* markers are the only machine-readable output gdb produces; this script parses them.
$gdbScript = @'
set confirm off
set pagination off
set width 0
set height 0
set breakpoint pending off
file __ELF__
target remote localhost:__PORT__
break harness.c:112
printf "RUNNER-CONNECTED port=__PORT__\n"
continue
printf "RUNNER-STOP pc=0x%x\n", $pc
printf "RUNNER-DONE %d\n", sim_done
printf "RUNNER-N %d\n", sim_nresults
set $i = 0
while $i < sim_nresults
  printf "RUNNER-PAIR %d %d\n", sim_results[$i], sim_results[$i + 1]
  set $i = $i + 2
end
printf "RUNNER-STATE count=%d nextPage=%d seq=%d upOn=%d oldOk=%d slot=%d\n", s_dir.count, s_dir.nextPage, s_dir.seq, s_upOn, s_oldOk, s_slot
printf "RUNNER-ENT used=%d kind=%d index=%d startPage=%d pages=%d len=%d crc=%u\n", s_dir.ent[0].used, s_dir.ent[0].kind, s_dir.ent[0].index, s_dir.ent[0].startPage, s_dir.ent[0].pages, s_dir.ent[0].len, s_dir.ent[0].crc
printf "RUNNER-COMPLETION: reached\n"
monitor quit
quit
'@
# gdb processes backslash escapes inside command files, so the path must use forward slashes
$gdbScript = $gdbScript.Replace('__ELF__', ($elf -replace '\\', '/')).Replace('__PORT__', [string] $Port)
$gdbScript | Set-Content -LiteralPath $logCmds -Encoding ascii

# ------------------------------------------------------- start QEMU -------
Write-Step ('starting qemu (-M mps2-an385 -nographic -S -gdb tcp::' + $Port + ')')
$qemuArgs = @('-M', 'mps2-an385', '-nographic', '-S', '-gdb', ('tcp::' + $Port), '-kernel', $elf)
$script:QemuCap = Start-Captured -Exe $qemuExe -Argv $qemuArgs -OutFile $logQemu -ErrFile $logQemuErr
$script:Qemu    = $script:QemuCap.Proc
Write-Step ('qemu pid = ' + $script:Qemu.Id)

# port readiness: poll the listening socket (a probe connection would disturb QEMU's single gdb stub)
$deadline = (Get-Date).AddSeconds($ConnectTimeoutSec)
$listening = $false
while ((Get-Date) -lt $deadline) {
    if ($script:Qemu.HasExited) { break }
    if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { $listening = $true; break }
    Start-Sleep -Milliseconds 200
}
if (-not $listening) {
    Save-Captured $script:QemuCap
    $qerr = ''
    if (Test-Path $logQemuErr) {
        $qe = Get-Content $logQemuErr -Raw
        if ($null -ne $qe) { $qerr = ([string] $qe) -replace "`r?`n", ' | ' }
    }
    if ($script:Qemu.HasExited) {
        $script:Qemu.Refresh()
        Write-Fail ('qemu exited before opening the gdb port (code ' + $script:Qemu.ExitCode + '). ' + $qerr)
    } else {
        Write-Fail ('qemu never opened gdb port ' + $Port + ' within ' + $ConnectTimeoutSec + ' s. ' + $qerr)
    }
    'TIMEOUT waiting for the gdb port - treated as FAILURE' | Set-Content -LiteralPath $logSum -Encoding utf8
    if (-not $script:Qemu.HasExited) { try { $script:Qemu.Kill() } catch { } }
    exit 3
}
Write-Step 'gdb port is listening'

# ------------------------------------------------------------- run gdb ----
function Stop-Qemu {
    if ($script:Qemu -and -not $script:Qemu.HasExited) { try { $script:Qemu.Kill() } catch { } }
    try { if ($script:Qemu) { $null = $script:Qemu.WaitForExit(5000) } } catch { }
    Save-Captured $script:QemuCap
}
function Finish([int] $code, [string] $verdict, [string[]] $lines) {
    $body = @()
    $body += ('run id      : ' + $script:RunId)
    $body += ('qemu        : ' + $qemuExe)
    $body += ('elf         : ' + $elf)
    $body += ('gdb port    : ' + $Port)
    $body += ('verdict     : ' + $verdict)
    $body += ('exit code   : ' + $code)
    $body += ''
    $body += $lines
    $body | Set-Content -LiteralPath $logSum -Encoding utf8
    Write-Step ('verdict: ' + $verdict + '   (exit ' + $code + ')')
    Write-Step ('summary: ' + $logSum)
    Stop-Qemu
    exit $code
}

Write-Step ('running gdb (batch, timeout ' + $GdbTimeoutSec + ' s)')
$script:GdbCap = Start-Captured -Exe $script:Gdb -Argv @('--batch', '-x', $logCmds) -OutFile $logGdb -ErrFile $logGdbErr
$gdbProc = $script:GdbCap.Proc
$finished = $gdbProc.WaitForExit($GdbTimeoutSec * 1000)
if ($finished) { Save-Captured $script:GdbCap }
if (-not $finished) {
    try { $gdbProc.Kill() } catch { }
    Save-Captured $script:GdbCap
    Finish 3 'FAIL - TIMEOUT: gdb never returned (harness did not reach harness.c:112)' @(
        'The breakpoint at harness.c:112 (the loop after sim_done = 1) was never hit: the harness either faulted or hung.',
        'A timeout is a failure, never a pass. See gdb.log / qemu.log.')
}
$gdbRc = $gdbProc.ExitCode
$text  = ''
if (Test-Path -LiteralPath $logGdb) {
    $raw = Get-Content -LiteralPath $logGdb -Raw
    if ($null -ne $raw) { $text = [string] $raw }     # -Raw yields $null for an empty file
}
$gdbErrText = ''
if (Test-Path -LiteralPath $logGdbErr) {
    $rawE = Get-Content -LiteralPath $logGdbErr -Raw
    if ($null -ne $rawE) { $gdbErrText = ([string] $rawE).Trim() }
}

if ($text -notmatch 'RUNNER-COMPLETION: reached') {
    $why = @()
    $why += ('gdb exit code: ' + $gdbRc)
    $why += 'The harness never printed RUNNER-COMPLETION (crash, fault, or the breakpoint was never reached).'
    if ($gdbErrText) { $why += 'gdb stderr:'; $why += ($gdbErrText -split "`r?`n" | ForEach-Object { '  ' + $_ }) }
    if ($text) { $why += 'gdb stdout (last 20 lines):'; $why += ($text -split "`r?`n" | Select-Object -Last 20 | ForEach-Object { '  ' + $_ }) }
    Finish 4 'FAIL - no completion marker' $why
}

# --------------------------------------------------- wait for QEMU exit ---
$qExited = $script:Qemu.WaitForExit($QemuExitTimeoutSec * 1000)
$qemuRc  = $null
if ($qExited) {
    Save-Captured $script:QemuCap
    $script:Qemu.Refresh()
    $qemuRc = $script:Qemu.ExitCode
} else {
    Stop-Qemu
}

# ------------------------------------------------------- parse results ----
$failures = New-Object System.Collections.ArrayList
$notes    = New-Object System.Collections.ArrayList

$done = $null; $nres = $null
if ($text -match 'RUNNER-DONE (-?\d+)') { $done = [int]$Matches[1] }
if ($text -match 'RUNNER-N (-?\d+)')    { $nres = [int]$Matches[1] }

$pairs = @{}
foreach ($m in [regex]::Matches($text, 'RUNNER-PAIR (\d+) (\d+)')) {
    $pairs[[int]$m.Groups[1].Value] = [int]$m.Groups[2].Value
}

# id -> expected value.  Ids 1..19 are the firmware assertions; ids 20/21 are the NAND op counters
# (erases / page programs) and are recorded, not asserted (21 pairs in total, 19 assertions).
# NOTE: a plain hashtable, not [ordered] -- PowerShell treats OrderedDictionary[int] as a POSITIONAL
# index, so $expected[3] would return the fourth value instead of the entry for key 3.
$expected = @{
    1 = 0;  2 = 0;  3 = 0;  4 = 1625; 5 = 0;  6 = 0;  7 = 0;  8 = 0;  9 = 0; 10 = 0
   11 = 9; 12 = 0; 13 = 0; 14 = 0;   15 = 5; 16 = 0; 17 = 0; 18 = 0; 19 = 0
}
$observedOps = @{ 20 = $null; 21 = $null }
$baselineOps = @{ 20 = 7;     21 = 5 }

if ($null -eq $done)   { [void]$failures.Add('sim_done was not readable') } elseif ($done -ne 1) { [void]$failures.Add('sim_done = ' + $done + ' (want 1)') }
if ($null -eq $nres)   { [void]$failures.Add('sim_nresults was not readable') } elseif ($nres -ne 42) { [void]$failures.Add('sim_nresults = ' + $nres + ' (want 42 = 21 pairs)') }

foreach ($id in $expected.Keys) {
    if ($pairs.ContainsKey($id)) {
        if ($pairs[$id] -ne $expected[$id]) {
            [void]$failures.Add('id ' + $id + ' = ' + $pairs[$id] + ' (want ' + $expected[$id] + ')')
        }
    } else { [void]$failures.Add('id ' + $id + ' missing from sim_results') }
}
foreach ($id in 20, 21) {
    if ($pairs.ContainsKey($id)) {
        $observedOps[$id] = $pairs[$id]
        if ($pairs[$id] -ne $baselineOps[$id]) {
            [void]$notes.Add('id ' + $id + ' op counter changed: ' + $pairs[$id] + ' (baseline ' + $baselineOps[$id] + ')')
        }
    } else { [void]$notes.Add('id ' + $id + ' (op counter) missing') }
}

# ------------------------------------------- final storage-state checks ----
$cnt = $null; $nxp = $null; $seq = $null; $upOn = $null; $oldOk = $null; $slot = $null
if ($text -match 'RUNNER-STATE count=(\d+) nextPage=(\d+) seq=(\d+) upOn=(\d+) oldOk=(\d+) slot=(\d+)') {
    $cnt  = [int]$Matches[1]; $nxp = [int]$Matches[2]; $seq = [int]$Matches[3]
    $upOn = [int]$Matches[4]; $oldOk = [int]$Matches[5]; $slot = [int]$Matches[6]
} else { [void]$failures.Add('storage-state line missing from gdb output') }

$used = $null; $kind = $null; $idx = $null; $startPage = $null; $pages = $null; $len = $null; $crc = $null
if ($text -match 'RUNNER-ENT used=(\d+) kind=(\d+) index=(\d+) startPage=(\d+) pages=(\d+) len=(\d+) crc=(\d+)') {
    $used = [int]$Matches[1]; $kind = [int]$Matches[2]; $idx = [int]$Matches[3]
    $startPage = [int]$Matches[4]; $pages = [int]$Matches[5]; $len = [int]$Matches[6]; $crc = [decimal]$Matches[7]
} else { [void]$failures.Add('directory-entry line missing from gdb output') }

$stateExpected = @{ count = 1; nextPage = 193; seq = 4; upOn = 0; oldOk = 1; slot = 1 }
$stateActual   = @{ count = $cnt; nextPage = $nxp; seq = $seq; upOn = $upOn; oldOk = $oldOk; slot = $slot }
foreach ($k in $stateExpected.Keys) {
    if ($null -eq $stateActual[$k]) { continue }
    if ($stateActual[$k] -ne $stateExpected[$k]) {
        [void]$failures.Add('state ' + $k + ' = ' + $stateActual[$k] + ' (want ' + $stateExpected[$k] + ')')
    }
}
$entExpected = @{ used = 165; kind = 1; index = 1; startPage = 192; pages = 1; len = 1625; crc = 3472269821 }
$entActual   = @{ used = $used; kind = $kind; index = $idx; startPage = $startPage; pages = $pages; len = $len; crc = $crc }
foreach ($k in $entExpected.Keys) {
    if ($null -eq $entActual[$k]) { continue }
    if ($entActual[$k] -ne $entExpected[$k]) {
        [void]$failures.Add('entry ' + $k + ' = ' + $entActual[$k] + ' (want ' + $entExpected[$k] + ')')
    }
}

if (-not $qExited) {
    [void]$failures.Add('qemu did not exit within ' + $QemuExitTimeoutSec + ' s after `monitor quit` (killed)')
} elseif ($null -ne $qemuRc -and $qemuRc -ne 0) {
    [void]$failures.Add('qemu exit code ' + $qemuRc + ' (want 0)')
}

# ------------------------------------------------------------- summary ----
$body = @()
$body += 'sim_results pairs read from the target (21 pairs = 42 words):'
foreach ($id in ($pairs.Keys | Sort-Object)) {
    $want = if ($expected.Contains($id)) { [string]$expected[$id] } else { '(op counter)' }
    $mark = if ($expected.Contains($id) -and $pairs[$id] -ne $expected[$id]) { ' MISMATCH' } else { '' }
    $body += ('  id {0,2} = {1,-6} want {2}{3}' -f $id, $pairs[$id], $want, $mark)
}
$body += ''
$body += ('sim_done      : ' + $done)
$body += ('sim_nresults  : ' + $nres)
$body += ('state         : count={0} nextPage={1} seq={2} upOn={3} oldOk={4} slot={5}' -f $cnt, $nxp, $seq, $upOn, $oldOk, $slot)
$body += ('entry[0]      : used={0} kind={1} index={2} startPage={3} pages={4} len={5} crc={6}' -f $used, $kind, $idx, $startPage, $pages, $len, $crc)
$body += ''
$body += ('gdb exit code : ' + $gdbRc)
$body += ('qemu exit code: ' + $(if ($qExited) { [string]$qemuRc } else { 'did not exit' }))
$body += ('logs          : ' + $script:LogDir)
if ($notes.Count)   { $body += ''; $body += 'notes:';    foreach ($n in $notes)    { $body += ('  ' + $n) } }
if ($failures.Count) {
    $body += ''
    $body += 'FAILURES:'
    foreach ($f in $failures) { $body += ('  ' + $f) }
    Finish 1 ('FAIL - ' + $failures.Count + ' check(s) failed') $body
}

$body += ''
$body += ('PASS - 19/19 assertions, 21/21 pairs, state and entry match, gdb rc=' + $gdbRc + ', qemu rc=' + $qemuRc)
Finish 0 'PASS - all assertions and state checks matched' $body

