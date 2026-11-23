#
#  capture-boot.ps1 -- save everything the node says on COM5 for 20 s, then write it to tools\out\boot.txt
#
#  Run it from capture-boot.cmd (double-click), then POWER-CYCLE the node while it is listening: the boot
#  trace is only printed once, right after reset, so the capture has to be open before the node starts.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200,
    [int]$Sec = 40,
    [string]$Out = 'D:\Projects\Autinor\tools\out\boot.txt'
)

$ErrorActionPreference = 'Continue'
$log = New-Object System.Collections.Generic.List[string]

# the vendor programmer keeps the port open after flashing
foreach ($p in (Get-Process -Name 'Programmer20-8-1400' -ErrorAction SilentlyContinue)) {
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 500

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 150
    $sp.DtrEnable = $true          # DTR = BOOT0 (through R23/C19): keep it LOW or the reset lands in the loader
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Write-Host ('CANNOT OPEN ' + $Port + ': ' + $_.Exception.Message) -ForegroundColor Red
    $log.Add('cannot open: ' + $_.Exception.Message)
    $log | Set-Content -LiteralPath $Out -Encoding utf8
    Read-Host 'press Enter to close'
    exit 3
}

Write-Host ''
Write-Host ('LISTENING on ' + $Port + ' at ' + $Baud + ' for ' + $Sec + ' s') -ForegroundColor Green
Write-Host 'Now switch the 24 V OFF and back ON.' -ForegroundColor Yellow
Write-Host ''

$all = New-Object System.Collections.Generic.List[byte]
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt ($Sec * 1000)) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $all.Add($tmp[$i]) }
    } else {
        Start-Sleep -Milliseconds 10
    }
    $left = $Sec - [int]$sw.Elapsed.TotalSeconds
    Write-Host ("`r  " + $left + ' s left, ' + $all.Count + ' bytes received   ') -NoNewline
}
$sp.Close()

$txt = -join ($all | ForEach-Object { if ($_ -eq 13 -or $_ -eq 10) { [char]$_ } elseif ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '?' } })
$log.Add(('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Port + ' @ ' + $Baud + '  ' + $all.Count + ' B'))
foreach ($line in ($txt -split "`r?`n")) { if ($line) { $log.Add($line) } }
$log | Set-Content -LiteralPath $Out -Encoding utf8

Write-Host ''
Write-Host ('saved ' + $all.Count + ' byte(s) to ' + $Out) -ForegroundColor Green
$log | ForEach-Object { Write-Host $_ }
Read-Host 'press Enter to close'
