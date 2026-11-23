#
#  lcd-boot-listen.ps1 -- reset the node from the serial port and catch its boot banner.
#
#      powershell -File tools\lcd-boot-listen.ps1 [-Port COM5] [-Baud 2000000] [-Sec 6]
#
#  The FTDI's modem lines are wired to the board (BOOT0 = RTS, RESET = DTR), so a plain SerialPort can
#  do what an Arduino serial monitor does:
#      RTS HIGH  -> BOOT0 = 0  -> a reset starts the APPLICATION (not the loader)
#      DTR LOW   -> RESET asserted, then DTR HIGH releases it
#  The port is already open and listening while the reset happens, so nothing of the banner is missed -
#  which is exactly what happened when the reset came from D2XX and the listener opened afterwards.
#
param(
    [string]$Port = '',
    [int]$Baud = 2000000,
    [int]$Sec = 6
)

$log = 'D:\Projects\Autinor\tools\out\lcd-boot.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

if (-not $Port) {
    foreach ($d in (Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)) {
        if ($d.InstanceId -like 'FTDIBUS*' -and $d.FriendlyName -match '\((COM\d+)\)') { $Port = $matches[1]; break }
    }
}
if (-not $Port) { $Port = 'COM5' }

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 200
    $sp.RtsEnable = $true          # BOOT0 = 0 before opening, so the reset runs the app
    $sp.DtrEnable = $true
    $sp.Open()
} catch {
    W ('cannot open ' + $Port + ': ' + $_.Exception.Message)
    exit 3
}
W ('open ' + $Port + ' @ ' + $Baud + ' 8N1; BOOT0 = 0 (RTS high)')

Start-Sleep -Milliseconds 100
$sp.DtrEnable = $false            # RESET asserted
Start-Sleep -Milliseconds 80
$sp.DtrEnable = $true             # RESET released -> the app boots
W 'reset pulsed from the serial side'

$buf = New-Object System.Collections.Generic.List[byte]
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt $Sec) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
    } else { Start-Sleep -Milliseconds 15 }
}

# then ask it who it is, on the same open port
$ping = [byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
$sp.Write($ping, 0, $ping.Length)
$sp.BaseStream.Flush()
$sw2 = [Diagnostics.Stopwatch]::StartNew()
while ($sw2.Elapsed.TotalSeconds -lt 3) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
    } else { Start-Sleep -Milliseconds 15 }
}
$sp.Close()

$rx = $buf.ToArray()
W ('received ' + $rx.Length + ' byte(s)')
if ($rx.Length -gt 0) {
    W ('hex : ' + (((@($rx)) | Select-Object -First 120 | ForEach-Object { $_.ToString('X2') }) -join ' '))
    $txt = [System.Text.Encoding]::ASCII.GetString($rx) -replace '[^\x20-\x7E\r\n]', '.'
    foreach ($line in ($txt -split "`r?`n")) { if ($line.Trim().Length) { W ('  | ' + $line.Trim()) } }
    W 'RESULT: the board is talking'
} else {
    W 'RESULT: still silent after a reset - either the app dies at boot, or TX/RX are not reaching us'
    W '        (adapter RXD must go to node TXD = PA9; a TX-to-TX mix-up gives exactly this silence)'
    exit 1
}
