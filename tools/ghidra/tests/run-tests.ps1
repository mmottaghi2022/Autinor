# run-tests.ps1 -- self-check for the Ghidra tooling. Needs neither Ghidra nor the firmware
# image: the naming pass is exercised on tests\fixture.decompiled.c against the tracked
# inputs (..\..\out\ican-fw.literals.csv, ..\..\out\ican-fw-nametable.csv).
#
#   pwsh -NoProfile -File tools/ghidra/tests/run-tests.ps1      # CI, or PowerShell 5.1 locally
#
# Checks
#   1. the naming pass classifies every kind of pool slot correctly
#        whole-byte cell -> the ROM's own name        (0x14D58 -> NBNIV)
#        packed byte     -> RAM_xxxxxxxx + annotation (0x151B8 -> RAM_000008EC)
#        plain constant  -> inlined literal           (0x00140 -> 0x00026FEC)
#   2. use counts ignore comments (the fixture's prose mentions NBNIV, the code uses it 3x)
#   3. -NoNames reproduces the address form and says so in the banner
#   4. mapping the names back reproduces the -NoNames output exactly (nothing else moved)
#   5. every tools\*.ps1 parses, and the three CSV inputs keep their documented first column
#
# Exit code 0 = all checks passed, 1 = at least one failed.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------------ helpers ---------------
$root = $PSScriptRoot
while ($root -and -not (Test-Path (Join-Path $root 'docs'))) { $root = Split-Path $root }
if (-not $root) { throw "cannot locate the repo root above $PSScriptRoot" }

$pass = 0
$fail = 0
function Check([bool]$Ok, [string]$What) {
    if ($Ok) { $script:pass++; Write-Host ('  ok    ' + $What) }
    else { $script:fail++; Write-Host ('  FAIL  ' + $What) -ForegroundColor Red }
}

# strip comments the same way name-ram-symbols.ps1 counts uses, so prose never satisfies a
# check that is meant to be about code
function CodeOnly([string]$Text) {
    $t = [regex]::Replace($Text, '(?s)/\*.*?\*/', ' ')
    [regex]::Replace($t, '(?m)//.*$', ' ')
}

function Has([string]$Text, [string]$Ident) {
    [regex]::IsMatch($Text, '(?<![A-Za-z0-9_])' + [regex]::Escape($Ident) + '(?![A-Za-z0-9_])')
}

$tools   = Join-Path $root 'tools'
$ghidra  = Join-Path $tools 'ghidra'
$outDir  = Join-Path $tools 'out'
$script  = Join-Path $ghidra 'name-ram-symbols.ps1'
$fixture = Join-Path (Join-Path $ghidra 'tests') 'fixture.decompiled.c'
$lit     = Join-Path $outDir 'ican-fw.literals.csv'
$nt      = Join-Path $outDir 'ican-fw-nametable.csv'

'tracked inputs'
$missing = @(@($fixture, $lit, $nt, $script) | Where-Object { -not (Test-Path $_) })
Check ($missing.Count -eq 0) 'fixture + name table + literals + script are present'
if ($missing.Count -ne 0) {
    $missing | ForEach-Object { Write-Host ('        missing ' + $_) }
    exit 1
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('ican-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null

try {
    # ---------------------------------------------------------------- named pass ----------
    'naming pass (ROM names applied)'
    $outNamed = Join-Path $tmp 'fixture.named.c'
    $ran = $true
    try { & $script -In $fixture -Out $outNamed -Literals $lit -NameTable $nt | Out-Null }
    catch { $ran = $false; Write-Host ('        ' + $_.Exception.Message) }
    Check $ran 'name-ram-symbols.ps1 completed'

    if ($ran) {
        $named = [IO.File]::ReadAllText($outNamed)
        $code  = CodeOnly $named
        $sym   = Import-Csv ($outNamed + '.symbols.csv')

        Check (-not [regex]::IsMatch($code, 'DAT_[0-9a-f]{8}')) 'no DAT_ placeholder survives'
        Check (Has $code '*NBNIV') 'whole-byte cell 0x20000000 is printed as *NBNIV'
        Check (Has $code '*Def') 'whole-byte cell 0x20000800 is printed as *Def'
        Check (Has $code 'RAM_000008EC') 'packed byte 0x200008EC keeps the address form'
        Check (-not (Has $code 'DATEHEURE')) 'packed byte is not named after one of its fields'
        Check (Has $code '0x00026FEC') 'non-RAM pool slot is inlined as a literal'
        Check ($named -match 'ican-fw-nametable\.csv') 'banner cites the ROM name table'

        $row = $sym | Where-Object { $_.Symbol -eq 'DAT_00014d58' }
        Check ($row.BehavesAs -eq 'RAM (named: NBNIV)') 'symbols table records the ROM name'
        Check ([int]$row.Uses -eq 4) 'use count for NBNIV is 4 (the comment does not count)'
        $rowDef = $sym | Where-Object { $_.Symbol -eq 'DAT_00014d34' }
        Check ([int]$rowDef.Uses -eq 1) 'use count for Def is 1'
        $rowPacked = $sym | Where-Object { $_.Symbol -eq 'DAT_000151b8' }
        Check ($rowPacked.BehavesAs -like 'RAM (bitfields:*DATEHEURE*') 'packed byte is annotated in the symbols table'
        $rowConst = $sym | Where-Object { $_.Symbol -eq 'DAT_00000140' }
        Check ($rowConst.BehavesAs -eq 'constant') 'plain pool slot is classified as a constant'

        # ------------------------------------------------------------ plain pass ----------
        'naming pass (-NoNames)'
        $outPlain = Join-Path $tmp 'fixture.plain.c'
        & $script -In $fixture -Out $outPlain -Literals $lit -NoNames | Out-Null
        $plain = [IO.File]::ReadAllText($outPlain)
        $pcode = CodeOnly $plain

        Check (Has $pcode 'RAM_00000000') '-NoNames keeps RAM_00000000 for 0x20000000'
        Check (Has $pcode 'RAM_00000800') '-NoNames keeps RAM_00000800 for 0x20000800'
        Check (-not (Has $pcode 'NBNIV')) '-NoNames applies no ROM names'
        Check ($plain -match 'ROM names not applied') '-NoNames banner says names were not applied'

        # ------------------------------------------------------- round trip --------------
        'round trip'
        $pairs = @($sym | Where-Object { $_.BehavesAs -like 'RAM (named: *' } | ForEach-Object {
            $num = [Convert]::ToUInt64(($_.Value -replace '^0x', ''), 16)
            [pscustomobject]@{
                Name = ($_.BehavesAs -replace '^RAM \(named: (.*)\)$', '$1')
                Ram  = 'RAM_' + ($num - 0x20000000).ToString('x8').ToUpper()
            }
        })
        Check ($pairs.Count -eq 2) 'fixture exercises exactly 2 renamed cells'
        $rev = $code
        foreach ($p in $pairs) {
            $rev = [regex]::Replace($rev, '(?<![A-Za-z0-9_])' + [regex]::Escape($p.Name) + '(?![A-Za-z0-9_])', $p.Ram)
        }
        Check ($rev -ceq $pcode) 'names mapped back == -NoNames output (no other edit happened)'
    }
}
finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

# -------------------------------------------------------------------- syntax -------------
'powershell syntax'
$scripts = @(Get-ChildItem -Path $tools -Filter *.ps1 -Recurse -File |
             Where-Object { $_.FullName -notmatch '[\\/](can|out)[\\/]' } |
             Sort-Object FullName)
Check ($scripts.Count -gt 0) 'found scripts to parse'
foreach ($s in $scripts) {
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    $rel = $s.FullName.Substring($root.Length + 1)
    if (@($errors).Count -eq 0) { $script:pass++; Write-Host ('  ok    parses: ' + $rel) }
    else {
        $script:fail++
        Write-Host ('  FAIL  parses: ' + $rel) -ForegroundColor Red
        $errors | ForEach-Object { Write-Host ('        line ' + $_.Extent.StartLineNumber + ': ' + $_.Message) }
    }
}

# -------------------------------------------------------------------- csv ---------------
'csv inputs'
foreach ($pair in @(@('ican-fw.literals.csv', 'CodeAddr'), @('ican-fw-nametable.csv', 'Id'), @('ican-fw.named.csv', 'Addr'))) {
    $p = Join-Path $outDir $pair[0]
    if (-not (Test-Path $p)) { Check $false ($pair[0] + ' is present'); continue }
    $head = ((Get-Content $p -TotalCount 1) -replace '"', '').Split(',')[0]
    Check ($head -eq $pair[1]) ($pair[0] + ' header starts with ' + $pair[1])
}

''
'{0} check(s), {1} failed' -f ($pass + $fail), $fail
if ($fail -gt 0) { exit 1 }

