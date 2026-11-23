#
#  lcd-who2.ps1 -- force the ROM loader from the serial side and see whether the chip answers.
#
#      powershell -File tools\lcd-who2.ps1 [-Port COM5]
#
#  This is the link test. If the loader answers 0x7F with 0x79/0x1F, then our TX reaches the board, our
#  RX receives from it, the board is powered and the chip is alive - and the reason the application is
#  quiet is the application itself. If this is silent too, the lead (or the power) is the problem.
#
#      RTS LOW  -> BOOT0 = 1  -> a reset enters the system-memory loader
#      DTR LOW then HIGH      -> the RESET pulse
#      settings: 115200 8E1    (the loader's fixed frame), answers 0x79 (ACK) or 0x1F (NAK)
#
param([string]$Port = '')

$log = 'D:\Projects\Autinor\tools\out\lcd-who2.txt'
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
    $sp = New-Object System.IO.Ports.SerialPort($Port, 115200, [System.IO.Ports.Parity]::Even, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 250
    $sp.RtsEnable = $false          # BOOT0 = 1 before opening
    $sp.DtrEnable = $true
    $sp.Open()
} catch {
    W ('cannot open ' + $Port + ': ' + $_.Exception.Message)
    exit 3
}
W ('open ' + $Port + ' @ 115200 8E1, BOOT0 = 1 (RTS low)')

Start-Sleep -Milliseconds 100
$sp.DtrEnable = $false              # RESET asserted
Start-Sleep -Milliseconds 80
$sp.DtrEnable = $true               # released -> the chip samples BOOT0 = 1 and runs the loader
Start-Sleep -Milliseconds 120
$sp.DiscardInBuffer()
W 'reset pulsed with BOOT0 = 1'

$rx = New-Object System.Collections.Generic.List[byte]
for ($i = 0; $i -lt 12; $i++) {
    $sp.Write([byte[]]@(0x7F), 0, 1)
    $sp.BaseStream.Flush()
    Start-Sleep -Milliseconds 120
    while ($sp.BytesToRead -gt 0) { $rx.Add([byte]$sp.ReadByte()) }
    if ($rx.Count -gt 0) { break }
}
$sp.Close()

$b = $rx.ToArray()
W ('received ' + $b.Length + ' byte(s)' + $(if ($b.Length) { ': ' + (((@($b)) | ForEach-Object { $_.ToString('X2') }) -join ' ') } else { '' }))
if ($b.Length -eq 0) {
    W 'RESULT: the ROM loader does not answer either -> the lead or the power is the problem'
    W '        adapter TXD must reach node RXD (PA10), adapter RXD must reach node TXD (PA9), GND shared'
    exit 1
}
$ok = ($b -contains 0x79) -or ($b -contains 0x1F)
if ($ok) {
    W 'RESULT: TX and RX both work, the board is powered and the chip is alive'
    W '        (so the application is the thing that is silent, not the link)'
} else {
    W 'RESULT: bytes arrived but they are not loader answers - wrong baud/parity or line noise'
    exit 1
}
