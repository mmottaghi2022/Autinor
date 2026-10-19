param(
    [int]$Start = 0x00000,
    [int]$End = 0x003FF,
    [string]$Port = 'COM1',
    [int]$Baud = 9600,
    [string]$OutBin = 'ican-params.bin',
    [int]$Retries = 3
)
# Read a contiguous address range from the iCAN board, 16 bytes per '3' request.
# Frame: STX '3' + 5 hex address ETX  ->  STX + 32 hex chars + ETX
$outDir = 'D:\Projects\Autinor\tools\out'
$log = New-Object System.Collections.Generic.List[string]

$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 250
$sp.WriteTimeout = 1000
$sp.Open()

function Read-Block([int]$addr) {
    $req = '3' + $addr.ToString('X5')
    $frame = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes($req) + @([byte]0x03)
    $sp.DiscardInBuffer()
    $sp.Write($frame, 0, $frame.Length)
    $buf = New-Object System.Collections.Generic.List[byte]
    $deadline = (Get-Date).AddMilliseconds(400)
    while ((Get-Date) -lt $deadline -and $buf.Count -lt 34) {
        try {
            $v = $sp.ReadByte()
            if ($v -ge 0) {
                $buf.Add([byte]$v)
                if ($v -eq 3 -and $buf.Count -ge 3) { break }
            }
        } catch { Start-Sleep -Milliseconds 5 }
    }
    if ($buf.Count -lt 4 -or $buf[0] -ne 2 -or $buf[$buf.Count - 1] -ne 3) { return $null }
    $hex = [System.Text.Encoding]::ASCII.GetString($buf.ToArray(), 1, $buf.Count - 2).Trim()
    if ($hex.Length -ne 32) { return $null }
    $data = New-Object byte[] 16
    for ($k = 0; $k -lt 16; $k++) { $data[$k] = [Convert]::ToByte($hex.Substring($k * 2, 2), 16) }
    return $data
}

$firstBlock = $Start - ($Start % 16)
$size = ($End - $firstBlock) + 1
$img = New-Object byte[] $size
for ($k = 0; $k -lt $size; $k++) { $img[$k] = 0xFF }
$ok = 0; $bad = 0; $badList = New-Object System.Collections.Generic.List[string]

for ($a = $firstBlock; $a -le $End; $a += 16) {
    $data = $null
    for ($try = 1; $try -le $Retries -and $data -eq $null; $try++) {
        $data = Read-Block $a
        if ($data -eq $null) { Start-Sleep -Milliseconds 40 }
    }
    $off = $a - $firstBlock
    if ($data -eq $null) {
        $bad++
        $badList.Add(('{0:X5}' -f $a))
        $log.Add(('{0:X5}  <FAILED>' -f $a))
    } else {
        $ok++
        for ($k = 0; $k -lt 16; $k++) { if (($off + $k) -lt $size) { $img[$off + $k] = $data[$k] } }
        $sb = New-Object System.Text.StringBuilder
        $asc = New-Object System.Text.StringBuilder
        for ($k = 0; $k -lt 16; $k++) {
            [void]$sb.Append(('{0:X2} ' -f $data[$k]))
            $ch = $data[$k]
            if ($ch -ge 32 -and $ch -lt 127) { [void]$asc.Append([char]$ch) } else { [void]$asc.Append('.') }
        }
        $log.Add(('{0:X5}  {1}|{2}|' -f $a, $sb.ToString(), $asc.ToString()))
    }
    Start-Sleep -Milliseconds 10
}

$sp.Close(); $sp.Dispose()
[System.IO.File]::WriteAllBytes((Join-Path $outDir $OutBin), $img)
$log.Add(('=== ok={0} failed={1} bytes={2} -> {3}' -f $ok, $bad, $size, $OutBin))
if ($bad -gt 0) { $log.Add('failed blocks: ' + ($badList -join ' ')) }
Set-Content -Path (Join-Path $outDir (($OutBin -replace '\.bin$', '') + '.txt')) -Value $log -Encoding UTF8
Write-Output ('OK ok={0} bad={1} bytes={2}' -f $ok, $bad, $size)
