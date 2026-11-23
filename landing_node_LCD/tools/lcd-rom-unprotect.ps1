#
#  lcd-rom-unprotect.ps1 -- clear read-out protection (RDP level 1) on the target.
#
#  Evidence: 0x00/0x01/0x02 answer normally, but 0x11 READ -> NAK, 0x31 WRITE -> no answer and
#  0x43 ERASE -> NAK. Query commands working while every flash-touching command is refused is the
#  signature of RDP level 1. On STM32F1 the ROM loader clears it with 0x92 0x6D, which also mass-erases
#  the flash, after which read/write/erase all work.
#
#  This script only ARMS and UNPROTECTS - tools\lcd-flash-romloader.ps1 then does the programming.
#
param([string]$Port = 'COM5', [int]$Baud = 115200, [int]$WaitSec = 15, [switch]$NoArm)

$f = 'D:\Projects\Autinor\tools\out\unprotect.txt'
Set-Content -LiteralPath $f -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
$ACK = 0x79
$NAK = 0x1F
function Log([string]$s) { Add-Content -LiteralPath $f $s }
function Name([int]$b) { if ($b -eq $ACK) { 'ACK' } elseif ($b -eq $NAK) { 'NAK' } elseif ($b -lt 0) { 'silence' } else { '0x' + $b.ToString('X2') } }

# 1) arm the chip through D2XX (BOOT0 = RTS low, RESET = DTR pulse), then release the adapter
#    -NoArm skips this when the chip is already sitting in the loader (it stays there until a reset).
if (-not $NoArm) {
    # ftdi-arm-now.ps1 verifies the chip is really in the loader before it lets go of the adapter
    # (0x7F -> ACK/NAK), and it tries the polarity combination measured on this board first.
    & powershell -NoProfile -ExecutionPolicy Bypass -File 'D:\Projects\Autinor\landing_node_LCD\tools\ftdi-arm-now.ps1' | Out-Null
    $armLog = 'D:\Projects\Autinor\tools\out\ftdi-arm-now.txt'
    if (Test-Path -LiteralPath $armLog) { Get-Content -LiteralPath $armLog | Where-Object { $_ -notmatch '^===' } | ForEach-Object { Log ('  arm | ' + $_) } }
    Start-Sleep -Milliseconds 300
} else {
    Log 'arming skipped (-NoArm): using the loader state already in place'
}

$sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::Even, 8, [System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 300
# Do NOT touch DTR/RTS here. On this lead RTS is BOOT0 and DTR is RESET (PROGRAM header): setting
# RtsEnable = $false actively drives BOOT0 low, and the driver's port-open pulses NRST, so the chip
# would restart into the application and the loader would vanish - which is exactly the "silence"
# this script kept reporting. Leaving the lines untouched keeps the state the armer left in place
# (this is also why stm32flash, which never touches them, syncs fine straight after arming).
try { $sp.Open() } catch { Log ('cannot open ' + $Port + ': ' + $_.Exception.Message); exit 1 }

function Rd([int]$ms) {
    $end = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $end) { if ($sp.BytesToRead -gt 0) { return $sp.ReadByte() } ; Start-Sleep -Milliseconds 2 }
    return -1
}
function Send([byte[]]$b) { $sp.Write($b, 0, $b.Length); $sp.BaseStream.Flush(); Start-Sleep -Milliseconds 2 }

# 2) sync
$sync = -1
$deadline = (Get-Date).AddSeconds($WaitSec)
while ($sync -lt 0 -and (Get-Date) -lt $deadline) {
    $sp.DiscardInBuffer()
    Send ([byte[]](0x7F))
    $b = Rd 250
    if ($b -eq $ACK -or $b -eq $NAK) { $sync = $b }
}
Log ('sync: ' + (Name $sync))
if ($sync -lt 0) { $sp.Close(); Log 'RESULT: no sync'; exit 1 }
$sp.DiscardInBuffer()

# 3) 0x92 readout-unprotect  (this mass-erases the flash on F1)
Log '--- 0x92 readout unprotect ---'
Send ([byte[]](0x92, 0x6D))
$a1 = Rd 3000
Log ('  reply : ' + (Name $a1))
if ($a1 -eq $ACK) {
    $a2 = Rd 30000
    Log ('  finish: ' + (Name $a2))
} elseif ($a1 -eq $NAK) {
    Log '  refused - the flash is not read-protected, so this is not the blocker'
}
$sp.DiscardInBuffer()

# 4) re-check: does the flash answer a read now?
Log '--- 0x11 read 16 B @0x08000000 ---'
Send ([byte[]](0x11, 0xEE))
$r = Rd 800
Log ('  cmd   : ' + (Name $r))
if ($r -eq $ACK) {
    $ab = [byte[]](0x08, 0x00, 0x00, 0x00)
    Send ($ab + [byte[]](0x08))
    Log ('  addr  : ' + (Name (Rd 800)))
    Send ([byte[]](0x0F, 0xF0))
    Log ('  len   : ' + (Name (Rd 800)))
    $data = @()
    $end = (Get-Date).AddMilliseconds(1500)
    while ($data.Count -lt 16 -and (Get-Date) -lt $end) {
        $b = Rd 200
        if ($b -ge 0) { $data += $b }
    }
    Log ('  data  : ' + (($data | ForEach-Object { ([int]$_).ToString('X2') }) -join ' '))
}
$sp.Close()
Log 'done'
