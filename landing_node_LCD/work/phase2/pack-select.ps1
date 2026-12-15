#
#  pack-select.ps1 -- read a PK01/PK02 pack and select objects for a maintenance transfer.
#
#  Phase 2, host side only. The container is unchanged: magic, count, then per object
#  (kind, length, data) with a u16 length in PK01 and a u32 in PK02. Nothing here re-encodes an object.
#
#  Kinds verified against firmware_2/app/store.h:17-22:
#      1 STORE_FONT    + slot 0..2
#      2 STORE_LAYOUT  + design 0..3
#      3 STORE_MAP     (always index 0)
#      4 STORE_SET     (always index 0)
#      5 STORE_ARROW   + arrow 0..2
#      6 STORE_BG      + design 0..3      <- the "pictures"
#
#  Index rule verified against firmware_2/app/proto.c:495-506: the index travels in byte 4 of the object's
#  first DATA frame, i.e. object byte 4, and only for FONT/LAYOUT/ARROW/BG. MAP and SET are always index 0.
#
$script:KIND_NAME = @{ 1 = 'FNT1'; 2 = 'LYT1'; 3 = 'MAP1'; 4 = 'SET1'; 5 = 'ARR1'; 6 = 'BGD1' }

function Get-KindName([int]$Kind) {
    if ($script:KIND_NAME.ContainsKey($Kind)) { return $script:KIND_NAME[$Kind] }
    return "kind$Kind"
}

function Get-ObjectIndex([int]$Kind, [byte[]]$Data) {
    if ($Kind -eq 3 -or $Kind -eq 4) { return 0 }        # MAP1 / SET1 carry no index
    if ($null -ne $Data -and $Data.Length -ge 5) { return [int]$Data[4] }
    return 0
}

function Read-PackObjects {
    param([Parameter(Mandatory)][string]$Path)
    $b = [System.IO.File]::ReadAllBytes($Path)
    if ($b.Length -lt 5) { throw 'pack too short' }
    $magic = [System.Text.Encoding]::ASCII.GetString($b, 0, 4)
    if ($magic -ne 'PK01' -and $magic -ne 'PK02') { throw "not a pack (magic '$magic')" }
    $count = [int]$b[4]
    $list  = New-Object 'System.Collections.Generic.List[object]'
    $p = 5
    for ($i = 0; $i -lt $count; $i++) {
        $kind = [int]$b[$p]
        if ($magic -eq 'PK02') { $len = [int][BitConverter]::ToUInt32($b, $p + 1); $hdr = 5 } else { $len = [int][BitConverter]::ToUInt16($b, $p + 1); $hdr = 3 }
        $data = New-Object 'byte[]' $len
        [Array]::Copy($b, ($p + $hdr), $data, 0, $len)
        $list.Add([pscustomobject]@{
            kind   = $kind
            name   = (Get-KindName $kind)
            index  = (Get-ObjectIndex $kind $data)
            len    = $len
            data   = $data
            offset = $p
        })
        $p = $p + $hdr + $len
    }
    return $list
}

#
#  Selection. Empty $Kinds means "every kind", empty $Indices means "every index".
#  A picture-only update is Select -Kinds 6; a font-only one is Select -Kinds 1.
#
function Select-PackObjects {
    param($Objects, [int[]]$Kinds = @(), [int[]]$Indices = @())
    $out = New-Object 'System.Collections.Generic.List[object]'
    foreach ($o in $Objects) {
        if ($Kinds.Count -gt 0 -and ($Kinds -notcontains $o.kind)) { continue }
        if ($Indices.Count -gt 0 -and ($Indices -notcontains $o.index)) { continue }
        $out.Add($o)
    }
    return $out
}

# Build a PK02 file from a list of @{ kind; data } - used by the tests only.
function New-TestPackFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Items)
    $ms = New-Object System.IO.MemoryStream
    $w  = New-Object System.IO.BinaryWriter($ms)
    $w.Write([System.Text.Encoding]::ASCII.GetBytes('PK02'))
    $w.Write([byte]$Items.Count)
    foreach ($it in $Items) {
        $w.Write([byte]$it.kind)
        $w.Write([uint32]$it.data.Length)
        $w.Write([byte[]]$it.data)
    }
    $w.Flush()
    [System.IO.File]::WriteAllBytes($Path, $ms.ToArray())
    $w.Close(); $ms.Close()
}
