#
#  lcd-upload-uart.ps1 -- push a Lcd_node_gui pack to the LCD node over its PROGRAM header.
#
#      powershell -File tools\lcd-upload-uart.ps1 -File lcd-node-pack.bin -Port COM5
#      ... -File pack.bin -Port COM5 -DryRun            (validate the pack, touch no port)
#      ... -File pack.bin -Port COM5 -OutFile r.json    (JSON summary, used by POST /panel/lcd)
#
#  The protocol is docs\lcd-node-protocol.md §2/§7: the same 8-byte 0x2A0 frames that go over CAN,
#  carried as `0xA5 <frame>` at 2 Mbaud 8N1. Replies are `0xA5 <8 bytes of 0x2A1>`.
#  Nothing here invents a second format, so the node needs one parser and one upload state machine.
#
param(
    [Parameter(Mandatory = $true)][string]$File,
    [string]$Port = 'COM5',
    [int]$Baud = 921600,
    [int]$AckMs = 120,
    [switch]$DryRun,
    [switch]$NoBoot,          # do not start the application first (see below)
    [string]$OutFile = ''
)

$ErrorActionPreference = 'Stop'
$log = New-Object 'System.Collections.Generic.List[string]'
# The same lines also go to a fixed file so the page can poll them and show live progress while the POST
# that started this sender is still blocked on it.
$liveLog = 'D:\Projects\Autinor\tools\out\lcd-upload.txt'
Set-Content -LiteralPath $liveLog -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function L([string]$s) {
    $log.Add($s)
    Write-Output $s
    try { Add-Content -LiteralPath $liveLog -Value $s } catch { }
}

# ---- pack ------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $File)) { L ('no such pack: ' + $File); exit 2 }
$bin = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $File))
$magic = [Text.Encoding]::ASCII.GetString($bin, 0, 4)
if ($bin.Length -lt 6 -or ($magic -ne 'PK01' -and $magic -ne 'PK02')) {
    L ('not a node pack (magic "' + $magic + '", expected PK01 or PK02)'); exit 2
}
# PK01 stores each object length as u16, PK02 as u32; everything else is identical. The frame sender below
# does not care which it got - objects above 64 KB go out with OP_BEGIN2 (BEGIN2 + CRC-32 in END).
$lenBytes = if ($magic -eq 'PK02') { 4 } else { 2 }
$objs = @()
$p = 5
for ($i = 0; $i -lt $bin[4]; $i++) {
    if ($p + 1 + $lenBytes -gt $bin.Length) { L 'truncated pack header'; exit 2 }
    # NB: cast to int BEFORE shifting. PowerShell performs -shl inside the byte, so
    # ('0x06' -shl 8) is 0 and every length above 255 B silently became its low byte.
    $len = [int]$bin[$p + 1]
    if ($lenBytes -eq 4) {
        $len = $len -bor ([int]$bin[$p + 2] -shl 8) -bor ([int]$bin[$p + 3] -shl 16) -bor ([int]$bin[$p + 4] -shl 24)
    } else {
        $len = $len -bor ([int]$bin[$p + 2] -shl 8)
    }
    $start = $p + 1 + $lenBytes
    if ($len -lt 0 -or $start + $len -gt $bin.Length) { L ('object ' + $bin[$p] + ' runs past the end of the pack'); exit 2 }
    $d = New-Object byte[] $len
    [Array]::Copy($bin, $start, $d, 0, $len)
    $objs += [pscustomobject]@{ id = [int]$bin[$p]; data = $d; tag = [Text.Encoding]::ASCII.GetString($d, 0, [Math]::Min(4, $len)) }
    $p = $start + $len
}
L ('pack {0}: {1} B, {2} object(s)' -f (Split-Path -Leaf $File), $bin.Length, $objs.Count)
foreach ($o in $objs) { L ('   obj {0}  {1,6} B  {2}' -f $o.id, $o.data.Length, $o.tag) }

# The node only parses MAP1 (firmware/app/store.c: memcmp(buf,"MAP1",4)); an object with the old LBL1 magic
# is stored happily and then ignored, which shows up as IDENT "map rows 0 - store INCOMPLETE" while the
# graphics look fine. Refuse it here instead of after a flash-and-upload cycle.
foreach ($o in $objs) {
    if ($o.id -eq 3 -and $o.tag -ne 'MAP1') {
        L ('REFUSING this pack: its map object has magic "' + $o.tag + '", the node needs "MAP1".')
        L '  rebuild the pack in the designer (mapObject writes MAP1) and send that one.'
        exit 2
    }
}
if ($p -ne $bin.Length) { L ('   warning: ' + ($bin.Length - $p) + ' trailing byte(s)') }

# the pack's own settings object says which layout to activate
# SET1 = 'S','E','T','1' (4) then orientation, protocol, beep, floor (4) then active layout, rows
$activeLayout = 0
$s = $objs | Where-Object { $_.tag -eq 'SET1' } | Select-Object -First 1
if ($s -and $s.data.Length -ge 9) { $activeLayout = [int]$s.data[8] }

# ---- CRC-32 (the designer's polynomial, byte for byte) ---------------------
$poly = [uint32]3988292384          # 0xEDB88320 in decimal: the hex literal is Int32 -1 in PS
$tab = New-Object 'uint32[]' 256
for ($n = 0; $n -lt 256; $n++) {
    $c = [uint32]$n
    for ($k = 0; $k -lt 8; $k++) {
        if ($c -band 1) { $c = [uint32]($poly -bxor ($c -shr 1)) } else { $c = [uint32]($c -shr 1) }
    }
    $tab[$n] = $c
}
function Get-Crc32([byte[]]$d) {
    $crc = [uint32]::MaxValue
    foreach ($b in $d) { $crc = [uint32]($tab[($crc -bxor $b) -band 0xFF] -bxor ($crc -shr 8)) }
    return [uint32]($crc -bxor [uint32]::MaxValue)
}

# ---- the 8-byte frames of §2 ----------------------------------------------
function Frame([int]$op, [byte[]]$d) {
    $f = New-Object byte[] 8
    $f[0] = [byte]$op
    if ($d) { for ($k = 0; $k -lt 7 -and $k -lt $d.Length; $k++) { $f[1 + $k] = $d[$k] } }
    return $f
}
function Frame-Begin([int]$id, [byte[]]$d) {
    $c = Get-Crc32 $d
    # The frame is 8 bytes: opcode + 7 payload. kind + u16 length + CRC-32 already fills those 7, so an
    # object above 64 KB needs OP_BEGIN2 (0x08): kind + a 32-bit length here, and the CRC-32 in the END
    # frame instead (f[5] = 1 marks it present). The firmware pair for this is proto.c OP_BEGIN2/OP_END.
    if ($d.Length -gt 0xFFFF) {
        return Frame 0x08 ([byte[]]@($id, ($d.Length -band 255), (($d.Length -shr 8) -band 255),
                                     (($d.Length -shr 16) -band 255), (($d.Length -shr 24) -band 255), 0, 0))
    }
    return Frame 0x02 ([byte[]]@($id, ($d.Length -band 255), (($d.Length -shr 8) -band 255),
                                     ($c -band 255), (($c -shr 8) -band 255), (($c -shr 16) -band 255), (($c -shr 24) -band 255)))
}

$frames = 0
foreach ($o in $objs) { $frames += 2 + [math]::Ceiling($o.data.Length / 6) }
$frames += 2                                    # PING + APPLY
$wireMs = [math]::Round($frames * 9 * 10 / $Baud * 1000, 1)
L ('{0} frame(s), {1} B on the wire -> {2} ms at {3} baud' -f $frames, ($frames * 9), $wireMs, $Baud)

# ---- serial ----------------------------------------------------------------
$sp = $null
$rx = New-Object 'System.Collections.Generic.List[byte]'

function Send-Frame([byte[]]$f) {
    $o = New-Object byte[] 9
    $o[0] = 0xA5
    [Array]::Copy($f, 0, $o, 1, 8)
    $sp.Write($o, 0, 9)
}
# Pull whatever the node has said so far into $rx, then return the next complete 0xA5 frame.
function Receive-Ack([int]$ms) {
    $end = (Get-Date).AddMilliseconds($ms)
    do {
        if ($sp -and $sp.BytesToRead -gt 0) {
            $buf = New-Object byte[] $sp.BytesToRead
            $n = $sp.Read($buf, 0, $buf.Length)
            for ($i = 0; $i -lt $n; $i++) { $rx.Add($buf[$i]) }
        }
        for ($i = 0; $i + 8 -lt $rx.Count; $i++) {
            if ($rx[$i] -eq 0xA5) {
                # 0xA5 + 8 bytes: [status, detail, p0..p5]. The payload matters for IDENT (status 2), where
                # p0..p5 = model, version, font slots, object mask, map rows, mode.
                $r = [pscustomobject]@{ status = $rx[$i + 1]; detail = $rx[$i + 2];
                                        p = @($rx[($i + 3)..($i + 8)]) }
                $rx.RemoveRange(0, $i + 9)
                return $r
            }
        }
        if ($rx.Count -gt 4096) { $rx.Clear() }        # a flood of junk: resynchronise
        Start-Sleep -Milliseconds 1
    } while ((Get-Date) -lt $end)
    return $null
}
# Throw away anything still queued. An ack left over from the previous object's END would otherwise be
# read as this object's BEGIN ack, which is how the sequence counter used to fall out of step with the
# node and every following object ended in "NAK 3 - sequence mismatch".
function Drain([int]$quietMs = 50) {
    $rx.Clear()
    $end = (Get-Date).AddMilliseconds($quietMs)
    do {
        if ($sp -and $sp.BytesToRead -gt 0) {
            $n = $sp.BytesToRead
            $buf = New-Object byte[] $n
            [void]$sp.Read($buf, 0, $n)
        }
        Start-Sleep -Milliseconds 5
    } while ((Get-Date) -lt $end)
}

$result = [ordered]@{ ok = $false; via = 'uart'; port = $Port; baud = $Baud;
                      pack = (Split-Path -Leaf $File); bytes = $bin.Length; sent = 0;
                      objects = @(); ms = 0; error = ''; log = @() }

if ($DryRun) {
    foreach ($o in $objs) { L ('   would BEGIN obj {0} {1} B crc 0x{2:X8}' -f $o.id, $o.data.Length, (Get-Crc32 $o.data)) }
    L ('   would APPLY layout ' + $activeLayout)
    L 'dry run: nothing sent'
    $result.ok = $true; $result.error = 'dry run'; $result.log = $log.ToArray()
    if ($OutFile) { $result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $OutFile -Encoding utf8 }
    exit 0
}

# ---- start the application ---------------------------------------------------
# Plugging the PROGRAM lead leaves BOOT0 HIGH (DTR is deasserted while nothing owns the port) and the
# plug-in pulses RESET, so the MCU sits in ST's ROM loader: it answers 0x79 at 115200 8E1 and knows
# nothing about 0xA5 frames. So start the application first, with the vendor's own arming sequence,
# unless -NoBoot. It costs ~15 s of boot and the PING window below already tolerates that.
if (-not $NoBoot) {
    $bootTool = Join-Path $PSScriptRoot 'ftdi-boot.ps1'
    if (Test-Path -LiteralPath $bootTool) {
        L '--- starting the application (ftdi-boot -Mode app) ---'
        & powershell -NoProfile -ExecutionPolicy Bypass -File $bootTool -Mode app *>&1 |
            ForEach-Object { L ('  boot: ' + [string]$_) }
    } else {
        L ('no boot tool at ' + $bootTool + ' - assuming the application already runs')
    }
}

try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 200
    $sp.WriteTimeout = 2000
    $sp.DtrEnable = $true           # BOOT0 on this lead: DTR asserted = pin LOW = application. Opening with
                                    # $false leaves BOOT0 HIGH, and the RTS toggle on open then resets the MCU
                                    # straight into the ROM loader - which reads as "no answer to PING" and
                                    # wasted an upload cycle (lcd-ping.ps1 documents the same trap).
    $sp.RtsEnable = $false          # RTS is RESET, released high: no reset on open
    $sp.Open()
} catch {
    L ('cannot open ' + $Port + ': ' + $_.Exception.Message)
    $result.error = ('cannot open ' + $Port + ': ' + $_.Exception.Message); $result.log = $log.ToArray()
    if ($OutFile) { $result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $OutFile -Encoding utf8 }
    exit 3
}
L ('port ' + $Port + ' open at ' + $Baud + ' 8N1')

$sw = [Diagnostics.Stopwatch]::StartNew()
$failed = 0

# PING -> IDENT, and the honest answer when the node is still on the vendor picture firmware.
# Retried for up to 20 s: PROTO_Init() runs AFTER the boot beacon (the blue LED blinks the achieved clock and
# then holds 3 s), so a node that was just reset does not answer for ~14 s. The single 700 ms probe this used
# to do reported "not listening" for a node that was still booting, and then streamed 2 375 frames at a parser
# that was not up yet - which surfaced as "NAK 3 at frame N" and as objects that never committed.
$ident = $null
$pingDeadline = (Get-Date).AddSeconds(20)
while (-not $ident -and (Get-Date) -lt $pingDeadline) {
    Send-Frame (Frame 0x01 ([byte[]]@(0, 0, 0, 0, 0, 0, 0)))
    $ident = Receive-Ack 1000
    if (-not $ident) { Start-Sleep -Milliseconds 500 }
}
if ($ident) {
    if ($ident.status -eq 2) { L ('node: status 2 detail ' + $ident.detail + ' (IDENT)') }
    else { L ('node answers but not with IDENT: status ' + $ident.status + ' detail ' + $ident.detail + ' (NAK 1 = store still empty, which is normal right after a flash)') }
}
else { L 'no answer to PING for 20 s - the node is not listening (vendor picture firmware, still booting, or not flashed)' }

foreach ($o in $objs) {
    $crc = Get-Crc32 $o.data
    $state = 'not sent'
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        # V2.13: the BEGIN frame used to be sent once and its answer thrown away (`[void](Receive-Ack 400)`).
        # If it is lost - the node is still finishing the previous object's page program, or the row of
        # frames after it lands in a full ring - every DATA frame answers "NAK 7 transfer not open" and the
        # object dies before a single useful byte lands. Confirm the BEGIN, resend it if it was not acked.
        $okBegin = $false
        for ($bi = 1; $bi -le 6 -and -not $okBegin; $bi++) {
            Drain 60                                                    # no stale ack may be mistaken for ours
            Send-Frame (Frame-Begin $o.id $o.data)
            $ba = Receive-Ack 900
            if ($ba -and $ba.status -eq 0) { $okBegin = $true }
            else {
                L ('  BEGIN not acked (try ' + $bi + ') for object ' + $o.id + ' (' + $o.data.Length + ' B)')
                Start-Sleep -Milliseconds 150
            }
        }
        if (-not $okBegin) { $state = 'BEGIN lost'; continue }

        $seq = 0; $sent = 0; $aborted = $false
        # V2.12: proto.c defers STORE_Begin() to the FIRST DATA frame, and on a big object that call erases up
        # to 21 NAND blocks (~40 ms). The data that arrives during those milliseconds overruns the RX ring,
        # the node drops frames and answers "NAK 3" - that is exactly "NAK 3 at frame 1184 of object 1" on
        # the 166 425 B font. Sending the first frame alone and pausing lets the erase finish while nothing
        # is on the wire.
        $c0 = New-Object byte[] 7
        $c0[0] = 0
        for ($k = 0; $k -lt 6 -and $k -lt $o.data.Length; $k++) { $c0[1 + $k] = $o.data[$k] }
        $b0 = New-Object 'System.Collections.Generic.List[byte]'
        $b0.Add([byte]0xA5)
        $b0.AddRange([byte[]](Frame 0x03 $c0))
        $sp.Write($b0.ToArray(), 0, $b0.Count)
        Start-Sleep -Milliseconds 180
        $seq = 1; $sent = 1

        # V2.31: LAY THE WHOLE OBJECT'S WIRE BYTES OUT ONCE, then write them in 576 B blocks.
        #
        # What this replaces cost more than the wire did. The old loop built a `byte[7]` chunk, called
        # Frame() and added to a List for every 6 bytes of payload - 109 010 times for the 654 KB pack,
        # ~0.4 ms per iteration, i.e. ~44 s of the 121 s that upload took. The layout is fixed (A5, 03, seq,
        # six payload bytes), so it is written into one array here: 109 010 iterations of array stores
        # instead of 109 010 PowerShell object allocations.
        $frames = [int][math]::Ceiling($o.data.Length / 6)
        $wire   = New-Object byte[] (($frames - 1) * 9)      # frame 0 has already gone out
        $wi = 0; $src = 6; $sq = 1
        while ($src -lt $o.data.Length) {
            $wire[$wi]     = 0xA5
            $wire[$wi + 1] = 0x03
            $wire[$wi + 2] = [byte]($sq -band 255)
            $n = [Math]::Min(6, $o.data.Length - $src)
            [Array]::Copy($o.data, $src, $wire, $wi + 3, $n)
            $wi += 9; $src += 6; $sq = (($sq + 1) -band 255)
        }

        # 64 frames = 576 B per block, matching proto.c's ack every 64 data frames. WAITING FOR THAT ACK IS
        # THE FLOW CONTROL: if the node is programming a NAND page the ack is late and the host waits, so the
        # 1 024 B RX ring cannot be overrun - which is why the old 3 ms sleep per 288 B block is gone (it cost
        # ~3 s per 300 KB and only papered over a handshake that already paces the transfer).
        $block = 576
        for ($i = 0; $i -lt $wi; $i += $block) {
            $len = [Math]::Min($block, $wi - $i)
            $sp.Write($wire, $i, $len)
            $sent += [int][math]::Floor($len / 9)
            if ($len -eq $block) {
                $a = Receive-Ack $AckMs
                if ($a -and $a.status -eq 1) {
                    L ('  NAK ' + $a.detail + ' at frame ' + $sent + ' of object ' + $o.id + ' (attempt ' + $attempt + ')')
                    $aborted = $true; $state = 'NAK ' + $a.detail; break
                }
            }
        }
        if ($aborted) { continue }

        Drain 30
        # Big objects declared no CRC in BEGIN2, so it goes here: CRC-32 in f[1..4], f[5] = 1 = "present".
        $endF = if ($o.data.Length -gt 0xFFFF) {
            [byte[]]@(($crc -band 255), (($crc -shr 8) -band 255), (($crc -shr 16) -band 255), (($crc -shr 24) -band 255), 1, 0, 0)
        } else { [byte[]]@(0, 0, 0, 0, 0, 0, 0) }
        Send-Frame (Frame 0x04 $endF)
        # 25 s, not 3: proto.c commits the object, then reloads the three fonts and all four layouts and
        # sets g_scene.dirty BEFORE it acks OP_END, so the commit that makes the pack drawable also
        # triggers a full repaint on the bit-banged 8080 bus (and, with a picture, a NAND stream). 9 s was
        # still short on the bench: the ack then arrived while the NEXT object was being streamed, which
        # the node reported as "NAK 3 sequence mismatch" on an object that had never been the problem.
        $done = Receive-Ack 25000
        $state = if (-not $done) { 'no reply' } elseif ($done.status -eq 0) { 'ACK (committed)' } else { 'NAK ' + $done.detail }
        if ($done -and $done.status -eq 0) { break }
        # a late ack must not be read as the next object's BEGIN ack
        if (-not $done) { Drain 800 }
    }
    L ('  obj ' + $o.id + ': ' + $o.data.Length + ' B sent, END -> ' + $state)
    if ($state -ne 'ACK (committed)') { $failed++ }
    $result.objects += [pscustomobject]@{ id = $o.id; bytes = $o.data.Length; crc = ('0x{0:X8}' -f $crc); state = $state }
}

if ($failed -eq 0 -and $ident) {
    Send-Frame (Frame 0x05 ([byte[]]@(1, $activeLayout, 0, 0, 0, 0, 0)))     # APPLY 1 <layout>
    [void](Receive-Ack 500)
    L ('  APPLY layout ' + $activeLayout)
}
elseif ($failed -eq 0) { L '  nothing acknowledged: APPLY skipped, the node would show the old design' }
else { L ('  ' + $failed + ' object(s) failed: APPLY skipped') }

$sw.Stop()

# ---- what does the node say about the pack it just took? -----------------------------------------
# The per-object states are not proof. proto.c commits, reloads fonts/layouts, marks the scene dirty and only
# then acks; a "no reply" can therefore mean "stored and painting". IDENT is the one answer that separates
# "stored" from "usable": ident[3] bit2 = the map exists, ident[4] = how many rows it parsed.
$finalRows = -1
$finalIdent = $null
for ($k = 0; $k -lt 3 -and -not $finalIdent; $k++) {
    Drain 40
    Send-Frame (Frame 0x01 ([byte[]]@(0, 0, 0, 0, 0, 0, 0)))
    $r = Receive-Ack 1500
    if ($r -and $r.status -eq 2) { $finalIdent = $r } else { Start-Sleep -Milliseconds 500 }
}
if ($finalIdent) {
    $fmask = [int]$finalIdent.p[3]
    $finalRows = [int]$finalIdent.p[4]
    L ('  IDENT now: version=' + [math]::Floor([int]$finalIdent.p[1] / 16) + '.' + ([int]$finalIdent.p[1] % 16) +
       ' fonts=' + [int]$finalIdent.p[2] + ' objects=0x' + $fmask.ToString('X2') +
       ' map=' + $finalRows + ' rows mode=' + [int]$finalIdent.p[5])
    # V2.29: bits 3..6 of the object mask are the BGD1 slots the node can actually paint. This is the
    # protocol-level answer to "is a background picture stored?" - no console line, no guessing.
    $pics = ($fmask -shr 3) -band 0x0F
    if ($pics) {
        $dl = (@(0..3) | Where-Object { $pics -band (1 -shl $_) }) -join ','
        L ('  IDENT pictures: 0x' + $pics.ToString('X1') + '  (designs ' + $dl + ' have a picture)')
    } else {
        L '  IDENT pictures: 0x0  -> NO design has a usable background picture'
    }
    if ($finalRows -lt 1) {
        L '  WARNING: the node reports 0 map rows - the map object did not survive, so the renderer falls'
        L '           back to "no content" and every floor box stays empty however good the layouts are'
    } elseif (($fmask -band 0x04) -eq 0) {
        L '  WARNING: map rows are there but the object mask has no map bit - the node read a different slot'
    }
} else {
    L '  IDENT now: no answer - the node is busy painting, or the commit wedged it (check the UART console)'
}

# ---- and does the node really hold the pictures? -------------------------------------------------------
# This is the check that was missing, and it is the difference between a bug report and a guess. The 24-bit
# background is the one object a pack may legitimately omit ("picture already on the node" in the designer),
# and until V2.26 the node answered a read of a damaged/reused slot with whatever bytes had replaced it. So
# "uploaded fine, black screen" had no visible cause anywhere: the uploader said OK, IDENT said OK, and the
# renderer quietly painted the design's flat colour because the object was not a BGD1 any more. Read the
# header back and print what is really there.
function Read-Object([int]$kind, [int]$idx, [int]$off, [int]$len) {
    $bytes = New-Object 'System.Collections.Generic.List[byte]'
    Drain 30
    Send-Frame (Frame 0x06 ([byte[]]@($kind, $idx,
        (($off -shr 16) -band 255), (($off -shr 8) -band 255), ($off -band 255),
        ($len -band 255), (($len -shr 8) -band 255))))
    $end = (Get-Date).AddMilliseconds(2000)
    while ((Get-Date) -lt $end -and $bytes.Count -lt $len) {
        $r = Receive-Ack 200
        if (-not $r) { continue }
        if ($r.status -eq 3) { foreach ($b in $r.p) { $bytes.Add([byte]$b) } }   # 6 payload bytes per frame
        elseif ($r.status -eq 0 -or $r.status -eq 1) { break }                   # ack, or NAK (no such object)
    }
    return $bytes.ToArray()
}

if ($ident) {
    L '--- BGD1 on the node now ---'
    $bgRows = @()
    $bgBad  = 0
    for ($i = 0; $i -lt 4; $i++) {
        $h   = Read-Object 6 $i 0 10
        $row = [pscustomobject]@{ design = $i; tag = ''; w = 0; h = 0; fmt = 0; ok = $false }
        if ($h.Count -lt 10) {
            L ('  bg[' + $i + ']  no object - this design paints its flat colour')
        } else {
            $row.tag = [Text.Encoding]::ASCII.GetString($h, 0, 4)
            $row.w   = [int]$h[5] -bor ([int]$h[6] -shl 8)
            $row.h   = [int]$h[7] -bor ([int]$h[8] -shl 8)
            $row.fmt = [int]$h[9]
            if ($row.tag -ne 'BGD1') {
                $bgBad++
                L ('  bg[' + $i + ']  NOT A PICTURE  magic "' + $row.tag + '" ' + $row.w + 'x' + $row.h +
                   ' fmt ' + $row.fmt + ' - this is why the background is black')
                L '           re-send the picture: untick "picture already on the node" in the designer'
            } elseif ($row.w -eq 0 -or $row.h -eq 0) {
                L ('  bg[' + $i + ']  BGD1 0x0 - the design has no picture (paints its colour)')
            } else {
                $row.ok = $true
                L ('  bg[' + $i + ']  OK  BGD1 ' + $row.w + 'x' + $row.h + ' fmt ' + $row.fmt)
            }
        }
        $bgRows += $row
    }
    # A picture this pack carried but the node cannot serve is a failed upload, not a warning.
    foreach ($o in $objs) {
        if ($o.id -ne 6 -or $o.tag -ne 'BGD1' -or $o.data.Length -lt 10) { continue }
        $dIdx = [int]$o.data[4]
        $dW   = [int]$o.data[5] -bor ([int]$o.data[6] -shl 8)
        if ($dW -eq 0) { continue }                                  # a "no picture" stub: nothing to verify
        $got  = $bgRows | Where-Object { $_.design -eq $dIdx } | Select-Object -First 1
        if (-not $got -or -not $got.ok) {
            $failed++
            L ('  FAILED: design ' + $dIdx + ' picture was in the pack but the node does not serve it')
        }
    }
    $result.bg = $bgRows
    if ($bgBad -and $failed -eq 0) {
        L ('  WARNING: ' + $bgBad + ' slot(s) hold something that is not a picture - rerun with the picture ticked')
    }
}

$sp.Close()
$result.ms = [int]$sw.ElapsedMilliseconds
$result.ok = ($failed -eq 0 -and $ident -ne $null -and $finalRows -ne 0)
$result.sent = $bin.Length
if (-not $result.ok -and -not $result.error) {
    $result.error = if ($finalRows -eq 0) { 'node reports 0 map rows after the upload' } elseif ($failed -gt 0) { "$failed object(s) rejected" } else { 'node did not answer (not flashed, or not on this port)' }
}
$result.log = $log.ToArray()
# V2.31: report the throughput, not just the time - "121112 ms" hides whether that was the wire or the
# handshake talking. 61 KB/s is the ceiling at 921 600 (9-byte frames carry 6 payload bytes).
L ('done in ' + $result.ms + ' ms = ' + [math]::Round($bin.Length / [math]::Max(1, $result.ms), 1) + ' KB/s - ' +
   $(if ($result.ok) { 'OK' } else { $result.error }))
if ($OutFile) { $result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $OutFile -Encoding utf8 }
if ($result.ok) { exit 0 } else { exit 1 }

