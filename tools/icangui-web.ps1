#
#  icangui-web.ps1 -- the same board view as icangui.ps1, served to a browser.
#
#  WinForms cannot render inside a browser, so this is the browser front-end: the script owns
#  the serial ports itself (no Node/Python/plugins) and serves one page plus a few JSON
#  endpoints from a plain TcpListener on 127.0.0.1.
#
#      powershell -ExecutionPolicy Bypass -File tools\icangui-web.ps1
#      powershell -ExecutionPolicy Bypass -File tools\icangui-web.ps1 -Port COM1 -HttpPort 8088 -Open
#
#  URLs
#      http://localhost:8088/            the page
#      /api/status                       identity + what is connected
#      /api/params                       decoded parameter page   (~46 blocks, ~5 s)
#      /api/vars                         decoded variable page    (~40 blocks, ~4 s)
#      /api/live                         the few fields VisuPC polls
#      /api/can                          CAN frames collected from the dongle
#      /api/menu                         the LCD menu rebuilt by tools\fw-menu.ps1
#
#  Protocol and decoding are the ones proven in docs\ican-serial-protocol.md and
#  docs\ican-parameter-map.md; the field rules mirror tools\icangui.ps1.
#
param(
    [string] $Port     = '',          # board port, '' = auto-detect
    [int]    $Baud     = 9600,
    [string] $Dongle   = '',          # '' = find the ESP32 dongle's own COM port (-NoDongle skips it)
    [ValidateSet('serial', 'dongle', 'net')]
    [string] $BoardVia = 'serial',    # 'dongle' = dongle UART bridge, 'net' = dongle over WiFi (TCP)
    [int]    $HttpPort = 8088,
[int]    $PanelPort = 8087,         # lift schematic + button panels on its own port, same server
[switch] $NoPanel,                  # do not open the panel port at all
    [string] $DefsCsv  = '',
    [string] $Auth     = '',          # 'user:pass' -> HTTP Basic auth on every route (use with a tunnel)
    [switch] $ReadOnly,               # refuse /api/write - recommended when reachable from the internet
    [switch] $WebMode,                # the page is reached through a reverse proxy (tunnel/cPanel):
                                      # gzip big answers, keep the link warm, be patient with retries
    [switch] $Open,
    [switch] $OpenPanel,                # also open the lift panel page (:PanelPort/panel) on start
    [switch] $OpenLcd,                  # also open the LCD-node designer (/lcdui) on start
    [switch] $OpenFlash,                # also open the LCD-node flash page (/flash) on start
[switch] $OpenCanlab,               # also open the CAN lab page (/canlab) on start
    [switch] $NoDongle
)

$ErrorActionPreference = 'Stop'

# --- access gate -------------------------------------------------------------------
# The page is served on 127.0.0.1 by default, but once a tunnel publishes it the URL is
# public. -Auth adds HTTP Basic auth in front of every route; -ReadOnly removes the write
# path entirely (the iCAN serial protocol has no authentication of its own).
$script:AuthUser = ''
$script:AuthPass = ''
if ($Auth) {
    $ci = $Auth.IndexOf(':')
    if ($ci -lt 1) { throw "-Auth must be 'user:pass'" }
    $script:AuthUser = $Auth.Substring(0, $ci)
    $script:AuthPass = $Auth.Substring($ci + 1)
}
$script:ReadOnly = [bool]$ReadOnly
$script:LastHeaders = @{}
$script:LastBody = ''
$script:LastMethod = 'GET'
$script:GzipOk = $false    # the client (or the proxy in front of us) accepts gzip
$script:ViaWeb = $false    # this request came in through a reverse proxy, not from localhost
$script:Sess = @{}          # session token -> expiry (login page + cookie, no browser dialog)

$script:OutDir = Join-Path $PSScriptRoot 'out'
if (-not $DefsCsv) { $DefsCsv = Join-Path $script:OutDir 'ican-defs.csv' }

# --- every path below is derived from this file, never typed --------------------------------------
#  The tree moves between machines (drive letter, share name, folder); a literal D:\Projects\Autinor
#  pointed at the old machine, so the LCD-node tools, upload folder and logs vanished there.
$script:Repo    = Split-Path $PSScriptRoot -Parent            # ...\Autinor
$script:NodeDir = Join-Path $script:Repo 'landing_node_LCD'

# The dongle's USB port is not COM4 on every machine, and with only the WiFi link there is no port at
# all - find it instead of assuming. ESP32-S3 native USB-Serial/JTAG is VID_303A.
function Find-DonglePort {
    $ports = @(Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)
    foreach ($d in $ports) {
        if ($d.InstanceId -like 'USB\VID_303A*' -and $d.FriendlyName -match '\((COM\d+)\)') { return $matches[1] }
    }
    foreach ($d in $ports) {
        if ($d.FriendlyName -match 'ESP32|USB-Serial.*JTAG' -and $d.FriendlyName -match '\((COM\d+)\)') { return $matches[1] }
    }
    return ''
}
if (-not $Dongle -and -not $NoDongle) { $Dongle = Find-DonglePort }

$script:Defs      = @()
$script:Enums     = @{}
$script:Board     = $null
$script:BoardName = ''
$script:Identity  = ''
$script:DongleSp  = $null
$script:BoardVia  = $BoardVia      # 'serial' | 'dongle' (bridge) - a future 'net' transport plugs in here
$script:DongleBridge = $false      # true while the dongle is in UART bridge mode
$script:NetStream = $null          # WiFi transport: socket stream to the dongle's TCP server
$script:NetClient = $null
$script:NetIp     = ''
$script:NetPort   = 8089
$script:CanStream = $null          # SLCAN over WiFi (TCP 8090)
$script:CanClient = $null
$script:FlashProc = $null          # the child process of /flash (tools\lcd-flash-romloader.ps1)
$script:FlashLog  = ''             # its stdout, polled by /api/flash/log
# /canlab -- the LCD node's CAN bench (watch + ping). Kept apart from CanLines/CanIds so opening the
# CAN tab cannot steal the rows this page is showing.
$script:Lab       = New-Object 'System.Collections.Generic.List[object]'   # ring: t, id, dlc, data, kind
$script:LabSeen   = 0              # $script:CanTotal already copied into the ring
$script:LabCall   = 0              # DLC-1 frames seen = a landing call, or its release
$script:LabAnswer = 0              # 0x2A1 frames seen = the node answering
$script:LabIds    = @{}            # id -> who it is, how often, last/first payload, last seen
# Uploaded firmware images live outside the build tree, so a rebuild never deletes them:
#   <UploadDir>\<name>.hex  the file the user dropped in
#   <UploadDir>\<name>.bin  the same image flattened by tools\hex-to-bin.ps1, which is what the
#                           flasher programs (it writes a raw .bin at 0x08000000)
# Only firmware is flashed from this page; parameter packs and layouts are uploaded on /lcdui.
$script:UploadDir = Join-Path $script:NodeDir 'firmware\uploads'
$script:HexTool   = Join-Path $script:NodeDir 'tools\hex-to-bin.ps1'
$script:CanLines  = New-Object 'System.Collections.Generic.List[string]'
$script:CanTrace    = New-Object 'System.Collections.Generic.List[object]'  # payload changes only
$script:CanTraceN   = 0
$script:CanTraceMax = 5000
$script:CanLastPay  = @{}
$script:CanTxOn     = $false        # sending frames is opt-in: /panel/arm?on=1 arms it
$script:CanTotal  = 0
$script:CanIds    = @{}
$script:BoardPort = $Port          # '' = CAN-only mode until someone asks for the serial link
$script:BoardErr  = ''
$script:ParamsCache = Join-Path $script:OutDir 'ican-params.cache.bin'
$script:VarsCache   = Join-Path $script:OutDir 'ican-vars.cache.bin'
$script:ParamsWhen  = ''
$script:VarsWhen    = ''
$script:VarsFromDisk = $false      # a snapshot buffer must be replaced by a live read
$script:MenuDoc   = $null          # tools\out\ican-menu.json (built by tools\fw-menu.ps1)
$script:MenuDocAt = ''
$script:DefByName = @{}
$script:FaultI18n = @{}            # code -> {FR,EN,FA}, from tools\i18n\ican-faults.csv
$script:UiLang    = 'FR'           # display language of the fault wording (FR | EN | FA)
$script:ManualDesc = @{}          # NAME(upper) -> short description, from out\ican-manual-desc.csv
$script:MenuI18n   = @{}          # 'kind|key' -> {FR,EN,FA}, from out\ican-menu-fr-en-fa.csv

# ---------------------------------------------------------------------------
# definitions + decoding
# ---------------------------------------------------------------------------

function Import-Definitions {
    if (-not (Test-Path -LiteralPath $DefsCsv)) { throw ("definitions not found: $DefsCsv") }
    $script:Defs = @(Import-Csv -LiteralPath $DefsCsv | ForEach-Object {
        [pscustomobject]@{
            Region   = $_.Region
            Addr     = [Convert]::ToInt32($_.AddrHex, 16)
            Bit      = [int]$_.BitIndex
            Bits     = [int]$_.Bits
            Type     = $_.Type
            Decimals = [int]$_.Decimals
            Unit     = $_.Unit
            Enum     = $_.EnumTable
            Name     = $_.Name
            BitNames = $_.BitNames
        }
    })
    foreach ($csv in @('ican-enums.csv', 'visupc-enums.csv')) {
        $p = Join-Path $script:OutDir $csv
        if (-not (Test-Path -LiteralPath $p)) { continue }
        foreach ($row in (Import-Csv -LiteralPath $p)) {
            if (-not $script:Enums.ContainsKey($row.Table)) { $script:Enums[$row.Table] = @{} }
            $code = 0
            if ([int]::TryParse($row.Code, [ref]$code)) {
                if (-not $script:Enums[$row.Table].ContainsKey($code)) { $script:Enums[$row.Table][$code] = $row.Text }
            }
        }
    }
    return $script:Defs.Count
}

function Get-EnumText([string]$table, [int]$value) {
    if (-not $table) { return '' }
    $name = $table.TrimStart('@')
    foreach ($k in $script:Enums.Keys) {
        if ($k -ieq $name -and $script:Enums[$k].ContainsKey($value)) { return $script:Enums[$k][$value] }
    }
    return ''
}

function Read-Field([byte[]]$buf, [int]$addr, [int]$bits) {
    if ($null -eq $buf -or $addr -lt 0 -or $addr -ge $buf.Length) { return $null }
    [uint64]$value = 0
    for ($i = 0; $i -lt 8; $i++) {
        $b = $addr + $i
        if ($b -ge $buf.Length) { break }
        $value = $value -bor ([uint64]$buf[$b] -shl (8 * $i))
    }
    if ($bits -gt 0 -and $bits -lt 64) { $value = $value -band ((([uint64]1) -shl $bits) - 1) }
    return [int64]$value
}

function Get-RawValue($def, [byte[]]$buf) {
    if ($null -eq $buf) { return $null }
    if ($def.Bit -ge 0) {
        $b = Read-Field $buf $def.Addr 8
        if ($null -eq $b) { return $null }
        return (([int64]$b -shr $def.Bit) -band 1)
    }
    return (Read-Field $buf $def.Addr $def.Bits)
}

function Import-ManualDesc {
    # short descriptions harvested from the vendor manual by tools\manual-desc.ps1
    # (MHS: out of service mode input. / FCH: Top limit switch (safety lane) input.)
    $p = Join-Path $script:OutDir 'ican-manual-desc.csv'
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        foreach ($r in (Import-Csv -LiteralPath $p -Encoding UTF8)) {
            if ($r.Name -and $r.Description) { $script:ManualDesc[$r.Name.ToUpperInvariant()] = $r.Description }
        }
    } catch { return 0 }
    return $script:ManualDesc.Count
}

function Import-MenuI18n {
    # whole-menu translation table: kinds section / label / option / ui, FR / EN / FA
    # (tools\menu-i18n.ps1 validates it, this only loads it)
    $p = Join-Path $script:OutDir 'ican-menu-fr-en-fa.csv'
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        foreach ($r in (Import-Csv -LiteralPath $p -Encoding UTF8)) {
            $script:MenuI18n[$r.Kind + '|' + $r.Key] = $r
        }
    } catch { return 0 }
    return $script:MenuI18n.Count
}

function T([string]$kind, [string]$key, [string]$fallback) {
    # translated text for the current wording language, or the fallback unchanged
    if ($script:UiLang -ne 'FA' -and $script:UiLang -ne 'EN') { return $fallback }
    $r = $script:MenuI18n[$kind + '|' + $key]
    if ($null -eq $r) { return $fallback }
    $v = ''
    if ($script:UiLang -eq 'FA') { $v = $r.FA } else { $v = $r.EN }
    if ($v) { return $v }
    return $fallback
}

function Get-ManualDesc([string]$label, [string]$name, [string]$flags) {
    # EXACT matches only. A token sweep looked attractive but produced nonsense: "V_MOGV"
    # matched the token "MO" and showed the electro-valve text, "O03_2" matched "ED".
    foreach ($k in @($label, $name)) {
        if (-not $k) { continue }
        $u = $k.ToUpperInvariant()
        if ($script:ManualDesc.ContainsKey($u)) { return $script:ManualDesc[$u] }
    }
    # segments of the firmware name (PORTES_OPTION_DSERVSEL -> DSERVSEL), 4 chars or more
    if ($name) {
        foreach ($tok in ($name -split '[^A-Za-z0-9]+')) {
            if ($tok.Length -lt 4) { continue }
            $u = $tok.ToUpperInvariant()
            if ($script:ManualDesc.ContainsKey($u)) { return $script:ManualDesc[$u] }
        }
    }
    # single bit name of a B(..) field, 3 chars or more
    if ($flags) {
        foreach ($tok in ($flags -split '[,\s]+')) {
            if ($tok.Length -lt 3) { continue }
            $u = $tok.ToUpperInvariant()
            if ($script:ManualDesc.ContainsKey($u)) { return $script:ManualDesc[$u] }
        }
    }
    return ''
}

function Get-FaultText([int]$code, [string]$lang) {
    # FR is the vendor table (visupc.vpc [@Defaut]); EN and FA are our translations in
    # tools\i18n\ican-faults.csv (checked by tools\faults-i18n.ps1). Farsi exists only here:
    # the board's own [@LANGUE] table has no Persian entry.
    if ($lang -and $lang -ne 'FR' -and $script:FaultI18n.ContainsKey($code)) {
        $row = $script:FaultI18n[$code]
        $t = ''
        if ($lang -eq 'EN') { $t = $row.EN }
        elseif ($lang -eq 'FA') { $t = $row.FA }
        if ($t) { return $t }
    }
    $t = ''
    if ($script:FaultI18n.ContainsKey($code)) { $t = $script:FaultI18n[$code].FR }
    if (-not $t) { $t = Get-EnumText 'DEFAUT' $code }
    if (-not $t) { $t = Get-EnumText 'Defaut' $code }
    return $t
}

function Import-FaultI18n {
    $p = Join-Path $PSScriptRoot 'i18n\ican-faults.csv'
    if (-not (Test-Path -LiteralPath $p)) {
        $p = Join-Path $script:OutDir 'ican-faults-fr-en-fa.csv'
        if (-not (Test-Path -LiteralPath $p)) { return 0 }
    }
    try {
        foreach ($r in (Import-Csv -LiteralPath $p -Encoding UTF8)) {
            $c = 0
            if ([int]::TryParse($r.Code, [ref]$c)) { $script:FaultI18n[$c] = $r }
        }
    } catch { return 0 }
    return $script:FaultI18n.Count
}

function Get-FaultWords($def, [byte[]]$buf, [string]$lang = '') {
    # DEFAUT (0x00800) and DEF1 (0x00822) are BITMAPS, not codes: each set bit *is* the
    # fault code (its weight). docs\ican-parameter-map.md §3: raw 0xC0 -> mask 7 bits ->
    # 0x40 -> bit 6 -> code 064. Looking the raw value up as a code returns nothing, which
    # is why the Live tab used to show "24" with no words.
    $raw = Get-RawValue $def $buf
    if ($null -eq $raw) { return @() }
    $bits = [int]$def.Bits
    if ($bits -le 0 -or $bits -gt 16 -or $def.Bit -ge 0) { return @() }
    $mask = [int64]$raw -band ((1 -shl $bits) - 1)
    $out = @()
    for ($i = 0; $i -lt $bits; $i++) {
        if ((($mask -shr $i) -band 1) -eq 0) { continue }
        $code = [int][math]::Pow(2, $i)
        $text = Get-FaultText $code $lang
        if (-not $text) { $text = '(no wording for code ' + $code + ')' }
        $out += ('{0:000} {1}' -f $code, $text)
    }
    return $out
}

function Format-Value($def, [byte[]]$buf) {
    $raw = Get-RawValue $def $buf
    if ($null -eq $raw) { return '' }
    if ($def.Type -eq 'B' -and $def.Bit -lt 0) {
        $names = @()
        if ($def.BitNames) { $names = $def.BitNames -split ',' }
        $set = @()
        for ($i = 0; $i -lt $names.Count; $i++) {
            if (([int64]$raw -shr $i) -band 1) {
                $n = $names[$i].Trim()
                $set += $(if ($n) { $n } else { 'bit' + $i })
            }
        }
        if ($set.Count) { return ($set -join '+') }
        return '0'
    }
    if ($def.Enum -and ($def.Enum.TrimStart('@') -ieq 'DEFAUT') -and $def.Bit -lt 0 -and $def.Bits -le 16) {
        $w = Get-FaultWords $def $buf
        if ($w.Count -gt 0) { return ($w -join ' | ') }
        if ($null -ne (Get-RawValue $def $buf)) { return 'no fault' }
    }
    if ($def.Enum) {
        $t = Get-EnumText $def.Enum ([int]$raw)
        if ($t) { return $t }
    }
    if ($def.Decimals -gt 0) {
        return (([double]$raw / [math]::Pow(10, $def.Decimals)).ToString('F' + $def.Decimals)).Trim()
    }
    return [string]$raw
}

function Format-Raw($def, [byte[]]$buf) {
    $raw = Get-RawValue $def $buf
    if ($null -eq $raw) { return '' }
    $nibbles = [math]::Ceiling([math]::Max(1, $def.Bits) / 4.0)
    return ('0x' + ([int64]$raw).ToString('X' + [int]$nibbles))
}

# ---------------------------------------------------------------------------
# serial link to the board (docs\ican-serial-protocol.md)
# ---------------------------------------------------------------------------

# Ask the LCD node what it holds: PING over the PROGRAM lead and decode the IDENT frame.
# DTR/RTS ARE driven here, but only to leave the MCU in a known state: BOOT0 low and RESET released, then a
# reset pulse - that is what starts the application. BOOT0 high would park it in the ROM loader, where the
# node looks deaf to application frames. The baud is a parameter because the node has been captured at both
# 115 200 (application text) and 2 Mbaud.
function Get-LcdIdentOnce([string]$name, [int]$baud, [string]$boot, [int]$timeoutMs = 1200, [switch]$NoPulse) {
    $sp = $null
    try {
        $sp = New-Object System.IO.Ports.SerialPort $name, $baud, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
        $sp.ReadTimeout = 120
        # A Write without a timeout blocks forever if the adapter stops accepting bytes, and that wedges the
        # whole verify request (the page then sits on "asking the node ..." with no answer at all).
        $sp.WriteTimeout = 500
        $sp.Open()
        # Which handshake line reaches BOOT0 and which reaches RESET depends on the lead (measured here:
        # BOOT0=DTR, RESET=RTS). BOOT0 must end LOW and RESET RELEASED, otherwise the MCU parks in the ST
        # ROM loader and looks deaf; the bootloader then times out its 300 ms window and starts the app.
        try {
            if (-not $NoPulse) {
                if ($boot -eq 'dtr') {
                    $sp.DtrEnable = $true                       # BOOT0 low
                    $sp.RtsEnable = $true
                    Start-Sleep -Milliseconds 60
                    $sp.RtsEnable = $false                      # RESET pulse released
                } else {
                    $sp.RtsEnable = $false                      # BOOT0 low
                    $sp.DtrEnable = $true
                    Start-Sleep -Milliseconds 60
                    $sp.DtrEnable = $false                      # RESET pulse released
                }
                # V2.23: 420 ms sampled the boot banner, not the protocol. The application needs its whole
                # start-up after a reset (clock, tick, panel init, self test, NAND mount: 3-5 s on this board)
                # before PROTO_Init() can answer a PING, so the verify used to report "the node is talking but
                # sent no IDENT frame" - and left the caller to retry with another reset, which is what kept
                # the panel flashing its self-test colours while the page said "no answer".
                Start-Sleep -Milliseconds 4500
            } else {
                # no reset: the node is already running, the baud is the only unknown left
                Start-Sleep -Milliseconds 150
            }
        } catch { }
        $sp.DiscardInBuffer()
        $ping = [byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
        $sp.Write($ping, 0, $ping.Length)
        $buf = New-Object 'System.Collections.Generic.List[byte]'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $nextPing = 0
        while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
            # Keep asking: the application re-initialises USART1 during start-up ("stage 2 ok: uart" landed
            # at t=1450 ms on the bench), so a single ping right after the reset is always thrown away.
            if ($sw.ElapsedMilliseconds -ge $nextPing) {
                $sp.Write($ping, 0, $ping.Length)
                $nextPing = $sw.ElapsedMilliseconds + 200
            }
            if ($sp.BytesToRead -gt 0) {
                $tmp = New-Object byte[] $sp.BytesToRead
                $n = $sp.Read($tmp, 0, $tmp.Length)
                for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
            }
            for ($i = 0; $i + 8 -lt $buf.Count; $i++) {
                if ($buf[$i] -eq 0xA5 -and $buf[$i + 1] -eq 0x02) {
                    return [pscustomobject]@{
                        ok      = $true
                        model   = [int]$buf[$i + 3]
                        version = ('{0}.{1}' -f (($buf[$i + 4] -shr 4) -band 0x0F), ($buf[$i + 4] -band 0x0F))
                        fonts   = [int]$buf[$i + 5]
                        objects = [int]$buf[$i + 6]
                        maps    = [int]$buf[$i + 7]
                        mode    = [int]$buf[$i + 8]
                    }
                }
            }
            Start-Sleep -Milliseconds 20
        }
        # Nothing framed, but the application may well be talking (its debug banner goes out on this same
        # lead). Report what came back so "heard the banner, no frames" is distinguishable from silence.
        $seen = ''
        foreach ($x in $buf) { $seen += $(if ($x -ge 32 -and $x -lt 127) { [char]$x } else { '.' }) }
        if ($seen.Length -gt 120) { $seen = $seen.Substring(0, 120) + '...' }
        return [pscustomobject]@{
            ok    = $false
            heard = $seen
            error = ('no IDENT at ' + $baud + ' (' + $boot + ') - ' + $(if ($seen) { 'heard: ' + $seen } else { 'silence' }))
        }
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
    } finally {
        if ($sp) { try { $sp.Close(); $sp.Dispose() } catch { } }
    }
}

function Get-LcdIdent([string]$name, [int]$timeoutMs = 1200) {
    # Two unknowns, both measured on the bench rather than assumed:
    #   * which handshake line is RESET and which is BOOT0 - this lead: RESET=DTR, BOOT0=RTS (a DTR pulse
    #     visibly resets the board); the vendor programmer's own adapter is wired the other way round, which
    #     is why both mappings are tried instead of one being hard-coded;
    #   * the baud, because the application re-initialises USART1 while it boots and has been captured at
    #     2 Mbaud ("[600] stage 1 ok: clock+tick") and at 115 200 ("[1450] stage 2 ok: uart", then
    #     "LCD node V2.1 alive / clock: 72000 kHz").
    # So walk all four combinations and take the first IDENT. A live node answers on the matching one; a
    # genuinely deaf node costs ~8 s and still reports why.
    $last = $null
    $heard = @()                                       # attempts that heard anything at all
    # Mapping first, measured on this bench: pulsing DTR resets the board, so RESET=DTR and BOOT0=RTS (held
    # low). Baud second: the application has been captured printing readable text at 115 200 ("[1450] stage 2
    # ok: uart", "LCD node V2.1 alive"), and at 2 Mbaud the same lead yields bytes with no readable text.
    #
    # ALL FOUR combinations are tried before anything is claimed. Returning at the first readable text (what
    # this used to do) reported "talking at 2000000 (dtr) but sent no IDENT frame" while the pair that works -
    # RESET=DTR at 115 200 - had not been tried in that state, so a healthy node looked broken.
    $combos = @(
        @{ boot = 'rts'; baud = 921600; name = 'BOOT0=RTS/RESET=DTR @921600' },
        @{ boot = 'dtr'; baud = 921600; name = 'BOOT0=DTR/RESET=RTS @921600' },
        @{ boot = 'rts'; baud = 115200; name = 'BOOT0=RTS/RESET=DTR @115200' },
        @{ boot = 'dtr'; baud = 115200; name = 'BOOT0=DTR/RESET=RTS @115200' }
    )
    $first = $true
    foreach ($c in $combos) {
        # V2.23: only the FIRST attempt pulses the reset - the node then runs for good, so the other three
        # combinations only need the right baud. Four resets in a row kept the board in its boot banner (and
        # made the panel flash its self-test colours) while the page reported "no answer".
        $r = if ($first) { Get-LcdIdentOnce $name $c.baud $c.boot 3000 }
             else        { Get-LcdIdentOnce $name $c.baud $c.boot 2000 -NoPulse }
        $first = $false
        if ($r -and $r.ok) { return $r }
        if ($r -and $r.heard) {
            $r | Add-Member -NotePropertyName combo -NotePropertyValue $c.name -Force
            $heard += $r
        }
        $last = $r
    }
    # Nothing identified: report the attempt that actually heard the node, and name every combo that was tried.
    $tried = ($combos | ForEach-Object { $_.name }) -join ', '
    if ($heard.Count -gt 0) {
        $spoken = @($heard | Where-Object { $_.heard -match '[A-Za-z]' })
        $p = if ($spoken.Count) { $spoken[0] } else { $heard[0] }
        $why = if ($spoken.Count) { 'is talking but sent no IDENT frame' } else { 'answered with bytes but no IDENT frame' }
        return [pscustomobject]@{
            ok    = $false
            heard = $p.heard
            error = ('the node ' + $why + ' (' + $p.combo + ') - heard: ' + $p.heard + ' - tried: ' + $tried)
        }
    }
    # Total silence on all four. That is ALSO what a node that has just been flashed looks like: PROTO_Init()
    # runs after the boot beacon, so the parser is not up until ~14 s after a reset, while each attempt above
    # only listens for 1.2 s. One longer pass on the mapping that works on this bench, so "ask the node"
    # pressed right after a flash does not report a healthy board as dead.
    $r = Get-LcdIdentOnce $name 921600 'rts' 12000
    if ($r -and $r.ok) { return $r }
    if ($r -and $r.heard) {
        $r | Add-Member -NotePropertyName combo -NotePropertyValue 'BOOT0=RTS/RESET=DTR @115200 (long wait)' -Force
        return $r
    }
    return $last
}

function Open-Board([string]$name) {
    Close-Board
    $sp = New-Object System.IO.Ports.SerialPort $name, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 150
    $sp.WriteTimeout = 1000
    $sp.Open()
    $script:Board = $sp
    $script:BoardName = $name
}

function Set-LcdMode([string]$name, [int]$mode) {
    # V2.37: the designer's design buttons - OP_APPLY with APPLY_MODE (1) selects one of the four designs and
    # the node repaints at once (proto.c: CFG_SetMode + CFG_Save + g_scene.dirty). NOTHING IS RESET: DTR/RTS
    # are set BEFORE the port opens, because on this lead DTR = BOOT0 and RTS = RESET and the default line
    # states pulse them - which reboots the node for ~15 s and throws the frame away (that is exactly how a
    # "dead" console was chased on this bench).
    $sp = $null
    try {
        $sp = New-Object System.IO.Ports.SerialPort $name, 921600, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
        $sp.ReadTimeout  = 120
        $sp.WriteTimeout = 500
        $sp.DtrEnable = $true                    # BOOT0 low -> run the application
        $sp.RtsEnable = $false                   # RESET released
        $sp.Open()
        Start-Sleep -Milliseconds 200
        $sp.DiscardInBuffer()
        $f = [byte[]]@(0xA5, 0x05, 0x01, ([byte]$mode), 0x00, 0x00, 0x00, 0x00, 0x00)
        $sp.Write($f, 0, $f.Length)

        $buf = New-Object 'System.Collections.Generic.List[byte]'
        $sw  = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 1500) {
            if ($sp.BytesToRead -gt 0) {
                $tmp = New-Object byte[] $sp.BytesToRead
                $n = $sp.Read($tmp, 0, $tmp.Length)
                for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
            }
            for ($i = 0; $i + 8 -lt $buf.Count; $i++) {
                if ($buf[$i] -eq 0xA5 -and $buf[$i + 1] -eq 0x00) {
                    return [pscustomobject]@{ ok = $true; mode = $mode; ack = $true }
                }
            }
            Start-Sleep -Milliseconds 20
        }
        return [pscustomobject]@{ ok = $false; mode = $mode
                                 error = ('no ACK from the node - is it running, and is the PROGRAM lead on ' + $name + '?') }
    } catch {
        return [pscustomobject]@{ ok = $false; mode = $mode; error = $_.Exception.Message }
    } finally {
        if ($sp) { try { $sp.Close(); $sp.Dispose() } catch { } }
    }
}

function Set-LcdModeCan([int]$mode) {
    # V2.38: the same APPLY_MODE, over the CAN bus. On CAN the protocol frame IS the 8-byte payload sent to
    # 0x2A0 - there is no 0xA5 wrapper there (tools/lcd-upload.js sends DATA and APPLY exactly like this):
    #     [op, cmd, arg, 0,0,0,0,0]   ->   05 01 <mode> 00 00 00 00 00
    # The node answers with its ack on 0x2A1 (status 0), so the caller is told "sent AND acknowledged" or why
    # not - the serial route had the same contract and the page shows one message either way.
    $n0  = $script:CanTraceN
    $hex = ('0501{0:X2}0000000000' -f ($mode -band 3))
    if (-not (Send-CanFrame 0x2A0 $hex)) {
        return [pscustomobject]@{ ok = $false; via = 'can'; mode = $mode
            error = 'no CAN link: the WiFi SLCAN dongle is not reachable (see the WiFi tab). The PROGRAM lead (serial) needs no dongle.' }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 900) {
        Drain-Can | Out-Null
        foreach ($r in $script:CanTrace) {
            if ($r.n -le $n0) { continue }
            if ($r.id -eq '2A1' -and $r.data.StartsWith('00')) {
                return [pscustomobject]@{ ok = $true; via = 'can'; mode = $mode; ack = $true }
            }
        }
        Start-Sleep -Milliseconds 40
    }
    return [pscustomobject]@{ ok = $false; via = 'can'; mode = $mode
        error = 'APPLY was sent on 0x2A0 but the node did not ack on 0x2A1 within 900 ms - is this node on the bus, and running the firmware with OP_APPLY?' }
}

function Close-Board {
    if ($script:NetStream) { try { $script:NetStream.Close() } catch { } ; $script:NetStream = $null }
    if ($script:NetClient) { try { $script:NetClient.Close() } catch { } ; $script:NetClient = $null }
    if ($script:CanStream) { try { $script:CanStream.Close() } catch { } ; $script:CanStream = $null }
    if ($script:CanClient) { try { $script:CanClient.Close() } catch { } ; $script:CanClient = $null }
    if ($script:BoardVia -eq 'net') { $script:Board = $null; $script:BoardName = ''; return }
    if ($script:BoardVia -eq 'dongle') {
        # ESC 'b' leaves the bridge; the dongle port itself stays open for SLCAN again
        if ($script:DongleSp) { try { $script:DongleSp.Write([string][char]27 + 'b') } catch { } }
        $script:Board = $null
        $script:BoardName = ''
        return
    }
    if ($script:Board) {
        try { $script:Board.Close() } catch { }
        try { $script:Board.Dispose() } catch { }
        $script:Board = $null
        $script:BoardName = ''
    }
}

function Send-Frame([string]$payload) {
    if (-not $script:Board) { return }
    $bytes = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes($payload) + @([byte]0x03)
    if ($script:NetStream) {
        # WiFi transport: the dongle's TCP server carries exactly the same bytes.
        # Drain anything the previous exchange left behind, otherwise the next reply is read
        # with a stale prefix and every block check fails.
        try {
            while ($script:NetClient -and $script:NetClient.Available -gt 0) { $null = $script:NetStream.ReadByte() }
        } catch { }
        $script:NetStream.Write($bytes, 0, $bytes.Length)
        $script:NetStream.Flush()
    } else {
        $script:Board.DiscardInBuffer()
        $script:Board.Write($bytes, 0, $bytes.Length)
    }
}

function Read-Frame([int]$timeoutMs = 500) {
    if (-not $script:Board) { return '' }
    # over WiFi the dongle polls its UART in 50 ms slices, so give the reply more room
    if ($script:NetStream -and $timeoutMs -lt 900) { $timeoutMs = 900 }
    $sb = New-Object System.Text.StringBuilder
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $timeoutMs) {
        try {
            $b = if ($script:NetStream) { $script:NetStream.ReadByte() } else { $script:Board.ReadByte() }
            if ($b -lt 0) { break }                  # socket closed
            if ($b -eq 3) { break }
            if ($b -ge 0 -and $b -ne 2) { [void]$sb.Append([char]$b) }
        } catch { if ($sb.Length -gt 0) { break } }
    }
    return $sb.ToString()
}

function Get-Identity {
    Send-Frame '50'
    return (Read-Frame 700).Trim()
}

function Read-Block([int]$addr, [int]$retries = 2) {
    for ($i = 1; $i -le $retries; $i++) {
        Send-Frame ('3' + $addr.ToString('X5'))
        $reply = (Read-Frame 500).Trim()
        if ($reply.Length -ge 32) {
            $bytes = New-Object byte[] 16
            for ($k = 0; $k -lt 16; $k++) { $bytes[$k] = [Convert]::ToByte($reply.Substring($k * 2, 2), 16) }
            return ,$bytes
        }
    }
    return $null
}

function Find-Board {
    foreach ($name in ([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object)) {
        # never probe the dongle port: it is already open in this process and carries the CAN
        # stream - opening it again would fail and could flush pending frames
        if (-not $name) { continue }
        if ($script:Dongle -and $name -eq $script:Dongle) { continue }
        $sp = $null
        try {
            $sp = New-Object System.IO.Ports.SerialPort $name, $Baud, 'None', 8, 'One'
            $sp.ReadTimeout = 120
            $sp.Open()
            $frame = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes('50') + @([byte]0x03)
            $sp.DiscardInBuffer()
            $sp.Write($frame, 0, $frame.Length)
            $sb = New-Object System.Text.StringBuilder
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.Elapsed.TotalMilliseconds -lt 700) {
                try {
                    $b = $sp.ReadByte()
                    if ($b -eq 3) { break }
                    if ($b -ge 0 -and $b -ne 2) { [void]$sb.Append([char]$b) }
                } catch { }
            }
            if ($sb.ToString() -match 'ICAN') { return $name }
        } catch { } finally {
            if ($sp) { try { $sp.Close(); $sp.Dispose() } catch { } }
        }
    }
    return ''
}

# ---------------------------------------------------------------------------
# page reads
# ---------------------------------------------------------------------------

function Get-NeededBlocks([string]$region) {
    # sparse read: only the 16-byte blocks that actually hold a defined field. The variable
    # area spans 320 blocks but has ~58 live variables, and an unmapped address costs a full
    # read timeout - reading all of them kept the page blocked for minutes.
    $set = @{}
    foreach ($def in $script:Defs) {
        if ($def.Region -ne $region) { continue }
        $first = [int]$def.Addr
        if ($def.Bit -ge 0) {
            # bit access reads the surrounding 8 bytes
            $last = $first + 7
        } else {
            $last = $first + [math]::Max(1, [math]::Ceiling([math]::Max(1, $def.Bits) / 8.0)) - 1
        }
        $set[$first -band 0xFFFFFFF0] = $true
        $set[[int]$last -band 0xFFFFFFF0] = $true
    }
    return @($set.Keys | Sort-Object)
}

function Read-Page([int]$base, [int]$len, [string]$region) {
    # definitions are absolute-addressed (0x00000 / 0x00800...), so the buffer is too:
    # it must be base+len bytes or the 0x800 page throws IndexOutOfRange
    $buf = New-Object byte[] ($base + $len)
    $addrs = @(Get-NeededBlocks $region)
    if ($addrs.Count -eq 0) {
        $addrs = @()
        for ($a = $base; $a -lt ($base + $len); $a += 16) { $addrs += $a }
    }
    $bad = 0
    foreach ($addr in $addrs) {
        $data = Read-Block $addr
        if ($null -ne $data) { [Array]::Copy($data, 0, $buf, $addr, 16) }
        else { $bad++ }
    }
    return [pscustomobject]@{ Buffer = $buf; Bad = $bad; Blocks = $addrs.Count }
}

function Get-DecodedRows([string]$region, [byte[]]$buf) {
    $rows = @()
    foreach ($def in $script:Defs) {
        if ($def.Region -ne $region) { continue }
        $note = ''
        if ($def.Enum) { $note = $def.Enum.TrimStart('@') }
        if ($def.Bit -ge 0) { $note = 'bit ' + $def.Bit }
        $rows += ,@(
            ('0x{0:X5}' -f $def.Addr),
            $def.Name,
            $def.Bits,
            (Format-Raw $def $buf),
            (Format-Value $def $buf),
            $def.Unit,
            $note)
    }
    return $rows
}

function Get-LiveRows {
    $b800 = Read-Block 0x00800
    $b810 = Read-Block 0x00810
    $b820 = Read-Block 0x00820        # DEF1 lives at 0x00822, just past the 0x810 block
    # definitions use absolute addresses (0x00800...), so the buffer is indexed the same way
    $buf = New-Object byte[] 0x0830
    if ($null -ne $b800) { [Array]::Copy($b800, 0, $buf, 0x800, 16) }
    if ($null -ne $b810) { [Array]::Copy($b810, 0, $buf, 0x810, 16) }
    if ($null -ne $b820) { [Array]::Copy($b820, 0, $buf, 0x820, 16) }

    $rows = @()
    foreach ($name in @('DEFAUT', 'POS', 'POSPV', 'SECU', 'MOUVE1', 'MOUVE', 'VITESSE', 'ECRANS', 'CPUMAX', 'CPUFREQ')) {
        foreach ($def in $script:Defs) {
            if ($def.Name -ne $name) { continue }
            $rows += ,@($name, (Format-Value $def $buf), (Format-Raw $def $buf), $def.Unit)
            break
        }
    }
    # fault words: DEFAUT and DEF1 are bitmaps, so a row per active code (docs §3)
    foreach ($fname in @('DEFAUT', 'DEF1')) {
        foreach ($def in $script:Defs) {
            if ($def.Name -ne $fname) { continue }
            $words = Get-FaultWords $def $buf
            $label = 'fault ' + $fname + ' ' + ('0x{0:X5}' -f $def.Addr)
            if ($null -eq (Get-RawValue $def $buf)) { break }
            if ($words.Count -eq 0) {
                $rows += ,@($label, 'no fault', (Format-Raw $def $buf), '')
            }
            else {
                foreach ($w in $words) { $rows += ,@($label, $w, (Format-Raw $def $buf), '') }
            }
            break
        }
    }
    return $rows
}

# ---------------------------------------------------------------------------
# dongle (CAN side)
# ---------------------------------------------------------------------------

function Open-Dongle([string]$name) {
    if (-not $name) { return }
    if ($script:DongleSp) { return }     # already open: reopening would drop the bridge
    try {
        $sp = New-Object System.IO.Ports.SerialPort $name, 115200, 'None', 8, 'One'
        $sp.ReadTimeout = 100
        $sp.DtrEnable = $false      # ESP32-S3: DTR/RTS are the reset straps
        $sp.RtsEnable = $false
        $sp.Open()
        foreach ($c in @('C', 'S3', 'O')) { $sp.Write($c + "`r"); Start-Sleep -Milliseconds 120 }
        Start-Sleep -Milliseconds 150
        $sp.DiscardInBuffer()
        $script:DongleSp = $sp
    } catch { $script:DongleSp = $null }
}

# A raw CAN log is ~25 frames/s and unreadable while somebody operates the lift. Keep only the
# frames whose payload actually changed, with the wall-clock time, and let /api/cantrace hand
# them out - that is what turns "I pressed the car button" into a line that can be read back.
function Add-CanTrace([string]$slcan) {
    $m = [regex]::Match($slcan, '^[tT]([0-9A-Fa-f]{3})(\d)([0-9A-Fa-f]*)\s*$')
    if (-not $m.Success) { return }
    $id  = $m.Groups[1].Value.ToUpper()
    $pay = $m.Groups[3].Value.ToUpper()
    $has = $script:CanLastPay.ContainsKey($id)
    if ($has -and $script:CanLastPay[$id] -ceq $pay) { return }
    $was = $(if ($has) { $script:CanLastPay[$id] } else { '' })
    $script:CanLastPay[$id] = $pay
    $script:CanTraceN++
    $script:CanTrace.Add([pscustomobject]@{
        n    = $script:CanTraceN
        t    = (Get-Date).ToString('HH:mm:ss.fff')
        id   = $id
        was  = $was
        data = $pay
    })
    while ($script:CanTrace.Count -gt $script:CanTraceMax) { $script:CanTrace.RemoveAt(0) }
}

# ---------------------------------------------------------------------------
#  Lift status for the little display at the top of the page.
#
#  Only fields the live capture actually proved are decoded (docs\ican-can-live.md); the rest is
#  handed over raw so the page can show it without pretending to understand it:
#     0x010 b0/b1  current floor (b1 always carried the same value)
#     0x01F b0     the same floor, reported a second time by another box
#     0x02C b0     car calls     - bit n = floor n
#     0x034 b0     landing calls - bit n = floor n
#     0x036 b0     echo of 0x02C
#     0x023        car flags: b2 bit0 idle, bits 4/5 move with travel and doors
# ---------------------------------------------------------------------------
function Get-LiftState {
    $pay = $script:CanLastPay
    function Get-Pay([string]$id) {
        if ($pay -and $pay.ContainsKey($id)) { return [string]$pay[$id] }
        return ''
    }
    function Get-Byte([string]$hex, [int]$i) {
        if (-not $hex -or $hex.Length -lt ($i * 2 + 2)) { return $null }
        return [Convert]::ToInt32($hex.Substring($i * 2, 2), 16)
    }
    function Get-BitList([string]$hex, [int]$i) {
        $v = Get-Byte $hex $i
        if ($null -eq $v) { return @() }
        $out = @()
        for ($n = 0; $n -lt 8; $n++) { if ($v -band (1 -shl $n)) { $out += $n } }
        return $out
    }
    function Get-FloorBits([string]$hex) {
        # 8-byte LED map: bit n of the frame = floor n (uio.c UIO_LEDE / UIO_LEDI)
        if (-not $hex) { return @() }
        $out = @()
        $bytes = [int]($hex.Length / 2)
        if ($bytes -gt 8) { $bytes = 8 }
        for ($b = 0; $b -lt $bytes; $b++) {
            $v = [Convert]::ToInt32($hex.Substring($b * 2, 2), 16)
            for ($k = 0; $k -lt 8; $k++) { if ($v -band (1 -shl $k)) { $out += ($b * 8 + $k) } }
        }
        return $out
    }

    $p010 = Get-Pay '010'
    $p023 = Get-Pay '023'
    $p01D = Get-Pay '01D'
    $d0 = Get-Byte $p010 0
    $d1 = Get-Byte $p010 1
    $d4 = Get-Byte $p010 4
    $dir = 'stop'
    $gong = $false
    if ($null -ne $d4) {
        $up = [bool]($d4 -band 0x10)      # uio.c: crep bit 0x40 = FM (up)
        $down = [bool]($d4 -band 0x20)    # uio.c: crep bit 0x80 = FD (down)
        $gong = [bool]($d4 -band 0x40)    # UIO_Gang: Data[4] & 0x40
        if ($up -and $down) { $dir = 'both' } elseif ($up) { $dir = 'up' } elseif ($down) { $dir = 'down' }
    }
    $dcmd = Get-Byte $p023 0
    $doorOpen = $false
    $doorClose = $false
    if ($null -ne $dcmd) {
        # uio.c UIO_Door: east 0x02 open / 0x01 close, west 0x10 open / 0x08 close
        $doorOpen = [bool]($dcmd -band 0x12)
        $doorClose = [bool]($dcmd -band 0x09)
    }

    $lastT = ''
    $ageMs = -1
    if ($script:CanTrace -and $script:CanTrace.Count -gt 0) {
        $lastT = [string]$script:CanTrace[$script:CanTrace.Count - 1].t
        try {
            $then = [datetime]::ParseExact($lastT, 'HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture)
            $ageMs = [int]((Get-Date) - $then).TotalMilliseconds
        } catch { $ageMs = -1 }
    }

    return @{
        floor        = $d1                                   # 0x010 D1 & 0x3F : CREP display
        floorLantern = $(if ($null -ne $d0) { $d0 -band 0x3F } else { $null })   # 0x010 D0 : hall lantern
        dir          = $dir                                  # 0x010 D4 bit4 up / bit5 down
        gong         = $gong                                 # 0x010 D4 bit6
        callsLandUp  = @(Get-FloorBits (Get-Pay '02C'))       # LEDE face 0
        callsLandDn  = @(Get-FloorBits (Get-Pay '02D'))       # LEDE face 1
        callsCar     = @(Get-FloorBits (Get-Pay '031'))       # LEDI car panel
        doorCmd      = $dcmd
        doorOpen     = $doorOpen
        doorClose    = $doorClose
        doorInput    = (Get-Byte $p01D 0)
        status010    = $p010
        car          = $p023
        doorIn       = $p01D
        last         = $lastT
        ageMs        = $ageMs
        changes      = $script:CanTraceN
        frames       = $script:CanTotal
    }
}

# ---------------------------------------------------------------------------
#  Transmitting on the CAN bus (the button panel).
#
#  The SLCAN channel accepts the same "t<id><dlc><data>" line as any adapter, so a frame can be
#  injected from the PC. That is how a *button* is simulated, and the landing-node source says
#  exactly what each one is:
#      landing call   node -> controller  ID 0x40|floor, DLC 1, data 1=up 2=down 3=both
#                                        (ican.c ICAN_SendButtonE)
#      car call       node -> controller  ID 0x20+face, DLC 8, 64-bit map, bit n = floor n
#                                        (ican.c ICAN_SendButtonI)
#      door command   controller -> node  ID 0x023, DLC 3, D0 0x01/0x02 = close/open east,
#                                        0x08/0x10 = close/open west (uio.c UIO_Door)
#
#  Off by default. A CAN-IO node on a running lift is real hardware and a wrong frame is not a
#  typo in a log file, so /panel/arm?on=1 has to be called first and the page shows the state.
#  Only the WiFi SLCAN link is used: on the USB port in bridge mode the same bytes would be iCAN
#  serial protocol, not CAN.
# ---------------------------------------------------------------------------
function Send-CanFrame([int]$id, [string]$dataHex) {
    if (-not $script:CanStream) { Drain-Can | Out-Null }     # opens the 8090 SLCAN socket on demand
    if (-not $script:CanStream) { return $false }
    $dataHex = ($dataHex -replace '\s', '').ToUpper()
    $dlc = [int]($dataHex.Length / 2)
    if ($dlc -lt 1 -or $dlc -gt 8) { return $false }
    $line = ('t{0:X3}{1}{2}' -f ($id -band 0x7FF), $dlc, $dataHex)
    try {
        $b = [Text.Encoding]::ASCII.GetBytes($line + "`r")
        $script:CanStream.Write($b, 0, $b.Length)
        $script:CanStream.Flush()
        return $true
    } catch { return $false }
}

# The number of floors is a board parameter, not a page setting: NBNIV (0x00000) in iCan.vpc is
# "number of levels". The well is built from it, so a lift configured for 4 floors shows 4 rows
# (0..3) without anybody typing a number into the page.
function Get-FloorCount {
    $def = $null
    foreach ($d in $script:Defs) { if ($d.Name -eq 'NBNIV') { $def = $d; break } }
    $buf = $script:ParamsBuf
    if ($null -eq $buf) { $buf = Load-Cache $script:ParamsCache 0x400 }
    if ($null -eq $def -or $null -eq $buf) { return 0 }
    $v = $null
    try { $v = Get-RawValue $def $buf } catch { $v = $null }
    if ($null -eq $v) { return 0 }
    $n = [int]$v
    if ($n -lt 1) { return 0 }
    if ($n -gt 64) { $n = 64 }
    return $n
}

# ---------------------------------------------------------------------------
#  Display labels: CREP_0 .. CREP_31  (iCan.vpc, address 0x00100 + 4*n)
#
#  CREP_n is what the landing / car display shows when the car is at floor n. The CAN-IO node
#  receives it inside 0x010 (Data[1] & 0x3F) and renders it through SegTable[2][64]
#  (firmware\...\SegTable.c), so the byte is a *character code*, not a floor number:
#
#      00..09 -> "0".."9"        0A..13 -> "10".."19"      14..1D -> "20".."29"
#      20 -> "P"   21..23 -> "P1".."P3"   24 -> "B"   25 -> "G"
#      26..29 -> "N1".."N4"      2B..2D -> "B1".."B3"      2E -> "L"   31 -> "C"
#
#  (The table packs two 7-segment glyphs: bits 0-6 = right digit, 12-18 = left digit, and bits
#  7-11 light the separate "1"/"2"/P/B/N segments; 0x34 is the flashing "N" error glyph.)
# ---------------------------------------------------------------------------
function Get-CrepMap {
    $m = [ordered]@{}
    for ($i = 0; $i -le 9; $i++) { $m[[string]$i] = $i }
    for ($i = 0; $i -le 19; $i++) { $m[[string](10 + $i)] = 0x0A + $i }
    $m['P']  = 0x20; $m['P1'] = 0x21; $m['P2'] = 0x22; $m['P3'] = 0x23
    $m['B']  = 0x24; $m['G']  = 0x25
    $m['N1'] = 0x26; $m['N2'] = 0x27; $m['N3'] = 0x28; $m['N4'] = 0x29
    $m['B1'] = 0x2B; $m['B2'] = 0x2C; $m['B3'] = 0x2D
    $m['L']  = 0x2E; $m['C']  = 0x31
    return $m
}

function Get-CrepMapLcd {
    # The 5" LCD node carries the vendor's FLOOR_TABLE[64] in its own firmware
    # (main.c:110-119): the CREP code selects a *string*, so this is the table that can show
    # "GF". Index 37 = "GF", 30 = "B", 32 = "P", 33..35 = P1..P3, 38..43 = P4..P9.
    $m = [ordered]@{}
    for ($i = 0; $i -le 19; $i++) { $m[[string]$i] = $i }
    $m['L']  = 20; $m['-1'] = 21; $m['-2'] = 22; $m['-3'] = 23; $m['-4'] = 24
    $m['-5'] = 25; $m['-6'] = 26; $m['-7'] = 27
    $m['C']  = 28; $m['R']  = 29; $m['B']  = 30; $m['B1'] = 31
    $m['P']  = 32; $m['P1'] = 33; $m['P2'] = 34; $m['P3'] = 35
    $m['M']  = 36; $m['GF'] = 37
    $m['P4'] = 38; $m['P5'] = 39; $m['P6'] = 40; $m['P7'] = 41; $m['P8'] = 42; $m['P9'] = 43
    $m['20'] = 44; $m['21'] = 45; $m['22'] = 46; $m['23'] = 47; $m['24'] = 48
    $m['RR'] = 49; $m['--'] = 50
    return $m
}

function Get-CrepLabel([int]$code) {
    $map = Get-CrepMapLcd
    foreach ($k in $map.Keys) { if ($map[$k] -eq $code) { return $k } }
    $map2 = Get-CrepMap
    foreach ($k in $map2.Keys) { if ($map2[$k] -eq $code) { return $k + '?' } }
    if ($code -eq 0x34) { return 'ERR' }
    return ''
}

function Get-CrepRows {
    # every floor label the board holds, with the address to write and the decoded character
    $buf = $script:ParamsBuf
    if ($null -eq $buf) { $buf = Load-Cache $script:ParamsCache 0x400 }
    $out = @()
    if ($null -eq $buf) { return $out }
    $n = Get-FloorCount
    if ($n -lt 1) { $n = 4 }
    if ($n -gt 32) { $n = 32 }
    for ($f = 0; $f -lt $n; $f++) {
        $name = 'CREP_' + $f
        $def = $null
        foreach ($d in $script:Defs) { if ($d.Name -ieq $name) { $def = $d; break } }
        if ($null -eq $def) { continue }
        $code = $null
        try { $code = Get-RawValue $def $buf } catch { $code = $null }
        $out += @{ floor = $f; name = $name; addr = ('0x{0:X5}' -f [int]$def.Addr);
                   code = $(if ($null -eq $code) { $null } else { [int]$code });
                   label = $(if ($null -eq $code) { '' } else { (Get-CrepLabel ([int]$code)) }) }
    }
    return $out
}

function Drain-Can([int]$max = 120) {
    # --- WiFi mode: the dongle serves SLCAN on TCP 8090, exactly the lines the USB port emits.
    # Used whenever a dongle IP is known and either the USB port is absent or WiFi is the chosen
    # transport - that is what makes the CAN tab work with the cable unplugged.
    if ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp)) {
        if (-not $script:CanStream) {
            try {
                $c = New-Object System.Net.Sockets.TcpClient
                $c.NoDelay = $true
                $c.Connect($script:NetIp, 8090)
                $script:CanClient = $c
                $script:CanStream = $c.GetStream()
                foreach ($cmd in @("C`r", "S3`r", "O`r")) {
                    $b = [Text.Encoding]::ASCII.GetBytes($cmd)
                    $script:CanStream.Write($b, 0, $b.Length)
                    Start-Sleep -Milliseconds 150
                }
            } catch {
                $script:CanStream = $null
                $script:CanClient = $null
                return @()
            }
        }
        try {
            if ($script:CanClient.Available -gt 0) {
                $buffer = New-Object byte[] 4096
                $n = $script:CanStream.Read($buffer, 0, 4096)
                if ($n -gt 0) {
                    $text = [Text.Encoding]::ASCII.GetString($buffer, 0, $n)
                    foreach ($line in ($text -split "[\r\n]+")) {
                        $t = $line.Trim()
                        if ($t.Length -ge 6 -and ($t[0] -ceq 't' -or $t[0] -ceq 'T')) {
                            $script:CanTotal++
                            Add-CanTrace $t
                            $script:CanLines.Add(($t.Substring(1, 3) + ' [' + $t.Substring(4, 1) + '] ' + $t.Substring(5)))
                        }
                    }
                    while ($script:CanLines.Count -gt $max) { $script:CanLines.RemoveAt(0) }
                }
            }
        } catch { }
        return @($script:CanLines)
    }

    if (-not $script:DongleSp) { return @() }
    # in bridge mode the dongle port carries the iCAN protocol, not SLCAN: draining here would
    # eat the reply bytes we are waiting for
    if ($script:BoardVia -eq 'dongle') { return @() }
    try { $buffer = $script:DongleSp.ReadExisting() } catch { return @() }
    if ($buffer) {
        foreach ($line in ($buffer -split "[\r\n]+")) {
            $t = $line.Trim()
            if ($t.Length -ge 6 -and ($t[0] -ceq 't' -or $t[0] -ceq 'T')) {
                $script:CanTotal++
                Add-CanTrace $t
                $script:CanLines.Add(($t.Substring(1, 3) + ' [' + $t.Substring(4, 1) + '] ' + $t.Substring(5)))
            }
        }
        while ($script:CanLines.Count -gt $max) { $script:CanLines.RemoveAt(0) }
    }
    return @($script:CanLines)
}

# ---------------------------------------------------------------------------
#  /canlab -- the LCD node's CAN bench: a live frame list plus a one-click PING.
#
#  Why a page and not only the command line: the two things that decide whether the node's CAN works
#  are (1) does ANY frame from the node appear (a call is DLC 1, StdId = the node's floor) and (2) does
#  it answer a 0x2A0 PING on 0x2A1. Both are visible here while somebody presses the input at the panel.
#
#  The page never owns the SLCAN socket: it drains whatever Drain-Can already opened (WiFi 8090 or the
#  USB adapter), exactly like the CAN tab, so the two cannot fight over the dongle's single client.
# ---------------------------------------------------------------------------
function Lab-Note([string]$id, [int]$dlc, [string]$data) {
    $kind = 'frame'
    if ($id -eq '2A1') { $kind = 'answer'; $script:LabAnswer++ }
    elseif ($dlc -eq 1) { $kind = 'call'; $script:LabCall++ }
    $script:Lab.Add([pscustomobject]@{
        t    = (Get-Date).ToString('HH:mm:ss.fff')
        id   = $id
        dlc  = $dlc
        data = $data
        kind = $kind
    })
    while ($script:Lab.Count -gt 300) { $script:Lab.RemoveAt(0) }

    if (-not $script:LabIds.ContainsKey($id)) {
        $script:LabIds[$id] = [pscustomobject]@{
            id = $id; dec = [Convert]::ToInt32($id, 16); dlc = $dlc
            count = 0; first = $data; last = $data; distinct = 0
            seen = (Get-Date).ToString('HH:mm:ss'); role = (Lab-Class $id $dlc)
        }
    }
    $e = $script:LabIds[$id]
    $e.count++
    $e.dlc = $dlc
    if ($data -ne $e.last) { $e.distinct++ }
    $e.last = $data
    $e.seen = (Get-Date).ToString('HH:mm:ss')
}

# Who is this identifier? Kept as one table so the page and any tool agree. Sources:
# docs\ican-can-live.md (measured bus), docs\ican-canio-node.md (1-based node addressing:
# id = class_base - 1 + node), docs\lcd-node-protocol.md (0x2A0/0x2A1, landing call = DLC 1).
function Lab-Class([string]$id, [int]$dlc) {
    $n = [Convert]::ToInt32($id, 16)
    if ($id -eq '2A1') { return 'our LCD node - answer (0x2A1)' }
    if ($id -eq '2A0') { return 'our LCD node - upload/command (0x2A0)' }
    if ($dlc -eq 1) {
        if ($n -ge 0x40 -and $n -le 0x7F) { return ('landing call button (StdId 0x' + $id + ', node ' + ($n - 0x40) + ')') }
        return 'DLC-1 frame (a call/ack)'
    }
    switch ($id) {
        '010' { return 'controller: floor + arrows (0x010)' }
        '01F' { return 'controller: floor echo (0x01F)' }
        '023' { return 'controller: door / step flags (0x023)' }
        '02C' { return 'landing call lamps UP, bitmap (0x02C)' }
        '02D' { return 'landing call lamps DOWN, bitmap (0x02D)' }
        '031' { return 'panel lamps (0x031)' }
        '032' { return 'landing call lamps, map (0x032)' }
        '033' { return 'panel lamps, map (0x033)' }
        '034' { return 'landing calls, bitmap (0x034)' }
        '035' { return 'landing lamps, map (0x035)' }
        '036' { return 'car calls, echo (0x036)' }
        '037' { return 'car lamps, map (0x037)' }
        '03D' { return 'handshake / node mask (0x03D)' }
        '0B0' { return 'idle landing node beacon (0x0B0)' }
        '0E0' { return 'controller beacon (0x0E0)' }
    }
    if ($n -ge 0x300 -and $n -le 0x3CF) { return ('CAN-H node ' + ($n - 0x2FF) + ' (0x' + $id + ')') }
    if ($n -ge 0x170 -and $n -le 0x19F) { return ('node registration slot ' + ($n - 0x16F)) }
    return 'unclassified'
}

# bits set in an 8-byte SLCAN bitmap -> the floor numbers they stand for
function Lab-Bits([string]$hex) {
    $r = @()
    if (-not $hex) { return $r }
    $bytes = [math]::Min(8, [int]($hex.Length / 2))
    for ($b = 0; $b -lt $bytes; $b++) {
        $byte = [Convert]::ToInt32($hex.Substring($b * 2, 2), 16)
        for ($k = 0; $k -lt 8; $k++) { if ($byte -band (1 -shl $k)) { $r += ($b * 8 + $k) } }
    }
    return $r
}

# The whole map the page draws: every id seen, the floor code in force, the lamp/call bitmaps.
function Get-CanLabNodes {
    $ids = @()
    foreach ($k in ($script:LabIds.Keys | Sort-Object)) {
        $e = $script:LabIds[$k]
        $ids += [pscustomobject]@{ id = $k; dec = $e.dec; dlc = $e.dlc; count = $e.count
                                   last = $e.last; changes = $e.distinct; seen = $e.seen; role = $e.role }
    }
    $floor = $null
    $f = $script:LabIds['010']
    if ($f -and $f.last.Length -ge 16) {
        $d1 = [Convert]::ToInt32($f.last.Substring(2, 2), 16)
        $d4 = [Convert]::ToInt32($f.last.Substring(8, 2), 16)
        $floor = [pscustomobject]@{
            code   = (($d1 -band 0x3F) -bor (($d4 -band 0x30) -shl 2))
            arrows = (($d4 -shr 4) -band 3)
            raw    = $f.last
            when   = $f.seen
            changes = $f.distinct
        }
    }
    return [pscustomobject]@{
        ip = $script:NetIp; total = $script:CanTotal; calls = $script:LabCall; answers = $script:LabAnswer
        ids = $ids; floor = $floor
        lampsUp   = @(if ($script:LabIds['02C']) { Lab-Bits $script:LabIds['02C'].last })
        lampsDown = @(if ($script:LabIds['02D']) { Lab-Bits $script:LabIds['02D'].last })
        landing   = @(if ($script:LabIds['034']) { Lab-Bits $script:LabIds['034'].last })
        carCall   = @(if ($script:LabIds['02C']) { Lab-Bits $script:LabIds['02C'].last })
    }
}

function Lab-Drain([int]$max = 200) {
    $null = Drain-Can $max
    $new = [int]$script:CanTotal - [int]$script:LabSeen
    if ($new -le 0) { return }
    $lines = @($script:CanLines)
    $take = [math]::Min($new, $lines.Count)
    for ($i = $lines.Count - $take; $i -lt $lines.Count; $i++) {
        if ($i -lt 0) { continue }
        if ($lines[$i] -match '^([0-9A-Fa-f]{3})\s+\[(\d)\]\s*(.*)$') {
            Lab-Note $matches[1].ToUpper() ([int]$matches[2]) $matches[3].Trim()
        }
    }
    $script:LabSeen = [int]$script:CanTotal
}

function Lab-Ping([int]$ms = 1800) {
    $null = Drain-Can 50                     # opens the channel if it is not open yet
    $bytes = [Text.Encoding]::ASCII.GetBytes("t2A080100000000000000`r")
    if ($script:CanStream) { $script:CanStream.Write($bytes, 0, $bytes.Length); $script:CanStream.Flush() }
    elseif ($script:DongleSp) { try { $script:DongleSp.Write($bytes, 0, $bytes.Length) } catch { } }
    else {
        return [pscustomobject]@{ ok = $false
            error = 'no SLCAN channel: the dongle is not reachable over WiFi and no USB adapter is open' }
    }

    $before = $script:LabAnswer
    $deadline = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $deadline) {
        Lab-Drain 100
        if ($script:LabAnswer -gt $before) {
            $a = @($script:Lab | Where-Object { $_.kind -eq 'answer' } | Select-Object -Last 1)
            if ($a.Count -and $a[0].data.Length -ge 16) {
                $d = $a[0].data
                $st  = [Convert]::ToInt32($d.Substring(0, 2), 16)
                $det = [Convert]::ToInt32($d.Substring(2, 2), 16)
                $ver = [Convert]::ToInt32($d.Substring(6, 2), 16)
                return [pscustomobject]@{
                    ok       = $true
                    status   = $st
                    detail   = $det
                    raw      = $d
                    ident    = ($st -eq 2)
                    model    = [Convert]::ToInt32($d.Substring(4, 2), 16)
                    version  = ('' + [math]::Floor($ver / 16) + '.' + ($ver % 16))
                    fonts    = [Convert]::ToInt32($d.Substring(8, 2), 16)
                    objects  = ('0x' + $d.Substring(10, 2))
                    map      = [Convert]::ToInt32($d.Substring(12, 2), 16)
                    mode     = [Convert]::ToInt32($d.Substring(14, 2), 16)
                }
            }
        }
        Start-Sleep -Milliseconds 100
    }
    return [pscustomobject]@{ ok = $false
        error = ('no 0x2A1 answer in ' + $ms + ' ms - the node did not hear the PING (its CAN input, or it is not running)') }
}

# The /canlab page: deliberately small and dependency-free - a live list plus two buttons.
function Get-CanLabPage {
    return @'
<!doctype html><html><head><meta charset="utf-8"><title>iCAN - CAN lab (LCD node)</title>
<style>
 body{background:#12161b;color:#cfd8e3;font:13px/1.45 Consolas,monospace;margin:0;padding:14px}
 h1{font-size:15px;margin:0 0 8px;color:#e8eef6}
 .bar{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin-bottom:10px}
 button{background:#1d2630;color:#cfe3ff;border:1px solid #33414f;border-radius:4px;padding:6px 12px;cursor:pointer}
 button:hover{background:#26333f}
 #st{color:#8fa6bd}
 b.n{color:#e8eef6}
 .row{padding:1px 6px;white-space:pre}
 .call{background:#3a2f10;color:#ffd479}         /* DLC 1 = a landing call or its release */
 .answer{background:#12301c;color:#7ef0a0}       /* 0x2A1 = the node answering */
 .frame{color:#9fb2c6}
 .t{color:#5c7186}
 .panel{margin:0 0 10px;padding:8px 10px;border:1px solid #263041;border-radius:4px;background:#0f141a}
 .panel b{color:#e8eef6}
 table{border-collapse:collapse;width:100%;margin:0 0 10px}
 th,td{text-align:left;padding:3px 8px;border-bottom:1px solid #1d2530}
 th{color:#7d93a8;font-weight:normal}
 td.id{color:#e8eef6;font-weight:bold}
 tr.call td.id{color:#ffd479}
 .muted{color:#6f8399}
 .pill{display:inline-block;padding:1px 8px;margin:0 4px 3px 0;border-radius:9px;background:#1b2836;color:#9fd0ff}
 #log{height:34vh;overflow:auto;border:1px solid #263041;border-radius:4px;background:#0e1217}
 #res{margin:8px 0;color:#ffd479;min-height:1.4em}
 .hint{color:#6f8399}
</style></head><body>
<h1>CAN lab &mdash; LCD node (watch + ping)</h1>
<div class="bar">
  <button id="ping">PING node (0x2A0)</button>
  <button id="clr">clear view</button>
  <span id="st">dongle: ?</span>
</div>
<div class="hint">Every identifier the dongle sees is listed below with what it is. A <b>landing node</b> announces
itself by pressing a call: <b>DLC 1</b>, StdId = its address, D0 = mask (1 up, 2 down) - it only sends when the
mask <b>changes</b>. The controller's <b>0x010</b> carries the CREP code every landing display shows.</div>
<div id="ctl" class="panel"></div>
<div id="nodes"></div>
<div id="res"></div>
<div id="log"></div>
<script>
var rows = [];
function esc(s){ return String(s).replace(/[&<>]/g, function(c){ return ({'&':'&amp;','<':'&lt;','>':'&gt;'})[c]; }); }
function render(){
  var host = document.getElementById('log');
  var wasAtBottom = host.scrollTop + host.clientHeight >= host.scrollHeight - 30;
  var out = [];
  for (var i = rows.length - 1; i >= 0 && out.length < 200; i--) {
    var r = rows[i];
    out.push('<div class="row ' + r.kind + '"><span class="t">' + esc(r.t) + '</span>  <b>' + esc(r.id) +
             '</b> [' + r.dlc + '] ' + esc(r.data) + (r.kind === 'call' ? '   &lt;- CALL/RELEASE'
             : (r.kind === 'answer' ? '   &lt;- NODE ANSWER' : '')) + '</div>');
  }
  host.innerHTML = out.join('');
  if (wasAtBottom) host.scrollTop = host.scrollHeight;
}
function chips(a){ return (a && a.length) ? a.map(function(x){ return '<span class="pill">' + x + '</span>'; }).join('') : '<span class="muted">none</span>'; }
function poll(){
  fetch('/api/canlab').then(function(r){ return r.json(); }).then(function(d){
    document.getElementById('st').innerHTML = 'dongle: <b class="n">' + (d.ip || '(not found)') + ':8090</b>' +
        '   frames <b class="n">' + d.total + '</b>   DLC-1 (calls) <b class="n">' + d.calls +
        '</b>   0x2A1 answers <b class="n">' + d.answers + '</b>';

    var f = d.floor, ctl;
    if (!d.ip) {
      document.getElementById('ctl').innerHTML =
        '<b style="color:#ff8f8f">no dongle address</b> &mdash; open the <b>WiFi</b> tab and connect the dongle ' +
        '(it writes tools/out/ican-wifi.txt and re-opens this link), or start the server with -BoardVia net. ' +
        'Nothing can appear here until the GUI knows where the dongle is.';
      document.getElementById('nodes').innerHTML = '';
      return;
    }
    ctl = '<b>controller</b> &nbsp;&nbsp;';
    if (f) {
      ctl += 'CREP code <b>' + f.code + '</b> &nbsp; arrows <b>' + f.arrows + '</b>' +
             ' &nbsp; <span class="muted">raw ' + esc(f.raw) + ' at ' + esc(f.when) + ', ' + f.changes + ' change(s)</span>' +
             '<br><span class="muted">landing calls in force:</span> ' + chips(d.landing) +
             '<br><span class="muted">call lamps UP:</span> ' + chips(d.lampsUp) + '&nbsp; <span class="muted">DOWN:</span> ' + chips(d.lampsDown);
    } else {
      ctl += '<span class="muted">no 0x010 seen in this window - the controller has not spoken yet</span>';
    }
    document.getElementById('ctl').innerHTML = ctl;

    var h = '<table><tr><th>id</th><th>dec</th><th>dlc</th><th>frames</th><th>changes</th><th>last data</th><th>last seen</th><th>who it is</th></tr>';
    (d.ids || []).forEach(function(e){
      h += '<tr class="' + (e.dlc === 1 ? 'call' : '') + '"><td class="id">' + esc(e.id) + '</td><td>' + e.dec +
           '</td><td>' + e.dlc + '</td><td>' + e.count + '</td><td>' + e.changes + '</td><td>' + esc(e.last) +
           '</td><td>' + esc(e.seen) + '</td><td>' + esc(e.role) + '</td></tr>';
    });
    document.getElementById('nodes').innerHTML = h + '</table>';

    rows = d.lines || [];
    render();
  }).catch(function(){ document.getElementById('st').textContent = 'dongle: server not answering'; });
}
document.getElementById('ping').onclick = function(){
  var res = document.getElementById('res');
  res.textContent = 'sending PING ...';
  fetch('/api/canlab/ping').then(function(r){ return r.json(); }).then(function(d){
    if (!d.ok) { res.textContent = 'PING failed: ' + d.error; return; }
    res.textContent = d.ident
      ? ('NODE ANSWERED: IDENT model=' + d.model + ' version ' + d.version + ' fonts=' + d.fonts +
         ' objects=' + d.objects + ' map=' + d.map + ' rows mode=' + d.mode + '   [' + d.raw + ']')
      : ('answer status=' + d.status + ' detail=' + d.detail + '  [' + d.raw + ']');
    poll();
  }).catch(function(e){ res.textContent = 'PING failed: ' + e; });
};
document.getElementById('clr').onclick = function(){ rows = []; render(); };
setInterval(poll, 700); poll();
</script></body></html>
'@
}

# per-identifier aggregation, so the page can show the bus without the serial link
function Update-CanIds {
    if ($script:CanLines.Count -eq 0) { return }
    foreach ($line in $script:CanLines) {
        if ($line -notmatch '^([0-9A-F]{3})\s+\[(\d)\]\s*(.*)$') { continue }
        $id = $matches[1]; $dlc = [int]$matches[2]; $data = $matches[3].Trim()
        if (-not $script:CanIds.ContainsKey($id)) {
            $script:CanIds[$id] = [pscustomobject]@{
                Id = $id; Count = 0; Dlc = $dlc; Last = $data; First = $data;
                Distinct = @{}; LastSeen = Get-Date
            }
        }
        $e = $script:CanIds[$id]
        $e.Count++
        $e.Last = $data
        $e.Dlc = $dlc
        $e.LastSeen = Get-Date
        if (-not $e.Distinct.ContainsKey($data)) { $e.Distinct[$data] = 0 }
        $e.Distinct[$data]++
    }
    $script:CanLines.Clear()
}

function Get-CanIdRows {
    $rows = @()
    foreach ($id in ($script:CanIds.Keys | Sort-Object)) {
        $e = $script:CanIds[$id]
        $rows += ,@($id, $e.Dlc, $e.Count, $e.Distinct.Count, $e.Last, [bool]($e.Last -ne $e.First))
    }
    return $rows
}

# ---------------------------------------------------------------------------
# optional serial link (CAN keeps working when this is absent)
# ---------------------------------------------------------------------------

# Turn the dongle into the transparent USB<->UART bridge (firmware command "B"). After this the
# dongle port speaks exactly what the iCAN speaks, so Send-Frame / Read-Frame work unchanged.
function Enter-DongleBridge {
    if (-not $script:DongleSp) { return $false }
    if ($script:DongleBridge) { return $true }
    try {
        $script:DongleSp.DiscardInBuffer()
        $script:DongleSp.Write("B`r")
        Start-Sleep -Milliseconds 350
        $banner = ''
        try { $banner = $script:DongleSp.ReadExisting() } catch { }
        $ok = ($banner -match 'bridge open')
        if (-not $ok) {
            # older firmware answers BEL or nothing: treat a silent reply as "try it anyway",
            # the identity probe right after is the real test
            $ok = ($banner -notmatch [char]7)
        }
        $script:DongleBridge = $ok
        return $ok
    } catch { return $false }
}

function Get-BoardLink {
    if ($script:Board) { return $true }

    # --- transport 2: the dongle's own serial pins (USB -> ESP32 UART0 -> iCAN) -------------
    if ($script:BoardVia -eq 'dongle') {
        if (-not $script:DongleSp) { Open-Dongle $script:Dongle }
        if (-not $script:DongleSp) {
            # no USB cable: if the dongle has been provisioned, use its WiFi link instead.
            # (re-entering Get-BoardLink with the net transport keeps the two paths identical)
            if ($script:NetIp) { $script:BoardVia = 'net'; return (Get-BoardLink) }
            $script:BoardErr = 'no dongle port (' + $script:Dongle + ') and no WiFi address'
            return $false
        }
        if (-not (Enter-DongleBridge)) {
            $script:BoardErr = 'the dongle did not enter bridge mode (firmware without "B"?)'
            return $false
        }
        $script:Board = $script:DongleSp
        $script:BoardName = $script:Dongle + ' (bridge)'
        try {
            $id = Get-Identity
            if ($id) { $script:Identity = $id; $script:BoardErr = ''; return $true }
            $script:Board = $null
            $script:BoardErr = 'no answer on ' + $script:Dongle + ' bridge - check the dongle UART wiring (pads 36/37)'
            return $false
        } catch {
            $script:Board = $null
            $script:BoardErr = $_.Exception.Message
            return $false
        }
    }

    # --- transport 3: the dongle over WiFi ---------------------------------------------------
    if ($script:BoardVia -eq 'net') {
        if (-not $script:NetIp) { $script:BoardErr = 'no dongle IP yet - use "WiFi setup" first'; return $false }
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $client.NoDelay = $true          # small request/reply frames: do not wait for ACKs
            $client.Connect($script:NetIp, $script:NetPort)
            $script:NetClient = $client
            $script:NetStream = $client.GetStream()
            $script:NetStream.ReadTimeout = 1500
            $script:Board = $client
            $script:BoardName = $script:NetIp + ':' + $script:NetPort + ' (wifi)'
            # let the dongle take its UART and settle before the first frame: the first request
            # is otherwise lost while the TCP server opens the bridge, which looked like a
            # failed read
            Start-Sleep -Milliseconds 400
            $id = Get-Identity
            if ($id) { $script:Identity = $id; $script:BoardErr = ''; return $true }
            Start-Sleep -Milliseconds 500
            $id = Get-Identity                    # one retry before giving up
            if ($id) { $script:Identity = $id; $script:BoardErr = ''; return $true }
            Close-Board
            $script:BoardErr = 'no answer on ' + $script:BoardName
            return $false
        } catch {
            $script:Board = $null
            $script:NetStream = $null
            $script:NetClient = $null
            $script:BoardErr = 'wifi link: ' + $_.Exception.Message
            return $false
        }
    }

    if (-not $script:BoardPort) {
        $script:BoardErr = 'no serial port selected - press "Connect serial"'
        return $false
    }
    # never touch a port the OS no longer lists: that is what hangs a ReadByte forever
    $present = [System.IO.Ports.SerialPort]::GetPortNames()
    if ($present -notcontains $script:BoardPort) {
        $script:BoardErr = 'port ' + $script:BoardPort + ' is not present'
        return $false
    }
    try {
        Open-Board $script:BoardPort
        $id = Get-Identity
        if ($id) { $script:Identity = $id; $script:BoardErr = ''; return $true }
        Close-Board
        $script:BoardErr = 'no answer on ' + $script:BoardPort
        return $false
    } catch {
        Close-Board
        $script:BoardErr = $_.Exception.Message
        return $false
    }
}

function Save-Cache([string]$path, [byte[]]$buf) {
    try { [System.IO.File]::WriteAllBytes($path, $buf); return (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } catch { return '' }
}

function Load-Cache([string]$path, [int]$len) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $b = [System.IO.File]::ReadAllBytes($path)
        if ($b.Length -eq $len) { return ,$b }
    } catch { }
    return $null
}

# ---------------------------------------------------------------------------
# LCD menu (rebuilt from the firmware image by tools\fw-menu.ps1)
#
# The menu wording is NOT on the wire (docs\ican-firmware.md §2.1): the board keeps it in
# flash and the serial protocol only exposes RAM. So the structure is loaded from the JSON
# that fw-menu.ps1 builds, and only the *values* are read live from the snapshots below --
# no extra serial traffic, so opening the tab stays instant even on the WiFi transport.
# ---------------------------------------------------------------------------

function Get-MenuDoc {
    if ($null -ne $script:MenuDoc) { return $script:MenuDoc }
    $p = Join-Path $script:OutDir 'ican-menu.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try {
        $script:MenuDoc   = [System.IO.File]::ReadAllText($p) | ConvertFrom-Json
        $script:MenuDocAt = (Get-Item -LiteralPath $p).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
    } catch {
        $script:MenuDoc = $null
        return $null
    }
    return $script:MenuDoc
}

function Get-LangInfo {
    # LANGUE at 0x0003D selects the wording table: 000 = FRANCAIS, 001 = ANGLAIS,
    # 002..008 = ALLEMAND / POLONAIS / NEERLANDAIS / ESPAGNOL / ITALIEN / PORTUGAIS / ROUMAIN.
    # The board's display and its fault table follow this value; our text files only carry
    # the FRENCH fault table (visupc.vpc [@Defaut] - iCan.vpc defines none) and the ENGLISH
    # label pool extracted from the firmware image.
    $def = $null
    foreach ($d in $script:Defs) { if ($d.Name -eq 'LANGUE') { $def = $d; break } }
    $code = -1
    if ($null -ne $def -and $null -ne $script:ParamsBuf) {
        $r = Read-Field $script:ParamsBuf $def.Addr $def.Bits
        if ($null -ne $r) { $code = [int]$r }
    }
    $name = ''
    if ($code -ge 0) { $name = Get-EnumText 'LANGUE' $code }
    return [pscustomobject]@{ code = $code; name = $name; addr = '0x0003D' }
}

function Get-ActiveFaults {
    # every active code of DEFAUT (0x00800) and DEF1 (0x00822), from the snapshot
    $out = @()
    foreach ($fname in @('DEFAUT', 'DEF1')) {
        foreach ($def in $script:Defs) {
            if ($def.Name -ne $fname) { continue }
            if ($null -ne $script:VarsBuf) {
                foreach ($w in (Get-FaultWords $def $script:VarsBuf $script:UiLang)) {
                    $out += ,@($fname, ('0x{0:X5}' -f $def.Addr), $w)
                }
            }
            break
        }
    }
    return ,$out
}

function Format-PackedDateTime([int64]$v) {
    # the packed 32-bit date/time of docs\ican-parameter-map.md §8.5:
    # minute 0-5, hour 6-10, day 11-15, month 16-19, year 20-31
    if ($v -le 0) { return '' }
    $min  = [int]($v -band 0x3F)
    $hour = [int](($v -shr 6) -band 0x1F)
    $day  = [int](($v -shr 11) -band 0x1F)
    $mon  = [int](($v -shr 16) -band 0x0F)
    $year = [int](($v -shr 20) -band 0xFFF)
    if ($year -lt 1990 -or $year -gt 2100 -or $mon -lt 1 -or $mon -gt 12 -or $day -lt 1 -or $day -gt 31) { return '' }
    return ('{0:0000}-{1:00}-{2:00} {3:00}:{4:00}' -f $year, $mon, $day, $hour, $min)
}

function Get-FaultLog([string]$lang = '') {
    # the board keeps the last 10 faults in the *parameter* page, 12 bytes each at 0x300+12n:
    #   +0 CODE  7 bits, @DEFAUT bitmap      +1 POSITION 6 bits
    #   +2 INFO 16 bits                      +4 DATEHEURE 32 bits (packed, see above)
    #   +8 ALTITUDE 32 bits, 3 decimals, m
    $rows = @()
    if ($null -eq $script:ParamsBuf) { return ,$rows }
    if ($script:DefByName.Count -eq 0) {
        foreach ($d in $script:Defs) { if (-not $script:DefByName.ContainsKey($d.Name)) { $script:DefByName[$d.Name] = $d } }
    }
    for ($n = 0; $n -lt 10; $n++) {
        $cd = $script:DefByName[('D{0}CODE' -f $n)]
        $dd = $script:DefByName[('D{0}DATEHEURE' -f $n)]
        if ($null -eq $cd -or $null -eq $dd) { continue }
        $codeRaw = Read-Field $script:ParamsBuf $cd.Addr $cd.Bits
        $whenRaw = Read-Field $script:ParamsBuf $dd.Addr $dd.Bits
        if ($null -eq $codeRaw -or $null -eq $whenRaw) { continue }
        if ([int64]$whenRaw -le 0) { continue }                      # empty slot
        $words = Get-FaultWords $cd $script:ParamsBuf $lang
        $pos = 0
        $pd = $script:DefByName[('D{0}POSITION' -f $n)]
        if ($null -ne $pd) {
            $p = Read-Field $script:ParamsBuf $pd.Addr $pd.Bits
            if ($null -ne $p) { $pos = [int]$p }
        }
        $alt = ''
        $ad = $script:DefByName[('D{0}ALTITUDE' -f $n)]
        if ($null -ne $ad) { $alt = Format-Value $ad $script:ParamsBuf }
        $wordArr = @()
        foreach ($w in $words) { $wordArr += $w }
        $rows += ,([pscustomobject]@{
            n     = $n
            code  = [int64]$codeRaw
            when  = (Format-PackedDateTime ([int64]$whenRaw))
            pos   = $pos
            alt   = $alt
            words = $wordArr
        })
    }
    return ,$rows
}

function Get-MenuRows {
    $doc = Get-MenuDoc
    if ($null -eq $doc) { return $null }

    if ($script:DefByName.Count -eq 0) {
        foreach ($d in $script:Defs) {
            if (-not $script:DefByName.ContainsKey($d.Name)) { $script:DefByName[$d.Name] = $d }
        }
    }

    $rows = @()
    foreach ($s in $doc.sections) {
        foreach ($it in $s.items) {
            $value = ''
            $raw   = ''
            $def   = $null
            if ($it.pname) { $def = $script:DefByName[[string]$it.pname] }
            if ($null -ne $def) {
                $buf = $null
                if ($def.Region -eq 'Parametres') { $buf = $script:ParamsBuf } else { $buf = $script:VarsBuf }
                if ($null -ne $buf) {
                    $v = Read-Field $buf $def.Addr $def.Bits
                    if ($null -ne $v) {
                        $raw = ('0x{0:X}' -f [int64]$v)
                        if ($it.kind -eq 'flag') {
                            $bitVal = (([int64]$v -shr [int]$it.bit) -band 1)
                            if ($bitVal -eq 1) { $value = 'ON' } else { $value = 'off' }
                        }
                        else {
                            $value = Format-Value $def $buf
                        }
                    }
                }
            }

            $candText = ''
            if ($it.cand) { $candText = (@($it.cand | ForEach-Object { $_.text }) -join ' / ') }
            $manual = Get-ManualDesc ([string]$it.label) ([string]$it.name) ([string]$it.flags)

            # translated label and option words (FR is the fallback: the vendor wording)
            $tlabel = T 'label' ([string]$it.label) ([string]$it.label)
            $topts  = [string]$it.opts
            if ($topts -and ($script:UiLang -eq 'FA' -or $script:UiLang -eq 'EN')) {
                $tblName = ([string]$it.enum).TrimStart('@')
                $parts = @()
                foreach ($part in ($topts -split '\s*\|\s*')) {
                    $eq = $part.IndexOf('=')
                    if ($eq -lt 1) { continue }
                    $code = $part.Substring(0, $eq).Trim()
                    $txt  = $part.Substring($eq + 1).Trim()
                    $parts += ($code + '=' + (T 'option' ($tblName + '.' + $code) $txt))
                }
                if ($parts.Count -gt 0) { $topts = ($parts -join ' | ') }
                # the *current* value too, when it is one of those option words
                if ($value -and $tblName) {
                    foreach ($part in ([string]$it.opts -split '\s*\|\s*')) {
                        $eq = $part.IndexOf('=')
                        if ($eq -lt 1) { continue }
                        $code = $part.Substring(0, $eq).Trim()
                        $txt  = $part.Substring($eq + 1).Trim()
                        if ($txt -eq $value) {
                            $value = (T 'option' ($tblName + '.' + $code) $value)
                            break
                        }
                    }
                }
            }

            $rows += ,([pscustomobject]@{
                s     = $s.name
                ts    = (T 'section' ([string]$s.family) ([string]$s.name))
                f     = $s.family
                id    = [int]$it.id
                label = $it.label
                tlabel = $tlabel
                pname = $it.pname
                addr  = $it.addr
                kind  = $it.kind
                bit   = [int]$it.bit
                bits  = [int]$it.bits
                unit  = $it.unit
                limit = $it.limit
                opts  = $topts
                flags = $it.flags
                cand  = $candText
                desc  = $manual
                value = $value
                raw   = $raw
                write = [int]$it.w
            })
        }
    }
    return ,$rows
}


# ---------------------------------------------------------------------------
# tiny HTTP server (no dependencies: TcpListener + hand-rolled responses)
# ---------------------------------------------------------------------------

$script:ParamsBuf = $null
$script:VarsBuf   = $null

function Send-Http($stream, [string]$status, [string]$type, [byte[]]$body) {
    # Over a tunnel the fragile hop is the workshop PC -> Cloudflare one, and /api/menu alone is
    # ~90 KB of JSON. Compressing it (when the caller asked for gzip) turns that into ~10 KB, which
    # is what makes the LCD menu load on a link that drops streams.
    $extra = ''
    if ($script:GzipOk -and $body.Length -gt 2048) {
        try {
            $ms = New-Object System.IO.MemoryStream
            $gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Compress, $true)
            $gz.Write($body, 0, $body.Length)
            $gz.Dispose()
            $body = $ms.ToArray()
            $ms.Dispose()
            $extra = "Content-Encoding: gzip`r`nVary: Accept-Encoding`r`n"
        } catch { $extra = '' }   # fall back to plain: a working page beats a clever one
    }
    $head = "HTTP/1.1 $status`r`nContent-Type: $type`r`n$extra" +
            "Content-Length: $($body.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length)
    $stream.Write($body, 0, $body.Length)
    $stream.Flush()
}

function Send-Text($stream, [string]$status, [string]$type, [string]$text) {
    Send-Http $stream $status $type ([System.Text.Encoding]::UTF8.GetBytes($text))
}

function Send-Json($stream, $payload) {
    $json = ConvertTo-Json -InputObject $payload -Depth 6 -Compress
    # charset matters: without it a client assumes Latin-1 and the Farsi wording comes out
    # as mojibake (the browser's fetch()/json() guesses UTF-8, but curl and PowerShell do not)
    Send-Text $stream '200 OK' 'application/json; charset=utf-8' $json
}

# Wait for a child WITHOUT Process.WaitForExit: with redirected stdout the wait never returns in
# this host (the pipe copy waits for an EOF that never comes), which froze the whole server for the
# full timeout. Polling HasExited returns as soon as the process is really gone, and the deadline
# still bounds a child that hangs on a busy COM port.
function Wait-Child($proc, [int]$ms) {
    $deadline = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $deadline) {
        if ($proc.HasExited) { return $true }
        Start-Sleep -Milliseconds 50
    }
    try { $proc.Kill() } catch { }
    return $false
}

# The node-flashing page. Deliberately a plain form + a log window: the flashing itself is the tested
# command-line tool, this page only starts it and shows what it says.
function Get-FlashPage {
    return @'
<!doctype html><html><head><meta charset="utf-8"><title>LCD node - flash</title>
<style>
body{background:#11151a;color:#e6e6e6;font:14px system-ui,"Segoe UI",Arial;margin:0;padding:18px}
h1{font-size:17px;margin:0 0 10px}
.card{background:#1e2329;border:1px solid #33475e;border-radius:10px;padding:14px;margin-bottom:14px}
.warn{background:#3a2c10;border:1px solid #8a6d1f;color:#ffd88a;border-radius:8px;padding:10px 12px;margin-bottom:12px;line-height:1.5}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin:6px 0}
select,input{background:#11151a;color:#e6e6e6;border:1px solid #2c343d;border-radius:6px;padding:7px}
button{margin-left:auto;background:#2f6feb;color:#fff;border:0;border-radius:6px;padding:9px 18px;cursor:pointer;font-size:14px}
button:disabled{background:#2a3444;color:#7f95a8;cursor:default}
pre{background:#0b0f13;border:1px solid #22303c;border-radius:8px;padding:10px;height:320px;overflow:auto;font:12px Consolas,monospace;white-space:pre-wrap;margin:0}
.dim{color:#7f95a8;font-size:12px}
a{color:#7fd1ff}
</style></head><body>
<h1>Flash an LCD node</h1>
<div class="warn">
  <b>Firmware only.</b> This page programs the node's flash. Parameter packs, layouts and the floor map
  are uploaded on the <a href="/lcdui">designer page</a>, not here.<br>
  <b>D2XX (default):</b> the FTDI itself drives <b>BOOT0</b> (RTS) and <b>RESET</b> (DTR), so no jumper
  and no button press - just press Start.<br>
  <b>COM port:</b> for a plain USB-TTL adapter - BOOT0 must be HIGH and you press RESET while the tool
  waits 120 s.<br>
  After flashing, set BOOT0 low and press RESET to run the firmware.
</div>
<div class="card">
  <div class="row"><label>firmware file</label><input type="file" id="file" accept=".hex,.bin">
    <button id="up" onclick="upload()">Upload</button></div>
  <div class="row"><span class="dim" id="upinfo">a .hex is checked (record checksums, 0x08000000 base) and flattened to a flashable .bin</span></div>
  <div class="row"><label>method</label>
    <select id="mode" style="min-width:380px">
      <option value="stm32flash" selected>stm32flash - PROVEN: arm via FTDI, 0x92 erase, write+verify+run, then release</option>
      <option value="d2xx">D2XX native - vendor write frame, 0x43 erase + verify, leaves the node running the app</option>
      <option value="com">COM port - BOOT0 jumper + manual RESET</option>
    </select></div>
  <div class="row"><label>port</label><select id="port" style="min-width:120px"></select>
    <span class="dim" id="portinfo"></span></div>
  <div class="row"><button id="go" onclick="start()">Start flashing</button></div>
</div>
<div class="card"><pre id="log">ready.</pre></div>
<div class="dim"><a href="/lcdui">back to the designer</a> &middot; <a href="/">main page</a></div>
<script>
var from = 0, timer = null;

function fill(sel, items, val, txt) {
  var el = document.getElementById(sel);
  var keep = el.value;                       // do not lose the operator's choice on a refresh
  el.innerHTML = '';
  items.forEach(function (it) {
    var o = document.createElement('option');
    o.value = val(it); o.textContent = txt(it); el.appendChild(o);
  });
  if (!items.length) { var o = document.createElement('option'); o.textContent = '(none)'; el.appendChild(o); }
  if (keep) {
    for (var k = 0; k < el.options.length; k++) {
      if (el.options[k].value === keep) { el.selectedIndex = k; break; }
    }
  }
}

function syncMode() {
  var m = document.getElementById('mode').value;
  var d2xx = (m === 'd2xx');
  // the port stays selectable in both modes: in D2XX it is the FTDI the method talks to,
  // in COM mode it is the port the loader protocol is sent over
  document.getElementById('port').disabled = false;
  if (d2xx) {
    document.getElementById('portinfo').textContent =
      'D2XX drives the FTDI directly (BOOT0 = RTS, RESET = DTR)' + (ftdiPort ? ' - that is ' + ftdiPort : '');
  } else {
    document.getElementById('portinfo').textContent = 'the loader protocol is sent over this port';
  }
}

// The page has no image picker on purpose: you upload the firmware and that is what gets flashed.
// If nothing has been uploaded yet, the newest build in firmware\out is offered automatically, so the
// page still works on a developer machine without an upload step.
var currentImage = '';
var ftdiPort = '';

function loadPorts() {
  fetch('/api/flash/ports').then(function (r) { return r.json(); }).then(function (d) {
    var ports = d.ports || [];
    fill('port', ports, function (p) { return p.name; },
         function (p) { return p.name + (p.ftdi ? '   (FTDI - D2XX)' : ''); });
    // first load: the FTDI is the adapter that can arm the node, so start on it
    var sel = document.getElementById('port');
    if (!sel.value || sel.value === '(none)') {
      for (var k = 0; k < ports.length; k++) {
        if (ports[k].ftdi) { sel.selectedIndex = k; break; }
      }
    }
    ftdiPort = '';
    for (var j = 0; j < ports.length; j++) { if (ports[j].ftdi) { ftdiPort = ports[j].name; break; } }
    syncMode();
  });
}

function loadImages(prefer) {
  fetch('/api/flash/images').then(function (r) { return r.json(); }).then(function (d) {
    var imgs = d.images || [];
    if (prefer) { currentImage = prefer; }
    if (currentImage) {
      var known = imgs.filter(function (i) { return i.path === currentImage; })[0];
      if (!known) { currentImage = ''; }
    }
    if (!currentImage) {
      var pick = imgs.filter(function (i) { return i.upload; })[0] ||
                 imgs.filter(function (i) { return /lcdnode-full\.bin$/i.test(i.name); })[0] ||
                 imgs[0];
      currentImage = pick ? pick.path : '';
    }
    var f = imgs.filter(function (i) { return i.path === currentImage; })[0];
    if (f) {
      document.getElementById('upinfo').textContent =
        'will flash: ' + f.name + '   ' + f.size + ' B   ' + (f.upload ? '[uploaded] ' : '[build] ') + f.when;
    } else if (!imgs.length) {
      document.getElementById('upinfo').textContent = 'no image yet - upload a .hex or .bin';
    }
  });
}

function upload() {
  var inp = document.getElementById('file');
  var f = inp.files && inp.files[0];
  if (!f) { document.getElementById('upinfo').textContent = 'choose a .hex or .bin file first'; return; }
  var info = document.getElementById('upinfo');
  if (!/\.(hex|bin)$/i.test(f.name)) { info.textContent = 'only .hex or .bin firmware images'; return; }
  document.getElementById('up').disabled = true;
  info.textContent = 'uploading ' + f.name + ' (' + f.size + ' B) ...';
  var fr = new FileReader();
  fr.onload = function () {
    var b64 = String(fr.result).split(',')[1] || '';
    var body = 'name=' + encodeURIComponent(f.name) + '&data=' + encodeURIComponent(b64);
    fetch('/api/flash/upload', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: body
    }).then(function (r) { return r.json(); }).then(function (d) {
      document.getElementById('up').disabled = false;
      if (!d.ok) { info.textContent = 'upload failed: ' + (d.error || '?'); return; }
      info.textContent = 'ready: ' + d.bin + '   ' + d.size + ' B   ' + d.lo +
                         (d.hi ? ' .. ' + d.hi : '') + (d.records ? '   (' + d.records + ' records)' : '');
      loadImages(d.bin);
      add('uploaded ' + f.name + ' -> ' + d.bin);
    }).catch(function () {
      document.getElementById('up').disabled = false;
      info.textContent = 'no answer from the server';
    });
  };
  fr.readAsDataURL(f);
}

function add(text) {
  var el = document.getElementById('log');
  el.textContent += text + '\n';
  el.scrollTop = el.scrollHeight;
}

function start() {
  var p = document.getElementById('port').value;
  var m = document.getElementById('mode').value;
  if (!currentImage) { add('upload a firmware .hex or .bin first'); return; }
  if ((m === 'com' || m === 'stm32flash') && (!p || p === '(none)')) { add('pick a port first'); return; }
  document.getElementById('go').disabled = true;
  document.getElementById('log').textContent = '';
  from = 0;
  add('method: ' + (m === 'd2xx' ? 'D2XX - BOOT0=RTS, RESET=DTR, armed automatically' : (m === 'stm32flash' ? 'stm32flash on ' + p + ' - armed over D2XX first' : 'COM port ' + p)));
  add('image : ' + currentImage);
  if (m === 'com') { add('>>> set BOOT0 HIGH and press RESET on the board now <<<'); }
  else if (m === 'stm32flash') { add('>>> FTDI arms the chip, then stm32flash owns ' + p + ' - do not open it elsewhere <<<'); }
  else { add('>>> arming the board over D2XX - do not open the port elsewhere <<<'); }
  fetch('/api/flash/start?mode=' + m + '&port=' + encodeURIComponent(p) + '&image=' + encodeURIComponent(currentImage), { method: 'POST' })
    .then(function (r) { return r.json(); })
    .then(function (d) {
      if (!d.ok) { add('cannot start: ' + (d.error || '?')); document.getElementById('go').disabled = false; return; }
      if (d.backend) { add('backend: ' + d.backend); }
      poll();
    })
    .catch(function () { add('no answer from the server'); document.getElementById('go').disabled = false; });
}

function poll() {
  fetch('/api/flash/log?from=' + from).then(function (r) { return r.json(); }).then(function (d) {
    if (d.lines && d.lines.length) { d.lines.forEach(add); from = d.next; }
    if (d.running) { timer = setTimeout(poll, 700); }
    else {
      add('[finished - ' + (d.state || 'done') + ']');
      document.getElementById('go').disabled = false;
      loadPorts();
      loadImages();
    }
  }).catch(function () { timer = setTimeout(poll, 1500); });
}

document.getElementById('mode').onchange = syncMode;
syncMode();
loadPorts();
loadImages();
</script></body></html>
'@
}


function Read-RequestLine($stream) {
    $sr = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
    $line = $sr.ReadLine()
    $hdrs = @{}
    while ($true) {
        $h = $sr.ReadLine()
        if ($null -eq $h -or $h -eq '') { break }
        $ci = $h.IndexOf(':')
        if ($ci -gt 0) { $hdrs[$h.Substring(0, $ci).Trim().ToLower()] = $h.Substring($ci + 1).Trim() }
    }
    # form body (only /login posts one) / node pack (base64)
    $body = ''
    # 8 MB, not 512 KB. A pack with four 4 bpp backgrounds is ~425 KB of bytes and therefore ~567 KB of
    # base64, and the old 524 288-byte cap refused it WITHOUT consuming the request: the socket closed with
    # unread data, the browser saw a reset connection rather than a response, and the designer page could only
    # report its fetch failure as "no /panel/lcd route on this server". Oversized bodies are now drained too,
    # so a client always gets a real answer instead of a dead connection.
    $maxBody = 8388608
    if ($hdrs['content-length']) {
        $n = 0
        if ([int]::TryParse($hdrs['content-length'], [ref]$n) -and $n -gt 0) {
            $want = [Math]::Min($n, $maxBody)
            $buf = New-Object char[] $want
            $read = 0
            while ($read -lt $want) {
                $r = $sr.Read($buf, $read, $want - $read)
                if ($r -le 0) { break }
                $read += $r
            }
            if ($read -gt 0) { $body = -join $buf[0..($read - 1)] }
            $left = $n - $read
            while ($left -gt 0) {
                $skip = [Math]::Min($left, $want)
                $r = $sr.Read($buf, 0, $skip)
                if ($r -le 0) { break }
                $left -= $r
            }
        }
    }
    # kept in script scope because the handler is single-threaded (accept -> serve -> close),
    # and Invoke-Route needs the headers / body for the access gate and /login
    $script:LastHeaders = $hdrs
    $script:LastBody    = $body
    $script:LastMethod  = if ($line -match '^([A-Z]+)\s') { $matches[1] } else { 'GET' }
    # who is asking: a browser on this PC (no proxy headers) or the outside world through the
    # tunnel / the cPanel proxy (X-Forwarded-*, or Cloudflare's CF-Connecting-IP)?
    $script:GzipOk = [bool]($hdrs['accept-encoding'] -match 'gzip')
    $script:ViaWeb = [bool]($WebMode -or $hdrs['x-forwarded-proto'] -or $hdrs['x-forwarded-host'] -or
                             $hdrs['cf-connecting-ip'] -or $hdrs['cf-ray'])
    return $line
}

function Send-Redirect($stream, [string]$location, [string]$extra) {
    $head = "HTTP/1.1 302 Found`r`nLocation: $location`r`n$extra" +
            "Content-Length: 0`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length)
    $stream.Flush()
}

function Get-LoginPage([string]$err) {
    $html = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Cognika iCAN - sign in</title>
<style>
 body{background:#11151a;color:#e6e6e6;font:14px system-ui,"Segoe UI",Arial;margin:0;
      display:flex;align-items:center;justify-content:center;height:100vh}
 form{background:#1e2329;border:1px solid #33475e;border-radius:10px;padding:22px;min-width:300px}
 h1{font-size:16px;margin:0 0 4px}
 .sub{font-size:12px;color:#7f95a8;margin-bottom:14px}
 label{display:block;font-size:12px;color:#9fb4c8;margin:10px 0 4px}
 input{width:100%;padding:8px;background:#11151a;border:1px solid #2c343d;color:#e6e6e6;
       border-radius:6px;box-sizing:border-box}
 button{margin-top:16px;width:100%;padding:9px;background:#2f6feb;color:#fff;border:0;
        border-radius:6px;cursor:pointer;font-size:14px}
 .err{color:#ffb4b4;font-size:12px;min-height:16px;margin-top:10px}
</style></head><body>
<form method="post" action="/login">
  <h1>Cognika iCAN</h1>
  <div class="sub">remote access to the dongle GUI</div>
  <label>User</label><input name="u" autocomplete="username" autofocus>
  <label>Password</label><input name="p" type="password" autocomplete="current-password">
  <button type="submit">Sign in</button>
  <div class="err">{{ERR}}</div>
</form></body></html>
'@
    return $html.Replace('{{ERR}}', $err)
}

function Invoke-Route($stream, [string]$requestLine) {
    # --- access gate: login page + session cookie (no browser credential dialog) ---
    if ($script:AuthUser) {
        $p0 = '/'
        if ($requestLine -and $requestLine -match '^[A-Z]+\s+(\S+)') { $p0 = ($matches[1] -split '\?')[0] }
        if ($p0 -ne '/login' -and $p0 -ne '/logout' -and $p0 -ne '/favicon.ico') {
            $hdr = $script:LastHeaders
            $okAuth = $false
            # 1. session cookie issued by the login form
            if ($hdr -and $hdr['cookie'] -match '(?:^|;\s*)ican=([0-9a-f]{16,})') {
                $tok = $matches[1]
                if ($script:Sess.ContainsKey($tok)) {
                    if ($script:Sess[$tok] -gt (Get-Date)) { $okAuth = $true }
                    else { $script:Sess.Remove($tok) }
                }
            }
            # 2. HTTP Basic is still accepted, for curl / scripts
            if (-not $okAuth -and $hdr -and $hdr['authorization'] -match '^Basic\s+(\S+)') {
                try {
                    $plain = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($matches[1]))
                    if ($plain -ceq ($script:AuthUser + ':' + $script:AuthPass)) { $okAuth = $true }
                } catch { }
            }
            if (-not $okAuth) {
                if ($p0 -like '/api/*') {
                    Send-Json $stream @{ ok = $false; error = 'not signed in'; login = '/login' }
                } else {
                    Send-Redirect $stream '/login' ''
                }
                return
            }
        }
    }
    $path = '/'
    if ($requestLine -and $requestLine -match '^[A-Z]+\s+(\S+)') { $path = $matches[1] }
    $query = ''
    $qi = $path.IndexOf('?')
    if ($qi -ge 0) { $query = $path.Substring($qi + 1); $path = $path.Substring(0, $qi) }
    if ($path -eq '/favicon.ico') { Send-Text $stream '204 No Content' 'text/plain' ''; return }

    switch ($path) {
        '/' {
            $html = $script:Html
            if ($script:ViaWeb) {
                # tell the page it is behind a proxy: it then keeps the link warm and is more
                # patient with retries (the tunnel drops idle streams and the next call waits)
                $html = $html.Replace('<head><meta charset="utf-8">',
                                      '<head><meta charset="utf-8"><script>window.ICAN_WEB=1;</script>')
            }
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' $html; return
        }

        '/api/health' {
            # tiny answer: the page's keep-alive uses it, and /gui/__ping can use it too.
            # No serial traffic, so it is always fast even while the board is busy.
            Send-Json $stream @{
                ok    = $true
                when  = (Get-Date).ToString('HH:mm:ss')
                web   = $script:ViaWeb
                gzip  = $script:GzipOk
                ident = $script:Identity
            }
            return
        }

        '/login' {
            # a real form, so nobody ever sees the browser's credential dialog
            if ($script:LastMethod -eq 'POST') {
                $u = ''; $pw = ''
                foreach ($kv in ($script:LastBody -split '&')) {
                    $i = $kv.IndexOf('=')
                    if ($i -lt 1) { continue }
                    $k = $kv.Substring(0, $i)
                    $v = [Uri]::UnescapeDataString(($kv.Substring($i + 1) -replace '\+', ' '))
                    if ($k -eq 'u') { $u = $v } elseif ($k -eq 'p') { $pw = $v }
                }
                if ($u -ceq $script:AuthUser -and $pw -ceq $script:AuthPass) {
                    $tok = [guid]::NewGuid().ToString('N')
                    $script:Sess[$tok] = (Get-Date).AddHours(12)
                    $secure = ''
                    if ($script:LastHeaders['x-forwarded-proto'] -eq 'https') { $secure = '; Secure' }
                    Send-Redirect $stream '/' ("Set-Cookie: ican=$tok; Path=/; HttpOnly; SameSite=Lax" + $secure + "`r`n")
                } else {
                    Send-Text $stream '200 OK' 'text/html; charset=utf-8' (Get-LoginPage 'wrong user or password')
                }
            } else {
                Send-Text $stream '200 OK' 'text/html; charset=utf-8' (Get-LoginPage '')
            }
            return
        }

        '/logout' {
            if ($script:LastHeaders['cookie'] -match '(?:^|;\s*)ican=([0-9a-f]{16,})') { $script:Sess.Remove($matches[1]) }
            Send-Redirect $stream '/login' ("Set-Cookie: ican=; Path=/; Max-Age=0`r`n")
            return
        }

        '/api/status' {
            Drain-Can | Out-Null; Update-CanIds
            Send-Json $stream @{
                identity   = $script:Identity
                port       = $(if ($script:Board) { $script:BoardName } else { '' })
                serialPort = $script:BoardPort
                serialErr  = $script:BoardErr
                baud       = $Baud
                dongle     = $(if ($script:DongleSp) { $Dongle } else { '' })
                canTotal   = $script:CanTotal
                canIds     = $script:CanIds.Count
                fields     = $script:Defs.Count
                enums      = $script:Enums.Count
                paramsWhen = $script:ParamsWhen
                varsWhen   = $script:VarsWhen
            }
            return
        }

        '/api/connect' {
            # via=dongle: reach the iCAN through the dongle's own UART bridge (no RS232 cable)
            if ($query -match 'via=dongle') {
                $script:BoardVia  = 'dongle'
                $script:BoardPort = ''
            } elseif ($query -match 'via=net') {
                $script:BoardVia  = 'net'
                $script:BoardPort = ''
                if ($query -match 'ip=([0-9.]+)')     { $script:NetIp   = $matches[1] }
                if ($query -match 'wport=(\d+)')      { $script:NetPort = [int]$matches[1] }
            } elseif ($query -match 'via=serial') {
                $script:BoardVia = 'serial'
            }
            if ($script:BoardVia -ne 'dongle') {
                if ($query -match 'port=([A-Za-z0-9]+)') { $script:BoardPort = $matches[1] }
                else {
                    $found = Find-Board
                    if ($found) { $script:BoardPort = $found }
                }
            }
            # a transport change must drop the previous link: otherwise Get-BoardLink returns the
            # existing one immediately and the requested transport is never opened
            if ($query -match 'via=') { Close-Board }
            $ok = Get-BoardLink
            if ($ok) {
                # a live link invalidates both snapshots: force a fresh read next time
                $script:ParamsBuf = $null
                $script:VarsBuf = $null
                $script:ParamsBad = 0
                $script:VarsBad = 0
            }
            Drain-Can | Out-Null; Update-CanIds
            Send-Json $stream @{ ok = $ok; identity = $script:Identity; port = $script:BoardName; error = $script:BoardErr }
            return
        }

        '/api/disconnect' {
            Close-Board
            $script:BoardPort = ''
            Send-Json $stream @{ ok = $true }
            return
        }

        '/api/live' {
            Drain-Can | Out-Null; Update-CanIds
            if (-not (Get-BoardLink)) {
                # serial gone: the live view falls back to what the CAN bus shows
                Send-Json $stream @{ canOnly = $true; error = $script:BoardErr; rows = (Get-CanIdRows) }
                return
            }
            $rows = Get-LiveRows
            Send-Json $stream @{ rows = $rows }
            return
        }

        '/api/wifi' {
            # dongle WiFi provisioning: /api/wifi?ssid=..&pass=..  (empty query = status only)
            $r = @{ ok = $false; state = ''; ip = ''; port = 8089; ssid = '' }
            if (-not $script:DongleSp) { $r.error = 'the dongle port is not open'; Send-Json $stream $r; return }

            function DK([string]$cmd, [int]$ms = 500) {
                try { $script:DongleSp.DiscardInBuffer() } catch { }
                try { $script:DongleSp.Write($cmd) } catch { }
                Start-Sleep -Milliseconds $ms
                try { return ([string]$script:DongleSp.ReadExisting()) } catch { return '' }
            }
            function HexB([string]$s) {
                -join ([Text.Encoding]::ASCII.GetBytes($s) | ForEach-Object { $_.ToString('X2') })
            }

            # SLCAN commands are only parsed outside bridge mode
            if ($script:DongleBridge) {
                try { $script:DongleSp.Write([string][char]27 + "b`r") } catch { }
                Start-Sleep -Milliseconds 450
                $script:DongleBridge = $false
            }
            if ($script:BoardVia -eq 'dongle') { $script:Board = $null }

            if ($query -match 'ssid=([^&]*)') {
                $s = [Uri]::UnescapeDataString($matches[1])
                $null = DK ("WS" + (HexB $s) + "`r") 400
                if ($query -match 'pass=([^&]*)') {
                    $p = [Uri]::UnescapeDataString($matches[2])
                    if ($p) { $null = DK ("WP" + (HexB $p) + "`r") 400 }
                }
                $null = DK "WC`r" 900
                $until = (Get-Date).AddSeconds(20)
                while ((Get-Date) -lt $until) {
                    $st = (DK "W?`r" 500) -replace "`r|`n", ' '
                    if ($st -match 'W(\S+?),([0-9.]+|-),(\d+),(\S*)') {
                        $r.state = $matches[1]; $r.ip = $matches[2]
                        $r.port  = [int]$matches[3]; $r.ssid = $matches[4]
                    }
                    if ($r.state -eq 'up') { break }
                    Start-Sleep -Milliseconds 700
                }
                $r.ok = ($r.state -eq 'up')
                if ($r.ok) { $script:NetIp = $r.ip; $script:NetPort = [int]$r.port }   # remember for via=net
                if ($r.ok) {
                    # persist it: after a server restart the WiFi transport must work without
                    # provisioning the dongle again
                    try { Set-Content -LiteralPath (Join-Path $script:OutDir 'ican-wifi.txt') -Value $r.ip -Encoding ASCII } catch { }
                }
            } else {
                $st = (DK "W?`r" 600) -replace "`r|`n", ' '
                if ($st -match 'W(\S+?),([0-9.]+|-),(\d+),(\S*)') {
                    $r.state = $matches[1]; $r.ip = $matches[2]
                    $r.port  = [int]$matches[3]; $r.ssid = $matches[4]
                } else { $r.error = ('no answer to W? : ' + $st.Trim()) }
                $r.ok = ($r.state -eq 'up')
            }
            Send-Json $stream $r
            return
        }

        '/api/write' {
            # write one parameter: /api/write?name=ZARDE&value=0.018   (verified frame: 8 0 AH AL D CS)
            $r = @{ ok = $false; sent = 0; bytes = 0 }
            if ($script:ReadOnly) { $r.error = 'writes disabled on this link (started with -ReadOnly)'; Send-Json $stream $r; return }
            if (-not (Get-BoardLink)) { $r.error = $script:BoardErr; Send-Json $stream $r; return }
            if ($query -notmatch 'name=([^&]+)')  { $r.error = 'give name=';  Send-Json $stream $r; return }
            $nm = [Uri]::UnescapeDataString($matches[1])
            if ($query -notmatch 'value=([^&]+)') { $r.error = 'give value='; Send-Json $stream $r; return }
            $val = ([Uri]::UnescapeDataString($matches[1])).Trim()   # group 1: the regex above has one group

            $def = @($script:Defs | Where-Object { $_.Region -eq 'Parametres' -and $_.Name -ieq $nm }) | Select-Object -First 1
            if (-not $def) { $r.error = 'unknown parameter ' + $nm; Send-Json $stream $r; return }
            if ([int]$def.Addr -ge 0x800) { $r.error = 'outside the writable parameter area'; Send-Json $stream $r; return }

            $bits = [math]::Max(1, [int]$def.Bits)
            if ($bits -gt 32) { $bits = 32 }
            if (($bits % 8) -ne 0) { $r.error = 'field is not a whole number of bytes'; Send-Json $stream $r; return }

            $n = $null
            if ($val -match '^0[xX]([0-9A-Fa-f]+)$') {
                $n = [int64][Convert]::ToInt64($matches[1], 16)
            } else {
                $d = 0.0
                # parse with the invariant culture and accept both separators: a French locale
                # rejects "0.019" and the value was silently reported as "not a number"
                $num = $val -replace ',', '.'
                if ([double]::TryParse($num, [System.Globalization.NumberStyles]::Float,
                                       [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
                    if ([int]$def.Decimals -gt 0) { $n = [int64][math]::Round($d * [math]::Pow(10, [int]$def.Decimals)) }
                    else { $n = [int64]$d }
                }
            }
            if ($null -eq $n) { $r.error = ('not a number: [' + $val + ']'); Send-Json $stream $r; return }
            if ($n -lt 0 -or $n -ge ([int64]1 -shl $bits)) { $r.error = 'value does not fit the field'; Send-Json $stream $r; return }

            $bytes = [int]($bits / 8)
            for ($i = 0; $i -lt $bytes; $i++) {
                $b  = [int](($n -shr (8 * $i)) -band 0xFF)
                $a  = [int]$def.Addr + $i
                $cs = ($a + $b) -band 0xFF
                Send-Frame ('80' + $a.ToString('X4') + $b.ToString('X2') + $cs.ToString('X2'))
                if ((Read-Frame 900).Trim() -eq '0') { $r.sent++ }
            }
            $r.bytes = $bytes
            $r.raw   = $n
            $r.addr  = ('0x{0:X5}' -f [int]$def.Addr)
            $r.ok    = ($r.sent -eq $bytes)
            if (-not $r.ok) { $r.error = ('only {0} of {1} byte(s) accepted - check the frame format' -f $r.sent, $bytes) }
            Send-Json $stream $r
            return
        }

        '/api/canids' {
            Drain-Can | Out-Null; Update-CanIds
            Send-Json $stream @{ total = $script:CanTotal; rows = (Get-CanIdRows) }
            return
        }

        '/api/cantrace' {
            # Payload changes with wall-clock time: ?since=N returns only what is newer than N,
            # so a poller can follow the bus idly. This is how a button press is labelled.
            $since = 0
            $mm = [regex]::Match($query, 'since=(\d+)')
            if ($mm.Success) { $since = [int]$mm.Groups[1].Value }
            Drain-Can | Out-Null
            $rows = New-Object 'System.Collections.Generic.List[object]'
            foreach ($r in $script:CanTrace) { if ($r.n -gt $since) { $rows.Add($r) } }
            Send-Json $stream @{ total = $script:CanTraceN; since = $since; rows = $rows }
            return
        }

        '/api/monitor' {
            # The lift display: drains the CAN socket (so polling it also keeps the bus alive) and
            # answers with the decoded snapshot only - small enough to follow at 1 s over a tunnel.
            Drain-Can | Out-Null
            Send-Json $stream (Get-LiftState)
            return
        }

        '/panel/lcd/mode' {
            # Which design the node paints: 0 Cabin H, 1 Cabin V, 2 Landing H, 3 Landing V.
            # This is the designer's design selector. It only sends APPLY_MODE, so it works while the node is
            # running - no reset, no re-upload, no pack needed - and it follows the transport switch:
            #   ?via=uart&port=COM5 -> OP_APPLY on the PROGRAM lead
            #   ?via=can            -> OP_APPLY on 0x2A0 over the WiFi SLCAN dongle (V2.38)
            $com = 'COM5'
            if ($query -match 'port=([A-Za-z0-9]+)') { $com = $matches[1].ToUpper() }
            $via = 'uart'
            if ($query -match 'via=(\w+)') { $via = $matches[1].ToLower() }
            $m = -1
            if ($query -match 'mode=([0-3])') { $m = [int]$matches[1] }
            if ($m -lt 0) { Send-Json $stream @{ ok = $false; error = 'mode=0..3 required' }; return }

            if ($via -eq 'can') {
                $r = Set-LcdModeCan $m
            } else {
                try { Close-Board } catch { }
                $r = Set-LcdMode $com $m
                $r | Add-Member -NotePropertyName port -NotePropertyValue $com -Force
            }
            Send-Json $stream $r
            return
        }

        '/panel/lcd/log' {
            # The designer polls this every 700 ms while its POST /panel/lcd is still blocked, to show the
            # sender's own lines - above all "obj N: X B sent, END -> ACK (committed)", which is the only
            # per-object proof the person at the bench gets before the run ends.
            # THIS ROUTE DID NOT EXIST. The page's poller 404'd silently (`.catch(function () {})`), so the
            # designer showed nothing at all during a multi-minute upload: "the GUI does not show the ACK
            # during upload" - while tools\lcd-upload-uart.ps1 had been appending every object to
            # tools\out\lcd-upload.txt all along ("$liveLog", written for exactly this purpose).
            $live = Join-Path $script:OutDir 'lcd-upload.txt'
            $text = ''
            $age  = -1
            if (Test-Path -LiteralPath $live) {
                try {
                    $text = [IO.File]::ReadAllText($live)
                    $age  = [int]((Get-Date) - (Get-Item -LiteralPath $live).LastWriteTime).TotalMilliseconds
                } catch { $text = '' }
            }
            Send-Json $stream @{ ok = $true; file = $live; ageMs = $age; text = $text }
            return
        }

        '/panel/lcd/verify' {
            # The designer's verify button: PING -> IDENT with no upload. The page already called this; the
            # route was missing, so it always fell back to "this server has no /panel/lcd/verify route".
            $com = 'COM5'
            if ($query -match 'port=([A-Za-z0-9]+)') { $com = $matches[1].ToUpper() }
            try { Close-Board } catch { }
            $ident = $null
            try { $ident = Get-LcdIdent $com } catch { }
            if (-not $ident) { $ident = @{ ok = $false; error = ('no answer on ' + $com) } }
            Send-Json $stream $ident
            return
        }

        '/panel/lcd' {
            # The designer's two send buttons. One PK01 pack, two carriers (docs\lcd-node-protocol.md):
            #   ?via=uart&port=COM5 -> tools\lcd-upload-uart.ps1, 2 Mbaud, the PROGRAM header
            #   ?via=can            -> tools\lcd-upload.js    , dongle SLCAN TCP 8090
            # Each runs as a child process: both block for hundreds of ms and own their port/socket,
            # and one implementation of the upload state machine per carrier is one thing to keep right.
            if ($script:LastMethod -ne 'POST') { Send-Json $stream @{ ok = $false; error = 'POST only' }; return }
            $body = ''
            if ($script:LastBody) { $body = $script:LastBody.Trim() }
            if (-not $body) { Send-Json $stream @{ ok = $false; error = 'empty body (base64 of the PK01 pack expected)' }; return }
            $bytes = $null
            try { $bytes = [Convert]::FromBase64String($body) } catch { }
            # PK01 and PK02 are both accepted. PK02 carries a u32 object length, which is what lets an object
            # above 64 KB exist at all (the 4 bpp background); rejecting it here is why "send to node" did
            # nothing at all after the designer started emitting PK02.
            $magic = ''
            if ($bytes -and $bytes.Length -ge 6) { $magic = [Text.Encoding]::ASCII.GetString($bytes, 0, 4) }
            if (-not $bytes -or $bytes.Length -lt 6 -or ($magic -ne 'PK01' -and $magic -ne 'PK02')) {
                Send-Json $stream @{ ok = $false; error = ('body is not a PK01/PK02 pack (magic "' + $magic + '")') }; return
            }
            $via = 'can'
            if ($query -match 'via=(\w+)') { $via = $matches[1].ToLower() }
            $tmp = Join-Path $script:OutDir ('lcd-pack-' + (Get-Date -Format 'HHmmss') + '.bin')
            [IO.File]::WriteAllBytes($tmp, $bytes)

            if ($via -eq 'uart') {
                $com = 'COM5'
                if ($query -match 'port=([A-Za-z0-9]+)') { $com = $matches[1].ToUpper() }
                $ps1 = Join-Path $script:NodeDir 'tools\lcd-upload-uart.ps1'
                if (-not (Test-Path -LiteralPath $ps1)) { Send-Json $stream @{ ok = $false; error = 'lcd-upload-uart.ps1 missing' }; return }
                # A COM port is exclusive and this server keeps a board handle open on the same lead (the
                # panel page and the LCD tools share it). The sender could only fail with "Access to the port
                # 'COM5' is denied" - which the designer showed as a send failure right after a verify that
                # had just worked. Same release as the flash route: close our handle, then wait until Windows
                # really lets go before starting the child.
                try { Close-Board } catch { }
                for ($t = 0; $t -lt 20; $t++) {
                    $free = $true
                    $probe = $null
                    try {
                        $probe = New-Object System.IO.Ports.SerialPort($com, 115200, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
                        $probe.Open()
                    } catch { $free = $false }
                    finally { if ($probe) { try { $probe.Close(); $probe.Dispose() } catch { } } }
                    if ($free) { break }
                    Start-Sleep -Milliseconds 250
                }
                $json = $tmp + '.json'
                # No stdout redirection for the serial sender: its whole report is the JSON file,
                # and a redirected pipe is what made the wait hang (see Wait-Child).
                $ch = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
                          '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ps1,
                          '-File', $tmp, '-Port', $com, '-OutFile', $json)
                # 180 s, not 90: the sender now waits up to 20 s for the first PING (a node that was just
                # reset does not parse frames for ~14 s - PROTO_Init runs after the boot beacon), the pack
                # itself is ~47 s of wire time at 115 200, and a long object can need one retry after a NAK 3.
                # The old 90 s limit killed senders that were still working and reported the port as busy.
                # 600 s because a pack with four 4 bpp backgrounds is 425 KB, i.e. ~640 KB on the wire and
                # ~60 s at 115 200 - plus the PING wait and any retry, 180 s was still too tight.
                # 600 s was still a wall, and this is the "limitation on file size" that was felt: a pack with
                # two 24-bit backgrounds is 2.5 MB and this sender moves ~5.5 KB/s (the host waits for an ack
                # every 288 B), i.e. ~460 s - past the old limit with nothing wrong, killed mid-object and
                # reported as a busy port (with a message that still said "90 s"). The budget now scales with
                # the pack: bytes/4000 + 180 s, never under 600 s, never over an hour.
                $budget = [int]([Math]::Min(3600, [Math]::Max(600, ($bytes.Length / 4000) + 180)))
                $finished = Wait-Child $ch ($budget * 1000)
                $r = @{ ok = $false; via = 'uart'; port = $com; bytes = $bytes.Length; error = 'the sender produced no report' }
                if (Test-Path -LiteralPath $json) {
                    try { $r = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json } catch { }
                }
                elseif (-not $finished) {
                    $r.error = ('the sender was still running after ' + $budget + ' s and was killed - is ' + $com + ' held by another program? (a 2.5 MB pack needs ~460 s at this pacing; the per-object log is in tools\out\lcd-upload.txt)')
                }
                # Verify what the NODE says, not what the sender claims: PING -> IDENT carries the
                # objects present, the map row count and the active mode. "The tool said OK" was exactly
                # how a run that stored six objects could still be reported as an empty node.
                try {
                    $ident = Get-LcdIdent $com
                    $r | Add-Member -NotePropertyName ident -NotePropertyValue $ident -Force
                    # If every object was ACKed but the node still reports none stored, the transfer
                    # worked and the STORE did not - say so instead of showing a green result.
                    if ($ident -and $ident.ok -and $ident.objects -eq 0) {
                        $r.ok = $false
                        $r.error = 'transferred, but the node reports no stored objects - the firmware predates the store_refresh() fix'
                    }
                    # "objects present" and "map present" are different questions, and only the second one
                    # decides whether anything can be drawn: a pack whose MAP1 did not commit stores fonts and
                    # layouts (objects = 0x03) with 0 map rows, and the node then renders nothing while every
                    # object reported ACK. That exact case must not show up here as a green result.
                    if ($ident -and $ident.ok -and $ident.maps -lt 1) {
                        $r.ok = $false
                        $r.error = 'the pack was acknowledged but the node reports 0 map rows - MAP1 did not commit, so the renderer has nothing to draw'
                    }
                } catch { }
                Send-Json $stream $r
                return
            }

            # CAN: the SLCAN socket takes one client, and that client is us -> hand it over first
            if (-not $script:NetIp) {
                Send-Json $stream @{ ok = $false; via = 'can'; bytes = $bytes.Length
                                     error = 'no dongle address saved: the CAN carrier needs the WiFi dongle (setup on the WiFi tab) - use send over serial for the PROGRAM header' }
                return
            }
            # Probe first: without this an unreachable dongle costs ~21 s of TCP SYN timeout inside
            # node, and the person who clicked just sees a dead button.
            $probe = $false
            try {
                $tc = New-Object Net.Sockets.TcpClient
                $ar = $tc.BeginConnect($script:NetIp, 8090, $null, $null)
                if ($ar.AsyncWaitHandle.WaitOne(1500)) { $tc.EndConnect($ar); $probe = $true }
                $tc.Close()
            } catch { }
            if (-not $probe) {
                Send-Json $stream @{ ok = $false; via = 'can'; host = $script:NetIp; bytes = $bytes.Length
                                     error = ('no answer from the dongle on ' + $script:NetIp + ':8090 within 1.5 s - it is off or off the network; the serial path needs no dongle') }
                return
            }
            if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
            if ($script:CanClient) { try { $script:CanClient.Close() } catch { }; $script:CanClient = $null }
            $js = Join-Path $script:NodeDir 'tools\lcd-upload.js'
            if (-not (Test-Path -LiteralPath $js)) { Send-Json $stream @{ ok = $false; error = 'lcd-upload.js missing' }; return }
            $clog = $tmp + '.log'
            $ch = Start-Process node -WindowStyle Hidden -PassThru -ArgumentList @($js, $tmp, '--host', $script:NetIp, '--port', '8090') `
                      -RedirectStandardOutput $clog -RedirectStandardError ($tmp + '.err')
            $finished = Wait-Child $ch 90000
            $ok = ($finished -and $ch.HasExited -and $ch.ExitCode -eq 0)
            # [string] on every line: Get-Content objects carry PSPath/PSDrive metadata, and
            # ConvertTo-Json -Depth 6 turned 5 log lines into a 14 MB response.
            $lines = @()
            if (Test-Path -LiteralPath $clog) {
                $lines = @(Get-Content -LiteralPath $clog -TotalCount 40 | ForEach-Object { [string]$_ })
            }
            Send-Json $stream @{ ok = $ok; via = 'can'; host = $script:NetIp; bytes = $bytes.Length
                                 error = $(if ($ok) { '' } elseif (-not $finished) { 'the upload was still running after 90 s and was killed' }
                                           else { 'upload failed - is the dongle answering on ' + $script:NetIp + ':8090 ?' })
                                 log = $lines }
            return
        }

        '/panel/lcd/log' {
            # Live tail of the serial sender's own log. POST /panel/lcd blocks for the whole transfer, so
            # without this the page had nothing to show until it finished (and the header one-liner was
            # overwritten by everything else) - "send to node" looked dead for 10-30 s.
            $p = Join-Path $script:OutDir 'lcd-upload.txt'
            $t = ''
            if (Test-Path -LiteralPath $p) {
                try { $t = (Get-Content -LiteralPath $p -Raw -ErrorAction Stop) } catch { $t = '' }
                if ($t -and $t.Length -gt 4000) { $t = $t.Substring($t.Length - 4000) }
            }
            Send-Json $stream @{ ok = $true; text = $t }
            return
        }

        '/panel/lcd/verify' {
            # "Are the graphics really in there?" - PING -> IDENT on the PROGRAM lead, nothing is written.
            # The designer shows objects / map rows / mode from here, so the verdict comes from the node
            # rather than from the sender's own log. RTS is left alone on purpose: it is BOOT0 on this
            # lead, and holding it high puts the MCU in the ROM loader (a node that looks deaf).
            $com = 'COM5'
            if ($query -match 'port=([A-Za-z0-9]+)') { $com = $matches[1].ToUpper() }
            $ident = Get-LcdIdent $com
            if (-not $ident -or -not $ident.ok) {
                # Nothing answered. The node is most likely parked in the ST ROM loader: ftdi-flash.ps1 leaves
                # the adapter's lines in the loader position and FT_Close() glitches them, and a reset in that
                # state starts the loader, which never answers a PING at any application baud. Run the vendor's
                # own "start the application" sequence (BOOT0 low + RESET pulse, ftdi-boot.ps1) and ask once
                # more - the "reset + PING" wording in the page's log was a promise this did not keep.
                $bootTool = Join-Path $script:NodeDir 'tools\ftdi-boot.ps1'
                if (Test-Path -LiteralPath $bootTool) {
                    try { Close-Board } catch { }          # a D2XX handle and our COM handle exclude each other
                    Start-Sleep -Milliseconds 250
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $bootTool -Mode app *> $null
                    Start-Sleep -Milliseconds 1200
                    $ident = Get-LcdIdent $com
                    if ($ident) { $ident | Add-Member -NotePropertyName booted -NotePropertyValue $true -Force }
                }
            }
            if (-not $ident) {
                Send-Json $stream @{ ok = $false; port = $com; error = 'the node did not answer PING' }
                return
            }
            $ident | Add-Member -NotePropertyName port -NotePropertyValue $com -Force
            Send-Json $stream $ident
            return
        }

        '/flash' {
            # the node-flashing page: pick a port and an image, it runs tools\lcd-flash-romloader.ps1
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' (Get-FlashPage)
            return
        }

        '/canlab' {
            # watch the CAN bus + PING the LCD node, no command line needed
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' (Get-CanLabPage)
            return
        }

        '/api/canlab' {
            try {
                Lab-Drain 200
                # .ToArray() and not the List itself: ConvertTo-Json in PS 5.1 throws
                # "Argument types do not match" when a generic List sits inside the hashtable.
                $map = Get-CanLabNodes
                Send-Json $stream @{ ok = $true; ip = $map.ip; port = 8090
                                     total = $map.total; calls = $map.calls; answers = $map.answers
                                     floor = $map.floor; ids = @($map.ids)
                                     lampsUp = @($map.lampsUp); lampsDown = @($map.lampsDown)
                                     landing = @($map.landing)
                                     lines = @($script:Lab.ToArray()) }
            } catch {
                # Never leave the page with a dropped connection: say what broke, where.
                Send-Json $stream @{ ok = $false; error = $_.Exception.Message
                                     where = ('icangui-web.ps1:' + $_.InvocationInfo.ScriptLineNumber)
                                     lines = @() }
            }
            return
        }

        '/api/canlab/ping' {
            Send-Json $stream (Lab-Ping 1800)
            return
        }

        '/api/flash/ports' {
            $plist = @()
            $k = 'HKLM:\HARDWARE\DEVICEMAP\SERIALCOMM'
            if (Test-Path $k) {
                $pp = Get-ItemProperty $k
                foreach ($n in $pp.PSObject.Properties.Name) {
                    if ($n -notlike 'PS*') { $plist += $pp.$n }
                }
            }
            # Which of those is the FTDI bridge? That is the one adapter whose BOOT0/RESET the D2XX
            # method can drive, so the page marks it and picks it by default.
            $ftdi = @()
            foreach ($d in (Get-PnpDevice -Class Ports -ErrorAction SilentlyContinue)) {
                if ($d.InstanceId -like 'FTDIBUS*' -and $d.FriendlyName -match '\((COM\d+)\)') { $ftdi += $matches[1] }
            }
            # the FTDI first, then the rest in registry order
            $out = @()
            foreach ($p in ($plist | Where-Object { $ftdi -contains $_ })) { $out += [pscustomobject]@{ name = $p; ftdi = $true } }
            foreach ($p in ($plist | Where-Object { $ftdi -notcontains $_ })) { $out += [pscustomobject]@{ name = $p; ftdi = $false } }
            Send-Json $stream @{ ok = $true; ports = $out }
            return
        }

        '/api/flash/images' {
            # Everything the flasher can program: the build outputs plus whatever was uploaded from
            # this page (an uploaded .hex is flattened to .bin by /api/flash/upload, so only .bin
            # appears here - a .bin is exactly what tools\ftdi-flash.ps1 writes).
            $imgs = @()
            $dirs = @(
                @{ p = (Join-Path $script:NodeDir 'firmware\out');      up = $false },
                @{ p = (Join-Path $script:NodeDir 'firmware\app\out');  up = $false },
                @{ p = (Join-Path $script:NodeDir 'firmware\boot\out'); up = $false },
                @{ p = $script:UploadDir;                               up = $true  }
            )
            foreach ($d in $dirs) {
                Get-ChildItem -LiteralPath $d.p -Filter *.bin -ErrorAction SilentlyContinue | ForEach-Object {
                    $imgs += [pscustomobject]@{
                        path   = $_.FullName
                        name   = $_.Name
                        size   = $_.Length
                        when   = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                        upload = $d.up
                    }
                }
            }
            # uploaded images first: they are the ones the operator just added
            $imgs = @($imgs | Sort-Object -Property @{ Expression = 'upload'; Descending = $true },
                                                    @{ Expression = 'when';   Descending = $true })
            Send-Json $stream @{ ok = $true; images = $imgs }
            return
        }

        '/api/flash/upload' {
            # POST name=<file name>&data=<base64 of the file>
            # Stores the file in UploadDir and, for a .hex, flattens it to .bin with the strict
            # converter (checksums, overlapping records and the 0x08000000 base are all checked there).
            # Answer: { ok, bin, hex, size, lo, hi, records }
            if ($script:ReadOnly) { Send-Json $stream @{ ok = $false; error = 'server started with -ReadOnly' }; return }
            if ($script:LastMethod -ne 'POST') { Send-Json $stream @{ ok = $false; error = 'POST only' }; return }

            $fname = ''
            $b64 = ''
            foreach ($kv in ($script:LastBody -split '&')) {
                $i = $kv.IndexOf('=')
                if ($i -le 0) { continue }
                $k = $kv.Substring(0, $i)
                $v = [Uri]::UnescapeDataString(($kv.Substring($i + 1) -replace '\+', ' '))
                if ($k -eq 'name') { $fname = $v }
                elseif ($k -eq 'data') { $b64 = [Uri]::UnescapeDataString($kv.Substring($i + 1)) }   # %2B/%2F/%3D back to +/=/=
            }
            if (-not $fname) { Send-Json $stream @{ ok = $false; error = 'name is missing' }; return }
            if (-not $b64) { Send-Json $stream @{ ok = $false; error = 'data is missing' }; return }

            # only a plain file name: no directories, no traversal, a known extension
            $fname = [System.IO.Path]::GetFileName($fname)
            $fname = ($fname -replace '[^A-Za-z0-9._-]', '_')
            $ext = [System.IO.Path]::GetExtension($fname).ToLower()
            if ($ext -ne '.hex' -and $ext -ne '.bin') {
                Send-Json $stream @{ ok = $false; error = 'only .hex or .bin firmware images are accepted' }; return
            }
            if (-not (Test-Path -LiteralPath $script:UploadDir)) {
                New-Item -ItemType Directory -Path $script:UploadDir -Force | Out-Null
            }

            $raw = $null
            try { $raw = [Convert]::FromBase64String(($b64 -replace ' ', '+')) }
            catch { Send-Json $stream @{ ok = $false; error = 'the upload is not valid base64' }; return }
            if ($raw.Length -lt 16) { Send-Json $stream @{ ok = $false; error = 'the file is empty' }; return }
            if ($raw.Length -gt 262144) { Send-Json $stream @{ ok = $false; error = 'larger than 256 KB' }; return }

            $dest = Join-Path $script:UploadDir $fname
            [System.IO.File]::WriteAllBytes($dest, $raw)

            $bin = $dest
            $info = $null
            if ($ext -eq '.hex') {
                if (-not (Test-Path -LiteralPath $script:HexTool)) {
                    Send-Json $stream @{ ok = $false; error = 'hex-to-bin.ps1 missing, cannot convert' }; return
                }
                $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:HexTool -Hex $dest 2>&1
                $line = (@($out) | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1)
                if (-not $line) { Send-Json $stream @{ ok = $false; error = 'the converter said nothing' }; return }
                try { $info = $line | ConvertFrom-Json } catch { Send-Json $stream @{ ok = $false; error = 'the converter answer was not JSON' }; return }
                if (-not $info.ok) { Send-Json $stream @{ ok = $false; error = $info.error }; return }
                $bin = $info.bin
            }

            $sz = (Get-Item -LiteralPath $bin).Length
            Send-Json $stream @{
                ok      = $true
                bin     = $bin
                hex     = $(if ($ext -eq '.hex') { $dest } else { '' })
                size    = $sz
                lo      = $(if ($info) { $info.lo } else { '0x08000000' })
                hi      = $(if ($info) { $info.hi } else { '' })
                records = $(if ($info) { $info.records } else { 0 })
            }
            return
        }

        '/api/flash/start' {
            # Starts the tested command-line flasher as a child process and lets the page follow its
            # output. Refused when the server is in -ReadOnly mode: flashing is the most destructive
            # thing this server can do.
            if ($script:ReadOnly) { Send-Json $stream @{ ok = $false; error = 'server started with -ReadOnly' }; return }
            if ($script:LastMethod -ne 'POST') { Send-Json $stream @{ ok = $false; error = 'POST only' }; return }
            if ($script:FlashProc) {
                $alive = $false
                try { $alive = -not $script:FlashProc.HasExited } catch { }
                if ($alive) { Send-Json $stream @{ ok = $false; error = 'a flash is already running' }; return }
            }
            $com = 'COM5'
            if ($query -match 'port=([A-Za-z0-9]+)') { $com = $matches[1] }
            $img = ''
            if ($query -match 'image=([^&]+)') { $img = [Uri]::UnescapeDataString($matches[1]) }
            if (-not $img -or -not (Test-Path -LiteralPath $img)) {
                Send-Json $stream @{ ok = $false; error = 'image not found: ' + $img }; return
            }
            # --- which flasher? ---
            #   stm32flash (DEFAULT, and the only path proven on this board): tools\lcd-flash-stm32flash.ps1
            #       arms the chip over D2XX (board has no jumper and no reset button), runs
            #       `stm32flash -u` - which sends 0x92 and MASS-ERASES this chip, the only erase that works
            #       here - then `-w image -v -g 0x08000000`, and finally releases the chip (BOOT0 low, RESET
            #       pulse) so the application actually starts. Without that last step the board stayed in
            #       the ROM loader and looked dead, which is why this method looked broken before.
            #   d2xx-native: tools\ftdi-flash.ps1 - AN3155 spoken over D2XX, no COM port involved. Its write
            #       frame was missing the length byte until it was taken from the decompiled vendor programmer
            #       (tools\out\vendor\Programmer20-8-1400.decompiled.cs), and 0x92/0x43 now poll for the
            #       completion ACK the way the vendor does - so this path erases with 0x43, writes and verifies
            #       here as well (proven: 131/131 blocks, verify matches, GO 0x08000000). It also leaves the
            #       chip RUNNING the application rather than parked in the loader.
            #   com : tools\lcd-flash-romloader.ps1 - plain USB-TTL adapter, arming done by hand.
            $mode = 'stm32flash'
            if ($query -match 'mode=(d2xx|com|stm32flash)') { $mode = $matches[1] }

            # a .hex is flattened first, so every backend only ever sees a raw .bin at 0x08000000
            if ([System.IO.Path]::GetExtension($img).ToLower() -eq '.hex') {
                $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:HexTool -Hex $img 2>&1
                $line = (@($out) | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1)
                $info = $null
                if ($line) { try { $info = $line | ConvertFrom-Json } catch { } }
                if (-not $info -or -not $info.ok) {
                    Send-Json $stream @{ ok = $false; error = ('cannot convert the hex: ' + $(if ($info) { $info.error } else { 'no answer from hex-to-bin.ps1' })) }
                    return
                }
                $img = $info.bin
            }

            $sfScript = Join-Path $script:NodeDir 'tools\lcd-flash-stm32flash.ps1'
            $sfExe    = @($PSScriptRoot, (Join-Path $script:NodeDir 'tools')) |
                        ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'stm32flash*.exe' -ErrorAction SilentlyContinue } |
                        Select-Object -First 1

            if ($mode -eq 'stm32flash' -and $sfExe -and (Test-Path -LiteralPath $sfScript)) {
                $tool  = $sfScript
                $targs = @('-Image', $img, '-Port', $com)
                # unprotect=1 -> also clear read-out protection (0x92, mass-erases). Needed when the
                # loader refuses 0x43 ERASE; never on by default because it wipes the flash.
                if ($query -match 'unprotect=1') { $targs += '-Unprotect' }
                if ($query -match 'wrunprotect=1') { $targs += '-WriteUnprotect' }
                $backend = 'stm32flash'
            } elseif ($mode -eq 'd2xx') {
                $tool  = Join-Path $script:NodeDir 'tools\ftdi-flash.ps1'
                $targs = @('-Image', $img)
                # The 0x92 unprotect is opt-in (it mass-erases); the page's checkbox is the only way to
                # ask for it, and it used to be honoured on the stm32flash branch only.
                if ($query -match 'unprotect=1') { $targs += '-Unprotect' }
                # 0x73: clears WRP. This is the one the bench needs - with WRP set the loader ACKs the
                # write command and the address and then NAKs every data frame, whatever the checksum.
                if ($query -match 'wrunprotect=1') { $targs += '-WriteUnprotect' }
                $backend = 'd2xx-native'
            } else {
                $tool  = Join-Path $script:NodeDir 'tools\lcd-flash-romloader.ps1'
                $targs = @('-Port', $com, '-Image', $img, '-WaitSec', '120')
                $backend = 'com-native'
            }
            if (-not (Test-Path -LiteralPath $tool)) { Send-Json $stream @{ ok = $false; error = ((Split-Path $tool -Leaf) + ' missing') }; return }

            # ---------------------------------------------------------------------------------------
            # A COM port is exclusive, and this server keeps one open for the board/LCD link
            # (Open-Board -> $script:Board). While THAT handle is alive, stm32flash cannot open the same
            # FT232R and reports "Failed to init device" - the flasher looks broken while the only
            # fault is that we are sitting on the port. Release it before anything is started.
            # ---------------------------------------------------------------------------------------
            try { Close-Board } catch { }
            Start-Sleep -Milliseconds 300
            $portFree = $false
            for ($attempt = 0; $attempt -lt 4 -and -not $portFree; $attempt++) {
                $probe = $null
                try {
                    $probe = New-Object System.IO.Ports.SerialPort $com
                    $probe.Open()
                    $portFree = $true
                } catch {
                } finally {
                    if ($probe) { try { $probe.Close(); $probe.Dispose() } catch { } }
                }
                if (-not $portFree) { Start-Sleep -Milliseconds 400 }
            }
            if (-not $portFree) {
                Send-Json $stream @{ ok = $false; error = ($com + ' is still held by another program - close any serial terminal or the vendor tool, then try again') }
                return
            }

            $logf = Join-Path $script:OutDir 'flash.log'
            Remove-Item -LiteralPath $logf -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath ($logf + '.err') -Force -ErrorAction SilentlyContinue
            $script:FlashProc = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList (
                                    @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool) + $targs) `
                                -RedirectStandardOutput $logf -RedirectStandardError ($logf + '.err')
            $script:FlashLog = $logf
            Send-Json $stream @{ ok = $true; port = $com; mode = $mode; backend = $backend; image = (Split-Path $img -Leaf); pid = $script:FlashProc.Id }
            return
        }

        '/api/flash/log' {
            $from = 0
            if ($query -match 'from=(\d+)') { $from = [int]$matches[1] }
            $all = @()
            if ($script:FlashLog -and (Test-Path -LiteralPath $script:FlashLog)) {
                try { $all = @(Get-Content -LiteralPath $script:FlashLog -ErrorAction Stop) } catch { $all = @() }
            }
            $lines = @()
            $next = $all.Count
            if ($from -lt $all.Count) {
                for ($i = $from; $i -lt $all.Count; $i++) { $lines += [string]$all[$i] }
            }
            $running = $false
            if ($script:FlashProc) {
                try { $running = -not $script:FlashProc.HasExited } catch { $running = $false }
            }
            $state = 'idle'
            if ($running) { $state = 'running' }
            elseif ($all.Count) {
                # every flasher ends with one RESULT: line - trust it over keyword guessing
                $res = @($all | Where-Object { $_ -match 'RESULT:' } | Select-Object -Last 1)
                if ($res.Count -and $res[0] -match 'FLASH OK') { $state = 'done' }
                elseif ($res.Count) { $state = 'failed' }
                elseif (($all | Select-Object -Last 1) -match 'ERROR|no sync|NAK') { $state = 'failed' }
                else { $state = 'done' }
            }
            Send-Json $stream @{ ok = $true; running = $running; state = $state; lines = $lines; next = $next }
            return
        }

        '/lcdui' {
            # the LCD node designer (landing_node_LCD\Lcd_node_gui) served from the same origin, so
            # its "send over CAN-V" button can reach /panel/lcd without a file:// origin
            $lp = Join-Path $script:NodeDir 'Lcd_node_gui\index.html'
            if (-not (Test-Path -LiteralPath $lp)) { Send-Text $stream '404 Not Found' 'text/plain' 'no designer page'; return }
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' ([IO.File]::ReadAllText($lp))
            return
        }

        '/logo.png' {
            # the Cognika mark for the panel header; served from the repo so it works on 8087, on
            # 8088 and through any proxy without a static-file handler
            $lp = Join-Path $script:Repo 'cognika\logo.png'
            if (-not (Test-Path -LiteralPath $lp)) { Send-Text $stream '404 Not Found' 'text/plain' 'no logo'; return }
            Send-Http $stream '200 OK' 'image/png' ([IO.File]::ReadAllBytes($lp))
            return
        }

        '/panel' {
            # the lift schematic + button panels: same server, its own port (see -PanelPort)
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' $script:PanelHtml
            return
        }

        '/panel/crep' {
            # Encode a display label into the code CREP_n expects, and hand back the exact
            # /api/write call to make - the write itself stays in one place (/api/write), so the
            # panel cannot drift from the tested path.  ?floor=0&text=G  ->  CREP_0 = 0x25
            if ($query -notmatch 'floor=(\d+)') { Send-Json $stream @{ ok = $false; error = 'floor= missing' }; return }
            $fl = [int]$matches[1]
            $txt = ''
            if ($query -match 'text=([^&]*)') { $txt = ([Uri]::UnescapeDataString($matches[1])).Trim().ToUpper() }
            if (-not $txt) { Send-Json $stream @{ ok = $false; error = 'text= missing' }; return }
            $map = Get-CrepMap
            if ($query -notmatch 'dev=seg') { $map = Get-CrepMapLcd }   # default: the 5" LCD node table
            if (-not $map.Contains($txt)) {
                $known = ($map.Keys | Sort-Object) -join ' '
                Send-Json $stream @{ ok = $false; error = ('no such label "' + $txt + '" on the display font'); labels = $known }
                return
            }
            $code = [int]$map[$txt]
            Send-Json $stream @{
                ok    = $true
                floor = $fl
                label = $txt
                code  = $code
                name  = ('CREP_' + $fl)
                value = ('0x{0:X2}' -f $code)
            }
            return
        }

        '/panel/state' {
            # same snapshot as /api/monitor, plus the panel's own flags
            Drain-Can | Out-Null
            $st = Get-LiftState
            $st.armed = $script:CanTxOn
            $st.panelPort = $PanelPort
            $st.floors = (Get-FloorCount)
            $st.crep = @(Get-CrepRows)
            Send-Json $stream $st
            return
        }

        '/panel/arm' {
            $script:CanTxOn = ($query -match 'on=1')
            Send-Json $stream @{ ok = $true; armed = $script:CanTxOn }
            return
        }

        '/panel/car' {
            # A car button is not a per-button frame: the panel sends the whole 64-bit map
            # (ican.c ICAN_SendButtonI), so one bit set means "floor n pressed, nothing else".
            if (-not $script:CanTxOn) { Send-Json $stream @{ ok = $false; error = 'transmit not armed' }; return }
            if ($query -notmatch 'floor=(\d+)') { Send-Json $stream @{ ok = $false; error = 'floor= missing' }; return }
            $fl = [int]$matches[1]
            if ($fl -gt 63) { Send-Json $stream @{ ok = $false; error = 'floor must be 0..63' }; return }
            $map = @('00','00','00','00','00','00','00','00')
            $map[[int][Math]::Floor($fl / 8)] = ('{0:X2}' -f (1 -shl ($fl % 8)))
            $ok = Send-CanFrame 0x20 ($map -join '')
            Send-Json $stream @{ ok = $ok; floor = $fl; sent = ('0x020 ' + ($map -join ' ')); error = $(if ($ok) { '' } else { 'no SLCAN link (8090)' }) }
            return
        }

        '/panel/hall' {
            # landing call = whatever a node sends: 0x40|floor, one byte (1 up, 2 down, 3 both)
            if (-not $script:CanTxOn) { Send-Json $stream @{ ok = $false; error = 'transmit not armed' }; return }
            if ($query -notmatch 'floor=(\d+)') { Send-Json $stream @{ ok = $false; error = 'floor= missing' }; return }
            $fl = [int]$matches[1]
            if ($fl -lt 0 -or $fl -gt 63) { Send-Json $stream @{ ok = $false; error = 'floor must be 0..63' }; return }
            $dir = 'both'
            if ($query -match 'dir=(up|down)') { $dir = $matches[1] }
            $code = $(if ($dir -eq 'up') { '01' } elseif ($dir -eq 'down') { '02' } else { '03' })
            $id = 0x40 -bor $fl
            $ok = Send-CanFrame $id $code
            Send-Json $stream @{ ok = $ok; floor = $fl; dir = $dir; sent = ('0x{0:X3} {1}' -f $id, $code); error = $(if ($ok) { '' } else { 'no SLCAN link (8090)' }) }
            return
        }

        '/panel/door' {
            # The controller repeats a command frame, so three sends ~60 ms apart match what the
            # door node is used to seeing (ican.c ICAN_SendDoorCommandTest is the vendor's own
            # "mimic the master" helper).
            if (-not $script:CanTxOn) { Send-Json $stream @{ ok = $false; error = 'transmit not armed' }; return }
            $cmd = 'open'
            if ($query -match 'cmd=(open|close)') { $cmd = $matches[1] }
            $code = $(if ($cmd -eq 'open') { '02' } else { '01' })
            $n = 0
            for ($i = 0; $i -lt 3; $i++) {
                if (Send-CanFrame 0x023 ($code + '0000')) { $n++ }
                Start-Sleep -Milliseconds 60
            }
            Send-Json $stream @{ ok = ($n -gt 0); cmd = $cmd; sent = ('0x023 ' + $code + ' 00 00'); count = $n; error = $(if ($n) { '' } else { 'no SLCAN link (8090)' }) }
            return
        }

        '/api/params' {
            # A live read costs ~5 s over 64 blocks. Doing it on page load left the table
            # empty, and an empty table cannot be clicked -- which looks exactly like "the
            # first click does nothing, press Reload parameters and then it works".
            # So: answer instantly from the snapshot already in memory (or the file written by
            # the last good read) and let the page ask for refresh=1 to replace it with live
            # data a moment later.
            $cached = $false
            $refresh = ($query -match 'refresh=1')
            if (Get-BoardLink) {
                if ($refresh -or $null -eq $script:ParamsBuf) {
                    $r = Read-Page 0x000 0x400 'Parametres'
                    $script:ParamsBuf = $r.Buffer
                    $script:ParamsBad = $r.Bad
                    if ($r.Bad -eq 0) { $script:ParamsWhen = Save-Cache $script:ParamsCache $script:ParamsBuf }
                } else {
                    $cached = $true
                }
            } else {
                if ($null -eq $script:ParamsBuf) { $script:ParamsBuf = Load-Cache $script:ParamsCache 0x400 }
                $cached = ($null -ne $script:ParamsBuf)
                if ($null -eq $script:ParamsBuf) {
                    Send-Json $stream @{ error = ('no serial link (' + $script:BoardErr + ') and no snapshot yet') }
                    return
                }
            }
            Send-Json $stream @{ rows = (Get-DecodedRows 'Parametres' $script:ParamsBuf); bad = $script:ParamsBad; cached = $cached; when = $script:ParamsWhen }
            return
        }

        '/api/vars' {
            # tens of blocks is too slow to do on every poll, so the page caches; but a
            # buffer that came from the snapshot file must be replaced by a live read once the
            # serial link exists, otherwise the page silently shows stale values.
            $didRead = $false
            if (Get-BoardLink) {
                if ($null -eq $script:VarsBuf -or $script:VarsFromDisk -or $query -match 'refresh=1') {
                    $r = Read-Page 0x800 0x1400 'Variables'
                    $script:VarsBuf = $r.Buffer
                    $script:VarsBad = $r.Bad
                    $script:VarsFromDisk = $false
                    if ($r.Bad -eq 0) { $script:VarsWhen = Save-Cache $script:VarsCache $script:VarsBuf }
                    $didRead = $true
                }
            } else {
                if ($null -eq $script:VarsBuf) {
                    $script:VarsBuf = Load-Cache $script:VarsCache 0x1C00
                    $script:VarsFromDisk = ($null -ne $script:VarsBuf)
                }
                if ($null -eq $script:VarsBuf) {
                    Send-Json $stream @{ error = ('no serial link (' + $script:BoardErr + ') and no snapshot yet') }
                    return
                }
            }
            Send-Json $stream @{ rows = (Get-DecodedRows 'Variables' $script:VarsBuf); bad = $script:VarsBad; cached = (-not $didRead); when = $script:VarsWhen }
            return
        }

        '/api/can' {
            $lines = Drain-Can
            Update-CanIds
            Send-Json $stream @{ total = $script:CanTotal; lines = $lines; ids = $script:CanIds.Count }
            return
        }

        '/api/menu' {
            # structure from the firmware image, values from the snapshots already in memory.
            # lang=FR|EN|FA picks the wording language of the fault codes (EN and FA are our
            # translations; the board itself only knows the nine languages of [@LANGUE]).
            if ($query -match 'lang=(FR|EN|FA)') { $script:UiLang = $matches[1] }
            $doc = Get-MenuDoc
            if ($null -eq $doc) {
                Send-Json $stream @{ error = 'menu not built yet - run: powershell -File tools\fw-menu.ps1' }
                return
            }
            $rows = Get-MenuRows
            $pool = @()
            foreach ($p in $doc.textPool) { $pool += ,@($p.at, $p.kind, $p.text) }
            Send-Json $stream @{
                when     = $script:MenuDocAt
                counts   = $doc.counts
                source   = $doc.source
                lang     = (Get-LangInfo)
                uiLang   = $script:UiLang
                ui       = @{ max = (T 'ui' 'max' 'max'); flagof = (T 'ui' 'flag of' 'flag of'); nofault = (T 'ui' 'no fault' 'no fault') }
                faults   = (Get-ActiveFaults)
                faultLog = (Get-FaultLog $script:UiLang)
                rows     = $rows
                pool     = $pool
            }
            return
        }

        default { Send-Text $stream '404 Not Found' 'text/plain' 'not found' }
    }
}

$script:PanelHtml = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>iCAN lift panel</title>
<style>
 body{font:14px/1.4 "Segoe UI",system-ui,sans-serif;margin:0;background:#14171b;color:#e6e6e6}
 header{padding:10px 16px;background:#1e2329;border-bottom:1px solid #2c343d;display:flex;gap:12px;align-items:center;flex-wrap:wrap}
 h1{font-size:16px;margin:0 10px 0 0;font-weight:600}
 .badge{background:#243040;border:1px solid #33475e;border-radius:12px;padding:2px 10px;font-size:12px;font-family:Consolas,monospace}
 .wrap{display:flex;gap:20px;padding:16px;flex-wrap:wrap;align-items:flex-start}
 .shaft{width:200px;background:#0e1216;border:1px solid #2c343d;border-radius:10px;padding:8px}
 .land{display:flex;align-items:center;gap:6px;height:32px;border-bottom:1px dashed #22282f}
 .land .n{width:30px;text-align:left;font-family:Consolas,monospace;font-size:13px;color:#8fa3b8}
 .land.here .n{color:#e6e6e6;font-weight:700}
 /* the landing call buttons: left of the floor number, one per direction that exists there */
 .cbtn{width:22px;height:22px;border-radius:50%;border:1px solid #33475e;background:#1a222c;
       color:#7f8fa3;font-size:10px;line-height:1;padding:0;cursor:pointer}
 .cbtn:hover{color:#cfe3ff;border-color:#4a6278}
 .cbtn.on{background:#1f7a3d;border-color:#37c265;color:#eaffef}
 .cbtn.dn.on{background:#8a6d1f;border-color:#e8c33c;color:#fff8d8}
 .car{width:34px;height:24px;border-radius:4px;margin-left:auto;border:1px solid #05d;transition:background .2s}
 .car.stop{background:#2a6df4}.car.move{background:#e04b4b}
 .car.closed{background:#e8c33c}.car.open{background:#37c265}
 .panel{background:#0e1216;border:1px solid #2c343d;border-radius:10px;padding:12px;width:252px}
 .panel h2{font-size:13px;margin:0 0 8px;color:#9fc7ff;font-weight:600}
 .grid{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}
 button{background:#2b333c;color:#fff;border:0;border-radius:8px;padding:12px 0;font-size:16px;cursor:pointer}
 button:active{transform:translateY(1px)}
 button.door{background:#2a6df4}
 button.dir{background:#2b333c}
 button.dir.on{background:#e8c33c;color:#14171b;font-weight:700}
 .entry{font-family:Consolas,monospace;font-size:24px;color:#5ef08a;background:#0a0d10;border:1px solid #2c343d;
        border-radius:8px;padding:6px 10px;text-align:center;margin-bottom:8px;min-height:36px}
 .dim{color:#8fa3b8;font-size:12px}
 #msg{font-size:12px;color:#8fb8ff;min-height:16px}
 .armed{background:#1f7a3d}.notarmed{background:#7a2f1f}
 .legend{font-size:11px;color:#8fa3b8;margin-top:8px;line-height:1.6}
 .sw{display:inline-block;width:10px;height:10px;border-radius:2px;margin-right:4px;vertical-align:-1px}
 .logo{height:34px;width:auto;display:block}
 .land{cursor:pointer}
 .car{display:flex;align-items:center;justify-content:center}
 .car .arr{font-size:12px;color:#fff;line-height:1}
</style></head><body>
<header>
  <img src="/logo.png" alt="Cognika" class="logo">
  <h1>iCAN lift panel</h1>
  <span class="badge" id="st">connecting</span>
  <button id="arm" class="notarmed" onclick="toggleArm()">SEND: off</button>
  <span class="badge" id="fl">floors -</span>
  <span id="msg"></span>
</header>
<div class="wrap">
  <div>
    <div class="shaft" id="shaft"></div>
    <div class="legend">
      <span class="sw" style="background:#2a6df4"></span>stopped &nbsp;
      <span class="sw" style="background:#e04b4b"></span>moving &nbsp;
      <span class="sw" style="background:#e8c33c"></span>doors closing &nbsp;
      <span class="sw" style="background:#37c265"></span>door open<br>
      landing calls: press the arrow at a landing to send that hall call &mdash;
      <span class="sw" style="background:#1f7a3d"></span>up registered
      <span class="sw" style="background:#8a6d1f"></span>down registered
    </div>
  </div>

  <div class="panel">
    <h2>Car panel</h2>
    <div class="entry" id="carEntry">-</div>
    <div class="grid" id="carKeys"></div>
    <div style="display:flex;gap:8px;margin-top:8px">
      <button class="door" style="flex:1" onclick="sendDoor('open')">DOOR OPEN</button>
      <button class="door" style="flex:1" onclick="sendDoor('close')">DOOR CLOSE</button>
    </div>
    <div class="dim" style="margin-top:6px">type a floor; two digits wait for the second (2 then 3 = floor 23), then it sends</div>
  </div>

  <div class="panel">
    <h2>Landing call</h2>
    <div class="entry" id="hallEntry">-</div>
    <div style="display:flex;gap:8px;margin-bottom:8px">
      <button class="dir" id="dirUp" style="flex:1" onclick="setDir('up')">UP</button>
      <button class="dir" id="dirDn" style="flex:1" onclick="setDir('down')">DOWN</button>
    </div>
    <div class="grid" id="hallKeys"></div>
    <div class="dim" style="margin-top:6px">UP then 2 = up call at floor 2 &middot; DOWN then 2 3 = down call at floor 23</div>
  </div>

  <div class="panel">
    <h2>Floor labels (CREP)</h2>
    <div id="crepRows" class="dim">reading the parameter page ...</div>
    <div class="dim" style="margin-top:6px">
      what the landing / car display shows per floor, from <span class="mono">CREP_0..31</span> at
      <span class="mono">0x00100+4n</span>. Allowed: 0-29, P, P1-P3, B, B1-B3, N1-N4, G, L, C.
    </div>
  </div>
</div>
<script>
// ---------------------------------------------------------------------------
// A digit is not a button here: a floor can have two digits (23), so the keys
// accumulate and the frame goes out 1.5 s after the last key (or immediately on Enter).
// ---------------------------------------------------------------------------
const $=function(id){ return document.getElementById(id); };
let armed=false, carBuf='', hallBuf='', hallDir='', carT=null, hallT=null, maxf=9, carFloor=null;

function msg(t){ $('msg').textContent=t; }
async function api(u){ const r=await fetch(u,{cache:'no-store'}); return r.json(); }

function keypad(host, fn){
  const h=$(host); h.innerHTML='';
  for(let i=0;i<10;i++){
    const b=document.createElement('button');
    b.textContent=String(i);
    b.onclick=function(){ fn(String(i)); };
    h.appendChild(b);
  }
}

function carDigit(d){
  carBuf+=d; if(carBuf.length>2) carBuf=carBuf.slice(-2);
  $('carEntry').textContent=carBuf;
  clearTimeout(carT); carT=setTimeout(sendCar, 1500);
}
async function sendCar(){
  if(!carBuf) return;
  const fl=parseInt(carBuf,10); carBuf='';
  $('carEntry').textContent='-';
  try{
    const d=await api('/panel/car?floor='+fl);
    msg(d.ok?('car call F'+fl+' sent   '+d.sent):('car call F'+fl+' failed: '+(d.error||'')));
  }catch(e){ msg('request failed'); }
}

function setDir(d){
  hallDir=d;
  $('dirUp').className='dir'+(d==='up'?' on':'');
  $('dirDn').className='dir'+(d==='down'?' on':'');
  if(hallBuf) $('hallEntry').textContent=hallDir.toUpperCase()+' '+hallBuf;
}
function hallDigit(d){
  if(!hallDir){ msg('pick UP or DOWN first, then the floor'); return; }
  hallBuf+=d; if(hallBuf.length>2) hallBuf=hallBuf.slice(-2);
  hallEntryPaint();
  clearTimeout(hallT); hallT=setTimeout(sendHall, 1500);
}
function hallEntryPaint(){ $('hallEntry').textContent=(hallBuf?(hallDir.toUpperCase()+' '+hallBuf):'-'); }
async function sendHall(){
  if(!hallBuf || !hallDir) return;
  const fl=parseInt(hallBuf,10), dir=hallDir;
  hallBuf=''; hallEntryPaint();
  try{
    const d=await api('/panel/hall?floor='+fl+'&dir='+dir);
    msg(d.ok?(dir+' hall call F'+fl+' sent   '+d.sent):('hall call failed: '+(d.error||'')));
  }catch(e){ msg('request failed'); }
}

async function sendDoor(c){
  try{
    const d=await api('/panel/door?cmd='+c);
    msg(d.ok?('door '+c+' sent '+d.count+'x  '+d.sent):('door '+c+' failed: '+(d.error||'')));
  }catch(e){ msg('request failed'); }
}

function paintArm(){
  const b=$('arm');
  b.textContent='SEND: '+(armed?'ON':'off');
  b.className=armed?'armed':'notarmed';
}
async function toggleArm(){
  armed=!armed; paintArm();
  try{ await api('/panel/arm?on='+(armed?1:0)); }catch(e){}
  msg(armed?'transmit ARMED - the buttons below now move the real lift':'transmit disabled');
}
// The well is built from the board, not from a guess: `floors` is NBNIV (parameter 0x00000) read
// through /panel/state. Floor 0 is the lowest, so rows run from floors-1 down to 0.
let floors=0, lastSig='';

// A landing has exactly the call buttons that physically exist there: the highest floor can only
// be called downwards, the lowest only upwards. They sit left of the floor number.
function mkBtn(f, dir){
  const b=document.createElement('button');
  b.className='cbtn'+(dir==='down'?' dn':'');
  b.id=(dir==='up'?'BU':'BD')+f;
  b.textContent=(dir==='up'?'\u25B2':'\u25BC');
  b.title=(dir==='up'?'UP':'DOWN')+' hall call at floor '+f;
  b.onclick=(function(ff,dd){ return function(ev){ ev.stopPropagation(); hallBtn(ff,dd); }; })(f,dir);
  return b;
}

function buildShaft(n){
  floors=n;
  const s=$('shaft'); s.innerHTML='';
  for(let f=floors-1; f>=0; f--){
    const row=document.createElement('div');
    row.className='land'; row.id='L'+f;
    if(f<floors-1) row.appendChild(mkBtn(f,'up'));
    if(f>0)        row.appendChild(mkBtn(f,'down'));
    const num=document.createElement('div'); num.className='n'; num.textContent=String(f);
    row.appendChild(num);
    if(f===0){
      const c=document.createElement('div'); c.className='car stop'; c.id='car';
      const a=document.createElement('span'); a.className='arr'; a.id='carArr'; a.textContent='\u25A0';
      c.appendChild(a); row.appendChild(c);
    }
    s.appendChild(row);
  }
  $('fl').textContent='floors '+floors+' (NBNIV)';
  lastSig='';
}

// One box element, moved into the row of the current floor: the shaft is never rebuilt while
// the car travels, so the colour transition is what the eye follows. The arrow inside the car is
// the transmitted direction (0x010 D4), not a guess from movement.
function placeCar(f, cls, arrow){
  const c=$('car'); if(!c) return;
  const row=(f===null?null:$('L'+f));
  if(!row){ c.style.display='none'; return; }
  c.style.display='';
  if(c.parentNode!==row) row.appendChild(c);
  c.className='car '+cls;
  const a=$('carArr'); if(a) a.textContent=arrow;
}

async function poll(){
  try{
    const d=await api('/panel/state');
    if(!!d.armed!==armed){ armed=!!d.armed; paintArm(); }
    // floor count comes from the board (NBNIV); 4 is only a fallback while the page cannot read it
    const n=(typeof d.floors==='number'&&d.floors>0)?d.floors:4;
    if(n!==floors) buildShaft(n);
    renderCrep(d.crep||[]);        // its own change gate, independent of the car signature

    const f=(d.floor===null||d.floor===undefined)?null:Number(d.floor);

    // green = door open, red = moving, yellow = doors closing, blue = stopped
    let cls='stop', arrow='\u25A0';
    if(d.doorOpen){ cls='open'; }
    else if(d.dir==='up'){ cls='move'; arrow='\u25B2'; }
    else if(d.dir==='down'){ cls='move'; arrow='\u25BC'; }
    else if(d.dir==='both'){ cls='move'; arrow='\u21C5'; }
    else if(d.doorClose){ cls='closed'; }

    const upA=d.callsLandUp||[], dnA=d.callsLandDn||[];
    // Render on change only: the poll keeps running at 400 ms, but the DOM is touched only when
    // one of these actually moved, so nothing flickers and a slow frame cannot leave a stale colour.
    const sig=[f,cls,arrow,upA.join('+'),dnA.join('+'),d.armed,(d.ageMs<1500)].join('|');
    if(sig===lastSig) return;
    lastSig=sig;

    placeCar(f, cls, arrow);
    for(let i=0;i<floors;i++){
      const bu=$('BU'+i), bd=$('BD'+i), row=$('L'+i);
      // a lit arrow = that hall call is registered in 0x02C / 0x02D
      if(bu) bu.className='cbtn'+(upA.indexOf(i)>=0?' on':'');
      if(bd) bd.className='cbtn dn'+(dnA.indexOf(i)>=0?' on':'');
      if(row) row.className='land'+(i===f?' here':'');
    }
    const dirTxt=(d.dir==='up'?'\u25B2 up':(d.dir==='down'?'\u25BC down':(d.dir==='both'?'\u21C5 both':'\u25A0 stop')));
    const age=(typeof d.ageMs==='number'&&d.ageMs>=0)?(d.ageMs<1500?'live':Math.round(d.ageMs/1000)+'s'):'no frames';
    $('st').textContent='F'+(f===null?'?':f)+'  '+dirTxt+(d.doorOpen?'  door open':(d.doorClose?'  closing':''))+'  '+age;
  }catch(e){ $('st').textContent='no CAN'; lastSig=''; }
}

async function hallBtn(f, dir){
  // one arrow per landing and direction, sitting left of the floor number
  try{
    const d=await api('/panel/hall?floor='+f+'&dir='+dir);
    msg(d.ok?(dir+' hall call F'+f+' sent   '+d.sent):('hall call failed: '+(d.error||'')));
  }catch(e){ msg('request failed'); }
}

// ---------------------------------------------------------------------------
// Floor labels. CREP_n (0x00100 + 4*n) is a *character code* for the landing / car display,
// decoded by the CAN-IO font table (SegTable.c). The server does the encoding and answers with
// the exact /api/write call, so the panel never re-implements the write path.
// ---------------------------------------------------------------------------
let crepSig='';
function renderCrep(list){
  const host=$('crepRows'); if(!host) return;
  const sig=JSON.stringify(list||[]);
  if(sig===crepSig) return;
  crepSig=sig;
  host.innerHTML='';
  if(!list || !list.length){ host.textContent='no CREP rows in the parameter page'; return; }
  for(const r of list){
    const row=document.createElement('div');
    row.style.cssText='display:flex;gap:6px;align-items:center;margin-bottom:4px';
    const n=document.createElement('span');
    n.className='dim'; n.style.cssText='width:24px'; n.textContent='F'+r.floor;
    const cur=document.createElement('span');
    cur.className='mono';
    cur.style.cssText='width:46px;color:#5ef08a';
    cur.textContent=(r.label?r.label:('0x'+Number(r.code||0).toString(16).toUpperCase()));
    cur.title=r.name+' @ '+r.addr;
    const inp=document.createElement('input');
    inp.value=(r.label||''); inp.placeholder='G';
    inp.style.cssText='width:52px;background:#11151a;border:1px solid #2c343d;color:#e6e6e6;'+
                      'border-radius:6px;padding:3px 6px;text-transform:uppercase';
    const b=document.createElement('button');
    b.textContent='set';
    b.style.cssText='width:auto;padding:3px 8px;border-radius:6px;font-size:12px';
    b.onclick=(function(ff,el){ return function(){ setCrep(ff, el.value); }; })(r.floor, inp);
    inp.onkeydown=(function(ff,el){ return function(ev){ if(ev.key==='Enter') setCrep(ff, el.value); }; })(r.floor, inp);
    row.appendChild(n); row.appendChild(cur); row.appendChild(inp); row.appendChild(b);
    host.appendChild(row);
  }
}
async function setCrep(f, txt){
  const t=(txt||'').trim();
  if(!t){ msg('type a label first'); return; }
  try{
    const enc=await api('/panel/crep?floor='+f+'&text='+encodeURIComponent(t));
    if(!enc.ok){ msg('"' + t + '": ' + (enc.error||'not encodable')); return; }
    const w=await api('/api/write?name='+encodeURIComponent(enc.name)+'&value='+encodeURIComponent(enc.value));
    if(w && w.error){ msg(enc.name+' = '+enc.value+' encoded, but the write failed: '+w.error); return; }
    msg(enc.name+' = "'+enc.label+'" ('+enc.value+') written');
    crepSig='';
    setTimeout(poll, 200);          // re-read so the row shows the new label
  }catch(e){ msg('request failed'); }
}

keypad('carKeys', carDigit);
keypad('hallKeys', hallDigit);
document.addEventListener('keydown', function(e){
  if(e.key==='Enter'){
    clearTimeout(carT); clearTimeout(hallT);
    if(hallDir && hallBuf) sendHall(); else sendCar();
  }
});
poll(); setInterval(poll, 400);
</script></body></html>
'@

$script:Html = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>Cognika iCAN GUI</title>
<style>
 body{font:14px/1.4 "Segoe UI",system-ui,sans-serif;margin:0;background:#15181c;color:#e6e6e6}
 header{padding:10px 16px;background:#1e2329;border-bottom:1px solid #2c343d;display:flex;gap:12px;align-items:center;flex-wrap:wrap}
 h1{font-size:16px;margin:0 12px 0 0;font-weight:600}
 .badge{background:#243040;border:1px solid #33475e;border-radius:12px;padding:2px 10px;font-size:12px}
 button{background:#2a6df4;color:#fff;border:0;border-radius:6px;padding:7px 12px;cursor:pointer;font-size:13px}
 button.ghost{background:#2b333c}
 nav{padding:8px 16px;display:flex;gap:8px;border-bottom:1px solid #2c343d;background:#191d22;flex-wrap:wrap}
 nav button{background:#2b333c}
 nav button.active{background:#2a6df4}
 main{padding:12px 16px}
 table{border-collapse:collapse;width:100%;font-size:13px}
 th,td{padding:3px 8px;border-bottom:1px solid #242a31;text-align:left;white-space:nowrap}
 th{position:sticky;top:0;background:#1e2329;font-weight:600}
 tr:hover td{background:#1c2229}
 .mono{font-family:Consolas,monospace}
 #msg{color:#8fb8ff;font-size:12px}
 input[type=search]{background:#11151a;border:1px solid #2c343d;color:#e6e6e6;border-radius:6px;padding:6px 8px;width:220px}
 .fault td{color:#ffb4b4}
 .sect td{background:#20262e;color:#9fc7ff;font-weight:600}
 .bit{padding-left:24px !important;color:#c9d6e2}
 .dim{color:#8fa3b8;white-space:normal}
 .faultword{color:#ffb4b4;font-family:Consolas,monospace;font-size:12px}
 .man{color:#c9d6e2;white-space:normal;max-width:460px}
 .wrap{max-height:calc(100vh - 190px);overflow:auto}
 /* live lift display: floor + direction, call chips, and the raw frames it was decoded from */
 #mon{display:flex;gap:14px;align-items:center;background:#0e1216;border:1px solid #2c343d;
      border-radius:10px;padding:8px 14px;margin-bottom:12px;width:max-content}
 #monDigit{font-family:Consolas,monospace;font-size:44px;line-height:1;color:#5ef08a;
      min-width:56px;text-align:center;text-shadow:0 0 12px rgba(94,240,138,.3)}
 #monArrow{font-size:24px;min-width:26px;text-align:center;color:#4a5560}
 #monArrow.up{color:#5ef08a} #monArrow.down{color:#ffd166} #monArrow.stop{color:#4a5560}
 .moncol{display:flex;flex-direction:column;gap:5px}
 .moncalls{display:flex;gap:6px;flex-wrap:wrap;align-items:center;min-height:20px}
 .chip{background:#1f3a2a;border:1px solid #2f6b45;color:#9df3bb;border-radius:10px;
      padding:1px 8px;font-size:12px;font-family:Consolas,monospace}
 .chip.land{background:#242c38;border-color:#3b4a5c;color:#c3cfe0}
 .mondim{color:#7d8b9a;font-size:12px}
 .monstate{color:#8fa3b8;font-size:12px;font-family:Consolas,monospace}
</style></head><body>
<header>
  <h1>Cognika iCAN GUI</h1>
  <span class="badge" id="ident">connecting</span>
  <span class="badge" id="link">-</span>
  <span class="badge" id="can">CAN -</span>
  <span class="badge" id="wifi">WiFi -</span>
  <span id="msg"></span>
</header>
<nav>
  <button id="t0" class="active" onclick="tab(0)">Parameters</button>
  <button id="t1" onclick="tab(1)">Variables</button>
  <button id="t2" onclick="tab(2)">Live</button>
  <button id="t3" onclick="tab(3)">CAN bus</button>
  <button id="t4" onclick="tab(4)">CAN live</button>
  <button id="t5" onclick="tab(5)">Menu (LCD)</button>
  <input type="search" id="filter" name="ican-filter" placeholder="filter name or address" oninput="doFilter()"
         autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false"
         data-lpignore="true" data-1p-ignore="true" data-bwignore="true" aria-autocomplete="none">
  <button class="ghost" onclick="loadParams(true)">Reload parameters</button>
  <button class="ghost" onclick="loadMenu()">Reload menu</button>
  <button class="ghost" onclick="loadVars(true)">Reload variables</button>
  <button class="ghost" onclick="connectSerial()">Connect serial</button>
  <button class="ghost" onclick="fetch('/api/connect?via=dongle').then(r=>r.json()).then(d=>{setMsg(d.ok?('board '+d.identity+' via dongle '+d.port):('dongle: '+d.error));status()})">Connect via dongle</button>
  <button class="ghost" onclick="wifiBox()">WiFi setup</button>
  <button class="ghost" onclick="fetch('/api/connect?via=net').then(r=>r.json()).then(d=>{setMsg(d.ok?('board '+d.identity+' over WiFi'):('wifi link: '+d.error));status()})">Use WiFi link</button>
  <button class="ghost" onclick="disconnectSerial()">Serial off</button>
  <button class="ghost" id="liveBtn" onclick="toggleLive()"
          title="re-read parameters every 20 s, variables every 60 s and the LCD menu every 3 s; the CAN display always follows">Live: off</button>
  <button class="ghost" onclick="location.href='/logout'">Sign out</button>
  <span class="dim" id="langtxt" style="margin-left:auto">language -</span>
  <button class="ghost" id="langFR" onclick="setLang(0)" title="set LANGUE 0x0003D = 0 (FRANCAIS)">FR</button>
  <button class="ghost" id="langEN" onclick="setLang(1)" title="set LANGUE 0x0003D = 1 (ANGLAIS)">EN</button>
  <span class="dim" style="margin-left:10px">wording</span>
  <button class="ghost" id="wfFR" onclick="setUiLang('FR')" title="fault wording in French (vendor table)">FR</button>
  <button class="ghost" id="wfEN" onclick="setUiLang('EN')" title="fault wording in English (our translation)">EN</button>
  <button class="ghost" id="wfFA" onclick="setUiLang('FA')" title="fault wording in Farsi (our translation - the board's own display cannot show it)">FA</button>
</nav>
<main>
  <div id="mon" title="lift status decoded from the live CAN-V frames (0x010 floor, 0x02C car calls, 0x034 landing calls)">
    <div id="monArrow" class="stop">&#9632;</div>
    <div id="monDigit">-</div>
    <div class="moncol">
      <div class="moncalls" id="monCalls"><span class="mondim">waiting for CAN frames</span></div>
      <div class="monstate" id="monState">no data yet</div>
    </div>
  </div>
  <div id="p0" class="wrap"><table><thead><tr><th>Addr</th><th>Name</th><th>Bits</th><th>Raw</th><th>Value</th><th>Unit</th><th>Note</th></tr></thead><tbody id="b0"></tbody></table></div>
  <div id="p1" class="wrap" style="display:none"><table><thead><tr><th>Addr</th><th>Name</th><th>Bits</th><th>Raw</th><th>Value</th><th>Unit</th><th>Note</th></tr></thead><tbody id="b1"></tbody></table></div>
  <div id="p2" class="wrap" style="display:none"><table><thead><tr><th>Field</th><th>Value</th><th>Raw</th><th></th></tr></thead><tbody id="b2"></tbody></table></div>
  <div id="p3" class="wrap" style="display:none"><table><thead><tr><th>CAN frames from the dongle</th></tr></thead><tbody id="b3"></tbody></table></div>
  <div id="p4" class="wrap" style="display:none"><table><thead><tr><th>ID</th><th>DLC</th><th>Frames</th><th>Distinct payloads</th><th>Last payload</th><th>Changed</th></tr></thead><tbody id="b4"></tbody></table></div>
  <div id="p5" class="wrap" style="display:none">
    <div id="mnote" class="dim" style="margin-bottom:8px"></div>
    <div id="mfaults" style="margin-bottom:10px;font-size:13px"></div>
    <div id="mfaultlog" style="margin-bottom:12px;font-size:13px"></div>
    <table><thead><tr><th>Item</th><th>Addr</th><th>Value</th><th>LCD text / manual description</th><th>Options / flags</th></tr></thead><tbody id="b5"></tbody></table>
    <details style="margin-top:16px">
      <summary class="dim" style="cursor:pointer">Wording pool from the firmware image (4.23) - the filter box searches this list too</summary>
      <table style="margin-top:8px"><thead><tr><th>offset</th><th>kind</th><th>text</th></tr></thead><tbody id="mpool"></tbody></table>
    </details>
  </div>
</main>
<script>
const $=id=>document.getElementById(id);
// set by the server when the page is reached through the tunnel / cPanel proxy (window.ICAN_WEB)
const WEB = !!window.ICAN_WEB;
let cur=0, liveTimer=null, canTimer=null, idsTimer=null;
function tab(n){
  cur=n;
  for(let i=0;i<6;i++){ $('p'+i).style.display=(i===n?'':'none'); $('t'+i).className=(i===n?'active':''); }
  if(n===2){ loadLive(); if(!liveTimer) liveTimer=setInterval(loadLive,1000); } else if(liveTimer){ clearInterval(liveTimer); liveTimer=null; }
  if(n===3){ loadCan(); if(!canTimer) canTimer=setInterval(loadCan,1000); } else if(canTimer){ clearInterval(canTimer); canTimer=null; }
  if(n===4){ loadCanIds(); if(!idsTimer) idsTimer=setInterval(loadCanIds,1000); } else if(idsTimer){ clearInterval(idsTimer); idsTimer=null; }
  if(n===0 && !$('b0').rows.length) loadParams(false);
  if(n===1 && !$('b1').rows.length) loadVars(false);
  if(n===5 && !$('b5').rows.length) loadMenu();
}
async function j(u){
  // The link to the dongle PC drops for seconds at a time (tunnel reconnects, WiFi roam).
  // Six attempts with a 2 s gap covers a typical outage, so a gap no longer looks like
  // "read failed" -- it shows a retry counter and recovers by itself.
  // Over the web (window.ICAN_WEB) the first call after an idle period waits for Cloudflare to
  // find a live connector (~20 s), so the same loop gets more attempts and a longer gap.
  const tries = WEB ? 12 : 6, gap = WEB ? 2500 : 2000;
  for(let attempt=0; attempt<tries; attempt++){
    try{
      const r=await fetch(u,{cache:'no-store'});
      const d=await r.json();
      if(d && d.error==='not signed in'){ location.href='/login'; }
      return d;
    }catch(e){
      if(attempt>=tries-1) throw e;
      setMsg('link lost - retry '+(attempt+1)+'/'+(tries-1)+' ...');
      await new Promise(res=>setTimeout(res,gap));
    }
  }
}
function setMsg(t){ const m=$('msg'); m.textContent=t; m.style.color=(String(t).indexOf('CACHED')>=0)?'#ffb300':'#8fb8ff'; }
async function status(){
  try{ const s=await j('/api/status');
    $('ident').textContent=s.identity||'no board';
    $('link').textContent=s.port?(s.port+' '+s.baud+' 8N1'):('serial off'+(s.serialErr?(' ('+s.serialErr+')'):''));
    $('can').textContent=s.dongle?('CAN '+s.dongle+' - '+s.canTotal+' frames, '+s.canIds+' ids'):'CAN off (needs USB)';
    const c=(s.paramsWhen?('params snapshot '+s.paramsWhen):'no params snapshot');
    if(!s.port) setMsg('CAN-only mode - '+c);
  }catch(e){ setMsg('server not responding'); }
}
function fill(tb, rows, faultMark){
  const body=$(tb); body.innerHTML='';
  for(const r of rows){
    const tr=document.createElement('tr');
    if(faultMark && String(r[0]).indexOf('fault')===0) tr.className='fault';
    if(tb==='b0'){ tr.style.cursor='pointer'; tr.title='click to write this parameter'; }
    for(const c of r){ const td=document.createElement('td'); td.textContent=(c===null?'':c); tr.appendChild(td); }
    body.appendChild(tr);
  }
}
let pTry=0, pStale=0;
async function loadParams(force, quiet){
  if(!quiet) setMsg('reading parameters (64 blocks, ~5 s)');
  try{ const d=await j('/api/params'+(force?'?refresh=1':''));
    if(d.error || !d.rows || !d.rows.length){
      // the bridge is often still opening right after the server starts (and, through the
      // tunnel, the first read can fail while the stream is cold): retry instead of leaving
      // the table empty (an empty table cannot be clicked)
      if(!quiet && pTry < (WEB?8:4)){ pTry++; setMsg((d.error||'no rows')+' - retry '+pTry+'/'+(WEB?8:4)+' in '+(WEB?3:2)+' s');
        setTimeout(function(){ loadParams(force); }, WEB?3000:2000); return; }
      setMsg(d.error||'no parameters'); return;
    }
    pTry = 0;
    const sc=$('p0').scrollTop;          // a live refresh must not jump back to the top
    fill('b0', d.rows, false);
    $('p0').scrollTop=sc;
    setMsg(d.rows.length+' fields'+(d.bad?(' - '+d.bad+' block(s) failed'):'')+(d.cached?(' - snapshot from '+d.when+' (refreshing)'):' - live from the board'));
    // the cPanel proxy answers from its last good copy while the tunnel is down for a moment;
    // say so (instead of letting an old table look live) and try a fresh read once, shortly
    if(d.stale){
      setMsg('CACHED copy '+(d.staleAge||0)+' s old - '+d.rows.length+' fields (tunnel busy, refreshing)');
      if(pStale<3){ pStale++; setTimeout(function(){ loadParams(true); }, 5000); }
      return;
    }
    pStale=0;
    if(d.cached && !force){ setMsg(d.rows.length+' fields - snapshot '+d.when+', reading live...'); loadParams(true); }
  }catch(e){ setMsg('read failed'); } finally { status(); }
}
async function loadVars(force, quiet){
  if(!quiet) setMsg('reading variables (320 blocks, ~25 s)');
  try{ const d=await j('/api/vars'+(force?'?refresh=1':''));
    if(d.error){ setMsg(d.error); return; }
    const sc=$('p1').scrollTop;
    fill('b1', d.rows, false);
    $('p1').scrollTop=sc;
    setMsg(d.rows.length+' fields'+(d.bad?(' - '+d.bad+' block(s) failed'):'')+(d.cached?(' - CACHED snapshot from '+d.when+' (serial off)'):' - live from the board'));
  }catch(e){ setMsg('read failed'); } finally { status(); }
}
async function loadLive(){
  try{
    const d=await j('/api/live');
    if(d.canOnly){ setMsg('serial off ('+(d.error||'')+') - showing the CAN bus'); tab(4); return; }
    if(d.error){ setMsg(d.error); return; }
    fill('b2', d.rows, true); status();
  }catch(e){}
}
async function loadCan(){
  try{ const d=await j('/api/can'); if(d.error){ setMsg(d.error); return; }
    const body=$('b3'); body.innerHTML='';
    for(const l of d.lines.slice().reverse()){
      const tr=document.createElement('tr'), td=document.createElement('td');
      td.className='mono'; td.textContent=l; tr.appendChild(td); body.appendChild(tr);
    }
    setMsg(d.total+' CAN frames'); status();
  }catch(e){}
}
async function loadCanIds(){
  try{
    const d=await j('/api/canids'); const body=$('b4'); body.innerHTML='';
    for(const r of d.rows){
      const tr=document.createElement('tr');
      for(const c of r){
        const td=document.createElement('td');
        if(typeof c==='string' && c.length>12) td.className='mono';
        td.textContent=(c===null?'':c);
        tr.appendChild(td);
      }
      body.appendChild(tr);
    }
    setMsg(d.total+' frames from '+d.rows.length+' identifiers'); status();
  }catch(e){}
}
// ---------------------------------------------------------------------------
// Live lift display + live refresh
//
// The floor is proved: 0x010 b0 (b1 repeats it) and 0x01F b0 report the same number, and it
// stepped 0,1,2 exactly at the arrival times of a real run. Calls are proved too: 0x02C b0 bit n
// = floor n. Direction is *derived* (compare the floor with the previous one, stop after 6 s of
// no change) so the arrow never claims a protocol bit we have not identified yet.
// ---------------------------------------------------------------------------
const MON={busy:false};
async function loadMonitor(){
  if(MON.busy) return;            // a 900 ms poll must not stack up while a request is retrying
  MON.busy=true;
  try{
    const d=await j('/api/monitor');
    const f=(d.floor===null||d.floor===undefined)?null:Number(d.floor);
    $('monDigit').textContent=(f===null?'-':String(f));
    // direction is a transmitted bit pair: 0x010 D4 bit4 = up, bit5 = down (uio.c UIO_Crep)
    const a=$('monArrow'), dir=(d.dir||'stop');
    a.textContent=(dir==='up'?'\u25B2':(dir==='down'?'\u25BC':(dir==='both'?'\u21C5':'\u25A0')));
    a.className=(dir==='both'?'stop':dir);
    const chips=function(list,cls){
      if(!list || !list.length) return '<span class="mondim">-</span>';
      return list.map(function(n){ return '<span class="chip '+cls+'">F'+n+'</span>'; }).join(' ');
    };
    // 0x023 is the door command (uio.c UIO_Door), 0x01D the door inputs
    let door='<span class="mondim">idle</span>';
    if(d.doorOpen) door='<span class="chip car">OPEN</span>';
    else if(d.doorClose) door='<span class="chip land">CLOSE</span>';
    $('monCalls').innerHTML=
      '<span class="mondim">car</span> '+chips(d.callsCar,'car')+
      '<span class="mondim" style="margin-left:8px">landing \u25B2</span> '+chips(d.callsLandUp,'land')+
      '<span class="mondim" style="margin-left:8px">\u25BC</span> '+chips(d.callsLandDn,'land')+
      '<span class="mondim" style="margin-left:8px">door</span> '+door;
    const age=(typeof d.ageMs==='number'&&d.ageMs>=0)?(d.ageMs<1200?'live':Math.round(d.ageMs/1000)+' s ago'):'no frames';
    $('monState').textContent='0x010 '+(d.status010||'-')+'   0x023 '+(d.car||'-')+'   0x01D '+(d.doorIn===null?'-':d.doorIn)+'   '+age;
  }catch(e){ $('monState').textContent='CAN not answering'; }
  finally{ MON.busy=false; }
}
let liveOn=false, liveTimers=[];
function toggleLive(){
  liveOn=!liveOn;
  try{ localStorage.icanLive=liveOn?'1':'0'; }catch(e){}
  const b=$('liveBtn');
  b.textContent='Live: '+(liveOn?'on':'off');
  b.style.background=liveOn?'#1f7a3d':'#2b333c';
  for(const t of liveTimers) clearInterval(t);
  liveTimers=[];
  if(!liveOn){ setMsg('live updates off'); return; }
  // A parameter page is 64 blocks x 16 bytes over a 9600 baud half-duplex line: one read takes
  // ~5 s, so 20 s is the shortest step that still leaves the link usable for the other tabs.
  // Variables are 320 blocks (~25 s) -> background refresh only every 60 s. The LCD menu costs
  // nothing (structure and values are already in memory), so it follows every 3 s.
  liveTimers.push(setInterval(function(){ if(cur===0) loadParams(true,true); }, 20000));
  liveTimers.push(setInterval(function(){ if(cur===1) loadVars(true,true); }, 60000));
  liveTimers.push(setInterval(function(){ if(cur===5) loadMenu(true); }, 3000));
  setMsg('live: parameters 20 s - variables 60 s - LCD menu 3 s (the CAN display always follows)');
}
try{ if(localStorage.icanLive==='1') setTimeout(function(){ if(!liveOn) toggleLive(); }, 1500); }catch(e){}
setInterval(loadMonitor, 900);

async function connectSerial(){
  setMsg('opening serial...');
  try{ const d=await j('/api/connect');
    if(d.ok){ setMsg('serial: '+d.identity+' - reading parameters live'); loadParams(true); }
    else { setMsg('serial unavailable: '+(d.error||'no answer')); }
  }catch(e){ setMsg('connect failed'); }
  status();
}
async function disconnectSerial(){
  try{ await j('/api/disconnect'); setMsg('serial released - CAN only'); }catch(e){}
  status();
}
function filterRows(){
  const q=$('filter').value.toLowerCase(), body=$('b'+cur);
  if(!body) return;
  for(const tr of body.rows){ tr.style.display=(!q||tr.textContent.toLowerCase().includes(q))?'':'none'; }
}
function doFilter(){ if(cur===5) filterMenu(); else filterRows(); }
// ---------------------------------------------------------------------------
// Menu (LCD) -- structure rebuilt from the firmware image (tools\fw-menu.ps1)
// ---------------------------------------------------------------------------
function setLang(n){
  // LANGUE lives at 0x0003D; the board redraws its display in that language immediately.
  // Our fault wording is the FRENCH table (iCan.vpc defines none, visupc.vpc has it), and the
  // label pool we extracted from the image is the ENGLISH side -- the note under the table
  // says which half is which, so nothing is silently mislabelled.
  setMsg('setting board language to '+(n===0?'FRANCAIS':'ANGLAIS')+' (0x0003D='+n+') ...');
  fetch('/api/write?name=LANGUE&value='+n).then(r=>r.json()).then(d=>{
    if(d.ok){ setMsg('board language set to '+(n===0?'FRANCAIS':'ANGLAIS')+' - re-reading'); loadParams(true); loadMenu(); }
    else { setMsg('language write refused: '+(d.error||'?')); }
  }).catch(e=>setMsg('language write failed: '+e));
}
// ---------------------------------------------------------------------------
// fault wording language: FR (vendor) | EN | FA (our translations, tools\i18n)
// ---------------------------------------------------------------------------
function uiLang(){ try { return localStorage.uiLang || 'FR'; } catch(e){ return 'FR'; } }
function setUiLang(l){
  try { localStorage.uiLang = l; } catch(e){}
  markUiLang(l);
  setMsg('fault wording in '+(l==='FR'?'French':(l==='EN'?'English':'Farsi')));
  loadMenu();
}
function markUiLang(l){
  for(const k of ['FR','EN','FA']){ const b=$('wf'+k); if(b) b.className=(k===l)?'':'ghost'; }
}
function renderFaultLog(d){
  const box=$('mfaultlog'); box.innerHTML='';
  const list=(d.faultLog||[]);
  const h=document.createElement('div'); h.style.fontWeight='600';
  h.textContent=list.length? ('Fault log - the last '+list.length+' stored fault(s), D0..D9 at 0x00300 + 12*n:')
                           : 'Fault log: no stored fault (D0..D9 are empty).';
  if(!list.length) h.className='dim';
  box.appendChild(h);
  if(!list.length) return;
  const tb=document.createElement('table');
  const th=document.createElement('thead');
  th.innerHTML='<tr><th>#</th><th>when</th><th>code</th><th>wording</th><th>level</th><th>altitude</th></tr>';
  tb.appendChild(th);
  const body=document.createElement('tbody');
  for(const e of list){
    const tr=document.createElement('tr');
    const cells=[e.n, e.when, e.code, (e.words||[]).join(' | '), e.pos, e.alt];
    for(let i=0;i<cells.length;i++){
      const td=document.createElement('td');
      td.textContent=(cells[i]===null||cells[i]===undefined)?'':cells[i];
      if(i===2) td.className='mono';
      if(i===3){ td.className='faultword'; td.setAttribute('dir','auto'); }
      tr.appendChild(td);
    }
    body.appendChild(tr);
  }
  tb.appendChild(body); box.appendChild(tb);
}
function renderFaults(d){
  const box=$('mfaults'); box.innerHTML='';
  const langName=(d.lang && d.lang.name)?d.lang.name:'';
  if(d.lang && d.lang.code>=0){
    $('langtxt').textContent='board language: '+langName+' (0x0003D='+d.lang.code+')';
    $('langFR').className=(d.lang.code===0)?'':'ghost';
    $('langEN').className=(d.lang.code===1)?'':'ghost';
  }
  const wl = d.uiLang || 'FR';
  const notFrench = !(d.lang && d.lang.code===0);
  const list=(d.faults||[]);
  const head=document.createElement('div');
  head.style.fontWeight='600';
  if(list.length){
    head.textContent='Active faults (DEFAUT 0x00800 / DEF1 0x00822), wording: '+wl+':';
  } else {
    head.textContent='Active faults: none on DEFAUT 0x00800 / DEF1 0x00822.';
    head.className='dim';
  }
  box.appendChild(head);
  for(const f of list){
    const row=document.createElement('div');
    row.className='faultword';
    row.setAttribute('dir','auto');
    row.textContent=f[0]+' @'+f[1]+'   ->   '+f[2];
    box.appendChild(row);
  }
  const note=document.createElement('div');
  note.className='dim';
  if(wl==='FA'){
    note.textContent='Farsi is a page-only language: the board\'s LANGUE table (0x0003D) has no Persian '+
                     'entry, so its own LCD keeps its language while this page shows Farsi.';
  } else if(list.length && wl==='FR' && notFrench){
    note.textContent='The board is set to '+langName+' while this page shows the French vendor table '+
                     '(visupc.vpc @Defaut). Press EN for our English translation, FA for Farsi.';
  } else if(list.length && wl==='EN'){
    note.textContent='English wording = our translation of the French vendor table (tools\\i18n\\ican-faults.csv), '+
                     'not yet the board\'s own English strings.';
  }
  if(note.textContent) box.appendChild(note);
}
let menuLoaded=false, uiText={};
function manualOf(r){
  // order of preference, and never empty:
  //   1. the short description harvested from the vendor manual (tools\manual-desc.ps1)
  //   2. the LCD wording we extracted from the firmware image (candidate)
  //   3. what the definition itself says: the engineering limit, or "flag of <parent>"
  if(r.desc) return r.desc;
  if(r.cand) return 'wording? '+r.cand;
  if(r.kind==='flag') return (uiText.flagof||'flag of')+' '+(r.pname||'');
  if(r.limit!==''&&r.limit!==null&&r.limit!==undefined) return (uiText.max||'max')+' '+r.limit+(r.unit?(' '+r.unit):'');
  return '';
}
function detailOf(r){
  if(r.opts)  return r.opts;
  if(r.flags) return 'flags: '+r.flags;
  return '';
}
async function loadMenu(quiet){
  const note=$('mnote');
  if(note && !quiet) note.textContent='loading menu...';
  if(!quiet) setMsg('loading the reconstructed menu...');
  try{
    const d=await j('/api/menu?lang='+uiLang());
    if(d.error){ setMsg(d.error); if(note) note.textContent=d.error; return; }
    uiText=d.ui||{};
    markUiLang(d.uiLang||uiLang());
    renderFaults(d);
    renderFaultLog(d);
    const body=$('b5');
    const sc=$('p5').scrollTop;           // a live refresh must not jump back to the top
    body.innerHTML='';
    let sect=null;
    for(const r of d.rows){
      if(r.s!==sect){
        sect=r.s;
        const h=document.createElement('tr'); h.className='sect';
        const hd=document.createElement('td'); hd.colSpan=5;
        const title=(r.ts||r.s);
        hd.textContent=(r.f && r.f!=='GENERAL')?(title+'   ('+r.f+')'):title;
        h.setAttribute('dir','auto');
        h.appendChild(hd); body.appendChild(h);
      }
      const tr=document.createElement('tr');
      const tdL=document.createElement('td');
      const lbl=(r.tlabel||r.label);
      if(r.kind==='flag'){ tdL.className='bit'; tdL.textContent='- '+lbl; }
      else { tdL.textContent=lbl; }
      if(r.tlabel && r.tlabel!==r.label) tdL.title=r.label;
      tdL.setAttribute('dir','auto');
      const tdA=document.createElement('td'); tdA.className='mono'; tdA.textContent=r.addr;
      const tdV=document.createElement('td');
      tdV.textContent=(r.value===''?'':(r.value+(r.unit?(' '+r.unit):'')));
      const tdD=document.createElement('td'); tdD.className='dim'; tdD.textContent=detailOf(r);
      const tdM=document.createElement('td'); tdM.className='man'; tdM.textContent=manualOf(r);
      tr.appendChild(tdL); tr.appendChild(tdA); tr.appendChild(tdV); tr.appendChild(tdM); tr.appendChild(tdD);
      if(r.write && r.value!==''){ tr.style.cursor='pointer'; tr.title='click to write '+r.label;
        tr.onclick=(function(rr){ return function(){ openWrite(rr.pname||rr.label, rr.addr, rr.raw, rr.value, rr.unit); }; })(r); }
      body.appendChild(tr);
    }
    if(!quiet){
      const pool=$('mpool'); pool.innerHTML='';
      for(const p of d.pool){
        const tr=document.createElement('tr');
        for(const c of p){ const td=document.createElement('td'); td.textContent=c; tr.appendChild(td); }
        pool.appendChild(tr);
      }
      $('mnote').textContent='Menu rebuilt from '+d.source.image+' on '+d.when+' - '+d.counts.items+
        ' items in '+d.counts.sections+' sections, '+d.counts.poolStrings+' wording strings. '+
        d.source.note+'. Options come from iCan.vpc (exact); "wording?" entries are candidates only. '+
        d.source.board+'.';
    }
    menuLoaded=true;
    setMsg(d.counts.items+' menu items - values from the '+(d.when?'current snapshot':'board'));
    doFilter();
    $('p5').scrollTop=sc;
  }catch(e){
    // never fail silently: an exception here used to leave the tab completely empty
    const m='menu render failed: '+e.message;
    setMsg(m);
    if(note) note.textContent=m+'  (press Ctrl+F5 to reload the page, then "Reload menu")';
  }
}
function filterMenu(){
  const q=$('filter').value.toLowerCase(), body=$('b5');
  if(!body) return;
  let sectRow=null, sectHit=false;
  const rows=Array.prototype.slice.call(body.rows);
  for(const tr of rows){
    if(tr.className==='sect'){ if(sectRow) sectRow.style.display=sectHit?'':'none'; sectRow=tr; sectHit=false; continue; }
    const hit=(!q||tr.textContent.toLowerCase().includes(q));
    tr.style.display=hit?'':'none';
    if(hit) sectHit=true;
  }
  if(sectRow) sectRow.style.display=sectHit?'':'none';
  const pool=$('mpool');
  if(pool) for(const tr of pool.rows){ tr.style.display=(!q||tr.textContent.toLowerCase().includes(q))?'':'none'; }
}
// The filter box is empty by design, but Chrome's password manager sometimes fills it with the
// saved login for this site (autocomplete="off" is only a hint there). If nothing was typed
// within a second of load, empty it again -- twice, because Chrome can fill it late.
(function(){
  const f=$('filter'); if(!f) return;
  let typed=false;
  ['keydown','paste','input','drop'].forEach(function(ev){ f.addEventListener(ev, function(){ typed=true; }, true); });
  [900, 2600].forEach(function(ms){
    setTimeout(function(){ if(!typed && f.value!==''){ f.value=''; try{ doFilter(); }catch(e){} } }, ms);
  });
})();
// Web mode: the tunnel is cold until something uses it -- the *first* request after a pause
// takes ~20 s (and sometimes dies with cloudflared's "error code: 502"), while the request right
// after it answers in ~1 s. So warm the stream with the tiny /api/health answer before asking
// for the 18 KB parameter page; otherwise that first read starts cold and the table stays empty.
async function warm(){
  for(let i=0;i<16;i++){
    try{
      const r=await fetch('/api/health',{cache:'no-store'});
      const d=await r.json();
      if(d && d.ok) return true;
    }catch(e){}
    setMsg('waiting for the tunnel ('+(i+1)+'/16) ...');
    await new Promise(res=>setTimeout(res,1500));
  }
  return false;
}
(async function(){
  if(WEB){ setMsg('connecting through the tunnel ...'); await warm(); }
  status();
  setTimeout(function(){ loadParams(false); }, WEB?300:1500);
})();
// Web mode: Cloudflare tears an idle tunnel stream down after a few seconds, and the next
// request then waits ~20 s for the connector to be found again -- which is what made the page
// say "link lost" and the LCD menu look empty. A 6 s ping of /api/health (tiny, no serial
// traffic) keeps the stream warm, so clicking a tab answers immediately.
if(WEB){
  setInterval(function(){
    if(document.hidden) return;
    fetch('/api/health',{cache:'no-store'}).then(function(r){ return r.json(); })
      .then(function(d){ if(d && d.ok && $('ident').textContent==='connecting') status(); })
      .catch(function(){});
  }, 6000);
}
// deep link: /#menu opens the LCD menu tab straight away (bookmarkable, and it makes the
// tab testable from a headless browser). #menu-fa / #menu-en / #menu-fr also preselect the
// wording language, so a link can be shared that already shows the wanted language.
if(location.hash.indexOf('#menu')===0){
  // anchored on purpose: a loose /(fa|fr|en)/ match picked up the "en" inside "#menu-fa"
  const mh=location.hash.match(/^#menu(?:[-_](fr|en|fa))?$/i);
  if(mh && mh[1]){ try{ localStorage.uiLang=mh[1].toUpperCase(); }catch(e){} }
  setTimeout(function(){ tab(5); }, 200);
}
</script>
<div id="wpop2" style="display:none;position:fixed;left:0;top:0;right:0;bottom:0;background:#000a;align-items:center;justify-content:center;z-index:21">
  <div style="background:#1e2329;border:1px solid #33475e;border-radius:8px;padding:16px;min-width:320px">
    <div id="wpTitle" style="font-weight:600;margin-bottom:6px"></div>
    <div id="wpCur" style="font-size:12px;color:#9fb4c8;margin-bottom:10px"></div>
    <label style="font-size:12px">New value<br>
      <input id="wpVal" type="text" autocomplete="off" data-lpignore="true" data-1p-ignore="true" style="width:100%;padding:6px;margin:4px 0 10px;background:#11151a;border:1px solid #2c343d;color:#e6e6e6;border-radius:6px">
    </label>
    <div style="display:flex;gap:8px;justify-content:flex-end">
      <button class="ghost" onclick="closeW()">Cancel</button>
      <button onclick="writeGo()">Write</button>
    </div>
    <div id="wpMsg" style="margin-top:10px;font-size:12px;color:#8fb8ff"></div>
  </div>
</div>
<div id="wpop" style="display:none;position:fixed;left:0;top:0;right:0;bottom:0;background:#000a;align-items:center;justify-content:center;z-index:20">
  <div style="background:#1e2329;border:1px solid #33475e;border-radius:8px;padding:16px;min-width:340px">
    <div style="font-weight:600;margin-bottom:10px">Dongle WiFi</div>
    <label style="font-size:12px">Network (SSID)<br>
      <input id="wssid" type="text" autocomplete="off" style="width:100%;padding:6px;margin:4px 0 10px;background:#11151a;border:1px solid #2c343d;color:#e6e6e6;border-radius:6px">
    </label>
    <label style="font-size:12px">Password<br>
      <input id="wpass" type="password" autocomplete="new-password" data-lpignore="true" data-1p-ignore="true" style="width:100%;padding:6px;margin:4px 0 10px;background:#11151a;border:1px solid #2c343d;color:#e6e6e6;border-radius:6px">
    </label>
    <div style="display:flex;gap:8px;justify-content:flex-end">
      <button class="ghost" onclick="wifiClose()">Cancel</button>
      <button onclick="wifiGo()">Connect dongle</button>
    </div>
    <div id="wmsg" style="margin-top:10px;font-size:12px;color:#8fb8ff"></div>
  </div>
</div>
<script>
function wifiBox(){ document.getElementById('wpop').style.display='flex';
  document.getElementById('wmsg').textContent='';
  fetch('/api/wifi').then(r=>r.json()).then(d=>{
    if(d.ssid && d.ssid!=='-') document.getElementById('wssid').value=d.ssid;
    document.getElementById('wmsg').textContent='state: '+(d.state||'?')+(d.ip&&d.ip!=='-'?('  '+d.ip+':'+d.port):'');
  }).catch(()=>{});
}
function wifiClose(){ document.getElementById('wpop').style.display='none'; }
function wifiGo(){
  var s=document.getElementById('wssid').value, p=document.getElementById('wpass').value;
  if(!s){ document.getElementById('wmsg').textContent='give a network name'; return; }
  document.getElementById('wmsg').textContent='connecting, up to 20 s ...';
  fetch('/api/wifi?ssid='+encodeURIComponent(s)+'&pass='+encodeURIComponent(p))
    .then(r=>r.json()).then(d=>{
      document.getElementById('wmsg').textContent = d.ok
        ? ('up: '+d.ip+':'+d.port+'  ('+d.ssid+')')
        : ('state: '+(d.state||'?')+(d.error?('  '+d.error):''));
      if (d.ok) {
        // remember it across reloads and show it in the header, then close the popup
        try { localStorage.wifiIp = d.ip; localStorage.wifiSsid = d.ssid; } catch(e) {}
        var wb = document.getElementById('wifi');
        if (wb) wb.textContent = 'WiFi ' + d.ip + ':' + d.port;
        setTimeout(wifiClose, 1200);
      }
      setMsg(d.ok?('dongle wifi up '+d.ip+':'+d.port):('dongle wifi: '+(d.state||d.error)));
      status();
    }).catch(e=>{ document.getElementById('wmsg').textContent='error '+e; });
}
// ---------------------------------------------------------------------------
// click a parameter row -> popup with its current value and a write box
// ---------------------------------------------------------------------------
var wsel = null;
function openWrite(name, addr, raw, cur, unit){
  wsel = {name:name, addr:addr};
  document.getElementById('wpTitle').textContent = name + '  (' + addr + ')';
  document.getElementById('wpCur').textContent = cur + (unit?(' '+unit):'') + '   raw ' + raw;
  var i = document.getElementById('wpVal');
  i.value = '';
  i.placeholder = cur;
  document.getElementById('wpMsg').textContent = '';
  document.getElementById('wpop2').style.display = 'flex';
  i.focus();
}
function closeW(){ document.getElementById('wpop2').style.display='none'; }
function writeGo(){
  if(!wsel) return;
  var v = document.getElementById('wpVal').value.trim();
  if(v === ''){ document.getElementById('wpMsg').textContent = 'give a value'; return; }
  document.getElementById('wpMsg').textContent = 'writing ...';
  fetch('/api/write?name='+encodeURIComponent(wsel.name)+'&value='+encodeURIComponent(v))
    .then(r=>r.json()).then(d=>{
      if(d.ok){
        document.getElementById('wpMsg').textContent = 'written: raw ' + d.raw + ' (' + d.bytes + ' byte(s))';
        setMsg('wrote ' + wsel.name + ' = ' + v);
        setTimeout(closeW, 900);
        loadParams(true);
      } else {
        document.getElementById('wpMsg').textContent = 'failed: ' + (d.error||'?');
      }
    }).catch(e=>{ document.getElementById('wpMsg').textContent = 'error ' + e; });
}
// one delegated handler: any row of the parameters table (tbody id="b0")
document.addEventListener('click', function(e){
  var tr = e.target && e.target.closest ? e.target.closest('tr') : null;
  if(!tr || !tr.parentNode || tr.parentNode.id !== 'b0') return;
  var td = tr.querySelectorAll('td');
  if(td.length < 7) return;
  openWrite(td[1].textContent, td[0].textContent, td[3].textContent, td[4].textContent, td[5].textContent);
});
// show the remembered WiFi link as soon as the page loads
try { if (localStorage.wifiIp) { var wb0 = document.getElementById('wifi');
      if (wb0) wb0.textContent = 'WiFi ' + localStorage.wifiIp + ':8089'; } } catch(e) {}
</script>
</body></html>
'@

# ---------------------------------------------------------------------------
# start
# ---------------------------------------------------------------------------

$count = Import-Definitions
Write-Output ('definitions: ' + $count + ' fields, ' + $script:Enums.Count + ' enum tables')
$i18nCount = Import-FaultI18n
Write-Output ('fault i18n : ' + $i18nCount + ' codes in FR/EN/FA (tools\i18n\ican-faults.csv)')
$descCount = Import-ManualDesc
Write-Output ('manual txt : ' + $descCount + ' short descriptions (out\ican-manual-desc.csv)')
$menuI18nCount = Import-MenuI18n
Write-Output ('menu i18n  : ' + $menuI18nCount + ' texts FR/EN/FA (tools\menu-i18n.ps1)')

# last snapshots, so the tables still work without the serial cable
$script:ParamsBuf = Load-Cache $script:ParamsCache 0x400
$script:VarsBuf   = Load-Cache $script:VarsCache 0x1C00
if ($script:ParamsBuf) { $script:ParamsWhen = (Get-Item -LiteralPath $script:ParamsCache).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') }
if ($script:VarsBuf)   { $script:VarsWhen   = (Get-Item -LiteralPath $script:VarsCache).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') }
$script:VarsFromDisk = ($null -ne $script:VarsBuf)
Write-Output ('cached snapshots : params=' + [bool]$script:ParamsBuf + ' vars=' + [bool]$script:VarsBuf)

# The dongle's WiFi address is never written into a script: tools\can\dongle-ip.ps1 re-tests the
# remembered address, tries mDNS, then sweeps this PC's own subnets and caches the answer in
# out\ican-wifi.txt (the file the WiFi tab provisions). No answer just means the CAN tabs stay
# empty - the serial/UART paths need no address at all.
$wifiFile = Join-Path $script:OutDir 'ican-wifi.txt'
$finder   = Join-Path $PSScriptRoot 'can\dongle-ip.ps1'
if (Test-Path -LiteralPath $wifiFile) {
    $saved = (Get-Content -LiteralPath $wifiFile -Raw).Trim()
    if ($saved -match '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$') { $script:NetIp = $saved }
}
if (Test-Path -LiteralPath $finder) {
    # No -Quiet: when nothing is found the finder's own lines are the only explanation the user gets
    # (blocked sockets, which subnets were swept, whether the cached address answered). On success
    # they are suppressed again so the banner stays readable.
    $findLog = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $finder 2>$null)
    $found   = ''
    if ($findLog.Count -gt 0) { $found = [string]$findLog[-1] }
    if ($found -match '^\d+\.\d+\.\d+\.\d+$') { $script:NetIp = $found }
    else { foreach ($ln in $findLog) { Write-Output ('  ' + $ln) } }
}
if ($script:NetIp) { Write-Output ('dongle wifi  : ' + $script:NetIp + ':8089 (params) / :8090 (CAN)') }
else { Write-Output 'dongle wifi  : not found on this network (press "use wifi link" once, or -BoardVia serial)' }

# The transport is NOT picked here on purpose: the page's "use wifi link" button sets it (via=net),
# and -BoardVia/-Dongle on the command line override it. Start-up only discovers the address above.
if ($script:BoardPort -or $script:BoardVia -eq 'dongle' -or $script:BoardVia -eq 'net') {
    if (Get-BoardLink) { Write-Output ('board on ' + $script:BoardName + ' : ' + $script:Identity) }
    else { Write-Output ('board unavailable: ' + $script:BoardErr) }
} else {
    Write-Output 'CAN-only mode (press "use wifi link" in the page, or start with -BoardVia net / -Port COM1)'
}

if (-not $NoDongle) {
    Open-Dongle $Dongle
    if ($script:DongleSp) { Write-Output ('dongle open on ' + $Dongle + ' (100 kbit/s, USB)') }
    elseif ($script:NetIp) { Write-Output ('dongle CAN   : ' + $script:NetIp + ':8090 over WiFi (opened on first CAN poll)') }
    else { Write-Output 'dongle not available - the CAN tabs will stay empty' }
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $HttpPort)
$listener.Start()
$url = 'http://127.0.0.1:' + $HttpPort + '/'
# The URL list is printed by the start module (tools\start-gui.ps1) before this server comes up; here we only
# honour the -Open* switches, so the banner is not printed twice.
if ($Open) { Start-Process $url }
if ($OpenLcd) { Start-Process ('http://127.0.0.1:' + $HttpPort + '/lcdui') }
if ($OpenCanlab) { Start-Process ('http://127.0.0.1:' + $HttpPort + '/canlab') }
if ($OpenFlash) {
    # the LCD-node flashing page: upload a .hex/.bin and program the node over the FTDI
    Start-Process ('http://127.0.0.1:' + $HttpPort + '/flash')
}

# Second port for the lift panel: one thread serves both sockets, so the two pages share the
# board link, the CAN socket and the transmit guard instead of fighting over them. Polling
# Pending() costs 25 ms of latency and keeps a quiet port from blocking the other one.
$panelListener = $null
if (-not $NoPanel -and $PanelPort -gt 0 -and $PanelPort -ne $HttpPort) {
    try {
        $panelListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $PanelPort)
        $panelListener.Start()
        Write-Output ('panel   http://127.0.0.1:' + $PanelPort + '/panel')
        if ($OpenPanel) { Start-Process ('http://127.0.0.1:' + $PanelPort + '/panel') }
    } catch {
        $panelListener = $null
        Write-Output ('panel port ' + $PanelPort + ' not available: ' + $_.Exception.Message)
    }
}

while ($true) {
    $client = $null
    if ($listener.Pending()) { $client = $listener.AcceptTcpClient() }
    elseif ($panelListener -and $panelListener.Pending()) { $client = $panelListener.AcceptTcpClient() }
    else { Start-Sleep -Milliseconds 25; continue }
    try {
        # Without these, a connector that opens a socket and stays silent blocks the whole
        # server (it accepts one connection at a time) and Cloudflare answers 502 after ~20 s.
        # The timeout only bounds the *request line*: the tunnel keeps idle pooled connections
        # open, and with 20 s every parked connection stalled every other client for 20 s (the
        # page then timed out with an empty reply). A real request arrives immediately.
        $client.ReceiveTimeout = 1500
        $client.SendTimeout    = 120000
        $stream = $client.GetStream()
        $line = Read-RequestLine $stream
        if ($line) { Invoke-Route $stream $line }
    } catch {
        # a browser aborting a connection is not an error, but log it: a silent death of the
        # server is impossible to diagnose otherwise
        try { [System.IO.File]::AppendAllText((Join-Path $script:Repo 'tools\out\web-errors.log'),
              ((Get-Date).ToString('HH:mm:ss') + ' ' + $_.Exception.Message + "`r`n")) } catch { }
    } finally {
        try { $client.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Both) } catch { }
        try { $client.Close() } catch { }
    }
}

