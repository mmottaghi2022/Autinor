#
#  lcd-serial-bridge.ps1 -- expose the CAN dongle's USB serial port as a local TCP socket.
#
#  Why: the uploader already speaks SLCAN (the ASCII protocol on port 8090 over WiFi). The WiFi link drops
#  frames, and with 6 bytes per CAN frame a dropped frame costs a whole window. The dongle is ALSO on USB as a
#  CDC serial port, where the same SLCAN bytes arrive with no radio in between. This script is a dumb,
#  byte-exact pipe between a local TCP port and that COM port, so the uploader needs no change at all:
#
#      powershell -File tools\lcd-serial-bridge.ps1 -ComPort COM4 -TcpPort 8097
#      node tools\lcd-can-upload.js pack.bin --host 127.0.0.1 --port 8097 --kbps 500
#
#  Nothing is parsed or altered here: bytes in, bytes out, both directions, binary safe.
param(
    [string] $ComPort = 'COM4',
    [int]    $TcpPort = 8097,
    [int]    $Baud    = 921600
)
$ErrorActionPreference = 'Stop'

$sp = New-Object System.IO.Ports.SerialPort $ComPort, $Baud, 'None', 8, 'One'
$sp.ReadTimeout        = 50
$sp.WriteTimeout       = 2000
$sp.DtrEnable          = $true
$sp.RtsEnable          = $true
$sp.Open()
Write-Host ("serial open: $ComPort at $Baud 8N1")

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $TcpPort)
$listener.Start()
Write-Host ("bridge: tcp 127.0.0.1:$TcpPort  <->  $ComPort")

try {
    while ($true) {
        $client = $listener.AcceptTcpClient()
        $client.NoDelay = $true
        $stream = $client.GetStream()
        Write-Host ('client connected: ' + $client.Client.RemoteEndPoint)
        $buf = New-Object byte[] 8192
        try {
            while ($client.Connected) {
                # TCP -> COM
                if ($stream.DataAvailable) {
                    $n = $stream.Read($buf, 0, $buf.Length)
                    if ($n -le 0) { break }
                    $sp.Write($buf, 0, $n)
                }
                # COM -> TCP
                try {
                    $m = $sp.BytesToRead
                    if ($m -gt 0) {
                        if ($m -gt $buf.Length) { $m = $buf.Length }
                        $tmp = New-Object byte[] $m
                        [void]$sp.Read($tmp, 0, $m)
                        $stream.Write($tmp, 0, $m)
                        $stream.Flush()
                    }
                } catch [TimeoutException] { }
                if (-not $stream.DataAvailable -and $sp.BytesToRead -eq 0) { Start-Sleep -Milliseconds 2 }
            }
        } catch {
            Write-Host ('client gone: ' + $_.Exception.Message)
        } finally {
            try { $client.Close() } catch { }
        }
    }
} finally {
    $listener.Stop()
    if ($sp.IsOpen) { $sp.Close() }
}
