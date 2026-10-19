param(
    [Parameter(Mandatory=$true)][string]$Path,
    [Parameter(Mandatory=$true)][string]$OutBin,
    [string]$OutReport
)
# Intel HEX -> flat binary. Handles record types 00,01,02,03,04,05.
$lines = Get-Content -LiteralPath $Path
$recs = New-Object System.Collections.Generic.List[object]
$upper = 0
$maxAddr = 0
$startAddr = $null

foreach ($ln in $lines) {
    if ($ln.Length -lt 11 -or $ln[0] -ne ':') { continue }
    $hex = $ln.Substring(1)
    $len = [Convert]::ToInt32($hex.Substring(0,2),16)
    $addr = [Convert]::ToInt32($hex.Substring(2,4),16)
    $type = [Convert]::ToInt32($hex.Substring(6,2),16)
    $data = New-Object byte[] $len
    for ($i = 0; $i -lt $len; $i++) { $data[$i] = [Convert]::ToByte($hex.Substring(8 + 2*$i, 2),16) }
    switch ($type) {
        0 {
            $abs = $upper + $addr
            $recs.Add([pscustomobject]@{ Addr = $abs; Data = $data })
            if ($abs + $len -gt $maxAddr) { $maxAddr = $abs + $len }
        }
        2 { $upper = ([Convert]::ToInt32($hex.Substring(8,4),16)) * 16 }
        4 { $upper = ([Convert]::ToInt32($hex.Substring(8,4),16)) * 65536 }
        3 { }
        5 { $startAddr = [Convert]::ToInt32($hex.Substring(8,8),16) }
        1 { break }
    }
}

$img = New-Object byte[] $maxAddr
foreach ($r in $recs) { [Array]::Copy($r.Data, 0, $img, $r.Addr, $r.Data.Length) }
[System.IO.File]::WriteAllBytes($OutBin, $img)

# coverage: find contiguous programmed ranges (non 0xFF gaps reported separately)
$segs = New-Object System.Collections.Generic.List[string]
$sorted = $recs | Sort-Object Addr
$curStart = $sorted[0].Addr; $curEnd = $sorted[0].Addr + $sorted[0].Data.Length
for ($i = 1; $i -lt $sorted.Count; $i++) {
    $r = $sorted[$i]
    if ($r.Addr -le $curEnd) { if ($r.Addr + $r.Data.Length -gt $curEnd) { $curEnd = $r.Addr + $r.Data.Length } }
    else { $segs.Add(('0x{0:X8}-0x{1:X8}  {2} bytes' -f $curStart, ($curEnd-1), ($curEnd-$curStart))); $curStart = $r.Addr; $curEnd = $r.Addr + $r.Data.Length }
}
$segs.Add(('0x{0:X8}-0x{1:X8}  {2} bytes' -f $curStart, ($curEnd-1), ($curEnd-$curStart)))

$rep = New-Object System.Collections.Generic.List[string]
$rep.Add("source      : $Path")
$rep.Add("record count: $($recs.Count) / $($lines.Count) lines")
$rep.Add("image size  : $maxAddr bytes (0x$($maxAddr.ToString('X')))")
$rep.Add("entry point : " + $(if ($startAddr -ne $null) { '0x' + $startAddr.ToString('X8') } else { 'not specified' }))
$rep.Add("segments:")
foreach ($s in $segs) { $rep.Add('  ' + $s) }
$rep.Add('')
$rep.Add('first 0x40 bytes:')
$preview = ($img[0..63] | ForEach-Object { $_.ToString('X2') }) -join ' '
$rep.Add('  ' + $preview)
$rep.Add('')
$rep.Add('as little-endian words:')
for ($i = 0; $i -lt 64; $i += 4) {
    $w = [BitConverter]::ToUInt32($img, $i)
    $rep.Add(('  0x{0:X8}: 0x{1:X8}   {2}' -f $i, $w, $(if ($w -ge 0x20000000 -and $w -lt 0x20010000) { 'RAM pointer?' } elseif ($w -lt 0x40000 -and ($w -band 1)) { 'code pointer (thumb)' } else { '' })))
}
if ($OutReport) { $rep | Set-Content -LiteralPath $OutReport -Encoding UTF8 }
$rep | ForEach-Object { Write-Host $_ }
