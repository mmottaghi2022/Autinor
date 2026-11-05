#
#  menu-i18n.ps1 -- translation table for the whole Menu (LCD) tab, FR / EN / FA.
#
#  The fault words are already translated (tools\i18n\ican-faults.csv). This one covers the
#  rest of the menu: section names, the 190 item labels, the enum option words and the few
#  generic UI strings the tab prints ("max", "flag of", ...).
#
#  The editable source is tools\i18n\ican-menu-fa.csv:
#
#      Kind,Key,FR,EN,FA
#      section,PORTES,Portes,Doors,...
#      label,NIVINF,,
#      option,BOUPAL.001,001=BUS 2B,1 = Bus 2B,...
#      ui,max,,max,...
#
#  Kind=section/label/option/ui, Key is the machine key (never translated), FR/EN/FA the
#  texts. Run without the file and a *skeleton* is written with every key it found and the
#  texts it could fill from the vendor data, so nothing has to be invented by hand.
#
#      powershell -File tools\menu-i18n.ps1            # build skeleton if missing, then report
#      powershell -File tools\menu-i18n.ps1 -Publish   # also write out\ican-menu-fr-en-fa.csv/.md
#
param(
    [string] $Source  = '',
    [string] $MenuJson = '',
    [string] $Defs    = '',
    [string] $Enums   = '',
    [string] $OutDir  = '',
    [switch] $Skeleton,
    [switch] $Publish
)

$root = $PSScriptRoot
if (-not $Source)   { $Source   = Join-Path $root 'i18n\ican-menu-fa.csv' }
if (-not $MenuJson) { $MenuJson = Join-Path $root 'out\ican-menu.json' }
if (-not $Defs)     { $Defs     = Join-Path $root 'out\ican-defs.csv' }
if (-not $Enums)    { $Enums    = Join-Path $root 'out\ican-enums.csv' }
if (-not $OutDir)   { $OutDir   = Join-Path $root 'out' }

foreach ($f in @($MenuJson, $Defs)) { if (-not (Test-Path -LiteralPath $f)) { throw ('missing ' + $f) } }

$menu = [System.IO.File]::ReadAllText($MenuJson) | ConvertFrom-Json
$defRows = @(Import-Csv -LiteralPath $Defs)

$enumText = @{}
if (Test-Path -LiteralPath $Enums) {
    foreach ($e in (Import-Csv -LiteralPath $Enums)) { $enumText[$e.Table + '.' + $e.Code] = $e.Text }
}

# ---- collect every key the tab can print ------------------------------------
$keys = New-Object System.Collections.Generic.List[object]
$seen = @{}
function Add-Key([string]$kind, [string]$key, [string]$fr, [string]$en) {
    $k = $kind + '|' + $key
    if ($seen.ContainsKey($k)) { return }
    $seen[$k] = $true
    $keys.Add([pscustomobject]@{ Kind = $kind; Key = $key; FR = $fr; EN = $en })
}

foreach ($s in $menu.sections) { Add-Key 'section' $s.family '' $s.name }
foreach ($s in $menu.sections) {
    foreach ($it in $s.items) {
        Add-Key 'label' ([string]$it.label) '' ''
        # enum options referenced by this item
        if ($it.enum) {
            $tbl = ([string]$it.enum).TrimStart('@')
            # the fault table is already translated in tools\i18n\ican-faults.csv and the tab
            # renders those words through Get-FaultText, so it is not duplicated here
            if ($tbl -ieq 'DEFAUT') { continue }
            $opts = [string]$it.opts
            foreach ($part in ($opts -split '\s*\|\s*')) {
                if (-not $part) { continue }
                $eq = $part.IndexOf('=')
                if ($eq -lt 1) { continue }
                $code = $part.Substring(0, $eq).Trim()
                $txt = $part.Substring($eq + 1).Trim()
                if (-not $txt) { continue }
                Add-Key 'option' ($tbl + '.' + $code) $txt $txt
            }
        }
    }
}
foreach ($u in @('max', 'flag of', 'no fault', 'wording?', 'level', 'when', 'code', 'wording', 'altitude')) {
    Add-Key 'ui' $u '' $u
}

# ---- skeleton or merge ------------------------------------------------------
if ((-not (Test-Path -LiteralPath $Source)) -or $Skeleton) {
    $dir = Split-Path -Parent $Source
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($k in $keys) {
        $rows.Add([pscustomobject]@{ Kind = $k.Kind; Key = $k.Key; FR = $k.FR; EN = $k.EN; FA = '' })
    }
    $rows | Export-Csv -LiteralPath $Source -NoTypeInformation -Encoding UTF8
    Write-Output ('skeleton written : ' + $Source)
    Write-Output ('keys             : ' + $rows.Count)
    Write-Output ('  section        : ' + @($rows | Where-Object { $_.Kind -eq 'section' }).Count)
    Write-Output ('  label          : ' + @($rows | Where-Object { $_.Kind -eq 'label' }).Count)
    Write-Output ('  option         : ' + @($rows | Where-Object { $_.Kind -eq 'option' }).Count)
    Write-Output ('  ui             : ' + @($rows | Where-Object { $_.Kind -eq 'ui' }).Count)
    return
}

# ---- validate the edited table ---------------------------------------------
$table = @{}
$problems = New-Object System.Collections.Generic.List[string]
foreach ($r in (Import-Csv -LiteralPath $Source -Encoding UTF8)) {
    $table[$r.Kind + '|' + $r.Key] = $r
    if (-not $r.FA) { $problems.Add(('missing FA: {0} {1}' -f $r.Kind, $r.Key)) }
}
foreach ($k in $keys) {
    $id = $k.Kind + '|' + $k.Key
    if (-not $table.ContainsKey($id)) { $problems.Add(('key not in the table: {0} {1}' -f $k.Kind, $k.Key)) }
}

Write-Output ('keys found   : ' + $keys.Count)
Write-Output ('rows in file : ' + $table.Count)
Write-Output ('problems     : ' + $problems.Count)
foreach ($p in ($problems | Select-Object -First 15)) { Write-Output ('  ' + $p) }

if ($Publish) {
    $outRows = New-Object System.Collections.Generic.List[object]
    foreach ($k in $keys) {
        $id = $k.Kind + '|' + $k.Key
        if (-not $table.ContainsKey($id)) { continue }
        $r = $table[$id]
        $outRows.Add([pscustomobject]@{ Kind = $r.Kind; Key = $r.Key; FR = $r.FR; EN = $r.EN; FA = $r.FA })
    }
    $csv = Join-Path $OutDir 'ican-menu-fr-en-fa.csv'
    $outRows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    Write-Output ('published    : ' + $csv)
}
