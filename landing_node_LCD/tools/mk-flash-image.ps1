#
#  mk-flash-image.ps1 -- merge the bootloader and the application into ONE Intel-HEX image.
#
#  The node's flash is split (docs\lcd-node-flashing.md): bootloader at 0x08000000 (8 KB), the
#  application at 0x08002000. The ST ROM loader writes a single binary at 0x08000000, so the two have
#  to be joined first - which is what this tool does.
#
#      powershell -File tools\mk-flash-image.ps1 -Boot firmware\boot\out\boot.hex `
#                 -App firmware\app\out\lcdnode.hex `
#                 -Out firmware\out\lcdnode-full-v2.3.hex -Bin firmware\out\lcdnode-full-v2.3.bin
#
#  The output name carries the version on purpose: the file that goes on a node has to be identifiable
#  on a bench at a glance (V2.1 = the build with the Mini-USB CDC port, docs\lcd-node-v2.1-milestone.md).
#  Since V2.3 nobody types that name: firmware\app\build.ps1 reads APP_VERSION_MAJOR/MINOR from app.h and
#  calls this tool, because a hand-typed name drifted and the V2.3 build shipped as "...-v2.2.bin"
#  (docs\lcd-node-v2.3-milestone.md §1).
#
#  Without -Boot it just re-normalises the app hex and reports its address range, which is a quick
#  sanity check of a Keil build.
#
param(
    [Parameter(Mandatory = $true)][string]$Out,
    [string]$App  = '',
    [string]$Boot = '',
    [string]$Bin  = ''
)

$ErrorActionPreference = 'Stop'

function Read-Hex([string]$path) {
    $mem = @{}
    $base = 0
    $lineNo = 0
    foreach ($line in Get-Content -LiteralPath $path) {
        $lineNo++
        $line = $line.Trim()
        if (-not $line -or $line[0] -ne ':') { continue }
        $bytes = @()
        for ($i = 1; $i + 1 -lt $line.Length; $i += 2) {
            $bytes += [Convert]::ToByte($line.Substring($i, 2), 16)
        }
        $len  = [int]$bytes[0]
        $addr = ([int]$bytes[1] -shl 8) -bor [int]$bytes[2]
        switch ($bytes[3]) {
            0 {
                for ($k = 0; $k -lt $len; $k++) {
                    $a = [int64]$base + $addr + $k
                    if ($mem.ContainsKey($a)) { throw ("$path`: address 0x{0:X8} written twice" -f $a) }
                    $mem[$a] = $bytes[4 + $k]
                }
            }
            1 { return $mem }
            2 { $base = ((([int64]$bytes[4]) -shl 8) -bor [int64]$bytes[5]) * 16 }
            4 {
                # A type-04 record carries a *2-byte* upper address (little endian) shifted left 16 -
                # not four bytes. Reading four pulls the checksum into the address: a real vendor hex
                # then appears to start at 0x0800F200 instead of 0x08000000.
                $base = ((([int64]$bytes[4]) -shl 8) -bor [int64]$bytes[5]) * 65536
            }
            3 { }
            5 { }
            default { throw ("$path line $lineNo`: unknown record type") }
        }
    }
    return $mem
}

$mem = @{}
$ranges = @()

function Load([string]$path, [string]$what) {
    if (-not (Test-Path -LiteralPath $path)) { throw "missing $path" }
    $m = Read-Hex $path
    if ($m.Count -eq 0) { throw "$path is empty" }
    $script:ranges += [pscustomobject]@{
        image = $what
        lo    = ($m.Keys | Measure-Object -Minimum).Minimum
        hi    = ($m.Keys | Measure-Object -Maximum).Maximum
        bytes = $m.Count
    }
    foreach ($a in $m.Keys) {
        if ($script:mem.ContainsKey($a)) { throw ('overlap at 0x{0:X8}: the two images collide' -f $a) }
        $script:mem[$a] = $m[$a]
    }
}

if ($Boot) { Load $Boot 'boot' }
if ($App)  { Load $App  'app'  }
if ($mem.Count -eq 0) { throw 'nothing to write: pass -App and/or -Boot' }

Write-Output 'input images:'
foreach ($r in $ranges) {
    # [int64] on the way in: Measure-Object returns a double and 'X8' is invalid for it
    $lo = [int64]$r.lo
    $hi = [int64]$r.hi
    Write-Output ('  ' + $r.image.PadRight(5) + ' 0x' + $lo.ToString('X8') + ' .. 0x' + $hi.ToString('X8') + '  ' + $r.bytes + ' B')
}

if ($Boot -and $App) {
    $appLo = [int64]($ranges | Where-Object { $_.image -eq 'app' }).lo
    if ($appLo -ne 0x08002000) {
        throw ('the application starts at 0x{0:X8} but the bootloader jumps to 0x08002000 - check IROM1 in Keil' -f $appLo)
    }
}

# --- emit the merged hex: type-04 base records, then 16-byte data records over contiguous runs ---
$keys = $mem.Keys | Sort-Object
$lines = New-Object System.Collections.Generic.List[string]
$curBase = -1

function Add-Rec([int[]]$fields) {
    $sum = 0
    foreach ($x in $fields) { $sum += $x }
    $cs = ((-bnot ($sum -band 0xFF)) + 1) -band 0xFF
    $s = ':'
    foreach ($x in $fields) { $s += $x.ToString('X2') }
    $lines.Add($s + $cs.ToString('X2'))
}

$i = 0
while ($i -lt $keys.Count) {
    $start = $keys[$i]
    $hiBase = [int]([Math]::Floor($start / 65536)) * 65536
    if ($hiBase -ne $curBase) {
        $curBase = $hiBase
        # A type-04 record carries exactly TWO data bytes: the upper 16 bits of the 32-bit base.
        # Emitting four (the low half is always 0x0000 there) made a record whose length byte said 2
        # while four followed, and the checksum still summed to zero - so it looked valid and only a
        # strict parser noticed.
        Add-Rec @(2, 0, 0, 4, (($hiBase -shr 24) -band 0xFF), (($hiBase -shr 16) -band 0xFF))
    }
    $chunk = New-Object System.Collections.Generic.List[int]
    $a = $start
    while ($i -lt $keys.Count -and $keys[$i] -eq $a -and $chunk.Count -lt 16) {
        $chunk.Add([int]$mem[$a])
        $i++; $a++
    }
    $rec = New-Object System.Collections.Generic.List[int]
    $rec.Add($chunk.Count)
    $rec.Add(($start -shr 8) -band 0xFF)
    $rec.Add($start -band 0xFF)
    $rec.Add(0)
    foreach ($c in $chunk) { $rec.Add($c) }
    Add-Rec $rec.ToArray()
}
$lines.Add(':00000001FF')

$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
Set-Content -LiteralPath $Out -Value $lines -Encoding ascii
Write-Output ('merged hex : ' + $Out + '  (' + $mem.Count + ' B in ' + $lines.Count + ' records)')

if ($Bin) {
    $lo = [int64]($keys | Measure-Object -Minimum).Minimum
    $hi = [int64]($keys | Measure-Object -Maximum).Maximum
    $size = [int]($hi - $lo + 1)
    $buf = New-Object byte[] $size
    for ($k = 0; $k -lt $size; $k++) { $buf[$k] = 0xFF }
    foreach ($a in $keys) { $buf[[int64]$a - $lo] = $mem[$a] }
    $bd = Split-Path -Parent $Bin
    if ($bd -and -not (Test-Path -LiteralPath $bd)) { New-Item -ItemType Directory -Path $bd -Force | Out-Null }
    [IO.File]::WriteAllBytes($Bin, $buf)
    Write-Output ('merged bin : ' + $Bin + '  (0x' + $lo.ToString('X8') + ' .. 0x' + $hi.ToString('X8') + ', ' + $buf.Length + ' B)')
}

