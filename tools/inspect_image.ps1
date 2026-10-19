param(
    [string]$Path = 'D:\Projects\Autinor\tools\out\ican-top.bin',
    [int]$Base = 0xF000,
    [string]$OutName = 'image-inspect.txt',
    [int]$MinStr = 6
)
# Inspect a firmware dump: entropy, fill statistics, ASCII strings and MCU-family
# signature heuristics (Cortex-M vector table, 8051/HC11/S08/AVR/PIC reset vectors).
$outDir = 'D:\Projects\Autinor\tools\out'
$b = [System.IO.File]::ReadAllBytes($Path)
$L = New-Object System.Collections.Generic.List[string]
$L.Add('# ' + [System.IO.Path]::GetFileName($Path) + '  (' + $b.Length + ' bytes, base 0x' + $Base.ToString('X5') + ')')
$L.Add('')

# --- histogram / fill statistics -------------------------------------------
$hist = New-Object int[] 256
foreach ($x in $b) { $hist[$x]++ }
$zero = $hist[0]; $ff = $hist[255]
$ent = 0.0
foreach ($h in $hist) { if ($h -gt 0) { $p = $h / $b.Length; $ent -= $p * [Math]::Log($p, 2) } }
$L.Add(('entropy = {0:N3} bits/byte   (8.0 = random, ~4-6 = code, <2 = fill)' -f $ent))
$L.Add(('0x00 = {0:N1}%   0xFF = {1:N1}%   distinct byte values = {2}' -f (100.0 * $zero / $b.Length), (100.0 * $ff / $b.Length), ($hist | Where-Object { $_ -gt 0 }).Count))
$top = 0..255 | Sort-Object { $hist[$_] } -Descending | Select-Object -First 6
$L.Add('most common: ' + (($top | ForEach-Object { '0x{0:X2}x{1}' -f $_, $hist[$_] }) -join '  '))
$L.Add('')

# --- ASCII strings ----------------------------------------------------------
$strs = New-Object System.Collections.Generic.List[string]
$sb = New-Object System.Text.StringBuilder
$st = 0
for ($i = 0; $i -le $b.Length; $i++) {
    $ok = $false
    if ($i -lt $b.Length -and $b[$i] -ge 32 -and $b[$i] -lt 127) { $ok = $true }
    if ($ok) { if ($sb.Length -eq 0) { $st = $i }; [void]$sb.Append([char]$b[$i]) }
    else {
        if ($sb.Length -ge $MinStr) { $strs.Add(('{0:X5}  {1}' -f ($Base + $st), $sb.ToString())) }
        [void]$sb.Clear()
    }
}
$L.Add('ASCII strings (min ' + $MinStr + '): ' + $strs.Count)
foreach ($s in ($strs | Select-Object -First 40)) { $L.Add('  ' + $s) }
$L.Add('')

# --- family heuristics ------------------------------------------------------
function U32($img, $off) {
    if (($off + 4) -gt $img.Length) { return -1 }
    return ([long]$img[$off] -bor ([long]$img[$off + 1] -shl 8) -bor ([long]$img[$off + 2] -shl 16) -bor ([long]$img[$off + 3] -shl 24))
}
function U16($img, $off) {
    if (($off + 2) -gt $img.Length) { return -1 }
    return ([int]$img[$off] -bor ([int]$img[$off + 1] -shl 8))
}
$L.Add('## signature checks')
$w0 = U32 $b 0; $w1 = U32 $b 4
if ($w0 -gt 0 -and (($w0 -band 0xFFFF0000) -eq 0x20000000 -or ($w0 -band 0xFFFF0000) -eq 0x10000000 -or ($w0 -band 0xFFFFF000) -eq 0x20000000) -and ($w1 -band 1) -eq 1 -and $w1 -lt 0x00200000) {
    $L.Add(('  ARM Cortex-M vector table: initial SP=0x{0:X8}, reset=0x{1:X8} (Thumb)  <-- very likely' -f $w0, $w1))
}
if ($b[0] -eq 0x02 -and $b.Length -gt 3) { $L.Add(('  8051 style: 02 {0:X2} {1:X2} = LJMP 0x{2:X4}' -f $b[1], $b[2], (($b[1] -shl 8) -bor $b[2]))) }
if ($b[0] -eq 0x7E -and $b.Length -gt 3) { $L.Add(('  68HC11 style: 7E {0:X2} {1:X2} = JMP 0x{2:X4}' -f $b[1], $b[2], (($b[1] -shl 8) -bor $b[2]))) }
if ($b[0] -eq 0x00 -and $b[1] -eq 0x00) { $L.Add('  starts with 00 00 (blank / interrupt-vector padding)') }
# reset vectors at the end of a 64K space
if ($b.Length -ge 0x10000) {
    $L.Add(('  vector FFFE = 0x{0:X4}   FFFC = 0x{1:X4}   FFFA = 0x{2:X4}' -f (U16 $b 0xFFFE), (U16 $b 0xFFFC), (U16 $b 0xFFFA)))
}
# AVR: word 0 = RJMP (0xCxxx) or JMP (0x94xx)
$aw = U16 $b 0
if (($aw -band 0xF000) -eq 0xC000) { $L.Add('  AVR style: RJMP at word 0 (0x{0:X4})' -f $aw) }
if (($aw -band 0xFE0F) -eq 0x940C) { $L.Add('  AVR style: JMP at word 0 (0x{0:X4})' -f $aw) }
# periodic / structured block detection (a real ROM has runs of similar bytes)
$runs = 0; $runLen = 1
for ($i = 1; $i -lt $b.Length; $i++) { if ($b[$i] -eq $b[$i - 1]) { $runLen++; if ($runLen -eq 8) { $runs++ } } else { $runLen = 1 } }
$L.Add(('  runs of >=8 identical bytes: {0}   (many = padded/fill, few = dense data)' -f $runs))
Set-Content -Path (Join-Path $outDir $OutName) -Value $L -Encoding UTF8
Write-Output ('OK strings=' + $strs.Count + ' entropy=' + [Math]::Round($ent, 2))
