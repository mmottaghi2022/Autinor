#
#  lcd-ping.ps1 -- ask the running node who it is (PING over the 0xA5 UART carrier).
#
#      powershell -File tools\lcd-ping.ps1 [-Port COM5] [-Baud 115200]
#
#  Frame: 0xA5 then the 8-byte frame of docs\lcd-node-protocol.md §2, with f[0] = OP_PING (0x01).
#  The node answers with status 2 = IDENT, payload 6 bytes:
#      ident[0] model (1 = LCD node)
#      ident[1] version  (major << 4 | minor, so 0x20 = V2.0)
#      ident[2] font slots
#      ident[3] objects present (bit0 config, bit1 designs, bit2 map; 0x07 = all)
#      ident[4] map rows
#      ident[5] active mode / layout index
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 921600,
    [int]$Sec = 3
)

$log = 'D:\Projects\Autinor\tools\out\lcd-ping.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

# The COM number changes when the adapter is replugged, so find it by identity: the FTDI bridge is
# the adapter that drives this board. -Port still wins when given and present.
function Find-FtdiPort {
    foreach ($d in (Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)) {
        if ($d.InstanceId -like 'FTDIBUS*' -and $d.FriendlyName -match '\((COM\d+)\)') { return $matches[1] }
    }
    return ''
}

$present = [System.IO.Ports.SerialPort]::GetPortNames()
W ('ports present: ' + ($present -join ', '))

if ($Port -and ($present -contains $Port)) {
    W ('using -Port ' + $Port)
} else {
    $f = Find-FtdiPort
    if ($f) {
        if ($Port) { W ('-Port ' + $Port + ' is not there; the FTDI adapter is on ' + $f) }
        $Port = $f
    } elseif ($Port) {
        W ('-Port ' + $Port + ' does not exist and no FTDI adapter is connected')
        exit 3
    }
}

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 200
    $sp.WriteTimeout = 500
    $sp.DtrEnable = $true            # V2.1: DTR is BOOT0 on this lead (decompiled from the vendor
                                     # Programmer20: SetDTR(true) = pin LOW = application). Opening with
                                     # $false puts BOOT0 HIGH and any RTS pulse on open resets the MCU
                                     # straight into the ROM loader - which looked like "the node died".
    $sp.RtsEnable = $false           # RTS is RESET, released high
    $sp.Open()
} catch {
    W ('cannot open ' + $Port + ' @ ' + $Baud + ': ' + $_.Exception.Message)
    exit 3
}
W ('open ' + $Port + ' @ ' + $Baud + ' 8N1')

$ping = [byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
$sp.DiscardInBuffer()
$sp.Write($ping, 0, $ping.Length)
$sp.BaseStream.Flush()
W ('sent: ' + (($ping | ForEach-Object { $_.ToString('X2') }) -join ' '))

$buf = New-Object System.Collections.Generic.List[byte]
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt $Sec) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
    } else { Start-Sleep -Milliseconds 20 }
}
$sp.Close()

$rx = $buf.ToArray()
W ('received ' + $rx.Length + ' byte(s): ' + (((@($rx)) | ForEach-Object { $_.ToString('X2') }) -join ' '))

# decode: 0xA5 then 8 bytes [status, detail, p0..p5]
$i = 0
$found = 0
while ($i -lt ($rx.Length - 8)) {
    if ($rx[$i] -eq 0xA5) {
        $st = [int]$rx[$i + 1]
        $det = [int]$rx[$i + 2]
        if ($st -eq 2) {
            $found++
            $ver = [int]$rx[$i + 4]
            $obj = [int]$rx[$i + 6]
            W ('IDENT: model=' + [int]$rx[$i + 3] +
               '  version=' + [math]::Floor($ver / 16) + '.' + ($ver % 16) +
               '  fonts=' + [int]$rx[$i + 5] +
               '  objects=0x' + $obj.ToString('X2') +
               '  map=' + [int]$rx[$i + 7] + ' rows' +
               '  mode=' + [int]$rx[$i + 8])
            $i += 9
            continue
        } else {
            W ('frame status ' + $st + ' detail ' + $det)
        }
    }
    $i++
}

if ($found -eq 0) {
    if ($rx.Length -eq 0) {
        W 'RESULT: no answer - nothing is listening at this rate on this port'
        W '        check the lead: adapter TXD -> node RXD (PA10), adapter RXD -> node TXD (PA9), GND shared,'
        W '        3.3 V TTL levels, and that the board is powered and running (not in the loader)'
    } else {
        W 'RESULT: bytes came back but no IDENT frame was recognised'
    }
    exit 1
}
W 'RESULT: the node is alive and answering'
