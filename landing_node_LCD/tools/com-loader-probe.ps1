#
#  com-loader-probe.ps1 -- arm over D2XX, then speak to the ROM loader through the COM port
#  ourselves, to find out why stm32flash says "Failed to init device" on this lead.
#
#      powershell -File tools\com-loader-probe.ps1 [-Port COM5] [-Baud 115200]
#
#  The D2XX handle and the COM port cannot be open at the same time (one FT232R), so this is the
#  exact handoff stm32flash performs: arm the chip, close the D2XX handle, open the VCP port, sync.
#  If 0x7F gets no 0x79 here either, the COM path is dead on arrival and the D2XX path is the only
#  one worth fixing.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200
)

$log = 'D:\Projects\Autinor\tools\out\com-loader-probe.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }
function Hex([byte[]]$b) { if ($b.Length -eq 0) { '(nothing)' } else { ($b | ForEach-Object { $_.ToString('X2') }) -join ' ' } }

# ---- 1. arm over D2XX and let go ----
$arm = Join-Path $PSScriptRoot 'ftdi-arm-now.ps1'
if (-not (Test-Path -LiteralPath $arm)) { W ('RESULT: missing ' + $arm); exit 1 }
& powershell -NoProfile -ExecutionPolicy Bypass -File $arm | Out-Null
$armLog = 'D:\Projects\Autinor\tools\out\ftdi-arm-now.txt'
if (Test-Path -LiteralPath $armLog) {
    Get-Content -LiteralPath $armLog | Where-Object { $_ -notmatch '^===' } | ForEach-Object { W ('  arm | ' + $_) }
}
Start-Sleep -Milliseconds 200

# ---- 2. open the VCP port exactly as stm32flash would ----
$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, ([System.IO.Ports.Parity]::Even), 8, ([System.IO.Ports.StopBits]::One)
$sp.Handshake = [System.IO.Ports.Handshake]::None
$sp.DtrEnable = $false
$sp.RtsEnable = $false
$sp.ReadTimeout = 400
$sp.WriteTimeout = 400
try { $sp.Open() } catch { W ('RESULT: cannot open ' + $Port + ' - ' + $_.Exception.Message); exit 1 }
W ('port     : ' + $Port + ' ' + $Baud + ' 8E1 opened (DTR/RTS low, as stm32flash leaves them)')

function Read-Burst([int]$ms) {
    $list = New-Object System.Collections.Generic.List[byte]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        try {
            $b = $sp.ReadByte()
            if ($b -ge 0) { $list.Add([byte]$b) }
        } catch { }
    }
    return , $list.ToArray()
}

# ---- 3. sync: up to 12 isolated 0x7F bytes ----
$got = @()
for ($i = 0; $i -lt 12; $i++) {
    $sp.DiscardInBuffer()
    $sp.Write([byte[]]@(0x7F), 0, 1)
    Start-Sleep -Milliseconds 60
    $r = Read-Burst 120
    if ($r.Length -gt 0) { $got += $r; break }
}
W ('sync     : ' + (Hex $got) + '   (0x79 = ACK, 0x1F = NAK, nothing = the chip is not listening)')
if ($got.Length -eq 0 -or $got[0] -ne 0x79) {
    W 'RESULT: COM path cannot reach the loader - the VCP open drops BOOT0, use D2XX'
    $sp.Close()
    exit 1
}

# ---- 4. Get: ACK, N, version, command list ----
$sp.DiscardInBuffer()
$sp.Write([byte[]]@(0x00, 0xFF), 0, 2)
$r = Read-Burst 500
W ('get      : ' + (Hex $r))

# ---- 5. does it take the write command pair? ----
$sp.DiscardInBuffer()
$sp.Write([byte[]]@(0x31, 0xCE), 0, 2)
$r = Read-Burst 600
W ('0x31     : ' + (Hex $r))

W 'RESULT: COM path reached the loader (see the bytes above)'
$sp.Close()
