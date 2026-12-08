#
#  build.ps1 -- compile the store harness (REAL store.c + stubs) into an ARM ELF.
#
#      powershell -File work\v36\sim\build.ps1
#
#  Same compiler, flags and CMSIS headers as firmware_4/app/build.ps1. Nothing is flashed and no peripheral
#  is touched; the output is an ELF meant for an emulator.
#
$ErrorActionPreference = 'Continue'
$sim  = $PSScriptRoot
$root = Split-Path (Split-Path (Split-Path $sim -Parent) -Parent) -Parent
$repo = Split-Path $root -Parent
$app  = Join-Path $root 'firmware_4\app'
$fw   = Join-Path $root 'firmware_4'
$cmsis = Join-Path $fw 'vendor-cmsis'

$gcc = Get-ChildItem -LiteralPath (Join-Path $repo 'tools\gcc-arm') -Recurse -Filter 'arm-none-eabi-gcc.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $gcc) { 'arm-none-eabi-gcc not found'; exit 1 }
$bin = $gcc.DirectoryName
$gcc = $gcc.FullName

$common = @('-mcpu=cortex-m3','-mthumb','-Os','-g3','-std=gnu99','-DSTM32F10X_MD',
            ('-I' + $app), ('-I' + (Join-Path $fw 'shared')),
            ('-I' + (Join-Path $cmsis 'CM3\CoreSupport')),
            ('-I' + (Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x')),
            '-ffunction-sections','-fdata-sections','-fno-common','-Wall')

$srcs = @((Join-Path $app 'store.c'), (Join-Path $app 'crc32.c'),
          (Join-Path $sim 'nand_stub.c'), (Join-Path $sim 'uart_stub.c'), (Join-Path $sim 'harness.c'))
$outDir = Join-Path $sim 'out'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$elf = Join-Path $outDir 'store_harness.elf'

$gccArgs = $common + $srcs + @('-T', (Join-Path $sim 'sim.ld'), '-specs=nosys.specs', '-specs=nano.specs',
                               '-Wl,--gc-sections', ('-Wl,-Map=' + (Join-Path $outDir 'store_harness.map')), '-o', $elf)
$log = & $gcc @gccArgs 2>&1
$log | ForEach-Object { [string]$_ } | Set-Content -LiteralPath (Join-Path $outDir 'build.txt') -Encoding utf8
if (-not (Test-Path $elf)) { 'BUILD FAILED - see out\build.txt'; exit 1 }
& (Join-Path $bin 'arm-none-eabi-size.exe') $elf | ForEach-Object { [string]$_ } | Add-Content -LiteralPath (Join-Path $outDir 'build.txt')
'BUILD OK -> ' + $elf

