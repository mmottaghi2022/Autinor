param(
    [string]$Bin     = '',
    [string]$DefsCsv = '',
    [string]$OutCsv  = '',
    [string]$OutMd   = ''
)
# Paths from this file's own location (see decode_vpc.ps1): the tree moves between machines.
$outDir = Join-Path $PSScriptRoot 'out'
if (-not $Bin)     { $Bin     = Join-Path $outDir 'ican-fw.bin' }
if (-not $DefsCsv) { $DefsCsv = Join-Path $outDir 'ican-defs.csv' }
if (-not $OutCsv)  { $OutCsv  = Join-Path $outDir 'ican-fw-nametable.csv' }
if (-not $OutMd)   { $OutMd   = Join-Path $outDir 'ican-fw-nametable.md' }

# Decode the parameter-descriptor table the iCAN firmware carries in ROM and match it
# against the names/addresses of a VisuPC .vpc device file.
#
#   0x212D4   190 records x 0x24 bytes          name + RAM address + field layout
#   0x22D8C   190 x uint32 -> record address    1-based id index (id 1 = record 0)
#   0x1E87E   code: id -> record -> value       `sub_1E87E(id, elem)` accessor
#   0x1E8AC   code: RAM address -> id           scan bound `cmp #0xBE` = 190
#
# One record, 9 words (all little-endian):
#   +0x00  char*   name
#   +0x04  uint32  RAM address (0x20000000 + .vpc address)
#   +0x08  uint32  kind: 0 plain, 1, 2 = has code list, 5 = scaled
#   +0x0C  uint32  pointer to a code list (small 32-bit ints), 0 when kind = 0
#   +0x10  uint32  flags (0x80000000 marks the live display values)
#   +0x14  uint32  limit: engineering maximum (500 => 5.00 for PASBANDE)
#   +0x18  byte0 width, byte1 bit offset, byte2 decimals, byte3 flags
#   +0x1C  uint32  element bit width, used as the stride of an array field
#   +0x20  char*   unit string ("" when none)
#
# The three layout bytes are read by the accessor as ldrb [rec,#0x18] (width),
# ldrb [rec,#0x19] (bit offset) and ldrb [rec,#0x1c] >> 3 (stride in bytes).

$b = [System.IO.File]::ReadAllBytes($Bin)

function Get-Str([uint32]$addr) {
    # NUL-terminated ASCII at a ROM address, '' when the pointer is not in the string area
    if ($addr -lt 0x26000 -or $addr -ge 0x28000) { return '' }
    $e = [int]$addr
    $s = ''
    while ($b[$e] -ne 0 -and $e -lt 0x28000) { $s += [char]$b[$e]; $e++ }
    return $s
}

function Get-U32([int]$off) { return [BitConverter]::ToUInt32($b, $off) }

# ---- records ------------------------------------------------------------------
$recBase = 0x212D4
$recSize = 0x24
$recs = New-Object System.Collections.Generic.List[object]
$o = $recBase
while ($true) {
    $namePtr = Get-U32 $o
    $ram     = Get-U32 ($o + 4)
    # a record is valid while the name points into the string area and the address
    # sits in the %Parametres / %Variables window
    if ($namePtr -lt 0x26000 -or $namePtr -ge 0x28000) { break }
    if ($ram -lt 0x20000000 -or $ram -gt 0x20002000) { break }
    $recs.Add([pscustomobject]@{
        Id       = $recs.Count + 1
        RecAddr  = $o
        Name     = (Get-Str $namePtr)
        Offset   = [int]($ram - 0x20000000)
        Width    = [int]$b[$o + 0x18]
        BitOff   = [int]$b[$o + 0x19]
        Decimals = [int]$b[$o + 0x1A]
        Flags    = [int]$b[$o + 0x1B]
        Limit    = (Get-U32 ($o + 0x14))
        Flag10   = (Get-U32 ($o + 0x10))
        ElemBits = (Get-U32 ($o + 0x1C))
        Kind     = (Get-U32 ($o + 0x08))
        CodeList = (Get-U32 ($o + 0x0C))
        Unit     = (Get-Str (Get-U32 ($o + 0x20)))
    })
    $o += $recSize
}
$count = $recs.Count

# the id index at 0x22D8C must hold exactly one pointer per record
$idxBase = $recBase + $count * $recSize
$idxCount = 0
while ($true) {
    $v = Get-U32 ($idxBase + 4 * $idxCount)
    if ($v -lt $recBase -or $v -ge ($recBase + $count * $recSize)) { break }
    $idxCount++
}


# ---- join against the .vpc definitions ----------------------------------------
$byAddr = @{}
$byName = @{}
$defRows = New-Object System.Collections.Generic.List[object]
if (Test-Path $DefsCsv) {
    foreach ($d in (Import-Csv $DefsCsv)) {
        if ($d.BitIndex -ne '-1') { continue }            # bit sub-fields are covered by their parent
        $defRows.Add($d)
        if (-not $byAddr.ContainsKey($d.AddrHex.ToLower())) { $byAddr[$d.AddrHex.ToLower()] = New-Object System.Collections.Generic.List[object] }
        $byAddr[$d.AddrHex.ToLower()].Add($d)
        if (-not $byName.ContainsKey($d.Name)) { $byName[$d.Name] = New-Object System.Collections.Generic.List[object] }
        $byName[$d.Name].Add($d)
    }
}

function Get-Region([int]$off) {
    if ($off -lt 0x400) { return 'Parametres' }
    if ($off -ge 0x800 -and $off -lt 0x1C00) { return 'Variables' }
    return 'undeclared'
}

$rows = New-Object System.Collections.Generic.List[object]
foreach ($r in $recs) {
    $addrHex = '{0:x5}' -f $r.Offset
    $region  = Get-Region $r.Offset
    $status  = 'fw-only'
    $vpcAddr = ''
    $vpcName = ''
    $vpcBits = ''
    $vpcFmt  = ''
    $vpcBit  = ''
    $hit     = $null
    # a record whose width is 1, or which sits at a bit offset, is one bit of the
    # field at the same address; the .vpc lists those names in B(...), LSB first
    $parent = $null
    if ($byAddr.ContainsKey($addrHex)) { $parent = $byAddr[$addrHex] | Select-Object -First 1 }
    if ($parent -and $parent.BitNames) {
        $bitNames = @($parent.BitNames.Split(','))
        [array]::Reverse($bitNames)
        if ($r.BitOff -lt $bitNames.Count) { $vpcBit = $bitNames[$r.BitOff].Trim() }
    }
    if ($byName.ContainsKey($r.Name)) {
        $hit = $byName[$r.Name] | Where-Object { $_.AddrHex.ToLower() -eq $addrHex } | Select-Object -First 1
        if ($hit) {
            $status = 'match'
        } else {
            $status = 'addr-mismatch'
            $hit = $byName[$r.Name] | Select-Object -First 1
        }
    } elseif ($parent) {
        if ($vpcBit -and $r.Name.ToUpper().EndsWith($vpcBit.ToUpper())) {
            $status = 'bit-match'
        } else {
            $status = 'addr-only'
        }
        $hit = $parent
    }
    if ($hit) {
        $vpcAddr = $hit.AddrHex.ToLower(); $vpcName = $hit.Name
        $vpcBits = $hit.Bits; $vpcFmt = $hit.Type + $(if ($hit.Format) { '(' + $hit.Format + ')' } else { '' })
    }
    $rows.Add([pscustomobject]@{
        Id         = $r.Id
        RecordAddr = ('0x{0:x5}' -f $r.RecAddr)
        Name       = $r.Name
        AddrHex    = $addrHex
        RamAddr    = ('0x{0:x8}' -f (0x20000000 + $r.Offset))
        Region     = $region
        Width      = $r.Width
        BitOffset  = $r.BitOff
        Decimals   = $r.Decimals
        Flags      = $r.Flags
        Limit      = $r.Limit
        ElemBits   = $r.ElemBits
        Kind       = $r.Kind
        Unit       = $r.Unit
        VpcName    = $vpcName
        VpcBits    = $vpcBits
        VpcFormat  = $vpcFmt
        VpcBitName = $vpcBit
        Status     = $status
    })
}

$rows | Export-Csv -Path $OutCsv -NoTypeInformation -Encoding UTF8

# ---- coverage ----------------------------------------------------------------
$matched  = ($rows | Where-Object { $_.Status -eq 'match' }).Count
$bitMatch = ($rows | Where-Object { $_.Status -eq 'bit-match' }).Count
$addrDiff = @($rows | Where-Object { $_.Status -eq 'addr-mismatch' })
$nameDiff = @($rows | Where-Object { $_.Status -eq 'addr-only' })
$fwOnly   = @($rows | Where-Object { $_.Status -eq 'fw-only' })
$fwAddr   = @{}
foreach ($r in $rows) { $fwAddr[$r.AddrHex] = $true }
$vpcOnly  = @($defRows | Where-Object { -not $fwAddr.ContainsKey($_.AddrHex.ToLower()) })

$md = New-Object System.Collections.Generic.List[string]
$md.Add('# iCAN firmware parameter table vs `iCan.vpc`')
$md.Add('')
$md.Add('Generated by `tools\fw-nametable.ps1` - do not edit, regenerate.')
$md.Add('')
$md.Add('| | count |')
$md.Add('|---|---|')
$md.Add('| records in the ROM table (`0x212D4`) | ' + $count + ' |')
$md.Add('| id index entries (`0x22D8C`) | ' + $idxCount + ' |')
$md.Add('| name **and** address agree with `iCan.vpc` | ' + $matched + ' |')
$md.Add('| name is a `B(...)` bit of the `.vpc` field at that address | ' + $bitMatch + ' |')
$md.Add('| name agrees, address differs | ' + $addrDiff.Count + ' |')
$md.Add('| address is declared by `iCan.vpc`, under a different name | ' + $nameDiff.Count + ' |')
$md.Add('| firmware only (not in `iCan.vpc`) | ' + $fwOnly.Count + ' |')
$md.Add('| `iCan.vpc` fields with no ROM record | ' + $vpcOnly.Count + ' |')
$md.Add('')
$md.Add('`iCan.vpc` declares ' + $defRows.Count + ' fields (`B(...)` bits excluded); ' +
        ($defRows.Count - $vpcOnly.Count) + ' of them share an address with a ROM record.')
$md.Add('')
$md.Add('The `bit-match` rows are the firmware spelling of a `.vpc` bit:')
$md.Add('`PORTES` + `B(DSERVSEL,...)` becomes `PORTES_OPTION_DSERVSEL`, `CABINE1` becomes')
$md.Add('`PORTE1_CABINE`, and so on. The last column of the table gives the `.vpc` bit name')
$md.Add('that the firmware suffix was checked against.')
$md.Add('')
$md.Add('RAM address = `0x20000000 + <vpc address>` for `%Parametres` and `%Variables` alike,')
$md.Add('so a literal in the decompile identifies its field directly.')
$md.Add('')
$md.Add('| id | record | name | addr | RAM | region | w | bit | dec | limit | unit | vpc | bit | status |')
$md.Add('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|')
foreach ($r in ($rows | Sort-Object { [Convert]::ToInt32($_.AddrHex, 16) })) {
    $md.Add(('| {0} | {1} | `{2}` | {3} | {4} | {5} | {6} | {7} | {8} | {9} | {10} | {11} | {12} | {13} |' -f `
        $r.Id, $r.RecordAddr, $r.Name, $r.AddrHex, $r.RamAddr, $r.Region, $r.Width, $r.BitOffset,
        $r.Decimals, $r.Limit, $r.Unit, $r.VpcName, $r.VpcBitName, $r.Status))
}
if ($vpcOnly.Count -gt 0) {
    $md.Add('')
    $md.Add('## `iCan.vpc` fields with no ROM record')
    $md.Add('')
    $md.Add('| addr | name | bits | type |')
    $md.Add('|---|---|---|---|')
    foreach ($d in ($vpcOnly | Sort-Object { [Convert]::ToInt32($_.AddrHex, 16) })) {
        $md.Add(('| {0} | `{1}` | {2} | {3} |' -f $d.AddrHex, $d.Name, $d.Bits, $d.Type))
    }
}
Set-Content -Path $OutMd -Value $md -Encoding UTF8

Write-Output ('records=' + $count + ' index=' + $idxCount + ' match=' + $matched + ' bit-match=' + $bitMatch +
              ' addr-only=' + $nameDiff.Count + ' addr-mismatch=' + $addrDiff.Count +
              ' fw-only=' + $fwOnly.Count + ' vpc-only=' + $vpcOnly.Count)
