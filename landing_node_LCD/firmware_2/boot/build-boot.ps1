#
#  build-boot.ps1 -- build the 8 KB serial bootloader (firmware_2\boot) with the ARM GNU toolchain.
#
#      powershell -File firmware_2\boot\build-boot.ps1
#      powershell -File firmware_2\boot\build-boot.ps1 -Define STAGE1_NAND_SELFTEST   # bench: NAND report
#
#  It lives at 0x08000000 and is what makes field updates possible at 2 Mbaud. Same toolchain, same
#  style as the application build: no make, no IDE.
#
param(
    [string[]]$Define = @()      # extra -D<name>, e.g. STAGE1_NAND_SELFTEST
)

$ErrorActionPreference = 'Continue'
# --- paths are derived from this file's own location, never typed (the tree moves between machines) --
$root   = $PSScriptRoot                                      # ...\landing_node_LCD\firmware\boot
$fwDir  = Split-Path $root -Parent                           # ...\landing_node_LCD\firmware
$repo   = Split-Path (Split-Path $fwDir -Parent) -Parent     # ...\Autinor
$logDir = Join-Path $fwDir 'out'          # firmware_2\out - separate from firmware\out
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log  = Join-Path $logDir 'build-boot.txt'
Set-Content -LiteralPath $log -Value ('=== boot build ' + (Get-Date).ToString('HH:mm:ss')) -Encoding utf8

$gccExe = Get-ChildItem -LiteralPath (Join-Path $repo 'tools\gcc-arm') -Recurse -Filter 'arm-none-eabi-gcc.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $gccExe) { Add-Content -LiteralPath $log 'no toolchain'; exit 1 }
$gcc = $gccExe.FullName
$objcopy = Join-Path $gccExe.DirectoryName 'arm-none-eabi-objcopy.exe'
$sizeexe = Join-Path $gccExe.DirectoryName 'arm-none-eabi-size.exe'

$cmsis = Join-Path $fwDir 'vendor-cmsis'
# the vendor tree is reached through a junction, and a copy to a new machine leaves it empty (link-cmsis.ps1)
if (-not (Test-Path -LiteralPath (Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x\stm32f10x.h'))) {
    $relink = Join-Path $fwDir 'link-cmsis.ps1'
    if (Test-Path -LiteralPath $relink) {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $relink *> (Join-Path $logDir 'cmsis-link.txt')
        Add-Content -LiteralPath $log ('cmsis link: ' + (((Get-Content -LiteralPath (Join-Path $logDir 'cmsis-link.txt') -Raw) -replace "`r?`n", ' ').Trim()))
    }
}
$outDir = Join-Path $root 'out'
$objDir = Join-Path $outDir 'obj'
New-Item -ItemType Directory -Path $objDir -Force | Out-Null

$defs = @('-DSTM32F10X_MD')
foreach ($d in $Define) { $defs += ('-D' + $d); Add-Content -LiteralPath $log ('extra define: ' + $d) }
$incs = @(('-I' + $root),
          ('-I' + (Join-Path $fwDir 'shared')),      # ota_map.h - one definition for app and boot
          ('-I' + (Join-Path $cmsis 'CM3\CoreSupport')),
          ('-I' + (Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x')))
$common = @('-mcpu=cortex-m3', '-mthumb', '-Os', '-g3', '-std=gnu99') + $defs + $incs +
          @('-ffunction-sections', '-fdata-sections', '-fno-common')

$srcs = @()
Get-ChildItem -LiteralPath $root -Filter *.c | ForEach-Object { $srcs += $_.FullName }
Add-Content -LiteralPath $log ('sources: ' + (($srcs | ForEach-Object { Split-Path $_ -Leaf }) -join ', '))

$errors = 0
$objs = @()
foreach ($s in $srcs) {
    $o = Join-Path $objDir ((Split-Path $s -Leaf) -replace '\.c$', '.o')
    $a = @($common) + @('-c', $s, '-o', $o)
    $out = & $gcc @a 2>&1
    $out | ForEach-Object {
        $line = [string]$_
        Add-Content -LiteralPath $log ('  ' + $line)
        if ($line -match 'error:') { $script:errors++ }
    }
    if (Test-Path $o) { $objs += $o; Add-Content -LiteralPath $log ('  ok  ' + (Split-Path $s -Leaf)) }
    else { Add-Content -LiteralPath $log ('  FAILED ' + (Split-Path $s -Leaf)) }
}

# startup + system need a linker script for the bootloader's own map: 0x08000000, 8 KB
$asm = Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x\startup\gcc_ride7\startup_stm32f10x_md.s'
if (Test-Path $asm) {
    $o = Join-Path $objDir 'startup_boot.o'
    $a = @($common) + @('-c', $asm, '-o', $o)
    & $gcc @a 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  ' + [string]$_) }
    if (Test-Path $o) { $objs += $o }
}
$sys = Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x\system_stm32f10x-.c'
if (Test-Path $sys) {
    $o = Join-Path $objDir 'system_boot.o'
    $a = @($common) + @('-c', $sys, '-o', $o)
    & $gcc @a 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  ' + [string]$_) }
    if (Test-Path $o) { $objs += $o }
}

$ld = Join-Path $root 'linker-boot.ld'
if (-not (Test-Path $ld)) { Add-Content -LiteralPath $log ('MISSING ' + $ld); exit 1 }

Add-Content -LiteralPath $log '--- link ---'
$elf = Join-Path $outDir 'boot.elf'
$map = Join-Path $outDir 'boot.map'
$la = @()
$la += $common
$la += ('-T' + $ld)
$la += '-specs=nosys.specs'
$la += '-specs=nano.specs'
$la += '-Wl,--gc-sections'
$la += ('-Wl,-Map=' + $map)
$la += '-Wl,--print-memory-usage'
$la += $objs
$la += '-o'
$la += $elf
& $gcc @la 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  ' + [string]$_) }

if (Test-Path $elf) {
    & $sizeexe $elf 2>&1 | ForEach-Object { Add-Content -LiteralPath $log ('  size: ' + [string]$_) }
    & $objcopy -O ihex $elf (Join-Path $outDir 'boot.hex') 2>&1 | Out-Null
    & $objcopy -O binary $elf (Join-Path $outDir 'boot.bin') 2>&1 | Out-Null
    Add-Content -LiteralPath $log ('built: boot.bin ' + (Get-Item (Join-Path $outDir 'boot.bin')).Length + ' B')
} else {
    Add-Content -LiteralPath $log ('LINK FAILED (' + $errors + ' compile error(s))')
}
Add-Content -LiteralPath $log 'done'
