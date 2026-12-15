#
#  serial-cmd.ps1 -- open the PROGRAM/console port, send a few ASCII bytes, print everything that comes back.
#
#      powershell -File tools\serial-cmd.ps1 -Port COM5 -Send 'L' -Sec 6
#
#  V2.1 console commands (firmware\app\proto.c):
#      'U'  link test          -> "U OK" on both carriers
#      'L'  LCD_SelfTest()     -> data-bus register/pad check, control pads, panel ID
#
#  DTR is asserted before Open(): on this lead DTR = BOOT0 through R23/C19, so leaving it deasserted parks
#  the strap high and the next reset would land in the ROM loader instead of the application.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200,
    [string]$Send = 'L',
    [int]$Sec = 6,
    [string]$Out = 'D:\Projects\Autinor\tools\out\serial-cmd.txt'
)

$ErrorActionPreference = 'Continue'
$log = New-Object System.Collections.Generic.List[string]
$log.Add('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Port + ' @ ' + $Baud + ' 8N1  send="' + $Send + '"  ' + $Sec + ' s')

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 100
    $sp.WriteTimeout = 500
    $sp.DtrEnable = $true
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    $log.Add('cannot open: ' + $_.Exception.Message)
    $log | Out-File -LiteralPath $Out -Encoding utf8
    Write-Output 'cannot open'
    exit 3
}

# whatever the node is already saying (heartbeat) is not the answer: drop it first
Start-Sleep -Milliseconds 300
try { $sp.DiscardInBuffer() } catch { }

$bytes = [Text.Encoding]::ASCII.GetBytes($Send)
$log.Add('tx: ' + ((($bytes | ForEach-Object { $_.ToString('X2') }) -join ' ')) + '   "' + $Send + '"')
$sp.Write($bytes, 0, $bytes.Length)

$start   = Get-Date
$all     = New-Object System.Collections.Generic.List[byte]
$lastRx  = Get-Date
while (((Get-Date) - $start).TotalSeconds -lt $Sec) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $all.Add($tmp[$i]) }
        $lastRx = Get-Date
    } else {
        Start-Sleep -Milliseconds 10
    }
}
$sp.Close()

if ($all.Count -eq 0) {
    $log.Add('rx: nothing (0 B)')
} else {
    $log.Add('rx: ' + $all.Count + ' B')
    for ($o = 0; $o -lt $all.Count; $o += 32) {
        $chunk = $all.GetRange($o, [math]::Min(32, $all.Count - $o))
        $asc = -join ($chunk | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
        $log.Add(('    {0}  {1}' -f $asc, (($chunk | ForEach-Object { $_.ToString('X2') }) -join ' ')))
    }
    $txt = -join ($all | ForEach-Object { if ($_ -eq 13 -or $_ -eq 10) { [char]$_ } elseif ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '?' } })
    $log.Add('--- text ---')
    foreach ($line in ($txt -split "`r?`n")) { if ($line) { $log.Add($line) } }
}

$log | Out-File -LiteralPath $Out -Encoding utf8
Write-Output ('done - see ' + $Out)
