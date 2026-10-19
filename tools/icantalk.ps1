param(
    [string]$Cmds = '50;300810',
    [string]$Port = 'COM1',
    [int]$Baud = 9600,
    [int]$ListenMs = 1200,
    [int]$GapMs = 200,
    [switch]$NoWrap
)

$outDir = 'D:\Projects\Autinor\tools\out'
$log = New-Object System.Collections.Generic.List[string]
$log.Add("=== icantalk port=$Port baud=$Baud at " + (Get-Date).ToString('HH:mm:ss.fff'))

function ToHex([byte[]]$b) {
    if ($b.Length -eq 0) { return '' }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $b.Length; $i++) {
        if ($i -gt 0) { [void]$sb.Append(' ') }
        [void]$sb.Append($b[$i].ToString('X2'))
    }
    return $sb.ToString()
}
function ToAsc([byte[]]$b) {
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $b.Length; $i++) {
        $c = $b[$i]
        if ($c -ge 32 -and $c -lt 127) { [void]$sb.Append([char]$c) } else { [void]$sb.Append('.') }
    }
    return $sb.ToString()
}

$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 100
$sp.WriteTimeout = 1000
try {
    $sp.Open()
} catch {
    $log.Add('open failed: ' + $_.Exception.Message)
    Set-Content (Join-Path $outDir 'icantalk.txt') $log -Encoding UTF8
    exit
}

foreach ($cmd in ($Cmds -split ';')) {
    if ($cmd -eq '') { continue }
    $payload = [System.Text.Encoding]::ASCII.GetBytes($cmd)
    if ($NoWrap) {
        $frame = $payload
    } else {
        $frame = @([byte]0x02) + $payload + @([byte]0x03)
    }
    try {
        $sp.DiscardInBuffer()
        $sp.DiscardOutBuffer()
        $sp.Write($frame, 0, $frame.Length)
        $got = New-Object System.Collections.Generic.List[byte]
        $end = (Get-Date).AddMilliseconds($ListenMs)
        while ((Get-Date) -lt $end) {
            try { $v = $sp.ReadByte(); if ($v -ge 0) { $got.Add([byte]$v) } }
            catch { Start-Sleep -Milliseconds 15 }
        }
        $arr = $got.ToArray()
        $log.Add("cmd [$cmd] -> sent " + (ToHex $frame))
        if ($arr.Length -eq 0) {
            $log.Add('   (no reply)')
        } else {
            $log.Add('   rx ' + $arr.Length + ' : ' + (ToHex $arr))
            $log.Add('        |' + (ToAsc $arr) + '|')
        }
    } catch {
        $log.Add("cmd [$cmd] ERROR " + $_.Exception.Message)
    }
    Start-Sleep -Milliseconds $GapMs
}

$sp.Close()
$sp.Dispose()
Set-Content -Path (Join-Path $outDir 'icantalk.txt') -Value $log -Encoding UTF8
Write-Output 'OK'
