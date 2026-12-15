#
#  raw-once.ps1 -- dump EVERYTHING the dongle sends back, unfiltered, for one frame of each kind.
#
#  PING answers, BEGIN does not. That means the frame is either not transmitted, answered in a shape my
#  parser does not expect, or dropped by the node's protocol handler. So: no parsing, just raw bytes.
#
param([string] $Com = 'COM4', [int] $Baud = 115200, [int] $Wait = 1500)
$ErrorActionPreference = 'Stop'

$sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 60; $sp.WriteTimeout = 1500
$sp.DtrEnable = $false; $sp.RtsEnable = $false
$sp.Open()

function Vis([string]$s) {
    if (-not $s) { return '(nothing)' }
    return (($s -replace "`a", '\a') -replace "`r", '\r' -replace "`n", '\n' -replace "`t", '\t')
}
function Grab([int]$ms) {
    $acc = ''
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) {
        try { $acc += [string]$sp.ReadExisting() } catch { }
        Start-Sleep -Milliseconds 20
    }
    return $acc
}
function Shot([string]$label, [string]$frame, [int]$ms = 1200) {
    [void](Grab 120)                                   # clear the line
    if ($frame) { $sp.Write($frame + "`r") }
    $r = Grab $ms
    Write-Host ('  ' + $label.PadRight(22) + '-> ' + (Vis $r))
}

Write-Host '=== raw dump, 500 kbit/s, COM4'
Shot 'V'                'V' 400
Shot 'C'                'C' 300
Shot 'S6'               'S6' 300
Shot 'O'                'O' 500
Shot 'P'                'P' 400
Write-Host ''
Write-Host '  -- one frame of each kind, 1.2 s of raw reply each'
Shot 'PING 0x2A0'       ('t2A08' + '0100000000000000')
Shot 'doctor 0x7E0'     ('t7E08' + '0000010000000000')
Shot 'BEGIN obj1 1625B' ('t2A08' + '0201' + '5906' + 'A4A8A66C')
Shot 'BEGIN raw hex'    ('t2A08' + '0201000000000000')
Shot 'listen only'      ''
Write-Host ''
Shot 'P'                'P' 400
Shot 'C'                'C' 200
try { $sp.Close() } catch { }
