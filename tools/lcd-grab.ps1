#
#  lcd-grab.ps1 -- take a picture of the panel over COM5, using the node's own GRAM read-back.
#
#      powershell -File tools\lcd-grab.ps1 -Port COM5 [-Step 4] [-Out D:\...\panel.png]
#
#  Sends 'G' (step 4, 213x120) or 'H' (step 8, 106x60); the node answers
#      "GRAB <w> <h> 3\r\n" + w*h*3 raw bytes (R,G,B) + "\r\nENDGRAB\r\n"
#  and this writes them out as a PNG, scaled up 4x so it is readable.
#
param(
    [string]$Port = 'COM5',
    [int]$Step = 4,
    [int]$Baud = 115200,
    [string]$Out = 'D:\Projects\Autinor\tools\out\panel.png',
    [switch]$KeepFrozen
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Drawing

foreach ($p in (Get-Process -Name 'Programmer20-8-1400' -ErrorAction SilentlyContinue)) {
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 500

$sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 300
$sp.DtrEnable = $true
$sp.RtsEnable = $false
$sp.Open()
Start-Sleep -Milliseconds 200
try { $sp.DiscardInBuffer() } catch { }

$cmd = if ($Step -ge 8) { 'H' } else { 'G' }
$sp.Write($cmd)
Write-Host ("sent '" + $cmd + "', waiting for the grab ...")

# ---- header: "GRAB <w> <h> 3" ----
$hdr = ''
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 8000 -and $hdr -notmatch 'GRAB\s+\d+\s+\d+\s+3') {
    if ($sp.BytesToRead -gt 0) {
        $c = [char]$sp.ReadChar()
        $hdr += $c
        if ($hdr.Length -gt 200) { $hdr = $hdr.Substring($hdr.Length - 200) }
    } else {
        Start-Sleep -Milliseconds 10
    }
}
if ($hdr -notmatch 'GRAB\s+(\d+)\s+(\d+)\s+3') {
    Write-Host 'no GRAB header: the firmware in the node does not have the grab command' -ForegroundColor Red
    $sp.Close(); exit 1
}
$W = [int]$Matches[1]
$H = [int]$Matches[2]
Write-Host ("grab header: " + $W + 'x' + $H + ' (R,G,B)')

# ---- payload ----
$need = $W * $H * 3
$buf  = New-Object byte[] $need
$got  = 0
$sw.Restart()
while ($got -lt $need -and $sw.ElapsedMilliseconds -lt 60000) {
    if ($sp.BytesToRead -gt 0) {
        $n = [Math]::Min($sp.BytesToRead, $need - $got)
        $tmp = New-Object byte[] $n
        $r = $sp.Read($tmp, 0, $n)
        [Array]::Copy($tmp, 0, $buf, $got, $r)
        $got += $r
    } else {
        Start-Sleep -Milliseconds 10
    }
}
# a grab freezes the paint loop on the node (lcd_freeze) so the frame cannot change mid-transfer;
# hand the display back to the scene unless the caller wants it held
if (-not $KeepFrozen) {
    try { $sp.Write('N') } catch { }
    Start-Sleep -Milliseconds 150
    Write-Host "sent 'N' - the node is repainting again"
}
try { $sp.Close() } catch { }
Write-Host ('received ' + $got + ' of ' + $need + ' bytes')

if ($got -lt $need) {
    Write-Host 'short grab - the node stopped mid-frame (watchdog reset?)' -ForegroundColor Yellow
}

# ---- PNG, scaled up so it can be looked at ----
$scale = 4
$bmp = New-Object System.Drawing.Bitmap ($W * $scale), ($H * $scale)
$i = 0
for ($y = 0; $y -lt $H; $y++) {
    for ($x = 0; $x -lt $W; $x++) {
        if (($i + 2) -ge $buf.Length) { break }
        $r = $buf[$i]; $g = $buf[$i + 1]; $b = $buf[$i + 2]; $i += 3
        $col = [System.Drawing.Color]::FromArgb(255, $r, $g, $b)
        for ($dy = 0; $dy -lt $scale; $dy++) {
            for ($dx = 0; $dx -lt $scale; $dx++) {
                $bmp.SetPixel($x * $scale + $dx, $y * $scale + $dy, $col)
            }
        }
    }
}
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
Write-Host ('saved ' + $Out) -ForegroundColor Green
