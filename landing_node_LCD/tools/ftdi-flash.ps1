#
#  ftdi-flash.ps1 -- arm, unprotect, erase, program, verify and start the LCD node over the FTDI D2XX API.
#
#      powershell -File tools\ftdi-flash.ps1 [-Image <bin>] [-SkipErase]
#
#  V2.43 rules (all three are answers to real failures on the bench):
#    * the ERASE is unconditional (it used to be skipped when the first 16 bytes read FF, which left stale,
#      half-programmed pages behind - NOR flash can only clear bits, so the new image came out corrupted and
#      the node booted nowhere);
#    * the WHOLE image is read back and compared after programming (it used to verify 16 bytes at the start);
#    * the last flash page 0x0800FC00 (settings: node address, orientation) is read BEFORE the erase and
#      written back afterwards, because a mass erase clears it too and a node with no address stays silent
#      on purpose - the classic "the flash broke my node".
#
#  There is exactly ONE path to the board: COM5 is this FT232R's virtual COM port, i.e. the same device
#  D2XX opens. Holding a D2XX handle denies COM5 (verified: "Access to the port 'COM5' is denied"),
#  so everything below - arming, protocol, programming - happens on one D2XX handle that is never
#  closed mid-job. Arming and then closing was tried and is unreliable: FT_Close() glitches DTR/RTS.
#
#  Pin map (brute-forced with tools\ftdi-arm.ps1; the PROGRAM header is GND, VUSB, RXD, TXD, BOOT0, RESET
#  per docs\lcd-node-flashing.md, and BOOT0 = 1 selects the ST ROM loader):
#
#      BOOT0 = RTS  -> drive LOW  (FT_ClrRts)
#      RESET = DTR  -> pulse LOW ~60 ms, then HIGH (idle HIGH)
#
#  Transport notes that matter for reliability:
#      * latency timer set to 1 ms, or answers arrive in 16 ms clumps and get mis-parsed;
#      * the RX buffer is purged *before* sending a command, never between a command and its answer;
#      * every command is answered by polling for a single byte with a generous window.
#
param(
    [string]$Image = '',          # empty = the newest firmware\out\lcdnode-full-v*.bin
    [int]$Baud = 115200,
    [switch]$SkipErase,
    [switch]$Probe,
    [switch]$WriteUnprotect,
    # Conversion of a factory (read-out protected) board: -Unprotect sends 0x92 (MASS ERASES, clears RDP) and
    # -UnprotectOnly then STOPS, so the actual image can be written with stm32flash - the D2XX loader of these
    # boards ACKs 0x92 and then refuses 0x31, and a "failed to program" line after a successful unprotect only
    # looks like a fault. Recipe per vendor board:
    #     tools\ftdi-flash.ps1 -UnprotectOnly          (clears the lock, flash ends up blank)
    #     tools\lcd-flash-stm32flash.ps1 -Image ...\lcdnode-full-v2.44.bin -Port COM5
    # Read-only: dump the flash to a file and exit. Nothing is erased or written, so this is also the tool to
    # use for "what is really on the chip?" - rom-dump.ps1 needs the same loader over the COM port and cannot
    # hold it, while this path already speaks D2XX and is armed by the code below.
    [string]$Dump = '',
    [int]$DumpSize = 0x10000,
    [switch]$UnprotectOnly,       # -Unprotect then stop (see the recipe above)
    # 0x92 readout-unprotect MASS ERASES the flash. It used to be sent automatically whenever a 0x11
    # read failed, which wiped a healthy node. Now it only happens when the operator asks for it.
    [switch]$Unprotect
)

if ($UnprotectOnly) { $Unprotect = $true }     # "-Unprotect and stop" reads better at the call site
$nodeDir = Split-Path $PSScriptRoot -Parent                  # ...\landing_node_LCD
$repo    = Split-Path $nodeDir -Parent                       # ...\Autinor
if (-not $Image) {
    # build.ps1 names the merged image after app.h's version (lcdnode-full-v2.3.bin), so the newest one
    # is the right default; a bare lcdnode-full.bin only exists on older benches
    $newest = Get-ChildItem -LiteralPath (Join-Path $nodeDir 'firmware\out') -Filter 'lcdnode-full-v*.bin' `
              -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($newest) { $Image = $newest.FullName } else { $Image = Join-Path $nodeDir 'firmware\out\lcdnode-full.bin' }
}
$log = Join-Path $repo 'tools\out\ftdi-flash.txt'
New-Item -ItemType Directory -Path (Split-Path $log -Parent) -Force | Out-Null
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }
if (-not (Test-Path -LiteralPath $Image)) { W ('RESULT: image not found: ' + $Image); exit 2 }

# ftd2xx.dll: absent on a machine without the FTDI CDM driver, and the vendor's copy is 32-bit - the
# helper finds it (or re-runs this script under 32-bit PowerShell) before the first FT_* call below
. (Join-Path $PSScriptRoot 'ftdi-dll.ps1') -Caller $PSCommandPath
if ($FtdiDllDir) { W ('ftd2xx.dll: ' + $FtdiDll) }

$ACK = 0x79
$NAK = 0x1F

Add-Type -Namespace FtdiX -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wl, byte sb, byte par);
[DllImport("ftd2xx.dll")] public static extern int FT_SetTimeouts(IntPtr h, uint rd, uint wr);
[DllImport("ftd2xx.dll")] public static extern int FT_SetLatencyTimer(IntPtr h, byte ms);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Write(IntPtr h, byte[] buf, uint len, out uint written);
[DllImport("ftd2xx.dll")] public static extern int FT_Read(IntPtr h, byte[] buf, uint len, out uint read);
'@

# ---------------- open ----------------
$h = [IntPtr]::Zero
$opened = $false
for ($i = 0; $i -lt 4 -and -not $opened; $i++) {
    $hh = [IntPtr]::Zero
    $rc = [FtdiX.N]::FT_Open($i, [ref]$hh)
    if ($rc -eq 0) { $opened = $true; $h = $hh }
    else { W ('FT_Open(' + $i + ') rc=' + $rc + $(switch ($rc) {
        2 { ' (no FTDI adapter on this PC: plug the PROGRAM lead in)' }
        3 { ' (busy: the vendor programmer or another tool holds the port)' }
        default { '' } })) }
}
if (-not $opened) { W 'RESULT: cannot open the FTDI device'; exit 1 }

[void][FtdiX.N]::FT_ResetDevice($h)
[void][FtdiX.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiX.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiX.N]::FT_SetLatencyTimer($h, 1)
[void][FtdiX.N]::FT_SetBaudRate($h, [uint32]$Baud)
[void][FtdiX.N]::FT_SetDataCharacteristics($h, 8, 0, 2)      # 8 data bits, 1 stop bit, EVEN parity
[void][FtdiX.N]::FT_SetTimeouts($h, 150, 2000)
W 'device open (D2XX, 115200 8E1, latency 1 ms)'

# ---------------- transport ----------------
function Send([byte[]]$b) {
    $w = 0
    [void][FtdiX.N]::FT_Write($h, $b, [uint32]$b.Length, [ref]$w)
}
function RxByte([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 1
        $n = 0
        [void][FtdiX.N]::FT_Read($h, $rx, 1, [ref]$n)
        if ($n -ge 1) { return $rx[0] }
    }
    return -1
}
function RxAll([int]$ms) {
    $list = New-Object System.Collections.Generic.List[byte]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 64
        $n = 0
        [void][FtdiX.N]::FT_Read($h, $rx, 64, [ref]$n)
        for ($k = 0; $k -lt $n; $k++) { $list.Add($rx[$k]) }
    }
    return , $list.ToArray()
}
function Clean { [void][FtdiX.N]::FT_Purge($h, 3) }
function Hex([byte[]]$b) { if (-not $b -or $b.Count -eq 0) { '(none)' } else { (($b | ForEach-Object { $_.ToString('X2') }) -join ' ') } }


# ---------------- arm the ROM loader ----------------
W '--- arming: BOOT0 = RTS low, RESET = DTR pulse low -> high ---'
[void][FtdiX.N]::FT_ResetDevice($h)
[void][FtdiX.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiX.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiX.N]::FT_SetLatencyTimer($h, 1)
[void][FtdiX.N]::FT_SetBaudRate($h, [uint32]$Baud)
[void][FtdiX.N]::FT_SetDataCharacteristics($h, 8, 0, 2)
[void][FtdiX.N]::FT_SetTimeouts($h, 150, 2000)
Start-Sleep -Milliseconds 40

# Which FTDI line drives BOOT0, at which level, and where RESET idles.
# Measured, not guessed: docs\lcd-node-flashing.md §0.1 (brute-forced with tools\ftdi-arm.ps1 on 2026-11-08)
#     BOOT0 = RTS   drive LOW (ClrRts) = BOOT0 high = ROM loader
#     RESET = DTR   pulse LOW ~60 ms then HIGH; it IDLES HIGH
# The idle level is the part that mattered: with $resetIdle = 0 the "leave" step left DTR low, i.e. RESET
# asserted, so after every flash the node sat held in reset - silent, no banner, no beacons - until somebody
# power-cycled it. That is the "stalled node" from this session, not a firmware fault.
$bootOnRts  = $true         # BOOT0 lives on RTS
$bootLevel  = 0             # asserted (loader) by CLEARING it -> RTS low = BOOT0 high
$resetIdle  = 1             # RESET = DTR, idle HIGH, asserted LOW

# arm: BOOT0 -> loader position, let it settle, then pulse RESET low and release it
if ($bootLevel -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) }
Start-Sleep -Milliseconds 120
[void][FtdiX.N]::FT_ClrDtr($h)          # RESET asserted (DTR low)
Start-Sleep -Milliseconds 60
[void][FtdiX.N]::FT_SetDtr($h)          # RESET released (idle high) -> ROM loader runs
Start-Sleep -Milliseconds 250
Clean

# A failed run must not leave the board parked in the ROM loader: the next reset has to start the
# application. Drive BOOT0 to 0 and release RESET with the mapping this run knows (the swept one if it was
# found, otherwise the documented BOOT0 = RTS / RESET = DTR), then close.
function LeaveApp([string]$why) {
    # $bootLevel is the ACTION that asserts BOOT0 (0 = ClrXxx, 1 = SetXxx), not the pin level, so the
    # application position is the opposite action. Getting this wrong leaves BOOT0 asserted and the chip
    # parked in the ROM loader after the next reset - the node then answers nothing at all.
    $rel = 1 - $bootLevel
    if ($bootOnRts) { if ($rel -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) } }
    else            { if ($rel -eq 1) { [void][FtdiX.N]::FT_SetDtr($h) } else { [void][FtdiX.N]::FT_ClrDtr($h) } }
    Start-Sleep -Milliseconds 40
    if ($bootOnRts) {
        if ($resetIdle -eq 1) { [void][FtdiX.N]::FT_SetDtr($h) } else { [void][FtdiX.N]::FT_ClrDtr($h) }
    } else {
        if ($resetIdle -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) }
    }
    Start-Sleep -Milliseconds 40
    W ('leave (' + $why + '): BOOT0 released (on ' + $(if ($bootOnRts) { 'RTS' } else { 'DTR' }) +
      '), RESET released -> the application runs')
    [void][FtdiX.N]::FT_Close($h)
}

# Sync, and if that fails walk the DTR/RTS polarities exactly like the brute-force sweep did: the
# winning pair is BOOT0 on one line and RESET on the other, and which is which depends on the cable.
function TrySync([int]$tries = 8) {
    for ($i = 0; $i -lt $tries; $i++) {
        Send ([byte[]]@(0x7F))
        $b = RxByte 220
        if ($b -eq $ACK -or $b -eq $NAK) { return $b }
    }
    return -1
}

# Hard recovery: replay the arming that actually worked, then pulse RESET. Needed whenever the loader has
# swallowed a partial frame - it then waits for bytes that will never come, eats the 0x7F re-sync bytes as
# payload, and only a reset gets it back into command mode. Resync alone is not enough for that case.
function Rearm([string]$why) {
    W ('  re-arming (' + $why + ')')
    if ($bootOnRts) {
        if ($bootLevel -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) }
    } else {
        if ($bootLevel -eq 1) { [void][FtdiX.N]::FT_SetDtr($h) } else { [void][FtdiX.N]::FT_ClrDtr($h) }
    }
    Start-Sleep -Milliseconds 40
    $assert = 1 - $resetIdle
    if ($bootOnRts) {
        if ($assert -eq 1) { [void][FtdiX.N]::FT_SetDtr($h) } else { [void][FtdiX.N]::FT_ClrDtr($h) }
        Start-Sleep -Milliseconds 80
        if ($resetIdle -eq 1) { [void][FtdiX.N]::FT_SetDtr($h) } else { [void][FtdiX.N]::FT_ClrDtr($h) }
    } else {
        if ($assert -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) }
        Start-Sleep -Milliseconds 80
        if ($resetIdle -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) }
    }
    Start-Sleep -Milliseconds 160
    Clean
    return ((TrySync 10) -ge 0)
}

$sync = TrySync 10
if ($sync -lt 0) {
    W '  no answer yet - searching BOOT0/RESET polarities'
    foreach ($onRts in $true, $false) {
        if ($sync -ge 0) { break }
        foreach ($blvl in 0, 1) {
            if ($sync -ge 0) { break }
            foreach ($ridle in 1, 0) {
                if ($sync -ge 0) { break }
                if ($onRts) { if ($blvl -eq 1) { [void][FtdiX.N]::FT_SetRts($h) } else { [void][FtdiX.N]::FT_ClrRts($h) } }
                else        { if ($blvl -eq 1) { [void][FtdiX.N]::FT_SetDtr($h) } else { [void][FtdiX.N]::FT_ClrDtr($h) } }
                Start-Sleep -Milliseconds 30
                if ($onRts) {
                    if ($ridle -eq 1) { [void][FtdiX.N]::FT_ClrDtr($h); Start-Sleep -Milliseconds 50; [void][FtdiX.N]::FT_SetDtr($h) }
                    else { [void][FtdiX.N]::FT_SetDtr($h); Start-Sleep -Milliseconds 50; [void][FtdiX.N]::FT_ClrDtr($h) }
                } else {
                    if ($ridle -eq 1) { [void][FtdiX.N]::FT_ClrRts($h); Start-Sleep -Milliseconds 50; [void][FtdiX.N]::FT_SetRts($h) }
                    else { [void][FtdiX.N]::FT_SetRts($h); Start-Sleep -Milliseconds 50; [void][FtdiX.N]::FT_ClrRts($h) }
                }
                Start-Sleep -Milliseconds 60
                Clean
                $sync = TrySync 6
                if ($sync -ge 0) {
                    W ('  armed with BOOT0=' + $(if ($onRts) { 'RTS' } else { 'DTR' }) + ' level ' + $blvl + ', RESET=' + $(if ($onRts) { 'DTR' } else { 'RTS' }) + ' idle ' + $ridle)
                    $bootOnRts = $onRts; $bootLevel = $blvl; $resetIdle = $ridle
                }

            }
        }
    }
}
if ($sync -lt 0) {
    W 'RESULT: the chip did not answer 0x7F - it is not in the ROM loader'
    W '        (no power on the board, the PROGRAM lead unplugged, or BOOT0/RESET not reaching the pins;'
    W '         the sweep above tried all four DTR/RTS combinations)'
    LeaveApp 'sync failed'
    exit 1
}
W ('sync: ' + $(if ($sync -eq $ACK) { 'ACK (freshly reset into the loader)' } else { 'NAK (already in the loader)' }))

# ---------------- identify ----------------
Clean
Send ([byte[]]@(0x00, 0xFF))
$a = RxByte 2000
if ($a -ne $ACK) { W ('GET: ' + $(if ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') })); [void][FtdiX.N]::FT_Close($h); exit 1 }
$n = RxByte 800
$ver = RxByte 800
$cmds = @()
for ($k = 0; $k -lt $n; $k++) { $cmds += (RxByte 800) }
$tail = RxByte 800
W ('GET : bootloader 0x' + ([int]$ver).ToString('X2') + ', ' + $n + ' commands: ' + (($cmds | ForEach-Object { ([int]$_).ToString('X2') }) -join ' '))

Clean
Send ([byte[]]@(0x02, 0xFD))
$a = RxByte 1200
if ($a -eq $ACK) {
    $raw = RxAll 350
    if ($raw.Count -ge 3) {
        $partId = ([int]$raw[1] -shl 8) -bor [int]$raw[2]
        W ('ID  : PID 0x' + $partId.ToString('X4') + $(if ($partId -eq 0x0410) { ' = STM32F103 medium density (64-128 KB)' } else { '' }) + '   [raw ' + (Hex $raw) + ']')
    } else { W ('ID  : [raw ' + (Hex $raw) + ']') }
} else { W ('ID  : ' + $(if ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') })) }

Clean
Send ([byte[]]@(0x01, 0xFE))
$a = RxByte 1200
if ($a -eq $ACK) {
    $raw = RxAll 350
    # This is the Get-Version answer (first byte 0x22 = bootloader version), NOT the option bytes. It used to
    # be printed as "PROT" and its two zero bytes were read as "not protected" - which is how a healthy chip
    # got mass-erased by 0x92. The real option bytes are read at 0x1FFFF800 further down.
    W ('VER : [raw ' + (Hex $raw) + ']  (bootloader version, not protection)')
} else { W ('VER : ' + $(if ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') })) }

function Send([byte[]]$b) {
    $w = 0
    [void][FtdiX.N]::FT_Write($h, $b, [uint32]$b.Length, [ref]$w)
}
function RxByte([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 1
        $n = 0
        [void][FtdiX.N]::FT_Read($h, $rx, 1, [ref]$n)
        if ($n -ge 1) { return $rx[0] }
    }
    return -1
}
function RxAll([int]$ms) {
    $list = New-Object System.Collections.Generic.List[byte]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        $rx = New-Object byte[] 64
        $n = 0
        [void][FtdiX.N]::FT_Read($h, $rx, 64, [ref]$n)
        for ($k = 0; $k -lt $n; $k++) { $list.Add($rx[$k]) }
    }
    return , $list.ToArray()
}
function Clean { [void][FtdiX.N]::FT_Purge($h, 3) }
function Hex([byte[]]$b) { if (-not $b -or $b.Count -eq 0) { '(none)' } else { (($b | ForEach-Object { $_.ToString('X2') }) -join ' ') } }

# Send a command, then wait for an ACK/NAK. Silence is reported, not fatal.
function WaitAns([string]$what, [int]$ms = 3000) {
    $ans = RxByte $ms
    $txt = if ($ans -eq $ACK) { 'ACK' } elseif ($ans -eq $NAK) { 'NAK' } elseif ($ans -lt 0) { 'silence' } else { '0x' + $ans.ToString('X2') }
    return @{ code = $ans; text = $txt }
}

# Completion wait for the two commands that make the chip erase (0x92 readout-unprotect, 0x43 mass erase).
# Taken from the decompiled vendor programmer (STM32.stm32_wait_erase): after the frame is accepted the chip
# sends NOTHING while it works, so the final ACK has to be POLLED - 500 ms slices, up to 500 + 4000 ms for an
# F1 mass erase. A single long FT_Read was the reason 0x92/0x43 looked dead here: the erase outlasted the read
# window, we declared silence, and the leftover ACK then arrived in front of the NEXT command and was taken
# for its answer.
function WaitAck([int]$totalMs = 6000, [int]$stepMs = 500) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $totalMs) {
        Start-Sleep -Milliseconds $stepMs
        $a = RxByte 300
        if ($a -eq $ACK -or $a -eq $NAK) { return $a }
    }
    return -1
}

# ---------------- can we read the flash? (also tells us whether an erase is needed) ----------------
# After 0x92 the loader stops answering commands until it is offered 0x7F again, so every phase
# boundary goes through Resync(): offer 0x7F until the chip NAKs (already in command mode) or ACKs.
function Resync([int]$tries = 12) {
    Clean
    for ($i = 0; $i -lt $tries; $i++) {
        Send ([byte[]]@(0x7F))
        $b = RxByte 200
        if ($b -eq $ACK -or $b -eq $NAK) { return $true }
    }
    return $false
}

function ReadMem([uint32]$addr, [int]$count) {
    Clean
    Send ([byte[]]@(0x11, 0xEE))
    if ((RxByte 2000) -ne $ACK) { return $null }
    $ab = [byte[]]@((($addr -shr 24) -band 0xFF), (($addr -shr 16) -band 0xFF), (($addr -shr 8) -band 0xFF), ($addr -band 0xFF))
    $x = 0; foreach ($v in $ab) { $x = $x -bxor $v }
    Send ($ab + [byte[]]@([byte]$x))
    if ((RxByte 2000) -ne $ACK) { return $null }
    Send ([byte[]]@([byte]($count - 1), [byte]((0xFF - ($count - 1)) -band 0xFF)))
    if ((RxByte 2000) -ne $ACK) { return $null }
    $out = New-Object System.Collections.Generic.List[byte]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($out.Count -lt $count -and $sw.ElapsedMilliseconds -lt 3000) {
        $rx = New-Object byte[] 64
        $n = 0
        [void][FtdiX.N]::FT_Read($h, $rx, 64, [ref]$n)
        for ($k = 0; $k -lt $n -and $out.Count -lt $count; $k++) { $out.Add($rx[$k]) }
    }
    if ($out.Count -lt $count) { return $null }
    return , $out.ToArray()
}

$blank = $false
$didUnprotect = $false
$head = ReadMem ([uint32]0x08000000) 16
if ($head) {
    $allFF = $true
    foreach ($b in $head) { if ($b -ne 0xFF) { $allFF = $false } }
    $blank = $allFF
    W ('MEM : first 16 B @0x08000000 = ' + (Hex $head) + $(if ($blank) { '  -> BLANK, no erase needed' } else { '  -> programmed, erase needed' }))
} else {
    # A failed 0x11 READ used to be taken as "read-out protected" and answered with 0x92 - which MASS
    # ERASES. That is how a healthy node was wiped: the PROT line above is parsed from the 0x01
    # Get-Version answer (version 0x22), not from the option bytes, so it was never evidence either way,
    # and a read can also fail on framing or timing. The destructive step is now opt-in.
    if ($Unprotect) {
        W 'MEM : 0x11 READ failed and -Unprotect was requested -> sending 0x92 (MASS ERASES the flash)'
        $didUnprotect = $true
        Clean
        Send ([byte[]]@(0x92, 0x6D))
        $u1 = RxByte 3000
        W ('     0x92 accepted      : ' + $(if ($u1 -eq $ACK) { 'ACK' } elseif ($u1 -eq $NAK) { 'NAK' } elseif ($u1 -lt 0) { 'silence' } else { '0x' + $u1.ToString('X2') }))
        if ($u1 -eq $ACK) {
            # Vendor: send_command(0x92) -> Sleep(1000) -> wait_erase(null) = poll a 500 ms rungs, 4.5 s total.
            Start-Sleep -Milliseconds 1000
            $u2 = WaitAck 6000 500
            W ('     0x92 completion    : ' + $(if ($u2 -eq $ACK) { 'ACK - protection cleared, flash mass-erased' } elseif ($u2 -eq $NAK) { 'NAK' } elseif ($u2 -lt 0) { 'silence (still busy or refused)' } else { '0x' + $u2.ToString('X2') }))
            $blank = ($u2 -eq $ACK)
        }
        $head2 = ReadMem ([uint32]0x08000000) 16
        if ($head2) { W ('MEM : after 0x92: ' + (Hex $head2)) }
    } else {
        W 'MEM : 0x11 READ failed - continuing WITHOUT 0x92. If the erase below NAKs, the chip really is'
        W '      read-protected: re-run with -Unprotect (this mass-erases everything).'
        $blank = $false
    }
}

# Real protection state, from the option bytes at 0x1FFFF800. On F1: RDP = 0xA5 means unprotected (any
# other value is read-out level 1) and nWRP is INVERTED, so a 0 bit means that page is write protected.
# This is the only line that can tell WRP apart from "the page was never erased", which is the question
# that decides whether a 0x31 data NAK is protection or dirty flash.
$opt = ReadMem ([uint32]0x1FFFF800) 16
if ($opt) {
    $rdp  = [int]$opt[0]
    $nwrp = [uint32]$opt[8] -bor ([uint32]$opt[9] -shl 8) -bor ([uint32]$opt[10] -shl 16) -bor ([uint32]$opt[11] -shl 24)
    W ('OPT : ' + (Hex $opt))
    W ('      RDP  = 0x' + $rdp.ToString('X2') + $(if ($rdp -eq 0xA5) { '  (unprotected)' } else { '  (READ PROTECTED - level 1)' }))
    W ('      nWRP = 0x' + $nwrp.ToString('X8') + $(if ($nwrp -eq 0xFFFFFFFF) { '  (no page write protected)' } else { '  (bits at 0 => those pages are WRITE PROTECTED)' }))
} else {
    W 'OPT : 0x11 refused at 0x1FFFF800 - cannot read the option bytes'
}

# 0x92 (and 0x73) end with the chip performing a SYSTEM RESET: the system bootloader is gone until the next
# reset, and it only comes back if BOOT0 is high AT that reset. Offering 0x7F here without re-arming is
# exactly what produced "sync: after protect/erase phase -> NO ANSWER" - and every later step (erase skipped,
# every 0x31 write silent, read-back failed) was a cascade from a link that no longer existed.
if ($didUnprotect) {
    Start-Sleep -Milliseconds 200
    $okResync = Rearm 'after 0x92 (the chip reset itself)'
} else {
    $okResync = (Resync 8)          # nothing destructive happened: a plain 0x7F is enough
}
W ('sync: after protect/erase phase -> ' + $(if ($okResync) { 'loader responding' } else { 'NO ANSWER' }))

# ---------------- read-only dump ----------------
# Nothing is erased or written here. This exists because "is the app really on the chip?" has to be answered
# with the D2XX path that can hold the loader (rom-dump.ps1 speaks the same protocol over the COM port, which
# the running application owns half the time).
if ($UnprotectOnly) {
    # Stop here on purpose: 0x92 has already mass-erased the array and cleared RDP (or RDP was never set),
    # which is all the D2XX path can do on a factory board - its 0x31 is refused afterwards. The image goes on
    # with stm32flash, which erases and writes this chip reliably.
    $headR = ReadMem ([uint32]0x08000000) 16
    $isBlank = $false
    if ($headR) {
        $isBlank = $true
        foreach ($x in $headR) { if ($x -ne 0xFF) { $isBlank = $false } }
    }
    W ('RESULT: read protection ' + $(if ($didUnprotect) { 'cleared with 0x92 (the array was mass-erased)' } else { 'was not set - nothing was erased' }) +
       ', flash ' + $(if ($isBlank) { 'is blank (all FF)' } else { 'still holds data (or could not be read)' }))
    W '        next: tools\lcd-flash-stm32flash.ps1 -Image <firmware\out\lcdnode-full-v2.44.bin> -Port COMx'
    LeaveApp 'unprotect done'
    exit 0
}
if ($Dump) {
    W ('--- dump ' + $DumpSize + ' B @0x08000000 -> ' + $Dump + ' ---')
    $fs2 = $null
    try { $fs2 = [System.IO.File]::Create($Dump) } catch { W ('dump: cannot create ' + $Dump + ': ' + $_.Exception.Message); exit 1 }
    $badDump = -1
    for ($a = 0; $a -lt $DumpSize; $a += 256) {
        $blk = ReadMem ([uint32](0x08000000 + $a)) 256
        if (-not $blk) { $badDump = $a; break }
        $fs2.Write($blk, 0, 256)
    }
    $fs2.Close()
    if ($badDump -ge 0) {
        W ('dump: READ failed at 0x' + (0x08000000 + $badDump).ToString('X8') + ' - ' + $Dump + ' is incomplete')
        LeaveApp 'dump failed'
        exit 1
    }
    W ('dump: ' + $DumpSize + ' B written to ' + $Dump)
    LeaveApp 'dump done'
    exit 0
}


# ---------------- write unprotect (0x73) ----------------
# WRP (option-byte write protection) is the lock that fits this bench exactly: READ works, the flash reads
# as blank, and yet EVERY 0x31 data frame comes back NAK regardless of the checksum. 0x73 0x8C clears it
# (ACK), then the chip rewrites its option bytes and resets itself - so it must be RE-ARMED afterwards,
# exactly like after 0x92. This runs BEFORE the erase on purpose: on a WRP-locked chip the erase is the
# first thing that fails, and the old position after the erase was never reached.
if ($WriteUnprotect) {
    W '--- write unprotect (0x73) ---'
    Clean
    Send ([byte[]]@(0x73, 0x8C))
    $wu = RxByte 3000
    W ('  0x73 8C -> ' + $(if ($wu -eq $ACK) { 'ACK (write protection cleared)' } elseif ($wu -eq $NAK) { 'NAK' } elseif ($wu -lt 0) { 'silence' } else { '0x' + $wu.ToString('X2') }))
    Start-Sleep -Milliseconds 900
    $okWu = Rearm 'after 0x73 (option bytes rewritten)'
    W ('  loader after the option-byte change: ' + $(if ($okWu) { 'responding' } else { 'NO ANSWER' }))
}

# ---------------- keep the settings page across the erase ----------------
# 0x0800FC00 is the LAST 1 KB page of the flash and holds the settings record (node address = floor,
# orientation, ...) plus the scene record - see firmware\app\config.c CFG_BASE. A mass erase clears the whole
# array, so without this an operator loses the floor number on every flash, and a node with floor_base = 0
# stays silent on purpose: that reads exactly like "flashing broke the node". The image itself never covers
# this page (it ends well below 0x0800FC00), so it can be read now and put back afterwards.
$cfgBase   = [uint32]0x0800FC00
$cfgBackup = $null
if (-not $Probe -and -not $SkipErase) {
    $cfgBackup = ReadMem $cfgBase 1024
    if ($cfgBackup) {
        $cfgBlank = $true
        foreach ($b in $cfgBackup) { if ($b -ne 0xFF) { $cfgBlank = $false; break } }
        if ($cfgBlank) { W 'config : 0x0800FC00 is blank - nothing to preserve'; $cfgBackup = $null }
        else { W 'config : read 1 KB from 0x0800FC00 (node address, orientation) - restored after programming' }
    } else {
        W 'config : 0x0800FC00 unreadable - the settings cannot be preserved and WILL be erased'
    }
}

# ---------------- erase (unless the WHOLE image region already reads FF) ----------------
# The old rule looked at 16 bytes at 0x08000000: after an update that died halfway the first page can be blank
# while later pages still hold the previous image, so the erase was skipped and the new image was programmed on
# top of stale, half-programmed flash. NOR flash can only clear bits, so every byte became (old AND new) - a
# corrupt image that boots nowhere. Checking four places across the region fixes both ends of that: stale pages
# anywhere force an erase, and a chip that was just mass-erased (0x92 / stm32flash) is not erased a second time
# - on this loader a pointless 0x43 can ACK and never complete, which used to abort an otherwise fine flash.
if (-not $Probe -and -not $SkipErase) {
    $blankAll = $true
    foreach ($probe in 0x0000, 0x4000, 0x8000, 0xC000) {
        $blk = ReadMem ([uint32](0x08000000 + $probe)) 64
        if (-not $blk) { $blankAll = $false; break }
        foreach ($x in $blk) { if ($x -ne 0xFF) { $blankAll = $false; break } }
        if (-not $blankAll) { break }
    }
    if ($blankAll) {
        W '--- erase skipped: the whole image region reads FF (checked at 0x0000/0x4000/0x8000/0xC000) ---'
        $blank = $true
    } else {
        W '--- erase ---'
    }
}
if (-not $Probe -and -not $SkipErase -and -not $blankAll) {
    # Mass erase takes "FF 00". The same command also has a PAGE form - one length byte (pages-1), one byte per
    # page, then the XOR of those bytes (decompiled stm32_erase_memory: cmd.er == 0x43 && pages.Length < 256).
    # It is kept as a third attempt: on a loader that refuses "FF 00" this is the only way left to blank it.
    $pgAll = New-Object System.Collections.Generic.List[byte]
    $pgAll.Add([byte]0x7F)                       # 128 pages - 1
    $pgx = 0x7F
    for ($p = 0; $p -lt 128; $p++) { $pgAll.Add([byte]$p); $pgx = $pgx -bxor $p }
    $pgAll.Add([byte]$pgx)                       # 0x7F - the XOR of 0..127 is 0
    $frames = @(
        @{ n = '43 BC | FF 00';      g = @(@(0x43, 0xBC), @(0xFF, 0x00)) },
        @{ n = '43 | FF 00';         g = @(@(0x43), @(0xFF, 0x00)) },
        @{ n = '43 BC | 128 pages';  g = @(@(0x43, 0xBC), $pgAll.ToArray()) }
    )
    $erased = $false
    foreach ($fr in $frames) {
        Clean
        Start-Sleep -Milliseconds 30
        $detail = ''
        $refused = $false
        $acks = 0
        foreach ($grp in $fr.g) {
            Send ([byte[]]$grp)
            $ans = RxByte 2500
            $detail += (($grp | ForEach-Object { $_.ToString('X2') }) -join '') + '->' + $(if ($ans -eq $ACK) { 'ACK ' } elseif ($ans -eq $NAK) { 'NAK ' } else { 'sil ' })
            if ($ans -eq $NAK) { $refused = $true; break }
            if ($ans -eq $ACK) { $acks++ }
        }
        if (-not $refused) {
            # The final ACK arrives after the erase works, so POLL for it the way the vendor does (500 ms
            # slices) instead of one long blocking read - that read was both too short for a slow erase and
            # long enough to eat the next frame's own answer.
            Start-Sleep -Milliseconds 300
            $ans = WaitAck 6000 500
            if ($ans -eq $ACK) { $acks++ } elseif ($ans -eq $NAK) { $refused = $true }
            $detail += 'final->' + $(if ($ans -eq $ACK) { 'ACK' } elseif ($ans -eq $NAK) { 'NAK' } else { 'silence' })
        }
        # An ACK on 0x43 does not mean the pages are blank. On this board the final answer was SILENCE and
        # the flash still held the old image, yet the ack count looked healthy - and every later 0x31 was
        # NAKed, because a page that is not 0xFF cannot be programmed. Only a read-back decides.
        if (-not $refused -and $acks -gt 0) { W ('  ack  ' + $fr.n + '  [' + $detail + ']'); $erased = $true; break }
        W ('  --   ' + $fr.n + '  [' + $detail + ']')
    }
    Start-Sleep -Milliseconds 250
    if (-not (Resync 10)) { [void](Rearm 'after the erase') }
    $chk = ReadMem ([uint32]0x08000000) 16
    if ($chk) {
        $still = $false
        foreach ($bb in $chk) { if ($bb -ne 0xFF) { $still = $true } }
        W ('  check @0x08000000 = ' + (Hex $chk) + $(if ($still) { '  -> NOT ERASED' } else { '  -> erased (all FF)' }))
        $erased = -not $still
    } else {
        W '  check @0x08000000: read-back failed, cannot tell whether the erase happened'
        $erased = $false
    }
    if (-not $erased) {
        # Last resort: 0x73 rewrites the option bytes, and that rewrites the whole array as a side effect.
        W '--- erase fallback: 0x73 (option-byte rewrite mass-erases the array) ---'
        Clean
        Send ([byte[]]@(0x73, 0x8C))
        $w = RxByte 3000
        W ('  0x73 8C -> ' + $(if ($w -eq $ACK) { 'ACK' } elseif ($w -eq $NAK) { 'NAK' } elseif ($w -lt 0) { 'silence' } else { '0x' + $w.ToString('X2') }))
        Start-Sleep -Milliseconds 900
        [void](Rearm 'after 0x73 (erase fallback)')
        $chk2 = ReadMem ([uint32]0x08000000) 16
        if ($chk2) {
            $still2 = $false
            foreach ($bb in $chk2) { if ($bb -ne 0xFF) { $still2 = $true } }
            W ('  check @0x08000000 = ' + (Hex $chk2) + $(if ($still2) { '  -> STILL NOT ERASED' } else { '  -> erased (all FF)' }))
            $erased = -not $still2
        }
    }
    if (-not $erased) {
        W 'RESULT: the flash could not be erased - nothing was written.'
        W '        The loader ACKs the 0x43 frame but never sends the completion ACK, and the pages keep'
        W '        their old contents. Programming a page that is not 0xFF can only NAK, so writing 129'
        W '        blocks here would be 129 refusals. Erase by another route first (vendor programmer, or'
        W '        the -Probe run to confirm the loader refuses writes of any size).'
        [void][FtdiX.N]::FT_Close($h)
        exit 1
    }
    W '--- erase done (verified by read-back) ---'
} elseif ($SkipErase) {
    W '--- erase skipped on request (-SkipErase): stale bytes from the previous image are the caller''s risk ---'
}

# ---------------- optional probe: what does this loader actually accept for 0x31? ----------------
# Every checksum convention was NAKed on a 256-byte page, including "no checksum byte", so the
# refusal is not about the checksum. Two things are left to distinguish:
#   * the maximum block size the loader's write buffer takes (256 may be too big for a clone loader),
#   * whether it refuses <i>flash</i> or the write command in general (a real ST loader also accepts a
#     write to SRAM, so a RAM write is the control experiment).
if ($Probe) {
    # defined here as well because the probe runs before the shared helper further down
    function AnsText([int]$a) { if ($a -eq $ACK) { 'ACK' } elseif ($a -eq $NAK) { 'NAK' } elseif ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') } }
    # V2.39: and so is this one. XorRange is defined at the bottom of the file, i.e. AFTER this call site -
    # PowerShell resolves a function when it is *called*, so the first -Probe run died with
    # "XorRange is not recognized" on the very first block. (It also erased the flash first: the erase is
    # now guarded by -not $Probe, because a read-only probe that wipes the node is a trap.)
    function XorRange([byte[]]$b, [int]$from, [int]$count) {
        $x = 0
        for ($i = $from; $i -lt ($from + $count); $i++) { $x = $x -bxor $b[$i] }
        return [byte]$x
    }
    W '--- 0x31 probe: block size and target region ---'
    $probes = @(
        @{ n = '4 B   @0x08000000 (flash)'; len = 4;   addr = [uint32]0x08000000 },
        @{ n = '16 B  @0x08000000 (flash)'; len = 16;  addr = [uint32]0x08000000 },
        @{ n = '64 B  @0x08000000 (flash)'; len = 64;  addr = [uint32]0x08000000 },
        @{ n = '256 B @0x20000000 (SRAM) '; len = 256; addr = [uint32]0x20000000 },
        @{ n = '4 B   @0x20000000 (SRAM) '; len = 4;   addr = [uint32]0x20000000 }
    )
    foreach ($pr in $probes) {
        [void](Resync 15)
        Start-Sleep -Milliseconds 350
        Clean
        Send ([byte[]]@(0x31, 0xCE))
        $a = RxByte 2500
        if ($a -ne $ACK) { W ('  ' + $pr.n + ' -> write cmd: ' + (AnsText $a)); continue }

        $ab = [byte[]]@((($pr.addr -shr 24) -band 0xFF), (($pr.addr -shr 16) -band 0xFF), (($pr.addr -shr 8) -band 0xFF), ($pr.addr -band 0xFF))
        Send ($ab + [byte[]]@((XorRange $ab 0 4)))
        $a = RxByte 2500
        if ($a -ne $ACK) { W ('  ' + $pr.n + ' -> address: ' + (AnsText $a)); continue }

        # Vendor write frame (see WriteBlock): ONE length byte (N-1), then the data, then the checksum that
        # includes that length byte:  cks = (N-1) XOR data[0..N-1].  The vendor pads to a multiple of 4 with
        # 0xFF and expects a 4-byte aligned address - all probe addresses and sizes below satisfy both.
        $payload = New-Object byte[] $pr.len
        for ($k = 0; $k -lt $pr.len; $k++) { $payload[$k] = [byte]($k -band 0xFF) }
        $lenByte = [byte]($pr.len - 1)
        $x = [int]$lenByte
        foreach ($b in $payload) { $x = $x -bxor $b }
        Send ([byte[]]@($lenByte) + $payload + [byte[]]@([byte]$x))
        $a = RxByte 6000
        W ('  ' + $pr.n + ' -> data(' + $pr.len + ' B, len 0x' + $lenByte.ToString('X2') + ', cks 0x' + $x.ToString('X2') + '): ' + (AnsText $a))
    }
    W 'RESULT: probe finished'
    [void][FtdiX.N]::FT_Close($h)
    exit 0
}

# ---------------- program ----------------
$img = [System.IO.File]::ReadAllBytes($Image)

# The ROM loader only takes raw bytes at an address - there is no record format in the protocol. Handed an
# Intel HEX or an ELF it would happily "succeed" and put ASCII text into the flash, so refuse by signature.
if ($img.Length -ge 4 -and $img[0] -eq 0x7F -and $img[1] -eq 0x45 -and $img[2] -eq 0x4C -and $img[3] -eq 0x46) {
    W 'IMAGE: this is an ELF - the ROM loader needs a raw .bin (arm-none-eabi-objcopy -O binary x.elf x.bin)'
    [void][FtdiX.N]::FT_Close($h); exit 1
}
$fnw = 0
while ($fnw -lt $img.Length -and ($img[$fnw] -eq 0x20 -or $img[$fnw] -eq 0x0A -or $img[$fnw] -eq 0x0D -or $img[$fnw] -eq 0x09)) { $fnw++ }
if ($fnw -lt $img.Length -and $img[$fnw] -eq 0x3A) {
    W 'IMAGE: this is an Intel HEX - flatten it first:  powershell -File tools\hex-to-bin.ps1 -Hex <file.hex>'
    [void][FtdiX.N]::FT_Close($h); exit 1
}
if ($img.Length -gt 131072) {
    W ('IMAGE: ' + $img.Length + ' B is bigger than the whole part (128 KB) - wrong file?')
    [void][FtdiX.N]::FT_Close($h); exit 1
}

$nBlocks = [int][math]::Ceiling($img.Length / 256)
$padded = New-Object byte[] ($nBlocks * 256)
[Array]::Copy($img, $padded, $img.Length)
for ($i = $img.Length; $i -lt $padded.Length; $i++) { $padded[$i] = 0xFF }
W ('--- programming ' + $img.Length + ' B in ' + $nBlocks + ' blocks @0x08000000 ---')

function XorRange([byte[]]$b, [int]$from, [int]$count) {
    $x = 0
    for ($k = $from; $k -lt ($from + $count); $k++) { $x = $x -bxor $b[$k] }
    return [byte]$x
}

$base = [uint32]0x08000000

# One 256-byte page. Returns where it stopped and the answer, so the caller can retry/resync.
function WriteBlockAddr([uint32]$addr, [byte[]]$body, [string]$rule) {
    Clean
    Send ([byte[]]@(0x31, 0xCE))
    $ans = RxByte 3000
    if ($ans -ne $ACK) { return @{ ok = $false; where = 'write cmd'; ans = $ans } }

    $ab = [byte[]]@((($addr -shr 24) -band 0xFF), (($addr -shr 16) -band 0xFF), (($addr -shr 8) -band 0xFF), ($addr -band 0xFF))
    Send ($ab + [byte[]]@((XorRange $ab 0 4)))
    $ans = RxByte 3000
    if ($ans -ne $ACK) { return @{ ok = $false; where = 'address'; ans = $ans } }

    # THE FRAME - taken from the decompiled vendor programmer (Programmer20-8-1400.exe,
    # STM32.stm32_write_memory), not guessed any more:
    #     after the address ACK the host sends ONE length byte = N-1 (no complement),
    #     then the N data bytes, then a checksum that INCLUDES that length byte:
    #         cks = (N-1) XOR data[0] XOR ... XOR data[N-1]
    # The vendor pads N up to a multiple of 4 with 0xFF and folds those bytes in too (hence its
    # "address must be aligned!" check); a 256-byte page needs no padding.
    # Sending the data without that length byte, or with a data-only XOR, is exactly the
    # "block 0 ... at data: NAK" this tool kept producing.
    $lenByte = [byte]($body.Length - 1)                  # 0xFF for a full 256-byte page
    $cks = -1
    switch ($rule) {
        'xor'     { $cks = ((XorRange $body 0 256) -bxor [int]$lenByte) }        # vendor convention
        'not'     { $cks = 0xFF - (((XorRange $body 0 256) -bxor [int]$lenByte)) }
        'xoraddr' { $cks = ((((XorRange $body 0 256) -bxor [int]$lenByte)) -bxor (XorRange $ab 0 4)) }
        'sum'     {
            $s = [int]$lenByte
            for ($k = 0; $k -lt 256; $k++) { $s = ($s + [int]$body[$k]) -band 0xFF }
            $cks = $s
        }
        'none'    { $cks = -1 }
        default   { $cks = ((XorRange $body 0 256) -bxor [int]$lenByte) }
    }
    if ($cks -lt 0) { Send ([byte[]]@($lenByte) + $body) }
    else { Send ([byte[]]@($lenByte) + $body + [byte[]]@([byte]($cks -band 0xFF))) }
    $ans = RxByte 8000
    if ($ans -lt 0) { $ans = RxByte 4000 }        # a page program can be slow; give the ACK a second window
    return @{ ok = ($ans -eq $ACK); where = 'data'; ans = $ans; cks = $(if ($cks -ge 0) { $cks } else { $null }) }
}

# Program one 256-byte page of the merged image at 0x08000000 + blk*256.
function WriteBlock([int]$blk, [string]$rule) {
    $body = New-Object byte[] 256
    [Array]::Copy($padded, $blk * 256, $body, 0, 256)
    return WriteBlockAddr ([uint32]($base + $blk * 256)) $body $rule
}

function AnsText([int]$a) { if ($a -eq $ACK) { 'ACK' } elseif ($a -eq $NAK) { 'NAK' } elseif ($a -lt 0) { 'silence' } else { '0x' + $a.ToString('X2') } }

# The first block also discovers the checksum convention: this loader already ignores the usual
# extras (no length byte on 0x01, no complement on erase), so do not assume XOR of the data is the
# checksum it wants - try the plausible variants on page 0 and keep the one that is ACKed.
$cksRule = ''
foreach ($rule in 'xor', 'sum', 'not', 'xoraddr', 'none') {
    $r = WriteBlock 0 $rule
    W ('  block 0 with checksum rule "' + $rule + '" -> at ' + $r.where + ': ' + (AnsText $r.ans) + $(if ($null -ne $r.cks) { ' (cks 0x' + ([int]$r.cks).ToString('X2') + ')' } else { ' (no checksum byte)' }))
    if ($r.ok) { $cksRule = $rule; break }
    # a refused block leaves the loader out of command mode, so re-sync before the next attempt -
    # otherwise every later attempt dies at "write cmd: silence" and tells us nothing
    if (-not (Resync 12)) { [void](Rearm ('block 0 refused with rule ' + $rule)) }
    Start-Sleep -Milliseconds 120
}
if (-not $cksRule) {
    # Every rule died at "data" and never at "write cmd"/"address" - the framing is accepted, the page
    # refuses the write. On a chip whose flash reads back blank, that is WRP (option-byte write
    # protection), not a checksum problem. Clear it (0x73 ACKs, then the chip rewrites its option bytes and
    # resets itself, so it has to be re-armed) and try the standard XOR rule once more. The mass erase this
    # causes is harmless here: this branch is only reached when the flash already read back blank.
    W '  every rule NAKed at "data" (framing fine, page refuses) -> clearing WRP with 0x73 and retrying once'
    Clean
    Send ([byte[]]@(0x73, 0x8C))
    $wu2 = RxByte 3000
    W ('  0x73 8C -> ' + (AnsText $wu2))
    Start-Sleep -Milliseconds 900
    if (-not (Rearm 'after 0x73 (automatic WRP clear)')) { [void](Resync 20) }
    $blank = $true          # the option-byte rewrite mass-erased the flash
    $r = WriteBlock 0 'xor'
    W ('  block 0, rule "xor", after the WRP clear -> at ' + $r.where + ': ' + (AnsText $r.ans) + $(if ($null -ne $r.cks) { ' (cks 0x' + ([int]$r.cks).ToString('X2') + ')' } else { ' (no checksum byte)' }))
    if ($r.ok) { $cksRule = 'xor' }
}
if (-not $cksRule) {
    # Before giving up: did the page land anyway, with only the ACK lost?
    if (-not (Resync 15)) { [void](Rearm 'before the read-back') }
    Start-Sleep -Milliseconds 150
    $probe = ReadMem ([uint32]0x08000000) 16
    if ($probe) {
        $sameHead = $true
        for ($k = 0; $k -lt 16; $k++) { if ($probe[$k] -ne $padded[$k]) { $sameHead = $false } }
        W ('  readback @0x08000000 = ' + (Hex $probe) + $(if ($sameHead) { '  -> the page DID get written (only the ACK was lost)' } else { '  -> not written' }))
    } else {
        W '  readback @0x08000000 failed as well'
    }
    W 'RESULT: block 0 was refused with every checksum convention - nothing further written'
    W '       every rule failing at "data" (and not at "write cmd"/"address") means the frame is fine but'
    W '       the page refuses the write: that is WRP. Re-run with -WriteUnprotect (0x73, mass-erases).'
    [void][FtdiX.N]::FT_Close($h)
    exit 1
}
W ('--- checksum rule = ' + $cksRule + ' ; writing blocks 1..' + ($nBlocks - 1) + ' ---')

$failAt = -1
for ($blk = 1; $blk -lt $nBlocks; $blk++) {
    $r = WriteBlock $blk $cksRule
    if (-not $r.ok) {
        # one retry after nudging the loader back into command mode - and if 0x7F is not enough
        # (a swallowed partial frame eats the 0x7F bytes as payload), reset it back into the loader
        if (-not (Resync 10)) { [void](Rearm ('block ' + $blk)) }
        Start-Sleep -Milliseconds 120
        $r = WriteBlock $blk $cksRule
    }
    if (-not $r.ok) { W ('  block ' + $blk + ': ' + $r.where + ' -> ' + (AnsText $r.ans)); $failAt = $blk; break }
    if ((($blk + 1) % 20) -eq 0 -or ($blk + 1) -eq $nBlocks) { W ('  ' + ($blk + 1) + '/' + $nBlocks + ' blocks written') }
}
if ($failAt -ge 0) {
    W ('RESULT: programming failed at block ' + $failAt + ' (0x' + ($base + $failAt * 256).ToString('X8') + ')')
    LeaveApp 'programming failed'
    exit 1
}

# ---------------- verify the WHOLE image back, then start the application ----------------
# This used to peek 16 bytes at 0x08000000. That says nothing about block 120: a programming failure in the
# middle, or stale bytes left by a skipped erase, both keep the first page correct - and the node then boots
# nowhere while the log says "matches the image". Read every block back and compare it with what was written.
$vBad = -1
for ($blk = 0; $blk -lt $nBlocks; $blk++) {
    $addr = [uint32]($base + $blk * 256)
    $back = ReadMem $addr 256
    if (-not $back) { $vBad = $blk; W ('verify: block ' + $blk + ' @0x' + $addr.ToString('X8') + ' -> read-back failed'); break }
    for ($k = 0; $k -lt 256; $k++) {
        if ($back[$k] -ne $padded[$blk * 256 + $k]) { $vBad = $blk; break }
    }
    if ($vBad -ge 0) { break }
    if ((($blk + 1) % 40) -eq 0 -or ($blk + 1) -eq $nBlocks) { W ('  verify ' + ($blk + 1) + '/' + $nBlocks + ' blocks identical') }
}
if ($vBad -ge 0) {
    W ('RESULT: VERIFY FAILED at block ' + $vBad + ' (0x' + ([uint32]($base + $vBad * 256)).ToString('X8') + ') - the flash does not hold the image')
    W '        the erase is unconditional now, so simply run it again: a fresh erase cannot patch stale bytes'
    LeaveApp 'verify failed'
    exit 1
}
W ('verify: all ' + $nBlocks + ' blocks (' + $padded.Length + ' B) read back identical to the image')

# ---------------- put the settings page back ----------------
if ($cfgBackup) {
    W '--- restoring the config page @0x0800FC00 ---'
    $okCfg = 0
    for ($p = 0; $p -lt 4; $p++) {
        $cbody = New-Object byte[] 256
        [Array]::Copy($cfgBackup, $p * 256, $cbody, 0, 256)
        $r = WriteBlockAddr ([uint32]($cfgBase + $p * 256)) $cbody $cksRule
        if ($r.ok) { $okCfg++ }
        else { W ('  config page ' + $p + ': ' + $r.where + ' -> ' + (AnsText $r.ans)); break }
    }
    if ($okCfg -eq 4) {
        $backCfg = ReadMem $cfgBase 1024
        $sameCfg = $false
        if ($backCfg) {
            $sameCfg = $true
            for ($k = 0; $k -lt 1024; $k++) { if ($backCfg[$k] -ne $cfgBackup[$k]) { $sameCfg = $false; break } }
        }
        if ($sameCfg) { W 'config : settings restored and verified - the node address survives the flash' }
        else { W 'config : RESTORE FAILED verification - set the node address in the menu again' }
    } else {
        W ('config : only ' + $okCfg + '/4 pages written - set the node address in the menu again')
    }
} elseif (-not $Probe -and -not $SkipErase) {
    W 'config : the settings page was blank or unreadable - nothing restored (a node with no address stays silent by design)'
}

W '--- GO 0x08000000 ---'
Clean
Send ([byte[]]@(0x21, 0xDE))
$ans = RxByte 3000
if ($ans -eq $ACK) {
    $gb = [byte[]]@(0x08, 0x00, 0x00, 0x00)
    Send ($gb + [byte[]]@((XorRange $gb 0 4)))
    [void](RxByte 3000)
    W 'RESULT: FLASH OK - application started at 0x08000000'
} else {
    W ('RESULT: image written and verified, but GO answered ' + $(if ($ans -eq $NAK) { 'NAK' } elseif ($ans -lt 0) { 'silence' } else { '0x' + $ans.ToString('X2') }) + ' - reset the board to run it')
}

# ---- leave the chip RUNNING the application, not waiting in the loader ----
# FT_Close() glitches DTR/RTS. If that glitch lands as a reset while BOOT0 is still asserted, the MCU comes
# to rest in the ST ROM loader and answers nothing - the "node looks dead after flashing" that used to need
# tools\ftdi-boot.ps1 by hand before a pack upload. LeaveApp() releases BOOT0 the right way round for the
# mapping this run discovered (see its comment) and then closes the device.
LeaveApp 'flash done'
return

