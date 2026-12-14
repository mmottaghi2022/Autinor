#
#  com-listen.ps1 -- open a COM port, listen, optionally send bytes, then report what arrived.
#
#      powershell -File tools\com-listen.ps1 [-Port COM5] [-Baud 115200] [-Sec 5]
#                                             [-Send 55] [-SendAt 2] [-HexDump]
#
#  DTR and RTS are left DEASSERTED on this adapter: they are RESET and BOOT0 on the LCD node's
#  PROGRAM header, so touching them would reset the board or pull it into the ROM loader. Everything
#  here is passive listening plus whatever -Send asks for.
#
#  Output goes to the console and to tools\out\com-listen.txt, as text (control characters escaped)
#  and, with -HexDump, as bytes.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200,
    [ValidateSet('None', 'Even', 'Odd', 'Mark', 'Space')][string]$Parity = 'None',
    [int]$Sec = 5,
    [string]$Send = '',
    [double]$SendAt = 2.0,
    [switch]$HexDump
)

$log = 'D:\Projects\Autinor\tools\out\com-listen.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Port + ' ' + $Baud + ' 8N1')
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, ([System.IO.Ports.Parity]::$Parity), 8, ([System.IO.Ports.StopBits]::One)
$sp.Handshake = [System.IO.Ports.Handshake]::None
# DTR = BOOT0 on this lead: ASSERTED (pin LOW) = BOOT0 low = application, RELEASED (pin HIGH) = ROM loader.
# Assert it before opening, or the port is opened with BOOT0 high and the node sits in the loader - silent
# console, silent bus, which reads exactly like "the board is dead".
$sp.DtrEnable = $true
$sp.RtsEnable = $false
$sp.ReadTimeout = 100
$sp.WriteTimeout = 500
try { $sp.Open() } catch { W ('RESULT: cannot open ' + $Port + ' - ' + $_.Exception.Message); exit 1 }
W ('port open, listening  (' + $Baud + ' 8' + $Parity.Substring(0, 1) + '1)')

$bytes = New-Object System.Collections.Generic.List[byte]
$sent = $false
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt $Sec) {
    if (-not $sent -and $Send -and $sw.Elapsed.TotalSeconds -ge $SendAt) {
        $hex = ($Send -replace '[^0-9A-Fa-f]', '')
        $out = New-Object byte[] ($hex.Length / 2)
        for ($i = 0; $i -lt $out.Length; $i++) { $out[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16) }
        $sp.Write($out, 0, $out.Length)
        W ('sent ' + $out.Length + ' B: ' + (($out | ForEach-Object { $_.ToString('X2') }) -join ' '))
        $sent = $true
    }
    try {
        while ($sp.BytesToRead -gt 0) {
            $buf = New-Object byte[] 512
            $n = $sp.Read($buf, 0, 512)
            for ($i = 0; $i -lt $n; $i++) { $bytes.Add($buf[$i]) }
        }
    } catch { }
    Start-Sleep -Milliseconds 30
}
$sp.Close()

W ('received ' + $bytes.Count + ' bytes in ' + $Sec + ' s')
if ($bytes.Count -gt 0) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) {
        if ($b -eq 13) { [void]$sb.Append('\r') }
        elseif ($b -eq 10) { [void]$sb.Append('\n') }
        elseif ($b -eq 9) { [void]$sb.Append('\t') }
        elseif ($b -ge 32 -and $b -lt 127) { [void]$sb.Append([char]$b) }
        else { [void]$sb.Append('\x' + $b.ToString('X2')) }
    }
    W ('text   : ' + $sb.ToString())
    if ($HexDump) {
        $hx = ($bytes | ForEach-Object { $_.ToString('X2') }) -join ' '
        if ($hx.Length -gt 1200) { $hx = $hx.Substring(0, 1200) + ' ...' }
        W ('hex    : ' + $hx)
    }
}
W 'RESULT: done'
