# name-ram-symbols.ps1 -- make the decompiler export readable by resolving its DAT_ placeholders.
#
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\name-ram-symbols.ps1
#   ... -In tools\out\ghidra\iCan.decompiled.c -Out tools\out\ghidra\iCan.readable.c
#
# Ghidra exports every RAM access as DAT_0000xxxx, where xxxxxxxx is the address of a
# literal-pool slot -- not the address of the variable. The word stored in that slot is
# the real pointer, e.g. the word at 0x8EDC is 0x2000009E, so "DAT_00008edc" means
# "byte at 0x2000009E". This script rewrites
#
#   DAT_00008edc  ->  RAM_0000009E       pool word 0x2000009E  -> RAM block offset 0x9E
#   DAT_00008a9c  ->  0x0A013001        pool word is a plain constant, not a RAM pointer
#
# so the C reads like the listing instead of like the pool table. RAM_xxxxxxxx is the address
# 0x20000000 + 0xXXXXXXXX (the star the decompiler printed is what reads it), and a substitution
# never invents semantics -- it is the pool value plus the ROM-table lookup below -- which is why
# the result can be trusted and regenerated; the RAM map is in docs\ican-core-structure.md.
#
# Name table (second readability step)
# The firmware carries its own parameter descriptor table: 190 records at 0x212D4, an id
# index at 0x22D8C and the name strings at 0x26710 (decoded by tools\fw-nametable.ps1 into
# tools\out\ican-fw-nametable.csv, layout in docs\ican-parameter-map.md 8). A RAM cell is
# emitted under that ROM name instead of RAM_xxxxxxxx when, and only when, the entry is a
# whole-byte field (Width = 8, BitOffset = 0) and no other entry claims the same address --
# then "NIVPRIN" replaces the address 0x20000002 (so *NIVPRIN is that byte), the same
# substitution as before, just with the identifier the ROM itself uses. Bit-field entries
# (e.g. MINUTE 0..5 and HEURE 6..10, both at 0x200008EC) never rename a byte; they only
# annotate the symbols table, because a byte that holds several fields must not be named
# after one of them. Pass -NoNames to get the plain RAM_xxxxxxxx output, or -NameTable <path>
# to read a different descriptor table (a missing table is an error, not a silent fallback).
#
# Inputs : tools\out\ican-fw.literals.csv (CodeAddr,Reg,PoolAddr,Value,Kind,String)
#          the export produced by export-decomp.ps1
#          tools\out\ican-fw-nametable.csv (optional ROM name/limit table)
# Outputs: <Out> (readable C) and <Out>.symbols.csv (slot, pool value, replacement, uses)
[CmdletBinding()]
param(
    [string]$In = 'D:\Projects\Autinor\tools\out\ghidra\iCan.decompiled.c',
    [string]$Out = 'D:\Projects\Autinor\tools\out\ghidra\iCan.readable.c',
    [string]$Literals = 'D:\Projects\Autinor\tools\out\ican-fw.literals.csv',
    [string]$NameTable = 'D:\Projects\Autinor\tools\out\ican-fw-nametable.csv',
    [switch]$NoNames
)

$ErrorActionPreference = 'Stop'
if ($NoNames) { $NameTable = '' }
foreach ($p in @($In, $Literals)) { if (-not (Test-Path $p)) { throw "missing $p" } }
if ($NameTable) { if (-not (Test-Path $NameTable)) { throw "missing $NameTable" } }

# --- pool address -> value (first loader wins: the same slot is often loaded twice) ---
$pool = @{}
Import-Csv $Literals | ForEach-Object {
    $k = $_.PoolAddr.ToLower()
    if (-not $pool.ContainsKey($k)) { $pool[$k] = $_.Value }
}

$text   = Get-Content $In -Raw -Encoding UTF8
$unique = [regex]::Matches($text, 'DAT_[0-9a-f]{8}') |
          ForEach-Object { $_.Value } | Sort-Object -Unique

# --- ROM name table: RAM address -> whole-byte name, plus bit-field annotations ---------
# A RAM cell may only take a name when the entry is the whole byte (Width 8 / BitOffset 0),
# the name is a valid C identifier and no other entry claims the same address; a byte that
# packs several fields (DATEHEURE/MINUTE/HEURE/... at 0x200008EC) keeps its RAM_ name and is
# only described in the symbols table. Case is preserved as stored: the ROM table itself
# holds Fault, Pos, Porte1 and Def next to NIVPRIN, so normalising it would invent names.
$named    = @{}   # 0x2000xxxx -> NAME
$bitfield = @{}   # 0x2000xxxx -> 'MINUTE 0..5, HEURE 6..10, ...'
$reserved = @('auto','bool','break','byte','case','char','const','continue','default','do',
              'double','else','enum','extern','float','for','goto','if','inline','int','long',
              'register','restrict','return','short','signed','sizeof','static','struct',
              'switch','typedef','union','unsigned','void','volatile','while',
              'undefined1','undefined2','undefined4','undefined8','unaff_lr','code')
if ($NameTable) {
    $fields = @{}
    Import-Csv $NameTable | ForEach-Object {
        $k = $_.RamAddr.ToLower()
        if (-not $fields.ContainsKey($k)) { $fields[$k] = @() }
        $fields[$k] += $_
    }
    $code = [regex]::Replace($text, '(?s)/\*.*?\*/', ' ')
    $code = [regex]::Replace($code, '(?m)//.*$', ' ')
    $inUse = @{}
    foreach ($m in [regex]::Matches($code, '[A-Za-z_][A-Za-z0-9_]*')) { $inUse[$m.Value] = 1 }

    foreach ($k in $fields.Keys) {
        $set = @($fields[$k])
        $desc = @($set | ForEach-Object {
            if ($_.BitOffset -eq '0') { '{0} 0..{1}' -f $_.Name, ([int]$_.Width - 1) }
            else { '{0} {1}..{2}' -f $_.Name, $_.BitOffset, ([int]$_.BitOffset + [int]$_.Width - 1) }
        }) -join ', '
        if ($desc.Length -gt 90) { $desc = $desc.Substring(0, 87) + '...' }
        $whole = ($set.Count -eq 1) -and $set[0].Width -eq '8' -and $set[0].BitOffset -eq '0'
        if ($whole -and $set[0].Name -cmatch '^[A-Za-z][A-Za-z0-9_]{1,30}$' -and
            $reserved -notcontains $set[0].Name -and -not $inUse.ContainsKey($set[0].Name)) {
            $named[$k] = $set[0].Name
        } else {
            $bitfield[$k] = $desc
        }
    }
}

$repl = @{}
$rows = @()
foreach ($n in $unique) {
    $slot = '0x' + ([Convert]::ToInt64($n.Substring(4), 16).ToString('x'))
    $v    = $pool[$slot]
    if (-not $v) {
        $rows += [pscustomobject]@{ Symbol = $n; PoolSlot = $slot; Value = ''; BehavesAs = 'unresolved (no literal load)'; Uses = 0 }
        continue
    }
    $num = [Convert]::ToUInt64($v, 16)
    if ($num -ge 0x20000000 -and $num -le 0x2000FFFF) {
        $ramKey = '0x' + $num.ToString('x8')
        if ($named.ContainsKey($ramKey)) {
            $repl[$n] = $named[$ramKey]
            $kind = 'RAM (named: {0})' -f $named[$ramKey]
        } else {
            $repl[$n] = 'RAM_' + ($num - 0x20000000).ToString('x8').ToUpper()
            if ($bitfield.ContainsKey($ramKey)) {
                $kind = 'RAM (bitfields: {0})' -f $bitfield[$ramKey]
            } else {
                $kind = 'RAM (0x20000000 + offset)'
            }
        }
    } else {
        $repl[$n] = '0x' + $num.ToString('X8')
        $kind = 'constant'
    }
    $rows += [pscustomobject]@{ Symbol = $n; PoolSlot = $slot; Value = $v; BehavesAs = $kind; Uses = 0 }
}

# --- rewrite ---------------------------------------------------------------------------
$rx = [regex]'DAT_[0-9a-f]{8}'
$evaluator = [System.Text.RegularExpressions.MatchEvaluator]{
    param($m)
    $r = $repl[$m.Value]
    if ($r) { $r } else { $m.Value }
}
$body = $rx.Replace($text, $evaluator)

# --- use counts from the rewritten text ------------------------------------------------
$counts = @{}
$watch  = @{}
foreach ($tok in $repl.Values) { $watch[$tok] = 1 }
# count references in code only: the exported file carries prose comments that mention
# parameter names (e.g. "reads PASBANDE/NIVPRIN"), which are not uses of the cell
$countSrc = [regex]::Replace($body, '(?s)/\*.*?\*/', ' ')
$countSrc = [regex]::Replace($countSrc, '(?m)//.*$', ' ')
foreach ($m in [regex]::Matches($countSrc, 'RAM_[0-9A-F]{8}|0x[0-9A-F]{8}|[A-Za-z][A-Za-z0-9_]{1,}')) {
    if ($watch.ContainsKey($m.Value)) { $counts[$m.Value] = 1 + [int]$counts[$m.Value] }
}
foreach ($r in $rows) {
    if ($repl.ContainsKey($r.Symbol)) { $r.Uses = [int]$counts[$repl[$r.Symbol]] }
}

$bannerLines = @(
    "/* readability pass: name-ram-symbols.ps1 (Ghidra output unchanged, only the pool",
    " * indirection resolved). RAM_xxxxxxxx = the address 0x20000000 + 0xXXXXXXXX, so the star",
    " * the decompiler already prints reads it; a plain 0x........ was a pool constant. Every",
    " * slot: <file>.symbols.csv."
)
if ($named.Count -gt 0) {
    $bannerLines += @(
        " * Where the ROM's own descriptor table (0x212D4 -> ..\..\out\ican-fw-nametable.csv)",
        " * names a cell's whole byte, that name replaces the address -- *NIVPRIN is the byte",
        " * at 0x20000002, *NBNIV the one at 0x20000000                                     */"
    )
} else {
    $bannerLines += " * ROM names not applied (-NoNames).                                              */"
}
$banner = ($bannerLines + "") -join "`n"

[IO.File]::WriteAllText($Out, $banner + $body, (New-Object Text.UTF8Encoding($false)))
$rows | Sort-Object PoolSlot | Export-Csv -Path ($Out + '.symbols.csv') -NoTypeInformation -Encoding UTF8

$left = ([regex]::Matches($body, 'DAT_[0-9a-f]{8}')).Count
$applied = @($repl.Values | Where-Object { $named.ContainsValue($_) } | Sort-Object -Unique).Count
Write-Host ("symbols  : {0} distinct, {1} resolved" -f $unique.Count, $repl.Count)
Write-Host ("named    : {0} ROM names available, {1} RAM cell(s) renamed, {2} bit-field address(es) annotated" -f $named.Count, $applied, $bitfield.Count)
Write-Host ("rewrote  : {0} occurrences, {1} left as DAT_ (unresolved)" -f ([regex]::Matches($body, 'RAM_[0-9A-F]{8}|0x[0-9A-F]{8}')).Count, $left)
Write-Host ("output   : {0}" -f $Out)
Write-Host ("table    : {0}.symbols.csv" -f $Out)
