param(
    [string]$Hex = '02 35 30 03',
    [string]$Port = 'COM1',
    [string]$Bauds = '9600,4800,2400,1200,19200',
    [int]$ListenMs = 900,
    [int]$GapMs = 250
)

$outDir = 'D:\Projects\Autinor\tools\out'
$log = New-Object System.Collections.Generic.List[string]
$log.Add("=== serial probe frame=[$Hex] port=$Port at " + (Get-Date).ToString('HH:mm:ss.fff'))

$bytes = @()
foreach ($t in ($Hex -split '\s+')) {
    if ($t -eq '') { continue }
    $bytes += [Convert]::ToByte($t, 16)
}

function ToHex([byte[]]$b, [int]$n) {
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $n; $i++) {
        if ($i -gt 0) { [void]$sb.Append(' ') }
        [void]$sb.Append($b[$i].ToString('X2'))
    }
    return $sb.ToString()
}
function ToAsc([byte[]]$b, [int]$n) {
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $n; $i++) {
        $c = $b[$i]
        if ($c -ge 32 -and $c -lt 127) { [void]$sb.Append([char]$c) } else { [void]$sb.Append('.') }
    }
    return $sb.ToString()
}

foreach ($baud in ($Bauds -split ',')) {
    $rate = [int]$baud
    $sp = $null
    try {
        $sp = New-Object System.IO.Ports.SerialPort $Port, $rate, 'None', 8, 'One'
        $sp.ReadTimeout = 100
        $sp.WriteTimeout = 1000
        $sp.Open()
        Start-Sleep -Milliseconds $GapMs
        $sp.DiscardInBuffer()
        $sp.DiscardOutBuffer()
        $sp.Write($bytes, 0, $bytes.Count)
        $log.Add("baud $rate : sent " + $bytes.Count + " bytes")

        $got = New-Object System.Collections.Generic.List[byte]
        $end = (Get-Date).AddMilliseconds($ListenMs)
        while ((Get-Date) -lt $end) {
            try {
                $v = $sp.ReadByte()
                if ($v -ge 0) { $got.Add([byte]$v) }
            } catch {
                Start-Sleep -Milliseconds 20
            }
        }
        $arr = $got.ToArray()
        if ($arr.Length -eq 0) {
            $log.Add("   -> nothing ($($arr.Length) bytes)")
        } else {
            $log.Add("   -> " + $arr.Length + " bytes: " + (ToHex $arr $arr.Length) + "  |" + (ToAsc $arr $arr.Length) + "|")
        }
    } catch {
        $log.Add("baud $rate : ERROR " + $_.Exception.Message)
    } finally {
        if ($sp -ne $null) { try { $sp.Close() } catch {} ; $sp.Dispose() }
    }
}

Set-Content -Path (Join-Path $outDir 'serial.txt') -Value $log -Encoding UTF8
Write-Output 'OK'
