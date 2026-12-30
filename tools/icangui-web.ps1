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
[int]    $PanelPort = 0,            # 0 = one port for everything: /panel and every /panel/* route are served
                                    # on -HttpPort like all other pages (the panel used to sit on 8087, which
                                    # made cross-page links, the CAN doctor's fetch and the tunnel config
                                    # fragile). Pass -PanelPort 8087 only to keep an old bookmark alive.
[switch] $NoPanel,                  # no second port at all (already the default: PanelPort = 0)
    [string] $DefsCsv  = '',
    [string] $Auth     = '',          # 'user:pass' -> HTTP Basic auth on every route (use with a tunnel)
    [switch] $ReadOnly,               # refuse /api/write - recommended when reachable from the internet
    [switch] $WebMode,                # the page is reached through a reverse proxy (tunnel/cPanel):
                                      # gzip big answers, keep the link warm, be patient with retries
    [switch] $Open,
    [switch] $OpenPanel,                # also open the lift panel page (/panel - same port as the rest) on start
    [switch] $OpenLcd,                  # also open the LCD-node designer (/lcdui) on start
    [switch] $OpenFlash,                # also open the LCD-node flash page (/flash) on start
[switch] $OpenCanlab,               # also open the CAN lab page (/canlab) on start
[switch] $OpenDoctor,               # also open the LCD-node CAN doctor page (/candoctor) on start
    [switch] $NoDongle,
    # V4.7: the pid of the launcher (start-gui.ps1).  The server checks it once a second and, when it
    # is gone (window closed with X, Ctrl+C, launcher killed), closes the dongle and exits - a server
    # that outlived its window kept 8088 for ever and the next start printed "stopping previous
    # server pid N".  0 = watch nobody (started by hand).
    [int]    $OwnerPid = 0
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
# V4.7: Get-BoardLink() reads $script:Dongle (it was never assigned before - the USB dongle transport
# only worked when $script:DongleSp had already been opened elsewhere).  Both transports must work.
$script:Dongle = $Dongle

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
# V2.47: the dongle's SLCAN server accepts ONE client, and the server keeps that client open for its own CAN
# features - so any page that polls CAN (/api/monitor from the CAN doctor every 3 s, /api/cantrace) would hold
# the socket while a pack upload or a doctor window wants it. That is the whole "no answer from the dongle on
# 192.168.1.52:8090 within 1.5 s" while ping answered fine, and it is why the CAN upload worked yesterday (no
# such page existed) and stopped working today. While this deadline is in the future, the polling routes do not
# touch the socket at all; the owning operation sets it for its own duration and it expires by itself, so no
# early return can leave it stuck.
$script:CanBusyUntil = [datetime]::MinValue
$script:CanClient = $null

# ---- V4.7: the live LCD mirror -----------------------------------------------------------------------
# The iCAN controller PUSHES its screen on the same 9600 8N1 UART the parameter link uses: STX (0x02)
# ... ETX (0x03) frames whose payload is seven 22-char rows (0..6, each starting with its row number),
# then '7' + 38 hex chars (row 7, an attribute/state field) and a 2-char 'F<n>' trailer.  Measured
# 2026-12-28: work\v47\ICAN_MENU_PROTOCOL_2026-12-28.md.  The board only sends the rows that change
# until it receives the '50' identify, after which it streams the whole screen.
# Every byte that crosses the board link (the Send-Frame drain and every Read-Frame byte) is fed to
# this decoder, so the LCD tab needs no connection of its own - one port, one dongle owner (USB or WiFi).
$script:LcdRows   = @('', '', '', '', '', '', '')
$script:LcdRow7   = ''
$script:LcdTail   = ''
$script:LcdFrames = 0
$script:LcdF1     = 0
$script:LcdOther  = 0
$script:LcdPolls  = 0                               # 'B' polls sent by /api/screen
$script:LcdRxBytes = 0                              # bytes that reached the decoder
$script:LcdOtherLast = ''                  # last payload that was neither a screen frame nor 'F1'
$script:LcdOtherRing = New-Object System.Collections.ArrayList
$script:LcdLast   = [datetime]::MinValue      # last screen frame decoded
$script:LcdFull   = [datetime]::MinValue      # last frame that carried row 0 (the whole screen)
$script:LcdIdent  = [datetime]::MinValue      # last '50' we sent from the LCD tab
$script:LcdLinkTry = [datetime]::MinValue     # last attempt to bring the board link up for the LCD tab
$script:LcdCur    = New-Object System.Collections.Generic.List[byte]
# V2.48: the bit rate the SERVER opens the dongle with. This was hard-coded "S3" (100 kbit/s) inside
# Drain-Can, so every route that polls the bus (/canlab, /candoctor's controller strip, /api/cantrace)
# opened it at 100 kbit/s and was deaf to a node built with -Define CAN_RATE_KBPS=500 - while the doctor's
# own tool, which takes --kbps, could see it. That is the "the doctor found the node once, now it finds
# nothing" report. One rate, remembered in tools\out\can-kbps.txt, shared by every route.
$script:CanKbps = 100
try {
    $script:CanKbpsFile = Join-Path $script:OutDir 'can-kbps.txt'
    if (Test-Path -LiteralPath $script:CanKbpsFile) {
        $kbpsTxt = (Get-Content -LiteralPath $script:CanKbpsFile -Raw).Trim()
        if ($kbpsTxt -match '^\d+$') { $script:CanKbps = [int]$kbpsTxt }
    }
} catch { }
# When the dongle refuses 8090 there is nothing to wait for, but every CAN route used to pay the full connect
# timeout for its own attempt - and this server answers one request at a time, so a dead 8090 turned every
# click into a ~9 s wait. Remember the failure for a few seconds and answer instantly instead.
$script:CanLinkDownUntil = $null
$script:CanLinkDownWhy   = ''
$script:CanLastPump      = $null       # last time the kernel read the link (see the idle close in Can-Pump)
$script:CanSlcanAlive    = $false      # true only after the V probe answered: a TCP connect alone proves nothing
$script:FlashProc = $null          # the child process of /flash (tools\lcd-flash-romloader.ps1)
$script:FlashLog  = ''             # its stdout, polled by /api/flash/log
# /canlab -- the LCD node's CAN bench (watch + ping). Kept apart from CanLines/CanIds so opening the
# CAN tab cannot steal the rows this page is showing.
$script:Lab       = New-Object 'System.Collections.Generic.List[object]'   # ring: t, id, dlc, data, kind
$script:LabSeen   = 0              # $script:CanTotal already copied into the ring
$script:LabCall   = 0              # DLC-1 frames seen = a landing call, or its release
$script:LabAnswer = 0              # 0x2A1 frames seen = the node answering
$script:LabAlive  = 0              # 0x7E1 frames seen = a node answering the CAN doctor's 0x7E0
$script:LabSent   = 0              # frames THIS SERVER sent (SLCAN does not echo them, so we record them)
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
# Phase 3: maintenance server
#
# One CanCom manager, one SLCAN connection, the /api/maint/* routes and the background suspension live in
# work\phase3\maint-server.ps1. It is dot-sourced HERE, into this script's scope, so the routes and the
# polling paths share the same $script:CanStream and the same ownership state - a second copy would be a
# second owner of a socket the dongle only grants once.
# ---------------------------------------------------------------------------
. (Join-Path $script:NodeDir 'work\phase3\maint-server.ps1')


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

function Set-LcdFloorCan([int]$floor) {
    # APPLY_FLOOR: OP_APPLY (0x05) with arg 5 -> floor_base = arg & 0x3F   (proto.h:83, proto.c:372-373)
    #     [op, cmd, arg, 0,0,0,0,0]   ->   05 05 <floor> 00 00 00 00 00
    # Same contract as Set-LcdModeCan above: the caller is told "sent AND acknowledged", or why not.
    # This is the CAN side of "identify a node that has no graphics, then give it its floor".
    $n0  = $script:CanTraceN
    $hex = ('0505{0:X2}0000000000' -f ($floor -band 0x3F))
    if (-not (Send-CanFrame 0x2A0 $hex)) {
        return [pscustomobject]@{ ok = $false; via = 'can'; floor = $floor
            error = 'no CAN link: the WiFi SLCAN dongle is not reachable (see the WiFi tab).' }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 900) {
        Drain-Can | Out-Null
        foreach ($r in $script:CanTrace) {
            if ($r.n -le $n0) { continue }
            if ($r.id -eq '2A1' -and $r.data.StartsWith('00')) {
                return [pscustomobject]@{ ok = $true; via = 'can'; floor = $floor; ack = $true }
            }
        }
        Start-Sleep -Milliseconds 40
    }
    return [pscustomobject]@{ ok = $false; via = 'can'; floor = $floor
        error = 'APPLY_FLOOR was sent on 0x2A0 but the node did not ack on 0x2A1 within 900 ms - is this node on the bus at the rate the bus selector says?' }
}

function Set-LcdFloorV46([string]$uid, [int]$floor) {
    # V4.6 REFUSES a session-less APPLY_FLOOR on CAN (op_needs_session -> silent), so ONE node has to be
    # set the V4.6 way: tools\lcd-can-v46-floor.js --uid ... --floor ...
    #   'S' trio at 100 kbit/s -> SID_ACK, broadcast wake, TARGET_SID session at 500 kbit/s,
    #   OP_APPLY APPLY_FLOOR with the session id in d7, ACK -> floor saved, SID dropped, 100 kbit/s.
    # The tool then waits out PROG_IDLE_MS (32 s) so the bus is clean for the next action (~45 s a node).
    # V4.7: this is what the CAN doctor's "learn floor from the next call" uses after the legacy
    # broadcast was refused, so the floor really lands on the node that pressed the button.
    $r = [ordered]@{ ok = $false; via = 'can-v46'; uid = $uid; floor = $floor; exit = -1; log = ''; error = '' }
    $js = Join-Path $script:NodeDir 'tools\lcd-can-v46-floor.js'
    if (-not (Test-Path -LiteralPath $js)) { $r.error = 'lcd-can-v46-floor.js missing'; return [pscustomobject]$r }
    if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
    $script:CanBusyUntil = (Get-Date).AddSeconds(75)
    $wargs = @($js, '--uid', $uid, '--floor', "$floor")
    if ($script:NetIp) { $wargs += @('--host', "$($script:NetIp)") }
    $oj = Join-Path $script:OutDir 'doctor-floor.out'
    $ej = Join-Path $script:OutDir 'doctor-floor.err'
    try {
        $p = Start-Process node -ArgumentList $wargs -NoNewWindow -PassThru `
                -RedirectStandardOutput $oj -RedirectStandardError $ej
        # Wait-Child (polling HasExited), NOT WaitForExit: with redirected stdout the .NET wait does not
        # return in this host and ExitCode stayed 0 - a failed sequence (exit 7, "no session ACCEPT")
        # was reported as ok:true (measured 14:34).
        $finished = Wait-Child $p 90000
        if (-not $finished) { try { $p.Kill() } catch { }; $r.error = 'the V4.6 floor tool did not finish within 90 s' }
        try { $r.exit = [int]$p.ExitCode } catch { }
        $outTxt = Get-Content -LiteralPath $oj -Raw -ErrorAction SilentlyContinue
        $errTxt = Get-Content -LiteralPath $ej -Raw -ErrorAction SilentlyContinue
        $lines = @()
        if ($outTxt) { $lines = @($outTxt -split "`r?`n" | Where-Object { $_.Trim() }) }
        $r.log = (($lines | Select-Object -Last 2) -join ' | ').Trim()
        # ExitCode is NOT the proof here: with Start-Process -PassThru (redirected stdout, no
        # WaitForExit()) it read 0 for a run that died with "cannot reach the CAN dongle" / "no session
        # ACCEPT" (measured 14:34 and 14:39).  The tool prints the line below ONLY after the node
        # acknowledged (lcd-can-v46-floor.js:286), so that marker is what `ok` is made of.
        $done = ($outTxt -and ($outTxt -match ('DONE uid ' + [regex]::Escape($uid) + ' floor ' + $floor + '\b')))
        if ($done) { $r.ok = $true }
        elseif (-not $r.error) {
            $e = ''
            foreach ($l in @(($errTxt + "`n" + $outTxt) -split "`r?`n")) {
                if ($l -match 'ERROR|refused|FAILED|no SID_ACK|no session') { $e = $l.Trim() }
            }
            if (-not $e -and $lines.Count -gt 0) { $e = [string]$lines[-1] }
            $r.error = ('V4.6 floor write failed (exit ' + $r.exit + '): ' + $e)
        }
    } catch { $r.error = $_.Exception.Message }
    return [pscustomobject]$r
}

# ---- V4.7: THE DONGLE GATEWAY -----------------------------------------------------------------
# Every byte that reaches the board leaves through Send-Frame and every answer comes back through
# Read-Frame - that pair IS the gateway.  Both now watch the link: the dongle's Wi-Fi bridge serves
# ONE client, so when the ESP32 resets, Wi-Fi roams or a socket is reset, every later write fails
# with "existing connection was forcibly closed" while the dead object stayed in $script:Board, and
# the GUI looked dead until it was restarted (measured 2026-12-29 11:19: the link had to be restored
# by power-cycling the dongle).  Now the first write/read error closes the link and reopens it
# (Repair-BoardLink, at most once every 3 s) and the failed frame is sent again on the new link.
$script:BoardLastOk  = [datetime]::MinValue      # last successful write
$script:BoardRepairs = 0                         # how many times the gateway had to reopen the link
$script:BoardRepairAt = [datetime]::MinValue     # last repair attempt (throttle)

function Repair-BoardLink {
    if (((Get-Date) - $script:BoardRepairAt).TotalSeconds -lt 3) { return $false }
    $script:BoardRepairAt = Get-Date
    $script:BoardRepairs++
    try { Close-Board } catch { }
    $script:BoardErr = 'link lost - reconnecting'
    try {
        if (Get-BoardLink) { return $true }
    } catch { }
    return $false
}

function Close-Board {
    if ($script:NetStream) { try { $script:NetStream.Close() } catch { } ; $script:NetStream = $null }
    if ($script:NetClient) {
        # tell the dongle the client is gone (its 8089 server serves one client at a time)
        try { $script:NetClient.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Both) } catch { }
        try { $script:NetClient.Close() } catch { } ; $script:NetClient = $null
    }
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
    # V4.7 gateway: a write on a dead socket (the dongle reset / Wi-Fi dropped) used to be a silent
    # failure for the rest of the session.  Now: on error reopen the link (Repair-BoardLink) and send
    # the same frame once more.
    for ($tryNo = 1; $tryNo -le 2; $tryNo++) {
        try {
            if ($script:NetStream) {
                # WiFi transport: the dongle's TCP server carries exactly the same bytes.
                # Drain anything the previous exchange left behind, otherwise the next reply is read
                # with a stale prefix and every block check fails.  V4.7: the drained bytes are NOT
                # thrown away - the board pushes its LCD screen on this same line, so they go to the
                # LCD decoder.
                try {
                    $drained = New-Object System.Collections.Generic.List[byte]
                    $dg = 0
                    while ($script:NetStream.DataAvailable -and $dg -lt 4096) { $drained.Add([byte]$script:NetStream.ReadByte()); $dg++ }
                    if ($drained.Count -gt 0) { Add-LcdBytes $drained.ToArray() }
                } catch { }
                $script:NetStream.Write($bytes, 0, $bytes.Length)
                $script:NetStream.Flush()
            } else {
                # V4.7: DiscardInBuffer() used to swallow the pushed screen frames - read them into
                # the LCD decoder instead (same effect on the reply: the buffer is empty before the write).
                try {
                    $dn = $script:Board.BytesToRead
                    if ($dn -gt 0) {
                        $db = New-Object byte[] $dn
                        $dr = $script:Board.Read($db, 0, $dn)
                        if ($dr -gt 0) { Add-LcdBytes $db[0..($dr - 1)] }
                    }
                } catch { }
                $script:Board.Write($bytes, 0, $bytes.Length)
            }
            $script:BoardLastOk = Get-Date
            return
        } catch {
            $script:BoardErr = 'send failed: ' + $_.Exception.Message
            if ($tryNo -eq 1 -and (Repair-BoardLink)) { continue }
            break
        }
    }
}

function Read-Frame([int]$timeoutMs = 500) {
    if (-not $script:Board) { return '' }
    # over WiFi the dongle polls its UART in 50 ms slices, so give the reply more room
    if ($script:NetStream -and $timeoutMs -lt 900) { $timeoutMs = 900 }
    $sb = New-Object System.Text.StringBuilder
    $raw = New-Object System.Collections.Generic.List[byte]      # V4.7: every byte also feeds the LCD decoder
    $dead = $false                                               # V4.7 gateway: the socket died mid-read
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $timeoutMs) {
        try {
            $b = if ($script:NetStream) { $script:NetStream.ReadByte() } else { $script:Board.ReadByte() }
            if ($b -lt 0) { break }                  # socket closed
            $raw.Add([byte]$b)
            if ($b -eq 3) { break }
            # V4.7: a frame that starts (0x02) after data means the previous one is complete - without
            # this the reader kept going past the reply and swallowed whatever the UART sent next.
            if ($b -eq 2) { if ($sb.Length -gt 0) { break } else { continue } }
            [void]$sb.Append([char]$b)
            # a runaway stream (a bridge that answers binary, no 0x03 in sight) must not grow for the
            # whole timeout: 900 ms at 115200 bit/s is ~10 KB, which is what filled the console once.
            if ($sb.Length -ge 512) { break }
        } catch {
            # a read timeout is normal (nothing arrived yet); anything else = the socket is dead and
            # the gateway has to reopen the link (V4.7 - a dead socket used to stay forever)
            $em = $_.Exception.Message
            if ($em -notmatch '(?i)timed out|timeout') { $dead = $true }
            if ($sb.Length -gt 0 -or $dead) { break }
        }
    }
    if ($dead) {
        $script:BoardErr = 'link lost - reconnecting'
        [void](Repair-BoardLink)
    }
    if ($raw.Count -gt 0) { try { Add-LcdBytes $raw.ToArray() } catch { } }   # V4.7: LCD screen frames
    return $sb.ToString()
}

# V4.7: whatever the board link answers is PRINTED ("board on ... : <identity>") and shown in the
# page, so it must never carry raw bytes.  A bridge that answers binary (the dongle's UART also
# carries the iCAN protocol and a reader can start mid-frame) filled the console with junk - the \r
# bytes in it even overwrote the line that had already been printed ("strange characters in the
# server pane").  Only printable ASCII, at most 48 characters, and it has to look like the board's
# own answer ('ICAN...'); anything else counts as no answer.
function Clean-Identity([string]$s) {
    if (-not $s) { return '' }
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        $c = [int]$ch
        if ($c -ge 32 -and $c -lt 127) { [void]$sb.Append($ch) }
    }
    $t = $sb.ToString().Trim()
    if ($t.Length -gt 48) { $t = $t.Substring(0, 48) }
    if ($t -notmatch 'ICAN') { return '' }
    return $t
}

# ---- V4.7: the live LCD mirror - decoder ------------------------------------------------------------
# (layout and evidence: work\v47\ICAN_MENU_PROTOCOL_2026-12-28.md)
function Add-LcdPayload([byte[]]$p) {
    if ($p.Length -eq 0) { return }
    $t = -join ($p | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
    if ($t -eq 'F1') { $script:LcdF1++; return }                        # heartbeat, ~18/s
    if ($t -match '^[0-7]') {
        # <digit><22 chars> for rows 0..6, '7' + 38 hex for row 7, then a 'F<n>' trailer.
        # A frame may start at any row and carry only some of them (41 = row 7 only, 112 = rows 1..5,
        # 151 = rows 1..5 + 7, 173 = rows 0..5 + 7, 195 = the whole screen).
        $s = $t
        $tail = ''
        if ($s.Length -ge 3) {
            $t2 = $s.Substring($s.Length - 2)
            if ($t2 -match '^F[0-9A-F]$') { $tail = $t2; $s = $s.Substring(0, $s.Length - 2) }
        }
        $rows = @{ }; $r7 = $null; $i = 0; $ok = $true
        while ($i -lt $s.Length) {
            $d = $s[$i]
            if ($d -notmatch '[0-7]') { $ok = $false; break }
            if ($d -eq '7') {
                if ($i + 39 -gt $s.Length) { $ok = $false; break }
                $r7 = $s.Substring($i + 1, 38); $i += 39
            } else {
                if ($i + 22 -gt $s.Length) { $ok = $false; break }
                $rows[[int]::Parse([string]$d)] = $s.Substring($i, 22); $i += 22
            }
        }
        if ($ok -and ($rows.Count -gt 0 -or $null -ne $r7)) {
            foreach ($k in $rows.Keys) { $script:LcdRows[$k] = $rows[$k] }
            if ($null -ne $r7) { $script:LcdRow7 = $r7 }
            if ($tail) { $script:LcdTail = $tail }
            if ($rows.ContainsKey(0)) { $script:LcdFull = Get-Date }
            $script:LcdFrames++; $script:LcdLast = Get-Date
            return
        }
    }
    $script:LcdOther++                                                   # identify / read replies
    $script:LcdOtherLast = $t
    try {
        [void]$script:LcdOtherRing.Add(('[' + $p.Length + ']' + $t))
        while ($script:LcdOtherRing.Count -gt 12) { $script:LcdOtherRing.RemoveAt(0) }
    } catch { }
}

function Add-LcdBytes([byte[]]$b) {
    if ($null -eq $b) { return }
    foreach ($x in $b) {
        if ($x -eq 0x02) { $script:LcdCur.Clear(); continue }            # STX
        if ($x -eq 0x03) {                                               # ETX
            Add-LcdPayload $script:LcdCur.ToArray()
            $script:LcdCur.Clear(); continue
        }
        if ($script:LcdCur.Count -lt 600) { $script:LcdCur.Add([byte]$x) } else { $script:LcdCur.Clear() }
    }
}

# Drain everything the link has queued right now (used after connecting: the dongle flushes the
# buffered screen frames first, and the identify reply would otherwise be read behind them).
function Clear-Incoming([int]$ms = 600) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $ms) {
        $got = $false
        try {
            if ($script:NetStream) {
                while ($script:NetStream.DataAvailable) {
                    $buf = New-Object byte[] 4096
                    $r = $script:NetStream.Read($buf, 0, 4096)
                    if ($r -gt 0) { Add-LcdBytes $buf[0..($r - 1)]; $got = $true } else { break }
                }
            } elseif ($script:Board -and -not $script:NetStream) {
                $n = $script:Board.BytesToRead
                if ($n -gt 0) {
                    $buf = New-Object byte[] $n
                    $r = $script:Board.Read($buf, 0, $n)
                    if ($r -gt 0) { Add-LcdBytes $buf[0..($r - 1)]; $got = $true }
                }
            }
        } catch { }
        if (-not $got) { Start-Sleep -Milliseconds 30 }
    }
}

# Drain what the board has already sent into the decoder (the LCD tab polls this).
function Update-LcdFromBoard {
    if (-not $script:Board) { return }
    try {
        if ($script:NetStream) {
            # NetworkStream.DataAvailable, NOT NetClient.Available: on this link $script:NetClient was
            # not always the live socket object and the read never happened (measured 15:19: 134 'B'
            # polls sent, rx = 0 bytes).
            $guard = 0
            while ($script:NetStream.DataAvailable -and $guard -lt 16) {
                $guard++
                $buf = New-Object byte[] 4096
                $r = $script:NetStream.Read($buf, 0, 4096)
                if ($r -gt 0) { $script:LcdRxBytes += $r; Add-LcdBytes $buf[0..($r - 1)] } else { break }
            }
        } else {
            $n = $script:Board.BytesToRead
            if ($n -gt 0) {
                $buf = New-Object byte[] $n
                $r = $script:Board.Read($buf, 0, $n)
                if ($r -gt 0) { $script:LcdRxBytes += $r; Add-LcdBytes $buf[0..($r - 1)] }
            }
        }
    } catch { }
}

function Get-Identity {
    # V4.7: the board pushes screen rows on the same line, so a single read often returns a row
    # instead of the answer.  Ask again until the 'ICAN...' answer shows up (max 6 tries).
    for ($gi = 0; $gi -lt 6; $gi++) {
        Send-Frame '50'
        $r = Clean-Identity (Read-Frame 700)
        if ($r) { return $r }
    }
    return ''
}

function Read-Block([int]$addr, [int]$retries = 2) {
    for ($i = 1; $i -le $retries; $i++) {
        Send-Frame ('3' + $addr.ToString('X5'))
        $reply = (Read-Frame 500).Trim()
        # V4.7: the board pushes screen rows / F1 on the same line, so the first answer to a read can
        # be something else.  It used to throw on ToByte('ab' from a text row) and the route died with
        # "connection closed unexpectedly" - now only a clean 32-hex answer is parsed.
        if ($reply -match '^[0-9A-Fa-f]{32}$') {
            try {
                $bytes = New-Object byte[] 16
                for ($k = 0; $k -lt 16; $k++) { $bytes[$k] = [Convert]::ToByte($reply.Substring($k * 2, 2), 16) }
                return ,$bytes
            } catch { }
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# V4.7: board identification - the serial number on the board + the SQLite record
# ---------------------------------------------------------------------------
# The iCAN has no serial of its own (no UID, no id opcode - ICAN_MENU_PROTOCOL section 14).  The
# GUI stores one in the board's spare parameter block 0x3E0..0x3E7 (8 ASCII bytes, EEPROM-persisted
# - proven across a power cycle 2026-12-29) and keeps the rest of the identification in a SQLite
# database keyed by that serial (tools\ican-ident-db.py, tools\data\ican-ident.db).
# The serial format is one letter + five digits (C09948).
$script:IdentSerialAddr = 0x3E0
$script:IdentSerialLen  = 8
$script:IdentDbPath     = Join-Path $script:Repo 'tools\data\ican-ident.db'
$script:IdentDbPy       = Join-Path $script:Repo 'tools\ican-ident-db.py'

function Find-Python {
    $c = Get-Command python -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $c = Get-Command py -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($p in @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python311\python.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python310\python.exe'))) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return ''
}

function Invoke-IdentDb([string]$Command, [string]$Serial, [string]$Json) {
    # one helper process per call (the page makes a handful of them); the helper keeps the schema
    # and prints JSON on stdout, so nothing here has to know SQL beyond "get / list / save / delete".
    $py = Find-Python
    if (-not $py) { return $null }
    if (-not (Test-Path -LiteralPath $script:IdentDbPy)) { return $null }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $py
        $psi.Arguments = '"' + $script:IdentDbPy + '" ' + $Command + $(if ($Serial) { ' "' + $Serial + '"' } else { '' })
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $p = [System.Diagnostics.Process]::Start($psi)
        if ($Json) { try { $p.StandardInput.Write($Json) } catch { } }
        try { $p.StandardInput.Close() } catch { }
        $out = $p.StandardOutput.ReadToEnd()
        [void]$p.WaitForExit(8000)
        if (-not $out) { return $null }
        return ($out | ConvertFrom-Json)
    } catch { return $null }
}

function Test-IdentSerial([string]$s) { return ($s -cmatch '^[A-Z][0-9]{5}$') }

function Get-BoardSerialText {
    # reads the 8-byte block at 0x3E0 and returns its ASCII text ('' when empty, $null when the board
    # did not answer)
    $b = Read-Block $script:IdentSerialAddr 3
    if (-not $b) { return $null }
    $t = ''
    for ($i = 0; $i -lt $script:IdentSerialLen; $i++) {
        if ($b[$i] -eq 0) { break }
        if ($b[$i] -ge 32 -and $b[$i] -lt 127) { $t += [char]$b[$i] }
    }
    return $t
}

function Set-BoardSerialText([string]$serial) {
    # '8' byte-write of the 8-byte block, checksum (addrHi + addrLo + data) & 0xFF; write, read
    # back, repeat up to 3 times (the first frame on a fresh socket can be lost)
    if ($serial.Length -gt $script:IdentSerialLen) { return $false }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        for ($i = 0; $i -lt $script:IdentSerialLen; $i++) {
            $a  = $script:IdentSerialAddr + $i
            $hi = ($a -shr 8) -band 0xFF
            $lo = $a -band 0xFF
            $dv = $(if ($i -lt $serial.Length) { [byte][char]$serial[$i] } else { [byte]0 })
            $cs = ($hi + $lo + $dv) -band 0xFF
            Send-Frame ('80' + $hi.ToString('X2') + $lo.ToString('X2') + $dv.ToString('X2') + $cs.ToString('X2'))
            [void](Read-Frame 200)
        }
        $got = Get-BoardSerialText
        if ($got -eq $serial) { return $true }
    }
    return $false
}

# ---- V4.7: automatic LCD-node registry (append-only, per project) ------------------------------
# Every scan registers what answered under the connected board's serial: a new UID is inserted
# (type LCD 5Inch, firmware version, floor, first/last seen), a known one is updated, and one that
# did not answer this time stays in the table with available=0.  Nothing is ever deleted.
$script:LastIdentSerial = ''                     # serial of the last board seen (used at shutdown)
$script:NodesScanAt     = [datetime]::MinValue   # last automatic scan (throttle)
$script:NodesEmptyScans = 0                      # consecutive scans with bus traffic but no node answer

function Invoke-NodeScan([int]$secs = 4, [int]$kbps = 0) {
    # the CAN doctor's own scan (tools\lcd-can-doctor.js --json --watch N): UID discovery + 'S' proof
    if ($kbps -le 0) { $kbps = [int]$script:CanKbps }
    $js = Join-Path $script:NodeDir 'tools\lcd-can-doctor.js'
    if (-not (Test-Path -LiteralPath $js)) { return $null }
    if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
    $script:CanBusyUntil = (Get-Date).AddSeconds($secs + 8)
    $wargs = @($js, '--json', '--watch', "$secs", '--kbps', "$kbps")
    if ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp)) { $wargs += @('--host', "$($script:NetIp)") }
    $oj = Join-Path $script:OutDir 'doctor-autoscan.json'
    $ej = Join-Path $script:OutDir 'doctor-autoscan.err'
    try {
        $p = Start-Process node -ArgumentList $wargs -NoNewWindow -PassThru `
                -RedirectStandardOutput $oj -RedirectStandardError $ej
        [void]$p.WaitForExit((($secs + 25) * 1000))
        $outTxt = Get-Content -LiteralPath $oj -Raw -ErrorAction SilentlyContinue
        $rep = $null
        try { $rep = $outTxt | ConvertFrom-Json } catch { }
        if ($rep) { return $rep }
    } catch { }
    return $null
}

function Update-NodesFromReport($rep) {
    # feed one scan report into the registry (the doctor's FIND route uses this too)
    if (-not $rep) { return $null }
    # a scan that produced NOTHING (no node, no frame, no alive node) proves nothing - a busy port, a
    # dongle retry or a tool error must not flip every registered node to "not available".
    # V4.7: a run WITH bus traffic but NO node answer is not proof either - this dongle's SLCAN link
    # drops frames (the UID discovery misses rounds: measured 15:32, a watch run with alive/ids and
    # 0 nodes cleared all three nodes to "not available").  Only 4 such runs in a row clear them.
    $seenCount = @($rep.nodes).Count
    if ($seenCount -eq 0) {
        $pn = $rep.PSObject.Properties.Name
        if (($pn -contains 'ok') -and (-not $rep.ok)) { $script:NodesEmptyScans = 0; return $null }
        $idsN = 0
        if (($pn -contains 'ids') -and $rep.ids) { $idsN = @($rep.ids).Count }
        $aliveN = 0
        if (($pn -contains 'alive') -and $rep.alive) { $aliveN = @($rep.alive).Count }
        $callsN = 0
        if (($pn -contains 'calls') -and $rep.calls) { $callsN = @($rep.calls).Count }
        $lampsN = 0
        if (($pn -contains 'lamps') -and $rep.lamps) { $lampsN = @($rep.lamps).Count }
        if (($idsN + $aliveN + $callsN + $lampsN) -eq 0) { $script:NodesEmptyScans = 0; return $null }
        $script:NodesEmptyScans = [int]$script:NodesEmptyScans + 1
        if ($script:NodesEmptyScans -lt 4) { return $null }
    }
    $script:NodesEmptyScans = 0
    $serial = $script:LastIdentSerial
    if (-not $serial -and $script:Board) { $serial = Get-BoardSerialText; if ($null -eq $serial) { $serial = '' } }
    if (-not (Test-IdentSerial $serial)) { return $null }
    $seen = @()
    foreach ($n in @($rep.nodes)) {
        if (-not $n.uid) { continue }
        $seen += @{ uid = [string]$n.uid
                    floor = $(if ($null -ne $n.floor) { [string]$n.floor } else { '' })
                    ver = [string]$n.ver
                    type = 'LCD 5Inch' }
    }
    $payload = @{ serial = $serial; seen = $seen } | ConvertTo-Json -Depth 4 -Compress
    return (Invoke-IdentDb 'node_auto' '' $payload)
}

function Update-ProjectNodes([switch]$Force) {
    # scan + register (throttled to one scan every 15 s unless -Force).
    # V4.7: a null answer used to be returned for four different reasons and the page could only say
    # "no scan result" - now the reason travels with it: throttled / no-board-link / no-report
    # (the CAN tool produced no JSON: dongle busy with the doctor watch, or wedged) / empty-report
    # (the scan saw nothing at all - nodes are left as they were).
    if (-not $script:Board) { return @{ ok = $false; why = 'no-board-link' } }
    if (-not $Force -and ((Get-Date) - $script:NodesScanAt).TotalSeconds -lt 15) {
        $left = [int](15 - ((Get-Date) - $script:NodesScanAt).TotalSeconds)
        return @{ ok = $false; why = 'throttled'; wait = $left }
    }
    $script:NodesScanAt = Get-Date
    $rep = Invoke-NodeScan 4
    if (-not $rep) { return @{ ok = $false; why = 'no-report' } }
    $res = Update-NodesFromReport $rep
    if (-not $res) { return @{ ok = $false; why = 'empty-report' } }
    return $res
}

# ---- V4.7: "Info & Visu." - the three items the vendor VisuPC "Info" page shows ----------------
# VisuPC shows exactly three things per board, and so does this GUI (nothing else):
#   1. Starts counter  -> NBDEM 0x3F0 (32 bit)
#   2. Default history -> the last ten fault records D0..D9 at 0x300 + 0x0C*n, ALWAYS ten rows:
#        DnCODE (7 bit @DEFAUT bitmap) | DnPOSITION (6) | DnINFO (16, bits) |
#        DnDATEHEURE (32, packed date/time) | DnALTITUDE (32, ###.### m)
#   3. Tape diagnostic -> the memorised tape record right above the counters:
#        MBANDE 0x3D0 (32, m) | MECRANS 0x3D4 (16) | MINSC 0x3D6 (8) | MSECONDES 0x3D7 (8) |
#        MDATEHEHRE 0x3D8 (32, packed date/time)
# All of it is in the parameter page (iCan.vpc), so it is read from the registers - no LCD walk.
$script:InfoBlocks = @(0x300, 0x310, 0x320, 0x330, 0x340, 0x350, 0x360, 0x370,   # D0..D9 default history
                       0x3D0,                                                    # tape diagnostic record
                       0x3F0)                                                    # NBDEM, NBHEURES, VERSION

function Find-Def([string]$name) {
    foreach ($d in $script:Defs) { if ($d.Name -ceq $name) { return $d } }
    return $null
}

function Get-InfoVisuSnapshot {
    if (-not (Get-BoardLink)) { return $null }
    $buf = New-Object byte[] 0x1000
    $bad = 0
    foreach ($a in $script:InfoBlocks) {
        $blk = Read-Block $a
        if ($null -ne $blk) { [Array]::Copy($blk, 0, $buf, $a, 16) } else { $bad++ }
    }
    if ($bad -ge $script:InfoBlocks.Count) { return $null }     # nothing answered on the board link

    function NVal([string]$n) {
        $d = Find-Def $n; if (-not $d) { return [int64]0 }
        $v = Get-RawValue $d $buf; if ($null -eq $v) { return [int64]0 }
        return [int64]$v
    }
    function TVal([string]$n) {
        $d = Find-Def $n; if (-not $d) { return '' }
        return [string](Format-Value $d $buf)
    }
    function HVal([string]$n) {
        $d = Find-Def $n; if (-not $d) { return '' }
        return [string](Format-Raw $d $buf)
    }

    # 1. the starts counter
    $starts = (NVal 'NBDEM')

    # 2. the default history - ALWAYS the ten slots, empty ones read "no fault"
    $defaults = @()
    for ($i = 0; $i -lt 10; $i++) {
        $codeTxt = (TVal ('D' + $i + 'CODE'))
        if (-not $codeTxt) { $codeTxt = 'no fault' }
        $defaults += [ordered]@{
            slot     = $i
            fault    = $codeTxt
            position = (TVal ('D' + $i + 'POSITION'))
            info     = (TVal ('D' + $i + 'INFO'))
            when     = (Format-PackedDateTime ([int64](NVal ('D' + $i + 'DATEHEURE'))))
            altitude = (TVal ('D' + $i + 'ALTITUDE'))
        }
    }

    # 3. the tape diagnostic record (memorised bande / ecrans / minutes-seconds / date-heure)
    $tape = [ordered]@{
        bande      = (TVal 'MBANDE')
        bande_raw  = (HVal 'MBANDE')
        ecrans     = (TVal 'MECRANS')
        minutes    = (NVal 'MINSC')
        seconds    = (NVal 'MSECONDES')
        when       = (Format-PackedDateTime ([int64](NVal 'MDATEHEHRE')))
        when_raw   = (HVal 'MDATEHEHRE')
    }

    return [ordered]@{
        when     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        identity = [string]$script:Identity
        version  = (HVal 'VERSION')
        starts   = $starts
        hours    = (NVal 'NBHEURES')
        defaults = $defaults
        tape     = $tape
        bad      = $bad
    }
}

function Save-InfoVisuSnapshot($snap, [string]$serial) {
    # append one row to the history log (board_info) - nothing is overwritten or deleted
    if (-not $snap) { return $null }
    if (-not (Test-IdentSerial $serial)) { return $null }
    # promoted columns: the starts counter and the newest default (D0) - the rest of the three
    # items lives in `data` (defaults[10] + tape{})
    $d0 = ''
    if ($snap.defaults -and @($snap.defaults).Count -gt 0) { $d0 = [string]$snap.defaults[0].fault }
    $payload = [ordered]@{
        serial    = $serial
        ts        = $snap.when
        version   = ([string]$snap.identity + ' ' + [string]$snap.version).Trim()
        starts    = $snap.starts
        hours     = $snap.hours
        fault     = $d0
        visu1     = ''
        visu2     = ''
        visu3     = ''
        visu4     = ''
        ordres    = ''
        montees   = ''
        descentes = ''
        data      = $snap
    } | ConvertTo-Json -Depth 8 -Compress
    return (Invoke-IdentDb 'info_save' '' $payload)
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
        # V2.48 follow-up: this line used to send a hard-coded 'S3' (100 kbit/s), so the USB path ignored
        # $script:CanKbps / /api/canrate while the WiFi path (Open-CanLink) honoured it. A node built with
        # -Define CAN_RATE_KBPS=500 was therefore deaf from the GUI over USB, and a rate change made in the
        # page silently did nothing. One rate for every transport, resolved when the port is opened.
        $rc = Get-SlcanRateCmd ([int]$script:CanKbps)
        foreach ($c in @('C', $rc, 'O')) { $sp.Write($c + "`r"); Start-Sleep -Milliseconds 120 }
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
function Send-CanFrame([int]$id, [string]$dataHex, [string]$From = 'server') {
    # Phase 3: the panel's manual send is a competing transmitter. While maintenance holds the transport this
    # returns false, exactly as it does when there is no link - the caller already handles that.
    if ($script:Maint.Hold) { return $false }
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
        # The dongle does not echo what we send, so record it here: every reader of the ring then sees the
        # request as well as the answer, in the order they happened.
        Note-CanTx $line.Substring(1) $From
        return $true
    } catch { return $false }
}

# The number of floors is a board parameter, not a page setting: NBNIV (0x00000) in iCan.vpc is
# "number of levels". The well is built from it, so a lift configured for 4 floors shows 4 rows
# (0..3) without anybody typing a number into the page.
function Get-FloorCount {
    $def = $null
    foreach ($d in $script:Defs) { if ($d.Name -eq 'NBNIV') { $def = $d; break } }
    # V4.7: the connect read carries block 0x000 too, so the floor count is as fresh as the CREP table
    $buf = $script:CrepBuf
    if ($null -eq $buf) { $buf = $script:ParamsBuf }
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

# V4.7: the CREP table as it is ON THE NODE - read on every connect.
# CREP_n (iCan.vpc 0x00100 + 4*n) is the character code the landing / car display shows at floor n.
# This used to be served from $script:ParamsBuf or, when that was null (it IS null right after a
# connect), from the parameter cache FILE - i.e. the panel showed the labels of the last full
# parameter read (minutes or hours old) and no timestamp said so.  Now the connect reads the blocks
# itself: block 0x000 (NBNIV = the floor count) + 0x100..0x170 = CREP_0..CREP_31, and the read time is
# kept, so the panel can say "as read from the board at HH:MM:SS".
$script:CrepBuf  = $null        # 0x400 bytes, absolute addressing, only the blocks above are filled
$script:CrepWhen = ''           # 'yyyy-MM-dd HH:mm:ss' of that read (or of the last CREP write)
$script:CrepSrc  = ''           # 'board' | 'written' | '' (never read in this process)

function Update-CrepFromBoard {
    if (-not (Get-BoardLink)) { return $false }
    $buf = New-Object byte[] 0x400
    $blocks = @(0x000, 0x100, 0x110, 0x120, 0x130, 0x140, 0x150, 0x160, 0x170)
    $bad = 0
    foreach ($a in $blocks) {
        $b = Read-Block $a
        if ($null -ne $b) { [Array]::Copy($b, 0, $buf, $a, 16) } else { $bad++ }
    }
    if ($bad -ge $blocks.Count) { return $false }     # nothing answered on the board link
    $script:CrepBuf  = $buf
    $script:CrepWhen = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $script:CrepSrc  = 'board'
    return $true
}

function Get-CrepRows {
    # every floor label the board holds, with the address to write and the decoded character
    # V4.7: $script:CrepBuf (read from the board on connect, 0x100..0x17F) comes first - the panel must
    # show what is ON THE NODE, not what some older full parameter snapshot (or its file) held.
    $buf = $script:CrepBuf
    if ($null -eq $buf) { $buf = $script:ParamsBuf }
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

# ---------------------------------------------------------------------------
#  Watch the bus natively (V2.43): who is alive, and which button each node
#  presses. This reads the server's OWN CAN link - the one the CAN tab uses - so
#  it works whenever the CAN tab works: no second SLCAN client, no dongle IP.
#  tools\lcd-can-doctor.js is tried first (it can also walk floors one by one);
#  this is the fallback for a bench where the WiFi SLCAN port does not answer.
# ---------------------------------------------------------------------------
function Watch-CanBus([int]$secs = 10) {
    function H([string]$s, [int]$i) { [Convert]::ToInt32($s.Substring($i * 2, 2), 16) }

    # Phase 3: the watcher sends 0x7E0 asks and consumes answers - both forbidden while maintenance owns
    # the connection. Returning a well-formed empty result keeps the page that polls it working.
    if ($script:Maint.Hold) {
        return [pscustomobject]@{ ok = $false; mode = 'watch'; via = 'native'; secs = 0; pings = 0
            started = ''; finished = ''; link = 'maintenance'
            error = 'bus watching is suspended while maintenance holds the SLCAN connection'
            nodes = @(); calls = @(); lamps = @(); ids = @() }
    }

    Drain-Can | Out-Null
    if (-not $script:CanStream -and -not $script:DongleSp) {
        # nothing to watch: a report with the reason is better than an empty table or a 20 s stall
        return [pscustomobject]@{
            ok = $true; mode = 'watch'; via = 'native'; secs = 0; pings = 0; link = 'none'
            note = ('no CAN link on the server: neither the WiFi SLCAN port (' + $(if ($script:NetIp) { $script:NetIp } else { 'no address' }) +
                    ':8090) nor the dongle answered - start the server with -BoardVia dongle / -BoardVia net, or plug the dongle in')
            nodes = @(); calls = @(); lamps = @(); ids = @()
        }
    }
    $mark  = $script:CanTraceN
    $t0    = Get-Date
    $next  = $t0
    $pings = 0
    while (((Get-Date) - $t0).TotalSeconds -lt $secs) {
        if ((Get-Date) -ge $next) {
            # 0x7E0: d2 bit0 = 1 ("NODE ALIVE"), d3 = 0 (every node) - see docs\lcd-node-doctor.md
            # Repeated every 700 ms: one broadcast is easy to lose (the first live log showed a single
            # answer in eight 10 s windows), and this view is only useful if a node that IS there shows
            # up without anybody pressing "scan".
            if (Send-CanFrame 0x7E0 '0000010000000000') { $pings++ }
            $next = (Get-Date).AddMilliseconds(700)
        }
        Drain-Can | Out-Null
        Start-Sleep -Milliseconds 40
    }

    $nodes = New-Object 'System.Collections.Generic.List[object]'
    $calls = New-Object 'System.Collections.Generic.List[object]'
    $lamps = New-Object 'System.Collections.Generic.List[object]'
    $ids   = @{}
    foreach ($r in $script:CanTrace) {
        if ($r.n -le $mark) { continue }
        $ids[$r.id] = 1 + [int]$ids[$r.id]
        $ms = 0
        try { $ms = [int](([datetime]::ParseExact($r.t, 'HH:mm:ss.fff', $null) - $t0).TotalMilliseconds) } catch { }
        $b = [string]$r.data
        # V2.43: a node answers on the SAME dedicated address (0x7E0, d0 = 'N'); 7E1 is firmware before
        # that change, still accepted so an older node in the shaft is not reported as silent.
        if (($r.id -ceq '7E0' -or $r.id -ceq '7E1') -and $b.Length -ge 16 -and (H $b 0) -eq 0x4E) {
            $nodes.Add([pscustomobject]@{
                floor = (H $b 1); ver = ('{0}.{1}' -f (H $b 2), (H $b 3)); flags = (H $b 4)
                up    = ((H $b 5) * 5); tec = (H $b 6); rec = (H $b 7); t = $ms; at = [string]$r.t })
            continue
        }
        $idn = [Convert]::ToInt32($r.id, 16)
        if ($idn -ge 0x40 -and $idn -le 0x7F) {
            $calls.Add([pscustomobject]@{ floor = ($idn - 0x40); mask = (H $b 0); t = $ms; at = [string]$r.t })
        } elseif ($r.id -ceq '02C' -or $r.id -ceq '02D') {
            $fl = New-Object 'System.Collections.Generic.List[int]'
            for ($n = 0; $n -lt 64; $n++) {
                $i = [int][math]::Floor($n / 8)
                if (($i * 2 + 1) -lt $b.Length -and (((H $b $i) -shr ($n % 8)) -band 1)) { $fl.Add($n) }
            }
            $lamps.Add([pscustomobject]@{
                which = $(if ($r.id -ceq '02C') { 'up' } else { 'down' }); floors = @($fl); t = $ms; at = [string]$r.t })
        }
    }
    return [pscustomobject]@{
        ok = $true; mode = 'watch'; via = 'native'; secs = $secs; pings = $pings
        started = $t0.ToString('HH:mm:ss'); finished = (Get-Date).ToString('HH:mm:ss')
        # which transport the answer came from, so a page can say "the CAN tab is on the WiFi link"
        # instead of leaving "nothing seen" unexplained
        link = $(if ($script:CanStream) { 'wifi-serial' } elseif ($script:DongleSp) { 'usb-' + $script:BoardVia } else { 'none' })
        nodes = @($nodes); calls = @($calls); lamps = @($lamps)
        ids = @($ids.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ id = ('0x' + $_); n = $ids[$_] } })
    }
}

# ---------------------------------------------------------------------------
#  The doctor's own address (V2.43): 0x7E0, request AND answer on the same id.
#  0x7E0 is not an iCan address, so the controller ignores everything there -
#  that is what makes it safe to use as a bench channel on a live bus.
#
#      request  0x7E0 DLC 8   d0 = 0, d2 bit0 = 1, d3 = floor to ask (0 = every node)
#      answer   0x7E0 DLC 8   d0 'N', d1 floor, d2/d3 version, d4 flags, d5 uptime/5 s, d6 TEC, d7 REC
#
#  A request is therefore "a 0x7E0 frame whose d0 is not 'N'", and the firmware uses
#  the same test so a node never answers another node's answer.
# ---------------------------------------------------------------------------
function Send-DoctorAsk([int]$floor) {
    # Phase 3: doctor polling and discovery are suspended while maintenance owns the bus. The USB fallback
    # below writes the same frame raw, so the gate has to be here rather than only in Send-CanFrame.
    if ($script:Maint.Hold) { return $false }
    $data = '000001' + ('{0:X2}' -f ($floor -band 0x3F)) + '00000000'
    if (Send-CanFrame 0x7E0 $data) { return $true }
    # USB serial path (the dongle in SLCAN mode, not the iCan bridge): the same line, written raw
    if ($script:DongleSp -and $script:BoardVia -ne 'dongle') {
        try { $script:DongleSp.Write(('t7E08' + $data + "`r")); return $true } catch { }
    }
    return $false
}

function ConvertFrom-DoctorAnswer([string]$hex, [int]$ms) {
    # 'N' floor vmaj vmin flags uptime/5 TEC REC  - see app.h / docs\lcd-node-protocol.md
    if ($hex.Length -lt 16 -or $hex.Substring(0, 2) -ne '4E') { return $null }
    return [pscustomobject]@{
        floor = [Convert]::ToInt32($hex.Substring(2, 2), 16)
        ver   = ('' + [Convert]::ToInt32($hex.Substring(4, 2), 16) + '.' + [Convert]::ToInt32($hex.Substring(6, 2), 16))
        flags = [Convert]::ToInt32($hex.Substring(8, 2), 16)
        up    = ([Convert]::ToInt32($hex.Substring(10, 2), 16) * 5)
        tec   = [Convert]::ToInt32($hex.Substring(12, 2), 16)
        rec   = [Convert]::ToInt32($hex.Substring(14, 2), 16)
        ms    = $ms
        raw   = $hex
    }
}

# Scan the shaft floor by floor on the server's own CAN link: exactly what "scan nodes" does on the
# /candoctor page. One floor per request, so two nodes can never collide on the answer and a missing
# row is a fact about that landing instead of about arbitration.
function Invoke-DoctorScan([int]$floors = 16, [int]$from = 1, [int]$repeat = 1, [int]$ms = 400) {
    $rows = @(); $asked = 0; $answered = 0; $missing = @()
    # Phase 3: discovery is a competing transmitter and a competing consumer. Suspended while maintenance
    # holds the bus, with the same result shape the page already handles.
    if ($script:Maint.Hold) {
        return [pscustomobject]@{ ok = $false; via = 'server'; link = 'maintenance'; asked = 0; answered = 0
                                  missing = @(); rows = @()
                                  error = 'discovery is suspended while maintenance holds the SLCAN connection' }
    }
    if (-not $script:CanStream -and -not $script:DongleSp) {
        $null = Drain-Can 100                    # one attempt to open the WiFi SLCAN link
    }
    $link = $(if ($script:CanStream) { 'wifi-serial' } elseif ($script:DongleSp) { 'usb-' + $script:BoardVia } else { 'none' })
    if ($link -eq 'none') {
        return [pscustomobject]@{ ok = $false; via = 'server'; link = 'none'; asked = 0; answered = 0
            missing = @(); rows = @()
            error = 'no CAN link on the server: neither the WiFi SLCAN port nor the dongle answered - plug the dongle in, or start with -BoardVia net' }
    }
    for ($i = 0; $i -lt $floors; $i++) {
        $f = (($from + $i) -band 0x3F)
        $asked++
        $best = $null
        for ($t = 1; $t -le [math]::Max(1, $repeat); $t++) {
            $null = Drain-Can 200
            $before = $script:CanTraceN
            $t0 = Get-Date
            if (-not (Send-DoctorAsk $f)) { break }
            while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) {
                Drain-Can | Out-Null
                $hit = $null
                foreach ($r in $script:CanTrace) {
                    if ($r.n -le $before) { continue }
                    if ($r.id -ne '7E0' -and $r.id -ne '7E1') { continue }   # 7E1 = firmware before V2.43
                    $a = ConvertFrom-DoctorAnswer ([string]$r.data) ([int]((Get-Date) - $t0).TotalMilliseconds)
                    if (-not $a) { continue }
                    if ($f -ne 0 -and $a.floor -ne $f) { continue }
                    $hit = $a; break
                }
                if ($hit) { $best = $hit; break }
                Start-Sleep -Milliseconds 15
            }
            if ($best) { break }
        }
        if ($best) { $answered++ } else { $missing += $f }
        $rows += ,([pscustomobject]@{ floor = $f; best = $best })
    }
    return [pscustomobject]@{ ok = $true; via = 'server'; link = $link; asked = $asked; answered = $answered
                              missing = @($missing); rows = @($rows) }
}



function Get-SlcanRateCmd([int]$kbps) {
    # SLCAN bit-rate codes. Same table the tools carry (tools/lcd-can-doctor.js, tools/lcd-can-link.js).
    $m = @{ 10 = 'S0'; 20 = 'S1'; 50 = 'S2'; 100 = 'S3'; 125 = 'S4'; 250 = 'S5'; 500 = 'S6'; 800 = 'S7'; 1000 = 'S8' }
    if ($m.ContainsKey($kbps)) { return $m[$kbps] }
    return 'S3'
}

function Open-CanLink {
    param([switch]$Maintenance)      # set only by the Phase 3 maintenance manager
    # Opens the dongle's single SLCAN client at $script:CanKbps. Returns $null on success, or the reason.
    # Shared by Drain-Can and Lab-Ping: Lab-Ping used to report "no SLCAN channel" whenever the polling
    # path had never opened one, and the reason never said that the rate was the problem.
    #
    # Phase 3: while maintenance holds the bus this door is shut for everybody except the maintenance
    # manager itself (-Maintenance). A polling route that opened its own client would either fail or, worse,
    # win the race against a dongle that has just been released.
    if ($script:Maint.Hold -and -not $Maintenance) {
        return 'the SLCAN connection is owned by a maintenance session'
    }
    # V4.7: during an upload (or the pacing bench) the dongle belongs to the uploader for as long as
    # the hold lasts.  Can-Pump honoured CanBusyUntil, but /api/can/status, Drain-Can and two more
    # routes call Open-CanLink DIRECTLY - so one page polling the CAN status during an upload took the
    # dongle's single 8090 client slot straight back and the uploader died with
    #   LINK error: connect ETIMEDOUT 192.168.1.52:8090
    # (the dongle answers only one client: a second SYN is dropped, not refused).  The gate therefore
    # sits HERE, where every caller goes through.
    if ((Get-Date) -lt $script:CanBusyUntil) {
        return ('the dongle is held by an upload until ' + $script:CanBusyUntil.ToString('HH:mm:ss'))
    }
    if ($script:CanStream) { return $null }
    if (-not ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp))) {
        return 'no dongle address saved'
    }
    # A failure that just happened is not retried: see $script:CanLinkDownUntil.
    if ($script:CanLinkDownUntil -and (Get-Date) -lt $script:CanLinkDownUntil) {
        return $script:CanLinkDownWhy
    }
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $c.NoDelay = $true
        # A stale dongle address used to park this call for the OS default (~21 s), and the CAN tab
        # polls it - so every poll of a page with an unreachable dongle stalled the single-threaded
        # server for 21 s. Connect with a short timeout instead: no dongle, no link, move on.
        $ar = $c.BeginConnect($script:NetIp, 8090, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(1500)) {
            $c.Close()
            # A short pause before trying again: the old code retried on every request and each attempt cost
            # the full 1.5 s, so a missing dongle made every click feel dead. 3 s keeps it responsive.
            $script:CanLinkDownUntil = (Get-Date).AddSeconds(3)
            $script:CanLinkDownWhy   = ('the dongle did not answer on ' + $script:NetIp + ':8090')
            return $script:CanLinkDownWhy
        }
        $c.EndConnect($ar)
        $script:CanLinkDownUntil = $null
        $script:CanLinkDownWhy   = ''
        $script:CanClient = $c
        $script:CanStream = $c.GetStream()
        $rate = Get-SlcanRateCmd ([int]$script:CanKbps)
        foreach ($cmd in @("C`r", "$rate`r", "O`r")) {
            $b = [Text.Encoding]::ASCII.GetBytes($cmd)
            $script:CanStream.Write($b, 0, $b.Length)
            Start-Sleep -Milliseconds 150
        }
        # V3.5 REVERT: there is NO 'V' liveness probe here any more.
        #
        # It was added to stop the GUI from claiming "connected" on a zombie socket, but this dongle does not
        # answer 'V' reliably (it answers the C/S3/O acknowledgements) and the probe therefore CLOSED working
        # sessions - and closing a session is what wedges this dongle in the first place. The link is open
        # when the socket is open, exactly as before. /api/can/probe still exists for a deliberate, manual
        # byte-level dialogue, and /api/can/close for a deliberate, graceful shutdown.
        $script:CanSlcanAlive = $true
        return $null
    } catch {
        $script:CanStream = $null
        $script:CanClient = $null
        return $_.Exception.Message
    }
}

# --------------------------------------------------------------------------------------------
#  CAN kernel: one owner of the dongle, many readers of one ring
#
#  The dongle serves ONE SLCAN client, and several pages want to look at it at once. Until now every
#  module read the socket itself ("drain"), so whoever asked first got the frame and everyone else saw
#  an empty buffer: press PING on the CAN doctor and the lab page went blind, poll /api/cantrace and
#  the lab lost the calls it was about to show. That is not a timing accident, it is two owners.
#
#  Here it is inverted. Can-Pump is the ONLY code that reads the link; it copies every frame into a
#  ring carrying a monotonic sequence number. Modules then read that ring from their own cursor and
#  consume nothing. Pressing PING in one place can no longer hide the answer somewhere else, and a new
#  page only has to remember where it had got to - not to win a race.
# --------------------------------------------------------------------------------------------
$script:CanRing    = New-Object 'System.Collections.Generic.List[object]'   # seq,id,dlc,data,hex,at,dir,src
$script:CanRingSeq = 0          # sequence number of the newest frame in the ring
$script:CanRingMax = 800        # a page that falls behind by more than this loses the oldest frames
$script:CanRxBytes = 0          # bytes read from the link (a link that never moves is not a link)
$script:CanTxCount = 0          # frames this server put ON the bus (SLCAN does not echo them back)

function Add-CanFrameLine([string]$t) {
    # The ONE place a SLCAN line becomes a frame. This loop used to exist twice (WiFi and USB) and every
    # route carried its own idea of what "new" meant; the ring in the middle removes both copies.
    if (-not $t) { return }
    if ($t.Length -lt 6) { return }
    if ($t[0] -cne 't' -and $t[0] -cne 'T') { return }
    $script:CanRingSeq++
    $dlc = 0
    if ($t.Length -ge 5) { try { $dlc = [Convert]::ToInt32($t.Substring(4, 1), 16) } catch { $dlc = 0 } }
    $data = ''
    if ($t.Length -gt 5) { $data = $t.Substring(5) }
    $script:CanTotal++
    $script:CanRing.Add([pscustomobject]@{
        seq  = $script:CanRingSeq
        id   = $t.Substring(1, 3)
        dlc  = $dlc
        data = $data
        hex  = $t.Substring(1)
        at   = (Get-Date).ToString('HH:mm:ss.fff')
        dir  = 'rx'
        src  = 'bus'
    })
    while ($script:CanRing.Count -gt $script:CanRingMax) { $script:CanRing.RemoveAt(0) }
    Add-CanTrace $t
    $script:CanLines.Add(($t.Substring(1, 3) + ' [' + $dlc + '] ' + $data))
    while ($script:CanLines.Count -gt 200) { $script:CanLines.RemoveAt(0) }
}

function Note-CanTx([string]$hex, [string]$src = 'server') {
    # Record what THIS SERVER puts on the bus. SLCAN never echoes it (measured: one PING = 1 byte back, the
    # "\r" ack, zero frames), so without this a page watching the bus shows the answers of a node but never
    # the question - pressing PING on the CAN doctor looked like "the doctor sent nothing at all".
    # A TX entry lives in the same ring, so every reader sees the whole conversation in order.
    if (-not $hex -or $hex.Length -lt 5) { return }
    $id  = $hex.Substring(0, 3)
    $dlc = 0
    try { $dlc = [Convert]::ToInt32($hex.Substring(3, 1), 16) } catch { $dlc = 0 }
    $data = ''
    if ($hex.Length -gt 4) { $data = $hex.Substring(4) }
    $script:CanRingSeq++
    $script:CanTxCount++
    $script:CanRing.Add([pscustomobject]@{
        seq  = $script:CanRingSeq
        id   = $id
        dlc  = $dlc
        data = $data
        hex  = $hex
        at   = (Get-Date).ToString('HH:mm:ss.fff')
        dir  = 'tx'
        src  = $src
    })
    while ($script:CanRing.Count -gt $script:CanRingMax) { $script:CanRing.RemoveAt(0) }
}

function Can-Pump([int]$max = 400) {
    # Read whatever the link has RIGHT NOW into the ring. Non-blocking, and the only reader there is.
    # Returns the newest sequence number (so a caller can note its cursor in one line).
    if ($script:Maint.Hold) { return [int]$script:CanRingSeq }
    if ((Get-Date) -lt $script:CanBusyUntil) { return [int]$script:CanRingSeq }

    # V3.5 REVERT: the "idle close" is gone.
    #
    # It was meant to stop a server restart from stranding the dongle, but this dongle does not survive losing
    # its client: closing the socket after 25 s of quiet wedged it, and then every reconnect was declared
    # "wedged" as well - my own code was manufacturing the failure it was reporting. The link now stays open
    # for as long as the server runs, exactly as it did before. A deliberate close is available at
    # /api/can/close, and the process being killed is the one case nothing can fix from this side.
    $script:CanLastPump = Get-Date

    # --- WiFi: the dongle serves SLCAN on TCP 8090
    if ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp)) {
        if (-not $script:CanStream) {
            if ($null -ne (Open-CanLink)) { return [int]$script:CanRingSeq }
        }
        try {
            $buffer = New-Object byte[] 4096
            $rounds = 0
            while ($script:CanClient -and $script:CanClient.Available -gt 0 -and $rounds -lt 32) {
                $rounds++
                $n = $script:CanStream.Read($buffer, 0, 4096)
                if ($n -le 0) { break }
                $script:CanRxBytes += $n
                $text = [Text.Encoding]::ASCII.GetString($buffer, 0, $n)
                foreach ($line in ($text -split "[\r\n]+")) { Add-CanFrameLine $line.Trim() }
            }
        } catch { }
        return [int]$script:CanRingSeq
    }

    # --- USB adapter (SLCAN on a COM port)
    if (-not $script:DongleSp) { return [int]$script:CanRingSeq }
    # In bridge mode the dongle port carries the iCAN protocol, not SLCAN: reading here would eat the
    # reply bytes the serial link is waiting for.
    if ($script:BoardVia -eq 'dongle') { return [int]$script:CanRingSeq }
    try { $buffer = $script:DongleSp.ReadExisting() } catch { return [int]$script:CanRingSeq }
    if ($buffer) {
        $script:CanRxBytes += $buffer.Length
        foreach ($line in ($buffer -split "[\r\n]+")) { Add-CanFrameLine $line.Trim() }
    }
    return [int]$script:CanRingSeq
}

function Get-CanFramesSince([int]$seq, [int]$max = 200) {
    # A reader's own view of the ring: everything after its cursor. Purely passive - nothing is consumed,
    # so two pages asking at the same time both get the frame.
    $out = @()
    foreach ($f in $script:CanRing) { if ($f.seq -gt $seq) { $out += $f } }
    if ($max -gt 0 -and $out.Count -gt $max) { $out = @($out | Select-Object -Last $max) }
    return $out
}

function Drain-Can([int]$max = 120) {
    # Compatibility shim for every existing caller: pump, then hand back the recent lines. It no longer
    # consumes anything, which is what makes several readers safe.
    $null = Can-Pump $max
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
function Lab-Note([string]$id, [int]$dlc, [string]$data, [string]$dir = 'rx', [string]$src = 'bus') {
    $kind = 'frame'
    if ($dir -eq 'tx') { $kind = 'sent'; $script:LabSent++ }      # this server's own transmission
    elseif ($id -eq '2A1') { $kind = 'answer'; $script:LabAnswer++ }
    elseif ($id -eq '7E1' -or ($id -eq '7E0' -and $data.StartsWith('4E'))) { $kind = 'alive'; $script:LabAlive++ }
    elseif ($dlc -eq 1) { $kind = 'call'; $script:LabCall++ }
    $script:Lab.Add([pscustomobject]@{
        t    = (Get-Date).ToString('HH:mm:ss.fff')
        id   = $id
        dlc  = $dlc
        data = $data
        kind = $kind
        dir  = $dir
        src  = $src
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
    if ($id -eq '7E0') { return 'CAN doctor 0x7E0: request, or a node''s floor answer (d0 N)' }
    if ($id -eq '7E1') { return 'LCD node answering the doctor: floor + state (0x7E1)' }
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
        alive = $script:LabAlive; kbps = [int]$script:CanKbps
        sent = $script:LabSent; tx = [int]$script:CanTxCount
        # Link state, so the page can say "dongle connected" or why it is not, instead of showing an empty
        # list that looks the same whether the bus is quiet or the socket is dead.
        connected = ([bool]$script:CanStream -or [bool]$script:DongleSp)
        link      = $(if ($script:CanStream) { 'wifi' } elseif ($script:DongleSp) { 'usb' } else { 'none' })
        slcan     = (Get-SlcanRateCmd ([int]$script:CanKbps))
        linkError = [string]$script:CanLinkDownWhy
        seq       = [int]$script:CanRingSeq
        rxBytes   = [int]$script:CanRxBytes
        busy      = ((Get-Date) -lt $script:CanBusyUntil)
        busyReason = $(if ((Get-Date) -lt $script:CanBusyUntil) {
                          'the dongle is held by a CAN doctor watch or an upload until ' + $script:CanBusyUntil.ToString('HH:mm:ss')
                      } else { '' })
        ids = $ids; floor = $floor
        lampsUp   = @(if ($script:LabIds['02C']) { Lab-Bits $script:LabIds['02C'].last })
        lampsDown = @(if ($script:LabIds['02D']) { Lab-Bits $script:LabIds['02D'].last })
        landing   = @(if ($script:LabIds['034']) { Lab-Bits $script:LabIds['034'].last })
        carCall   = @(if ($script:LabIds['02C']) { Lab-Bits $script:LabIds['02C'].last })
    }
}

function Lab-Drain([int]$max = 200) {
    # Classify everything the ring has gained since this page last looked. Can-Pump feeds the ring, so
    # this is a read - it cannot take a frame away from the doctor, the agent API or the id table.
    $null = Can-Pump $max
    foreach ($f in (Get-CanFramesSince ([int]$script:LabSeen) 400)) {
        Lab-Note $f.id ([int]$f.dlc) $f.data ([string]$f.dir) ([string]$f.src)
        $script:LabSeen = [int]$f.seq
    }
}

function Lab-Ping([int]$ms = 1800) {
    # Phase 3: the canlab PING writes 0x2A0 straight to the stream, so it is a competing transmitter and is
    # refused while maintenance holds the bus. (Its sibling Lab-Drain goes through the gated Drain-Can.)
    if ($script:Maint.Hold) {
        return [pscustomobject]@{ ok = $false
            error = 'canlab is suspended while maintenance holds the SLCAN connection' }
    }
    # Open the channel here instead of waiting for a poll route to have done it: "no SLCAN channel" used to
    # mean "nobody has polled /canlab yet", and it said nothing about the bit rate. Now the reason is real.
    $openErr = Open-CanLink
    # V2.49 BUG FIX: this literal was one hex digit short ("t2A08" + 15 data chars), so the dongle answered
    # BEL - "malformed frame" - and the page reported "PING failed: no 0x2A1 answer" while the node had never
    # seen a frame. Built from its parts now: t<id3><dlc1><data 2*dlc>.
    $pingHex = 't2A0' + '8' + '01' + (-join ('00' * 7))
    if ($pingHex.Length -ne 21) { return [pscustomobject]@{ ok = $false; error = ('internal: PING line is ' + $pingHex.Length + ' chars, must be 21') } }
    $bytes = [Text.Encoding]::ASCII.GetBytes($pingHex + "`r")
    if ($script:CanStream) { $script:CanStream.Write($bytes, 0, $bytes.Length); $script:CanStream.Flush() }
    elseif ($script:DongleSp) { try { $script:DongleSp.Write($bytes, 0, $bytes.Length) } catch { } }
    else {
        return [pscustomobject]@{ ok = $false
            error = ('no SLCAN channel (' + $openErr + ') - bus opened at ' + $script:CanKbps +
                     ' kbit/s; a node built with another rate cannot answer') }
    }
    Note-CanTx $pingHex.Substring(1) 'doctor-ping'   # so the lab page shows the question, not just answers

    # V2.49: answer from the RING, not by draining the socket. Draining here is what made the doctor's
    # PING invisible to the lab page: this route ate the answer before the page's poll could see it.
    $startSeq = [int]$script:CanRingSeq
    $deadline = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $deadline) {
        $null = Can-Pump 200
        $hit = $null
        foreach ($f in (Get-CanFramesSince $startSeq 400)) {
            if ($f.id -eq '2A1' -and $f.data.Length -ge 16) { $hit = $f; break }
        }
        if ($hit) {
            $d = $hit.data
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
                seq      = $hit.seq
            }
        }
        Start-Sleep -Milliseconds 80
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
 #en.on{background:#1f4d33;border-color:#2c6a48;color:#bff0d0}   /* reading the bus */
 #st{color:#8fa6bd}
 b.n{color:#e8eef6}
 .row{padding:1px 6px;white-space:pre}
 .call{background:#3a2f10;color:#ffd479}         /* DLC 1 = a landing call or its release */
 .answer{background:#12301c;color:#7ef0a0}       /* 0x2A1 = the node answering */
 .sent{background:#241a33;color:#c9a6ff}         /* a frame THIS server put on the bus */
 .alive{background:#0f2634;color:#8fd6ff}        /* 0x7E1 = a node answering the doctor */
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
<h1>CAN lab &mdash; LCD node (passive bus monitor)</h1>
<div class="bar">
  <button id="en">Enable &mdash; watch the bus</button>
  <button id="clr">clear view</button>
  <span id="st">idle &mdash; nothing is read, nothing is sent</span>
  <span class="muted">bit rate</span>
  <select id="rate">
    <option value="auto" selected>auto-detect from traffic (recommended)</option>
    <option value="100">force 100 kbit/s (iCan / field build)</option>
    <option value="250">force 250 kbit/s</option>
    <option value="500">force 500 kbit/s (dedicated build)</option>
  </select>
  <span class="muted" id="det"></span>
</div>
<div class="hint"><b>Read-only.</b> This page never transmits: press <b>Enable</b> and every identifier the dongle
sees is listed below with what it is - and nothing else happens on the bus. <b>PING</b> and <b>FIND nodes</b>
live on the <a href="/candoctor" style="color:#6fa8dc">CAN doctor</a> page now: asking the bus and watching it
from the same page made the two answers collide, because both read the dongle's single SLCAN stream.
<br><br><b>Bit rate.</b> A CAN receiver can only decode a bus programmed at its own rate - the wrong rate is
silence, identical to a dead node. That is why a rate had to be chosen at all. <b>Enable</b> now works it out
itself: it programs one rate, listens, and keeps the rate that actually produced a frame (nothing is sent
while it does this). Auto-detect needs <i>traffic</i>, so press a call button if the sweep finds nothing; the
selector is only there to force a rate when you know it and the bus is quiet.
A <b>landing node</b> announces itself by pressing a call: <b>DLC 1</b>, StdId = its address, D0 = mask
(1 up, 2 down) - it only sends when the mask <b>changes</b>. A node with no floor set stays silent on purpose.
The controller's <b>0x010</b> carries the CREP code every landing display shows.</div>
<div id="ctl" class="panel"></div>
<div id="nodes"></div>
<div id="res"></div>
<div id="found" class="panel"></div>
<div id="log"></div>
<script>
var rows = [];
var lastRx = -1, sameRx = 0;      // reply-byte watchdog: an open socket is not a working link (see paintStatus)
function esc(s){ return String(s).replace(/[&<>]/g, function(c){ return ({'&':'&amp;','<':'&lt;','>':'&gt;'})[c]; }); }
function dirTag(r){
  if (r.kind === 'sent') { return '   -&gt; sent by ' + esc(r.src || 'server') + ' (handed to the dongle)'; }
  if (r.kind === 'call') { return '   &lt;- CALL/RELEASE'; }
  if (r.kind === 'answer') { return '   &lt;- NODE ANSWER'; }
  if (r.kind === 'alive') { return '   &lt;- NODE ALIVE (0x7E0)'; }
  return '';
}
function render(){
  var host = document.getElementById('log');
  var wasAtBottom = host.scrollTop + host.clientHeight >= host.scrollHeight - 30;
  var out = [];
  for (var i = rows.length - 1; i >= 0 && out.length < 200; i--) {
    var r = rows[i];
    out.push('<div class="row ' + r.kind + '"><span class="t">' + esc(r.t) + '</span>  <b>' + esc(r.id) +
             '</b> [' + r.dlc + '] ' + esc(r.data) + dirTag(r) + '</div>');
  }
  host.innerHTML = out.join('');
  if (wasAtBottom) host.scrollTop = host.scrollHeight;
}
function chips(a){ return (a && a.length) ? a.map(function(x){ return '<span class="pill">' + x + '</span>'; }).join('') : '<span class="muted">none</span>'; }
// One status bar for both routes: /api/can/status knows the link, /api/canlab knows the counters. A dead
// dongle used to look exactly like a quiet bus (an empty list), which is the worst thing a bench page can do.
function paintStatus(d){
  var conn = !!d.connected;
  var badge = conn
    ? ('<span style="color:#7ef0a0">&#9679;</span> <b class="n">dongle connected</b> - ' + (d.link || 'wifi') + ' ' +
       (d.ip || '') + ':8090 ' + (d.slcan || ''))
    : ('<span style="color:#ff8f8f">&#9679;</span> <b style="color:#ff8f8f">dongle NOT connected</b>' +
       ((d.error || d.linkError) ? ' - ' + (d.error || d.linkError) : ''));
  var extra = '';
  if (d.total !== undefined) {
    extra += '   received <b class="n">' + d.total + '</b>   sent <b class="n">' + (d.sent || 0) + '</b>' +
             '   DLC-1 (calls) <b class="n">' + d.calls + '</b>   0x2A1 answers <b class="n">' + d.answers +
             '</b>   0x7E0 alive <b class="n">' + (d.alive || 0) + '</b>';
  }
  if (d.kbps) { extra += '   bus <b class="n">' + d.kbps + ' kbit/s</b>'; }
  if (d.rxBytes !== undefined) {
    extra += '   rx <b class="n">' + d.rxBytes + ' B</b>';
    // A socket can be open while the dongle never answers (measured: C/S3/V/t all silent). If we are sending
    // and not a single reply byte has arrived for several polls, say it - an empty list alone is misleading.
    if (d.rxBytes === lastRx) { sameRx++; } else { sameRx = 0; lastRx = d.rxBytes; }
    if (conn && sameRx >= 6 && (d.sent || 0) > 0) {
      extra += '   <b style="color:#ffd479">the dongle stopped answering: ' + sameRx +
               ' polls with no reply byte - power-cycle it</b>';
    }
  }
  // A lease (a CAN doctor watch window, or an upload) blocks every other reader by design. Saying so is the
  // difference between "the lab is broken" and "somebody else owns the dongle right now".
  if (d.busy) {
    extra += '   <b style="color:#ffd479">' + esc(d.busyReason || 'the dongle is held by another operation') + '</b>';
  }
  document.getElementById('st').innerHTML = badge + extra;
}
function statusCheck(){
  fetch('/api/can/status').then(function(r){ return r.json(); }).then(function(d){
    if (!labOn) { paintStatus(d); }          // while Enabled, the frames poll owns the bar
  }).catch(function(){ });
}
function poll(){
  if (!labOn) { return; }                       // Enable is the only thing that touches the dongle
  fetch('/api/canlab').then(function(r){ return r.json(); }).then(function(d){
    paintStatus(d);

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
// --- passive mode -----------------------------------------------------------------------------
// Nothing is transmitted by this page and nothing is read until Enable is pressed. The dongle has ONE
// SLCAN client: a page that polls the bus AND sends PING/FIND on it eats its own answers, which on the
// bench looked like "the node stopped answering" whenever a button was pressed. Asking the bus moved to
// the CAN doctor; here we only listen.
var labOn = false;

// Work out the bus rate instead of asking the operator. The server sweeps the candidate rates, listens at
// each one and keeps the one that produced a frame - no frame is transmitted while it does that, so it
// cannot disturb the node or the controller.
function detectRate(then) {
  var d = document.getElementById('det');
  d.textContent = 'detecting the bit rate (listening, not sending) ...';
  fetch('/api/canlab/detect?ms=800').then(function(r){ return r.json(); }).then(function(x){
    if (x && x.detected) {
      d.textContent = 'bus is ' + x.kbps + ' kbit/s - detected from ' + x.frames + ' frame(s)';
    } else {
      d.textContent = 'auto-detect: ' + ((x && x.error) || 'no traffic on any rate');
    }
    if (then) { then(x); }
  }).catch(function(e){
    d.textContent = 'auto-detect failed: ' + e;
    if (then) { then(null); }
  });
}

function setLab(on) {
  labOn = on;
  var b = document.getElementById('en');
  b.innerHTML = on ? 'Enabled &mdash; stop' : 'Enable &mdash; watch the bus';
  b.className = on ? 'on' : '';
  if (!on) {
    rows = [];
    render();
    document.getElementById('st').textContent = 'idle - nothing is read, nothing is sent';
    return;
  }
  poll();                                  // show whatever the current rate already sees
  if (document.getElementById('rate').value === 'auto') {
    detectRate(function(){ if (labOn) { poll(); } });
  }
}
document.getElementById('en').onclick = function(){ setLab(!labOn); };
document.getElementById('clr').onclick = function(){ rows = []; render(); };
// The bus rate is server state (tools\out\can-kbps.txt): the page shows it and writes it, so the ping, the
// FIND broadcast and every other route open the dongle at the rate the node was built for.
// The selector is an override, not the normal path: "auto" (the default) means the rate is detected from
// traffic when Enable is pressed. Forcing a number still writes the server-wide rate, because that is the
// only rate the dongle can listen at - but it is no longer what a normal session does.
document.getElementById('rate').onchange = function(){
  var k = this.value, res = document.getElementById('res');
  if (k === 'auto') {
    res.textContent = '';
    if (labOn) { detectRate(function(){ if (labOn) { poll(); } }); }
    else { document.getElementById('det').textContent = 'the rate is detected from traffic when you press Enable'; }
    return;
  }
  res.textContent = 'forcing the bus to ' + k + ' kbit/s ...';
  fetch('/api/canrate?kbps=' + k).then(function(r){ return r.json(); }).then(function(d){
    res.textContent = 'bus rate forced to ' + d.kbps + ' kbit/s (' + d.slcan + ')' +
                      (d.kbps == 100 ? ' - the field build' : ' - the node must be the matching build');
    if (labOn) { poll(); }
  }).catch(function(e){ res.textContent = 'could not set the bus rate: ' + e; });
};
fetch('/api/canrate').then(function(r){ return r.json(); }).then(function(d){
  // Report the rate the server is on; do NOT preselect it. Preselecting it is what turned "look at the
  // bus" into "silently reconfigure every page at whatever this dropdown happened to hold".
  if (d && d.kbps) {
    var det = document.getElementById('det');
    if (!det.textContent) { det.textContent = 'server listens at ' + d.kbps + ' kbit/s - Enable re-detects it from traffic'; }
  }
}).catch(function(){ });
setInterval(poll, 700);            // ticks every 700 ms, reads nothing unless Enable is on
setInterval(statusCheck, 5000);    // link state is always shown, Enable or not
statusCheck();
setLab(false);
</script></body></html>
'@
}

# per-identifier aggregation, so the page can show the bus without the serial link
function Update-CanIds {
    # Cursor over the ring: every frame is counted exactly once, however often a page polls.
    # This used to re-walk the whole line buffer on every call (so Count inflated on each poll) and then
    # CLEAR that buffer - which deleted frames the lab page and /api/cantrace had not read yet. That is
    # the "the CAN tab shows traffic but the lab shows nothing" class of bug.
    if ($null -eq $script:CanIdsSeen) { $script:CanIdsSeen = 0 }
    foreach ($f in (Get-CanFramesSince ([int]$script:CanIdsSeen) 800)) {
        if ([string]$f.dir -eq 'tx') { $script:CanIdsSeen = [int]$f.seq; continue }  # our own sends are not bus traffic
        $id = $f.id; $dlc = [int]$f.dlc; $data = $f.data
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
        $script:CanIdsSeen = [int]$f.seq
    }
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
            Clear-Incoming 400              # V4.7: drain queued screen frames before the identify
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
            # V4.7: the dongle flushes queued screen frames first (measured 15:48: 256 B of rows before
            # the identity), so drain them into the LCD decoder before asking who is there.
            Clear-Incoming 700
            $id = Get-Identity          # retries internally: rows may come before the answer
            if ($id) { $script:Identity = $id; $script:BoardErr = ''; return $true }
            $nm = $script:BoardName               # Close-Board clears BoardName: capture it first,
            Close-Board                           # otherwise the message read "no answer on " with no name
            $script:BoardErr = 'no answer on ' + $nm + " (the dongle's 8089 bridge answered nothing - it serves one client, is it held by another?)"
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

# ---- ONE UPLOAD AT A TIME: the shared lock with tools\lcd-v36-upload-server.ps1 --------------------------
# The V3.6 CAN upload window (port 8092) and this server's /panel/lcd route both put a pack on the same
# node. They used to run at the same time: the COM5 sender runs ftdi-boot (BOOT0 + RESET), so every serial
# attempt reboots the node in the middle of a CAN upload and the CAN session dies with NAK_NO_SESSION /
# SES_STALE_GEN. Both servers now obey this one lock file (landing_node_LCD\tools\out\upload-lock.txt):
#     kind=can|serial|v2can|identify   pid=<child pid>   started=<yyyy-MM-dd HH:mm:ss>
# A lock whose pid is gone is stale and is removed on sight. The V3.6 server's /cancel kills by that pid.
function Get-UploadLock {
    $lockFile = Join-Path $script:NodeDir 'tools\out\upload-lock.txt'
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
function Set-UploadLock([string]$kind, [int]$lpid) {
    try {
        $lockFile = Join-Path $script:NodeDir 'tools\out\upload-lock.txt'
        @('kind=' + $kind, 'pid=' + $lpid, 'started=' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) |
            Set-Content -LiteralPath $lockFile -Encoding ascii
    } catch { }
}
function Clear-UploadLock([int]$lpid) {
    try {
        $cur = Get-UploadLock
        if ($cur -and $cur.pid -eq $lpid) {
            Remove-Item -LiteralPath (Join-Path $script:NodeDir 'tools\out\upload-lock.txt') -ErrorAction SilentlyContinue
        }
    } catch { }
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

# ---------------------------------------------------------------------------------------------------
# V4.7: ONE PORT FOR THE OPERATOR (8088).
#
# The V3.6/V4.6 upload backend (landing_node_LCD\tools\lcd-v36-upload-server.ps1) used to be a second
# listener on 8092, so the page needed a second origin AND two servers fought over the dongle's single
# 8090 client slot: the backend called /api/can/close on this server before every upload and the GUI
# re-opened the link on its next poll (the "the dongle doesn't connect" that showed up as
# "no answer" from an uploader two seconds after the CAN doctor answered).
#
# The backend is still a separate process (it owns the batch journal, the run flags and the node
# children), but it is now started by start-gui.ps1 as a loopback child of the window (-OwnerPid) and
# these routes are served HERE, on 8088, by forwarding them.  The hand-over is done right here too:
# the CAN link is closed and held BEFORE the request is forwarded (a call back into this server would
# deadlock, because this loop is busy waiting for the backend's answer), and given back as soon as the
# request returns.  -NoGuiRelease is passed by the launcher so the backend does not try the call back.
# ---------------------------------------------------------------------------------------------------
$script:UploadApiPort = 8092

function Test-UploadRoute([string]$p) {
    if ($p -eq '/v46' -or $p -like '/v46/*') { return $true }
    if ($p -eq '/identify' -or $p -eq '/remember' -or $p -eq '/upload' -or $p -eq '/probe' -or
        $p -eq '/cancel' -or $p -eq '/uid' -or $p -eq '/gui') { return $true }
    return $false
}

# the close + hold of /api/can/close, without the HTTP answer (same code, one place)
function Close-CanForHandover([int]$holdSecs) {
    if ($script:CanStream) {
        try {
            $b = [Text.Encoding]::ASCII.GetBytes("C`r")
            $script:CanStream.Write($b, 0, $b.Length)
            $script:CanStream.Flush()
            Start-Sleep -Milliseconds 100
        } catch { }
        try { $script:CanStream.Close() } catch { }
    }
    if ($script:CanClient) {
        try { $script:CanClient.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Both) } catch { }
        Start-Sleep -Milliseconds 80
        try { $script:CanClient.Close() } catch { }
    }
    $script:CanStream = $null
    $script:CanClient = $null
    $script:CanSlcanAlive = $false
    $script:CanLinkDownUntil = $null
    $script:CanLinkDownWhy = ''
    $script:CanBusyUntil = (Get-Date).AddSeconds($holdSecs)
}

function Invoke-UploadProxy($stream, [string]$path, [string]$query) {
    if (-not (Test-UploadRoute $path)) { return $false }
    $url = 'http://127.0.0.1:' + $script:UploadApiPort + $path
    if ($query) { $url += '?' + $query }
    $method = $script:LastMethod
    $body = $script:LastBody

    # which routes use the dongle, and for how long the CAN tabs must stay off it
    $holdSecs = 0
    if ($path -eq '/identify') { $holdSecs = 90 }
    elseif ($path -eq '/v46/floor') { $holdSecs = 150 }
    elseif ($path -eq '/v46/batch' -or $path -eq '/v46/recover') { $holdSecs = 1200 }
    $blocking = ($path -eq '/identify' -or $path -eq '/v46/floor')
    if ($holdSecs -gt 0) { Close-CanForHandover $holdSecs }

    $text = ''
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = $method
        $req.Timeout = 240000
        $req.ReadWriteTimeout = 240000
        $req.Proxy = $null
        if ($method -eq 'POST' -and $body) {
            $b = [Text.Encoding]::UTF8.GetBytes($body)
            $req.ContentType = 'application/json'
            $req.ContentLength = $b.Length
            $rs = $req.GetRequestStream()
            $rs.Write($b, 0, $b.Length)
            $rs.Close()
        }
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd()
        $sr.Close(); $resp.Close()
    } catch [System.Net.WebException] {
        # the answer can still carry a JSON refusal (4xx/5xx from the backend)
        try {
            $r2 = $_.Exception.Response
            if ($r2) {
                $sr2 = New-Object System.IO.StreamReader($r2.GetResponseStream(), [Text.Encoding]::UTF8)
                $text = $sr2.ReadToEnd(); $sr2.Close()
            }
        } catch { }
        if (-not $text) {
            $text = '{"ok":false,"error":"the upload backend (127.0.0.1:' + $script:UploadApiPort +
                    ') is not answering - restart with start-gui.cmd (it starts it with the window)"}'
        }
    } catch {
        $text = '{"ok":false,"error":"upload proxy: ' + ($_.Exception.Message -replace '"', "'") + '"}'
    }
    # a blocking call (identify / floor write) is over when it answers: hand the CAN link back at once.
    # /v46/batch and /v46/recover return as soon as the batch STARTS, so their hold stays until the
    # page says it is finished (/api/can/close?hold=0 after the batch, or "stop").
    if ($blocking -and $holdSecs -gt 0) { $script:CanBusyUntil = (Get-Date) }
    Send-Text $stream '200 OK' 'application/json' $text
    return $true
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

    # Phase 3: '/maint/single', '/maint/batch' and every '/api/maint/*' are served by maint-server.ps1.
    # It answers $true when it handled the request, so the switch below stays exactly as it was.
    if (Invoke-MaintRoute $stream $path $query) { return }

    # V4.7: the upload backend's routes are served here (one port, 8088) - see Invoke-UploadProxy
    if (Invoke-UploadProxy $stream $path $query) { return }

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

        '/menu' {
            # V4.7: the dedicated Menu LCD page - the controller's own screen on the iCAN UART.
            # Self-contained page; it polls /api/screen, which is fed by the server's board link, so it
            # works over the USB dongle bridge and over the dongle's WiFi TCP 8089 alike.
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' $script:MenuHtml; return
        }

        '/menue' {
            # the misspelling that stuck in one session: send it to the real page
            Send-Redirect $stream '/menu' ''; return
        }

        '/ident' {
            # V4.7: the Identification page - the board's serial number (0x3E0) and the project /
            # contact record kept in SQLite for that serial.  Own page, own API (/api/ident*).
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' $script:IdentHtml; return
        }

        '/infovisu' {
            # V4.7: the "Info & Visu." history log of a board - opened as a popup window from /ident
            # or the main page (?serial=C09948 picks the board, otherwise the last one seen).
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' $script:InfoVisuHtml; return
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
                via        = $(if ($script:NetStream) { 'wifi' } elseif ($script:Board -and $script:BoardVia -eq 'dongle') { 'usb' } elseif ($script:Board) { 'serial' } else { '' })
                wifiIp     = $script:NetIp
                wifiPort   = $script:NetPort
                canTotal   = $script:CanTotal
                canIds     = $script:CanIds.Count
                fields     = $script:Defs.Count
                enums      = $script:Enums.Count
                paramsWhen = $script:ParamsWhen
                varsWhen   = $script:VarsWhen
                # V4.7 gateway: how the link is doing (the page shows it, and a repair is visible)
                linkOk     = [bool]$script:Board
                linkAgeMs  = $(if ($script:BoardLastOk -gt [datetime]::MinValue) { [int]((Get-Date) - $script:BoardLastOk).TotalMilliseconds } else { -1 })
                linkRepairs = $script:BoardRepairs
            }
            return
        }

        '/api/connect' {
            # via=dongle: reach the iCAN through the dongle's own UART bridge (no RS232 cable)
            if ($query -match 'via=dongle') {
                $script:BoardVia  = 'dongle'
                $script:BoardPort = ''
            } elseif ($query -match 'via=auto') {
                # V4.7: ONE button for both dongle transports - the USB dongle when Windows sees it
                # (COM bridge), otherwise the dongle's WiFi UART bridge (TCP 8089).  The dongle may be
                # plugged in or not; both must work.
                $autoPort = Find-DonglePort
                if ($autoPort) { $script:BoardVia = 'dongle'; $Dongle = $autoPort; $script:Dongle = $autoPort; $script:BoardPort = '' }
                else           { $script:BoardVia = 'net';    $script:BoardPort = '' }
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
            # V4.7: every connect asks the board for its serial number (0x3E0) and reports whether the
            # database already knows it - an unknown board must go through /ident (first-time form).
            $cSerial = ''
            $cValid = $false
            $cKnown = $false
            $infoSaved = $false
            if ($ok) {
                $cSerial = Get-BoardSerialText
                if ($null -eq $cSerial) { $cSerial = '' }
                $cValid = Test-IdentSerial $cSerial
                if ($cValid) {
                    $script:LastIdentSerial = $cSerial
                    $cRec = Invoke-IdentDb 'get' $cSerial ''
                    if ($cRec -is [string]) { $cRec = $null }
                    $cKnown = ($null -ne $cRec)
                }
            }
            # V4.7: on every connect the iCAN "Info & Visu." data is read from its registers and
            # appended to the board's history log (board_info) - see /infovisu (the popup) and
            # /api/infovisu/history.  Append-only: an older row is never touched.
            if ($ok -and $cValid) {
                try {
                    $snap = Get-InfoVisuSnapshot
                    if ($snap) { $sres = Save-InfoVisuSnapshot $snap $cSerial; $infoSaved = [bool]($sres -and $sres.ok) }
                } catch { }
            }
            # V4.7: the CREP table (what the landing / car displays show per floor) is re-read from the
            # board on every connect, so the lift panel shows what is ON THE NODE now + when it was read
            $crepRead = $false
            if ($ok) { try { $crepRead = Update-CrepFromBoard } catch { } }
            Send-Json $stream @{ ok = $ok; identity = $script:Identity; port = $script:BoardName; error = $script:BoardErr
                serial = $cSerial; serial_valid = $cValid; serial_known = $cKnown; info_saved = $infoSaved
                crep_read = $crepRead; crep_when = $script:CrepWhen
                needs_identification = ($ok -and ((-not $cValid) -or (-not $cKnown))) }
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
            # The '8' command writes a WHOLE byte, so a row that is one flag of a bit field (BitIndex
            # >= 0) cannot be written on its own: a 0/1 would wipe the seven other flags of that byte.
            # Everything else is written as ceil(bits/8) bytes - including the 6-bit CREP_9..CREP_31
            # and the 7-bit NIVRAP, whose value simply lives in the low bits of one byte.
            # (This used to refuse every field whose width was not a multiple of 8, which made the
            # panel's "Floor labels" set button impossible for floors 9 and above.)
            if ([int]$def.Bit -ge 0) { $r.error = 'this row is one flag of a bit field - write the parameter it belongs to'; Send-Json $stream $r; return }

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

            $bytes = [int][math]::Ceiling($bits / 8.0)      # 6 bit -> 1 byte, 8 -> 1, 16 -> 2, 32 -> 4
            for ($i = 0; $i -lt $bytes; $i++) {
                $b  = [int](($n -shr (8 * $i)) -band 0xFF)
                $a  = [int]$def.Addr + $i
                # Checksum = addrHi + addrLo + data (iCan 4.23, 0x14EAC:
                #   ((int)addr + (addr >> 8) + data) & 0xFF
                # ). Summing the FULL address and masking is only the same below 0x100: at 0x00100 the
                # board wants 0x00 + 0x01 + data, and a frame summed the other way is dropped in
                # silence - which is why every CREP_n write (0x00100 + 4n) answered
                # "only 0 of 1 byte(s) accepted", i.e. the panel's Floor labels "set" did nothing.
                $cs = ((($a -band 0xFF) + (($a -shr 8) -band 0xFF) + $b) -band 0xFF)
                Send-Frame ('80' + $a.ToString('X4') + $b.ToString('X2') + $cs.ToString('X2'))
                if ((Read-Frame 900).Trim() -eq '0') { $r.sent++ }
            }
            $r.bytes = $bytes
            $r.raw   = $n
            $r.addr  = ('0x{0:X5}' -f [int]$def.Addr)
            $r.ok    = ($r.sent -eq $bytes)
            if (-not $r.ok) { $r.error = ('only {0} of {1} byte(s) accepted - check the frame format' -f $r.sent, $bytes) }

            # A write must be visible AT ONCE in the Menu (LCD) tab and in the parameter table: both
            # read their values from the two snapshots (ParamsBuf / VarsBuf), and those are only
            # replaced by a full read (64 blocks ~ 5 s, 320 blocks ~ 25 s). So re-read just the
            # 16-byte block the field lives in (one frame) and copy it over the snapshot; when the
            # board does not answer, patch the bytes we just got ACKed instead, so the page at
            # least shows what was written. Without this the row kept its old value until the next
            # background read, which is what "the menu does not refresh after a write" was.
            if ($r.ok) {
                $buf = $null
                if ($def.Region -eq 'Parametres') { $buf = $script:ParamsBuf } else { $buf = $script:VarsBuf }
                if ($null -ne $buf) {
                    $blk = [int]$def.Addr -band 0xFFFFFFF0
                    $fresh = $null
                    try { $fresh = Read-Block ([int]$blk) } catch { $fresh = $null }
                    if ($null -ne $fresh -and ($blk + 16) -le $buf.Length) {
                        [Array]::Copy($fresh, 0, $buf, $blk, 16)
                        $r.snapshot = 'board'
                    } else {
                        for ($i = 0; $i -lt $bytes; $i++) {
                            $a = [int]$def.Addr + $i
                            if ($a -ge 0 -and $a -lt $buf.Length) { $buf[$a] = [int](($n -shr (8 * $i)) -band 0xFF) }
                        }
                        $r.snapshot = 'written'
                    }
                }
                # V4.7: a CREP_n write is the panel's "set floor label" - keep the CREP table the panel
                # shows in step with it at once (the value was ACKed byte by byte), and say when.
                if ($script:CrepBuf -and ($def.Name -like 'CREP_*')) {
                    for ($i = 0; $i -lt $bytes; $i++) {
                        $a = [int]$def.Addr + $i
                        if ($a -ge 0 -and $a -lt $script:CrepBuf.Length) {
                            $script:CrepBuf[$a] = [int](($n -shr (8 * $i)) -band 0xFF)
                        }
                    }
                    $script:CrepWhen = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    $script:CrepSrc  = 'written'
                }
            }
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

        '/panel/lcd/watch' {
            # V2.42: watch the bus for N seconds and report what the nodes and the controller say:
            #   nodes  - every 0x7E1 answer (0x7E0 broadcast is sent first), i.e. "who is alive"
            #   calls  - every 0x040+floor frame, i.e. "which button that node pressed" (1 up, 2 down, 3 both)
            #   lamps  - every 0x02C / 0x02D echo, i.e. "the controller registered it, so the lamp is lit"
            # That triple is what turns "the BTN jack does nothing" into a specific failure: no call frame =
            # the contact/node is the problem; call but no lamp echo = the controller; echo but no light = the
            # lamp drive.
            $secs = 10
            if ($query -match 'secs=(\d+)') { $secs = [Math]::Max(2, [Math]::Min(120, [int]$matches[1])) }
            $kbps = [int]$script:CanKbps
            if ($query -match 'kbps=(\d+)') { $kbps = [int]$matches[1] }

            $js = Join-Path $script:NodeDir 'tools\lcd-can-doctor.js'
            if (-not (Test-Path -LiteralPath $js)) { Send-Json $stream @{ ok = $false; error = 'lcd-can-doctor.js missing' }; return }
            if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
            # The doctor window owns the dongle until it ends: no page poll may grab the single client
            # meanwhile. V3.5 FIX: this used to be secs + 45, and the doctor page re-runs its watch the
            # moment one ends ("keep watching" is ticked by default) - so the lease was ALWAYS in the
            # future and every other reader (the CAN lab, /api/cantrace, the CAN tab) was starved for ever.
            # It only has to cover the tool's own run plus a short tail.
            $script:CanBusyUntil = (Get-Date).AddSeconds($secs + 5)

            $wargs = @($js, '--json', '--watch', "$secs", '--kbps', "$kbps")
            # Only aim the doctor at the WiFi dongle when the server itself is on that link. Passing the
            # recorded 192.168.x.x unconditionally made every doctor run on a bench with the USB dongle
            # wait 20 s for a TCP connect that nobody answered (socket: connect ETIMEDOUT ...:8090) and
            # report "no report" instead of walking the bus on the COM port.
            if ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp)) {
                $wargs += @('--host', "$($script:NetIp)")
            }
            $oj = Join-Path $script:OutDir 'doctor-watch.json'
            $ej = Join-Path $script:OutDir 'doctor-watch.err'
            try {
                $p = Start-Process node -ArgumentList $wargs -NoNewWindow -PassThru `
                        -RedirectStandardOutput $oj -RedirectStandardError $ej
                [void]$p.WaitForExit((($secs + 30) * 1000))
                $outTxt = Get-Content -LiteralPath $oj -Raw -ErrorAction SilentlyContinue
                $errTxt = Get-Content -LiteralPath $ej -Raw -ErrorAction SilentlyContinue
            } catch {
                Send-Json $stream @{ ok = $false; error = $_.Exception.Message }
                return
            }
            $rep2 = $null
            try { $rep2 = $outTxt | ConvertFrom-Json } catch { }
            if (-not $rep2) {
                # The tool reaches the dongle over its WiFi SLCAN port (TCP 8090). When that port does not
                # answer - stale address, or the dongle is on USB only - the server watches the bus through
                # its own CAN link instead, so the page still shows nodes and buttons on a USB bench.
                $rep2 = Watch-CanBus $secs
                $rep2 | Add-Member -NotePropertyName toolError -NotePropertyValue (($errTxt + ' ' + $outTxt).Trim()) -Force
            }
            # V4.7: every scan feeds the project node registry too (the CAN doctor's FIND included):
            # new UIDs are added, the ones that did not answer are marked not available.
            try { if ($rep2 -and $rep2.nodes) { [void](Update-NodesFromReport $rep2) } } catch { }
            Send-Json $stream $rep2
            return
        }

        '/panel/lcd/scan' {
            # "scan nodes" on the /candoctor page: the dedicated 0x7E0 request floor by floor, answered on
            # 0x7E0 itself with d0 'N', d1 floor. Runs on the server's own CAN link (the one the CAN tab
            # uses), so it works on a USB bench as well as over the dongle's WiFi - no second client and no
            # dongle IP involved. The node tool (tools\lcd-can-doctor.js) does the same walk over SLCAN/TCP.
            $floors = 16
            if ($query -match 'floors=(\d+)') { $floors = [math]::Max(1, [math]::Min(64, [int]$matches[1])) }
            $from = 1
            if ($query -match 'from=(\d+)') { $from = [math]::Max(0, [math]::Min(63, [int]$matches[1])) }
            $rep = 1
            if ($query -match 'repeat=(\d+)') { $rep = [math]::Max(1, [math]::Min(9, [int]$matches[1])) }
            $ms = 400
            if ($query -match 'ms=(\d+)') { $ms = [math]::Max(120, [math]::Min(3000, [int]$matches[1])) }
            Send-Json $stream (Invoke-DoctorScan $floors $from $rep $ms)
            return
        }

        '/panel/lcd/doctor' {
            # V2.41: the CAN doctor as a page button. Runs tools\lcd-can-doctor.js --json on the bus and hands its
            # report to the designer, which renders the table (floor / version / content / uptime / TEC-REC).
            #   ?floors=16&from=1&repeat=1&kbps=100      or      ?all=1
            # The SLCAN socket takes one client, and the server keeps it open for its own CAN features, so it is
            # closed first - otherwise the doctor would connect to nothing.
            $floors = 16
            if ($query -match 'floors=(\d+)') { $floors = [int]$matches[1] }
            $from = 1
            if ($query -match 'from=(\d+)') { $from = [int]$matches[1] }
            $rep = 1
            if ($query -match 'repeat=(\d+)') { $rep = [int]$matches[1] }
            $kbps = [int]$script:CanKbps
            if ($query -match 'kbps=(\d+)') { $kbps = [int]$matches[1] }

            $js = Join-Path $script:NodeDir 'tools\lcd-can-doctor.js'
            if (-not (Test-Path -LiteralPath $js)) { Send-Json $stream @{ ok = $false; error = 'lcd-can-doctor.js missing' }; return }
            if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }

            $dargs = @($js, '--json', '--floors', "$floors", '--from', "$from", '--repeat', "$rep", '--kbps', "$kbps")
            if ($query -match 'all=1') { $dargs += '--all' }
            # same rule as the watch route: the WiFi address only applies when the server is on WiFi
            if ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp)) {
                $dargs += @('--host', "$($script:NetIp)")
            }

            $outTxt = ''
            $errTxt = ''
            try {
                $p = Start-Process node -ArgumentList $dargs -NoNewWindow -PassThru `
                        -RedirectStandardOutput (Join-Path $script:OutDir 'doctor.json') `
                        -RedirectStandardError  (Join-Path $script:OutDir 'doctor.err')
                [void]$p.WaitForExit(120000)
                $outTxt = Get-Content -LiteralPath (Join-Path $script:OutDir 'doctor.json') -Raw -ErrorAction SilentlyContinue
                $errTxt = Get-Content -LiteralPath (Join-Path $script:OutDir 'doctor.err')  -Raw -ErrorAction SilentlyContinue
            } catch {
                Send-Json $stream @{ ok = $false; error = $_.Exception.Message }
                return
            }
            $rep2 = $null
            try { $rep2 = $outTxt | ConvertFrom-Json } catch { }
            if (-not $rep2) {
                # The tool reaches the dongle over its WiFi SLCAN port. When that port does not answer (stale
                # address, dongle on USB only) walk the floors on the server's own CAN link instead - same
                # contract: request 0x7E0, answer on 0x7E0 with d0 'N'.
                $msDoc = 400
                if ($query -match 'ms=(\d+)') { $msDoc = [math]::Max(120, [math]::Min(3000, [int]$matches[1])) }
                $rep2 = Invoke-DoctorScan $floors $from $rep $msDoc
                if ($rep2) {
                    $rep2 | Add-Member -NotePropertyName toolError -Force `
                        -NotePropertyValue (($errTxt + ' ' + $outTxt).Trim())
                }
            }
            if (-not $rep2) {
                Send-Json $stream @{ ok = $false
                                     error = ('the doctor produced no report: ' + (($errTxt + ' ' + $outTxt).Trim()))
                                     raw = $outTxt }
                return
            }
            # ok = true only when something actually answered the walk; the tool's own report never set it,
            # while the native scan already says whether it had a link at all.
            if (-not ($rep2.PSObject.Properties.Name -contains 'ok')) {
                $rep2 | Add-Member -NotePropertyName ok -NotePropertyValue $true -Force
            }
            Send-Json $stream $rep2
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

        '/panel/lcd/floor' {
            # The CAN doctor's node popup: set the node address ("floor") over CAN.
            #   OP_APPLY = 0x05, APPLY_FLOOR = 5, d2 = floor 0..63   (proto.h:83, proto.c:372-373)
            # A settings write, so the answer must be positive: ok only when the node acked on 0x2A1
            # (status 0). Nothing is assumed - no ack, no "ok".
            # V4.7: &uid=<24 hex> runs the V4.6 session sequence for THAT node (tools\lcd-can-v46-floor.js)
            # - a V4.6 node ignores the session-less broadcast, so "learn floor from the next call"
            # needs this path to really write the floor on the node that pressed the button.
            if ($query -notmatch 'floor=(\d+)') {
                Send-Json $stream @{ ok = $false; error = 'floor= required (0..63)' }
                return
            }
            $fl = [int]$matches[1]
            if ($fl -lt 0 -or $fl -gt 63) {
                Send-Json $stream @{ ok = $false; error = 'floor must be 0..63 (6 bits on the wire)' }
                return
            }
            $fuid = ''
            if ($query -match 'uid=([0-9A-Fa-f]{20,24})') { $fuid = $matches[1].ToUpper() }
            if ($fuid) {
                Send-Json $stream (Set-LcdFloorV46 $fuid $fl)
                return
            }
            Send-Json $stream (Set-LcdFloorCan $fl)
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
            # The designer's verify button: PING -> IDENT with no upload, so the verdict comes from the node
            # rather than from the sender's own log.
            # V2.49: this route existed TWICE in the switch and only this (the first) copy ever ran, because
            # each case returns - the second copy, which carried the ROM-loader recovery below, was
            # unreachable. Merged here so there is exactly one implementation of "is it really in there?".
            # RTS is left alone on purpose: it is BOOT0 on this lead, and holding it high puts the MCU in
            # the ROM loader (a node that looks deaf).
            $com = 'COM5'
            if ($query -match 'port=([A-Za-z0-9]+)') { $com = $matches[1].ToUpper() }
            try { Close-Board } catch { }          # a D2XX handle and our COM handle exclude each other
            $ident = $null
            try { $ident = Get-LcdIdent $com } catch { }
            if (-not $ident -or -not $ident.ok) {
                # Nothing answered. The node is most likely parked in the ST ROM loader: ftdi-flash.ps1 leaves
                # the adapter's lines in the loader position and FT_Close() glitches them, and a reset in
                # that state starts the loader, which never answers a PING at any application baud. Run the
                # vendor's own "start the application" sequence (BOOT0 low + RESET pulse) and ask once more.
                $bootTool = Join-Path $script:NodeDir 'tools\ftdi-boot.ps1'
                if (Test-Path -LiteralPath $bootTool) {
                    try { Close-Board } catch { }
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

            # ONE UPLOAD AT A TIME (shared lock with tools\lcd-v36-upload-server.ps1). Refuse before touching
            # the port or the dongle: a second sender would reboot the node under the first one.
            $lk = Get-UploadLock
            if ($lk) {
                Send-Json $stream @{ ok = $false; via = $via; bytes = $bytes.Length
                                     error = ('another upload is already in progress (' + $lk.kind + ', pid ' + $lk.pid +
                                              ', started ' + $lk.started + ') - only one upload can run at a time; ' +
                                              'press "cancel upload" in the CAN upload window or wait for it to finish') }
                return
            }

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
                Set-UploadLock 'serial' ([int]$ch.Id)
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
                Clear-UploadLock ([int]$ch.Id)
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

            # CAN: the SLCAN socket takes ONE client, and that client is us -> hand it over BEFORE probing.
            # This order was the bug behind "no answer from the dongle on 192.168.1.52:8090 within 1.5 s":
            # any page that polls CAN (/api/monitor, /api/cantrace - the CAN doctor polls every 3 s) keeps
            # $script:CanStream open, so the probe hit a dongle that was already taken and reported it as
            # "off or off the network" while ping answered fine. Yesterday it worked because no page was
            # holding the socket.
            if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
            if ($script:CanClient) { try { $script:CanClient.Close() } catch { }; $script:CanClient = $null }
            Start-Sleep -Milliseconds 150          # let the dongle see the disconnect before we knock again
            if (-not $script:NetIp) {
                Send-Json $stream @{ ok = $false; via = 'can'; bytes = $bytes.Length
                                     error = 'no dongle address saved: the CAN carrier needs the WiFi dongle (setup on the WiFi tab) - use send over serial for the PROGRAM header' }
                return
            }
            # Probe: without this an unreachable dongle costs ~21 s of TCP SYN timeout inside node, and the
            # person who clicked just sees a dead button.
            $probe = $false
            try {
                $tc = New-Object Net.Sockets.TcpClient
                $ar = $tc.BeginConnect($script:NetIp, 8090, $null, $null)
                if ($ar.AsyncWaitHandle.WaitOne(1500)) { $tc.EndConnect($ar); $probe = $true }
                # V4.6d: a BARE connect + Close() wedges this dongle - its SLCAN task does not survive losing
                # its client without the channel-close command, and it then answers ICMP but NOT 8090 until
                # it is power-cycled.  Measured in landing_node_LCD (2026-12-22): connect -> Close() -> the
                # next connect 3 s later got no answer.  So the probe closes the way /api/can/close does:
                # 'C' first, let it be processed, shut both directions down, then drop the handle.
                if ($probe) {
                    try {
                        $sb = $tc.GetStream()
                        $cb = [Text.Encoding]::ASCII.GetBytes("C`r")
                        $sb.Write($cb, 0, $cb.Length); $sb.Flush()
                        Start-Sleep -Milliseconds 150
                    } catch { }
                    try { $tc.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Both) } catch { }
                    Start-Sleep -Milliseconds 100
                }
                $tc.Close()
            } catch { }
            if (-not $probe) {
                Send-Json $stream @{ ok = $false; via = 'can'; host = $script:NetIp; bytes = $bytes.Length
                                     error = ('no answer from the dongle on ' + $script:NetIp + ':8090 within 1.5 s - ' +
                                              'ping it first (it answers ICMP but not 8090 when it is still holding a stale ' +
                                              'client: power-cycle the dongle if this repeats); the serial path needs no dongle') }
                return
            }
            $js = Join-Path $script:NodeDir 'tools\lcd-upload.js'
            if (-not (Test-Path -LiteralPath $js)) { Send-Json $stream @{ ok = $false; error = 'lcd-upload.js missing' }; return }
            # V2.47: the bus rate comes from the page. It used to be absent, so lcd-upload.js fell back to its
            # own 100 kbit/s default - on a dedicated 500 kbit/s pair (the build that prints "can: pinned to
            # 500 kbit/s") every object answered "BEGIN not acked" and nothing moved, with no hint why.
            $canKbps = [int]$script:CanKbps
            if ($query -match 'kbps=(\d+)') { $canKbps = [math]::Max(10, [math]::Min(1000, [int]$matches[1])) }
            # An upload implies the bus rate it runs at: remember it, so the polls and the doctor that follow
            # look at the same rate instead of silently reopening at 100 kbit/s.
            if ($canKbps -ne [int]$script:CanKbps) {
                $script:CanKbps = $canKbps
                try { Set-Content -LiteralPath $script:CanKbpsFile -Value "$canKbps" -Encoding ascii } catch { }
            }
            $clog = $tmp + '.log'
            # From here until the estimate runs out, no polling route touches the dongle (see CanBusyUntil).
            $script:CanBusyUntil = (Get-Date).AddSeconds([math]::Min(3600, [math]::Max(120, ($bytes.Length / 2500) + 60)))
            $ch = Start-Process node -WindowStyle Hidden -PassThru `
                      -ArgumentList @($js, $tmp, '--host', $script:NetIp, '--port', '8090', "--kbps=$canKbps") `
                      -RedirectStandardOutput $clog -RedirectStandardError ($tmp + '.err')
            Set-UploadLock 'v2can' ([int]$ch.Id)
            # The 90 s wall was the second half of that bug: a 2.7 MB pack is ~100 s on a 500 kbit/s pair and
            # ~500 s at 100 kbit/s, so the uploader was killed mid-object and the page said "still running
            # after 90 s". Same size-aware budget as the serial path.
            $cbudget = [int]([Math]::Min(3600, [Math]::Max(600, ($bytes.Length / 2500) + 180)))
            $finished = Wait-Child $ch ($cbudget * 1000)
            Clear-UploadLock ([int]$ch.Id)
            $ok = ($finished -and $ch.HasExited -and $ch.ExitCode -eq 0)
            # [string] on every line: Get-Content objects carry PSPath/PSDrive metadata, and
            # ConvertTo-Json -Depth 6 turned 5 log lines into a 14 MB response.
            $lines = @()
            if (Test-Path -LiteralPath $clog) {
                $lines = @(Get-Content -LiteralPath $clog -TotalCount 40 | ForEach-Object { [string]$_ })
            }
            Send-Json $stream @{ ok = $ok; via = 'can'; host = $script:NetIp; bytes = $bytes.Length
                                 kbps = $canKbps
                                 error = $(if ($ok) { '' } elseif (-not $finished) { 'the upload was still running after 90 s and was killed' }
                                           else { ('upload failed at ' + $canKbps + ' kbit/s - ' +
                                                  'check that the node is built for this rate (the plain image is 100 kbit/s, ' +
                                                  '-Define CAN_RATE_KBPS=500 prints "can: pinned to 500 kbit/s") and that ' +
                                                  'the dongle answers on ' + $script:NetIp + ':8090') })
                                 log = $lines }
            return
        }

        # NOTE (V2.49): '/panel/lcd/log' and '/panel/lcd/verify' used to appear a SECOND time here. Since
        # every case returns, those copies could never run - dead code that silently shadowed the better
        # implementation (the second verify had the ROM-loader recovery, the second log truncated at 4 KB).
        # Both are merged into their first occurrence above; one route, one behaviour.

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
                                     alive = $map.alive
                                     sent = $map.sent; tx = $map.tx
                                     kbps = $map.kbps; slcan = $map.slcan
                                     connected = $map.connected; link = $map.link
                                     linkError = $map.linkError; busy = $map.busy
                                     busyReason = $map.busyReason
                                     seq = $map.seq; rxBytes = $map.rxBytes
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

        '/api/canlab/detect' {
            # Which bit rate is this bus actually running at?
            #
            # A CAN receiver only decodes a bus that is programmed at its own rate: listen at 100 k on a
            # 500 k bus and you get nothing at all - identically to a dead node. That is why the lab carried
            # a rate selector, and why a wrong pick looked like "the node stopped answering". This route
            # removes the guess: it programs one rate, listens, counts the frames that decode, and the rate
            # that yields frames IS the bus rate. Nothing is transmitted during the sweep, so it cannot
            # disturb a node or a controller.
            #
            # GET /api/canlab/detect             -> sweep 100 and 500 kbit/s, 700 ms each
            # GET /api/canlab/detect?ms=1200     -> longer listen per rate (a slow caller / rare traffic)
            # GET /api/canlab/detect?rates=100,250,500
            #
            # On a hit the rate is remembered (tools\out\can-kbps.txt), so every other page and route -
            # PING, FIND, an upload - listens at the rate the bus proved, not at whatever was guessed last.
            try {
                if ($script:Maint.Hold) {
                    Send-Json $stream @{ ok = $false; detected = $false
                                         error = 'the bus is held by a maintenance session' }
                    return
                }
                $ms = 700
                if ($query -match 'ms=(\d+)') { $ms = [Math]::Max(200, [Math]::Min(3000, [int]$matches[1])) }
                $cands = @(100, 500)
                if ($query -match 'rates=([0-9,]+)') {
                    $cands = @($matches[1].Split(',') | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 10 -and $_ -le 1000 })
                }
                $was   = [int]$script:CanKbps
                $tried = @()
                $hit   = $null

                foreach ($k in $cands) {
                    $rc = Get-SlcanRateCmd $k
                    # Switch the LIVE link (C -> Sx -> O). Closing the TCP stream and reconnecting is what
                    # used to leave the dongle silent; this sequence is what /api/agent/can/rate proved works.
                    if ($script:CanStream) {
                        try {
                            foreach ($c in @('C', $rc, 'O')) {
                                $b = [Text.Encoding]::ASCII.GetBytes($c + "`r")
                                $script:CanStream.Write($b, 0, $b.Length); $script:CanStream.Flush()
                                Start-Sleep -Milliseconds 90
                            }
                        } catch { }
                    }
                    $script:CanKbps = $k            # if the stream has to be opened, open it at this rate
                    $before = [int]$script:CanTotal
                    $deadline = (Get-Date).AddMilliseconds($ms)
                    while ((Get-Date) -lt $deadline) {
                        $null = Drain-Can 100
                        Start-Sleep -Milliseconds 60
                    }
                    $n = [int]$script:CanTotal - $before
                    $tried += ,([pscustomobject]@{ kbps = $k; slcan = $rc; frames = $n })
                    if ($n -gt 0) { $hit = $k; break }
                }

                if ($hit) {
                    $script:CanKbps = $hit
                    try { Set-Content -LiteralPath $script:CanKbpsFile -Value "$hit" -Encoding ascii } catch { }
                    $frames = 0
                    foreach ($t in $tried) { if ($t.kbps -eq $hit) { $frames = $t.frames } }
                    Send-Json $stream @{ ok = $true; detected = $true; kbps = $hit
                                         slcan = (Get-SlcanRateCmd $hit); frames = $frames
                                         ms = $ms; tried = @($tried) }
                    return
                }

                # Nothing decoded anywhere: put the link back the way it was and say so plainly. This is not
                # a fault of the detector - a silent bus cannot be identified, and guessing is what the
                # manual selector did wrong.
                $script:CanKbps = $was
                if ($script:CanStream) {
                    try {
                        foreach ($c in @('C', (Get-SlcanRateCmd $was), 'O')) {
                            $b = [Text.Encoding]::ASCII.GetBytes($c + "`r")
                            $script:CanStream.Write($b, 0, $b.Length); $script:CanStream.Flush()
                            Start-Sleep -Milliseconds 90
                        }
                    } catch { }
                }
                Send-Json $stream @{ ok = $false; detected = $false; kbps = $was
                                     ms = $ms; tried = @($tried)
                                     error = ('no frame decoded at ' + (($tried | ForEach-Object { '' + $_.kbps }) -join ' or ') +
                                              ' kbit/s in ' + $ms + ' ms each - the bus is silent, so there is nothing to lock onto. ' +
                                              'Press a call button (or PING from the CAN doctor) while it sweeps.') }
            } catch {
                Send-Json $stream @{ ok = $false; detected = $false
                                     where = ('icangui-web.ps1:' + $_.InvocationInfo.ScriptLineNumber)
                                     error = ('rate detection failed: ' + $_.Exception.Message) }
            }
            return
        }

        '/api/can/close' {
            # CLOSE THE SESSION THE WAY THE DONGLE EXPECTS.
            #
            # Measured 2026-12-02: dongle alive at 12:40:33 (V answered, 36 B read), then the server was
            # killed at 12:43 and the same socket accepted the next connection but answered NOTHING - V, C,
            # S3, O and frame acks all silent, while ICMP and 8089 stayed fine. Its SLCAN task does not
            # survive losing its client abruptly (a RST from a killed process). Every restart today wedged
            # it that way.
            #
            # So: close the channel first (C), let it be processed, shut the socket down in both directions,
            # and only then drop it. Call this before stopping the server.
            $was = [bool]$script:CanStream
            if ($script:CanStream) {
                try {
                    $b = [Text.Encoding]::ASCII.GetBytes("C`r")
                    $script:CanStream.Write($b, 0, $b.Length)
                    $script:CanStream.Flush()
                    Start-Sleep -Milliseconds 100
                } catch { }
                try { $script:CanStream.Close() } catch { }
            }
            if ($script:CanClient) {
                try { $script:CanClient.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Both) } catch { }
                Start-Sleep -Milliseconds 80
                try { $script:CanClient.Close() } catch { }
            }
            $script:CanStream = $null
            $script:CanClient = $null
            $script:CanSlcanAlive = $false
            $script:CanLinkDownUntil = $null       # a fresh open is wanted, not a cached verdict
            $script:CanLinkDownWhy   = ''
            # HOLD: closing the socket is NOT a handover. Every polling route - Drain-Can, Can-Pump,
            # /api/can/status, the doctor page, canlab - reopens the link on its next poll and takes the
            # dongle's single client slot straight back. Then an outside tool (the V3.6 upload server) sends
            # its frames, the node answers, and the answers land in THIS server's stream: from the tool it
            # looks exactly like "the node did not answer", which is what the bench kept reporting while the
            # CAN doctor answered a PING a second earlier.
            # CanBusyUntil is already this server's own way of saying that (Drain-Can returns early while it
            # is set), so the same route can hand the bus over for a while:
            #     /api/can/close?hold=240   -> close now, nobody reopens for 240 s
            #     /api/can/close?hold=0     -> give it back at once (the next poll reopens)
            $hold = 0
            if ($query -match 'hold=(\d+)') { $hold = [int]$matches[1] }
            $script:CanBusyUntil = (Get-Date).AddSeconds($hold)
            Send-Json $stream @{ ok = $true; wasOpen = $was; holdFor = $hold }
            return
        }

        '/api/can/status' {
            # One honest answer to "is the dongle there?". Every page used to infer it from an empty frame
            # list, which is also what a quiet bus looks like - so a dead link and a silent node were
            # indistinguishable. Can-Pump is the kernel's only reader, so this costs nothing when the
            # link is already open.
            $null = Can-Pump 100
            # V3.5: "connected" must count BOTH transports. It used to be $script:CanStream only, so a dongle
            # attached over USB (COM4 on the bench, after a reflash) reported connected:false while it was
            # happily answering PINGs - and /api/can/status then tried to open WiFi and said "no dongle
            # address saved", which is nonsense when a USB dongle is open.
            $connected = ([bool]$script:CanStream -or [bool]$script:DongleSp)
            $err = ''
            if (-not $connected -and $script:NetIp) {
                $err = [string](Open-CanLink)          # one attempt; a failure is cached for 3 s
                $connected = ([bool]$script:CanStream -or [bool]$script:DongleSp)
            }
            Send-Json $stream @{
                ok        = $true
                ip        = $script:NetIp
                port      = 8090
                connected = $connected
                link      = $(if ($script:CanStream) { 'wifi' } elseif ($script:DongleSp) { 'usb' } else { 'none' })
                slcanAlive = [bool]$script:CanSlcanAlive
                kbps      = [int]$script:CanKbps
                slcan     = (Get-SlcanRateCmd ([int]$script:CanKbps))
                error     = $err
                frames    = [int]$script:CanTotal
                seq       = [int]$script:CanRingSeq
                rxBytes   = [int]$script:CanRxBytes
                busy      = ((Get-Date) -lt $script:CanBusyUntil)
                busyReason = $(if ((Get-Date) -lt $script:CanBusyUntil) {
                                  'the dongle is held by a CAN doctor watch or an upload until ' + $script:CanBusyUntil.ToString('HH:mm:ss')
                              } else { '' })
                maint     = [bool]$script:Maint.Hold
            }
            return
        }

        '/api/can/selftest' {
            # Proves the property the whole kernel exists for: ONE frame, TWO readers, both see it -
            # and a third reader joining late still gets it from its own cursor. It injects three
            # synthetic frames, reads them back twice plus once through the lab classifier, then puts the
            # ring back exactly as it was. Run this before blaming the node or the dongle.
            try {
                $sRing   = @($script:CanRing.ToArray());   $sSeq   = [int]$script:CanRingSeq
                $sTotal  = [int]$script:CanTotal;          $sTrace = @($script:CanTrace.ToArray())
                $sTraceN = [int]$script:CanTraceN;         $sLines = @($script:CanLines.ToArray())
                $sLab    = @($script:Lab.ToArray());       $sLabSeen = [int]$script:LabSeen
                $sLabAns = [int]$script:LabAnswer;         $sLabCall = [int]$script:LabCall
                $sLabAlive = [int]$script:LabAlive;        $sLabIds  = $script:LabIds.Clone()
                $sLabSent = [int]$script:LabSent;          $sTxCount = [int]$script:CanTxCount

                $script:CanRing.Clear(); $script:CanTrace.Clear(); $script:CanLines.Clear()
                $script:CanRingSeq = 0; $script:CanTotal = 0; $script:CanTraceN = 0
                $script:Lab.Clear(); $script:LabSeen = 0; $script:LabAnswer = 0
                $script:LabCall = 0; $script:LabAlive = 0; $script:LabIds = @{}
                $script:LabSent = 0; $script:CanTxCount = 0

                # what a real conversation looks like: a DLC-1 landing call (rx), the doctor's PING (tx,
                # recorded by the server because SLCAN never echoes it), then the node's answer (rx)
                Add-CanFrameLine 't04110'                                   # 0x041 call, mask 0 (released)
                Note-CanTx ('2A0' + '8' + '01' + ('00' * 7)) 'doctor-ping'   # the request, as a tx entry
                Add-CanFrameLine ('t2A1' + '8' + '02' + '00' + '0C' + '01' + '02' + '04' + '00' + '00')  # answer

                $a = @(Get-CanFramesSince 0 100)             # reader A: the CAN lab page
                $b = @(Get-CanFramesSince 0 100)             # reader B: the doctor / agent API
                $c = @(Get-CanFramesSince 2 100)             # reader A again, from where it had got to

                foreach ($f in (Get-CanFramesSince 0 100)) { Lab-Note $f.id ([int]$f.dlc) $f.data ([string]$f.dir) ([string]$f.src) }
                $labCount = [int]$script:Lab.Count          # captured BEFORE the ring is put back
                $labAns   = [int]$script:LabAnswer
                $labSent  = [int]$script:LabSent

                $pass = ($a.Count -eq 3 -and $b.Count -eq 3 -and $c.Count -eq 1 -and
                         $c[0].id -eq '2A1' -and $labCount -eq 3 -and $labAns -eq 1 -and $labSent -eq 1)

                # put the real ring back, untouched ([string[]] on CanLines: it is a List[string], and an
                # object[] does not convert implicitly - that throw is what left the synthetic frames behind)
                $script:CanRing.Clear();   $script:CanRing.AddRange([object[]]$sRing)
                $script:CanTrace.Clear();  $script:CanTrace.AddRange([object[]]$sTrace)
                $script:CanLines.Clear();  $script:CanLines.AddRange([string[]]$sLines)
                $script:CanRingSeq = $sSeq; $script:CanTotal = $sTotal; $script:CanTraceN = $sTraceN
                $script:Lab.Clear();       $script:Lab.AddRange([object[]]$sLab)
                $script:LabSeen = $sLabSeen;  $script:LabAnswer = $sLabAns
                $script:LabCall = $sLabCall;  $script:LabAlive = $sLabAlive
                $script:LabIds  = $sLabIds;   $script:LabSent = $sLabSent
                $script:CanTxCount = $sTxCount

                Send-Json $stream @{
                    ok = $pass; injected = 3
                    readerA = $a.Count; readerB = $b.Count; cursorFrom2 = $c.Count
                    cursorFirstId = $(if ($c.Count) { $c[0].id } else { '' })
                    labRows = $labCount; labAnswers = $labAns; labSent = $labSent
                    note = 'two readers see the same 3 frames (2 received + 1 sent by us), and a late reader gets ' +
                           'the one after its cursor: this is what makes the lab page and the CAN doctor able to ' +
                           'look at the bus at the same time'
                }
            } catch {
                Send-Json $stream @{ ok = $false
                                     where = ('icangui-web.ps1:' + $_.InvocationInfo.ScriptLineNumber)
                                     error = ('selftest failed: ' + $_.Exception.Message) }
            }
            return
        }

        '/api/can/probe' {
            # BYTE-LEVEL DIALOGUE WITH THE DONGLE, ON THE SERVER'S OWN SOCKET.
            #
            # The dongle accepts exactly one SLCAN client, and this server is usually that client, so a
            # script cannot connect to 8090 to ask questions while the GUI is running (measured 12:41:37:
            # connect TIMEOUT). This route asks from the inside instead, and reports the raw bytes of each
            # answer, which is the only way to tell "the frame was queued" (\r) from "the dongle refused it"
            # (\a) and to read the status flags of its CAN cell.
            try {
                $openErr = Open-CanLink
                if (-not $script:CanStream) {
                    Send-Json $stream @{ ok = $false; error = ('no SLCAN link: ' + $openErr) }
                    return
                }

                $probe = {
                    param([string]$cmd, [int]$ms)
                    $out = New-Object 'System.Collections.Generic.List[byte]'
                    try {
                        $b = [Text.Encoding]::ASCII.GetBytes($cmd + "`r")
                        $script:CanStream.Write($b, 0, $b.Length)
                        $script:CanStream.Flush()
                    } catch { return ,$out }
                    $deadline = (Get-Date).AddMilliseconds($ms)
                    $buf = New-Object byte[] 256
                    while ((Get-Date) -lt $deadline) {
                        while ($script:CanClient -and $script:CanClient.Available -gt 0) {
                            $n = $script:CanStream.Read($buf, 0, 256)
                            if ($n -le 0) { break }
                            for ($i = 0; $i -lt $n; $i++) { $out.Add($buf[$i]) }
                        }
                        if ($out.Count -gt 0) { break }
                        Start-Sleep -Milliseconds 10
                    }
                    return ,$out
                }

                function HexOf($bytes) {
                    if (-not $bytes -or $bytes.Count -eq 0) { return '' }
                    return ((@($bytes) | ForEach-Object { ([int]$_).ToString('X2') }) -join ' ')
                }
                function TxtOf($bytes) {
                    if (-not $bytes -or $bytes.Count -eq 0) { return '' }
                    return (-join (@($bytes) | ForEach-Object { if ([int]$_ -ge 32 -and [int]$_ -lt 127) { [char][int]$_ } else { '.' } }))
                }

                $v = & $probe 'V' 900                      # firmware/hardware version, the aliveness proof
                $f = & $probe 'F' 700                      # SLCAN status flags of the dongle's own cell
                $c = & $probe 'C' 400
                $r = & $probe (Get-SlcanRateCmd ([int]$script:CanKbps)) 400
                $o = & $probe 'O' 900                      # opening is where a cell that cannot leave init shows
                $f2 = & $probe 'F' 700
                $t  = & $probe ('t2A0' + '8' + '01' + ('00' * 7)) 900   # a real frame: \r/z = queued, \a = refused
                $f3 = & $probe 'F' 700

                $ackByte = $null; $ackMeaning = 'no answer'
                if ($t.Count -gt 0) {
                    $first = [int]$t[0]
                    if ($first -eq 0x0D) { $ackByte = 0x0D; $ackMeaning = 'queued (CR: the dongle took the frame)' }
                    elseif ($first -eq 0x7A) { $ackByte = 0x7A; $ackMeaning = 'queued (z: the dongle took the frame)' }
                    elseif ($first -eq 0x07) { $ackByte = 0x07; $ackMeaning = 'REFUSED (BEL: the cell rejected it - bus error, no ACK, or not initialised)' }
                    else { $ackByte = $first; $ackMeaning = ('unknown reply 0x' + $first.ToString('X2')) }
                }

                Send-Json $stream @{
                    ok = $true
                    kbps = [int]$script:CanKbps
                    slcan = (Get-SlcanRateCmd ([int]$script:CanKbps))
                    version = (TxtOf $v);  versionHex = (HexOf $v)
                    flags   = (HexOf $f);  flagsAfterOpen = (HexOf $f2); flagsAfterTx = (HexOf $f3)
                    close   = (HexOf $c);  rate = (HexOf $r);           open = (HexOf $o)
                    frameReply = (HexOf $t); frameReplyTxt = (TxtOf $t)
                    frameAccepted = ($ackByte -eq 0x0D -or $ackByte -eq 0x7A)
                    frameMeaning = $ackMeaning
                }
            } catch {
                Send-Json $stream @{ ok = $false
                                     where = ('icangui-web.ps1:' + $_.InvocationInfo.ScriptLineNumber)
                                     error = ('probe failed: ' + $_.Exception.Message) }
            }
            return
        }

        '/api/canrate' {
            # One rate for every server-side CAN route. The pages read it on load and write it when the
            # operator changes the bus selector, so /canlab, /candoctor and a pack upload cannot disagree -
            # the server used to open the dongle at a hard-coded 100 kbit/s whatever the page said.
            #   GET /api/canrate          -> { ok, kbps, slcan }
            #   GET /api/canrate?kbps=500 -> sets it, remembers it, drops the open channel so the next
            #                                open re-programs the dongle at the new rate
            if ($query -match 'kbps=(\d+)') {
                $k = [int]$matches[1]
                if ($k -lt 10) { $k = 10 }
                if ($k -gt 1000) { $k = 1000 }
                $script:CanKbps = $k
                try { Set-Content -LiteralPath $script:CanKbpsFile -Value "$k" -Encoding ascii } catch { }
                if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
                $script:CanClient = $null
                # The USB dongle is programmed when its port is OPENED, so a rate change has to release the
                # handle; the next send re-opens it at the new rate (Open-Dongle reads $script:CanKbps).
                # Without this, /api/canrate?kbps=500 changed the label and left the bus at 100 k on USB.
                if ($script:DongleSp) {
                    $wasBoard = ($script:Board -eq $script:DongleSp)
                    try { $script:DongleSp.Write("C`r"); Start-Sleep -Milliseconds 80; $script:DongleSp.Close() } catch { }
                    $script:DongleSp = $null
                    if ($wasBoard) { $script:Board = $null }
                }
            }
            Send-Json $stream @{ ok = $true; kbps = [int]$script:CanKbps
                                 slcan = (Get-SlcanRateCmd ([int]$script:CanKbps)) }
            return
        }

        # ---------------------------------------------------------------------------------------------
        # AGENT API -- for automated/remote work while the operator watches this GUI.
        # It reuses THIS server's own dongle handle ($script:DongleSp / $script:CanStream), so no second
        # client ever competes for COM4, and every frame the agent sends appears in /api/cantrace and in
        # the pages the operator is looking at. Drain-Can still honours the maintenance hold and the
        # busy window, so the agent cannot steal bytes from a session or an upload.
        #   GET /api/agent/can                       -> { ok, link, kbps, dongle, armed }
        #   GET /api/agent/can/send?id=2A0&data=0100000000000000
        #   GET /api/agent/can/recv?ms=400&max=200   -> { ok, count, frames:[ "2A1 [8] 0200010403000000" ] }
        #   GET /api/agent/can/rate?kbps=500         -> switch rate (releases + re-opens the dongle)
        # ---------------------------------------------------------------------------------------------
        '/api/agent/can' {
            $link = $(if ($script:CanStream) { 'wifi' } elseif ($script:DongleSp) { 'usb' } else { 'none' })
            Send-Json $stream @{ ok = $true
                                 link   = $link
                                 kbps   = [int]$script:CanKbps
                                 dongle = $(if ($script:DongleSp) { $Dongle } else { '' })
                                 armed  = [bool]$script:CanTxOn
                                 netIp  = $(if ($script:NetIp) { $script:NetIp } else { '' }) }
            return
        }

        '/api/agent/can/open' {
            # Explicitly bring the CAN link up and REPORT what happened, so a caller can wait as long as it
            # likes instead of blocking a page request.   GET /api/agent/can/open?kbps=500
            if ($query -match 'kbps=(\d+)') {
                $k = [int]$matches[1]
                if ($k -lt 10) { $k = 10 }; if ($k -gt 1000) { $k = 1000 }
                $script:CanKbps = $k
                try { Set-Content -LiteralPath $script:CanKbpsFile -Value "$k" -Encoding ascii } catch { }
            }
            $err = ''
            if ($script:NetIp) { $err = [string](Open-CanLink) }
            if (-not $script:CanStream -and -not $script:DongleSp) { Open-Dongle $Dongle }
            $link = $(if ($script:CanStream) { 'wifi' } elseif ($script:DongleSp) { 'usb' } else { 'none' })
            Send-Json $stream @{ ok = ($link -ne 'none'); link = $link; kbps = [int]$script:CanKbps
                                 slcan = (Get-SlcanRateCmd ([int]$script:CanKbps))
                                 error = $(if ($link -eq 'none') { $(if ($err) { $err } else { 'no transport (no dongle IP and no USB port)' }) } else { '' }) }
            return
        }

        '/api/agent/can/send' {
            if ($query -notmatch 'id=([0-9A-Fa-f]{1,3})') {
                Send-Json $stream @{ ok = $false; error = 'id= (hex 1..3 digits) missing' }; return
            }
            $aid = [Convert]::ToInt32($matches[1], 16)
            $adata = ''
            if ($query -match 'data=([0-9A-Fa-f]*)') { $adata = $matches[1].ToUpper() }
            if ($adata.Length -gt 16) { Send-Json $stream @{ ok = $false; error = 'more than 8 data bytes' }; return }
            if (($adata.Length % 2) -ne 0) { Send-Json $stream @{ ok = $false; error = 'data must be whole bytes' }; return }
            if ($adata.Length -lt 2) { Send-Json $stream @{ ok = $false; error = 'data= needs at least one byte' }; return }
            # NEVER block here: Drain-Can/Open-CanLink can wait for a dongle that is not answering, and this
            # server is single-threaded - a blocked send stops every other page too (measured 10:24).
            # Use /api/agent/can/open first if no link exists.
            if (-not $script:CanStream -and -not $script:DongleSp) {
                Send-Json $stream @{ ok = $false; error = 'no CAN link - call /api/agent/can/open first'; id = ('0x{0:X3}' -f $aid) }
                return
            }
            # Same transport choice as Lab-Ping(): the SLCAN 't' line goes to the TCP socket when there is one,
            # otherwise straight to the USB dongle handle. Send-CanFrame is WiFi-only on purpose (on the USB
            # port in bridge mode those bytes would be iCAN serial, not CAN).
            $line = ('t{0:X3}{1}{2}' -f ($aid -band 0x7FF), [int]($adata.Length / 2), $adata)
            $ok = $false
            try {
                if ($script:CanStream) {
                    $b = [Text.Encoding]::ASCII.GetBytes($line + "`r")
                    $script:CanStream.Write($b, 0, $b.Length); $script:CanStream.Flush(); $ok = $true
                } elseif ($script:DongleSp) {
                    $script:DongleSp.Write($line + "`r"); $ok = $true
                }
            } catch { $ok = $false }
            if ($ok) { Note-CanTx $line.Substring(1) 'agent' }
            Send-Json $stream @{ ok = $ok; slcan = $line; id = ('0x{0:X3}' -f $aid); data = $adata
                                 error = $(if ($ok) { '' } else { 'no CAN link (dongle closed and no WiFi SLCAN)' }) }
            return
        }

        '/api/agent/can/recv' {
            # Cursor read from the kernel ring: ?since=<seq> returns only what this caller has not seen.
            # It used to drain the socket, which meant the agent API silently stole frames from the lab
            # page and the doctor - the same bug in a third place.
            $ams = 400; if ($query -match 'ms=(\d+)')  { $ams = [Math]::Min(5000, [int]$matches[1]) }
            $amx = 200; if ($query -match 'max=(\d+)') { $amx = [Math]::Min(1000, [int]$matches[1]) }
            $since = -1
            if ($query -match 'since=(\d+)') { $since = [int]$matches[1] }
            if ($ams -gt 0) { Start-Sleep -Milliseconds $ams }
            $null = Can-Pump 400
            if ($since -lt 0) { $since = [Math]::Max(0, [int]$script:CanRingSeq - $amx) }
            $fr = @()
            foreach ($f in (Get-CanFramesSince $since $amx)) {
                $fr += [pscustomobject]@{ seq = $f.seq; id = $f.id; dlc = $f.dlc; data = $f.data
                                          hex = $f.hex; at = $f.at; dir = $f.dir; src = $f.src }
            }
            Send-Json $stream @{ ok = $true; count = $fr.Count; since = $since
                                 next = [int]$script:CanRingSeq; frames = $fr }
            return
        }

        '/api/agent/can/rate' {
            if ($query -notmatch 'kbps=(\d+)') { Send-Json $stream @{ ok = $false; error = 'kbps= missing' }; return }
            $k = [int]$matches[1]
            if ($k -lt 10) { $k = 10 }; if ($k -gt 1000) { $k = 1000 }
            $script:CanKbps = $k
            try { Set-Content -LiteralPath $script:CanKbpsFile -Value "$k" -Encoding ascii } catch { }
            # Change the rate ON THE LIVE LINK: SLCAN allows C (close channel) -> S<rate> -> O (open) without
            # dropping the socket. Closing the TCP stream and reconnecting does NOT work reliably on this
            # dongle - measured 2026-12-02 10:23: "the dongle did not answer on 192.168.1.52:8090" - and it
            # left the server with link="none".
            $rc      = Get-SlcanRateCmd $k
            $applied = ''
            if ($script:CanStream) {
                try {
                    foreach ($c in @('C', $rc, 'O')) {
                        $b = [Text.Encoding]::ASCII.GetBytes($c + "`r")
                        $script:CanStream.Write($b, 0, $b.Length); $script:CanStream.Flush()
                        Start-Sleep -Milliseconds 120
                    }
                    $applied = 'wifi-stream'
                } catch { $applied = 'wifi-write-failed' }
            } elseif ($script:DongleSp) {
                try {
                    foreach ($c in @('C', $rc, 'O')) { $script:DongleSp.Write($c + "`r"); Start-Sleep -Milliseconds 120 }
                    $applied = 'usb-port'
                } catch { $applied = 'usb-write-failed' }
            } else {
                $applied = 'no-link (programmed when the link next opens)'
            }
            Send-Json $stream @{ ok = $true; kbps = [int]$script:CanKbps; slcan = $rc; applied = $applied
                                 link = $(if ($script:CanStream) { 'wifi' } elseif ($script:DongleSp) { 'usb' } else { 'none' }) }
            return
        }

        '/api/canlab/ping' {
            Send-Json $stream (Lab-Ping 1800)
            return
        }

        '/api/canlab/alive' {
            # "who is on the bus?" - the CAN doctor's request, sent from the lab page itself.
            #   request 0x7E0 DLC 8: d2 bit0 = 1 ("NODE ALIVE"), d3 = floor to ask (0 = every node)
            #   answer  0x7E0 DLC 8 (V2.43; 0x7E1 on older firmware, still accepted here):
            #           'N', floor, version major, version minor, flags, uptime/5 s, TEC, REC
            # The broadcast is repeated: one frame can be lost to arbitration or to a node that is
            # mid-refresh, and a single missed answer would read as a dead landing. A node with
            # floor_base = 0 stays silent on purpose - that is the "unconfigured" state, not a fault.
            # V2.48: the body is inside try/catch. An exception here used to abort the response, which the
            # browser reports as "The underlying connection was closed unexpectedly" and the page as
            # "PING failed" - with no hint which line threw.
            try {
            $rounds = 3
            if ($query -match 'rounds=(\d+)') { $rounds = [math]::Max(1, [math]::Min(10, [int]$matches[1])) }
            $ms = 1600
            if ($query -match 'ms=(\d+)') { $ms = [math]::Max(200, [math]::Min(6000, [int]$matches[1])) }

            # V2.49: the window is read from the kernel ring by cursor. The old body threw away whatever
            # was already waiting (Drain-Can 200) and then drained the socket itself in the loop, so this
            # route and the lab page could not both see the same answers.
            $startSeq = [int]$script:CanRingSeq
            $null = Can-Pump 200
            $sent = 0
            for ($k = 0; $k -lt $rounds; $k++) {
                if (Send-CanFrame 0x7E0 '0000010000000000' 'doctor-find') { $sent++ }
                elseif ($script:DongleSp -and $script:BoardVia -ne 'dongle') {
                    try {
                        $script:DongleSp.Write("t7E080000010000000000`r"); $sent++
                        Note-CanTx '7E080000010000000000' 'doctor-find'
                    } catch { }
                }
                Start-Sleep -Milliseconds 220
            }
            if ($sent -eq 0) {
                $why = $(if ($script:NetIp) { 'the dongle did not answer on ' + $script:NetIp + ':8090' } else { 'no dongle address saved' })
                Send-Json $stream @{ ok = $false; nodes = @(); sent = 0
                                     error = ('no SLCAN channel: ' + $why + ', and no USB adapter is open - the lab needs one of the two') }
                return
            }
            $deadline = (Get-Date).AddMilliseconds($ms)
            while ((Get-Date) -lt $deadline) { $null = Can-Pump 200; Start-Sleep -Milliseconds 60 }

            $nodes = @()
            foreach ($r in (Get-CanFramesSince $startSeq 400)) {
                if ($r.id -ne '7E0' -and $r.id -ne '7E1') { continue }   # answer on 0x7E0 (V2.43), 7E1 older
                $d = $r.data
                if ($d.Length -lt 16) { continue }
                if ([Convert]::ToInt32($d.Substring(0, 2), 16) -ne 0x4E) { continue }
                $nodes += ,([pscustomobject]@{
                    floor = [Convert]::ToInt32($d.Substring(2, 2), 16)
                    ver   = ('' + [Convert]::ToInt32($d.Substring(4, 2), 16) + '.' + [Convert]::ToInt32($d.Substring(6, 2), 16))
                    flags = [Convert]::ToInt32($d.Substring(8, 2), 16)
                    up    = ([Convert]::ToInt32($d.Substring(10, 2), 16) * 5)
                    tec   = [Convert]::ToInt32($d.Substring(12, 2), 16)
                    rec   = [Convert]::ToInt32($d.Substring(14, 2), 16)
                    raw   = $d
                    when  = $r.at
                })
            }
            # V4.6d (2026-12-22): IDENTIFY BY UID.  The doctor answer ('N', floor, ver, flags, ...) carries NO
            # UID, so every freshly programmed node (floor 0) looks alike and same-floor answers collide on
            # 0x7E0.  The discovery round uses the SAME 0x7E0 in UID-derived time slots and answers with the
            # whole 96-bit UID (0x81 uid[0..5], 0x82 uid[6..9]+floor+flags, 0x83 uid[6..11]) - the node tool
            # that already does that scan is run here and its rows are returned as `ident` (keyed by uid).
            $ident = @()
            $identify = Join-Path $script:NodeDir 'tools\lcd-can-identify.js'
            if (Test-Path -LiteralPath $identify) {
                $iargs = @($identify, '--kbps', "$([int]$script:CanKbps)", '--quiet', '2', '--max-rounds', '12')
                if ($script:NetIp -and ($script:BoardVia -eq 'net' -or -not $script:DongleSp)) { $iargs += @('--host', $script:NetIp) }
                try {
                    if ($script:CanStream) { try { $script:CanStream.Close() } catch { }; $script:CanStream = $null }
                    $iout = (& node @iargs 2>$null | Out-String)
                    foreach ($ln in ($iout -split "`r?`n")) {
                        if ($ln -match '^\s*NODE\s+([0-9A-Fa-f]{24})\s+floor\s+(-?\d+)\s+flags\s+(\S+)') {
                            $ident += ,([pscustomobject]@{ uid = $Matches[1].ToUpper(); floor = [int]$Matches[2]; flags = $Matches[3] })
                        }
                    }
                } catch { }
            }
            Send-Json $stream @{ ok = $true; sent = $sent; rounds = $rounds; ms = $ms
                                 alive = [int]$script:LabAlive; nodes = @($nodes); ident = @($ident)
                                 kbps = [int]$script:CanKbps; slcan = (Get-SlcanRateCmd ([int]$script:CanKbps))
                                 link = $(if ($script:CanStream) { 'wifi' } elseif ($script:DongleSp) { 'usb' } else { 'none' }) }
            } catch {
                # Bench fix: this used to answer 'FIND failed: <message>' with a hard-coded sent=0 and
                # nodes=@(), so a body that threw AFTER transmitting read as "nothing was sent" and there
                # was no way to tell which line threw. Name the line and report the real count.
                $sentOut = $null
                if (Test-Path variable:sent) { $sentOut = [int]$sent }
                Send-Json $stream @{ ok = $false; nodes = @(); sent = $sentOut
                                     where = ('icangui-web.ps1:' + $_.InvocationInfo.ScriptLineNumber)
                                     line  = ([string]$_.InvocationInfo.Line).Trim()
                                     error = ('FIND failed: ' + $_.Exception.Message) }
            }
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

        '/candoctor' {
            # V2.42: the CAN doctor as its own page - the shaft view (nodes alive, call buttons, lamp echoes).
            $cp = Join-Path $script:NodeDir 'Lcd_node_gui\can-doctor.html'
            if (-not (Test-Path -LiteralPath $cp)) { Send-Text $stream '404 Not Found' 'text/plain' 'no can-doctor page'; return }
            Send-Text $stream '200 OK' 'text/html; charset=utf-8' ([IO.File]::ReadAllText($cp))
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
            # 0 (the default) means "no separate panel port": everything is on -HttpPort, so that is the
            # port a page should talk to. Pages use relative URLs anyway; this is only for the display.
            $st.panelPort = $(if ($PanelPort -gt 0) { $PanelPort } else { $HttpPort })
            $st.httpPort  = $HttpPort
            $st.floors = (Get-FloorCount)
            $st.crep = @(Get-CrepRows)
            # V4.7: when that CREP table was read from the board (the panel shows it: the labels are
            # "what is on the node", not a stale snapshot)
            $st.crepWhen = $script:CrepWhen
            $st.crepSrc  = $script:CrepSrc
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

        '/api/key' {
            # V4.7 (sniffed 16:31 on the tool's TX line, work\v47\ican-menu-recordings\
            # sniff-20261228-163123.txt; button identity measured on the board 08:51): the key is
            # INSIDE the B command.  The vendor tool polls 'B' + 3 hex digits ~20/s - 'B000' = no
            # key - and a button press holds its bit for ~150 ms (3 polls).
            #   B001 = Up    B002 = Down    B004 = Enter/OK    B008 = Esc/Back    B010 = Menu
            # B004 is the one that ENTERS the highlighted item (Menu -> Site configuration ->
            # Levels ...); B010 only toggles the status screen and the menu, so mapping B010 to
            # 'ok' made Enter jump back to the status/menu page (seen as "Enter does not work",
            # 08:50).  Send-Frame wraps the payload in STX (0x02) / ETX (0x03), so 'B004' goes out
            # as 02 42 30 30 34 03 - byte for byte what the tool sends.
            $keyMap = @{
                'up'   = 'B001'
                'down' = 'B002'
                'ok'   = 'B004'
                'back' = 'B008'
                'menu' = 'B010'
            }
            $k = ''
            if ($query -match 'k=([a-z]+)') { $k = $matches[1] }
            if ($k -and $keyMap.ContainsKey($k) -and $script:Board) {
                Send-Frame $keyMap[$k]
                [void](Read-Frame 300)      # the board answers the same frame with its changed rows
                Send-Json $stream @{ ok = $true; key = $k; sent = $keyMap[$k] }
            } else {
                Send-Json $stream @{ ok = $false; key = $k
                    error = $(if (-not $script:Board) { 'no board link' }
                              else { 'unknown key: the iCAN menu has up / down / menu / back / ok' }) }
            }
            return
        }

        '/api/serial' {
            # V4.7: the raw serial block on the board (0x3E0..0x3E7, 8 ASCII bytes).  The board has no
            # serial of its own - no UID register is read, no id opcode exists - so the GUI stores one
            # there (EEPROM-persisted, verified across a power cycle); see the notes at the helpers.
            #   GET /api/serial            -> read it back (hex + text)
            #   GET /api/serial?v=C09948   -> write it (max 8 characters), then read back
            if (-not $script:Board) { Send-Json $stream @{ ok = $false; error = 'no board link' }; return }
            $v = ''
            if ($query -match 'v=([^&]*)') { $v = [uri]::UnescapeDataString($matches[1]) }
            if ($v -and $v.Length -gt $script:IdentSerialLen) {
                Send-Json $stream @{ ok = $false; error = ('the serial is max ' + $script:IdentSerialLen + ' characters (0x3E0..0x3E7)') }
                return
            }
            if ($v) { [void](Set-BoardSerialText $v) }
            $b = Read-Block $script:IdentSerialAddr 3
            if (-not $b) { Send-Json $stream @{ ok = $false; error = 'no answer reading 0x3E0' }; return }
            $hex = ''
            $txt = ''
            for ($i = 0; $i -lt $script:IdentSerialLen; $i++) {
                $hex += $b[$i].ToString('X2')
                if ($b[$i] -ge 32 -and $b[$i] -lt 127) { $txt += [char]$b[$i] }
            }
            Send-Json $stream @{ ok = $true; addr = ('0x' + $script:IdentSerialAddr.ToString('X3')); hex = $hex; serial = $txt.Trim(); wrote = [bool]$v }
            return
        }

        '/api/ident' {
            # V4.7: identification of the board connected right now (the /ident page).
            #   GET /api/ident                 -> the board's serial (read from 0x3E0) + its SQLite record
            #   GET /api/ident?serial=C09948   -> just that record (the "known boards" list)
            # needs_form = the board has no valid serial (A99999) or no record yet -> the page forces
            # the first-time form (serial + project data) before anything else may use the board.
            $serial = ''
            $fromQuery = $false
            if ($query -match 'serial=([A-Za-z0-9]+)') { $serial = $matches[1].ToUpper(); $fromQuery = $true }
            $link = [bool]$script:Board
            if (-not $fromQuery) {
                if ($link) { $serial = Get-BoardSerialText; if ($null -eq $serial) { $serial = '' } }
            }
            $valid = Test-IdentSerial $serial
            if ($valid) { $script:LastIdentSerial = $serial }
            $rec = $null
            if ($serial -and ($valid -or $fromQuery)) { $rec = Invoke-IdentDb 'get' $serial '' }
            if ($rec -is [string]) { $rec = $null }
            # V4.7: the LCD nodes registered under this serial (their STM32 96-bit UIDs)
            $nodes = @()
            if ($serial -and $rec) {
                $nres = Invoke-IdentDb 'nodes' $serial ''
                if ($nres -and $nres.ok -and $nres.nodes) { $nodes = @($nres.nodes) }
            }
            Send-Json $stream @{
                ok         = $true
                link       = $link
                from_query = $fromQuery
                serial     = $serial
                valid      = $valid
                known      = ($null -ne $rec)
                needs_form = ((-not $valid) -or ($null -eq $rec))
                record     = $rec
                nodes      = $nodes
                db         = $script:IdentDbPath
                python     = (Find-Python)
            }
            return
        }

        '/api/ident/node' {
            # V4.7: register one LCD node (its 96-bit UID, 24 hex) under a project serial.
            #   POST JSON { serial, uid, name, floor }  -> saves (upsert) and answers the node list
            #   GET  /api/ident/nodes?serial=C09948     -> just the list (see below)
            # The UID is what the CAN discovery returns (/api/canlab/detect -> ident[]), i.e. the
            # STM32 unique id the node announces on 0x7E0.
            $data = $null
            try { $data = $script:LastBody | ConvertFrom-Json } catch { }
            if (-not $data) { Send-Json $stream @{ ok = $false; error = 'bad JSON body' }; return }
            $serial = ([string]$data.serial).Trim().ToUpper()
            $uid = (([string]$data.uid).Trim().ToUpper()) -replace '[:\-\s]', ''
            if (-not (Test-IdentSerial $serial)) {
                Send-Json $stream @{ ok = $false; error = 'the serial must be one letter and five digits, e.g. C09948' }
                return
            }
            if ($uid -notmatch '^[0-9A-F]{20}([0-9A-F]{4})?$') {
                Send-Json $stream @{ ok = $false; error = 'an LCD node UID is 24 hex characters (96-bit STM32 unique id); 20 hex is accepted for old firmware (the bus carries 10 of the 12 bytes)' }
                return
            }
            $payload = @{ serial = $serial; uid = $uid; name = [string]$data.name; floor = [string]$data.floor } | ConvertTo-Json -Compress
            $res = Invoke-IdentDb 'node_save' '' $payload
            if (-not $res -or -not $res.ok) { Send-Json $stream @{ ok = $false; error = 'the node could not be saved' }; return }
            $nres = Invoke-IdentDb 'nodes' $serial ''
            $nodes = @(); if ($nres -and $nres.ok -and $nres.nodes) { $nodes = @($nres.nodes) }
            Send-Json $stream @{ ok = $true; serial = $serial; uid = $uid; nodes = $nodes }
            return
        }

        '/api/ident/node/delete' {
            # POST JSON { serial, uid } -> removes one node from the project
            $data = $null
            try { $data = $script:LastBody | ConvertFrom-Json } catch { }
            if (-not $data) { Send-Json $stream @{ ok = $false; error = 'bad JSON body' }; return }
            $serial = ([string]$data.serial).Trim().ToUpper()
            $uid = (([string]$data.uid).Trim().ToUpper()) -replace '[:\-\s]', ''
            $payload = @{ serial = $serial; uid = $uid } | ConvertTo-Json -Compress
            $res = Invoke-IdentDb 'node_delete' '' $payload
            if (-not $res -or -not $res.ok) { Send-Json $stream @{ ok = $false; error = 'the node could not be deleted' }; return }
            $nres = Invoke-IdentDb 'nodes' $serial ''
            $nodes = @(); if ($nres -and $nres.ok -and $nres.nodes) { $nodes = @($nres.nodes) }
            Send-Json $stream @{ ok = $true; serial = $serial; uid = $uid; deleted = $res.deleted; nodes = $nodes }
            return
        }

        '/api/ident/nodes' {
            # GET /api/ident/nodes?serial=C09948 -> the LCD nodes registered under that serial
            # GET /api/ident/nodes?scan=1        -> scan the CAN now (throttled 15 s), register what
            #                                      answered under the connected board's serial (a new
            #                                      UID is added, a missing one is marked available=0)
            $serial = ''
            if ($query -match 'serial=([A-Za-z0-9]+)') { $serial = $matches[1].ToUpper() }
            $scanWhy = ''
            if ($query -match 'scan=1') {
                if ($query -match 'force=1') { $scan = Update-ProjectNodes -Force } else { $scan = Update-ProjectNodes }
                if ($scan -and $scan.ok) {
                    Send-Json $stream @{ ok = $true; serial = $scan.serial; scanned = $true; seen = $scan.seen
                                         nodes = @($scan.nodes) }
                    return
                }
                if ($scan -and $scan.why) { $scanWhy = [string]$scan.why }
            }
            $nodes = @()
            if ($serial) {
                $nres = Invoke-IdentDb 'nodes' $serial ''
                if ($nres -and $nres.ok -and $nres.nodes) { $nodes = @($nres.nodes) }
            }
            Send-Json $stream @{ ok = $true; serial = $serial; scanned = $false; why = $scanWhy; nodes = $nodes }
            return
        }

        '/api/ident/offline' {
            # V4.7: the GUI is closing - stop-gui.ps1 calls this before it kills the server, so the
            # node list is left with every node "not available" (the rows stay: append only).
            $serial = ''
            if ($script:Board) { $serial = Get-BoardSerialText; if ($null -eq $serial) { $serial = '' } }
            if (-not (Test-IdentSerial $serial)) { $serial = $script:LastIdentSerial }
            $res = Invoke-IdentDb 'nodes_offline' $serial ''
            Send-Json $stream @{ ok = $true; serial = $serial; offline = $(if ($res) { $res.offline } else { 0 }) }
            return
        }

        '/api/infovisu' {
            # V4.7: the iCAN "Info & Visu." data (calls and sends counters, starts counter, running
            # hours, programme version, active faults, default history D0..D9) read from the board's
            # own registers.  ?record=1 also appends the snapshot to the history log (board_info).
            $snap = Get-InfoVisuSnapshot
            if (-not $snap) {
                Send-Json $stream @{ ok = $false; error = ('no answer from the board (' + $script:BoardErr + ')') }
                return
            }
            $saved = $false
            $savedId = 0
            if ($query -match 'record=1') {
                $ser = $script:LastIdentSerial
                if (-not $ser) { $ser = Get-BoardSerialText; if ($null -eq $ser) { $ser = '' } }
                if (Test-IdentSerial $ser) { $script:LastIdentSerial = $ser }
                $res = Save-InfoVisuSnapshot $snap $ser
                if ($res -and $res.ok) { $saved = $true; $savedId = [int]$res.id }
            }
            Send-Json $stream @{ ok = $true; saved = $saved; id = $savedId; snapshot = $snap }
            return
        }

        '/api/infovisu/history' {
            # GET /api/infovisu/history?serial=C09948 -> the Info & Visu history log of that board,
            # newest first (append-only: one row per connect, see /api/connect).
            $serial = ''
            if ($query -match 'serial=([A-Za-z0-9]+)') { $serial = $matches[1].ToUpper() }
            if (-not $serial) { $serial = $script:LastIdentSerial }
            if (-not (Test-IdentSerial $serial)) {
                Send-Json $stream @{ ok = $false; error = 'no board serial yet - open the board once (connect) or give serial=' }
                return
            }
            $res = Invoke-IdentDb 'info_list' $serial ''
            if (-not $res -or -not $res.ok) { Send-Json $stream @{ ok = $false; error = 'the history could not be read' }; return }
            Send-Json $stream @{ ok = $true; serial = $serial; total = $res.total; rows = @($res.rows) }
            return
        }

        '/api/infovisu/delete' {
            # POST JSON { serial, id } - the only way a history row goes; the automatic flow is
            # append-only (a connect never deletes or rewrites a row)
            $data = $null
            try { $data = $script:LastBody | ConvertFrom-Json } catch { }
            if (-not $data) { Send-Json $stream @{ ok = $false; error = 'bad JSON body' }; return }
            $serial = ([string]$data.serial).Trim().ToUpper()
            $rid = [string]$data.id
            if (-not (Test-IdentSerial $serial) -or -not ($rid -match '^\d+$')) {
                Send-Json $stream @{ ok = $false; error = 'serial and id are required' }
                return
            }
            $payload = @{ serial = $serial; id = [int]$rid } | ConvertTo-Json -Compress
            $res = Invoke-IdentDb 'info_delete' '' $payload
            Send-Json $stream @{ ok = [bool]($res -and $res.ok); deleted = $(if ($res) { $res.deleted } else { 0 }) }
            return
        }

        '/api/ident/save' {
            # V4.7: POST JSON body from the /ident page:
            #   { serial, project, address, gps, contact, phone1, phone2, phone3, email,
            #     inverter_serial, door_serial, head_serial, write_board }
            # The serial must be one letter + five digits (C09948).  With write_board the serial is
            # written to the board (0x3E0) first - first-time use - then the record goes to SQLite
            # (tools\ican-ident-db.py).
            $data = $null
            try { $data = $script:LastBody | ConvertFrom-Json } catch { }
            if (-not $data) { Send-Json $stream @{ ok = $false; error = 'bad JSON body' }; return }
            $serial = ([string]$data.serial).Trim().ToUpper()
            if (-not (Test-IdentSerial $serial)) {
                Send-Json $stream @{ ok = $false; error = 'the serial must be one letter and five digits, e.g. C09948' }
                return
            }
            $written = $false
            if ($data.write_board) {
                if (-not $script:Board) { Send-Json $stream @{ ok = $false; error = 'no board link - the serial cannot be written' }; return }
                $written = Set-BoardSerialText $serial
                if (-not $written) { Send-Json $stream @{ ok = $false; error = 'the board did not accept the serial (0x3E0 write, read back differs)' }; return }
            }
            $payload = @{
                serial          = $serial
                project         = [string]$data.project
                address         = [string]$data.address
                gps             = [string]$data.gps
                contact         = [string]$data.contact
                phone1          = [string]$data.phone1
                phone2          = [string]$data.phone2
                phone3          = [string]$data.phone3
                email           = [string]$data.email
                inverter_serial = [string]$data.inverter_serial
                door_serial     = [string]$data.door_serial
                head_serial     = [string]$data.head_serial
            } | ConvertTo-Json -Compress
            $res = Invoke-IdentDb 'save' '' $payload
            if (-not $res -or -not $res.ok) {
                Send-Json $stream @{ ok = $false; error = 'the SQLite record could not be saved (is python + tools\ican-ident-db.py available?)' }
                return
            }
            Send-Json $stream @{ ok = $true; written = $written; record = $res.record }
            return
        }

        '/api/ident/list' {
            # every known board (the list on the /ident page); the helper answers {ok, boards:[...]}
            $res = Invoke-IdentDb 'list' '' ''
            if (-not $res -or -not $res.ok) { Send-Json $stream @{ ok = $false; error = 'the SQLite list failed (is python available?)' }; return }
            $boards = @()
            if ($res.boards) { $boards = @($res.boards) }
            Send-Json $stream @{ ok = $true; boards = $boards; db = $script:IdentDbPath }
            return
        }

        '/api/ident/delete' {
            if ($query -match 'serial=([A-Za-z0-9]+)') {
                $serial = $matches[1].ToUpper()
                $res = Invoke-IdentDb 'delete' $serial ''
                Send-Json $stream @{ ok = $true; serial = $serial; deleted = $(if ($res) { $res.deleted } else { 0 }) }
            } else {
                Send-Json $stream @{ ok = $false; error = 'serial= is required' }
            }
            return
        }

        '/api/screen' {
            # V4.7: the live LCD mirror - the screen the controller PUSHES on the UART of the link this
            # server already owns (USB dongle bridge, or the dongle's WiFi TCP 8089).  The decoder is
            # fed by Send-Frame/Read-Frame, so this route needs no connection of its own and works on
            # whatever transport the board link uses.
            # The LCD tab may be the first thing opened, so bring the link up here too (like
            # /api/live does).  Throttled: a failed probe must not cost every 300 ms poll.
            if (-not $script:Board -and ((Get-Date) - $script:LcdLinkTry).TotalSeconds -gt 5) {
                $script:LcdLinkTry = Get-Date
                $okLink = Get-BoardLink
                if (-not $okLink -and $script:NetIp -and $script:BoardVia -ne 'net') {
                    # no USB dongle (or it did not answer): the dongle's WiFi UART bridge is the same link
                    $script:BoardVia = 'net'
                    $okLink = Get-BoardLink
                }
            }
            Update-LcdFromBoard
            # THE SCREEN IS REQUEST-DRIVEN (measured 2026-12-28 15:13, over WiFi, fresh socket):
            #   send 'B' -> the controller answers with the rows that CHANGED since the last poll
            #   (e.g. "0  13:54  28/12/2026  F1" = row 0), or 'F1' when nothing changed.
            # The vendor tool polls it ~18/s; with nobody polling the line is silent, which is why the
            # page looked dead.  Poll twice per call here; the page calls this route every 300 ms.
            # V4.7: the poll must carry the 3-hex key argument - 'B000' = no key (see section 12 of
            # ICAN_MENU_PROTOCOL and /api/key).  A BARE 'B' made the board take the bytes that follow
            # the frame as a key: every poll acted like a press and the screen flipped Levels <-> Top
            # level on its own (measured 08:43).  The vendor tool always sends 'B000'.
            if ($script:Board) {
                for ($lcdPoll = 0; $lcdPoll -lt 2; $lcdPoll++) {
                    Send-Frame 'B000'
                    $script:LcdPolls++
                    Start-Sleep -Milliseconds 45
                    Update-LcdFromBoard
                }
            }
            $age = -1
            if ($script:LcdLast -gt [datetime]::MinValue) { $age = [int]((Get-Date) - $script:LcdLast).TotalMilliseconds }
            Send-Json $stream @{
                ok     = [bool]$script:Board
                via    = $(if ($script:NetStream) { 'wifi' } elseif ($script:BoardVia -eq 'dongle') { 'usb-bridge' } else { 'serial' })
                port   = $(if ($script:NetStream) { $script:NetIp + ':' + $script:NetPort } else { $script:BoardName })
                error  = $script:BoardErr
                rows   = @($script:LcdRows)
                row7   = $script:LcdRow7
                tail   = $script:LcdTail
                age    = $age
                frames = $script:LcdFrames
                f1     = $script:LcdF1
                other  = $script:LcdOther
                polls  = $script:LcdPolls
                rx     = $script:LcdRxBytes
                otherLast = $script:LcdOtherLast
                others = @($script:LcdOtherRing)
            }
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
    <div id="crepWhen" class="dim" style="font-size:11px;margin:-2px 0 4px 0">not read from the board yet</div>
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
    // V4.7: the CREP labels are read from the board on every connect - say when (and after a write)
    const cw=$('crepWhen');
    if(cw){
      cw.textContent = d.crepWhen
        ? ('on the node: read ' + d.crepWhen + (d.crepSrc==='written' ? ' (after the last label write)' : '') +
           ' - CREP_0..31 at 0x00100+4n')
        : 'CREP table not read from the board yet - connect the iCAN first';
      cw.title = d.crepWhen ? ('read from the board at ' + d.crepWhen + ' (' + (d.crepSrc||'') + ')') : '';
    }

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

# ---- V4.7: the dedicated Menu LCD page, http://127.0.0.1:8088/menue ---------------------------------
# Self-contained on purpose: its own CSS/JS, no dependency on the main page's script, polls /api/screen
# only.  It has no connection of its own - the server's board link (USB dongle bridge OR the dongle's
# WiFi TCP 8089) feeds the decoder - so it works on either transport and never competes for the dongle.
$script:MenuHtml = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>iCAN menu LCD</title>
<style>
 html,body{margin:0;height:100%;background:#0b0f12;color:#c8d3dc;font:14px Consolas,ui-monospace,monospace}
 #wrap{display:flex;flex-direction:column;align-items:center;justify-content:center;min-height:100%;gap:14px;padding:16px;box-sizing:border-box}
 #bar{display:flex;gap:16px;align-items:center;color:#8aa;font-size:12px}
 #bar b{color:#cfe}
 .off{color:#e06c6c}
 #lcd{background:#07130c;border:2px solid #1d3326;border-radius:10px;padding:18px 22px;box-shadow:0 0 28px #0006 inset}
 #screen{font:22px/1.35 Consolas,ui-monospace,monospace;color:#7cf0a6;margin:0;white-space:pre}
 .rn{color:#3f7f5c}
 .hl{background:#7cf0a6;color:#04180d;border-radius:2px}
 #r7{color:#4c9c6c;font-size:11px;letter-spacing:1px}
 #btns{display:flex;gap:8px;flex-wrap:wrap;justify-content:center}
 #btns button{background:#16222c;color:#cfe;border:1px solid #2b3a48;border-radius:6px;padding:6px 14px;font:14px Consolas,ui-monospace,monospace;cursor:pointer}
 #btns button:hover{border-color:#4a6a86}
 #btns button:active{background:#233543}
 #keys{color:#8aa;font-size:12px}
 kbd{background:#1b2630;border:1px solid #2b3a48;border-radius:4px;padding:1px 5px;color:#cfe}
 #hint{color:#778;font-size:12px;max-width:760px;text-align:center}
 a{color:#6ab}
</style></head><body><div id="wrap">
 <div id="bar"><b>iCAN menu LCD</b><span id="link">connecting…</span><span id="cnt"></span><span id="age"></span></div>
 <div id="lcd"><pre id="screen"></pre></div>
 <div id="r7"></div>
 <div id="keys">last key: <span id="k">-</span></div>
 <div id="btns">
  <button onclick="sendKey('up','&uarr;')" title="up (B001)">&uarr;</button>
  <button onclick="sendKey('down','&darr;')" title="down (B002)">&darr;</button>
  <button onclick="sendKey('menu','Menu')" title="menu (B004)">Menu</button>
  <button onclick="sendKey('ok','Enter')" title="enter (B010)">Enter</button>
  <button onclick="sendKey('back','Esc')" title="back (B008)">Esc</button>
 </div>
 <div id="hint">The controller's own screen on the iCAN UART (9600 8N1, STX/ETX frames).
   Windows keys: <kbd>&uarr;</kbd><kbd>&darr;</kbd> move, <kbd>Enter</kbd> confirm, <kbd>Esc</kbd> back,
   <kbd>Tab</kbd> (or <kbd>Home</kbd>) menu &mdash; each key is sent to the board as the vendor tool's own
   <code>B</code> frame (B001 up, B002 down, B004 enter, B008 back, B010 menu); the buttons do the same.
   The highlighted item is drawn with the row-7 attribute bits.
   <a href="/">main page</a></div>
</div>
<script>
const $ = id => document.getElementById(id);
let busy = false;
function esc(s){ return String(s).replace(/[&<>]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;'}[c])); }
// row7 (38 hex = 152 bits) is the attribute field.  bit = row*21 + (col-1), 7 rows, cols 1..21
// (col 0 is the row number).  The set bits are EXACTLY the highlighted text of the selected line -
// decoded on the live board 2026-12-28: 'Site configuration' 18 bits, 'Commands' 8,
// 'Info & Visu.' 12, 'Board configuration' 19, the status page 'D61' 3.
function attrRuns(row7){
  const runs = []; for(let r=0;r<7;r++) runs.push([]);
  if(!row7 || row7.length < 38) return runs;
  const b = []; for(let i=0;i<19;i++) b.push(parseInt(row7.substr(i*2,2),16) || 0);
  for(let r=0;r<7;r++){
    let s = -1;
    for(let c=1;c<=21;c++){
      const bit = r*21 + (c-1);
      const on = (b[bit>>3] >> (bit&7)) & 1;
      if(on && s < 0) s = c;
      if(!on && s >= 0){ runs[r].push([s, c-1]); s = -1; }
    }
    if(s >= 0) runs[r].push([s, 21]);
  }
  return runs;
}
function rowHtml(r, runs){
  let h = '<span class="rn">' + esc(r.slice(0,1)) + '</span>';
  let i = 1;
  while(i < r.length){
    const hl = runs.some(a => i >= a[0] && i <= a[1]);
    let j = i;
    while(j < r.length && (runs.some(a => j >= a[0] && j <= a[1]) === hl)) j++;
    const seg = esc(r.slice(i,j));
    h += hl ? ('<span class="hl">' + seg + '</span>') : seg;
    i = j;
  }
  return h;
}
function render(d){
  const runs = attrRuns(d.row7);
  let h = '';
  for(let i=0;i<7;i++){
    const r = (d.rows && d.rows[i]) || '';
    if(!r){ h += '\n'; continue; }
    h += rowHtml(r, runs[i]) + '\n';
  }
  $('screen').innerHTML = h.replace(/\n$/, '');
  $('r7').textContent = d.row7 ? ('row7 ' + d.row7) : '';
  const lk = $('link');
  lk.className = d.ok ? '' : 'off';
  lk.textContent = d.ok ? ((d.via === 'wifi' ? 'Wi-Fi' : 'USB') + ' · ' + (d.port || ''))
                        : ('no board link' + (d.error ? (' · ' + d.error) : ''));
  $('cnt').textContent = 'screen ' + d.frames + ' · F1 ' + d.f1 + ' · other ' + d.other + (d.tail ? (' · tail ' + d.tail) : '');
  $('age').textContent = d.age >= 0 ? ('last screen ' + d.age + ' ms ago') : 'no screen frame yet';
}
async function tick(){
  if(busy) return; busy = true;
  try { const r = await fetch('/api/screen', {cache:'no-store'}); render(await r.json()); }
  catch(e){ $('link').className = 'off'; $('link').textContent = 'server unreachable'; }
  finally { busy = false; }
  setTimeout(tick, 300);
}
async function sendKey(k, label){
  $('k').textContent = label + ' ...';
  try {
    const r = await fetch('/api/key?k=' + k, {cache:'no-store'});
    const d = await r.json();
    $('k').textContent = label + (d.ok ? '  (sent ' + d.sent + ')' : '  (' + (d.error || 'not sent') + ')');
  } catch(e) { $('k').textContent = label + '  (server unreachable)'; }
}
const KEYMAP = { ArrowUp:'up', ArrowDown:'down', Enter:'ok', Escape:'back', Home:'menu', Tab:'menu' };
document.addEventListener('keydown', ev => {
  const k = KEYMAP[ev.key]; if(!k) return;
  ev.preventDefault();
  sendKey(k, ev.key);
});
tick();
</script></body></html>
'@

# ---- V4.7: the Identification page, http://127.0.0.1:8088/ident -------------------------------------
# Separate page + separate API (/api/ident, /api/ident/save, /api/ident/list, /api/ident/delete).
# The board's serial lives in its spare parameter block (0x3E0) and is written here the first time;
# the project / contact data is kept in SQLite (tools\ican-ident-db.py -> tools\data\ican-ident.db)
# keyed by that serial.  A board whose serial is missing/invalid or unknown to the database shows
# the first-time form and blocks the save until the serial + the form are filled.
$script:IdentHtml = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>iCAN identification</title>
<style>
 body{margin:0;background:#0b0f12;color:#c8d3dc;font:14px "Segoe UI",system-ui,sans-serif}
 header{display:flex;gap:12px;align-items:center;padding:10px 16px;background:#171c21;border-bottom:1px solid #2c343d;flex-wrap:wrap}
 h1{font-size:16px;margin:0 8px 0 0}
 .badge{font:12px Consolas,monospace;padding:2px 9px;border:1px solid #2b3a48;border-radius:10px;color:#8fa3b8}
 .badge.ok{color:#7cf0a6;border-color:#1d3326}
 .badge.bad{color:#ff9c9c;border-color:#5a2a2a}
 main{padding:16px;max-width:1000px}
 .warn{background:#2a1c1c;border:1px solid #6a3030;border-radius:8px;padding:10px 14px;margin-bottom:14px}
 .good{background:#14261b;border:1px solid #2c6a48;border-radius:8px;padding:10px 14px;margin-bottom:14px}
 .dim{color:#7d8b9a;font-size:12px}
 .avail{color:#7cf0a6}
 .notavail{color:#ff9c9c}
 form{display:grid;grid-template-columns:210px 1fr;gap:8px 12px;align-items:center;margin-top:6px}
 label{color:#8fa3b8;font-size:13px}
 input[type=text],input[type=email]{background:#11151a;border:1px solid #2b3a48;color:#dfe7ee;border-radius:6px;padding:6px 8px;font:13px Consolas,monospace}
 input:focus{outline:1px solid #2e6ea6}
 .row{display:flex;gap:8px;align-items:center;margin-top:14px;flex-wrap:wrap}
 button{background:#16222c;color:#cfe;border:1px solid #2b3a48;border-radius:6px;padding:7px 16px;cursor:pointer;font:14px Consolas,monospace}
 button.pri{background:#1f4d33;border-color:#2c6a48}
 button:hover{border-color:#4a6a86}
 table{border-collapse:collapse;margin-top:10px;font-size:13px;width:100%}
 th,td{border-bottom:1px solid #1f2a33;padding:5px 8px;text-align:left;vertical-align:top}
 th{color:#8fa3b8;font-weight:600}
 a{color:#6ab}
 code{color:#9fc7ff}
</style></head><body>
<header>
  <h1>iCAN identification</h1>
  <span class="badge" id="link">-</span>
  <span class="badge" id="bser">board serial: -</span>
  <span class="badge" id="bstate">-</span>
  <span style="margin-left:auto"><a href="/">main page</a> &middot;
  <a href="/infovisu" target="_blank" onclick="window.open('/infovisu'+(cur.serial?('?serial='+encodeURIComponent(cur.serial)):''),'infovisu','width=1280,height=720,resizable=yes,scrollbars=yes');return false;" title="Info &amp; Visu. history log (one row per connect)">Info &amp; Visu log &#8599;</a> &middot;
  <a href="/menu" target="_blank">LCD</a></span>
</header>
<main>
  <div id="msg"></div>
  <form id="f" onsubmit="return doSave(event)">
    <label for="serial">Serial number *</label>
    <input id="serial" type="text" maxlength="6" placeholder="C09948" autocomplete="off" spellcheck="false"
           oninput="this.value=this.value.toUpperCase()">
    <span></span>
    <span class="dim">one letter + five digits (C09948) &mdash; written into the board at 0x3E0</span>

    <label for="project">Project name</label><input id="project" type="text">
    <label for="address">Address</label><input id="address" type="text">
    <label for="gps">GPS location</label><input id="gps" type="text" placeholder="48.8566, 2.3522">
    <label for="contact">Contact person</label><input id="contact" type="text">
    <label for="phone1">Telephone 1</label><input id="phone1" type="text">
    <label for="phone2">Telephone 2</label><input id="phone2" type="text">
    <label for="phone3">Telephone 3</label><input id="phone3" type="text">
    <label for="email">E-mail</label><input id="email" type="text">
    <label for="inverter_serial">Inverter serial number</label><input id="inverter_serial" type="text">
    <label for="door_serial">Door operator serial number</label><input id="door_serial" type="text">
    <label for="head_serial">Head serial number</label><input id="head_serial" type="text">
  </form>
  <div class="row">
    <button class="pri" onclick="doSave()">Save &amp; write serial to board</button>
    <button onclick="load()">Re-read from board</button>
    <span class="dim" id="dbpath"></span>
  </div>

  <h3>LCD nodes of this project (UID)</h3>
  <div class="dim" style="margin-bottom:6px">a node's identity is its STM32 96-bit UID (24 hex).  The list is filled
    <b>automatically</b> by the CAN scan (same scan as the CAN doctor FIND) and is <b>append-only</b>: a node that does
    not answer stays in the list as <i>not available</i>.  <span id="nodeser">no board selected</span></div>
  <table id="ntbl"><thead><tr><th>UID</th><th>Type</th><th>Firmware</th><th>Floor</th><th>Status</th><th>Last seen</th><th>Name</th><th></th></tr></thead><tbody id="nb"></tbody></table>
  <div class="row">
    <button onclick="scanNodes(true)">Scan CAN now</button>
    <span class="dim" id="nmsg"></span>
  </div>

  <h3>Known boards</h3>
  <table id="tbl"><thead><tr><th>Serial</th><th>Project</th><th>Address</th><th>Contact</th><th>Updated</th></tr></thead><tbody id="tb"></tbody></table>
  <div class="dim" id="cnt"></div>
</main>
<script>
const $ = id => document.getElementById(id);
let cur = { serial:'', valid:false, known:false, needs_form:true, nodes:[] };
function esc(s){ return String(s==null?'':s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }
function say(html, cls){ const m=$('msg'); m.className=cls||''; m.innerHTML=html; }
const FIELDS = ['project','address','gps','contact','phone1','phone2','phone3','email','inverter_serial','door_serial','head_serial'];

async function load(){
  try {
    const r = await fetch('/api/ident', {cache:'no-store'});
    const d = await r.json();
    cur = d;
    $('link').textContent = d.link ? 'board linked' : 'no board link';
    $('link').className = 'badge ' + (d.link ? 'ok' : 'bad');
    $('bser').textContent = 'board serial: ' + (d.serial || '(empty)') + (d.serial && !d.valid ? '  (not C09999)' : '');
    $('bser').className = 'badge ' + (d.valid ? 'ok' : (d.serial ? 'bad' : ''));
    $('bstate').textContent = d.known ? 'known board' : 'not in database';
    $('bstate').className = 'badge ' + (d.known ? 'ok' : 'bad');
    $('dbpath').textContent = d.db ? ('database: ' + d.db) : '';
    const rec = d.record || {};
    FIELDS.forEach(k => { if ($(k)) $(k).value = rec[k] || ''; });
    if (d.valid && !$('serial').value) $('serial').value = d.serial;
    if (d.needs_form) {
      say('<b>First-time identification required.</b> ' +
          (d.valid ? 'This serial is not in the database yet: fill the form and press <i>Save &amp; write serial to board</i>.'
                   : 'Give this board its serial number (one letter + five digits, e.g. C09948) and fill the form. ' +
                     'The serial is written into the board (0x3E0) and the record goes into the database.'), 'warn');
    } else {
      say('Board <code>' + esc(d.serial) + '</code> identified: ' + esc(rec.project || '(no project name)') +
          (rec.address ? ' &mdash; ' + esc(rec.address) : ''), 'good');
    }
  } catch(e) { say('server unreachable: ' + esc(e.message), 'warn'); }
  showNodes(cur.nodes || [], cur.serial || '');
  list();
  if (cur.valid) scanNodes();      // V4.7: automatic - every page load refreshes the node list from the CAN
}

// ---- LCD nodes of this project (their 96-bit UIDs) ------------------------------------------
// V4.7: the list is filled AUTOMATICALLY by the CAN scan (GET /api/ident/nodes?scan=1 runs the CAN
// doctor's own scan and registers what answered under the board's serial) and is APPEND-ONLY: a
// row is never removed by a scan, it only flips to "not available" when the node does not answer.
function showNodes(nodes, serial){
  cur.nodes = nodes || [];
  $('nodeser').textContent = serial ? ('project ' + serial) : 'no board serial yet - save the serial first';
  $('nb').innerHTML = cur.nodes.map(n => {
    const av = (n.available === 1 || n.available === true || n.available === '1');
    return '<tr><td><code>' + esc(n.uid) + '</code></td>' +
      '<td>' + esc(n.type || 'LCD 5Inch') + '</td>' +
      '<td>' + esc(n.firmware || '-') + '</td>' +
      '<td>' + esc(n.floor) + '</td>' +
      '<td class="' + (av ? 'avail' : 'notavail') + '">' + (av ? 'available' : 'not available') + '</td>' +
      '<td class="dim">' + esc(n.last_seen || '-') + '</td>' +
      '<td>' + esc(n.name || '') + '</td>' +
      '<td><a href="#" onclick="delNode(&quot;' + esc(n.uid) + '&quot;);return false">remove</a></td></tr>';
  }).join('');
}

// scan the CAN now (throttled 15 s server-side) and re-render the node table
async function scanNodes(force){
  const serial = (cur.serial || ($('serial').value || '')).trim().toUpperCase();
  if (!/^[A-Z][0-9]{5}$/.test(serial)) { $('nmsg').textContent = 'save the board serial first'; return; }
  $('nmsg').textContent = 'scanning the CAN bus (the CAN doctor FIND scan, 4 s) ...';
  try {
    const r = await fetch('/api/ident/nodes?serial=' + encodeURIComponent(serial) + '&scan=1' + (force ? '&force=1' : ''), {cache:'no-store'});
    const d = await r.json();
    if (!d.ok) { $('nmsg').textContent = 'scan failed: ' + (d.error || 'no answer'); return; }
    if (d.seen === undefined) {
      // V4.7: the server says WHY there was no scan (a null answer used to be one vague message)
      const why = d.why || '';
      $('nmsg').textContent =
        why === 'throttled'     ? 'scan throttled (one scan every 15 s) - press "Scan CAN now" again'
      : why === 'no-board-link' ? 'no board link - press Reconnect on the main page first'
      : why === 'no-report'     ? 'the CAN tool gave no answer - is the CAN doctor "keep watching" running, or is the dongle wedged? close the doctor watch (or power-cycle the dongle) and scan again'
      : why === 'empty-report'  ? 'the scan saw nothing on the CAN bus (no frames) - the list was left as it was'
      : 'no scan result - showing the table';
    }
    else {
      // V4.7: the scan registers under the CONNECTED BOARD's serial; if the page is showing another
      // project (another board's record) the list it shows can never change - say so.
      $('nmsg').textContent = 'scan done: ' + d.seen + ' node(s) answered' +
        ((d.serial && d.serial !== serial) ? ' - registered under ' + d.serial +
          ' (the serial read from the connected board), not ' + serial : '');
    }
    showNodes(d.nodes || [], d.serial || serial);
  } catch(e) { $('nmsg').textContent = 'scan failed: ' + e.message; }
}

async function delNode(uid){
  const serial = (cur.serial || '').trim().toUpperCase();
  try {
    const r = await fetch('/api/ident/node/delete', {method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify({ serial: serial, uid: uid })});
    const d = await r.json();
    if (!d.ok) { $('nmsg').textContent = 'error: ' + (d.error || 'not deleted'); return; }
    $('nmsg').textContent = 'UID ' + uid + ' removed';
    showNodes(d.nodes || [], serial);
  } catch(e) { $('nmsg').textContent = 'server unreachable: ' + e.message; }
}

async function list(){
  try {
    const r = await fetch('/api/ident/list', {cache:'no-store'});
    const d = await r.json();
    if (!d.ok) { $('cnt').textContent = d.error || ''; return; }
    const rows = d.boards || [];
    $('tb').innerHTML = rows.map(b =>
      '<tr><td><a href="#" onclick="pick(&quot;' + esc(b.serial) + '&quot;);return false">' + esc(b.serial) + '</a></td>' +
      '<td>' + esc(b.project) + '</td><td>' + esc(b.address) + '</td><td>' + esc(b.contact) + '</td>' +
      '<td class="dim">' + esc(b.updated_at) + '</td></tr>').join('');
    $('cnt').textContent = rows.length + ' board(s) in the database';
  } catch(e) { $('cnt').textContent = 'list failed: ' + e.message; }
}

async function pick(serial){
  const r = await fetch('/api/ident?serial=' + encodeURIComponent(serial), {cache:'no-store'});
  const d = await r.json();
  const rec = d.record || {};
  $('serial').value = serial;
  FIELDS.forEach(k => { if ($(k)) $(k).value = rec[k] || ''; });
  say('Loaded <code>' + esc(serial) + '</code> from the database (press Save to write it back).', 'good');
}

async function doSave(ev){
  if (ev) ev.preventDefault();
  const serial = ($('serial').value || '').trim().toUpperCase();
  if (!/^[A-Z][0-9]{5}$/.test(serial)) { say('The serial must be one letter and five digits, e.g. <b>C09948</b>.', 'warn'); $('serial').focus(); return false; }
  const body = { serial: serial, write_board: (serial !== cur.serial) || !cur.valid };
  FIELDS.forEach(k => { body[k] = ($(k).value || ''); });
  say('Saving ...');
  try {
    const r = await fetch('/api/ident/save', {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(body)});
    const d = await r.json();
    if (!d.ok) { say('Error: ' + esc(d.error || 'not saved'), 'warn'); return false; }
    say('Saved <code>' + esc(d.record.serial) + '</code>' + (d.written ? ' &mdash; serial written to the board' : '') + '.', 'good');
    cur.serial = d.record.serial; cur.valid = true; cur.known = true;
    $('bser').textContent = 'board serial: ' + d.record.serial; $('bser').className = 'badge ok';
    $('bstate').textContent = 'known board'; $('bstate').className = 'badge ok';
    list();
  } catch(e) { say('server unreachable: ' + esc(e.message), 'warn'); }
  return false;
}
load();
setInterval(() => { if (cur.valid) scanNodes(); }, 20000);   // V4.7: automatic node detection
</script></body></html>
'@

# V4.7: the "Info & Visu." history log, opened as a popup window (window.open from /ident or the main
# page).  One row per connect - the values are the iCAN's own registers (see Get-InfoVisuSnapshot).
$script:InfoVisuHtml = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>iCAN - Info &amp; Visu history</title>
<style>
 body{margin:0;background:#0b0f12;color:#c8d3dc;font:14px "Segoe UI",system-ui,sans-serif}
 header{display:flex;gap:12px;align-items:center;padding:10px 16px;background:#171c21;border-bottom:1px solid #2c343d;flex-wrap:wrap}
 h1{font-size:16px;margin:0 8px 0 0}
 .badge{font:12px Consolas,monospace;padding:2px 9px;border:1px solid #2b3a48;border-radius:10px;color:#8fa3b8}
 main{padding:16px}
 .dim{color:#7d8b9a;font-size:12px;margin-bottom:8px}
 button{background:#16222c;color:#cfe;border:1px solid #2b3a48;border-radius:6px;padding:7px 16px;cursor:pointer;font:14px Consolas,monospace}
 button:hover{border-color:#4a6a86}
 table{border-collapse:collapse;font-size:12px;width:100%}
 th,td{border-bottom:1px solid #1f2a33;padding:5px 8px;text-align:left;vertical-align:top;white-space:nowrap}
 td.faultcell{white-space:normal;max-width:340px}
 th{color:#8fa3b8;font-weight:600}
 a{color:#6ab}
 code{color:#9fc7ff}
 .bad{color:#ff9c9c}
 .good{color:#7cf0a6}
 .det{margin-top:14px;background:#11151a;border:1px solid #2b3a48;border-radius:8px;padding:10px 14px}
 .det pre{margin:6px 0 0;white-space:pre-wrap;font:12px Consolas,monospace;color:#bcd}
 .dh{color:#8fa3b8;font:12px Consolas,monospace}
 h2{font-size:14px;margin:10px 0 6px;color:#cfe}
 .big{font:28px Consolas,monospace;color:#7cf0a6;margin:4px 0}
 td button{padding:4px 10px;font-size:12px}
</style></head><body>
<header>
  <h1>Info &amp; Visu. history</h1>
  <span class="badge" id="ser">board -</span>
  <span class="badge" id="cnt">loading ...</span>
  <button onclick="load()">Refresh</button>
</header>
<main>
  <div class="dim">One row per connect (append-only, newest first) with the three items the VisuPC
    <b>Info</b> page shows - press a button on a row and its data appears below:
    <b>Starts counter</b> (NBDEM 0x3F0), <b>Default history</b> (the last ten fault codes D0..D9,
    0x300..0x377 - always ten rows) and <b>Tape diagnostic</b> (MBANDE 0x3D0, MECRANS 0x3D4,
    MINSC 0x3D6, MSECONDES 0x3D7, MDATEHEHRE 0x3D8).  Every value is read straight from those
    iCAN parameter registers.</div>
  <table id="tbl"><thead><tr>
    <th>#</th><th>When (PC)</th><th>Version</th>
    <th>Starts counter</th><th>Default history</th><th>Tape diagnostic</th></tr></thead>
    <tbody id="tb"></tbody></table>
  <div id="det" class="det" style="display:none"></div>
</main>
<script>
const $ = id => document.getElementById(id);
function esc(s){ return String(s==null?'':s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }
let cur = { serial:'', rows:[] };
function qs(k){ const m = new RegExp('[?&]' + k + '=([^&]+)').exec(location.search); return m ? decodeURIComponent(m[1]) : ''; }
async function load(){
  const serial = (qs('serial') || '').toUpperCase();
  const url = '/api/infovisu/history' + (serial ? ('?serial=' + encodeURIComponent(serial)) : '');
  $('cnt').textContent = 'loading ...';
  try {
    const d = await (await fetch(url, {cache:'no-store'})).json();
    if (!d.ok) { $('cnt').textContent = d.error || 'error'; return; }
    cur.serial = d.serial; cur.rows = d.rows || [];
    $('ser').textContent = 'board ' + d.serial;
    $('cnt').textContent = cur.rows.length + ' of ' + d.total + ' row(s)';
    // V4.7: three buttons per row - Starts counter, Default history, Tape diagnostic (VisuPC "Info")
    $('tb').innerHTML = cur.rows.map(r =>
      '<tr><td>' + esc(r.id) + '</td>' +
      '<td>' + esc(r.ts) + '</td>' +
      '<td>' + esc(r.version) + '</td>' +
      '<td><button onclick="showItem(' + r.id + ',\'starts\')">Starts counter</button></td>' +
      '<td><button onclick="showItem(' + r.id + ',\'defaults\')">Default history</button></td>' +
      '<td><button onclick="showItem(' + r.id + ',\'tape\')">Tape diagnostic</button></td></tr>'
    ).join('');
  } catch(e) { $('cnt').textContent = 'server unreachable: ' + e.message; }
}
function dataOf(r){ try { return JSON.parse(r.data || '{}'); } catch(e) { return {}; } }
// the row header shown above the data of every pressed button
function detHead(r, title){
  return '<div class="dh">row ' + esc(r.id) + ' &middot; ' + esc(r.ts) + ' &middot; board ' +
         esc(r.serial) + ' &middot; ' + esc(r.version) + '</div><h2>' + title + '</h2>';
}
function showItem(id, which){
  const r = cur.rows.filter(x => x.id === id)[0];
  if (!r) return;
  const d = dataOf(r);
  let h = '';
  if (which === 'starts') {
    const v = (d.starts !== undefined && d.starts !== null) ? d.starts : r.starts;
    h = detHead(r, 'Starts counter') +
        '<div class="big">' + esc(v) + '</div>' +
        '<div class="dim">NBDEM, register 0x3F0 (32 bit) - the iCAN starts counter</div>';
  } else if (which === 'defaults') {
    const list = (d.defaults && d.defaults.length) ? d.defaults : [];
    h = detHead(r, 'Default history - the last ten fault codes (D0..D9)') +
        '<table><thead><tr><th>#</th><th>Fault code</th><th>Level</th><th>Info</th>' +
        '<th>Date / hour</th><th>Altitude</th></tr></thead><tbody>';
    for (let i = 0; i < 10; i++) {
      const e = list[i] || null;
      const f = e ? (e.fault || 'no fault') : (i === 0 && list.length === 0 ? '' : '');
      const bad = f && f !== 'no fault';
      h += '<tr><td>D' + i + '</td>' +
        '<td class="faultcell ' + (bad ? 'bad' : 'good') + '">' + esc(e ? f : '(not recorded)') + '</td>' +
        '<td>' + esc(e ? (e.position || '') : '') + '</td>' +
        '<td>' + esc(e ? (e.info || '') : '') + '</td>' +
        '<td>' + esc(e ? (e.when || '') : '') + '</td>' +
        '<td>' + esc(e ? (e.altitude || '') : '') + '</td></tr>';
    }
    h += '</tbody></table><div class="dim">0x300 + 0x0C*n - DnCODE (7 bit @DEFAUT bitmap), ' +
         'DnPOSITION, DnINFO, DnDATEHEURE (packed), DnALTITUDE (m)</div>';
  } else {
    const t = d.tape || null;
    if (!t) {
      h = detHead(r, 'Tape diagnostic') + '<div class="dim">not recorded in this row</div>';
    } else {
      h = detHead(r, 'Tape diagnostic') +
          '<table><thead><tr><th>Field</th><th>Register</th><th>Value</th></tr></thead><tbody>' +
          '<tr><td>Tape position</td><td>MBANDE 0x3D0</td><td>' + esc(t.bande) + ' m <span class="dim">(' + esc(t.bande_raw) + ')</span></td></tr>' +
          '<tr><td>Ecrans</td><td>MECRANS 0x3D4</td><td>' + esc(t.ecrans) + '</td></tr>' +
          '<tr><td>Minutes</td><td>MINSC 0x3D6</td><td>' + esc(t.minutes) + '</td></tr>' +
          '<tr><td>Seconds</td><td>MSECONDES 0x3D7</td><td>' + esc(t.seconds) + '</td></tr>' +
          '<tr><td>Date / hour</td><td>MDATEHEHRE 0x3D8</td><td>' + esc(t.when) + ' <span class="dim">(' + esc(t.when_raw) + ')</span></td></tr>' +
          '</tbody></table>';
    }
  }
  $('det').style.display = '';
  $('det').innerHTML = h;
}
load();
setInterval(load, 30000);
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
 /* V4.7: the live LCD (the screen the controller pushes on the iCAN UART) */
 #lcdbox{background:#07130c;border:2px solid #1d3326;border-radius:10px;padding:16px 20px;
         box-shadow:0 0 28px #0006 inset;width:max-content;margin:6px 0 10px}
 #lcdscreen{font:22px/1.35 Consolas,ui-monospace,monospace;color:#7cf0a6;margin:0;white-space:pre}
 #lcdscreen .rn{color:#3f7f5c}
 #lcdscreen .hl{background:#7cf0a6;color:#04180d;border-radius:2px}
 #lcdmeta{color:#8fa3b8;font-size:12px;display:flex;gap:14px;align-items:center;flex-wrap:wrap;margin-bottom:6px}
 #lcdrow7{color:#4c9c6c;font:11px Consolas,monospace;letter-spacing:1px;margin-top:6px}
 #lcdlink.bad{color:#ff9c9c}
 #lcdkeys{color:#8fa3b8;font-size:12px;margin-top:8px}
 #lcdbtns{display:flex;gap:8px;flex-wrap:wrap;margin-top:8px}
 #lcdbtns button{background:#16222c;color:#cfe;border:1px solid #2b3a48;border-radius:6px;
                padding:6px 14px;font:14px Consolas,ui-monospace,monospace;cursor:pointer}
 #lcdbtns button:hover{border-color:#4a6a86}
 #lcdbtns button:active{background:#233543}
 #lcdbox kbd{background:#1b2630;border:1px solid #2b3a48;border-radius:4px;padding:1px 5px;color:#cfe}
 /* V4.7: the dongle box - everything about the dongle link in one place (USB bridge or WiFi) */
 #donglebox{display:flex;gap:10px;align-items:center;flex-wrap:wrap;padding:8px 16px;background:#171c21;border-bottom:1px solid #2c343d}
 #donglebox .dtitle{font-size:12px;color:#9fc7ff;font-weight:600;text-transform:uppercase;letter-spacing:.5px}
 #donglebox .badge{font-family:Consolas,monospace}
 #donglebox .dnote{font-size:12px;color:#8fa3b8}
 nav a.navlink{color:#6ab;font-size:12px;align-self:center;text-decoration:none}
</style></head><body>
<header>
  <h1>Cognika iCAN GUI</h1>
  <span id="msg"></span>
</header>
<div id="donglebox" title="the ESP32 dongle and the link to the iCAN: USB (COM bridge) or Wi-Fi (TCP 8089)">
  <span class="dtitle">Dongle</span>
  <span class="badge" id="link">-</span>
  <span class="badge" id="ident">connecting</span>
  <span class="badge" id="wifi">WiFi -</span>
  <span class="badge" id="can">CAN -</span>
  <span class="dnote" id="dnote"></span>
  <button class="ghost" onclick="reconnectDongle()" title="use the USB dongle when it is plugged in, otherwise its Wi-Fi link">Reconnect</button>
  <button class="ghost" onclick="wifiBox()" title="give the dongle a Wi-Fi network / see its address">WiFi setup</button>
  <button class="ghost" onclick="disconnectSerial()" title="release the board link">Disconnect</button>
</div>
<nav>
  <button id="t0" class="active" onclick="tab(0)">Parameters</button>
  <button id="t1" onclick="tab(1)">Variables</button>
  <button id="t2" onclick="tab(2)">Live</button>
  <button id="t3" onclick="tab(3)">CAN bus</button>
  <button id="t4" onclick="tab(4)">CAN live</button>
  <button id="t5" onclick="tab(5)">Menu (LCD)</button>
  <a class="navlink" href="/menu" target="_blank" title="the LCD mirror on its own page">open /menu &#8599;</a>
  <a class="navlink" href="/ident" target="_blank" title="board serial number + project / contact record (SQLite)">Identification &#8599;</a>
<a class="navlink" href="/infovisu" target="_blank" onclick="window.open('/infovisu','infovisu','width=1280,height=720,resizable=yes,scrollbars=yes');return false;" title="Info &amp; Visu. history log of this board (one row per connect)">Info &amp; Visu log &#8599;</a>
  <input type="search" id="filter" name="ican-filter" placeholder="filter name or address" oninput="doFilter()"
         autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false"
         data-lpignore="true" data-1p-ignore="true" data-bwignore="true" aria-autocomplete="none">
  <button class="ghost" id="liveBtn" onclick="toggleLive()"
          title="re-read parameters every 20 s, variables every 60 s; the LCD tab polls itself every 300 ms">Live: off</button>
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
    <div id="lcdwrap">
      <div id="lcdmeta"><span id="lcdlink">connecting…</span><span id="lcdcnt"></span><span id="lcdage"></span></div>
      <div id="lcdbox"><pre id="lcdscreen"></pre></div>
      <div id="lcdrow7"></div>
      <div id="lcdkeys">last key: <b id="lcdkey">-</b></div>
      <div id="lcdbtns">
        <button onclick="lcdSendKey('up','&uarr;')" title="up (B001)">&uarr;</button>
        <button onclick="lcdSendKey('down','&darr;')" title="down (B002)">&darr;</button>
        <button onclick="lcdSendKey('menu','Menu')" title="menu (B004)">Menu</button>
        <button onclick="lcdSendKey('ok','Enter')" title="enter (B010)">Enter</button>
        <button onclick="lcdSendKey('back','Esc')" title="back (B008)">Esc</button>
      </div>
      <div class="dim" style="max-width:720px;margin-top:8px">
        The controller's own screen, as it pushes it on the iCAN UART (9600 8N1, STX/ETX frames) &mdash;
        the same text the vendor tool shows. Windows keys: <kbd>&uarr;</kbd><kbd>&darr;</kbd> move,
        <kbd>Enter</kbd> confirm, <kbd>Esc</kbd> back, <kbd>Tab</kbd> (or <kbd>Home</kbd>) menu &mdash; each key
        is sent to the board as the vendor tool's own B frame (B001 up, B002 down, B004 enter, B008 back,
        B010 menu); the buttons do the same. The selected item is drawn from the row-7 attribute bits.
      </div>
    </div>
  </div>
</main>
<script>
const $=id=>document.getElementById(id);
// set by the server when the page is reached through the tunnel / cPanel proxy (window.ICAN_WEB)
const WEB = !!window.ICAN_WEB;
let cur=0, liveTimer=null, canTimer=null, idsTimer=null, lcdTimer=null;
function tab(n){
  cur=n;
  for(let i=0;i<6;i++){ $('p'+i).style.display=(i===n?'':'none'); $('t'+i).className=(i===n?'active':''); }
  if(n===2){ loadLive(); if(!liveTimer) liveTimer=setInterval(loadLive,1000); } else if(liveTimer){ clearInterval(liveTimer); liveTimer=null; }
  if(n===3){ loadCan(); if(!canTimer) canTimer=setInterval(loadCan,1000); } else if(canTimer){ clearInterval(canTimer); canTimer=null; }
  if(n===4){ loadCanIds(); if(!idsTimer) idsTimer=setInterval(loadCanIds,1000); } else if(idsTimer){ clearInterval(idsTimer); idsTimer=null; }
  if(n===0 && !$('b0').rows.length) loadParams(false);
  if(n===1 && !$('b1').rows.length) loadVars(false);
  // Menu (LCD) - V4.7: the LIVE screen the controller pushes on the iCAN UART (/api/screen).  The tab
  // polls it every 300 ms while it is open and has no connection of its own: the server's board link
  // (USB dongle bridge or WiFi) decodes the frames it already reads.
  if(n===5){ lcdTick(); if(!lcdTimer) lcdTimer=setInterval(lcdTick,300); } else if(lcdTimer){ clearInterval(lcdTimer); lcdTimer=null; }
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
    // V4.7 dongle box: the link (USB bridge or Wi-Fi), the dongle's Wi-Fi address, the CAN socket
    $('link').textContent = s.port ? ((s.via==='wifi'?'Wi-Fi ':(s.via==='usb'?'USB ':'Serial '))+s.port)
                                   : ('no board link'+(s.serialErr?(' ('+s.serialErr+')'):''));
    $('wifi').textContent = s.wifiIp ? ('WiFi '+s.wifiIp+':'+s.wifiPort) : 'WiFi not set';
    $('can').textContent = s.dongle ? ('CAN '+s.dongle+' - '+s.canTotal+' frames, '+s.canIds+' ids') : 'CAN off';
    const c=(s.paramsWhen?('params snapshot '+s.paramsWhen):'no params snapshot');
    if(!s.port) setMsg('no board link - '+c);
  }catch(e){ setMsg('server not responding'); }
}
// V4.7: ONE reconnect for both dongle transports - the USB dongle when it is plugged in (COM bridge),
// otherwise the dongle's Wi-Fi UART bridge (TCP 8089).  The dongle may be on either; both work.
async function reconnectDongle(){
  setMsg('connecting the dongle (USB if plugged in, else Wi-Fi) ...');
  try{
    const d = await j('/api/connect?via=auto');
    if(d.ok) setMsg('board '+d.identity+' via '+(d.via||'')+' '+d.port);
    else setMsg('dongle: '+(d.error||'no answer'));
    // V4.7: the serial number is read from the board on every connect; an unknown one must be
    // identified first - point at the /ident page (first-time serial + project form, SQLite)
    if(d.ok && d.needs_identification){
      const _m=$('msg');
      _m.innerHTML='<b>this board is not identified</b> (serial: '+((d.serial||'none').replace(/[&<>]/g,''))+
        ') &mdash; open <a href="/ident" target="_blank">Identification</a> and fill the serial number and the form';
      _m.style.color='#ffb300';
    }
  }catch(e){ setMsg('connect failed'); }
  status();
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
    // quiet = the background tick: do not spam the message line every 21 s (and never while the
    // Menu (LCD) tab is the one on screen, where "wrote X = Y" must stay readable)
    if(!quiet) setMsg(d.rows.length+' fields'+(d.bad?(' - '+d.bad+' block(s) failed'):'')+(d.cached?(' - snapshot from '+d.when+' (refreshing)'):' - live from the board'));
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
    if(!quiet) setMsg(d.rows.length+' fields'+(d.bad?(' - '+d.bad+' block(s) failed'):'')+(d.cached?(' - CACHED snapshot from '+d.when+' (serial off)'):' - live from the board'));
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
let liveOn=false, autoN=0, autoTimer=null;
// ONE 3 s tick for every "follow the board" refresh. It runs while Live is on, and ALWAYS while the
// Menu (LCD) tab is the one on screen: that tab used to refresh only with Live pressed, so opening
// it showed a snapshot from whenever it was last loaded and a written value never appeared
// ("the menu does not refresh automatically"). The menu itself comes from the server's in-memory
// snapshots (no bus traffic), so re-reading it every tick is free; the snapshots behind it are
// refreshed at the same slow cadence Live uses - parameters 21 s, variables 60 s - because those
// ARE bus reads (64 blocks ~ 5 s, 320 blocks ~ 25 s).
// A parameter page is 64 blocks x 16 bytes over a 9600 baud half-duplex line: one read takes ~5 s,
// so 20 s is the shortest step that still leaves the link usable for the other tabs. Variables are
// 320 blocks (~25 s) -> background refresh only every 60 s.
function autoTick(){
  if(document.hidden) return;
  // V4.7: the LCD tab polls /api/screen itself (300 ms) and needs no slow parameter/variable refresh
  // behind it - a 5 s parameter read would stall the screen stream.
  if(cur===5) return;
  if(!liveOn) return;
  autoN++;
  if(cur===0 && (autoN % 7)===0) loadParams(true,true);
  if(cur===1 && (autoN % 20)===0) loadVars(true,true);
}
if(!autoTimer) autoTimer=setInterval(autoTick, 3000);
function toggleLive(){
  liveOn=!liveOn;
  try{ localStorage.icanLive=liveOn?'1':'0'; }catch(e){}
  const b=$('liveBtn');
  b.textContent='Live: '+(liveOn?'on':'off');
  b.style.background=liveOn?'#1f7a3d':'#2b333c';
  if(!liveOn){ setMsg('live updates off on the other tabs - the LCD menu still follows every 3 s'); return; }
  setMsg('live: parameters 20 s - variables 60 s - LCD menu 3 s (the CAN display always follows)');
  autoTick();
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
function doFilter(){ if(cur===5) return; filterRows(); }
// ---- V4.7: the live LCD --------------------------------------------------------------- 
// The controller pushes its screen on the iCAN UART; /api/screen decodes it on the server's own board
// link (USB dongle bridge or WiFi).  The keys are the platform's own: Windows keyboard here (the
// buttons next to the screen do the same), an Android app will use its own way.  A key is sent to
// the board as the vendor tool's own frame - 'B' + 3 hex digits (B001 up, B002 down, B004 enter,
// B008 back, B010 menu) - see /api/key.
function lcdEsc(s){ return String(s).replace(/[&<>]/g, function(c){ return ({'&':'&amp;','<':'&lt;','>':'&gt;'})[c]; }); }
// row7 (38 hex = 152 bits) is the attribute field: bit = row*21 + (col-1), 7 rows, cols 1..21
// (col 0 is the row number).  The set bits are EXACTLY the highlighted text of the selected line.
function lcdAttrRuns(row7){
  const runs=[]; for(let r=0;r<7;r++) runs.push([]);
  if(!row7 || row7.length<38) return runs;
  const b=[]; for(let i=0;i<19;i++) b.push(parseInt(row7.substr(i*2,2),16)||0);
  for(let r=0;r<7;r++){
    let s=-1;
    for(let c=1;c<=21;c++){
      const bit=r*21+(c-1);
      const on=(b[bit>>3]>>(bit&7))&1;
      if(on && s<0) s=c;
      if(!on && s>=0){ runs[r].push([s,c-1]); s=-1; }
    }
    if(s>=0) runs[r].push([s,21]);
  }
  return runs;
}
function lcdRowHtml(r,runs){
  let h='<span class="rn">'+lcdEsc(r.slice(0,1))+'</span>';
  let i=1;
  while(i<r.length){
    const hl=runs.some(a=>i>=a[0]&&i<=a[1]);
    let j=i;
    while(j<r.length && (runs.some(a=>j>=a[0]&&j<=a[1])===hl)) j++;
    const seg=lcdEsc(r.slice(i,j));
    h+= hl ? ('<span class="hl">'+seg+'</span>') : seg;
    i=j;
  }
  return h;
}
let lcdBusy=false;
async function lcdTick(){
  if(lcdBusy) return;
  lcdBusy=true;
  try{
    const r=await fetch('/api/screen',{cache:'no-store'});
    const d=await r.json();
    const runs=lcdAttrRuns(d.row7);
    let h='';
    for(let i=0;i<7;i++){
      const row=(d.rows&&d.rows[i])||'';
      if(!row){ h+='\n'; continue; }
      h+=lcdRowHtml(row,runs[i])+'\n';
    }
    $('lcdscreen').innerHTML=h.replace(/\n$/,'');
    $('lcdrow7').textContent=d.row7?('row7 '+d.row7):'';
    const lk=$('lcdlink');
    lk.className=d.ok?'':'bad';
    lk.textContent=d.ok?((d.via==='wifi'?'Wi-Fi':'USB')+' \u00b7 '+(d.port||'')):('no board link'+(d.error?(' \u00b7 '+d.error):''));
    $('lcdcnt').textContent='screen '+d.frames+' \u00b7 F1 '+d.f1+' \u00b7 other '+d.other+(d.tail?(' \u00b7 tail '+d.tail):'');
    $('lcdage').textContent=(d.age>=0)?('last screen '+d.age+' ms ago'):'no screen frame yet';
  }catch(e){ $('lcdlink').className='bad'; $('lcdlink').textContent='server unreachable'; }
  finally{ lcdBusy=false; }
}
const LCDKEY={ArrowUp:'up',ArrowDown:'down',Enter:'ok',Escape:'back',Home:'menu',Tab:'menu'};
function lcdSendKey(k,label){
  $('lcdkey').textContent=label+' ...';
  fetch('/api/key?k='+k,{cache:'no-store'}).then(r=>r.json()).then(d=>{
    $('lcdkey').textContent=label+(d.ok?'  (sent '+d.sent+')':'  ('+(d.error||'not sent')+')');
  }).catch(e=>{ $('lcdkey').textContent=label+'  (server unreachable)'; });
}
document.addEventListener('keydown', function(ev){
  if(cur!==5) return;
  const k=LCDKEY[ev.key]; if(!k) return;
  ev.preventDefault();
  lcdSendKey(k,ev.key);
});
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
    if(d.ok){ setMsg('board language set to '+(n===0?'FRANCAIS':'ANGLAIS')+' - re-reading'); loadParams(true); lcdTick(); }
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
  lcdTick();
}
function markUiLang(l){
  for(const k of ['FR','EN','FA']){ const b=$('wf'+k); if(b) b.className=(k===l)?'':'ghost'; }
}
function renderFaultLog(d){
  const box=$('mfaultlog'); if(!box) return; box.innerHTML='';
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
  const box=$('mfaults'); if(!box) return; box.innerHTML='';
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
let menuBusy=false;
async function loadMenu(quiet){
  // V4.7: the offline-reconstructed menu table is gone - the Menu (LCD) tab is now the LIVE screen
  // (/api/screen, lcdTick).  This function is kept only so old bookmarks/calls do not throw.
  if(!$('b5')) return;
  if(menuBusy) return;                     // the 3 s tick must not stack requests over a slow answer
  const note=$('mnote');
  if(note && !quiet) note.textContent='loading menu...';
  if(!quiet) setMsg('loading the reconstructed menu...');
  menuBusy=true;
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
    // a quiet refresh (the 3 s tick, or the reload right after a write) must not keep overwriting
    // the message line - it would wipe the "wrote X = Y" confirmation with "190 menu items ..."
    if(!quiet) setMsg(d.counts.items+' menu items - values from the '+(d.when?'current snapshot':'board'));
    doFilter();
    $('p5').scrollTop=sc;
  }catch(e){
    // never fail silently: an exception here used to leave the tab completely empty
    const m='menu render failed: '+e.message;
    setMsg(m);
    if(note) note.textContent=m+'  (press Ctrl+F5 to reload the page, then "Reload menu")';
  }finally{ menuBusy=false; }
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
        // the write is on the board: the server has already re-read that block into its snapshot
        // (see /api/write), so the Menu (LCD) tab shows the new value at once - not 20-60 s later
        lcdTick();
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
} elseif ($script:NetIp) {
    # The dongle's WiFi bridge (8089) was found a few lines above, so use it instead of coming up
    # in CAN-only mode. "Press use wifi link in the page" was the only way to get the parameter
    # link, and every restart of the GUI (start-gui.ps1 passes no -BoardVia) left the parameter
    # page refusing writes with "press Connect serial" while the CAN tabs worked - the CAN link
    # re-opens by itself, the board link did not. -NoDongle (start-gui.ps1 -NoBoard) still forces
    # CAN-only.
    if (-not $NoDongle) {
        $script:BoardVia = 'net'
        if (Get-BoardLink) { Write-Output ('board on ' + $script:BoardName + ' : ' + $script:Identity) }
        else { Write-Output ('board unavailable: ' + $script:BoardErr) }
    } else {
        Write-Output 'CAN-only mode (-NoDongle)'
    }
} else {
    Write-Output 'CAN-only mode (press "use wifi link" in the page, or start with -BoardVia net / -Port COM1)'
}

if (-not $NoDongle) {
    Open-Dongle $Dongle
    if ($script:DongleSp) { Write-Output ('dongle open on ' + $Dongle + ' (' + $script:CanKbps + ' kbit/s, USB)') }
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
if ($OpenDoctor) { Start-Process ('http://127.0.0.1:' + $HttpPort + '/candoctor') }
if ($OpenFlash) {
    # the LCD-node flashing page: upload a .hex/.bin and program the node over the FTDI
    Start-Process ('http://127.0.0.1:' + $HttpPort + '/flash')
}
# The lift panel lives on the same port as every other page (V2.43): the two sockets used to be
# 8087 + 8088, which split the pages across origins - a link, a fetch or a bookmark made on one port
# then missed the routes on the other. Nothing needed the split (one thread served both anyway), so
# /panel is now simply one more route on -HttpPort.
if ($OpenPanel) { Start-Process ('http://127.0.0.1:' + $HttpPort + '/panel') }
Write-Output ('panel   http://127.0.0.1:' + $HttpPort + '/panel   (same port as every other page)')

# Optional second port: only when -PanelPort is given explicitly (an old bookmark, or a tunnel that
# still points at 8087). It serves exactly the same routes, so it is an alias, not a second server.
$panelListener = $null
if (-not $NoPanel -and $PanelPort -gt 0 -and $PanelPort -ne $HttpPort) {
    try {
        $panelListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $PanelPort)
        $panelListener.Start()
        Write-Output ('panel alias http://127.0.0.1:' + $PanelPort + '/panel   (same routes as ' + $HttpPort + ')')
    } catch {
        $panelListener = $null
        Write-Output ('panel alias port ' + $PanelPort + ' not available: ' + $_.Exception.Message)
    }
}

# V4.7: the server must not outlive the window that started it.  start-gui.ps1 passes -OwnerPid (its
# own pid); when that process is gone - the window was closed with X, Ctrl+C, or the launcher was
# killed - this loop closes the dongle the polite way and exits.  Before, a GUI server whose launcher
# had died stayed on 8088 for ever, and the next start had to print "stopping previous server pid N".
$script:OwnerCheckAt = Get-Date
while ($true) {
    if ($OwnerPid -gt 0 -and (Get-Date) -ge $script:OwnerCheckAt) {
        $script:OwnerCheckAt = (Get-Date).AddSeconds(1)
        if (-not (Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue)) {
            Write-Output ('owner pid ' + $OwnerPid + ' is gone (window closed) - closing the dongle and exiting')
            try { Close-CanForHandover 0 } catch { }
            try { $listener.Stop() } catch { }
            if ($panelListener) { try { $panelListener.Stop() } catch { } }
            exit 0
        }
    }
    $client = $null
    if ($listener.Pending()) { $client = $listener.AcceptTcpClient() }
    elseif ($panelListener -and $panelListener.Pending()) { $client = $panelListener.AcceptTcpClient() }
    else {
        # IDLE PUMP (2026-12-26). The dongle's SLCAN server is ONE task: accept() runs only between
        # clients, and the client loop blocks in send() when its peer stops reading (slcan.c
        # slcan_net_client(), listen(srv, 1), lwIP TCP_SND_BUF 5760 B). This server reads the dongle
        # socket ONLY inside Can-Pump, which routes call on an HTTP request - so with no page polling
        # the buffer filled in ~20-30 s of bus traffic and the dongle stopped accepting TCP altogether
        # (connect ETIMEDOUT, ICMP still fine, only a power cycle clears it):
        # landing_node_LCD\work\v46\evidence-20261226-dongle-tcp-wedge.md
        # Keep the socket drained while nothing else is happening. Only when a link is ALREADY open
        # (never opens one here), and Can-Pump itself returns early while a maintenance hold or a
        # /api/can/close?hold is in force, so a hand-over to an uploader still works unchanged.
        if ($script:CanStream) { try { $null = Can-Pump 200 } catch { } }
        Start-Sleep -Milliseconds 25
        continue
    }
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

