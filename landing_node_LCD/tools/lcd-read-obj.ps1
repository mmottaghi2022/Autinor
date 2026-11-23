#
#  lcd-read-obj.ps1 -- read back one stored object from the node (OP_READ 0x06 over the PROGRAM lead).
#
#      powershell -File tools\lcd-read-obj.ps1 -Kind 6 -Idx 0 -Off 0 -Len 16
#
#  This is the only way to separate "the upload did not store it" from "the renderer does not draw it",
#  which look identical on the glass. Replies are status-3 frames of 6 payload bytes, then an ack(0,0).
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 921600,
    [int]$Kind = 6,
    [int]$Idx = 0,
    [int]$Off = 0,
    [int]$Len = 16
)

$log = 'D:\Projects\Autinor\tools\out\lcd-read-obj.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  kind=' + $Kind + ' idx=' + $Idx + ' off=' + $Off + ' len=' + $Len)
function L([string]$s) { Add-Content -LiteralPath $log $s }

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 300
    $sp.WriteTimeout = 1000
    $sp.DtrEnable = $true          # BOOT0 low = application
    $sp.RtsEnable = $false         # RESET released
    $sp.Open()
} catch { L ('cannot open ' + $Port + ': ' + $_.Exception.Message); exit 3 }
L ('open ' + $Port + ' @ ' + $Baud + ' 8N1')

$f = New-Object byte[] 8
$f[0] = 0x06
$f[1] = [byte]$Kind
$f[2] = [byte]$Idx
$f[3] = [byte](($Off -shr 16) -band 0xFF)
$f[4] = [byte](($Off -shr 8) -band 0xFF)
$f[5] = [byte]($Off -band 0xFF)
$f[6] = [byte]($Len -band 0xFF)
$f[7] = [byte](($Len -shr 8) -band 0xFF)
$wire = New-Object byte[] 9
$wire[0] = 0xA5
[Array]::Copy($f, 0, $wire, 1, 8)
$sp.DiscardInBuffer()
$sp.Write($wire, 0, 9)
$sp.BaseStream.Flush()
L ('sent: ' + (($wire | ForEach-Object { $_.ToString('X2') }) -join ' '))

$buf = New-Object System.Collections.Generic.List[byte]
$data = New-Object System.Collections.Generic.List[byte]
$ended = $false
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 4000 -and -not $ended) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
    } else { Start-Sleep -Milliseconds 15 }
    for ($i = 0; $i + 8 -lt $buf.Count; $i++) {
        if ($buf[$i] -eq 0xA5) {
            $st = [int]$buf[$i + 1]
            if ($st -eq 3) {
                for ($k = 0; $k -lt 6; $k++) { $data.Add($buf[$i + 3 + $k]) }
                $buf.RemoveRange(0, $i + 9); $i = -1
            } elseif ($st -eq 0) {
                $ended = $true
                $buf.RemoveRange(0, $i + 9)
                break
            } elseif ($st -eq 1) {
                L ('NAK ' + [int]$buf[$i + 2])
                $ended = $true
                break
            } else { $i++ }
        }
    }
}
$sp.Close()

$bytes = $data.ToArray()
L ('received ' + $bytes.Length + ' byte(s) of payload' + $(if ($ended) { '' } else { ' (no end marker - timed out)' }))
$hex = (@($bytes | Select-Object -First $Len | ForEach-Object { $_.ToString('X2') }) -join ' ')
L ('hex: ' + $hex)
$asc = ''
foreach ($b in ($bytes | Select-Object -First $Len)) { $asc += $(if ($b -ge 32 -and $b -lt 127) { [char]$b } else { '.' }) }
L ('asc: ' + $asc)
if ($bytes.Length -ge 10 -and $Kind -eq 6) {
    $w = [int]$bytes[5] -bor ([int]$bytes[6] -shl 8)
    $h = [int]$bytes[7] -bor ([int]$bytes[8] -shl 8)
    L ('BGD1 header: magic=' + [Text.Encoding]::ASCII.GetString($bytes, 0, 4) + ' design=' + [int]$bytes[4] +
       ' w=' + $w + ' h=' + $h + ' fmt=' + [int]$bytes[9])
}
