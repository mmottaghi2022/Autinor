#
#  faults-i18n.ps1 -- validate and publish the fault-code translation table.
#
#  The vendor data gives the fault codes in FRENCH only: iCan.vpc references @DEFAUT but
#  defines no table, and the 101 words live in the master visupc.vpc ([@Defaut]). English is
#  available inside the firmware image (unmapped) and Farsi nowhere at all -- the board's
#  LANGUE table (0x0003D) only offers the nine Latin languages.
#
#  So the translations are ours, kept as a reviewable data file:
#
#      tools\i18n\ican-faults.csv      Code,FR,EN,FA
#
#  This script is the safety net around it: every code the vendor defines must be present,
#  the FR column must still match the vendor text word for word, and EN/FA must be filled in.
#  Then it publishes the table for the GUI:
#
#      powershell -File tools\faults-i18n.ps1
#      -> tools\out\ican-faults-fr-en-fa.csv   (what icangui-web.ps1 reads)
#      -> tools\out\ican-faults-fr-en-fa.md    (for review / printing)
#
#  Exit code 0 = complete, 1 = gaps or drift (the list is printed).
#
param(
    [string] $Source = '',
    [string] $Vendor = '',
    [string] $OutDir = ''
)

if (-not $Source) { $Source = Join-Path $PSScriptRoot 'i18n\ican-faults.csv' }
if (-not $Vendor) { $Vendor = Join-Path $PSScriptRoot 'out\visupc-enums.csv' }
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'out' }

foreach ($f in @($Source, $Vendor)) {
    if (-not (Test-Path -LiteralPath $f)) { throw ('missing ' + $f) }
}

$vendorMap = @{}
foreach ($e in (Import-Csv -LiteralPath $Vendor)) {
    if ($e.Table -ieq 'Defaut') {
        $c = 0
        if ([int]::TryParse($e.Code, [ref]$c)) { $vendorMap[$c] = $e.Text }
    }
}

$rows = @(Import-Csv -LiteralPath $Source -Encoding UTF8)
$problems = New-Object System.Collections.Generic.List[string]
$out = @()
$seen = @{}

foreach ($r in $rows) {
    $c = 0
    if (-not [int]::TryParse($r.Code, [ref]$c)) { $problems.Add(('bad code field: ' + $r.Code)); continue }
    if ($seen.ContainsKey($c)) { $problems.Add(('duplicate code ' + $c)) }
    $seen[$c] = $true
    if (-not $r.EN) { $problems.Add(('code {0:000}: EN empty' -f $c)) }
    if (-not $r.FA) { $problems.Add(('code {0:000}: FA empty' -f $c)) }
    if ($vendorMap.ContainsKey($c)) {
        if ($r.FR.Trim() -ne ([string]$vendorMap[$c]).Trim()) {
            $problems.Add(('code {0:000}: FR differs from the vendor text' -f $c))
        }
    }
    else {
        $problems.Add(('code {0:000}: not in the vendor @Defaut table' -f $c))
    }
    $out += ,([pscustomobject]@{ Code = ('{0:000}' -f $c); FR = $r.FR; EN = $r.EN; FA = $r.FA })
}

foreach ($c in ($vendorMap.Keys | Sort-Object)) {
    if (-not $seen.ContainsKey($c)) { $problems.Add(('code {0:000}: missing from the translation file (vendor has it)' -f $c)) }
}

$csv = Join-Path $OutDir 'ican-faults-fr-en-fa.csv'
$out | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# iCAN fault codes - FR / EN / FA')
$md.Add('')
$md.Add('FR comes from the vendor table (`visupc.vpc [@Defaut]`); EN and FA are our')
$md.Add('translations in `tools\i18n\ican-faults.csv`, checked by `tools\faults-i18n.ps1`.')
$md.Add('The board itself can only display the languages of `[@LANGUE]` (FR, EN, DE, PL, NL,')
$md.Add('ES, IT, PT, RO) - **Farsi is a GUI-only language**.')
$md.Add('')
$md.Add('| code | FR | EN | FA |')
$md.Add('|---|---|---|---|')
foreach ($r in ($out | Sort-Object { [int]$_.Code })) {
    $md.Add(('| {0} | {1} | {2} | {3} |' -f $r.Code, $r.FR, $r.EN, $r.FA))
}
$mdPath = Join-Path $OutDir 'ican-faults-fr-en-fa.md'
$md | Set-Content -LiteralPath $mdPath -Encoding UTF8

Write-Output ('vendor codes : ' + $vendorMap.Count)
Write-Output ('rows         : ' + $rows.Count)
Write-Output ('csv          : ' + $csv)
Write-Output ('md           : ' + $mdPath)
if ($problems.Count -gt 0) {
    Write-Output ('PROBLEMS     : ' + $problems.Count)
    $problems | ForEach-Object { Write-Output ('  ' + $_) }
    exit 1
}
Write-Output 'ok           : every vendor code has FR + EN + FA, FR matches the vendor text'
exit 0
