param(
    [string]$DefsCsv = '',
    [string]$EnumsCsv = '',
    [string]$ParamsBin = '',
    [int]$ParamsBase = 0x00000,
    [string]$VarsBin = '',
    [int]$VarsBase = 0x00800,
    [string]$OutName = 'ican-decode.md'
)
# Paths come from this file's own location, never from a typed drive: the tree moves between machines and a
# hard-coded D:\Projects\Autinor made this tool fail on the other PC.
$outDir = Join-Path $PSScriptRoot 'out'
if (-not $DefsCsv)   { $DefsCsv   = Join-Path $outDir 'ican-defs.csv' }
if (-not $EnumsCsv)  { $EnumsCsv  = Join-Path $outDir 'ican-enums.csv' }
if (-not $ParamsBin) { $ParamsBin = Join-Path $outDir 'ican-params.bin' }
if (-not $VarsBin)   { $VarsBin   = Join-Path $outDir 'ican-vars.bin' }
# Join the .vpc definition table with the raw dumps and render engineering values.
$defs = Import-Csv $DefsCsv
$enums = @{}
# device tables first, then the master visupc.vpc tables as fallback
$enumFiles = @('D:\Projects\Autinor\tools\out\ican-enums.csv', 'D:\Projects\Autinor\tools\out\visupc-enums.csv')
foreach ($ef in $enumFiles) {
    if (-not (Test-Path $ef)) { continue }
    foreach ($e in (Import-Csv $ef)) {
        $k = $e.Table + '|' + $e.Code
        if (-not $enums.ContainsKey($k)) { $enums[$k] = $e.Text }
    }
}
$imgP = $null; $imgV = $null
if (Test-Path $ParamsBin) { $imgP = [System.IO.File]::ReadAllBytes($ParamsBin) }
if (Test-Path $VarsBin) { $imgV = [System.IO.File]::ReadAllBytes($VarsBin) }

function Get-Raw($img, $base, $addr, $bits) {
    $off = $addr - $base
    if ($img -eq $null -or $off -lt 0) { return $null }
    $n = [Math]::Ceiling($bits / 8.0)
    if (($off + $n) -gt $img.Length) { return $null }
    [long]$v = 0
    for ($k = $n - 1; $k -ge 0; $k--) { $v = ($v * 256) + $img[$off + $k] }   # little-endian
    return $v
}
function Fmt-Value($raw, $d, $bits) {
    $s = [string]$raw
    if ($d -gt 0) {
        $full = $s.PadLeft($d + 1, '0')
        $s = $full.Substring(0, $full.Length - $d) + '.' + $full.Substring($full.Length - $d)
    }
    return $s
}
# H-type values are shown as hex digits laid out over the '#' mask, e.g.
#   raw 0x20261018 over '####/##/##' -> 2026/10/18
#   raw 0x112609   over '##:##:##'   -> 11:26:09
function Fmt-HexMask($raw, $bits, $fmt) {
    $digits = 0
    foreach ($ch in $fmt.ToCharArray()) { if ($ch -eq '#') { $digits++ } }
    if ($digits -eq 0) { $digits = [Math]::Ceiling($bits / 4.0) }
    $h = ('{0:X}' -f $raw).PadLeft($digits, '0')
    if ($h.Length -gt $digits) { $h = $h.Substring($h.Length - $digits) }
    $out = New-Object System.Text.StringBuilder
    $i = 0
    foreach ($ch in $fmt.ToCharArray()) {
        if ($ch -eq '#') { if ($i -lt $h.Length) { [void]$out.Append($h[$i]); $i++ } }
        elseif ($ch -eq ' ') { }
        else { [void]$out.Append($ch) }
    }
    if ($i -lt $h.Length) { [void]$out.Append($h.Substring($i)) }
    return $out.ToString()
}
# enumerated/bit-coded fields: try the whole value as a code, else expand the set
# bits into fault/option codes (the .vpc stores a bitmap indexed by bit weight:
# bit 6 -> code 064)
function Resolve-Enum($table, $raw, $bits) {
    $code = '{0:D3}' -f $raw
    $k = $table + '|' + $code
    if ($enums.ContainsKey($k)) { return $enums[$k] }
    $code = '{0:X3}' -f $raw
    $k = $table + '|' + $code
    if ($enums.ContainsKey($k)) { return $enums[$k] }
    $parts = @()
    for ($i = 0; $i -lt $bits; $i++) {
        if ((($raw -shr $i) -band 1) -eq 0) { continue }
        $w = [long][Math]::Pow(2, $i)
        foreach ($c in @(('{0:D3}' -f $w), ('{0:X3}' -f $w))) {
            $k2 = $table + '|' + $c
            if ($enums.ContainsKey($k2)) { $parts += $enums[$k2]; break }
        }
    }
    if ($parts.Count -gt 0) { return ($parts -join ' + ') }
    return ('?' + $code)
}

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# iCAN live decode (definition table x actual bytes)')
$md.Add('')
$md.Add('Generated: ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
$md.Add('')
foreach ($region in @('Parametres', 'Variables')) {
    $rows = $defs | Where-Object { $_.Region -eq $region -and [int]$_.BitIndex -lt 0 } | Sort-Object { [int]$_.AddrDec }
    if ($rows.Count -eq 0) { continue }
    $md.Add('## ' + $region)
    $md.Add('')
    $md.Add('| Addr | Name | Bits | Type/Format | Raw | Value | Enum text |')
    $md.Add('|---|---|---|---|---|---|---|')
    foreach ($r in $rows) {
        $addr = [int]$r.AddrDec
        $bits = [int]$r.Bits
        if ($bits -le 0) { $bits = 8 }
        if ($region -eq 'Parametres') { $raw = Get-Raw $imgP $ParamsBase $addr $bits } else { $raw = Get-Raw $imgV $VarsBase $addr $bits }
        $rawTxt = ''; $valTxt = ''; $enumTxt = ''
        if ($raw -ne $null) {
            $rawTxt = ('0x{0:X}' -f $raw)
            # bit maps / enumerations must be masked to their declared width,
            # e.g. DEFAUT is 7 bits so 0xC0 must be read as 0x40 -> fault 64
            if ($bits -lt 64) { $rawVal = $raw -band (([long]1 -shl $bits) - 1) } else { $rawVal = $raw }
            if ($r.Type -eq 'B') {
                $names = @()
                if ($r.BitNames -ne '') {
                    $list = $r.BitNames -split ','
                    for ($i = 0; $i -lt $list.Count -and $i -lt $bits; $i++) {
                        if ($list[$i].Trim() -ne '' -and (($rawVal -shr $i) -band 1)) { $names += $list[$i].Trim() }
                    }
                }
                $valTxt = ($names -join '+')
                if ($valTxt -eq '') { $valTxt = 'none' }
            } elseif ($r.EnumTable -ne '') {
                $valTxt = Resolve-Enum $r.EnumTable $rawVal $bits
            } elseif ($r.Type -eq 'H') {
                if ($r.Format -match '#') {
                    $valTxt = Fmt-HexMask $raw $bits $r.Format.Trim('(', ')')
                } else {
                    $valTxt = ('0x{0:X}' -f $raw)
                }
                if ($r.Unit -ne '') { $valTxt = $valTxt + ' ' + $r.Unit }
            } else {
                $valTxt = Fmt-Value $raw ([int]$r.Decimals) $bits
                if ($r.Unit -ne '') { $valTxt = $valTxt + ' ' + $r.Unit }
            }
            if ($r.EnumTable -ne '') { $enumTxt = '@' + $r.EnumTable }
        }
        $fmt = $r.Type
        if ($r.Format -ne '') { $fmt = $r.Type + '(' + $r.Format + ')' }
        $md.Add(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} |' -f $r.AddrHex, $r.Name, $bits, $fmt, $rawTxt, $valTxt, $enumTxt))
    }
    $md.Add('')
}
# bit sub-fields
$subs = $defs | Where-Object { [int]$_.BitIndex -ge 0 } | Sort-Object { [int]$_.AddrDec }
if ($subs.Count -gt 0) {
    $md.Add('## Bit sub-fields')
    $md.Add('')
    $md.Add('| Addr.bit | Name | Value |')
    $md.Add('|---|---|---|')
    foreach ($r in $subs) {
        $addr = [int]$r.AddrDec
        $raw = if ($addr -lt 0x400) { Get-Raw $imgP $ParamsBase $addr 8 } else { Get-Raw $imgV $VarsBase $addr 8 }
        $v = ''
        if ($raw -ne $null) { $v = ([int](($raw -shr [int]$r.BitIndex) -band 1)) }
        $md.Add(('| {0}.{1} | {2} | {3} |' -f $r.AddrHex, $r.BitIndex, $r.Name, $v))
    }
    $md.Add('')
}
Set-Content -Path (Join-Path $outDir $OutName) -Value $md -Encoding UTF8
Write-Output ('OK rows=' + $md.Count)
