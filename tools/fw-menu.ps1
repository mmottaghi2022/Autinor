#
#  fw-menu.ps1 -- build the board's *menu structure* as data the GUI can serve.
#
#  The LCD of an iCAN shows its parameters as a menu: a label per page entry, an option list
#  for enumerated fields, and a description line. None of that is readable over the serial
#  link (docs\ican-firmware.md §2.1) -- it is assembled from three sources instead, and this
#  script joins them into one JSON document:
#
#    1. the firmware's own parameter table at 0x212D4 (190 records, `tools\fw-nametable.ps1`)
#       -> the *order* the menu uses, plus name, width, bit offset, decimals, engineering
#          limit and unit; it also carries a code list per enum field (string ids that are
#          not resolvable to text yet -- see docs\ican-parameter-map.md §8)
#    2. `iCan.vpc` -> the wire address, the enum table with its option words, the bit names
#    3. the LCD text pool (`tools\fw-menutext.ps1`) -> *candidate* wording per item
#
#  Sections are the firmware's name families in table order (NIVINF, NIVSUP, NIVPRIN ...
#  then ALTITUDES/ZAR*, PORTES_*, PORTE1_*, TRACTION, ...), because the table is already
#  grouped thematically; a single record without a family prefix stays in the open section.
#
#  `cand` is a *hint*, never a claim: candidates are pool strings sharing at least 2 tokens
#  with the field's name / bit names / enum words, highest score first. The mapping from a
#  pool string to a record is not recovered yet, so the GUI labels them as candidates.
#
#      powershell -File tools\fw-menu.ps1
#      -> tools\out\ican-menu.json   (served by tools\icangui-web.ps1 as /api/menu)
#      -> tools\out\ican-menu.md     (same content, readable)
#
param(
    [string] $Nametable = '',
    [string] $Defs      = '',
    [string] $Menutext  = '',
    [string] $OutDir    = '',
    [string] $OutName   = 'ican-menu',
    [int]    $MaxCand   = 3,
    [int]    $MinScore  = 2
)
# Paths from this file's own location (see decode_vpc.ps1): the tree moves between machines.
$toolsOut = Join-Path $PSScriptRoot 'out'
if (-not $Nametable) { $Nametable = Join-Path $toolsOut 'ican-fw-nametable.csv' }
if (-not $Defs)      { $Defs      = Join-Path $toolsOut 'ican-defs.csv' }
if (-not $Menutext)  { $Menutext  = Join-Path $toolsOut 'ican-fw-menutext.csv' }

if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'out' }
foreach ($f in @($Nametable, $Defs, $Menutext)) {
    if (-not (Test-Path -LiteralPath $f)) {
        throw ('missing ' + $f + ' -- run tools\fw-nametable.ps1 / tools\parse_vpc.ps1 / tools\fw-menutext.ps1 first')
    }
}

# ---- inputs ----------------------------------------------------------------
$recs = @(Import-Csv -LiteralPath $Nametable | Sort-Object { [int]$_.Id })
$defRows = @(Import-Csv -LiteralPath $Defs)

$enums = @{}
foreach ($csv in @('ican-enums.csv', 'visupc-enums.csv')) {
    $p = Join-Path $OutDir $csv
    if (-not (Test-Path -LiteralPath $p)) { continue }
    foreach ($row in (Import-Csv -LiteralPath $p)) {
        $k = $row.Table
        if (-not $enums.ContainsKey($k)) { $enums[$k] = New-Object System.Collections.Generic.List[string] }
        if ($enums[$k].Count -lt 40) { $enums[$k].Add($row.Code + '=' + $row.Text) }
    }
}

$defByAddr = @{}
$defByName = @{}
foreach ($d in $defRows) {
    $a = ('0x' + $d.AddrHex.PadLeft(5, '0')).ToLower()
    if (-not $defByAddr.ContainsKey($a)) { $defByAddr[$a] = $d }
    if (-not $defByName.ContainsKey($d.Name)) { $defByName[$d.Name] = $d }
}

$poolU = New-Object System.Collections.Generic.List[object]
foreach ($p in (Import-Csv -LiteralPath $Menutext)) {
    if ($p.Text.Length -lt 4) { continue }
    $poolU.Add([pscustomobject]@{ U = $p.Text.ToUpperInvariant(); Text = $p.Text; Pool = $p.Pool; At = $p.Offset; Kind = $p.Kind })
}

function Get-Tokens([string]$s) {
    $out = @()
    foreach ($w in ($s -split '[^A-Za-z0-9]+')) {
        if ($w.Length -ge 3) { $out += $w.ToUpperInvariant() }
    }
    return $out
}

# ---- sections + items -------------------------------------------------------
$sections = New-Object System.Collections.Generic.List[object]
$cur = $null

foreach ($r in $recs) {
    $name = $r.Name
    $family = ''
    $m = [regex]::Match($name, '^([A-Za-z0-9]+)_')
    if ($m.Success) { $family = $m.Groups[1].Value.ToUpperInvariant() }

    if ($family -and ($null -eq $cur -or $cur.Family -ne $family)) {
        $title = ($family -replace '_', ' ').ToLowerInvariant()
        $title = $title.Substring(0, 1).ToUpperInvariant() + $title.Substring(1)
        $cur = [pscustomobject]@{ Family = $family; Name = $title; Items = New-Object System.Collections.Generic.List[object] }
        $sections.Add($cur)
    }
    if ($null -eq $cur) {
        $cur = [pscustomobject]@{ Family = 'GENERAL'; Name = 'General'; Items = New-Object System.Collections.Generic.List[object] }
        $sections.Add($cur)
    }

    $addr = ('0x' + $r.AddrHex.PadLeft(5, '0')).ToLower()
    $def = $null
    if ($defByAddr.ContainsKey($addr)) { $def = $defByAddr[$addr] }
    if (-not $def -and $r.VpcName) { $def = $defByName[$r.VpcName] }
    if (-not $def -and $name) { $def = $defByName[$name] }

    $opts = ''
    $enumTbl = ''
    if ($def -and $def.EnumTable) {
        $enumTbl = '@' + ($def.EnumTable -replace '^@', '')
        $k = $def.EnumTable -replace '^@', ''
        if ($enums.ContainsKey($k)) { $opts = ($enums[$k] -join ' | ') }
    }
    $bitNames = ''
    if ($def -and $def.BitNames) { $bitNames = $def.BitNames }

    # candidate LCD wording: token overlap with what is known about the field
    $tok = @()
    $tok += Get-Tokens $name
    $tok += Get-Tokens $bitNames
    if ($opts) { $tok += Get-Tokens ($opts -replace '\d+=', ' ') }
    $tok = @($tok | Sort-Object -Unique)

    $cand = New-Object System.Collections.Generic.List[object]
    if ($tok.Count -gt 0) {
        # NOTE: piping an array-of-arrays unrolls it, so the scored items are objects, never
        # tuple arrays (that mistake produced "score":"H","text":"y" garbage in the JSON).
        $scored = New-Object System.Collections.Generic.List[object]
        foreach ($p in $poolU) {
            if ($p.Text.Length -gt 90) { continue }   # a merged run, not one label
            $score = 0
            foreach ($t in $tok) { if ($p.U.Contains($t)) { $score++ } }
            if ($score -ge $MinScore) {
                $scored.Add([pscustomobject]@{ score = $score; text = $p.Text; at = $p.At })
            }
        }
        foreach ($s in @($scored | Sort-Object -Property score -Descending | Select-Object -First $MaxCand)) {
            $cand.Add($s)
        }
    }

    $label = $r.VpcName
    if (-not $label) { $label = $name }
    $isBit = (([int]$r.BitOffset -gt 0) -or ([int]$r.Width -eq 1))
    if ($isBit) {
        # a bit record shares its parent's address: the useful label is the .vpc bit name
        # (PORTES + NCSZ), not the parent name repeated six times
        if ($r.VpcBitName) { $label = $r.VpcBitName } else { $label = $name }
    }
    $defForLabel = $null
    if (-not $isBit -and $label) { $defForLabel = $defByName[$label] }
    if ($isBit) { $opts = ''; $enumTbl = ''; $bitNames = '' }   # the parent already lists them

    $w = 0
    if ($null -ne $defForLabel) { $w = 1 }
    $kind = 'value'
    if ($isBit) { $kind = 'flag' }
    $bits = [int]$r.VpcBits
    if ([int]$r.Width -gt 0) { $bits = [int]$r.Width }

    # @($list) inside a [pscustomobject] literal fails on this PowerShell build
    # ("Argument types do not match"), so the list is flattened into a plain array first.
    $candArr = @()
    foreach ($c in $cand) { $candArr += $c }

    $item = [pscustomobject]@{
        id     = [int]$r.Id
        name   = $name
        label  = $label
        pname  = $r.VpcName
        addr   = $addr
        bits   = $bits
        bit    = [int]$r.BitOffset
        dec    = [int]$r.Decimals
        unit   = $r.Unit
        limit  = $r.Limit
        region = $r.Region
        kind   = $kind
        enum   = $enumTbl
        opts   = $opts
        flags  = $bitNames
        status = $r.Status
        w      = $w
        cand   = $candArr
    }
    $cur.Items.Add($item)
}


# ---- output -----------------------------------------------------------------
$itemCount = 0
$withCand  = 0
foreach ($s in $sections) {
    $itemCount += $s.Items.Count
    foreach ($it in $s.Items) { if ($it.cand.Count -gt 0) { $withCand++ } }
}

$secOut = @()
foreach ($s in $sections) {
    $itemArr = @()
    foreach ($it in $s.Items) { $itemArr += $it }
    $secOut += ,([pscustomobject]@{ family = $s.Family; name = $s.Name; items = $itemArr })
}
$poolOut = @()
foreach ($p in $poolU) {
    $poolOut += ,([pscustomobject]@{ text = $p.Text; pool = $p.Pool; at = $p.At; kind = $p.Kind })
}

$doc = [pscustomobject]@{
    generated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    source    = [pscustomobject]@{
        image = 'ICAN-V4.23 190130 (VERJEN 4.23\iCan.hex)'
        note  = 'menu structure rebuilt from the firmware image + iCan.vpc; the wording column is a candidate hint, not a decoded mapping'
        board = 'the board on the bench reports ICAN-V4.29 191025, so wording may differ'
    }
    counts   = [pscustomobject]@{ sections = $sections.Count; items = $itemCount; withCandidates = $withCand; poolStrings = $poolU.Count }
    sections = $secOut
    textPool = $poolOut
}

$jsonPath = Join-Path $OutDir ($OutName + '.json')
$doc | ConvertTo-Json -Depth 8 -Compress | Set-Content -LiteralPath $jsonPath -Encoding UTF8

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# iCAN LCD menu (rebuilt from the firmware image)')
$md.Add('')
$md.Add('Generated by `tools\fw-menu.ps1`; the GUI serves the same data as `/api/menu`.')
$md.Add('')
$md.Add('| | |')
$md.Add('|---|---|')
$md.Add('| sections | ' + $sections.Count + ' |')
$md.Add('| items | ' + $itemCount + ' |')
$md.Add('| items with candidate wording | ' + $withCand + ' |')
$md.Add('| pool strings | ' + $poolU.Count + ' |')
$md.Add('')
$md.Add('`wording` is a *candidate* (token overlap with the name / bit names / option words),')
$md.Add('not a decoded mapping: the firmware addresses its text by string id and that table is')
$md.Add('not resolved yet. `options` comes from `iCan.vpc`, so it is exact.')
$md.Add('')
foreach ($s in $sections) {
    $md.Add('## ' + $s.Name + '  (`' + $s.Family + '`)')
    $md.Add('')
    $md.Add('| id | label | addr | bits | unit | limit | options / flags | wording (candidate) |')
    $md.Add('|---|---|---|---|---|---|---|---|')
    foreach ($it in $s.Items) {
        $extra = $it.opts
        if (-not $extra) { $extra = $it.flags }
        if ($extra.Length -gt 150) { $extra = $extra.Substring(0, 150) + ' ...' }
        $c = ''
        if ($it.cand.Count -gt 0) { $c = (($it.cand | ForEach-Object { $_.text + ' (' + $_.score + ')' }) -join ' / ') }
        if ($c.Length -gt 120) { $c = $c.Substring(0, 120) + ' ...' }
        $md.Add(('| {0} | `{1}` | {2} | {3} | {4} | {5} | {6} | {7} |' -f $it.id, $it.label, $it.addr, $it.bits, $it.unit, $it.limit, $extra, $c))
    }
    $md.Add('')
}
$mdPath = Join-Path $OutDir ($OutName + '.md')
$md | Set-Content -LiteralPath $mdPath -Encoding UTF8

Write-Output ('sections    : ' + $sections.Count)
Write-Output ('items       : ' + $itemCount + '  (with candidates: ' + $withCand + ')')
Write-Output ('pool strings: ' + $poolU.Count)
Write-Output ('json        : ' + $jsonPath)
Write-Output ('md          : ' + $mdPath)

