#
#  can-upload-com.ps1 -- push a pack to the node over CAN at 500 kbit/s, driving the dongle on its USB
#  SLCAN port (COM4). No GUI, no WiFi, no node console lead.
#
#  Mirrors tools/lcd-upload.js frame for frame (that tool is TCP only):
#    PING  0x2A0 [01 00..]        -> 0x2A1 status 2 = IDENT
#    BEGIN 0x2A0 [02 id lenLo lenHi crc0..crc3]                (>64 KB: 0x08, CRC deferred to END)
#    DATA  0x2A0 [03 seq d0..d5]  6 payload bytes per frame
#    END   0x2A0 [04 00..]  (or [04 crc0..crc3 01 00 00] for >64 KB)
#    APPLY 0x2A0 [05 01 00..]      activate the uploaded layout
#  Replies arrive on 0x2A1: status 0 = ACK, 1 = NAK with a detail byte.
#
param(
    [string] $Com   = 'COM4',
    [int]    $Baud  = 115200,
    [string] $Pack  = '',
    [int]    $Kbps  = 500,
    [int]    $Obj   = -1,          # -1 = every object in the pack
    [int]    $Burst = 12,
    [int]    $GapMs = 4,
    # V3.x session (proto.c:863-1071). TARGET names the node by the low 32 bits of its factory UID, then
    # the node demands all 96 bits before it opens. Without this every BEGIN is NAK 10 = NAK_NO_SESSION.
    [string] $Uid   = '92B947543138350141323433',   # this node, read from its boot banner
    [int]    $Sid   = 1,
    [int]    $Gen   = 0            # 0 = probe for a generation newer than the one the node stored
)
$ErrorActionPreference = 'Stop'

# ---- CRC-32 (reflected, 0xEDB88320) -- same polynomial as the node and as tools/lcd-upload.js ----
$script:CrcTable = New-Object 'uint32[]' 256
for ($i = 0; $i -lt 256; $i++) {
    [uint32]$c = [uint32]$i
    for ($k = 0; $k -lt 8; $k++) {
        if ($c -band 1) { $c = [uint32]([uint32]3988292384 -bxor ($c -shr 1)) } else { $c = [uint32]($c -shr 1) }
    }
    $script:CrcTable[$i] = $c
}
function Get-Crc32([byte[]]$data) {
    [uint32]$c = [uint32]::MaxValue
    foreach ($byte in $data) { $c = [uint32]($script:CrcTable[($c -bxor $byte) -band 0xFF] -bxor ($c -shr 8)) }
    return [uint32]($c -bxor [uint32]::MaxValue)
}
if ($env:CRC_SELFTEST) {
    $t = (Get-Crc32 ([System.Text.Encoding]::ASCII.GetBytes('123456789')))
    Write-Host ('crc32("123456789") = ' + ('{0:X8}' -f $t) + '   expected CBF43926 -> ' + $(if ($t -eq [uint32]3421780262) { 'OK' } else { 'MISMATCH' }))
    exit 0
}

$SL = @{ 10 = 'S0'; 20 = 'S1'; 50 = 'S2'; 100 = 'S3'; 125 = 'S4'; 250 = 'S5'; 500 = 'S6'; 800 = 'S7'; 1000 = 'S8' }
if (-not $SL.ContainsKey($Kbps)) { Write-Host ("unsupported rate " + $Kbps); exit 2 }
$rateCmd = $SL[$Kbps]

if (-not $Pack) { Write-Host 'need -Pack <file.bin>'; exit 2 }
if (-not (Test-Path -LiteralPath $Pack)) { Write-Host ('no such pack: ' + $Pack); exit 2 }
$b = [System.IO.File]::ReadAllBytes($Pack)
$magic = [System.Text.Encoding]::ASCII.GetString($b, 0, 4)
if ($magic -ne 'PK01' -and $magic -ne 'PK02') { Write-Host ('not a pack (magic "' + $magic + '")'); exit 2 }

# ---- parse the pack ----
$objs = @()
$count = [int]$b[4]
$p = 5
for ($i = 0; $i -lt $count; $i++) {
    $id = [int]$b[$p]
    if ($magic -eq 'PK02') { $len = [BitConverter]::ToUInt32($b, $p + 1); $hdr = 5 } else { $len = [int][BitConverter]::ToUInt16($b, $p + 1); $hdr = 3 }
    $len = [int]$len
    $data = New-Object 'byte[]' $len
    [Array]::Copy($b, ($p + $hdr), $data, 0, $len)
    $objs += [pscustomobject]@{ id = $id; len = $len; data = $data; crc = (Get-Crc32 $data) }
    $p = $p + $hdr + $len
}
$total = ($objs | Measure-Object -Property len -Sum).Sum
Write-Host ('pack  ' + (Split-Path $Pack -Leaf) + '  ' + $magic + '  ' + $objs.Count + ' object(s), ' + $total + ' B')
$objs | ForEach-Object { Write-Host ('   obj ' + $_.id + ' : ' + $_.len + ' B  crc ' + ('{0:X8}' -f $_.crc)) }


# ---- open the dongle ----
try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 50; $sp.WriteTimeout = 2000
    $sp.DtrEnable = $false; $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Write-Host ('cannot open ' + $Com + ': ' + $_.Exception.Message)
    Write-Host '  a running GUI server holds this port - stop it (node ps-run.js stopgui)'
    exit 2
}

$script:rx = ''
function Flush-In { try { $script:rx += [string]$sp.ReadExisting() } catch { } }
function Pump([int]$ms) {
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) { Flush-In; Start-Sleep -Milliseconds 5 }
}
function Write-Raw([string]$s) { $sp.Write($s) }

function Take-Acks {
    $out = @()
    while ($true) {
        # 't' <id 3 hex> <dlc 1 hex> <data>. The DLC digit must be skipped, otherwise the first data
        # nibble is glued onto the status byte (reply 02 was being read as 0x80).
        $m = [regex]::Match($script:rx, 't2A1[0-9A-Fa-f]([0-9A-Fa-f]{16})')
        if (-not $m.Success) { break }
        $hex = $m.Groups[1].Value
        $st = [Convert]::ToInt32($hex.Substring(0, 2), 16)
        $dt = [Convert]::ToInt32($hex.Substring(2, 2), 16)
        $out += [pscustomobject]@{ status = $st; detail = $dt }
        $script:rx = $script:rx.Substring($m.Index + $m.Length)
    }
    return $out
}
function Wait-Ack([int]$ms) {
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) {
        Flush-In
        $a = Take-Acks
        if ($a.Count) { return $a[0] }
        Start-Sleep -Milliseconds 10
    }
    return $null
}
function Clear-Acks { Flush-In; [void](Take-Acks) }

function Send-Obj([int]$id, [byte[]]$data) {
    [uint32]$crc = Get-Crc32 $data
    $big = ($data.Length -gt 0xFFFF)
    if ($big) {
        $beg = [byte[]]@(0x08, $id, ($data.Length -band 255), (($data.Length -shr 8) -band 255),
                         (($data.Length -shr 16) -band 255), (($data.Length -shr 24) -band 255), 0, 0)
    } else {
        $beg = [byte[]]@(0x02, $id, ($data.Length -band 255), (($data.Length -shr 8) -band 255),
                         ($crc -band 255), (($crc -shr 8) -band 255), (($crc -shr 16) -band 255), (($crc -shr 24) -band 255))
    }

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if ($attempt -gt 1) { Write-Host ('   obj ' + $id + ': attempt ' + $attempt + '/3'); Pump 250 }
        Clear-Acks
        $begun = $false
        for ($a = 1; $a -le 6 -and -not $begun; $a++) {
            Write-Raw ('t2A0' + '8' + (([BitConverter]::ToString($beg)) -replace '-', '') + "`r")
            $r = Wait-Ack 1200
            if ($r -and $r.status -eq 0) { $begun = $true }
            elseif ($r -and $r.status -eq 1) { Write-Host ('   obj ' + $id + ': BEGIN NAK ' + $r.detail + ' (try ' + $a + '/6)') }
            elseif ($a -lt 6) { Write-Host ('   obj ' + $id + ': BEGIN not acked (try ' + $a + '/6)') }
        }
        if (-not $begun) { Write-Host ('   obj ' + $id + ': BEGIN refused (attempt ' + $attempt + '/3)'); continue }

        $t0 = Get-Date
        [int]$seq = 0; $sent = 0; $naks = 0; $aborted = $false; $batch = ''
        for ($off = 0; $off -lt $data.Length; $off += 6) {
            $chunk = New-Object 'byte[]' 8
            $chunk[0] = 0x03; $chunk[1] = [byte]$seq
            for ($k = 0; $k -lt 6 -and ($off + $k) -lt $data.Length; $k++) { $chunk[2 + $k] = $data[$off + $k] }
            $batch += 't2A0' + '8' + (([BitConverter]::ToString($chunk)) -replace '-', '') + "`r"
            $seq = ($seq + 1) -band 255; $sent++
            if (($sent % $Burst) -eq 0) {
                if ($batch) { Write-Raw $batch; $batch = '' }
                Start-Sleep -Milliseconds $GapMs
                Flush-In
                foreach ($ak in (Take-Acks)) {
                    if ($ak.status -eq 1) {
                        $naks++
                        Write-Host ('   NAK ' + $ak.detail + ' at frame ' + $sent + ' of obj ' + $id)
                        $aborted = $true
                    }
                }
                if ($aborted) { break }
            }
        }
        if ($batch) { Write-Raw $batch }
        if ($aborted) { continue }

        $dt = ((Get-Date) - $t0).TotalSeconds
        $kbs = ($sent * 6) / 1024 / [Math]::Max($dt, 0.001)
        Write-Host ('   obj ' + $id + ': ' + $data.Length + ' B in ' + ('{0:N1}' -f $dt) + ' s = ' + ('{0:N1}' -f $kbs) + ' KB/s (' + [Math]::Round($sent / [Math]::Max($dt, 0.001)) + ' frames/s, ' + $naks + ' NAK)')

        # END carries the session id in f[6] (proto.c:648-664): over CAN a zero id is REFUSED with
        # NAK 11, so this frame must name the session or the object never commits.
        $sidByte = [byte]($Sid -band 0x7F)
        if ($big) {
            $end = [byte[]]@(0x04, ($crc -band 255), (($crc -shr 8) -band 255), (($crc -shr 16) -band 255), (($crc -shr 24) -band 255), 1, $sidByte, 0)
        } else {
            $end = [byte[]]@(0x04, 0, 0, 0, 0, 0, $sidByte, 0)
        }
        Write-Raw ('t2A0' + '8' + (([BitConverter]::ToString($end)) -replace '-', '') + "`r")
        $done = Wait-Ack 2500
        if ($done -and $done.status -eq 0) { Write-Host ('   obj ' + $id + ': END -> ACK (committed)'); return $true }
        if ($done) { Write-Host ('   obj ' + $id + ': END -> NAK ' + $done.detail + ' - retrying') }
        else { Write-Host ('   obj ' + $id + ': END -> no reply - retrying') }
    }
    return $false
}

# ---------------------------------------------------------------- main
$committed = 0; $fails = 0; $ran = 0
try {
    Write-Host ''
    Write-Host ('=== ' + $Com + ' at ' + $Kbps + ' kbit/s (' + $rateCmd + '), driven directly, no GUI')
    Write-Raw ([string][char]27 + "b`r"); Pump 400            # leave bridge mode if it is stuck there
    Clear-Acks
    Write-Raw "V`r"; Pump 300
    $m = [regex]::Match($script:rx, 'V\d+')
    if ($m.Success) { Write-Host ('   dongle ' + $m.Value) } else { Write-Host '   dongle (no V answer)' }
    Write-Raw "C`r"; Pump 200
    Write-Raw ($rateCmd + "`r"); Pump 200
    Write-Raw "O`r"; Pump 300
    Write-Raw "P`r"; Pump 300
    $m = [regex]::Match($script:rx, 'P([0-9A-Fa-f]{21})')
    if ($m.Success) { Write-Host ('   bus open: ' + $m.Value) } else { Write-Host '   bus open: (no P answer)' }

    # ---- does the node answer at this rate? ----
    # Measured 2026-11-29 on COM4: the FIRST frame after 'C'+'S6'+'O' is acknowledged by the node but not
    # answered; a second C/O cycle makes it answer (and then sometimes twice). One shot = "silent bus",
    # which is what every tool so far reported. Retry, and re-open every other try.
    $ping = $null
    for ($k = 1; $k -le 8 -and -not $ping; $k++) {
        if ($k -ge 3 -and ($k % 2) -eq 1) { Write-Raw "C`r"; Pump 150; Write-Raw "O`r"; Pump 350 }
        Clear-Acks
        Write-Raw ('t2A0' + '8' + '0100000000000000' + "`r")
        $a = Wait-Ack 700
        if ($a -and $a.status -eq 2) { Write-Host ('   PING -> status 2 (IDENT) on try ' + $k); $ping = $a; break }
        if ($a) { Write-Host ('   PING try ' + $k + ' -> status ' + $a.status + ' detail ' + $a.detail) }
        else { Write-Host ('   PING try ' + $k + ' -> no answer') }
        Pump 120
    }
    if (-not $ping) {
        Write-Host ''
        Write-Host ('PING 0x2A0 at ' + $Kbps + ' kbit/s -> NO ANSWER')
        Write-Raw "P`r"; Pump 300
        $m = [regex]::Match($script:rx, 'P([0-9A-Fa-f]{21})')
        if ($m.Success) {
            $s = $m.Groups[1].Value
            Write-Host ('   P -> ' + $m.Value + '   state ' + $s.Substring(0, 1) + ', TEC ' + $s.Substring(1, 2) + ', REC ' + $s.Substring(3, 2))
        }
        Write-Raw "C`r"; Pump 150
        Write-Host 'aborted: no node answered, nothing was uploaded'
        exit 3
    }
    # ---- V3.x session: TARGET -> UID_LO/UID_HI -> SES_ACCEPT ---------------------------------------
    # proto.h:28-46 and proto.c:863-1071. TARGET's tag is UID_Word(0) (uid.c:47), little-endian. The node
    # answers SES_UID (1) on a tag hit and then wants all 12 bytes; SES_ACCEPT (0) follows once the
    # generation has been written to the settings page (PROTO_ServiceSession, hence the longer wait).
    # A generation must be NEWER than the stored one (gen.h), and the stored value is not readable, so a
    # few probes spaced wider than half the 16-bit window are enough to land inside it.
    $accepted = $false
    $halvesSent = $false
    if ($Uid -and $Uid.Length -eq 24) {
        $tagHex = $Uid.Substring(0, 8)
        $sidHex = ('{0:X2}' -f ($Sid -band 0x7F))
        $gens = if ($Gen -gt 0) { @($Gen) } else { @(1000, 21845, 32768, 43691, 54613, 1, 27307, 40961) }
        foreach ($g in $gens) {
            $g16 = $g -band 0xFFFF
            $genLo = '{0:X2}' -f ($g16 -band 0xFF)
            $genHi = '{0:X2}' -f (($g16 -shr 8) -band 0xFF)
            # The node loses every other answer on this lead (seen with PING too), so a silent TARGET is
            # retried with the SAME generation before it is read as "not my tag".
            $a = $null
            for ($try = 1; $try -le 3 -and -not $a; $try++) {
                Clear-Acks
                Write-Raw ('t2A08' + '0B' + $tagHex + $sidHex + $genLo + $genHi + "`r")
                $a = Wait-Ack 900
                if (-not $a -and $try -lt 3) { Pump 150 }
            }
            if (-not $a) { Write-Host ('   TARGET gen ' + $g + ' -> no answer (3 tries)'); continue }
            if ($a.status -ne 0x8B) { Write-Host ('   TARGET gen ' + $g + ' -> status ' + $a.status + ' detail ' + $a.detail); continue }

            if ($a.detail -eq 0) { Write-Host ('   TARGET gen ' + $g + ' -> SES_ACCEPT'); $accepted = $true }
            elseif ($a.detail -eq 1) {
                # The node answers SES_ACCEPT only AFTER the generation has been written to the settings page
                # (proto.c:1039-1046, PROTO_ServiceSession), and this lead loses roughly every other answer.
                # So a missing accept is verified instead of believed: a second TARGET with the SAME
                # generation returns SES_STALE_GEN exactly when that generation was persisted - which means
                # the session is open and BEGIN will be accepted.
                $open = $false
                for ($round = 1; $round -le 1 -and -not $open; $round++) {
                    Write-Host ('   TARGET gen ' + $g + ' -> SES_UID, sending the 96 bits (round ' + $round + ')')
                    Clear-Acks
                    Write-Raw ('t2A08' + '0C' + $Uid.Substring(0, 12) + $sidHex + "`r")
                    Pump 120
                    Write-Raw ('t2A08' + '0D' + $Uid.Substring(12, 12) + $sidHex + "`r")
                    $halvesSent = $true
                    $acc = Wait-Ack 1500
                    if ($acc -and $acc.status -eq 0x8B -and $acc.detail -eq 0) {
                        Write-Host ('   session OPEN (sid ' + $Sid + ', gen ' + $g + ')')
                        $open = $true
                    } elseif ($acc -and $acc.status -eq 0x8B) {
                        Write-Host ('   uid halves -> SES ' + $acc.detail + ' (2 = wrong UID, 4 = not the 500k bus, 6 = gen not persistable)')
                        if ($acc.detail -eq 2 -or $acc.detail -eq 4) { break }
                    } else {
                        # NEVER re-TARGET here: a TARGET resets s_ses (state -> SES_NONE, uidHave -> 0) and
                        # throws away the pending session the node is still trying to persist.
                        $tail = $script:rx
                        if ($tail.Length -gt 160) { $tail = $tail.Substring($tail.Length - 160) }
                        Write-Host ('   uid halves -> no answer in 8 s; raw tail: ' + (($tail -replace "`r", '\r') -replace "`n", '\n'))
                    }
                }
                $accepted = $open
                # Whatever happened, do NOT walk on to another generation: a later TARGET with a newer
                # generation resets s_ses (proto.c:956-963) and would throw away a session that is
                # already open. BEGIN is the test, and it must happen inside the 5 s window.
                if ($halvesSent) { break }
            }
            elseif ($a.detail -eq 3) { Write-Host ('   TARGET gen ' + $g + ' -> SES_STALE_GEN, trying another') }
            elseif ($a.detail -eq 4) { Write-Host '   SES_NET - sessions only exist at exactly 500 kbit/s'; break }
            elseif ($a.detail -eq 5) { Write-Host '   SES_BAD_ID - session id 0 is reserved'; break }
            else { Write-Host ('   SES detail ' + $a.detail) }
            if ($accepted) { break }
        }
    } else {
        Write-Host '   no UID given: BEGIN will be NAK 10 on this firmware'
    }
    $pendingOk = $false
    if (-not $accepted -and $halvesSent) {
        # The ACCEPT is sent only after PROTO_ServiceSession has written the generation to the settings page,
        # and this lead loses roughly every other answer - measured: generations 1000 and 21845 both became
        # SES_STALE_GEN afterwards, i.e. they WERE persisted. So the accept is not a gate: BEGIN is the real
        # test, and it answers NAK 10 if the session is genuinely not open.
        Write-Host '   no ACCEPT seen, but the 96 bits were sent - proceeding, BEGIN decides'
        $pendingOk = $true
    }
    if (-not $accepted -and -not $pendingOk) {
        Write-Host ''
        Write-Host 'session NOT opened - BEGIN would be NAK 10 (NAK_NO_SESSION), nothing was uploaded'
        Write-Raw "C`r"; Pump 150
        exit 5
    }

    Write-Host ''
    foreach ($o in $objs) {
        if ($Obj -ge 0 -and $o.id -ne $Obj) { continue }
        $ran++
        Write-Host (' -> object ' + $o.id + ' (' + $o.len + ' B)')
        if (Send-Obj $o.id $o.data) { $committed++ } else { $fails++ }
        Start-Sleep -Milliseconds 100
    }

    Write-Raw ('t2A0' + '8' + '0501000000000000' + "`r")        # APPLY the active layout
    Pump 300
    Write-Host ''
    Write-Host ('RESULT: ' + $committed + ' committed, ' + $fails + ' failed, ' + $ran + ' object(s) attempted')
    Write-Raw "C`r"; Pump 150
}
finally {
    try { $sp.Close() } catch { }
}
if ($fails) { exit 4 } else { exit 0 }

