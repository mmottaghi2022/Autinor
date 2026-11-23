#
#  lcd-who.ps1 -- which one is on the wire: the ROM loader, or the V2.0 application?
#
#      powershell -File tools\lcd-who.ps1 [-Port COM5]
#
#  Two independent questions, because they use different settings:
#     * ROM loader  : 115200 8E1, answers 0x7F with 0x79 (ACK, freshly reset) or 0x1F (NAK, in command mode)
#     * application : 2 000 000 8N1, answers 0xA5 + PING with an IDENT frame
#  Anything at all is also reported in hex, so a wrong baud still shows up as garbage rather than silence.
#
param([string]$Port = '')

$log = 'D:\Projects\Autinor\tools\out\lcd-who.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

if (-not $Port) {
    foreach ($d in (Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)) {
        if ($d.InstanceId -like 'FTDIBUS*' -and $d.FriendlyName -match '\((COM\d+)\)') { $Port = $matches[1]; break }
    }
}
if (-not $Port) { $Port = 'COM5' }
W ('port: ' + $Port + '   (present: ' + ([System.IO.Ports.SerialPort]::GetPortNames() -join ', ') + ')')

function Try-Port([int]$baud, [string]$parity, [byte[]]$send, [int]$sec, [string]$what) {
    $sp = $null
    try {
        $p = if ($parity -eq 'Even') { [System.IO.Ports.Parity]::Even } else { [System.IO.Ports.Parity]::None }
        $sp = New-Object System.IO.Ports.SerialPort($Port, $baud, $p, 8, [System.IO.Ports.StopBits]::One)
        $sp.ReadTimeout = 200
        $sp.DtrEnable = $false
        $sp.RtsEnable = $false
        $sp.Open()
    } catch {
        W ('  [' + $what + '] cannot open: ' + $_.Exception.Message)
        return
    }
    $sp.DiscardInBuffer()
    if ($send -and $send.Length) { $sp.Write($send, 0, $send.Length); $sp.BaseStream.Flush() }

    $buf = New-Object System.Collections.Generic.List[byte]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $sec) {
        if ($sp.BytesToRead -gt 0) {
            $tmp = New-Object byte[] $sp.BytesToRead
            $n = $sp.Read($tmp, 0, $tmp.Length)
            for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
        } else { Start-Sleep -Milliseconds 20 }
    }
    $sp.Close()

    $rx = $buf.ToArray()
    W ('  [' + $what + '] ' + $baud + ' ' + $parity + ' sent ' + $send.Length + ' B -> received ' + $rx.Length + ' B' +
       $(if ($rx.Length) { ': ' + (((@($rx)) | Select-Object -First 40 | ForEach-Object { $_.ToString('X2') }) -join ' ') } else { '' }))
}

# 1) ROM loader?
Try-Port 115200 'Even' ([byte[]]@(0x7F)) 2 'loader 8E1'

# 2) application?
Try-Port 2000000 'None' ([byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)) 4 'app 2 Mbaud'

# 3) wrong-rate sanity: same PING at 115200 8N1, in case UART_Init did not take
Try-Port 115200 'None' ([byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)) 2 'app 115200'
W 'done'
