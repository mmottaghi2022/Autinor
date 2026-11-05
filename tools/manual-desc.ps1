#
#  manual-desc.ps1 -- short descriptions for parameter/signal names, taken from the vendor
#  manual text produced by tools\pdftext2.ps1.
#
#  The manual writes its signal and parameter definitions as one-liners of the shape
#
#      MHS: out of service mode input.
#      FCH: Top limit switch (safety lane) input.
#      Zone: Input from N57 board Door zone control.
#
#  which is exactly the "short description" the GUI wants next to a value. This script
#  harvests those pairs (several separator shapes) and publishes them keyed by UPPERCASE
#  name, so a parameter, a bit name or an enum option can be looked up directly.
#
#  Sources, in order of preference (the first file that exists wins for a given name):
#      tools\out\ican-manual-gb.txt   (tools\pdftext2.ps1 on MNUAL PDF\ICAN\iCan export V1.0-GB)
#      tools\out\ican-manual-fr.txt   (same, French manual, if it was extracted)
#
#      powershell -File tools\manual-desc.ps1
#      -> tools\out\ican-manual-desc.csv   Name,Description,Source
#
param(
    [string[]] $Sources = @(),
    [string] $OutDir = '',
    [int]    $MinLen = 8,
    [int]    $MaxLen = 160
)

if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'out' }
if (-not $Sources -or $Sources.Count -eq 0) {
    $Sources = @(
        (Join-Path $OutDir 'ican-manual-gb.txt'),
        (Join-Path $OutDir 'ican-manual-fr.txt')
    )
}

$map = @{}
foreach ($src in $Sources) {
    if (-not (Test-Path -LiteralPath $src)) { continue }
    $srcName = Split-Path -Leaf $src
    foreach ($line in [System.IO.File]::ReadAllLines($src)) {
        $t = $line.Trim()
        if ($t.Length -lt ($MinLen + 4)) { continue }
        # "NAME: description" / "NAME = description" -- the ':' form dominates this manual.
        # '-' is NOT a separator: the manual has names like O03-1 and RL/RG.
        $m = [regex]::Match($t, '^([A-Za-z][A-Za-z0-9/_.\-]{0,14})\s*[:=]\s*(.{6,' + $MaxLen + '})$')
        if (-not $m.Success) { continue }
        $name = $m.Groups[1].Value
        $desc = $m.Groups[2].Value.Trim()
        # drop the page-number tail the extractor leaves behind ("... input. 6")
        $desc = ($desc -replace '\s+\d{1,3}$', '').Trim()
        if ($desc.Length -lt $MinLen) { continue }
        if ($desc -match '^[\d\s.,;:]+$') { continue }
        if (([regex]::Matches($desc, '[A-Za-z]')).Count -lt 5) { continue }
        if (($desc -split ' ').Count -lt 2) { continue }
        $key = $name.ToUpperInvariant()
        if (-not $map.ContainsKey($key)) {
            $map[$key] = [pscustomobject]@{ Name = $name; Description = $desc; Source = $srcName }
        }
    }
}

$rows = @()
foreach ($k in ($map.Keys | Sort-Object)) { $rows += ,$map[$k] }
$csv = Join-Path $OutDir 'ican-manual-desc.csv'
$rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8

Write-Output ('descriptions : ' + $rows.Count)
Write-Output ('csv          : ' + $csv)
foreach ($r in ($rows | Select-Object -First 8)) { Write-Output ('  ' + $r.Name + ' -> ' + $r.Description) }
if ($rows.Count -eq 0) { exit 1 }
exit 0
