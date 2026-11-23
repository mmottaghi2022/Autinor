#
#  lcd-flash-uart.ps1 -- flash the LCD node over UART, through its own bootloader.
#
#      powershell -File tools\lcd-flash-uart.ps1 -Port COM3 -Image Display.bin
#      powershell -File tools\lcd-flash-uart.ps1 -Image Display.bin -DryRun
#      powershell -File tools\lcd-flash-uart.ps1 -RomBoot          # what to do without our bootloader
#
#  Protocol (docs\lcd-node-uart-flash.md, firmware\boot\flashmap.h):
#      55 AA 'U' 'P' 01 len32 crc32   ->  image bytes  ->  55 AA 'O' 'K' 01   (or 'N' 'A' 01 err)
#
#  The bootloader listens 300 ms after reset (5 s when "stay in boot" is set) at 2 Mbaud 8N1.
#  -TryBoth retries at 115200 for a board whose crystal did not start. The ST ROM loader is a
#  different thing: BOOT0 high, 8E1, <=115200 -- see -RomBoot.
#
[CmdletBinding()]
param(
    [string] $Port   = '',
    [string] $Image  = '',
    [int]    $Baud    = 2000000,
    [switch] $DryRun,
    [switch] $RomBoot,
    [switch] $TryBoth,
    [switch] $PulseReset,
    [switch] $Swap,
    [switch] $RtsHigh,
    [switch] $ViaApp
)

function Fail([string]$m) { Write-Host ('ERROR: ' + $m) -ForegroundColor Red; exit 1 }

if ($RomBoot) {
    Write-Host 'ROM bootloader (works even when the app/bootloader is broken):' -ForegroundColor Cyan
    Write-Host '  1. wire a USB-TTL adapter to the PROGRAM header:'
    Write-Host '       adapter GND -> GND        adapter TXD -> RXD (PA10)'
    Write-Host '       adapter RXD -> TXD (PA9)  3V3 only if the board is not powered'
    Write-Host '  2. pull BOOT0 high (it is on that header), then pulse RESET.'
    Write-Host '  3. flash with 8 data + EVEN parity + 1 stop at 115200:'
    Write-Host '       stm32flash -w Display.bin -v -g 0x08000000 COM3'
    Write-Host '     (STM32CubeProgrammer: UART, parity Even, 115200)'
    Write-Host '  4. BOOT0 back low, reset.'
    Write-Host ''
    Write-Host 'Note: 8E1 is not 8N1 - the ROM loader rejects the app UART settings.' -ForegroundColor Yellow
    exit 0
}

if (-not $Image) { Fail 'give -Image <file.bin> (the application, linked at 0x08002000)' }
if (-not (Test-Path -LiteralPath $Image)) { Fail ('no such file: ' + $Image) }
$bin = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Image).Path)
if ($bin.Length -eq 0) { Fail 'image is empty' }
if ($bin.Length -gt (47 * 1024)) { Fail ('image is ' + $bin.Length + ' bytes, the app region is 47 KB') }

# CRC-32, same polynomial as the bootloader / designer / uploader
$crc = [uint32]::MaxValue
foreach ($b in $bin) {
    $crc = $crc -bxor $b
    for ($k = 0; $k -lt 8; $k++) {
        if ($crc -band 1) { $crc = [uint32](($crc -shr 1) -bxor 0xEDB88320) } else { $crc = [uint32]($crc -shr 1) }
    }
}
$crc = [uint32]($crc -bxor 0xFFFFFFFF)

$hdr = New-Object System.Collections.Generic.List[byte]
foreach ($v in 0x55, 0xAA, [int][char]'U', [int][char]'P', 0x01) { $hdr.Add([byte]$v) }
foreach ($i in 0..3) { $hdr.Add([byte](($bin.Length -shr (8 * $i)) -band 0xFF)) }
foreach ($i in 0..3) { $hdr.Add([byte](($crc -shr (8 * $i)) -band 0xFF)) }

Write-Host ('image : ' + $Image + '  ' + $bin.Length + ' B  crc32 0x' + $crc.ToString('X8')) -ForegroundColor Cyan
Write-Host ('header: ' + (($hdr | ForEach-Object { $_.ToString('X2') }) -join ' '))

if ($DryRun) {
    $wire = $bin.Length / ($Baud / 10.0)
    $pages = [Math]::Ceiling($bin.Length / 1024.0)
    $flash = $pages * 0.030            # ~30 ms per 1 KB page erase on a medium-density F103
    Write-Host ''
    Write-Host ('dry run: ' + $bin.Length + ' B, crc ok, header built')
    Write-Host ('  wire  : ~' + [Math]::Round($wire, 1) + ' s at ' + $Baud + ' baud 8N1')
    Write-Host ('  flash : ~' + [Math]::Round($flash, 1) + ' s for ' + $pages + ' page erase(s)')
    Write-Host ('  total : ~' + [Math]::Round($wire + $flash, 1) + ' s (the erase dominates)')
    Write-Host 'nothing sent'
    exit 0
}

if (-not $Port) {
    $ports = [System.IO.Ports.SerialPort]::GetPortNames()
    if ($ports.Count -eq 1) { $Port = $ports[0] }
    else { Fail ('give -Port <COMx>. ports: ' + ($ports -join ', ')) }
}

$rates = @($Baud)
if ($TryBoth -and $Baud -ne 115200) { $rates += 115200 }

# RESET is wired to DTR on the PROGRAM header (docs\lcd-node-flashing.md §0.1) and the bootloader only
# listens for 300 ms after a reset - so the tool can open that window itself instead of asking for a
# button press: assert DTR ~60 ms, release, send the header immediately. RTS is held DEASSERTED so BOOT0
# stays low, which selects our bootloader (not the ST ROM loader).
function Reset-Target($sp, [string]$boot = 'low') {
    try {
        # RESET is on DTR (pulsing it visibly restarts the board). BOOT0 is on RTS, but whether RTS low or
        # RTS high leaves BOOT0 low depends on the lead's driver/inverter - and that is the difference
        # between "our bootloader listens for 300 ms" and "the MCU sits in the ST ROM loader and ignores
        # 0x55 completely" (which is what a run with no answer and no application text looks like).
        if ($boot -eq 'high') { $sp.RtsEnable = $true } else { $sp.RtsEnable = $false }
        Start-Sleep -Milliseconds 30
        $sp.DtrEnable = $true
        Start-Sleep -Milliseconds 60
        $sp.DtrEnable = $false
    } catch { }
}

# Wait for the bootloader's accept reply "55 AA 'A'", skipping whatever else is on the line (the
# application beacons text every second while it is still running).
function Wait-Accept($sp, [int]$timeoutMs) {
    $buf = New-Object 'System.Collections.Generic.List[byte]'
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        try {
            if ($sp.BytesToRead -gt 0) {
                $tmp = New-Object byte[] $sp.BytesToRead
                $n = $sp.Read($tmp, 0, $tmp.Length)
                for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
            }
        } catch { }
        for ($i = 0; $i + 2 -lt $buf.Count; $i++) {
            if ($buf[$i] -eq 0x55 -and $buf[$i + 1] -eq 0xAA -and $buf[$i + 2] -eq 0x41) {
                $r = New-Object byte[] 5
                for ($k = 0; $k -lt 5; $k++) { $r[$k] = $(if ($i + $k -lt $buf.Count) { $buf[$i + $k] } else { 0 }) }
                return $r
            }
        }
        Start-Sleep -Milliseconds 2
    }
    return $null
}

function Wait-Bytes($sp, [int]$count, [int]$timeoutMs) {
    $buf = New-Object byte[] $count
    $got = 0
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ($got -lt $count -and (Get-Date) -lt $deadline) {
        try {
            if ($sp.BytesToRead -gt 0) {
                $n = $sp.Read($buf, $got, $count - $got)
                if ($n -gt 0) { $got += $n }
            }
        } catch { }
        Start-Sleep -Milliseconds 2
    }
    if ($got -lt $count) { return $null }
    return $buf
}

$done = $false
foreach ($rate in $rates) {
    Write-Host ('opening ' + $Port + ' at ' + $rate + ' 8N1 ...') -ForegroundColor Cyan
    $sp = $null
    try {
        $sp = New-Object System.IO.Ports.SerialPort $Port, $rate, 'None', 8, 'One'
        $sp.ReadTimeout = 200
        $sp.WriteTimeout = 3000
        $sp.DtrEnable = $false          # a CDC adapter would reset the target on DTR
        $sp.RtsEnable = $false
        $sp.Open()
        $sp.DiscardInBuffer()
    } catch {
        Write-Host ('  cannot open: ' + $_.Exception.Message) -ForegroundColor Red
        continue
    }

    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $h = $hdr.ToArray()
        $ack = $null
        if ($ViaApp) {
            # When RESET is not wired, the application can reset itself: APPLY_RESET (frame 0x05, arg 3)
            # makes it call NVIC_SystemReset(), and our bootloader then listens for 300 ms at 2 Mbaud on
            # this same lead. Ask for the reset and keep offering the header until it is taken.
            $rst = New-Object byte[] 9
            $rst[0] = 0xA5; $rst[1] = 0x05; $rst[2] = 0x03
            Write-Host '  asking the application to restart into the bootloader ...'
            $sp.DiscardInBuffer()
            $sp.Write($rst, 0, 9)
            Start-Sleep -Milliseconds 20
            $hw = [Diagnostics.Stopwatch]::StartNew()
            while (-not $ack -and $hw.ElapsedMilliseconds -lt 3000) {
                $sp.Write($h, 0, $h.Length)
                $ack = Wait-Accept $sp 90
            }
            if ($ack) { Write-Host '  bootloader accepted the header' -ForegroundColor Green }
            else { Write-Host '  the application did not hand over to the bootloader' -ForegroundColor Yellow }
        }
        $modes = @('low', 'high')
        if ($RtsHigh) { $modes = @('high') }
        foreach ($mode in $modes) {
            foreach ($d in @(3, 10, 30, 80)) {
                if ($PulseReset) { Reset-Target $sp $mode }
                if ($d -gt 0) { Start-Sleep -Milliseconds $d }
                $sp.DiscardInBuffer()
                $sp.Write($h, 0, $h.Length)
                $ack = Wait-Accept $sp 450
                if ($ack) {
                    Write-Host ('  header accepted (RTS=' + $mode + ' BOOT0 drive, ' + $d + ' ms after reset)') -ForegroundColor Green
                    break
                }
            }
            if ($ack) { break }
        }
        if (-not $ack -and -not $PulseReset) { break }
        if (-not $ack) {
            Write-Host '  no answer - the bootloader window never opened.' -ForegroundColor Yellow
            Write-Host '    tried RTS low and RTS high, 3/10/30/80 ms after the reset, at every rate' -ForegroundColor Yellow
            Write-Host '    or: -ViaApp   let the running application reset itself into the bootloader' -ForegroundColor Yellow
            continue
        }
        if (-not ($ack[0] -eq 0x55 -and $ack[1] -eq 0xAA -and $ack[2] -eq [byte][char]'A')) {
            Write-Host ('  unexpected reply: ' + (($ack | ForEach-Object { $_.ToString('X2') }) -join ' ')) -ForegroundColor Yellow
            continue
        }
        Write-Host '  transfer accepted, sending the image ...'

        $chunk = 4096
        for ($off = 0; $off -lt $bin.Length; $off += $chunk) {
            $n = [Math]::Min($chunk, $bin.Length - $off)
            $sp.Write($bin, $off, $n)
            if (($off % 16384) -eq 0) { Write-Host ('    ' + $off + ' / ' + $bin.Length) }
        }

        $res = Wait-Bytes $sp 5 15000
        $sw.Stop()
        if (-not $res) { Write-Host '  no final answer (write timeout)' -ForegroundColor Yellow; continue }
        if ($res[2] -eq [byte][char]'O') {
            $secs = $sw.Elapsed.TotalSeconds
            Write-Host ('FLASHED: ' + $bin.Length + ' B in ' + [Math]::Round($secs, 1) + ' s  (' +
                        [Math]::Round($bin.Length / $secs / 1024, 1) + ' KB/s) - the bootloader started the app') -ForegroundColor Green
            $done = $true
            break
        }
        $map = @{ 1 = 'length'; 2 = 'crc'; 3 = 'flash write'; 4 = 'page erase' }
        $err = $map[[int]$res[4]]
        if (-not $err) { $err = ('code ' + $res[4]) }
        Write-Host ('  REJECTED by the bootloader: ' + $err) -ForegroundColor Red
    } finally {
        try { if ($sp.IsOpen) { $sp.Close() } } catch { }
        try { $sp.Dispose() } catch { }
    }
}

if (-not $done) { Fail 'flashing did not complete (see the messages above)' }
Write-Host ''
Write-Host 'Tip: a bad image can always be recovered with -RomBoot (BOOT0 + ROM loader).' -ForegroundColor DarkGray
