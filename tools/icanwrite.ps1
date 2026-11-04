# icanwrite.ps1 -- write one iCAN parameter over the serial link
#
#   powershell -ExecutionPolicy Bypass -File tools\icanwrite.ps1 -Name LCDContrast -Value 0x5A
#   powershell -ExecutionPolicy Bypass -File tools\icanwrite.ps1 -Name ZARDE -Value 0.018
#   powershell -ExecutionPolicy Bypass -File tools\icanwrite.ps1 -List -Filter ZAR
#   ... -DryRun          print the frames instead of sending them
#   ... -Port COM3       use another port (default COM1, 9600 8N1)
#
# Wire format, verified on ICAN-V4.29 191025 (docs\ican-serial-protocol.md 14.1):
#   02 '8' '0' AH AL DH CS 03      CS = (addr + data) & 0xFF
#   reply 02 '0' 03 = byte stored, NO reply = rejected (checksum/hex/write-protect).
# A value wider than one byte is written byte by byte, low byte first, each with its own
# checksum. Only the parameter area (0x00000..0x007FF) is writable.
#
# Exit code 0 = every byte acknowledged and the read-back matches, 1 = otherwise.
[CmdletBinding()]
param(
    [string]$Name,
    [string]$Value,
    [string]$Port = 'COM1',
    [switch]$Raw,          # Value is the raw integer, not scaled by the field's decimals
    [switch]$Force,        # allow writing a field that is not a whole number of bytes
    [switch]$List,
    [string]$Filter = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$tools  = $PSScriptRoot
$outDir = Join-Path $tools 'out'
$csv    = Join-Path $outDir 'ican-param-desc.csv'
if (-not (Test-Path -LiteralPath $csv)) {
    throw ("parameter definitions not found: $csv  (run tools\param_desc.ps1 first)")
}

$defs = @(Import-Csv -LiteralPath $csv | Where-Object { $_.Region -eq 'Parametres' })

if ($List -or -not $Name) {
    $rows = $defs
    if ($Filter) { $rows = @($rows | Where-Object { $_.Name -match $Filter }) }
    $rows | Select-Object Addr, Name, Bits, Decimals, Unit, Meaning |
        Format-Table -AutoSize | Out-String -Width 200 | Write-Output
    Write-Output ('{0} parameter(s)' -f $rows.Count)
    exit 0
}

$def = @($defs | Where-Object { $_.Name -ieq $Name }) | Select-Object -First 1
if (-not $def) { throw ("unknown parameter '$Name' (try -List -Filter $Name)") }

$addr = [Convert]::ToInt32(($def.Addr -replace '^0[xX]', ''), 16)
if ($addr -ge 0x800) { throw ("0x{0:X5} is outside the writable parameter area" -f $addr) }
if (-not $Value) { throw 'give -Value <number>' }

# decimal, 0x hex, or a scaled physical value ("0.018" with Decimals=3 -> 18)
if ($Value -match '^0[xX]([0-9A-Fa-f]+)$') {
    $n = [Convert]::ToInt64($matches[1], 16)
} else {
    $d = 0.0
    if (-not [double]::TryParse($Value, [ref]$d)) { throw ("not a number: '$Value'") }
    $dec = [int]$def.Decimals
    if ($Raw -or $dec -le 0) { $n = [int64]$d } else { $n = [int64][math]::Round($d * [math]::Pow(10, $dec)) }
}
$bits = [math]::Max(1, [int]$def.Bits)
if ($bits -gt 32) { $bits = 32 }
# a single-byte write replaces the whole byte, so a 1..7 or 12-bit field would clobber its
# neighbours - those need read-modify-write on the enclosing byte
if (($bits % 8) -ne 0 -and -not $Force) {
    throw ("{0} is {1}-bit: writing it means rewriting the whole enclosing byte(s). Re-run with -Force if that is intended." -f $def.Name, $bits)
}
if ($n -lt 0 -or ($bits -lt 64 -and $n -ge ([int64]1 -shl $bits))) {
    throw ("value {0} does not fit in {1} bit(s)" -f $n, $bits)
}
$bytes = [int][math]::Ceiling($bits / 8.0)

function Get-Frame([int]$a, [int]$data) {
    $cs = ($a + $data) -band 0xFF
    return ('80' + $a.ToString('X4') + $data.ToString('X2') + $cs.ToString('X2'))
}

$plan = @()
for ($i = 0; $i -lt $bytes; $i++) {
    $b = [int](($n -shr (8 * $i)) -band 0xFF)
    $plan += ,@(($addr + $i), $b, (Get-Frame ($addr + $i) $b))
}

Write-Output ('{0} at {1}, {2} bit(s){3}' -f $def.Name, $def.Addr, $bits, $(if ($def.Unit) { ', unit ' + $def.Unit } else { '' }))
Write-Output ('  new raw = {0} (0x{1:X}){2}' -f $n, $n, $(if ([int]$def.Decimals -gt 0 -and -not $Raw) { ', i.e. ' + ($n / [math]::Pow(10, [int]$def.Decimals)) + ' ' + $def.Unit } else { '' }))
foreach ($p in $plan) { Write-Output ('  write 0x{0:X5} <- 0x{1:X2}   frame {2}' -f $p[0], $p[1], $p[2]) }

if ($DryRun) { Write-Output 'dry run: nothing sent'; exit 0 }

$sp = New-Object System.IO.Ports.SerialPort $Port, 9600, 'None', 8, 'One'
$sp.ReadTimeout = 200
$sp.Open()
Start-Sleep -Milliseconds 150
$sp.DiscardInBuffer()

function Send-Frame([string]$payload, [int]$ms = 700) {
    $raw = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes($payload) + @([byte]0x03)
    $sp.DiscardInBuffer()
    $sp.Write($raw, 0, $raw.Length)
    $sb = New-Object System.Text.StringBuilder
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $ms) {
        try {
            $c = $sp.ReadByte()
            if ($c -eq 3) { break }
            if ($c -ne 2) { [void]$sb.Append([char]$c) }
        } catch { if ($sb.Length -gt 0) { break } }
    }
    return $sb.ToString()
}

function Read-Block([int]$a) {
    $base = $a -band 0xFFF0
    $r = Send-Frame ('3' + $base.ToString('X5')) 700
    if ($r.Length -lt 32) { return $null }
    $buf = New-Object byte[] 16
    for ($k = 0; $k -lt 16; $k++) { $buf[$k] = [Convert]::ToByte($r.Substring($k * 2, 2), 16) }
    return ,$buf
}

function Get-Current([int]$a) {
    $b = Read-Block $a
    if ($null -eq $b) { return $null }
    [int64]$v = 0
    for ($i = 0; $i -lt $bytes; $i++) {
        $off = $a + $i
        $blk = if (($off -band 0xFFF0) -eq ($a -band 0xFFF0)) { $b } else { Read-Block $off }
        if ($null -eq $blk) { return $null }
        $v = $v -bor ([int64]$blk[$off -band 0x0F] -shl (8 * $i))
    }
    return $v
}

$before = Get-Current $addr
Write-Output ('  current raw = {0}' -f $(if ($null -eq $before) { '?' } else { $before }))

$ok = $true
foreach ($p in $plan) {
    $reply = Send-Frame $p[2] 700
    $good = ($reply.Trim() -eq '0')
    Write-Output ('  -> 0x{0:X5}: reply "{1}" {2}' -f $p[0], $reply, $(if ($good) { 'ok' } else { 'REJECTED' }))
    if (-not $good) { $ok = $false }
}

$after = Get-Current $addr
Write-Output ('  read back raw = {0}{1}' -f $(if ($null -eq $after) { '?' } else { $after }), $(if ($after -eq $n) { '  ok' } else { '  MISMATCH' }))

$sp.Close()
$sp.Dispose()

if ($ok -and $after -eq $n) { exit 0 }
exit 1
