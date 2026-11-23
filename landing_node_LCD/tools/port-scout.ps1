#
#  port-scout.ps1 -- what is the chip doing right now on this port?
#
#  Tries, in order, the three things that can answer on the PROGRAM header:
#    1. ST ROM loader      115200 8E1   -> 0x79 to a 0x7F sync
#    2. our bootloader     2 Mbaud 8N1  -> 0xA5-framed frames / an ACK on PING
#    3. the vendor app     2 Mbaud 8N1  -> its boot banner as ASCII
#
param([string]$Port = 'COM5')

$ErrorActionPreference = 'Continue'
$f = 'D:\Projects\Autinor\tools\out\port-scout.txt'
Set-Content -LiteralPath $f -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + ' on ' + $Port) -Encoding utf8

function Open([int]$baud, [string]$parity) {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $baud, $parity, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 300
    $sp.WriteTimeout = 500
    $sp.DtrEnable = $false
    $sp.RtsEnable = $false
    $sp.Open()
    return $sp
}

function Collect($sp, [int]$ms) {
    $buf = New-Object System.Collections.Generic.List[byte]
    $end = (Get-Date).AddMilliseconds($ms)
    while ((Get-Date) -lt $end) {
        if ($sp.BytesToRead -gt 0) {
            $tmp = New-Object byte[] $sp.BytesToRead
            $got = $sp.Read($tmp, 0, $tmp.Length)
            for ($i = 0; $i -lt $got; $i++) { $buf.Add($tmp[$i]) }
        } else { Start-Sleep -Milliseconds 5 }
    }
    return $buf.ToArray()
}

# --- 1. the ROM loader ---
Add-Content -LiteralPath $f '--- 1. ST ROM loader: 115200 8E1, 0x7F sync ---'
$sp = $null
try {
    $sp = Open 115200 ([System.IO.Ports.Parity]::Even)
    Start-Sleep -Milliseconds 150
    $ack = $false
    for ($t = 1; $t -le 25 -and -not $ack; $t++) {
        $sp.DiscardInBuffer()
        $sp.Write([byte[]]@(0x7F), 0, 1)
        $r = Collect $sp 200
        if ($r.Count -ge 1 -and $r[0] -eq 0x79) { $ack = $true; Add-Content -LiteralPath $f ('  try ' + $t + ': 0x79 ACK - ROM loader is alive') }
    }
    if (-not $ack) { Add-Content -LiteralPath $f '  no ACK in 25 tries (BOOT0 low? chip in the application?)' }
    $sp.Close()
} catch { Add-Content -LiteralPath $f ('  cannot open: ' + $_.Exception.Message) }

# --- 2/3. 2 Mbaud: our bootloader or the vendor banner ---
Add-Content -LiteralPath $f '--- 2. listening at 2 Mbaud 8N1 for 3 s ---'
try {
    $sp = Open 2000000 ([System.IO.Ports.Parity]::None)
    $r = Collect $sp 3000
    Add-Content -LiteralPath $f ('  ' + $r.Count + ' byte(s)')
    if ($r.Count -gt 0) {
        $hex = (($r[0..([Math]::Min(47, $r.Count - 1))] | ForEach-Object { $_.ToString('X2') }) -join ' ')
        $asc = -join ($r[0..([Math]::Min(47, $r.Count - 1))] | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
        Add-Content -LiteralPath $f ('  first bytes: ' + $hex)
        Add-Content -LiteralPath $f ('  as text    : ' + $asc)
        if ($asc -match 'V2\.0|alive') { Add-Content -LiteralPath $f '  -> that is OUR firmware talking' }
        elseif ($r.Contains(0xA5)) { Add-Content -LiteralPath $f '  -> contains 0xA5: a pack frame is arriving' }
    }
    # poke our bootloader / app with a PING frame and see if anything comes back
    $sp.DiscardInBuffer()
    $ping = [byte[]]@(0xA5, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
    $sp.Write($ping, 0, $ping.Length)
    $r2 = Collect $sp 1200
    Add-Content -LiteralPath $f ('  after a PING frame: ' + $r2.Count + ' byte(s)' + $(if ($r2.Count) { ' -> ' + (($r2 | ForEach-Object { $_.ToString('X2') }) -join ' ') } else { '' }))
    $sp.Close()
} catch { Add-Content -LiteralPath $f ('  cannot open at 2 Mbaud: ' + $_.Exception.Message) }

Add-Content -LiteralPath $f 'done'
Write-Output ('see ' + $f)
