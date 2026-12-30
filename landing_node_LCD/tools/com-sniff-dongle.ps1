param([string]$Port = 'COM4', [int]$Minutes = 15)
# Passive capture of the dongle's USB-CDC port (9600 8N1 = the iCAN ASCII link).
# Whatever the vendor tool sends on the dongle UART arrives here.  NOTHING is written to the port.
$out = Join-Path $PSScriptRoot 'out\uart-sniff.log'
$sp = New-Object System.IO.Ports.SerialPort $Port, 9600, 'None', 8, 'One'
$sp.Handshake = [System.IO.Ports.Handshake]::None
$sp.ReadTimeout = 100
$sp.DtrEnable = $false
$sp.RtsEnable = $false
$sp.Open()
Add-Content -LiteralPath $out -Value ("# com sniff start " + (Get-Date).ToString('HH:mm:ss.fff') + " on $Port (9600 8N1, read-only)")
# the dongle boots in SLCAN (CAN) mode: 'B' switches it to the transparent USB <-> UART0 bridge,
# which is what makes the iCAN board's UART traffic visible here.  Leave with ESC 'b' at the end.
# 2026-12-28: the SLCAN command parser is line-terminated (slcan.c:772, '\r' or '\n' ends a command),
# so a bare 'B' was never executed at all - it must be sent with CR.  "B<rate>" also sets the UART rate
# (default DONGLE_BRIDGE_BAUD = 9600 = the iCAN link rate); the confirmation is
#   "# bridge open 9600 8N1 on GPIO13/14 - ESC b to leave"
$sp.Write("B9600`r")
Start-Sleep -Milliseconds 300
Add-Content -LiteralPath $out -Value ("# sent 'B9600 CR' -> bridge mode ") 
$end = (Get-Date).AddMinutes($Minutes)
while ((Get-Date) -lt $end) {
    $n = $sp.BytesToRead
    if ($n -gt 0) {
        $buf = New-Object byte[] $n
        $r = $sp.Read($buf, 0, $n)
        $hex = ($buf[0..($r - 1)] | ForEach-Object { $_.ToString('x2') }) -join ' '
        $asc = -join ($buf[0..($r - 1)] | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
        Add-Content -LiteralPath $out -Value ((Get-Date).ToString('HH:mm:ss.fff') + " RX $r B  $hex  |$asc|")
    } else { Start-Sleep -Milliseconds 25 }
}
try { $sp.Write([byte[]]@(0x1B, 0x62)) } catch { }   # ESC 'b' = leave the bridge, back to SLCAN
Start-Sleep -Milliseconds 200
$sp.Close()
Add-Content -LiteralPath $out -Value ("# com sniff end " + (Get-Date).ToString('HH:mm:ss.fff'))
