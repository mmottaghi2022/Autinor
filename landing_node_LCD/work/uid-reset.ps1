#
#  uid-reset.ps1 -- pulse RESET and read the node's 96-bit UID off its boot banner.
#
#  The sequence is the one proven in tools/lcd-flash-stm32flash.ps1:126-132:
#      DtrEnable = $true   -> BOOT0 LOW  = the application (not the ROM loader)
#      RtsEnable  = $true  -> RESET asserted;  80 ms later $false -> the reset pulse
#      listen at 921600    -> UART_BAUD in firmware_2/app/uart.h:26
#  main.c:275-292 then prints
#      LCD node V3.3 alive
#      id: uid=AABBCCDDEEFF001122334455
#
param([string] $Com = 'COM5', [int] $Baud = 921600, [int] $Sec = 10, [string] $Out = 'C:/Temp/uidr.txt')
$ErrorActionPreference = 'Continue'

$log = New-Object System.Collections.Generic.List[string]
function W([string]$s) { $log.Add($s); $log | Set-Content -LiteralPath $Out -Encoding utf8; Write-Host $s }

W ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Com + ' @ ' + $Baud)

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 100
    $sp.DtrEnable = $true          # BOOT0 LOW  -> application
    $sp.RtsEnable = $false         # RESET not asserted
    $sp.Open()
} catch {
    W ('cannot open ' + $Com + ': ' + $_.Exception.Message)
    exit 3
}

Start-Sleep -Milliseconds 150
[void]$sp.ReadExisting()                       # drop anything already buffered
W '  pulsing RESET (RTS 80 ms, BOOT0 held low)'
$sp.RtsEnable = $true; Start-Sleep -Milliseconds 80; $sp.RtsEnable = $false

$all = ''
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt ($Sec * 1000)) {
    try { $c = $sp.ReadExisting(); if ($c) { $all += $c } } catch { }
    Start-Sleep -Milliseconds 40
    if ($all -match 'uid=([0-9A-Fa-f]{24})') { break }
}
try { $sp.Close() } catch { }

foreach ($l in ($all -split "`r?`n")) { if ($l) { W ('  | ' + $l) } }

$m = [regex]::Match($all, 'uid=([0-9A-Fa-f]{24})')
W ''
if ($m.Success) {
    $uid = $m.Groups[1].Value.ToUpper()
    W ('UID = ' + $uid)
    $b0 = [Convert]::ToByte($uid.Substring(0, 2), 16); $b1 = [Convert]::ToByte($uid.Substring(2, 2), 16)
    $b2 = [Convert]::ToByte($uid.Substring(4, 2), 16); $b3 = [Convert]::ToByte($uid.Substring(6, 2), 16)
    $tag = [uint32]$b0 -bor ([uint32]$b1 -shl 8) -bor ([uint32]$b2 -shl 16) -bor ([uint32]$b3 -shl 24)
    W ('TARGET tag = 0x' + ('{0:X8}' -f $tag))
    W ('TARGET  : 0B ' + $uid.Substring(0, 8) + ' 01 <genlo> <genhi>')
    W ('UID_LO  : 0C ' + $uid.Substring(0, 12) + ' 01')
    W ('UID_HI  : 0D ' + $uid.Substring(12, 12) + ' 01')
} else {
    W 'no uid= line in the capture'
    W ('  ' + $all.Length + ' byte(s) received')
}
