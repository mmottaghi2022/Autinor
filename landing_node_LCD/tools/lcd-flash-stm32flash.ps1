#
#  lcd-flash-stm32flash.ps1 -- program the LCD node with stm32flash (the reference AN3155 tool).
#
#      powershell -File tools\lcd-flash-stm32flash.ps1 -Image <bin> [-Port COM5] [-Baud 115200]
#
#  Why this exists: our hand-written ROM-loader client arms the chip correctly (BOOT0 = RTS low,
#  RESET = DTR pulse - see tools\ftdi-arm.ps1) and reads it fine, but has never managed a successful
#  0x31 write: the loader NAKs the data phase for every block size, every checksum convention and
#  even for a write to SRAM, so the framing is wrong and not worth more guessing. stm32flash implements
#  the protocol properly, so we shell out to it.
#
#  Order of operations:
#    1. arm the chip over D2XX (only D2XX can drive BOOT0/RESET on this cable) and close the handle,
#       because the COM port and a D2XX handle cannot be used at the same time on this FT232R;
#    2. run stm32flash on the COM port - the chip stays in the loader once armed, until a reset;
#    3. if stm32flash cannot sync, re-arm and retry (closing a D2XX handle can glitch the lines).
#
param(
    [Parameter(Mandatory = $true)][string]$Image,
    [string]$Port = 'COM5',
    [int]$Baud = 115200,
    [string]$Tool = '',
    [int]$AppBaud = 921600,          # the application console: uart.h UART_BAUD = 921600UL in the default build.
                                     # It was 115200 here ("115200 since V2.1"), which made every good flash end
                                     # with "FLASH OK BUT THE APPLICATION IS SILENT" - the node was talking, just
                                     # not at the rate this check listened on. A build made with
                                     # -Define UART_BAUD=115200 needs -AppBaud 115200.
    [int]$Tries = 3,
    [switch]$NoArm,
    [switch]$Unprotect
)

$log = 'D:\Projects\Autinor\tools\out\stm32flash.log'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

if (-not (Test-Path -LiteralPath $Image)) { W ('RESULT: image not found: ' + $Image); exit 1 }

# ---- locate stm32flash.exe (any name starting with stm32flash) ----
if (-not $Tool) {
    $dirs = @('D:\Projects\Autinor\tools', 'D:\Projects\Autinor\landing_node_LCD\tools', $PSScriptRoot)
    foreach ($d in $dirs) {
        $hit = Get-ChildItem -LiteralPath $d -Filter 'stm32flash*.exe' -ErrorAction SilentlyContinue |
               Sort-Object Name | Select-Object -First 1
        if ($hit) { $Tool = $hit.FullName; break }
    }
}
if (-not $Tool -or -not (Test-Path -LiteralPath $Tool)) {
    W 'RESULT: stm32flash.exe not found'
    W '  put the Windows build here: D:\Projects\Autinor\tools\stm32flash.exe'
    W '  (project page: https://sourceforge.net/projects/stm32flash/ - a single .exe, nothing to install)'
    W '  the page will then use it automatically instead of the hand-written ROM-loader client'
    exit 1
}
W ('tool    : ' + $Tool)

# ---- arm the chip over D2XX, then let go of the adapter ----
$arm = 'D:\Projects\Autinor\landing_node_LCD\tools\ftdi-arm-now.ps1'
for ($try = 1; $try -le $Tries; $try++) {
    W ('--- attempt ' + $try + ' of ' + $Tries + ' ---')

    if (Test-Path -LiteralPath $arm) {
        if ($NoArm) {
            W '  arming skipped (-NoArm): expected to be in the loader already'
        } else {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $arm | Out-Null
            $armLog = 'D:\Projects\Autinor\tools\out\ftdi-arm-now.txt'
            if (Test-Path -LiteralPath $armLog) {
                Get-Content -LiteralPath $armLog | Where-Object { $_ -notmatch '^===' } | ForEach-Object { W ('  arm | ' + $_) }
            }
            Start-Sleep -Milliseconds 250
            # ftdi-arm-now.ps1 now proves the chip is in the loader (0x7F -> ACK) before it lets go of the
            # handle. Without that proof there is no point starting stm32flash: it would only report
            # "Failed to init device" and we would learn nothing about which half failed.
            $armText = if (Test-Path -LiteralPath $armLog) { (Get-Content -LiteralPath $armLog) -join "`n" } else { '' }
            if ($armText -notmatch 'sync: (ACK|NAK)') {
                W '  arming NOT verified - the loader never answered, re-arming'
                Start-Sleep -Milliseconds 500
                continue
            }
        }
    } else {
        W '  arming script missing - assuming BOOT0 is already high'
    }

    # -u (unprotect) cannot be combined with -w: stm32flash refuses ("Can't execute 'write unprotect'
    # and 'memory write' at the same time"), and it would not make sense anyway, because the read-out
    # unprotect mass-erases the flash and restarts the chip. So it is a separate run, followed by a
    # fresh arm, and only then the write.
    if ($Unprotect -and -not $script:didUnprotect) {
        $uargs = @('-u', '-b', [string]$Baud, $Port)
        W ('  stm32flash ' + ($uargs -join ' '))
        $uout = & $Tool @uargs 2>&1
        foreach ($line in @($uout)) { W ('  u | ' + [string]$line) }
        $script:didUnprotect = $true
        if (-not $NoArm) {
            W '  re-arming: the unprotect mass-erase leaves the chip needing a reset'
            & powershell -NoProfile -ExecutionPolicy Bypass -File $arm | Out-Null
            Start-Sleep -Milliseconds 400
        }
    }

    # -w write, -v verify, -g start after flashing, -b baud; output goes to the log line by line
    $args = @('-w', $Image, '-v', '-g', '0x08000000', '-b', [string]$Baud, $Port)
    W ('  stm32flash ' + ($args -join ' '))
    $out = & $Tool @args 2>&1
    foreach ($line in @($out)) { W ('  f | ' + [string]$line) }
    $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"

    if ($text -match 'Done\.' -and $text -notmatch 'Failed to (init|write)') {
        W 'RESULT: FLASH OK - written and verified by stm32flash'
        # ---- V3.3 BENCH FIX: BOOT THE APP OVER THE COM PORT, AS PART OF THE FLASH -----------------
        # WHY THIS EXISTS (do not remove): the D2XX release below reports
        #   "released: BOOT0 low, RESET released, board reset into the application"
        # and the board still sits in the ROM loader, dark LED, no beacon, every CAN frame unanswered.
        # Closing a D2XX handle lets DTR float back HIGH, and on this lead DTR *is* BOOT0
        # (docs\lcd-node-protocol.md:375 - "SetDTR(true) drives the pin LOW = application, released =
        # pin HIGH = ROM loader"). Measured on the bench 2026-11-28: the node only booted when the USB
        # lead was pulled out, and my full-image flash "succeeded" yet the node stayed silent.
        #
        # WHAT WORKS, proven: open the COM port with DtrEnable = $true (BOOT0 LOW), pulse RtsEnable
        # (RESET) for 80 ms, then listen for the boot banner. Closing the port afterwards does NOT
        # stop the app - BOOT0 is only sampled at reset - so the node keeps running WITH the lead in.
        # Console proof at $AppBaud (921600 in the default build): "LCD node V3.3 alive".
        try {
            $bsp = New-Object System.IO.Ports.SerialPort $Port, $AppBaud, 'None', 8, 'One'
            $bsp.ReadTimeout = 250
            $bsp.DtrEnable = $true          # BOOT0 LOW  -> application, not the ROM loader
            $bsp.RtsEnable = $false         # RESET not asserted
            $bsp.Open()
            Start-Sleep -Milliseconds 150
            $bsp.RtsEnable = $true; Start-Sleep -Milliseconds 80; $bsp.RtsEnable = $false   # RESET pulse
            W ('  boot: DTR asserted (BOOT0 low) + RESET pulse 80 ms on ' + $Port)
            $seen = ''
            $d0 = Get-Date
            while (((Get-Date) - $d0).TotalMilliseconds -lt 8000) {
                try { $c = $bsp.ReadExisting(); if ($c) { $seen += $c } } catch { }
                Start-Sleep -Milliseconds 80
                if ($seen -match 'alive') { break }
            }
            try { $bsp.Close() } catch { }
            if ($seen -match 'LCD node (V[\d\.]+) alive') {
                W ('  boot: RUNNING - console says "LCD node ' + $Matches[1] + ' alive"')
            } elseif ($seen) {
                W ('  boot: console answered (' + $seen.Length + ' bytes) but no banner matched - check -AppBaud')
            } else {
                W '  boot: no console bytes - check the lead / -AppBaud (921600 for the default build)'
            }
        } catch {
            W ('  boot over COM failed: ' + $_.Exception.Message + ' - the board may still be in the loader')
        }

        # ---- release the chip into the application, as part of the flash -------------------------
        # stm32flash -g jumps to 0x08000000 (our bootloader) but BOOT0 is still held where the arming step
        # left it, and the bootloader only starts the app if BOOT0 is LOW at the next reset. That is why the
        # board was left sitting in the ROM loader - "FLASH OK BUT THE APPLICATION IS SILENT", dark LCD, no
        # beacon - and why this used to be a note telling the user to run another tool by hand.
        $rel = Join-Path $PSScriptRoot 'ftdi-arm-now.ps1'
        if (Test-Path -LiteralPath $rel) {
            W '  releasing the chip: BOOT0 low, RESET pulse 30 ms ...'
            try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $rel -Release 2>&1 | Out-Null } catch { }
            $relLog = 'D:\Projects\Autinor\tools\out\ftdi-arm-now.txt'
            if (Test-Path -LiteralPath $relLog) {
                $last = (Get-Content -LiteralPath $relLog -ErrorAction SilentlyContinue | Where-Object { $_ } | Select-Object -Last 1)
                if ($last) { W ('  rel | ' + $last) }
            }
            Start-Sleep -Milliseconds 700
        } else {
            W '  ftdi-arm-now.ps1 missing - the board may stay in the loader'
        }
        # ---- did the MCU actually leave the flash mode and start the application? -----------------
        Start-Sleep -Milliseconds 800
        $alive = $false
        $rx = 0
        $sp = $null
        try {
            $sp = New-Object System.IO.Ports.SerialPort $Port, $AppBaud, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
            $sp.ReadTimeout = 120
            $sp.Open()
            $sp.DiscardInBuffer()
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 3500) {
                if ($sp.BytesToRead -gt 0) {
                    $tmp = New-Object byte[] $sp.BytesToRead
                    $rx += $sp.Read($tmp, 0, $tmp.Length)
                }
                Start-Sleep -Milliseconds 20
            }
            $alive = ($rx -gt 0)
        } catch {
            W ('  beacon check could not open ' + $Port + ': ' + $_.Exception.Message)
        } finally {
            if ($sp) { try { $sp.Close(); $sp.Dispose() } catch { } }
        }
        if ($alive) {
            W ('RESULT: APP RUNNING - ' + $rx + ' B of beacon on the air, the node left the flash mode')
        } else {
            W 'RESULT: FLASH OK BUT THE APPLICATION IS SILENT'
            W '  the MCU is most likely still sitting at the ROM loader (BOOT0 held high). Release it:'
            W '    - press the board reset, or'
            W '    - re-run tools\ftdi-arm-now.ps1 (it pulses RESET with BOOT0 low at the end), then'
            W '  check the blue LED: 3 blinks + 3 s solid, then a 1 Hz blink, means the firmware is running.'
            W ('  (beacon read at ' + $AppBaud + ' 8N1 - that is uart.h UART_BAUD, 921600 in the default build;' +
               ' a -Define UART_BAUD=115200 build needs -AppBaud 115200)')
        }
        exit 0
    }
    if ($text -match 'Failed to init device|Failed to read|No response|timeout') {
        W '  the loader did not answer - re-arming and retrying'
        Start-Sleep -Milliseconds 500
        continue
    }
    W 'RESULT: stm32flash failed - see the lines above'
    exit 1
}

W 'RESULT: gave up after re-arming - the chip never answered the loader'
exit 1
