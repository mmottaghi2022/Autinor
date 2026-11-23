#
#  rom-probe.ps1 -- prove the ST ROM loader link without touching the flash.
#
#      powershell -File tools\out\rom-probe.ps1                 auto-detect the port
#      powershell -File tools\out\rom-probe.ps1 -Port COM5
#
#  Sends only the two READ-ONLY commands of ST AN3155:
#      0x7F                    sync          -> 0x79
#      0x00 0xFF               GET           -> 0x79, N=11, version, 11 command bytes, 0x79
#  No erase, no write, no jump. Safe to run on a board whose content must survive.
#
param(
    [string]$Port = '',
    [int]$Baud = 115200
)

$ErrorActionPreference = 'Stop'

function Ports {
    $k = 'HKLM:\HARDWARE\DEVICEMAP\SERIALCOMM'
    $out = @()
    if (Test-Path $k) {
        $p = Get-ItemProperty $k
        foreach ($n in $p.PSObject.Properties.Name) {
            if ($n -notlike 'PS*') { $out += [pscustomobject]@{ device = $n; port = $p.$n } }
        }
    }
    return $out
}

Write-Output '--- serial ports present ---'
$list = Ports
if (-not $list) { Write-Output '  (none)'; exit 2 }
$list | ForEach-Object { Write-Output ('  ' + $_.device + ' = ' + $_.port) }

if (-not $Port) {
    $usb = $list | Where-Object { $_.device -like '*VCP*' -or $_.device -like 'Serial*' } | Select-Object -First 1
    if ($usb) { $Port = $usb.port } else { $Port = ($list | Select-Object -Last 1).port }
}
Write-Output ('--- probing ' + $Port + ' at ' + $Baud + ' 8E1 (ST ROM loader) ---')

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::Even, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 400
    $sp.WriteTimeout = 500
    $sp.DtrEnable = $false
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Write-Output ('  cannot open ' + $Port + ': ' + $_.Exception.Message)
    exit 3
}

function Read-N([int]$n, [int]$ms) {
    $buf = New-Object System.Collections.Generic.List[byte]
    $end = (Get-Date).AddMilliseconds($ms)
    while ($buf.Count -lt $n -and (Get-Date) -lt $end) {
        if ($sp.BytesToRead -gt 0) {
            $tmp = New-Object byte[] $sp.BytesToRead
            $got = $sp.Read($tmp, 0, $tmp.Length)
            for ($i = 0; $i -lt $got; $i++) { $buf.Add($tmp[$i]) }
        } else { Start-Sleep -Milliseconds 5 }
    }
    return $buf.ToArray()
}

$ack = $false
for ($try = 1; $try -le 5 -and -not $ack; $try++) {
    $sp.DiscardInBuffer()
    $sp.Write([byte[]]@(0x7F), 0, 1)
    $r = Read-N 1 300
    if ($r.Count -ge 1) {
        Write-Output ('  try ' + $try + ': 0x' + $r[0].ToString('X2') + $(if ($r[0] -eq 0x79) { '  <- ACK: ROM loader is listening' } else { '  (expected 0x79)' }))
        if ($r[0] -eq 0x79) { $ack = $true }
    } else {
        Write-Output ('  try ' + $try + ': nothing back (' + $sp.BytesToRead + ' bytes in buffer)')
    }
    Start-Sleep -Milliseconds 120
}

if (-not $ack) {
    Write-Output '--- no ACK. Checks, in order of likelihood ---'
    Write-Output '  1. BOOT0 must be HIGH while RESET is released, otherwise the application runs'
    Write-Output '     (the application answers at 2 Mbaud, not 115200 8E1)'
    Write-Output '  2. TX/RX crossed: adapter TX -> board RXD, adapter RX -> board TXD'
    Write-Output '  3. GND shared between adapter and board'
    Write-Output '  4. parity: the ROM loader is 8E1 and ignores 8N1'
    $sp.Close()
    exit 1
}

# GET: read-only capability list
$sp.Write([byte[]]@(0x00, 0xFF), 0, 2)
$hdr = Read-N 2 600
if ($hdr.Count -lt 2 -or $hdr[0] -ne 0x79) {
    Write-Output '  GET: no answer (unexpected after a successful sync)'
    $sp.Close()
    exit 1
}
$n = $hdr[1]
$body = Read-N ($n + 2) 800
$version = if ($body.Count -ge 1) { $body[0] } else { 0 }
Write-Output ('  GET: ' + $n + ' bytes follow, bootloader version 0x' + $version.ToString('X2') + ' (0x31 = v3.1, 0x22 = v2.2)')
if ($body.Count -ge ($n + 2)) {
    $names = @{
        0x00 = 'GET'; 0x01 = 'GET-VERSION'; 0x02 = 'GET-ID'; 0x11 = 'READ'; 0x21 = 'GO';
        0x31 = 'WRITE'; 0x43 = 'ERASE'; 0x44 = 'ERASE-EXT'; 0x63 = 'WRITE-PROTECT';
        0x73 = 'WRITE-UNPROTECT'; 0x82 = 'READOUT-PROTECT'; 0x92 = 'READOUT-UNPROTECT';
        0x50 = 'GET-CHECKSUM'
    }
    $cmds = @()
    for ($i = 1; $i -le $n; $i++) {
        $c = $body[$i]
        $cmds += ('0x' + $c.ToString('X2') + ' ' + $(if ($names.ContainsKey([int]$c)) { $names[[int]$c] } else { '?' }))
    }
    Write-Output ('  commands: ' + ($cmds -join ', '))
    Write-Output ('  final ACK: 0x' + $body[$n + 1].ToString('X2') + $(if ($body[$n + 1] -eq 0x79) { ' (ok)' } else { ' (expected 0x79)' }))
}
$sp.Close()
Write-Output '--- link proven, read-only. Nothing was erased. ---'
