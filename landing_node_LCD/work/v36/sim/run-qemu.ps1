#
#  run-qemu.ps1 -- build the harness for QEMU, start the model, and debug it with this toolchain's gdb.
#
#      powershell -File work\v36\sim\run-qemu.ps1
#
#  Requires ONE of these to exist first (neither is installed on this machine as of 2026-12-07):
#      winget install SoftwareFreedomConservancy.QEMU          (adds qemu-system-arm to PATH)
#  or  pip install qemu                                       (no: use winget - the Windows build is the one needed)
#
#  What it does:
#      1. links out\store_harness_qemu.elf with sim-qemu.ld (code at 0x00000000, RAM at 0x20000000)
#      2. starts  qemu-system-arm -M mps2-an385 -kernel ... -s -S   (frozen at reset, gdb server on :1234)
#      3. runs    arm-none-eabi-gdb  with dump.gdb: breakpoint on sim_done, run, dump sim_results[]
#
$ErrorActionPreference = 'Continue'
$sim  = $PSScriptRoot
$root = Split-Path (Split-Path (Split-Path $sim -Parent) -Parent) -Parent
$repo = Split-Path $root -Parent
$app  = Join-Path $root 'firmware_4\app'
$fw   = Join-Path $root 'firmware_4'
$cmsis = Join-Path $fw 'vendor-cmsis'
$outDir = Join-Path $sim 'out'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

$gcc = Get-ChildItem -LiteralPath (Join-Path $repo 'tools\gcc-arm') -Recurse -Filter 'arm-none-eabi-gcc.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $gcc) { 'arm-none-eabi-gcc not found'; exit 1 }
$bin = $gcc.DirectoryName
$gcc = $gcc.FullName
$gdb = Join-Path $bin 'arm-none-eabi-gdb.exe'

$common = @('-mcpu=cortex-m3','-mthumb','-Os','-g3','-std=gnu99','-DSTM32F10X_MD',
            ('-I' + $app), ('-I' + (Join-Path $fw 'shared')),
            ('-I' + (Join-Path $cmsis 'CM3\CoreSupport')),
            ('-I' + (Join-Path $cmsis 'CM3\DeviceSupport\ST\STM32F10x')),
            '-ffunction-sections','-fdata-sections','-fno-common')
$srcs = @((Join-Path $app 'store.c'), (Join-Path $app 'crc32.c'), (Join-Path $sim 'nand_stub.c'),
          (Join-Path $sim 'uart_stub.c'), (Join-Path $sim 'harness.c'))
$elf = Join-Path $outDir 'store_harness_qemu.elf'

$gccArgs = $common + $srcs + @('-T', (Join-Path $sim 'sim-qemu.ld'), '-specs=nosys.specs', '-specs=nano.specs',
                               '-Wl,--gc-sections', '-o', $elf)
& $gcc @gccArgs 2>&1 | ForEach-Object { [string]$_ } | Set-Content -LiteralPath (Join-Path $outDir 'build-qemu.txt') -Encoding utf8
if (-not (Test-Path $elf)) { 'LINK FAILED - see out\build-qemu.txt'; exit 1 }
'linked: ' + $elf

$qemu = Get-Command 'qemu-system-arm' -ErrorAction SilentlyContinue
if (-not $qemu) {
    ''
    'qemu-system-arm is NOT installed, so nothing can be executed yet.'
    '  install with:  winget install SoftwareFreedomConservancy.QEMU'
    '  then re-run this script. The ELF above is already built and ready.'
    exit 2
}

$qp = Start-Process -FilePath $qemu.Source -ArgumentList @('-M','mps2-an385','-kernel',('"' + $elf + '"'),
                     '-nographic','-s','-S') -PassThru
Start-Sleep -Milliseconds 800
& $gdb --batch -x (Join-Path $sim 'dump.gdb')
$qp | Stop-Process -Force -ErrorAction SilentlyContinue
