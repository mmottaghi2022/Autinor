#
#  com-sniff.ps1 -- watch the LCD node's PROGRAM-header lead without hogging the port.
#
#      powershell -File tools\com-sniff.ps1 [-Port COM5] [-Minutes 15] [-ListenSec 1.2] [-GapSec 1.5]
#
#  The FT232R is ONE device: a COM port held open here is a COM port stm32flash cannot open ("Failed
#  to init device"). So this sniffer grabs the port for a short window, logs whatever arrives, closes
#  it again and stays quiet for a longer gap - the flasher wins the gaps.
#
#  Windows alternate between the two things the node can speak:
#      2 000 000 8N1  the application ("LCD node V2.0 alive", the 0xA5 frames of the protocol)
#        115 200 8E1  the ST ROM loader on the same pins (only just after a reset)
#
#  Everything is appended to tools\out\sniff.txt with a timestamp, as text and as hex.
#
param(
    [string]$Port = 'COM5',
    [int]$Minutes = 15,
    [double]$ListenSec = 1.2,
    [double]$GapSec = 1.5,
    [switch]$Ping
)

$log = 'D:\Projects\Autinor\tools\out\sniff.txt'
Add-Content -LiteralPath $log -Value ('=== sniff ' + $Port + ' started ' + (Get-Date).ToString('HH:mm:ss') +
                                     '  (window ' + $ListenSec + ' s / gap ' + $GapSec + ' s)')
function W([string]$s, [string]$colour = 'Gray') { Add-Content -LiteralPath $log $s; Write-Host $s -ForegroundColor $colour }

$deadline = (Get-Date).AddMinutes($Minutes)
$window = 0
$total = 0
while ((Get-Date) -lt $deadline) {
    $window++
    $baud = 2000000; $par = 'None'; $tag = 'app  '
    if (($window % 4) -eq 0) { $baud = 115200; $par = 'Even'; $tag = 'loader' }
    $sp = $null
    $bytes = New-Object 'System.Collections.Generic.List[byte]'
    $opened = $false
    try {
        $sp = New-Object System.IO.Ports.SerialPort $Port, $baud, ([System.IO.Ports.Parity]::$par), 8, ([System.IO.Ports.StopBits]::One)
        $sp.Handshake = [System.IO.Ports.Handshake]::None
        $sp.DtrEnable = $false          # RESET is DTR and BOOT0 is RTS on this lead: leave both alone
        $sp.RtsEnable = $false
        $sp.ReadTimeout = 60
        $sp.WriteTimeout = 200
        $sp.Open()
        $opened = $true
    } catch {
        # port busy (the flasher has it) - that is the point, just wait for the next gap
    }

    if ($opened) {
        # PING is read-only (the node answers with an IDENT frame), so asking for one cannot disturb
        # anything - and it turns a silent-but-alive node into a visible one.
        if ($Ping -and $baud -eq 2000000) {
            try {
                $p = [byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
                $sp.Write($p, 0, $p.Length)
            } catch { }
        }
        # 0x7F is the ST ROM loader's sync byte: if the chip is sitting in the loader (BOOT0 still high
        # after a flash) it answers 0x79 and we finally know why the application looks dead.
        if ($baud -eq 115200) {
            try {
                $p = [byte[]]@(0x7F)
                $sp.Write($p, 0, 1)
            } catch { }
        }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $ListenSec) {
            try {
                while ($sp.BytesToRead -gt 0) {
                    $buf = New-Object byte[] 512
                    $n = $sp.Read($buf, 0, 512)
                    for ($i = 0; $i -lt $n; $i++) { $bytes.Add($buf[$i]) }
                }
            } catch { }
            Start-Sleep -Milliseconds 20
        }
        try { $sp.Close() } catch { }
        try { $sp.Dispose() } catch { }
    }

    if ($bytes.Count -gt 0) {
        $total += $bytes.Count
        $sb = New-Object System.Text.StringBuilder
        foreach ($b in $bytes) {
            if ($b -eq 13) { [void]$sb.Append('\r') }
            elseif ($b -eq 10) { [void]$sb.Append('\n') }
            elseif ($b -ge 32 -and $b -lt 127) { [void]$sb.Append([char]$b) }
            else { [void]$sb.Append('\x' + $b.ToString('X2')) }
        }
        $hx = ($bytes | ForEach-Object { $_.ToString('X2') }) -join ' '
        if ($hx.Length -gt 900) { $hx = $hx.Substring(0, 900) + ' ...' }
        W ((Get-Date).ToString('HH:mm:ss') + '  [' + $tag + ' ' + $baud + ']  ' + $bytes.Count + ' B  ' + $sb.ToString()) 'Green'
        W ('            ' + $hx) 'DarkGray'
    }

    Start-Sleep -Milliseconds ([int]($GapSec * 1000))
}

W ('=== sniff finished ' + (Get-Date).ToString('HH:mm:ss') + '  windows=' + $window + ' bytes=' + $total) 'Cyan'
