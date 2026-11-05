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
    [string] $Dongle   = 'COM4',      # '' = do not open the dongle
    [ValidateSet('serial', 'dongle', 'net')]
    [string] $BoardVia = 'serial',    # 'dongle' = dongle UART bridge, 'net' = dongle over WiFi (TCP)
    [int]    $HttpPort = 8088,
    [string] $DefsCsv  = '',
    [string] $Auth     = '',          # 'user:pass' -> HTTP Basic auth on every route (use with a tunnel)
    [switch] $ReadOnly,               # refuse /api/write - recommended when reachable from the internet
    [switch] $WebMode,                # the page is reached through a reverse proxy (tunnel/cPanel):
                                      # gzip big answers, keep the link warm, be patient with retries
    [switch] $Open,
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
$script:CanLines  = New-Object 'System.Collections.Generic.List[string]'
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

function Open-Board([string]$name) {
    Close-Board
    $sp = New-Object System.IO.Ports.SerialPort $name, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 150
    $sp.WriteTimeout = 1000
    $sp.Open()
    $script:Board = $sp
    $script:BoardName = $name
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
                $script:CanLines.Add(($t.Substring(1, 3) + ' [' + $t.Substring(4, 1) + '] ' + $t.Substring(5)))
            }
        }
        while ($script:CanLines.Count -gt $max) { $script:CanLines.RemoveAt(0) }
    }
    return @($script:CanLines)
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
    # form body (only /login posts one)
    $body = ''
    if ($hdrs['content-length']) {
        $n = 0
        if ([int]::TryParse($hdrs['content-length'], [ref]$n) -and $n -gt 0 -and $n -lt 65536) {
            $buf = New-Object char[] $n
            $read = 0
            while ($read -lt $n) {
                $r = $sr.Read($buf, $read, $n - $read)
                if ($r -le 0) { break }
                $read += $r
            }
            if ($read -gt 0) { $body = -join $buf[0..($read - 1)] }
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
async function loadParams(force){
  setMsg('reading parameters (64 blocks, ~5 s)');
  try{ const d=await j('/api/params'+(force?'?refresh=1':''));
    if(d.error || !d.rows || !d.rows.length){
      // the bridge is often still opening right after the server starts (and, through the
      // tunnel, the first read can fail while the stream is cold): retry instead of leaving
      // the table empty (an empty table cannot be clicked)
      if(pTry < (WEB?8:4)){ pTry++; setMsg((d.error||'no rows')+' - retry '+pTry+'/'+(WEB?8:4)+' in '+(WEB?3:2)+' s');
        setTimeout(function(){ loadParams(force); }, WEB?3000:2000); return; }
      setMsg(d.error||'no parameters'); return;
    }
    pTry = 0;
    fill('b0', d.rows, false);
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
async function loadVars(force){
  setMsg('reading variables (320 blocks, ~25 s)');
  try{ const d=await j('/api/vars'+(force?'?refresh=1':''));
    if(d.error){ setMsg(d.error); return; }
    fill('b1', d.rows, false);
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
async function loadMenu(){
  const note=$('mnote');
  if(note) note.textContent='loading menu...';
  setMsg('loading the reconstructed menu...');
  try{
    const d=await j('/api/menu?lang='+uiLang());
    if(d.error){ setMsg(d.error); if(note) note.textContent=d.error; return; }
    uiText=d.ui||{};
    markUiLang(d.uiLang||uiLang());
    renderFaults(d);
    renderFaultLog(d);
    const body=$('b5'); body.innerHTML='';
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
    menuLoaded=true;
    setMsg(d.counts.items+' menu items - values from the '+(d.when?'current snapshot':'board'));
    doFilter();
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

# remembered dongle address, so the WiFi transports work right after a restart
$wifiFile = Join-Path $script:OutDir 'ican-wifi.txt'
if (Test-Path -LiteralPath $wifiFile) {
    $saved = (Get-Content -LiteralPath $wifiFile -Raw).Trim()
    if ($saved -match '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$') { $script:NetIp = $saved }
}
if ($script:NetIp) { Write-Output ('dongle wifi  : ' + $script:NetIp + ':8089 (params) / :8090 (CAN)') }

if ($script:BoardPort -or $script:BoardVia -eq 'dongle') {
    if (Get-BoardLink) { Write-Output ('board on ' + $script:BoardName + ' : ' + $script:Identity) }
    else { Write-Output ('board unavailable: ' + $script:BoardErr) }
} else {
    Write-Output 'CAN-only mode (press "Connect serial" in the page, or start with -Port COM1)'
}

if (-not $NoDongle) {
    Open-Dongle $Dongle
    if ($script:DongleSp) { Write-Output ('dongle open on ' + $Dongle + ' (100 kbit/s)') }
    else { Write-Output 'dongle not available - the CAN tabs will stay empty' }
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $HttpPort)
$listener.Start()
$url = 'http://127.0.0.1:' + $HttpPort + '/'
Write-Output ('serving ' + $url)
if ($Open) { Start-Process $url }

while ($true) {
    $client = $listener.AcceptTcpClient()
    try {
        # Without these, a connector that opens a socket and stays silent blocks the whole
        # server (it accepts one connection at a time) and Cloudflare answers 502 after ~20 s.
        $client.ReceiveTimeout = 20000
        $client.SendTimeout    = 120000
        $stream = $client.GetStream()
        $line = Read-RequestLine $stream
        if ($line) { Invoke-Route $stream $line }
    } catch {
        # a browser aborting a connection is not an error, but log it: a silent death of the
        # server is impossible to diagnose otherwise
        try { [System.IO.File]::AppendAllText('D:\Projects\Autinor\tmp\web-errors.log',
              ((Get-Date).ToString('HH:mm:ss') + ' ' + $_.Exception.Message + "`r`n")) } catch { }
    } finally {
        try { $client.Client.Shutdown([System.Net.Sockets.SocketShutdown]::Both) } catch { }
        try { $client.Close() } catch { }
    }
}

