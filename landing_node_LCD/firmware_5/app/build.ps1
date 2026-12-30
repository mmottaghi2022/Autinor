#
#  build.ps1 -- build the LCD node V2.0 application with the ARM GNU toolchain, no make required.
#
#      powershell -File firmware\app\build.ps1
#
#  Same flags and memory map as the Makefile and the Keil project:
#      IROM 0x08002000 (55 KB, 8 KB bootloader below, 1 KB settings page above)
#      IRAM 0x20000000 (20 KB)
#
param(
    [switch]$Clean,
    [switch]$Verbose2,
    [switch]$SafeClock,
    [string[]]$Define = @()      # extra -D<name> for a one-off diagnostic build, e.g. UART_BAUD=115200
)

$ErrorActionPreference = 'Continue'
# --- paths are derived from this file's own location, never typed ----------------------------------
#  The tree moves between machines (drive letter, folder name); a hard-coded D:\Projects\Autinor made
#  the first build after such a move fail with "stm32f10x.h: No such file or directory" - partly
#  because firmware\vendor-cmsis is a junction and a copy leaves it empty (see link-cmsis.ps1).
$root    = $PSScriptRoot                                     # ...\landing_node_LCD\firmware\app
$fwDir   = Split-Path $root -Parent                          # ...\landing_node_LCD\firmware
$nodeDir = Split-Path $fwDir -Parent                         # ...\landing_node_LCD  (mk-flash-image.ps1 lives here)
$repo    = Split-Path $nodeDir -Parent                       # ...\Autinor           (the toolchain and tools\out live here)
$logDir  = Join-Path $fwDir 'out'          # firmware_2\out - this line keeps its own build log
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log  = Join-Path $logDir 'build.txt'
Set-Content -LiteralPath $log -Value ('=== build ' + (Get-Date).ToString('HH:mm:ss')) -Encoding utf8

# --- the vendor CMSIS junction: re-create it instead of dying on a missing header ---
$cmsisProbe = Join-Path $fwDir 'vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x\stm32f10x.h'
if (-not (Test-Path -LiteralPath $cmsisProbe)) {
    $relink = Join-Path $fwDir 'link-cmsis.ps1'
    if (Test-Path -LiteralPath $relink) {
        $relinkLog = Join-Path $logDir 'cmsis-link.txt'
        & powershell -NoProfile -ExecutionPolicy Bypass -File $relink *> $relinkLog
        Add-Content -LiteralPath $log ('cmsis link: ' + (((Get-Content -LiteralPath $relinkLog -Raw) -replace "`r?`n", ' ').Trim()))
    }
}

# --- find the toolchain (use the STRING path: "& $fileInfo" silently does nothing in PS 5.1) ---
$gccExe = Get-ChildItem -LiteralPath (Join-Path $repo 'tools\gcc-arm') -Recurse -Filter 'arm-none-eabi-gcc.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $gccExe) { Add-Content -LiteralPath $log 'arm-none-eabi-gcc not found - run tools\out\get-arm-gcc.ps1'; exit 1 }
$bin = $gccExe.DirectoryName
$gcc = $gccExe.FullName
$objcopy = Join-Path $bin 'arm-none-eabi-objcopy.exe'
$sizeexe = Join-Path $bin 'arm-none-eabi-size.exe'
Add-Content -LiteralPath $log ('toolchain: ' + $bin)

$cmsis = Join-Path $root '..\vendor-cmsis'
$outDir = Join-Path $root 'out'
$objDir = Join-Path $outDir 'obj'
if ($Clean -and (Test-Path $objDir)) { Remove-Item -LiteralPath $objDir -Recurse -Force }
New-Item -ItemType Directory -Path $objDir -Force | Out-Null

# --- what to compile ---
$srcs = @('main','app','lcd','nand','store','font','layout','map','proto','ican','ican_ring','uart','usb','uio','crep','config','menu','crc32','disk','msc','uid','ota_layout_guard')
$cmsisSrcs = @(
    # core_cm3.c is deliberately NOT built: it implements the exclusive-access intrinsics with
    # "strexb r0,r0,[r1]", which GCC rejects outright ("registers may not be the same"). Nothing in
    # this firmware uses them - only the inline CMSIS accessors and direct register addresses.
    @{ name = 'system_stm32f10x';   path = (Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x\system_stm32f10x-.c') }
)
$asm = Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x\startup\gcc_ride7\startup_stm32f10x_md.s'

$common = @(
    '-mcpu=cortex-m3', '-mthumb', '-Os', '-g3', '-std=gnu99',
    '-DSTM32F10X_MD',
    ('-I' + $root),
    ('-I' + (Join-Path $fwDir 'shared')),          # ota_map.h - one definition for app and boot
    ('-I' + (Join-Path $cmsis 'CM3\CoreSupport')),
    ('-I' + (Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x')),
    '-ffunction-sections', '-fdata-sections', '-fno-common'
)
$warn = @('-Wall', '-Wextra', '-Wno-unused-parameter')
if (-not $Verbose2) { $warn = @() }
# -SafeClock: a diagnostic build that never touches the crystal or the PLL (see main.c). It exists to
# answer one question - is the image even being started? - without the clock tree in the way.
if ($SafeClock) { $common += '-DSAFE_CLOCK' }
# --- V3.6: NO SILENTLY IGNORED DEFINES ---------------------------------------------------------
#  A -D name that the sources never mention is accepted by the compiler and changes nothing, so the
#  image silently differs from what the operator asked for (V3.5 produced three identical images once
#  through a mis-quoted define list). Every name is checked here: a legal identifier AND actually
#  referenced in app\*.c|*.h. Otherwise the build stops before compiling anything.
$badDefines = @()
foreach ($d in $Define) {
    $name = ($d -split '=')[0]
    if ($name -notmatch '^[A-Z][A-Z0-9_]*$') { $badDefines += ($d + '   (not a legal -D name)'); continue }
    $hit = @(Select-String -Path (Join-Path $root '*.c'), (Join-Path $root '*.h') `
                            -Pattern ('\b' + $name + '\b') -List -ErrorAction SilentlyContinue)
    if ($hit.Count -eq 0) { $badDefines += ($d + '   (never referenced in app\*.c|*.h)') }
    else                  { $common += ('-D' + $d) }
}
if ($badDefines.Count -gt 0) {
    Add-Content -LiteralPath $log '--- DEFINE CHECK FAILED, nothing was compiled ---'
    foreach ($b in $badDefines) { Add-Content -LiteralPath $log ('  ' + $b) }
    exit 1
}
if ($Define.Count) { Add-Content -LiteralPath $log ('defines: ' + ($Define -join ' ')) }

# --- V4.0 ENABLE_MINI_USB: the Mini-USB stack is OFF in production --------------------------------
#  The port (app.h ENABLE_MINI_USB): 1 = usb.c (CDC console) + msc.c (Mass Storage) + disk.c (the FAT12
#  volume in the NAND); 0 = none of it. A plain build is the PRODUCTION build, so 0 is passed here
#  explicitly and shows up in the compiler line below; the legacy image is built with
#  -Define ENABLE_MINI_USB=1. With 0 the three USB-only sources are not compiled at all, so a stray
#  USB_*/MSC_*/DISK_* call in an unguarded file is a LINK ERROR, not a silently enabled port.
$usbArg = @($Define | Where-Object { ($_ -split '=')[0] -eq 'ENABLE_MINI_USB' })
$usbVal = '0'
if ($usbArg.Count -gt 0) {
    $usbVal = ($usbArg[0] -split '=')[1]
} else {
    $common += '-DENABLE_MINI_USB=0'
    Add-Content -LiteralPath $log 'defines: ENABLE_MINI_USB=0 (production default - Mini-USB off)'
}
if ($usbVal -ne '1') {
    $srcs = @($srcs | Where-Object { ($_ -ne 'usb') -and ($_ -ne 'msc') -and ($_ -ne 'disk') })
}
Add-Content -LiteralPath $log ('mini-usb: ENABLE_MINI_USB=' + $usbVal + ' -> sources ' + ($srcs -join ' '))

# The real compiler command line, recorded so a define set can be verified from evidence instead of the
# operator's intention (the V3.4 report's unanswered question Q5/Q7 came from exactly that gap).
Add-Content -LiteralPath $log ('argv: ' + $gcc + ' ' + ($common -join ' '))

$objs = @()
$errors = 0
$warnings = 0

function Compile([string]$src, [string]$objName, [string[]]$extra) {
    $obj = Join-Path $objDir ($objName + '.o')
    # splatting needs a VARIABLE: "& $exe @(...)" passes the whole array as one argument
    $gccArgs = @($common) + @($extra) + @('-c', $src, '-o', $obj)
    $out = & $gcc @gccArgs 2>&1
    $out | ForEach-Object {
        $line = [string]$_
        Add-Content -LiteralPath $log ('  ' + $line)
        if ($line -match 'error:')   { $script:errors++ }
        if ($line -match 'warning:') { $script:warnings++ }
    }
    if (Test-Path $obj) { $script:objs += $obj; Add-Content -LiteralPath $log ('  ok  ' + $objName) }
    else { Add-Content -LiteralPath $log ('  FAILED ' + $objName) }
}

Add-Content -LiteralPath $log '--- application sources ---'
foreach ($s in $srcs) { Compile (Join-Path $root ($s + '.c')) $s $warn }

Add-Content -LiteralPath $log '--- CMSIS ---'
foreach ($c in $cmsisSrcs) {
    if (Test-Path $c.path) { Compile $c.path $c.name @() }
    else { Add-Content -LiteralPath $log ('  MISSING ' + $c.path); $errors++ }
}

Add-Content -LiteralPath $log '--- startup ---'
if (Test-Path $asm) { Compile $asm 'startup_stm32f10x_md' @() }
else { Add-Content -LiteralPath $log ('  MISSING ' + $asm); $errors++ }

if ($errors -gt 0) {
    Add-Content -LiteralPath $log ('--- ' + $errors + ' error(s), ' + $warnings + ' warning(s): stopping before the link ---')
    exit 1
}

Add-Content -LiteralPath $log '--- link ---'
$elf = Join-Path $outDir 'lcdnode.elf'
$map = Join-Path $outDir 'lcdnode.map'
$linkArgs = @()
$linkArgs += $common
$linkArgs += ('-T' + (Join-Path $root 'linker.ld'))
$linkArgs += '-specs=nosys.specs'
$linkArgs += '-specs=nano.specs'
$linkArgs += '-Wl,--gc-sections'
$linkArgs += ('-Wl,-Map=' + $map)
$linkArgs += '-Wl,--print-memory-usage'
$linkArgs += $objs
$linkArgs += '-o'
$linkArgs += $elf
$link = & $gcc @linkArgs 2>&1
$link | ForEach-Object { Add-Content -LiteralPath $log ('  ' + [string]$_) }

if (-not (Test-Path $elf)) { Add-Content -LiteralPath $log 'LINK FAILED'; exit 1 }

& $sizeexe $elf 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  size: ' + $_) }
& $objcopy -O ihex $elf (Join-Path $outDir 'lcdnode.hex') 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  ' + $_) }
& $objcopy -O binary $elf (Join-Path $outDir 'lcdnode.bin') 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  ' + $_) }

# --- V4.0 static guard: a Mini-USB-free image must not carry any USB/MSC/DISK code ----------------
#  Reads the linker map of the image just built and fails the build when ENABLE_MINI_USB=0 and anything
#  of the port is in it - or when the shared CAN1 RX0 vector (named USB_LP_CAN1_RX0_IRQHandler on this
#  part) or its fifo_drain() is NOT. Runs on every production build, so reactivating the Mini-USB by
#  accident (an unguarded call, a source list edit) stops here instead of on the bench.
if ($usbVal -ne '1') {
    $mapTxt = Get-Content -LiteralPath $map -Raw
    $leaks  = @()
    foreach ($pat in @('\\obj\\usb\.o', '\\obj\\msc\.o', '\\obj\\disk\.o',
                       '\bUSB_IrqHandler\b', '\bUSB_Init\b', '\bUSB_Poll\b', '\bUSB_WriteAll\b',
                       '\bUSB_SendStr\b', '\bUSB_Available\b', '\bUSB_ReadByte\b', '\bUSB_DbgPrint\b',
                       '\bMSC_Init\b', '\bMSC_Poll\b', '\bMSC_TxGet\b',
                       '\bDISK_Init\b', '\bDISK_Read\b', '\bDISK_Write\b', '\bDISK_PaintBackground\b')) {
        if ($mapTxt -match $pat) { $leaks += $pat }
    }
    $missing = @()
    foreach ($need in @('USB_LP_CAN1_RX0_IRQHandler', 'fifo_drain')) {
        if ($mapTxt -notmatch ('\b' + $need + '\b')) { $missing += $need }
    }
    if (($leaks.Count -gt 0) -or ($missing.Count -gt 0)) {
        Add-Content -LiteralPath $log '--- MINI-USB GUARD FAILED (ENABLE_MINI_USB=0) ---'
        foreach ($l in $leaks)   { Add-Content -LiteralPath $log ('  USB/MSC/DISK symbol in the image: ' + $l) }
        foreach ($m in $missing) { Add-Content -LiteralPath $log ('  CAN symbol missing from the map: ' + $m) }
        exit 1
    }
    Add-Content -LiteralPath $log '--- mini-usb guard ok: no USB/MSC/DISK symbol in the image, USB_LP_CAN1_RX0_IRQHandler + fifo_drain present ---'
}

$hexLen = if (Test-Path (Join-Path $outDir 'lcdnode.hex')) { (Get-Item (Join-Path $outDir 'lcdnode.hex')).Length } else { 0 }
$binLen = if (Test-Path (Join-Path $outDir 'lcdnode.bin')) { (Get-Item (Join-Path $outDir 'lcdnode.bin')).Length } else { 0 }
Add-Content -LiteralPath $log ('--- built: hex ' + $hexLen + ' B, bin ' + $binLen + ' B ---')

# --- the image the programmer writes: boot + app merged, named after the version in app.h ---
#  mk-flash-image.ps1 requires the version in the file name so a bench can tell builds apart, and that
#  name used to be typed by hand. It drifted: the V2.3 build was merged as "lcdnode-full-v2.2.bin" and
#  the only place "2.3" existed was inside the chip (MAP_InfoLine() prints it). Read the number from the
#  header instead, so the artefact and the running firmware cannot disagree.
$verNum = @(Select-String -LiteralPath (Join-Path $root 'app.h') -Pattern '^#define\s+APP_VERSION_(MAJOR|MINOR)\s+(\d+)' |
            ForEach-Object { $_.Matches[0].Groups[2].Value })
if ($verNum.Count -eq 2) {
    $ver     = 'v' + $verNum[0] + '.' + $verNum[1]
    $bootHex = Join-Path $fwDir 'boot\out\boot.hex'
    $mk      = Join-Path $nodeDir 'tools\mk-flash-image.ps1'
    if ((Test-Path $bootHex) -and (Test-Path $mk)) {
        $fullHex = Join-Path $fwDir ('out\lcdnode-full-' + $ver + '.hex')
        $fullBin = Join-Path $fwDir ('out\lcdnode-full-' + $ver + '.bin')
        & powershell -NoProfile -ExecutionPolicy Bypass -File $mk -Boot $bootHex `
              -App (Join-Path $outDir 'lcdnode.hex') -Out $fullHex -Bin $fullBin `
              *> (Join-Path $logDir 'merge.txt')
        if (Test-Path $fullBin) {
            Add-Content -LiteralPath $log ('--- image ' + $ver + ': ' + $fullBin + '  ' +
                        (Get-Item -LiteralPath $fullBin).Length + ' B ---')
        } else {
            Add-Content -LiteralPath $log ('--- merge ' + $ver + ' FAILED: see tools\out\merge.txt ---')
        }
    } else {
        Add-Content -LiteralPath $log ('--- no boot hex / merge tool, app image only (' + $bootHex + ') ---')
    }
} else {
    Add-Content -LiteralPath $log '--- APP_VERSION_MAJOR/MINOR not in app.h: no merged image ---'
}
Add-Content -LiteralPath $log 'done'
# explicit: the merge child process can leave a non-zero $LASTEXITCODE behind even when everything was written
exit 0

