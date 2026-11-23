#
#  lcd-usb-port.ps1 -- find the LCD node's Mini-USB port (V2.1) and optionally PING it over it.
#
#      powershell -File tools\lcd-usb-port.ps1
#      powershell -File tools\lcd-usb-port.ps1 -Ping
#
#  V2.1 puts a CDC-ACM device on the board's own Mini-USB, so the node appears as a "USB Serial
#  Device (COMx)" with no adapter, no .inf and no BOOT0/RESET lines (docs\lcd-node-v2.1-milestone.md).
#  This script reports what Windows bound; -Ping then runs the normal lcd-ping.ps1 against that port,
#  which is the M3 acceptance test of the same document.
#
param(
    [switch]$Ping,
    [int]$Sec = 2
)

$ErrorActionPreference = 'Continue'
$log = 'D:\Projects\Autinor\tools\out\lcd-usb-port.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss')) -Encoding utf8
function W([string]$s) { Add-Content -LiteralPath $log $s -Encoding utf8; Write-Host $s }

# Match by hardware id first (0x0483:0x5740 is what usb.c reports), then fall back to the friendly
# name, because the description differs between Windows builds.
$found = @()
foreach ($d in (Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)) {
    $id = [string]$d.InstanceId
    $fn = [string]$d.FriendlyName
    if (($id -match 'VID_0483&PID_5740') -or ($fn -match 'USB Serial Device')) {
        if ($fn -match '\((COM\d+)\)') {
            $found += [pscustomobject]@{ Port = $matches[1]; Name = $fn }
        }
    }
}

W ('ports present: ' + (([System.IO.Ports.SerialPort]::GetPortNames()) -join ', '))
if ($found.Count -eq 0) {
    W 'RESULT: no CDC port. Is the Mini-USB cable in, the node powered, and the image V2.1 or later?'
    W '        (a V2.0 image has no USB stack at all - docs\lcd-node-v2.1-milestone.md §0)'
    exit 3
}
foreach ($f in $found) { W ('node CDC port: ' + $f.Port + '  [' + $f.Name + ']') }

if (-not $Ping) { W 'RESULT: port found (use -Ping to talk to the node)'; exit 0 }

$port = $found[0].Port
$pingTool = Join-Path $PSScriptRoot 'lcd-ping.ps1'
& powershell -NoProfile -ExecutionPolicy Bypass -File $pingTool -Port $port -Sec $Sec
$code = $LASTEXITCODE
W ('lcd-ping.ps1 -Port ' + $port + ' exited ' + $code)
if ($code -eq 0) { W 'RESULT: the node answered over the Mini-USB (M3 passed)'; exit 0 }
W 'RESULT: the port exists but the node did not answer - see the decode above'
exit 1
