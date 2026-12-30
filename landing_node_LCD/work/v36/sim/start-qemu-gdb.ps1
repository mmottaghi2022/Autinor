#
#  start-qemu-gdb.ps1 -- start the QEMU model of the store harness FROZEN at reset with a gdb
#  server, so a debugger (gdb, or VS Code: "QEMU harness (cppdbg, gdb :1234)") can attach.
#
#      powershell -File work\v36\sim\start-qemu-gdb.ps1            # gdb server on :1234
#      powershell -File work\v36\sim\start-qemu-gdb.ps1 -Port 1235
#
#  This is the launcher of the VS Code launch configuration in landing_node_LCD\.vscode\launch.json
#  (preLaunchTask "qemu: harness (mps2-an385, gdb :1234)"). It is the same command line the
#  runner work\v36\sim\proposed\run-qemu.ps1 uses:
#
#      qemu-system-arm -M mps2-an385 -nographic -S -gdb tcp::<port> -kernel out\store_harness_qemu.elf
#
#  -S keeps the CPU at reset until the debugger says `continue`, so nothing races an attach.
#  Rebuild the ELF first if firmware_4\app\store.c changed (see the compile line in run-qemu.ps1:
#  real store.c + crc32.c + nand_stub.c + uart_stub.c + harness.c, -T sim-qemu.ld).
#
#  It prints two lines a background task matcher can key on, then waits for QEMU to exit:
#      qemu: starting ...
#      qemu: gdb server listening on localhost:<port>  (pid <pid>)
#
param(
    [int]    $Port = 1234,
    [string] $Elf  = '',
    [string] $Qemu = ''
)

$ErrorActionPreference = 'Continue'
$sim = $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $sim 'harness.c'))) { $sim = Split-Path $sim -Parent }
if (-not $Elf)  { $Elf  = Join-Path $sim 'out\store_harness_qemu.elf' }

if (-not $Qemu) {
    foreach ($c in @('C:\Users\User\AppData\Local\qemu\qemu-system-arm.exe',
                     'C:\Program Files\qemu\qemu-system-arm.exe',
                     'C:\Program Files (x86)\qemu\qemu-system-arm.exe')) {
        if (Test-Path -LiteralPath $c) { $Qemu = $c; break }
    }
}
if (-not $Qemu) {
    $cmd = Get-Command 'qemu-system-arm' -ErrorAction SilentlyContinue
    if ($cmd) { $Qemu = $cmd.Source }
}
if (-not $Qemu -or -not (Test-Path -LiteralPath $Qemu)) {
    Write-Host 'qemu: ERROR qemu-system-arm.exe not found (pass -Qemu <path> or install QEMU)'
    exit 2
}
if (-not (Test-Path -LiteralPath $Elf)) {
    Write-Host ('qemu: ERROR harness ELF missing: ' + $Elf)
    exit 2
}

Write-Host ('qemu: starting ' + $Qemu)
Write-Host ('qemu: elf      ' + $Elf)
$p = Start-Process -FilePath $Qemu -PassThru -WindowStyle Hidden `
        -ArgumentList @('-M','mps2-an385','-nographic','-S','-gdb',('tcp::' + $Port),'-kernel',$Elf)

$deadline = (Get-Date).AddSeconds(20)
$listening = $false
while ((Get-Date) -lt $deadline) {
    if ($p.HasExited) { break }
    if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { $listening = $true; break }
    Start-Sleep -Milliseconds 200
}
if (-not $listening) {
    Write-Host ('qemu: ERROR gdb port ' + $Port + ' never opened')
    try { if (-not $p.HasExited) { $p.Kill() } } catch { }
    exit 3
}
Write-Host ('qemu: gdb server listening on localhost:' + $Port + '  (pid ' + $p.Id + ')')
Write-Host 'qemu: attach with the debugger now (VS Code: Run > Start Debugging, "QEMU harness (cppdbg, gdb :1234)")'
$p.WaitForExit()
Write-Host ('qemu: exited, code ' + $p.ExitCode)
