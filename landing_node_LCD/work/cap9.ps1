#
#  cap9.ps1 -- capture the node console at the V3.x application rate, writing as bytes arrive.
#
#  firmware_2/app/uart.h:26   #define UART_BAUD 921600UL
#  (capture-boot.ps1 hard-codes 115200, which is the V2.1 rate; at V3.x that reads 921600 as garbage -
#   that is exactly the "3??x/q{?" text it saved.)
#
#  capture-boot.ps1:27 warns that DTR is BOOT0 through R23/C19 and must be held LOW (= DtrEnable true) so a
#  reset lands in the application and not in the loader.
#
param([string] $Com = 'COM5', [int] $Baud = 921600, [int] $Sec = 90, [string] $Out = 'C:/Temp/cap9.txt')
$ErrorActionPreference = 'Continue'

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 100
    $sp.DtrEnable = $true          # BOOT0 low: normal boot
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Set-Content -LiteralPath $Out -Value ('cannot open ' + $Com + ' at ' + $Baud + ': ' + $_.Exception.Message)
    exit 3
}

Set-Content -LiteralPath $Out -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Com + ' @ ' + $Baud + ' for ' + $Sec + ' s')
$all = New-Object System.Collections.Generic.List[byte]
$sw = [Diagnostics.Stopwatch]::StartNew()
$lastWrite = 0

while ($sw.ElapsedMilliseconds -lt ($Sec * 1000)) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $all.Add($tmp[$i]) }
    } else {
        Start-Sleep -Milliseconds 10
    }

    # rewrite the file every ~1.5 s or on the first bytes, so the banner is visible while it is still running
    if ($all.Count -gt 0 -and ($sw.ElapsedMilliseconds - $lastWrite) -gt 1500) {
        $lastWrite = $sw.ElapsedMilliseconds
        $txt = -join ($all | ForEach-Object { if ($_ -eq 13 -or $_ -eq 10 -or ($_ -ge 32 -and $_ -lt 127)) { [char]$_ } else { '.' } })
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Com + ' @ ' + $Baud + '  ' + $all.Count + ' B')
        foreach ($l in ($txt -split "`r?`n")) { if ($l) { $lines.Add($l) } }
        $lines | Set-Content -LiteralPath $Out -Encoding utf8
    }
}

$sp.Close()
$txt = -join ($all | ForEach-Object { if ($_ -eq 13 -or $_ -eq 10 -or ($_ -ge 32 -and $_ -lt 127)) { [char]$_ } else { '.' } })
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Com + ' @ ' + $Baud + '  DONE  ' + $all.Count + ' B')
foreach ($l in ($txt -split "`r?`n")) { if ($l) { $lines.Add($l) } }
$lines | Set-Content -LiteralPath $Out -Encoding utf8
