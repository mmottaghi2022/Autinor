#
#  ican-tap.ps1 -- passive tap on an iCAN RS-232 line.
#
#  Why: the board has TWO polled serial ports (firmware 0x1F51A/0x1F546: UART1 0x4000D000,
#  UART2 0x4000E000, both 9600 8N1, both framed 0x02 .. 0x03 - see
#  docs\ican-serial-protocol.md §13). UART1 is the VisuPC/parameter link that is already
#  documented; if a physical tool with its own display is wired to the board, its traffic is
#  on the other pair, and nothing in this repo has ever looked at it.
#
#  This script only LISTENS. It never transmits a byte, so it cannot change a parameter,
#  disturb a tool that is already talking, or make the board answer a question it would not
#  otherwise have been asked. Every frame is decoded with the opcode table recovered from the
#  firmware ('0' ack, '1' status record, '2' read 2 B, '3' read 16 B, '4' packed date/time,
#  '5' identify, '8' write byte, 'B' history), and any frame that carries printable text is
#  flagged - that is the one thing that would prove the menu wording crosses the wire.
#
#      powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Port COM1 -Seconds 30
#      powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Port COM2 -OutName tap-uart2.log
#      powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -NetHost auto -Seconds 60
#      powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Replay tools\out\tap-uart2.log
#      powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Selftest      # no hardware
#
#  -NetHost listens on the dongle's WiFi bridge (TCP 8089, firmware\can_dongle) instead of a
#  COM port. That socket forwards the iCAN UART both ways, so it is only quiet while nobody
#  polls: it shows unsolicited traffic (if the board ever emits any) and, when another master
#  is driving the line, it is the bridge - not this tool - that decides who owns the UART.
#
#  A silent log is a result too: it means the port is idle (or the wiring/baud is wrong), and
#  the summary says so instead of leaving an empty file.
#
param(
    [string] $Port       = '',
    [string] $NetHost    = '',      # listen on the dongle's WiFi bridge (TCP 8089) instead of a COM port
    [int]    $NetPort    = 8089,
    [int]    $Baud       = 9600,
    [int]    $Seconds    = 30,
    [string] $OutName    = '',
    [int]    $FrameGapMs = 80,
    [switch] $Quiet,
    [switch] $Selftest,
    [string] $Replay     = ''
)

#
#  frame decoder: payload (the ASCII between STX and ETX) -> what the firmware would do
#
function ConvertFrom-IcanPayload([string]$p) {
    if ($null -eq $p) { return $null }
    $s = $p.Trim()
    if ($s.Length -eq 0) { return $null }

    $hex = '^[0-9A-Fa-f]+$'
    $plain = '^[\x20-\x7E]+$'

    # identify: '5' '0' or the banner itself
    if ($s -ceq '50') {
        return [pscustomobject]@{ Kind = 'identify-req'; Detail = 'identify request'; Text = $false }
    }
    if ($s -match '^ICAN-|^ECAN-|^BOOT') {
        return [pscustomobject]@{ Kind = 'identify-rep'; Detail = ('identity "' + $s + '"'); Text = $true }
    }

    # write one byte: '8' '0' AH AL DH CS   (checksum = (addr + data) & 0xFF)
    if ($s -match '^80([0-9A-Fa-f]{4})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})$') {
        $addr = [Convert]::ToInt32($Matches[1], 16)
        $data = [Convert]::ToInt32($Matches[2], 16)
        $ck   = [Convert]::ToInt32($Matches[3], 16)
        $ok   = (((($addr -band 0xFF) + ($data -band 0xFF)) -band 0xFF) -eq $ck)
        $verdict = $(if ($ok) { 'checksum ok' } else { 'CHECKSUM BAD -> board drops it silently' })
        return [pscustomobject]@{
            Kind   = 'write-byte'
            Detail = ('write 0x{0:X5} = 0x{1:X2} ({2})' -f $addr, $data, $verdict)
            Text   = $false
        }
    }

    # packed date/time record: '4' + six BCD pairs + 1 raw byte (0x14DD8)
    if ($s -match '^4[0-9A-Fa-f]{13,}' -and ($s.Length % 2) -eq 0) {
        return [pscustomobject]@{ Kind = 'write-record'; Detail = ('packed date/time/record (' + $s.Length + ' chars)'); Text = $false }
    }

    # reads: '3' + 5 hex (16 B), '2' + 5 hex (2 B)
    if ($s -match '^3([0-9A-Fa-f]{5})$') {
        $a = [Convert]::ToInt32($Matches[1], 16)
        return [pscustomobject]@{ Kind = 'read16-req'; Detail = ('read 16 B at 0x{0:X5}' -f $a); Text = $false; Addr = $a }
    }
    if ($s -match '^2([0-9A-Fa-f]{5})$') {
        $a = [Convert]::ToInt32($Matches[1], 16)
        return [pscustomobject]@{ Kind = 'read2-req'; Detail = ('read 2 B at 0x{0:X5}' -f $a); Text = $false; Addr = $a }
    }

    # history / fault log: 'B' + bitmask (+ optional block)
    if ($s -match '^B') {
        return [pscustomobject]@{ Kind = 'history'; Detail = ('history read, ' + ($s.Length - 1) + ' argument char(s)'); Text = $false }
    }

    # plain acknowledgement (a single '0'; longer all-zero payloads are real read replies)
    if ($s -ceq '0') {
        return [pscustomobject]@{ Kind = 'ack'; Detail = 'acknowledge'; Text = $false }
    }

    # a read reply is pure hex: 4 chars = 2 bytes, 32 chars = 16 bytes
    if ($s -match $hex) {
        if ($s.Length -eq 32) {
            return [pscustomobject]@{ Kind = 'read16-rep'; Detail = 'read reply, 16 bytes'; Text = $false; Hex = $s }
        }
        if ($s.Length -eq 4) {
            return [pscustomobject]@{ Kind = 'read2-rep'; Detail = 'read reply, 2 bytes'; Text = $false; Hex = $s }
        }
        if (($s.Length % 2) -ne 0) {
            return [pscustomobject]@{ Kind = 'hex'; Detail = ('hex payload, ' + $s.Length + ' char(s) - odd length, truncated frame?'); Text = $false; Hex = $s }
        }
        return [pscustomobject]@{ Kind = 'hex'; Detail = ('hex payload, ' + ($s.Length / 2) + ' byte(s)'); Text = $false; Hex = $s }
    }

    # anything else that is printable and carries letters/spaces is text on the wire
    $hasSpace = $s.Contains(' ')
    $hasLetter = ($s -match '[A-Za-z]')
    if (($s -match $plain) -and $hasLetter) {
        $detail = $(if ($hasSpace) { 'TEXT, ' + $s.Length + ' chars' } else { 'ascii token, ' + $s.Length + ' chars' })
        return [pscustomobject]@{ Kind = 'text'; Detail = $detail; Text = $true }
    }

    return [pscustomobject]@{ Kind = 'raw'; Detail = ('unclassified, ' + $s.Length + ' char(s)'); Text = $false }
}


#
#  line formatting + the STX/ETX assembler the firmware itself uses (0x148FC)
#
function Format-TapLine([string]$kind, [byte[]]$bytes, [string]$detail, [decimal]$ts) {
    $hex = ($bytes | ForEach-Object { $_.ToString('X2') }) -join ' '
    $asc = -join ($bytes | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
    $stamp = $ts.ToString('F6', [System.Globalization.CultureInfo]::InvariantCulture)
    $line = ('  ({0}) {1}  [{2}] {3}  |{4}|' -f $stamp, $kind.PadRight(5), $bytes.Length, $hex, $asc)
    if ($detail) { $line += ('  ; ' + $detail) }
    return $line
}

$script:inFrame  = $false
$script:frameBuf = New-Object System.Collections.Generic.List[byte]
$script:rawBuf   = New-Object System.Collections.Generic.List[byte]
$script:done     = New-Object System.Collections.Generic.List[object]

function Get-PayloadText([byte[]]$bytes) {
    # the printable characters of a byte run, as the firmware receives them
    $chars = @()
    foreach ($x in $bytes) { if ($x -ge 32 -and $x -lt 127) { $chars += [char]$x } }
    return (-join $chars)
}

function Complete-Frame {
    if ($script:frameBuf.Count -eq 0) { return }
    $arr = $script:frameBuf.ToArray()
    $script:frameBuf.Clear()
    # strip STX/ETX before decoding, so '300810' stays '300810'
    $inner = @($arr | Where-Object { $_ -ne 0x02 -and $_ -ne 0x03 })
    $payload = Get-PayloadText ([byte[]]$inner)
    $script:done.Add([pscustomobject]@{
        Framed  = $true
        Bytes   = $arr
        Payload = $payload
        Decode  = (ConvertFrom-IcanPayload $payload)
    })
}

function Complete-Raw {
    if ($script:rawBuf.Count -eq 0) { return }
    $arr = $script:rawBuf.ToArray()
    $script:rawBuf.Clear()
    $payload = Get-PayloadText $arr
    $script:done.Add([pscustomobject]@{
        Framed  = $false
        Bytes   = $arr
        Payload = $payload
        Decode  = (ConvertFrom-IcanPayload $payload)
    })
}

function Step-Byte([byte]$b) {
    if ($b -eq 0x02) {
        Complete-Frame
        Complete-Raw
        $script:inFrame = $true
        $script:frameBuf.Add($b)
        return
    }
    if ($script:inFrame) {
        $script:frameBuf.Add($b)
        if ($b -eq 0x03) { $script:inFrame = $false; Complete-Frame }
        return
    }
    $script:rawBuf.Add($b)
}

function Flush-Idle {
    # no byte for FrameGapMs: emit a half frame or a bare run so nothing is lost
    if ($script:frameBuf.Count -gt 0) { Complete-Frame; $script:inFrame = $false }
    Complete-Raw
}

#
#  self-test: decoder + assembler, no hardware
#
function Invoke-Selftest {
    $script:fails = 0
    function Check($got, $want, $what) {
        if ("$got" -ne "$want") {
            Write-Output ('FAIL {0}: got [{1}] want [{2}]' -f $what, $got, $want)
            $script:fails++
        }
    }

    Check (ConvertFrom-IcanPayload '50').Kind                 'identify-req' 'identify request'
    Check (ConvertFrom-IcanPayload 'ICAN-V4.29 191025').Kind  'identify-rep' 'identity banner'
    Check (ConvertFrom-IcanPayload '300810').Kind             'read16-req'   "'3' + address is a read"
    Check (ConvertFrom-IcanPayload '300810').Addr             '2064'         'read address 0x810'
    Check (ConvertFrom-IcanPayload '300000').Addr             '0'            'read address 0'
    Check (ConvertFrom-IcanPayload '200810').Kind             'read2-req'    "'2' is the 2-byte read"
    Check (ConvertFrom-IcanPayload '8000E15A3B').Kind         'write-byte'   "'8' is the byte write"
    Check ((ConvertFrom-IcanPayload '8000E15A3B').Detail)     'write 0x000E1 = 0x5A (checksum ok)' 'write decodes addr/data/checksum'
    Check ((ConvertFrom-IcanPayload '8000E15A00').Detail -like '*CHECKSUM BAD*') 'True' 'bad checksum is reported'
    Check (ConvertFrom-IcanPayload '0').Kind                  'ack'          'ack'
    Check (ConvertFrom-IcanPayload 'B01').Kind                'history'      'history read'
    Check (ConvertFrom-IcanPayload ('00' * 16)).Kind          'read16-rep'   '32 hex chars = 16-byte reply'
    Check (ConvertFrom-IcanPayload 'C025000000001C000000000000000000').Kind 'read16-rep' 'a real read reply'
    Check (ConvertFrom-IcanPayload 'Door open parking time').Text 'True'      'text frame is flagged'
    Check (ConvertFrom-IcanPayload '300810').Text             'False'        'a read request is not text'

    # assembler: STX .. ETX, then two bytes outside any frame
    $script:done.Clear(); $script:frameBuf.Clear(); $script:rawBuf.Clear(); $script:inFrame = $false
    foreach ($x in @(0x02, 0x33, 0x30, 0x30, 0x38, 0x31, 0x30, 0x03)) { Step-Byte ([byte]$x) }
    Check $script:done.Count          '1'          'one frame assembled'
    Check $script:done[0].Framed      'True'       'frame flagged as framed'
    Check $script:done[0].Payload     '300810'     'STX/ETX stripped from the payload'
    Check $script:done[0].Decode.Kind 'read16-req' 'assembled frame decodes'

    $script:done.Clear()
    foreach ($x in @(0x32, 0x30)) { Step-Byte ([byte]$x) }
    Flush-Idle
    Check $script:done.Count      '1'     'unframed run is emitted on idle'
    Check $script:done[0].Framed  'False' 'unframed run flagged'

    $line = Format-TapLine 'frame' ([byte[]]@(0x02, 0x35, 0x30, 0x03)) 'identify request' '1700000000.123456'
    Check $line '  (1700000000.123456) frame  [4] 02 35 30 03  |.50.|  ; identify request' 'log line format'

    if ($script:fails -gt 0) { Write-Output ('FAILURES: ' + $script:fails); exit 1 }
    Write-Output 'ican-tap: all self-tests passed'
}

#
#  replay: decode a log written by this script (validates a capture offline)
#
function Invoke-Replay([string]$file) {
    if (-not (Test-Path -LiteralPath $file)) { Write-Output ('ERROR: no such file ' + $file); exit 1 }
    $rx = [regex]'^\s*\(\s*([0-9.]+)\s*\)\s+(\w+)\s+\[\s*(\d+)\]\s+((?:[0-9A-Fa-f]{2}\s*)+)'
    $rows = New-Object System.Collections.Generic.List[object]
    $skipped = 0
    foreach ($l in [System.IO.File]::ReadAllLines($file)) {
        if (-not $l.Trim() -or $l.TrimStart().StartsWith('#')) { continue }
        $m = $rx.Match($l)
        if (-not $m.Success) { $skipped++; continue }
        $bytes = @()
        foreach ($t in ($m.Groups[4].Value.Trim() -split '\s+')) { $bytes += [Convert]::ToByte($t, 16) }
        $inner = @($bytes | Where-Object { $_ -ne 0x02 -and $_ -ne 0x03 })
        $payload = Get-PayloadText ([byte[]]$inner)
        $ts = [decimal]0
        try { $ts = [decimal]::Parse($m.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
        $rows.Add([pscustomobject]@{
            Framed  = ($m.Groups[2].Value -eq 'frame')
            Bytes   = [byte[]]$bytes
            Payload = $payload
            Ts      = $ts
            Decode  = (ConvertFrom-IcanPayload $payload)
        })
    }
    foreach ($r in $rows) {
        $kind = $(if ($r.Framed) { 'frame' } else { 'raw' })
        Write-Output (Format-TapLine $kind $r.Bytes $r.Decode.Detail $r.Ts)
    }
    Write-Output ''
    Write-Output (Get-TapReport $rows 0)
    Write-Output ('replayed: {0} line(s), {1} skipped' -f $rows.Count, $skipped)
    if ($rows.Count -eq 0) { exit 1 }
    exit 0
}

#
#  summary: what crossed the port, and whether any of it was text
#
function Get-TapReport($rows, [int]$bytesSeen) {
    $kinds = @{}
    $addrs = @{}
    $textRows = New-Object System.Collections.Generic.List[object]
    $framed = 0
    foreach ($r in $rows) {
        if ($r.Framed) { $framed++ }
        $k = 'unknown'
        if ($r.Decode) { $k = $r.Decode.Kind }
        if ($kinds.ContainsKey($k)) { $kinds[$k]++ } else { $kinds[$k] = 1 }
        if ($r.Decode -and $r.Decode.PSObject.Properties['Addr']) {
            $a = ('0x{0:X5}' -f $r.Decode.Addr)
            if ($addrs.ContainsKey($a)) { $addrs[$a]++ } else { $addrs[$a] = 1 }
        }
        # the identity banner is text by nature and is already counted as identify-rep,
        # so it must not count as evidence that wording crosses the port
        if ($r.Decode -and $r.Decode.Text -and $r.Decode.Kind -ne 'identify-rep') { $textRows.Add($r) }
    }

    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('--- summary ---')
    if ($bytesSeen -gt 0) {
        $out.Add(('bytes {0}   frames {1}   other runs {2}' -f $bytesSeen, $framed, ($rows.Count - $framed)))
    }
    else {
        $out.Add(('frames {0}   other runs {1}' -f $framed, ($rows.Count - $framed)))
    }
    if ($kinds.Count) {
        $out.Add('per kind: ' + (($kinds.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Key + '=' + $_.Value }) -join ' '))
    }
    if ($addrs.Count) {
        $out.Add('read addresses: ' + (($addrs.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Key }) -join ' '))
        $beyond = @($addrs.Keys | Where-Object { [Convert]::ToInt32($_.Substring(2), 16) -gt 0x1FFF })
        if ($beyond.Count) {
            $out.Add('ABOVE 0x01FFF: ' + ($beyond -join ' ') + ' - the documented RAM window ends at 0x01FFF, so a request up there is a protocol variant, not a read the firmware implements')
        }
    }
    if ($textRows.Count) {
        $out.Add('TEXT ON THIS PORT: ' + $textRows.Count + ' frame(s) carry printable text - that is where wording/descriptions would have to come from. First 10:')
        foreach ($t in ($textRows | Select-Object -First 10)) { $out.Add('    ' + $t.Payload) }
    }
    else {
        $out.Add('no text frames: nothing on this port carries wording (values only, or silence)')
    }
    if ($rows.Count -eq 0) {
        $out.Add('PORT SILENT: no byte arrived. Wrong port, wrong baud (the board is 9600 8N1), the tool only talks when polled, or the tap sits on the pair the PC already drives.')
    }
    return ($out -join [Environment]::NewLine)
}


#
#  main
#
if ($Selftest) { Invoke-Selftest; exit 0 }
if ($Replay)   { Invoke-Replay $Replay }

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }

$ports = [System.IO.Ports.SerialPort]::GetPortNames()

# -NetHost auto: the dongle is found on this PC's own subnets (tools\can\dongle-ip.ps1); no address
# is stored in any script.
if ($NetHost -eq 'auto') {
    $NetHost = & (Join-Path $PSScriptRoot 'can\dongle-ip.ps1') -Port $NetPort
    if (-not $NetHost) { Write-Output 'ERROR: no iCAN dongle answered on this network'; exit 1 }
    Write-Output ('dongle at ' + $NetHost + ':' + $NetPort)
}

if (-not $Port -and -not $NetHost) {
    Write-Output ('ports: ' + ($ports -join ', '))
    Write-Output 'usage: ican-tap.ps1 -Port COM1 [-Baud 9600] [-Seconds 30] [-OutName ican-tap.log] [-FrameGapMs 80] [-Quiet]'
    Write-Output '       ican-tap.ps1 -NetHost auto [-NetPort 8089]          dongle WiFi bridge, found automatically'
    Write-Output '       ican-tap.ps1 -Replay tools\out\ican-tap.log'
    Write-Output '       ican-tap.ps1 -Selftest'
    exit 2
}
if ($Port -and ($ports -notcontains $Port)) {
    Write-Output ('ERROR: port ' + $Port + ' not present. Available: ' + ($ports -join ', '))
    exit 1
}
if (-not $OutName) { $OutName = $(if ($NetHost) { 'ican-tap-net.log' } else { 'ican-tap.log' }) }
$logPath = Join-Path $dir $OutName

$sp = $null
$tcp = $null
$stream = $null
if ($NetHost) {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.NoDelay = $true
    try { $tcp.Connect($NetHost, $NetPort) }
    catch {
        Write-Output ('ERROR: cannot reach ' + $NetHost + ':' + $NetPort + ' - ' + $_.Exception.Message)
        exit 1
    }
    $stream = $tcp.GetStream()
    $stream.ReadTimeout = 60
} else {
    $sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 50
    $sp.WriteTimeout = 1000
    # DTR/RTS stay deasserted: on a CDC adapter they are reset / boot-strap lines
    $sp.DtrEnable = $false
    $sp.RtsEnable = $false
}

$rows = New-Object System.Collections.Generic.List[object]
$bytesSeen = 0
$buf = New-Object byte[] 256
$idle = [Diagnostics.Stopwatch]::StartNew()

try {
    if ($stream) {
        if (-not $Quiet) { Write-Output ('listening on ' + $NetHost + ':' + $NetPort + ' - passive, nothing is transmitted') }
    } else {
        $sp.Open()
        if (-not $Quiet) { Write-Output ('listening on ' + $Port + ' at ' + $Baud + ' 8N1 - passive, nothing is transmitted') }
    }
    $source = $(if ($NetHost) { $NetHost + ':' + $NetPort } else { $Port })
    $baudText = $(if ($NetHost) { 'tcp' } else { [string]$Baud })
    $stamp = (Get-Date).ToUniversalTime().ToString('s')
    [System.IO.File]::WriteAllText($logPath, ('# ican-tap port={0} baud={1} start={2}Z frameGap={3}ms passive=1' -f $source, $baudText, $stamp, $FrameGapMs) + "`r`n")

    $stopAt = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $stopAt) {
        $n = 0
        if ($stream) {
            try {
                if ($tcp.Available -gt 0) {
                    $n = [Math]::Min($tcp.Available, $buf.Length)
                    $got = 0
                    while ($got -lt $n) {
                        $r = $stream.Read($buf, $got, $n - $got)
                        if ($r -le 0) { break }
                        $got += $r
                    }
                    $n = $got
                }
            } catch { $n = 0 }
        } else {
            try { $n = $sp.Read($buf, 0, $buf.Length) } catch { }
        }
        if ($n -gt 0) {
            $bytesSeen += $n
            for ($i = 0; $i -lt $n; $i++) { Step-Byte $buf[$i] }
            $idle.Restart()
        }
        elseif ($idle.Elapsed.TotalMilliseconds -gt $FrameGapMs) {
            Flush-Idle
            $idle.Restart()
        }

        while ($script:done.Count -gt 0) {
            $r = $script:done[0]
            $script:done.RemoveAt(0)
            $rows.Add($r)
            $kind = $(if ($r.Framed) { 'frame' } else { 'raw' })
            $detail = ''
            if ($r.Decode) { $detail = $r.Decode.Detail }
            $epoch = [decimal]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0)
            $line = Format-TapLine $kind $r.Bytes $detail $epoch
            [System.IO.File]::AppendAllText($logPath, $line + "`r`n")
            if (-not $Quiet) { Write-Output $line }
        }
        Start-Sleep -Milliseconds 10
    }
}
catch {
    Write-Output ('ERROR: ' + $_.Exception.Message)
    exit 1
}
finally {
    try { if ($sp -and $sp.IsOpen) { $sp.Close() } } catch { }
    try { if ($sp) { $sp.Dispose() } } catch { }
    try { if ($stream) { $stream.Dispose() } } catch { }
    try { if ($tcp) { $tcp.Close() } } catch { }
}

$report = Get-TapReport $rows $bytesSeen
[System.IO.File]::AppendAllText($logPath, "`r`n" + ($report -replace "`r?`n", "`r`n") + "`r`n")
Write-Output ''
Write-Output $report
Write-Output ''
Write-Output ('log: ' + $logPath)
if ($rows.Count -eq 0) { exit 1 }
exit 0

