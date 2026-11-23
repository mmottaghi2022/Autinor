#
#  rom-autoenter.ps1 -- enter the ST ROM loader without a jumper or a reset button.
#
#      powershell -File tools\rom-autoenter.ps1 -Port COM5
#
#  The vendor's Programmer20-8-1400.exe drives BOOT0 and RESET through FTD2XX, so a programming lead
#  usually has those two wires on the adapter's DTR/RTS (or CBUS) outputs. Which line is which, and
#  whether it is inverted, we do not know - so this tries the four combinations and reports the one
#  that makes the loader answer 0x79 to a 0x7F sync.
#
#  READ-ONLY: it never erases or writes. The worst case is a reset of the board.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200
)

$ErrorActionPreference = 'Continue'
$f = 'D:\Projects\Autinor\tools\out\rom-autoenter.txt'
Set-Content -LiteralPath $f -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + ' on ' + $Port) -Encoding utf8
$ACK = 0x79

try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::Even, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 300
    $sp.WriteTimeout = 400
    $sp.Open()
} catch {
    Add-Content -LiteralPath $f ('cannot open ' + $Port + ': ' + $_.Exception.Message)
    Write-Output 'cannot open the port'; exit 3
}

function Read-One([int]$ms) {
    $end = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $end) {
        if ($sp.BytesToRead -gt 0) {
            $t = New-Object byte[] $sp.BytesToRead
            $n = $sp.Read($t, 0, $t.Length)
            if ($n -gt 0) { return $t[0] }
        }
        Start-Sleep -Milliseconds 5
    }
    return -1
}

function Try-Sync([int]$ms) {
    $end = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $end) {
        $sp.DiscardInBuffer()
        $sp.Write([byte[]]@(0x7F), 0, 1)
        if ((Read-One 200) -eq $ACK) { return $true }
        Start-Sleep -Milliseconds 60
    }
    return $false
}

# DTR/RTS are active-low at the chip: DtrEnable=$true means the line is asserted.
# We do not know which one is BOOT0, nor which polarity, so try all four.
$found = $null
foreach ($bootOnRts in @($true, $false)) {
    foreach ($bootActive in @($true, $false)) {

        $sp.DtrEnable = $false
        $sp.RtsEnable = $false
        Start-Sleep -Milliseconds 30

        # decide which physical line is BOOT0 and drive it to the "loader" level
        if ($bootOnRts) { $sp.RtsEnable = $bootActive; $bootLine = 'RTS' } else { $sp.DtrEnable = $bootActive; $bootLine = 'DTR' }
        $resetLine = if ($bootOnRts) { 'DTR' } else { 'RTS' }
        Start-Sleep -Milliseconds 50

        # pulse RESET: assert, hold, release - the chip latches BOOT0 on the release edge
        if ($resetLine -eq 'DTR') {
            $sp.DtrEnable = $true;  Start-Sleep -Milliseconds 80
            $sp.DtrEnable = $false; Start-Sleep -Milliseconds 20
        } else {
            $sp.RtsEnable = $true;  Start-Sleep -Milliseconds 80
            $sp.RtsEnable = $false; Start-Sleep -Milliseconds 20
        }
        Start-Sleep -Milliseconds 120

        $label = ('BOOT0=' + $bootLine + ($(if ($bootActive) { ' asserted' } else { ' released' })) + ', RESET=' + $resetLine + ' pulsed')
        if (Try-Sync 1200) {
            Add-Content -LiteralPath $f ('  FOUND: ' + $label)
            $found = $label
            break
        }
        Add-Content -LiteralPath $f ('  no sync with ' + $label)
    }
    if ($found) { break }
}

if ($found) {
    Add-Content -LiteralPath $f ('result: the ROM loader answers. Combination: ' + $found)
    Add-Content -LiteralPath $f 'the port is left with those lines asserted, so a following tool must re-assert them itself'
    Write-Output ('loader found: ' + $found)
    $sp.Close()
    exit 0
}

Add-Content -LiteralPath $f 'result: none of the four combinations worked.'
Add-Content -LiteralPath $f '  -> the adapter probably does not drive BOOT0/RESET at all.'
Add-Content -LiteralPath $f '  -> then: hold BOOT0 high on the PROGRAM header and briefly short RESET to GND.'
$sp.Close()
Write-Output 'no combination worked - see the log'
exit 1
