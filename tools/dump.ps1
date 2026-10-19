param(
    [int]$Start = 0x00000,
    [int]$Count = 16,
    [string]$Port = 'COM1',
    [int]$Baud = 9600,
    [int]$ListenMs = 400,
    [string]$OutName = 'dump.txt'
)

$outDir = 'D:\Projects\Autinor\tools\out'
$log = New-Object System.Collections.Generic.List[string]
$log.Add(("=== dump start=0x{0:X5} count={1} at " -f $Start, $Count) + (Get-Date).ToString('HH:mm:ss'))

$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 60
$sp.WriteTimeout = 1000
$sp.Open()

function Ascii([byte[]]$b, [int]$n) {
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $n; $i++) {
        $c = $b[$i]
        if ($c -ge 32 -and $c -lt 127) { [void]$sb.Append([char]$c) } else { [void]$sb.Append('.') }
    }
    return $sb.ToString()
}

$ok = 0
for ($n = 0; $n -lt $Count; $n++) {
    $addr = $Start + ($n * 16)
    $req = '3' + $addr.ToString('X5')
    $frame = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes($req) + @([byte]0x03)
    try {
        $sp.DiscardInBuffer()
        $sp.Write($frame, 0, $frame.Length)
        $got = New-Object System.Collections.Generic.List[byte]
        $end = (Get-Date).AddMilliseconds($ListenMs)
        while ((Get-Date) -lt $end) {
            try { $v = $sp.ReadByte(); if ($v -ge 0) { $got.Add([byte]$v) } } catch { Start-Sleep -Milliseconds 10 }
        }
        $arr = $got.ToArray()
        if ($arr.Length -ge 3 -and $arr[0] -eq 2 -and $arr[$arr.Length - 1] -eq 3) {
            $hexs = [System.Text.Encoding]::ASCII.GetString($arr, 1, $arr.Length - 2)
            $data = New-Object byte[] ($hexs.Length / 2)
            for ($k = 0; $k -lt $data.Length; $k++) { $data[$k] = [Convert]::ToByte($hexs.Substring($k * 2, 2), 16) }
            $line = ('{0:X5}  ' -f $addr)
            for ($k = 0; $k -lt $data.Length; $k++) { $line += ('{0:X2} ' -f $data[$k]) }
            $line += ' |' + (Ascii $data $data.Length) + '|'
            $log.Add($line)
            $ok++
        } else {
            $log.Add(('{0:X5}  <bad reply len={1}> {2}' -f $addr, $arr.Length, ([System.BitConverter]::ToString($arr))))
        }
    } catch {
        $log.Add(('{0:X5}  ERROR {1}' -f $addr, $_.Exception.Message))
    }
    Start-Sleep -Milliseconds 30
}

$sp.Close()
$sp.Dispose()
$log.Add("=== ok=$ok/$Count")
Set-Content -Path (Join-Path $outDir $OutName) -Value $log -Encoding UTF8
Write-Output 'OK'
