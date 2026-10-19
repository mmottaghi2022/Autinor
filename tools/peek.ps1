param(
    [string]$Addrs = '01C00,02000,04000,08000,0C000,0F000,0FF00',
    [string]$Port = 'COM1',
    [int]$Baud = 9600,
    [string]$OutName = 'peek.txt',
    [int]$Retries = 2
)
# Peek at a list of 16-byte block addresses (comma separated hex) and print the raw
# reply. Read-only: uses the proven '3' + 5 hex address request.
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
            if ($v -ge 0) { $buf.Add([byte]$v); if ($v -eq 3 -and $buf.Count -ge 3) { break } }
        } catch { Start-Sleep -Milliseconds 5 }
    }
    return $buf.ToArray()
}

foreach ($a in ($Addrs -split ',')) {
    $t = $a.Trim(); if ($t -eq '') { continue }
    $addr = [Convert]::ToInt32($t, 16)
    $arr = $null
    for ($try = 1; $try -le $Retries; $try++) {
        $arr = Read-Block $addr
        if ($arr.Length -gt 0) { break }
        Start-Sleep -Milliseconds 40
    }
    $hex = ($arr | ForEach-Object { $_.ToString('X2') }) -join ' '
    $asc = -join ($arr | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
    $log.Add(('req {0:X5} -> {1,2} bytes: {2}  |{3}|' -f $addr, $arr.Length, $hex, $asc))
    Start-Sleep -Milliseconds 30
}

$sp.Close(); $sp.Dispose()
Set-Content -Path (Join-Path $outDir $OutName) -Value $log -Encoding UTF8
Write-Output 'OK'
