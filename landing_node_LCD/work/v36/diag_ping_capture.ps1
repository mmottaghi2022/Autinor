<#
  diag_ping_capture.ps1  --  V3.6: capture the DIAG_TRACE console while four PINGs are sent.

  LIVE MODE (default)
    * opens the node console on COM5 (921600 8N1) and copies EVERY received byte to raw_com5.bin
    * opens the dongle SLCAN channel (WiFi 192.168.1.52:8090, or USB COM4) with V / C / S6 / O / Y
    * sends four single 0x2A0 PING frames, ~2 s apart:  SLCAN line  t2A080100000000000000
    * timestamps every received chunk with a stopwatch and parses the console stream into events:
      raw 0xA5 records (0xA5 + 8 bytes) and text lines
    * writes: raw_com5.bin, raw_dongle.txt, timeline.csv, events.txt, correlation.csv,
      correlation.txt, summary.txt, meta.txt
    * correlates [RX] / [DISP] / [TX] / [DIAG] / [Q] FULL / A5 with each PING
    * reports MISSING / AMBIGUOUS correlations as flags; it never invents an attribution

  OFFLINE MODES (no serial port, no socket, no CAN frame, no hardware)
    -SelfTest            synthetic byte stream + synthetic timeline: asserts the parser and the
                         correlation / classification logic, prints PASS / FAIL per check
    -ReplayTimeline <f>  re-run only the analysis over a timeline.csv written by an earlier run

  This script sends nothing to the CAN bus except the PING frames it is asked to send, it does
  not flash and it changes nothing on the node.

  EXPECTED CONSOLE RECORDS (DIAG_TRACE build; ican.c:121-176, 803-818; proto.c:1206-1228)
    [RX] id=0x20xA0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0
    [DISP] id=0x20xA0 dlc=8 op=0x1 st=0 sid=0x0 gen=0 have=0
    [TX] queued id=0x20xA1 b0=0x2
    [TX] DROP id=0x20xA1 b0=0x2 all mailboxes busy
    [Q] FULL - dropped id=0x20xA0 b0=0x1
    [DIAG] rx=<n> qfull=<n> qmax=<n> txok=<n> txfail=<n> ldata=<n> lctl=<n> over=<n> fovr=<n> txnom=<n>
    A5 02 00 01 06 03 00 00 00            (raw 0xA5 + 8 bytes on the same USART1 stream)
  NOTE diag_id() (ican.c:87-91) calls UART_DebugHex() twice and UART_DebugHex() prefixes every
  value with "0x", so the id literally renders as "0x20xA0" (and "0x20xA1"). The parser removes
  every "0x" before comparing, so a plain "2A0" form is accepted as well.

  USAGE
    powershell -NoProfile -ExecutionPolicy Bypass -File work\v36\diag_ping_capture.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File work\v36\diag_ping_capture.ps1 -SelfTest
    powershell -NoProfile -ExecutionPolicy Bypass -File work\v36\diag_ping_capture.ps1 -ReplayTimeline <timeline.csv>
#>
param(
    [string]$ConsolePort = 'COM5',
    [int]$ConsoleBaud = 921600,
    [ValidateSet('wifi', 'usb')][string]$Dongle = 'wifi',
    [string]$DongleHost = '192.168.1.52',
    [int]$DonglePort = 8090,
    [string]$DongleCom = 'COM4',
    [int]$DongleBaud = 115200,
    [int]$Pings = 4,
    [int]$GapMs = 2000,
    [int]$WarmupMs = 1500,
    [int]$TailMs = 2500,
    [int]$PreMarginMs = 40,
    [string]$OutDir = '',
    [string]$ReplayTimeline = '',
    [switch]$SelfTest
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------- state ----------------------------------------------------------------
$script:Ev = New-Object System.Collections.ArrayList          # events: pscustomobject { t; kind; text }
$script:Pend = New-Object System.Collections.ArrayList        # byte list of the parsing state machine
$script:RawStream = $null                                     # FileStream for raw_com5.bin
$script:Tw = $null                                            # StreamWriter for timeline.csv
$script:Failures = 0
$script:Checks = 0

function Add-Ev([double]$t, [string]$kind, [string]$text) {
    $o = New-Object psobject -Property @{ t = [double]$t; kind = $kind; text = $text }
    [void]$script:Ev.Add($o)
    if ($null -ne $script:Tw) {
        $script:Tw.WriteLine(('{0:F1},{1},{2}' -f $t, $kind, ($text -replace ',', ';')))
        $script:Tw.Flush()
    }
    return $o
}

function Get-Hex([byte[]]$b, [int]$off, [int]$len) {
    $s = @()
    for ($i = 0; $i -lt $len; $i++) { $s += $b[$off + $i].ToString('X2') }
    return ($s -join ' ')
}

# ------------------------------------------------------------ byte parser ------------------------------------------------------------
# Consumes the COM5 byte stream:  raw 0xA5 + 8 bytes  ->  A5REC ;  other bytes -> CRLF-terminated LINE.
# State is kept in $script:Pend so a record or a line split across two reads is reassembled.
function Feed-Bytes([byte[]]$chunk, [double]$t) {
    if ($null -ne $script:RawStream) { $script:RawStream.Write($chunk, 0, $chunk.Length); $script:RawStream.Flush() }
    foreach ($b in $chunk) { [void]$script:Pend.Add([byte]$b) }

    while ($script:Pend.Count -gt 0) {
        if ([byte]$script:Pend[0] -eq 0xA5) {
            if ($script:Pend.Count -lt 9) { break }                        # need 8 more bytes
            $rec = New-Object byte[] 9
            for ($i = 0; $i -lt 9; $i++) { $rec[$i] = [byte]$script:Pend[$i] }
            $script:Pend.RemoveRange(0, 9)
            [void](Add-Ev $t 'A5REC' (Get-Hex $rec 1 8))
        }
        else {
            $idx = -1
            for ($i = 0; $i -lt $script:Pend.Count; $i++) { if ([byte]$script:Pend[$i] -eq 0x0A) { $idx = $i; break } }
            if ($idx -lt 0) { break }                                      # no complete line yet
            $lineBytes = New-Object byte[] $idx
            for ($i = 0; $i -lt $idx; $i++) { $lineBytes[$i] = [byte]$script:Pend[$i] }
            $script:Pend.RemoveRange(0, $idx + 1)
            $line = [System.Text.Encoding]::ASCII.GetString($lineBytes).TrimEnd("`r")
            if ($line.Trim().Length -gt 0) { [void](Add-Ev $t 'LINE' $line) }
        }
    }
}
# ------------------------------------------------------- record patterns -------------------------------------------------------
$RX_PAT    = '\[RX\] id=(\S+) dlc=(\d+) d=(.*)$'
$DISP_PAT  = '\[DISP\] id=(\S+) dlc=(\d+) op=(\S+) st=(\d+) sid=(\S+) gen=(\d+) have=(\d+)'
$TXQ_PAT   = '\[TX\] queued id=(\S+) b0=(\S+)'
$TXD_PAT   = '\[TX\] DROP id=(\S+)'
$QFULL_PAT = '\[Q\] FULL - dropped id=(\S+)'
$DIAG_PAT  = '\[DIAG\] rx=(\d+) qfull=(\d+) qmax=(\d+) txok=(\d+) txfail=(\d+) ldata=(\d+) lctl=(\d+) over=(\d+) fovr=(\d+) txnom=(\d+)'
$LOST_PAT  = '\[DIAG\] capture lost (\d+)'
$REJ_PAT   = '\[DISP\] REJECTED_OPCODE op=(\S+)'

function Get-IdCore([string]$tok) {
    # '0x20xA0' -> '2A0' ; '0x2A0' -> '2A0' ; '2A0' -> '2A0'
    return (($tok -replace '0x', '') -replace '[^0-9A-Fa-f]', '').ToUpper()
}

function Get-DiagList {
    $d = @()
    foreach ($e in $script:Ev) {
        if ($e.kind -ne 'LINE') { continue }
        $m = [regex]::Match($e.text, $DIAG_PAT)
        if ($m.Success) {
            $d += [pscustomobject]@{
                t = $e.t; rx = [int]$m.Groups[1].Value; qfull = [int]$m.Groups[2].Value
                qmax = [int]$m.Groups[3].Value; txok = [int]$m.Groups[4].Value
                txfail = [int]$m.Groups[5].Value; ldata = [int]$m.Groups[6].Value
                lctl = [int]$m.Groups[7].Value; over = [int]$m.Groups[8].Value
                fovr = [int]$m.Groups[9].Value; txnom = [int]$m.Groups[10].Value
            }
        }
    }
    return , $d
}

function Get-DiagSnap($diag, [double]$tBefore) {
    $hit = $null
    foreach ($x in $diag) { if ($x.t -lt $tBefore) { $hit = $x } }
    return $hit
}

function Sub16([int]$a, [int]$b) {   # a - b on 16-bit wrapping counters
    $d = ($a - $b) % 65536
    if ($d -lt 0) { $d += 65536 }
    return $d
}

# ------------------------------------------------------------ correlation ------------------------------------------------------------
# One row per PING. Every count comes from the timestamped event list; an outcome that does not
# have one of the known shapes is reported as UNCLASSIFIED with its numbers and flags, never guessed.
function Analyze([double[]]$pingT, [double]$endT, [int]$preMargin) {
    $diag = Get-DiagList
    $rows = @()
    $assigned = @{}
    $n = $pingT.Count

    for ($i = 0; $i -lt $n; $i++) {
        $lo = $pingT[$i] - $preMargin
        $hi = $endT
        if ($i -lt ($n - 1)) { $hi = $pingT[$i + 1] - $preMargin }

        $rx = 0; $disp = 0; $txq = 0; $txd = 0; $a5 = 0; $qf = 0
        $rxo = 0; $dispo = 0; $rej = 0; $lost = 0; $edge = $false
        for ($k = 0; $k -lt $script:Ev.Count; $k++) {
            $e = $script:Ev[$k]
            if ($e.t -lt $lo -or $e.t -ge $hi) { continue }
            if ($e.kind -eq 'A5REC') {
                $a5++; $assigned[$k] = $i
                if (($e.t - $lo) -lt 5 -or ($hi - $e.t) -lt 5) { $edge = $true }
                continue
            }
            if ($e.kind -ne 'LINE') { continue }
            $t = $e.text
            $m = [regex]::Match($t, $RX_PAT)
            if ($m.Success) {
                $assigned[$k] = $i
                if (($e.t - $lo) -lt 5 -or ($hi - $e.t) -lt 5) { $edge = $true }
                if ((Get-IdCore $m.Groups[1].Value) -eq '2A0') { $rx++ } else { $rxo++ }
                continue
            }
            $m = [regex]::Match($t, $DISP_PAT)
            if ($m.Success) {
                $assigned[$k] = $i
                if ((Get-IdCore $m.Groups[1].Value) -eq '2A0') { $disp++ } else { $dispo++ }
                continue
            }
            $m = [regex]::Match($t, $TXQ_PAT)
            if ($m.Success) { if ((Get-IdCore $m.Groups[1].Value) -eq '2A1') { $txq++ }; $assigned[$k] = $i; continue }
            $m = [regex]::Match($t, $TXD_PAT)
            if ($m.Success) { $txd++; $assigned[$k] = $i; continue }
            $m = [regex]::Match($t, $QFULL_PAT)
            if ($m.Success) { $qf++; $assigned[$k] = $i; continue }
            $m = [regex]::Match($t, $LOST_PAT)
            if ($m.Success) { $lost += [int]$m.Groups[1].Value; $assigned[$k] = $i; continue }
            $m = [regex]::Match($t, $REJ_PAT)
            if ($m.Success) { $rej++; $assigned[$k] = $i; continue }
        }

        # ---- class, from the counts only ----
        $class = 'UNCLASSIFIED'
        if ($rx -eq 1 -and $disp -eq 1 -and $a5 -eq 1 -and $txq -eq 1) { $class = 'OK-1-1' }
        elseif ($rx -eq 0 -and $disp -eq 0 -and $a5 -eq 0 -and $txq -eq 0 -and $qf -eq 0) { $class = 'NO-EVIDENCE' }
        elseif ($rx -eq 1 -and $disp -eq 0) { $class = 'DISPATCH-MISSING' }
        elseif ($rx -eq 2 -and $disp -eq 2) { $class = 'DUP-IN-FIFO-COPY' }
        elseif ($rx -eq 1 -and $disp -eq 2) { $class = 'DUP-AFTER-FIFO-COPY' }
        elseif ($rx -eq 0 -and ($disp -gt 0 -or $a5 -gt 0)) { $class = 'RX-MISSING-BUT-ANSWERED' }

        # ---- independent consistency flags (always reported, whatever the class) ----
        $flags = @()
        if ($a5 -ne $disp) { $flags += 'A5!=DISP' }
        if ($txq -ne $disp) { $flags += 'TXQ!=DISP' }
        if ($rx -ne $disp) { $flags += 'RX!=DISP' }
        if ($txd -gt 0) { $flags += 'TX-DROP' }
        if ($qf -gt 0) { $flags += 'QFULL' }
        if ($lost -gt 0) { $flags += ('CAPTURE-LOST=' + $lost) }
        if ($edge) { $flags += 'EDGE-CLOSE(ambiguous)' }
        if ($class -eq 'NO-EVIDENCE') { $flags += 'window-empty' }

        # ---- [DIAG] counter deltas (cumulative counters, printed after a batch of records) ----
        $snapBefore = Get-DiagSnap $diag $lo
        $snapAfter = $null
        foreach ($x in $diag) { if ($x.t -ge $lo -and $x.t -lt $hi) { $snapAfter = $x } }
        $dRx = ''; $dTxok = ''; $dTxfail = ''; $dFovr = ''; $dLd = ''; $dLc = ''; $dOv = ''; $dTn = ''; $qmaxV = ''
        if ($null -ne $snapAfter) {
            $qmaxV = $snapAfter.qmax
            if ($null -ne $snapBefore) {
                $dRx = Sub16 $snapAfter.rx $snapBefore.rx
                $dTxok = Sub16 $snapAfter.txok $snapBefore.txok
                $dTxfail = Sub16 $snapAfter.txfail $snapBefore.txfail
                $dFovr = Sub16 $snapAfter.fovr $snapBefore.fovr
                $dLd = Sub16 $snapAfter.ldata $snapBefore.ldata
                $dLc = Sub16 $snapAfter.lctl $snapBefore.lctl
                $dOv = Sub16 $snapAfter.over $snapBefore.over
                $dTn = Sub16 $snapAfter.txnom $snapBefore.txnom
            }
            else { $flags += 'NO-DIAG-BEFORE' }
            if ($dRx -ne '' -and $dRx -lt $rx) { $flags += 'DIAG-RX-DELTA<RX' }
        }
        else { $flags += 'NO-DIAG-LINE' }

        $rows += [pscustomobject]@{
            ping = ($i + 1); t_ms = [int]$pingT[$i]; RX_2A0 = $rx; DISP_2A0 = $disp; TXQ_2A1 = $txq
            A5 = $a5; QFULL = $qf; RX_other = $rxo; DISP_other = $dispo; TX_DROP = $txd; REJ_OP = $rej
            D_rx = $dRx; D_txok = $dTxok; D_txfail = $dTxfail; D_fovr = $dFovr; D_ldata = $dLd
            D_lctl = $dLc; D_over = $dOv; D_txnom = $dTn; QMAX = $qmaxV
            Class = $class; Flags = ($flags -join ';')
        }
    }

    # ---- events that fell outside every window (a correlation that would otherwise be silent) ----
    $orphans = @()
    for ($k = 0; $k -lt $script:Ev.Count; $k++) {
        $e = $script:Ev[$k]
        if ($e.kind -ne 'LINE' -and $e.kind -ne 'A5REC') { continue }     # PING_TX / DONGLE_* are ours
        if ($e.kind -eq 'LINE' -and $e.text -match $DIAG_PAT) { continue }  # cumulative counter snapshot, used above
        if (-not $assigned.ContainsKey($k)) { $orphans += $e }
    }
    return @{ rows = $rows; orphans = $orphans }
}
# ------------------------------------------------------------- reporting -------------------------------------------------------------
$LEGEND = @(
    'OK-1-1                  RX_2A0=1 DISP_2A0=1 TXQ_2A1=1 A5=1  -> the expected healthy shape',
    'DISPATCH-MISSING        RX_2A0=1 DISP_2A0=0                -> copied out of FIFO0, never reached PROTO_OnFrame',
    'DUP-IN-FIFO-COPY        RX_2A0=2 DISP_2A0=2                -> ONE physical frame became TWO copies inside fifo_drain (audit C6)',
    'DUP-AFTER-FIFO-COPY     RX_2A0=1 DISP_2A0=2                -> duplicated after the FIFO copy (ring/pop) - contradicts model T5',
    'RX-MISSING-BUT-ANSWERED RX_2A0=0, answer present           -> check the capture window; do not trust this row',
    'NO-EVIDENCE             nothing in the window              -> no [RX], no [DISP], no A5: the frame left no trace on COM5',
    'UNCLASSIFIED            none of the shapes above            -> read the columns and the flags; do not guess'
)

function Write-Results($res, [string]$dir, [string]$note) {
    $rows = $res.rows
    $orph = $res.orphans
    if ($note) { [System.IO.File]::AppendAllText((Join-Path $dir 'summary.txt'), ($note + "`r`n")) }

    # ---- correlation.csv ----
    $hdr = 'ping,t_ms,RX_2A0,DISP_2A0,TXQ_2A1,A5,QFULL,RX_other,DISP_other,TX_DROP,REJ_OP,D_rx,D_txok,D_txfail,D_fovr,D_ldata,D_lctl,D_over,D_txnom,QMAX,Class,Flags'
    $csv = @($hdr)
    foreach ($r in $rows) {
        $csv += (('{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11},{12},{13},{14},{15},{16},{17},{18},{19},{20},{21}' -f `
                    $r.ping, $r.t_ms, $r.RX_2A0, $r.DISP_2A0, $r.TXQ_2A1, $r.A5, $r.QFULL, $r.RX_other, $r.DISP_other,
                $r.TX_DROP, $r.REJ_OP, $r.D_rx, $r.D_txok, $r.D_txfail, $r.D_fovr, $r.D_ldata, $r.D_lctl, $r.D_over,
                $r.D_txnom, $r.QMAX, $r.Class, $r.Flags))
    }
    [System.IO.File]::WriteAllLines((Join-Path $dir 'correlation.csv'), $csv)

    # ---- correlation.txt ----
    $t = @()
    $t += ('{0,-5} {1,-7} {2,-7} {3,-8} {4,-8} {5,-4} {6,-6} {7,-5} {8,-6} {9,-7} {10,-9} {11}' -f `
            'PING', 't_ms', 'RX_2A0', 'DISP_2A0', 'TXQ_2A1', 'A5', 'QFULL', 'D_rx', 'D_txok', 'D_fovr', 'D_txnom', 'CLASS  | FLAGS')
    foreach ($r in $rows) {
        $t += ('{0,-5} {1,-7} {2,-7} {3,-8} {4,-8} {5,-4} {6,-6} {7,-5} {8,-6} {9,-7} {10,-9} {11}  | {12}' -f `
                $r.ping, $r.t_ms, $r.RX_2A0, $r.DISP_2A0, $r.TXQ_2A1, $r.A5, $r.QFULL, $r.D_rx, $r.D_txok, $r.D_fovr,
            $r.D_txnom, $r.Class, $r.Flags)
    }
    $t += ''
    $t += ('unattributed console lines/records (no known pattern in a PING window, or outside all windows): ' + $orph.Count)
    $i = 0
    foreach ($o in $orph) { if ($i -lt 12) { $t += ('   t=' + ('{0:F1}' -f $o.t) + ' ms  ' + $o.kind + '  ' + $o.text) }; $i++ }
    $t += ''
    $t += 'LEGEND'
    foreach ($l in $LEGEND) { $t += ('  ' + $l) }
    [System.IO.File]::WriteAllLines((Join-Path $dir 'correlation.txt'), $t)
    return $csv
}
# -------------------------------------------------------------- self test --------------------------------------------------------------
function Assert([bool]$cond, [string]$what) {
    $script:Checks++
    if ($cond) { Write-Host ('  PASS  ' + $what) }
    else { $script:Failures++; Write-Host ('  FAIL  ' + $what) }
}

function Invoke-SelfTest {
    Write-Host 'diag_ping_capture.ps1 -SelfTest   (no serial port, no socket, no hardware)'

    # ---- A. byte parser: an 0xA5 record and four lines, split across three read fragments ----
    $script:Ev.Clear(); $script:Pend.Clear()
    $a5 = [byte[]]@(0xA5, 0x02, 0x00, 0x01, 0x06, 0x03, 0x00, 0x00, 0x00)
    $txt = "[RX] id=0x2A0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0`r`n" +
           "[DISP] id=0x20xA0 dlc=8 op=0x1 st=0 sid=0x0 gen=0 have=0`r`n" +
           "[TX] queued id=0x20xA1 b0=0x2`r`n" +
           "[DIAG] rx=1 qfull=0 qmax=1 txok=1 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0`r`n"
    $tb = [System.Text.Encoding]::ASCII.GetBytes($txt)
    $all = New-Object byte[] ($a5.Length + $tb.Length)
    [Array]::Copy($a5, 0, $all, 0, $a5.Length)
    [Array]::Copy($tb, 0, $all, $a5.Length, $tb.Length)
    $f1 = New-Object byte[] 4; [Array]::Copy($all, 0, $f1, 0, 4); Feed-Bytes $f1 100.0
    $f2 = New-Object byte[] 22; [Array]::Copy($all, 4, $f2, 0, 22); Feed-Bytes $f2 101.0
    $rest = New-Object byte[] ($all.Length - 26); [Array]::Copy($all, 26, $rest, 0, $rest.Length); Feed-Bytes $rest 102.0
    $a5c = @($script:Ev | Where-Object { $_.kind -eq 'A5REC' })
    $lnc = @($script:Ev | Where-Object { $_.kind -eq 'LINE' })
    Assert ($a5c.Count -eq 1) 'parser: exactly one A5 record reassembled across two fragments'
    Assert ($a5c[0].text -eq '02 00 01 06 03 00 00 00') 'parser: A5 record payload kept intact'
    Assert ($lnc.Count -eq 4) 'parser: four text lines out of three fragments'
    Assert ($lnc[0].text -like '*[[]RX[]] id=0x2A0*') 'parser: legacy id form (0x2A0) kept verbatim'
    Assert ((Get-IdCore '0x20xA0') -eq '2A0') "id normaliser: '0x20xA0' -> '2A0'"
    Assert ((Get-IdCore '0x2A0') -eq '2A0') "id normaliser: '0x2A0' -> '2A0'"
    Assert ((Sub16 0 65535) -eq 1) 'counter delta wraps on 16 bits'

    # ---- B. correlation: four synthetic PING windows with four different shapes ----
    $script:Ev.Clear(); $script:Pend.Clear()
    [void](Add-Ev 1000 'LINE' '[DIAG] rx=0 qfull=0 qmax=0 txok=0 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0')
    # PING 1: healthy
    [void](Add-Ev 1500 'PING_TX' 'ping 1 -> t2A080100000000000000')
    [void](Add-Ev 1505 'A5REC' '02 00 01 06 03 00 00 00')
    [void](Add-Ev 1510 'LINE' '[RX] id=0x20xA0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0')
    [void](Add-Ev 1510 'LINE' '[DISP] id=0x20xA0 dlc=8 op=0x1 st=0 sid=0x0 gen=0 have=0')
    [void](Add-Ev 1510 'LINE' '[TX] queued id=0x20xA1 b0=0x2')
    [void](Add-Ev 1515 'LINE' '[DIAG] rx=1 qfull=0 qmax=1 txok=1 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0')
    # PING 2: one FIFO copy, no dispatch
    [void](Add-Ev 3500 'PING_TX' 'ping 2 -> t2A080100000000000000')
    [void](Add-Ev 3510 'LINE' '[RX] id=0x20xA0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0')
    [void](Add-Ev 3515 'LINE' '[DIAG] rx=2 qfull=0 qmax=1 txok=1 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0')
    # PING 3: two FIFO copies, two dispatches
    [void](Add-Ev 5500 'PING_TX' 'ping 3 -> t2A080100000000000000')
    [void](Add-Ev 5505 'A5REC' '02 00 01 06 03 00 00 00')
    [void](Add-Ev 5505 'A5REC' '02 00 01 06 03 00 00 00')
    [void](Add-Ev 5510 'LINE' '[RX] id=0x20xA0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0')
    [void](Add-Ev 5510 'LINE' '[RX] id=0x20xA0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0')
    [void](Add-Ev 5510 'LINE' '[DISP] id=0x20xA0 dlc=8 op=0x1 st=0 sid=0x0 gen=0 have=0')
    [void](Add-Ev 5510 'LINE' '[DISP] id=0x20xA0 dlc=8 op=0x1 st=0 sid=0x0 gen=0 have=0')
    [void](Add-Ev 5510 'LINE' '[TX] queued id=0x20xA1 b0=0x2')
    [void](Add-Ev 5510 'LINE' '[TX] queued id=0x20xA1 b0=0x2')
    [void](Add-Ev 5515 'LINE' '[DIAG] rx=4 qfull=0 qmax=2 txok=3 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0')
    # PING 4: healthy again
    [void](Add-Ev 7500 'PING_TX' 'ping 4 -> t2A080100000000000000')
    [void](Add-Ev 7505 'A5REC' '02 00 01 06 03 00 00 00')
    [void](Add-Ev 7510 'LINE' '[RX] id=0x20xA0 dlc=8 d=0x1 0x0 0x0 0x0 0x0 0x0 0x0 0x0')
    [void](Add-Ev 7510 'LINE' '[DISP] id=0x20xA0 dlc=8 op=0x1 st=0 sid=0x0 gen=0 have=0')
    [void](Add-Ev 7510 'LINE' '[TX] queued id=0x20xA1 b0=0x2')
    [void](Add-Ev 7515 'LINE' '[DIAG] rx=5 qfull=0 qmax=2 txok=4 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0')
    # an event outside every window
    [void](Add-Ev 9000 'LINE' '[SES] state=0 sid=0x0 gen=0 pending=0 open=0 expired=0')

    $res = Analyze @(1500.0, 3500.0, 5500.0, 7500.0) 10000.0 40
    Assert ($res.rows.Count -eq 4) 'correlation: one row per PING'
    Assert ($res.rows[0].Class -eq 'OK-1-1') ('PING 1 class OK-1-1 (got ' + $res.rows[0].Class + ' / ' + $res.rows[0].Flags + ')')
    Assert ($res.rows[1].Class -eq 'DISPATCH-MISSING') ('PING 2 class DISPATCH-MISSING (got ' + $res.rows[1].Class + ' / ' + $res.rows[1].Flags + ')')
    Assert ($res.rows[2].Class -eq 'DUP-IN-FIFO-COPY') ('PING 3 class DUP-IN-FIFO-COPY (got ' + $res.rows[2].Class + ' / ' + $res.rows[2].Flags + ')')
    Assert ($res.rows[3].Class -eq 'OK-1-1') ('PING 4 class OK-1-1 (got ' + $res.rows[3].Class + ' / ' + $res.rows[3].Flags + ')')
    Assert ($res.rows[2].RX_2A0 -eq 2 -and $res.rows[2].DISP_2A0 -eq 2) 'PING 3 counted 2 RX and 2 DISP'
    Assert ($res.rows[0].D_rx -eq 1 -and $res.rows[1].D_rx -eq 1 -and $res.rows[2].D_rx -eq 2 -and $res.rows[3].D_rx -eq 1) 'DIAG rx= deltas per window are 1/1/2/1'
    Assert ($res.rows[1].Flags -like '*RX!=DISP*') 'PING 2 flagged RX!=DISP'
    Assert ($res.orphans.Count -eq 1) ('orphan events reported (got ' + $res.orphans.Count + ')')

    $tdir = Join-Path $env:TEMP 'diag_selftest'
    if (Test-Path -LiteralPath $tdir) { Remove-Item -LiteralPath $tdir -Recurse -Force }
    New-Item -ItemType Directory -Path $tdir -Force | Out-Null
    $csv = Write-Results $res $tdir 'SELFTEST'
    Assert ($csv.Count -eq 5) ('correlation.csv has header + 4 rows (got ' + $csv.Count + ')')

    Write-Host ''
    Write-Host ('  ' + $script:Checks + ' checks, ' + $script:Failures + ' failure(s)')
    if ($script:Failures -gt 0) { return 1 } else { return 0 }
}
# ------------------------------------------------------------- dongle I/O -------------------------------------------------------------
$script:ns = $null
$script:dsp = $null
$script:Dlog = $null

function Send-Dongle([string]$txt) {
    try {
        if ($null -ne $script:ns) {
            $b = [System.Text.Encoding]::ASCII.GetBytes($txt + "`r")
            $script:ns.Write($b, 0, $b.Length); $script:ns.Flush()
        }
        elseif ($null -ne $script:dsp) { $script:dsp.Write($txt + "`r") }
    } catch { }
    if ($null -ne $script:Dlog) { $script:Dlog.WriteLine(('-> ' + $txt)); $script:Dlog.Flush() }
}

function Read-Dongle([double]$t) {
    $sb = New-Object System.Text.StringBuilder
    try {
        if ($null -ne $script:ns) {
            while ($script:ns.DataAvailable) {
                $b = New-Object byte[] 512
                $n = $script:ns.Read($b, 0, $b.Length)
                if ($n -le 0) { break }
                [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($b, 0, $n))
            }
        }
        elseif ($null -ne $script:dsp) {
            $n = $script:dsp.BytesToRead
            if ($n -gt 0) {
                $b = New-Object byte[] $n
                $r = $script:dsp.Read($b, 0, $n)
                [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($b, 0, $r))
            }
        }
    } catch { }
    $s = $sb.ToString()
    if ($s.Length -gt 0) {
        if ($null -ne $script:Dlog) {
            $flat = (($s -replace "`r", '<CR>') -replace "`n", '<LF>')
            $script:Dlog.WriteLine(('<- ' + $flat)); $script:Dlog.Flush()
        }
        foreach ($part in ($s -split "`n")) {
            $p = $part.Trim()
            if ($p.Length -gt 0) { [void](Add-Ev $t 'DONGLE' $p) }
        }
    }
    return $s
}

# ----------------------------------------------------------- replay (offline) -----------------------------------------------------------
function Invoke-Replay([string]$timelinePath, [string]$outDir, [int]$preMargin, [int]$tailMs) {
    if (-not (Test-Path -LiteralPath $timelinePath)) { Write-Host ('no such timeline: ' + $timelinePath); return 3 }
    $script:Ev.Clear(); $script:Pend.Clear()
    foreach ($ln in (Get-Content -LiteralPath $timelinePath)) {
        $m = [regex]::Match($ln, '^([0-9.]+),([^,]+),(.*)$')
        if ($m.Success) { [void](Add-Ev ([double]$m.Groups[1].Value) $m.Groups[2].Value $m.Groups[3].Value) }
    }
    $pingT = @()
    foreach ($e in $script:Ev) { if ($e.kind -eq 'PING_TX') { $pingT += [double]$e.t } }
    if ($pingT.Count -eq 0) { Write-Host 'no PING_TX rows in the timeline - nothing to correlate'; return 4 }
    if (-not $outDir) { $outDir = Split-Path -Parent $timelinePath }
    if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
    $endT = $pingT[$pingT.Count - 1] + $tailMs
    $last = 0.0
    foreach ($e in $script:Ev) { if ($e.t -gt $last) { $last = [double]$e.t } }
    if ($last -gt $endT) { $endT = $last + 1.0 }
    $res = Analyze $pingT $endT $preMargin
    [void](Write-Results $res $outDir ('REPLAY of ' + (Split-Path -Leaf $timelinePath)))
    Write-Host ('replayed ' + $script:Ev.Count + ' timeline events, ' + $pingT.Count + ' PINGs -> ' + $outDir)
    foreach ($r in $res.rows) {
        $fl = ''
        if ($r.Flags) { $fl = '  [' + $r.Flags + ']' }
        Write-Host ('  PING ' + $r.ping + '  RX_2A0=' + $r.RX_2A0 + '  DISP_2A0=' + $r.DISP_2A0 + '  TXQ_2A1=' + $r.TXQ_2A1 + '  A5=' + $r.A5 + '  -> ' + $r.Class + $fl)
    }
    Write-Host ('  orphan console events: ' + $res.orphans.Count)
    return 0
}
# --------------------------------------------------------------- live capture ---------------------------------------------------------------
function Invoke-Live {
    if (-not $OutDir) { $OutDir = Join-Path (Split-Path -Parent $PSCommandPath) ('diag-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
    if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
    $script:Ev.Clear(); $script:Pend.Clear()
    $rawPath = Join-Path $OutDir 'raw_com5.bin'
    $script:RawStream = New-Object System.IO.FileStream($rawPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    $script:Tw = New-Object System.IO.StreamWriter((Join-Path $OutDir 'timeline.csv'), $false)
    $script:Dlog = New-Object System.IO.StreamWriter((Join-Path $OutDir 'raw_dongle.txt'), $false)
    $script:Tw.NewLine = "`r`n"; $script:Dlog.NewLine = "`r`n"

    # ---- node console ----
    $sp = New-Object System.IO.Ports.SerialPort
    $sp.PortName = $ConsolePort; $sp.BaudRate = $ConsoleBaud
    $sp.Parity = 'None'; $sp.DataBits = 8; $sp.StopBits = 'One'; $sp.Handshake = 'None'
    $sp.ReadTimeout = 50
    try { $sp.Open(); Start-Sleep -Milliseconds 150; $sp.DiscardInBuffer() }
    catch { Write-Host ('console open failed (' + $ConsolePort + '): ' + $_.Exception.Message); $sp = $null }

    # ---- dongle SLCAN channel ----
    $sock = $null
    if ($Dongle -eq 'wifi') {
        try {
            $sock = New-Object System.Net.Sockets.TcpClient
            $sock.NoDelay = $true
            $ar = $sock.BeginConnect($DongleHost, $DonglePort, $null, $null)
            if (-not $ar.AsyncWaitHandle.WaitOne(2000)) { throw 'connect timeout' }
            $sock.EndConnect($ar)
            $script:ns = $sock.GetStream()
            Write-Host ('dongle: wifi ' + $DongleHost + ':' + $DonglePort)
        } catch {
            Write-Host ('dongle wifi connect failed: ' + $_.Exception.Message)
            $sock = $null; $script:ns = $null
        }
    } else {
        $dsp = New-Object System.IO.Ports.SerialPort
        $dsp.PortName = $DongleCom; $dsp.BaudRate = $DongleBaud
        $dsp.Parity = 'None'; $dsp.DataBits = 8; $dsp.StopBits = 'One'; $dsp.Handshake = 'None'
        $dsp.ReadTimeout = 50; $dsp.DtrEnable = $false; $dsp.RtsEnable = $false
        try { $dsp.Open(); Start-Sleep -Milliseconds 200; $dsp.DiscardInBuffer(); $script:dsp = $dsp; Write-Host ('dongle: usb ' + $DongleCom) }
        catch { Write-Host ('dongle COM open failed: ' + $_.Exception.Message); $script:dsp = $null }
    }

    if ($null -eq $sp -or ($null -eq $script:ns -and $null -eq $script:dsp)) {
        Write-Host 'preconditions failed - nothing was sent. Close the files and exit.'
        try { if ($sp) { $sp.Close() } } catch { }
        try { $sock.Close() } catch { }
        try { $script:Tw.Close() } catch { }
        try { $script:Dlog.Close() } catch { }
        try { $script:RawStream.Close() } catch { }
        return 2
    }

    # ---- open the SLCAN channel (same order as the 2026-12-15 bench scripts: V, C, S6, O, Y) ----
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Send-Dongle 'V'; Start-Sleep -Milliseconds 400; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'C'; Start-Sleep -Milliseconds 150; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'S6'; Start-Sleep -Milliseconds 150; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'O'; Start-Sleep -Milliseconds 250; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'Y'; Start-Sleep -Milliseconds 300; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))

    # ---- the capture + send loop (one thread: capture is continuous, PINGs fire on schedule) ----
    $total = $WarmupMs + ($Pings - 1) * $GapMs + $TailMs
    $pingT = @()
    $sent = 0
    Write-Host ('capture ' + $total + ' ms; ' + $Pings + ' PINGs, #1 at t=' + $WarmupMs + ' ms, every ' + $GapMs + ' ms')
    while ($sw.Elapsed.TotalMilliseconds -lt $total) {
        $t = [double]$sw.Elapsed.TotalMilliseconds
        if ($sent -lt $Pings -and $t -ge ($WarmupMs + $sent * $GapMs)) {
            Send-Dongle 't2A080100000000000000'
            $sent++
            $pingT += $t
            [void](Add-Ev $t 'PING_TX' ('ping ' + $sent + ' -> t2A080100000000000000'))
            Write-Host ('  t=' + ('{0:F0}' -f $t) + ' ms   PING #' + $sent + ' sent')
        }
        try {
            $n = $sp.BytesToRead
            if ($n -gt 0) {
                $buf = New-Object byte[] $n
                $r = $sp.Read($buf, 0, $n)
                if ($r -gt 0) {
                    $chunk = New-Object byte[] $r
                    [Array]::Copy($buf, 0, $chunk, 0, $r)
                    Feed-Bytes $chunk $t
                }
            }
        } catch { }
        [void](Read-Dongle $t)
        Start-Sleep -Milliseconds 1
    }
    # ---- drain the serial buffer once more, stamp the end of the capture ----
    try {
        $n = $sp.BytesToRead
        if ($n -gt 0) {
            $buf = New-Object byte[] $n
            $r = $sp.Read($buf, 0, $n)
            if ($r -gt 0) {
                $chunk = New-Object byte[] $r
                [Array]::Copy($buf, 0, $chunk, 0, $r)
                Feed-Bytes $chunk ([double]$sw.Elapsed.TotalMilliseconds)
            }
        }
    } catch { }
    [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    $endT = [double]$sw.Elapsed.TotalMilliseconds

    # ---- dongle end-of-run counters (Y, P, D), as the 2026-12-15 bench scripts did ----
    Send-Dongle 'Y'; Start-Sleep -Milliseconds 250; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'P'; Start-Sleep -Milliseconds 250; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'D'; Start-Sleep -Milliseconds 250; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))
    Send-Dongle 'C'; Start-Sleep -Milliseconds 150; [void](Read-Dongle ([double]$sw.Elapsed.TotalMilliseconds))

    try { $sp.Close() } catch { }
    try { $sock.Close() } catch { }
    try { if ($dsp) { $dsp.Close() } } catch { }
    try { $script:Tw.Close() } catch { }
    try { $script:Dlog.Close() } catch { }
    try { $script:RawStream.Close() } catch { }
    $script:Tw = $null; $script:Dlog = $null; $script:RawStream = $null

    # ---- correlate and report ----
    $res = Analyze $pingT $endT $PreMarginMs
    [void](Write-Results $res $OutDir '')

    $sha = (Get-FileHash -LiteralPath $rawPath -Algorithm SHA256).Hash
    $meta = @()
    $meta += ('diag_ping_capture.ps1 run ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $meta += ('console=' + $ConsolePort + ' @' + $ConsoleBaud + '  dongle=' + $Dongle + '  pings=' + $Pings +
              '  gapMs=' + $GapMs + '  warmupMs=' + $WarmupMs + '  tailMs=' + $TailMs + '  preMarginMs=' + $PreMarginMs)
    $meta += ('raw_com5.bin bytes=' + (Get-Item -LiteralPath $rawPath).Length + '  sha256=' + $sha)
    $meta += ('events=' + $script:Ev.Count + '  orphans=' + $res.orphans.Count)
    foreach ($r in $res.rows) { $meta += ('PING ' + $r.ping + ' t=' + $r.t_ms + ' ms -> ' + $r.Class + '   ' + $r.Flags) }
    [System.IO.File]::WriteAllLines((Join-Path $OutDir 'meta.txt'), $meta)

    Write-Host ('result dir: ' + $OutDir)
    foreach ($r in $res.rows) {
        $fl = ''
        if ($r.Flags) { $fl = '  [' + $r.Flags + ']' }
        Write-Host ('  PING ' + $r.ping + '  RX_2A0=' + $r.RX_2A0 + '  DISP_2A0=' + $r.DISP_2A0 + '  TXQ_2A1=' + $r.TXQ_2A1 + '  A5=' + $r.A5 + '  -> ' + $r.Class + $fl)
    }
    Write-Host ('  orphan console events: ' + $res.orphans.Count)
    return 0
}
# ------------------------------------------------------------------ dispatch ------------------------------------------------------------------
if ($SelfTest) {
    $rc = Invoke-SelfTest
    exit $rc
}
if ($ReplayTimeline) {
    $rc = Invoke-Replay -timelinePath $ReplayTimeline -outDir $OutDir -preMargin $PreMarginMs -tailMs $TailMs
    exit $rc
}
$rc = Invoke-Live
exit $rc






