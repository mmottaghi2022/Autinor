#
#  baud-sweep.ps1 -- listen on a port at every plausible rate and report which one carries traffic.
#
#      powershell -File tools\baud-sweep.ps1 [-Port COM5] [-Sec 1.5]
#
#  Useful when a node is clearly alive (LED, panel) but nothing appears at the rate the firmware is
#  supposed to use: a wrong BRR, an HSI fallback or a different build all move the rate, and this says
#  where it went instead of guessing. Nothing is transmitted - it only listens.
#
param(
    [string]$Port = 'COM5',
    [double]$Sec = 1.5
)

$log = 'D:\Projects\Autinor\tools\out\baud-sweep.txt'
Set-Content -LiteralPath $log -Value ('=== sweep ' + $Port + ' ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s, [string]$c = 'Gray') { Add-Content -LiteralPath $log $s; Write-Host $s -ForegroundColor $c }

foreach ($rate in 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600, 1000000, 1500000, 2000000) {
    $sp = $null
    $bytes = New-Object 'System.Collections.Generic.List[byte]'
    try {
        $sp = New-Object System.IO.Ports.SerialPort $Port, $rate, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
        $sp.DtrEnable = $false
        $sp.RtsEnable = $false
        $sp.ReadTimeout = 60
        $sp.Open()
    } catch {
        W (('{0,8}' -f $rate) + '  cannot open: ' + $_.Exception.Message.Split('.')[0]) 'DarkYellow'
        continue
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $Sec) {
        try {
            while ($sp.BytesToRead -gt 0) {
                $buf = New-Object byte[] 256
                $n = $sp.Read($buf, 0, 256)
                for ($i = 0; $i -lt $n; $i++) { $bytes.Add($buf[$i]) }
            }
        } catch { }
        Start-Sleep -Milliseconds 30
    }
    try { $sp.Close(); $sp.Dispose() } catch { }

    if ($bytes.Count -eq 0) {
        W (('{0,8}' -f $rate) + '  nothing')
    } else {
        $txt = -join ($bytes | ForEach-Object {
            if ($_ -eq 13) { '\r' } elseif ($_ -eq 10) { '\n' }
            elseif ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '\x' + $_.ToString('X2') } })
        if ($txt.Length -gt 160) { $txt = $txt.Substring(0, 160) + '...' }
        W (('{0,8}' -f $rate) + '  ' + $bytes.Count + ' B  ' + $txt) 'Green'
    }
}
W ('=== sweep finished ' + (Get-Date).ToString('HH:mm:ss'))
