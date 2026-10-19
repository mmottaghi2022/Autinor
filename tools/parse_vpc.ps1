param(
    [string]$Dir = 'D:\Projects\Autinor\Visupc verjen4',
    [string]$Filter = 'iCan',
    [string]$OutPrefix = 'ican'
)

# Parse Autinor .vpc device definition files (INI stored as ASCII with stray NUL bytes)
# into machine-readable CSV:
#   <prefix>-defs.csv    one row per parameter / variable / bit sub-field
#   <prefix>-enums.csv   one row per enumerated value (@TABLE, @DEFAUT, ...)
#   <prefix>-blocks.csv  the 16-byte read blocks needed to fetch a whole page
$outDir = 'D:\Projects\Autinor\tools\out'

function Get-Text($path) {
    $b = [System.IO.File]::ReadAllBytes($path)
    $s = [System.Text.Encoding]::GetEncoding(28591).GetString($b)
    return ($s -replace "`0", '')
}

function Parse-Dec($fmt) {
    # number of digits after the decimal point in the #-mask -> scale = 10^-dec
    $m = [regex]::Match($fmt, '[#0-9]*\.([#0-9]+)')
    if ($m.Success) { return $m.Groups[1].Value.Length }
    return 0
}

function Parse-Unit($fmt) {
    # trailing letters after the digit mask, e.g. ##.##mm -> mm ; #####us -> us
    # a leading '/' means it is a date separator (####/##/##), not a unit
    $m = [regex]::Match($fmt, '^[-+#0-9.]+\s*([A-Za-z%/]+)')
    if ($m.Success -and -not $m.Groups[1].Value.StartsWith('/')) { return $m.Groups[1].Value }
    return ''
}

$files = @(Get-ChildItem $Dir -File | Where-Object { $_.Name -match '\.vpc$' -and $_.Name -match $Filter })
if ($files.Count -eq 0) { Write-Output 'no .vpc matched'; exit }

$defs = New-Object System.Collections.Generic.List[object]
$enums = New-Object System.Collections.Generic.List[object]
$blocks = New-Object System.Collections.Generic.List[object]

foreach ($f in $files) {
    $device = $f.BaseName
    $text = Get-Text $f.FullName
    $lines = $text -split "`r?`n"
    $section = ''
    $pages = @{}          # pageName -> @(start,end)
    foreach ($ln in $lines) {
        $t = $ln.Trim()
        if ($t -match '^\[(.+)\]$') { $section = $Matches[1]; continue }
        if ($t -eq '' -or $t.StartsWith(';')) { continue }
        if ($section -eq 'Pages') {
            if ($t -match '^(%[A-Za-z]+)\s*=\s*([0-9A-Fa-f]+)\s*,\s*([0-9A-Fa-f]+)') {
                $pages[$Matches[1]] = @([Convert]::ToInt32($Matches[2], 16), [Convert]::ToInt32($Matches[3], 16))
            }
            continue
        }
        if ($section.StartsWith('@')) {
            if ($t -match '^([0-9A-Fa-f]{1,4})\s*=\s*(.*)$') {
                $enums.Add([pscustomobject]@{
                        Device = $device; Table = $section.TrimStart('@'); Code = $Matches[1]; Text = $Matches[2].Trim()
                    })
            }
            continue
        }
        if ($section -ne 'Variables' -and $section -ne 'Parametres') { continue }
        # entry: ADDR[.BIT]=NAME,BITS,TYPE(format)
        if ($t -notmatch '^([0-9A-Fa-f]{1,4})(?:\.([0-9]{1,2}))?\s*=\s*(.*)$') { continue }
        $addr = [Convert]::ToInt32($Matches[1], 16)
        $bitIdx = if ($Matches[2]) { [int]$Matches[2] } else { -1 }
        $body = $Matches[3].Trim()
        $name = $body; $bits = 0; $type = ''; $fmt = ''; $enum = ''; $bitNames = ''
        $c = $body.Split(',')
        if ($c.Count -ge 1) { $name = $c[0].Trim() }
        if ($c.Count -ge 2) { [void][int]::TryParse($c[1].Trim(), [ref]$bits) }
        if ($c.Count -ge 3) {
            $rest = ($c[2..($c.Count - 1)] -join ',').Trim()
            $m = [regex]::Match($rest, '^([A-Za-z])\s*(?:\((.*)\))?\s*$')
            if ($m.Success) {
                $type = $m.Groups[1].Value
                $fmt = $m.Groups[2].Value
            } else {
                $type = $rest.Substring(0, 1)
                $fmt = $rest.Substring(1).Trim('(', ')')
            }
        }
        if ($fmt.StartsWith('@')) { $enum = $fmt.TrimStart('@') }
        if ($type -eq 'B') { $bitNames = $fmt }
        $dec = 0; $unit = ''
        if ($enum -eq '') { $dec = Parse-Dec $fmt; $unit = Parse-Unit $fmt }
        $region = 'other'
        if ($pages.ContainsKey('%Parametres') -and $addr -ge $pages['%Parametres'][0] -and $addr -le $pages['%Parametres'][1]) { $region = 'Parametres' }
        elseif ($pages.ContainsKey('%Variables') -and $addr -ge $pages['%Variables'][0] -and $addr -le $pages['%Variables'][1]) { $region = 'Variables' }
        if ($bitIdx -ge 0 -and $region -eq 'other') { $region = 'Variables' }
        $defs.Add([pscustomobject]@{
                Device = $device; Region = $region; AddrHex = ('{0:X5}' -f $addr); AddrDec = $addr
                BitIndex = $bitIdx; Bits = $bits; Type = $type; Format = $fmt; Decimals = $dec
                Unit = $unit; EnumTable = $enum; Name = $name; BitNames = $bitNames; Source = $f.Name
            })
    }
    # pages + the 16-byte blocks needed to cover them
    foreach ($k in $pages.Keys) {
        $s = $pages[$k][0]; $e = $pages[$k][1]
        for ($a = ($s - ($s % 16)); $a -le $e; $a += 16) {
            $blocks.Add([pscustomobject]@{ Device = $device; Page = $k; BlockAddrHex = ('{0:X5}' -f $a) })
        }
    }
}

$defs | Sort-Object Device, AddrDec, BitIndex | Export-Csv (Join-Path $outDir "$OutPrefix-defs.csv") -NoTypeInformation -Encoding UTF8
$enums | Sort-Object Device, Table, Code | Export-Csv (Join-Path $outDir "$OutPrefix-enums.csv") -NoTypeInformation -Encoding UTF8
$blocks | Sort-Object Device, Page, BlockAddrHex | Export-Csv (Join-Path $outDir "$OutPrefix-blocks.csv") -NoTypeInformation -Encoding UTF8
# JSON form, ready to be consumed by a new interface (one object per field)
$defs | Sort-Object Device, AddrDec, BitIndex | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $outDir "$OutPrefix-defs.json") -Encoding UTF8
Write-Output ("OK defs={0} enums={1} blocks={2} files={3}" -f $defs.Count, $enums.Count, $blocks.Count, $files.Count)
