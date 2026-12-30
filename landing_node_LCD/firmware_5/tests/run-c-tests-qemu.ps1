#
#  run-c-tests-qemu.ps1 -- build the host-side test programs and RUN them on an emulated Cortex-M3.
#
#      powershell -File firmware_4\tests\run-c-tests-qemu.ps1
#      powershell -File firmware_4\tests\run-c-tests-qemu.ps1 -Test session_expiry_test
#
#  WHY: the tests in tests\ are plain C (printf + a return code) and run-tests.ps1 needs an x86 compiler
#  for them. This machine has none - but it has the ARM toolchain the firmware is built with and QEMU, so
#  the same sources are compiled for the target core and executed with semihosting: stdout comes back on
#  the console and the test's return value becomes QEMU's exit status (tests\qemu\semihost.c does that).
#
#  This is a BUILD-AND-RUN tool for the tests only. It links no firmware source except the file each test
#  says it needs (can_ring_test -> app/ican_ring.c) and produces nothing that can be flashed.
#
#  Exit codes:  0 = every test passed and printed "RESULT: all pass"
#               1 = a test failed (or printed nothing conclusive)
#               2 = the toolchain or QEMU was not found, so NOTHING was run
#
param(
    [string]$CC = '',
    [string]$Qemu = '',
    [string[]]$Test = @()
)

# 'Continue', not 'Stop': the ARM linker writes its (harmless) newlib stub warnings to stderr, and under
# 'Stop' that surfaces as a terminating NativeCommandError. Every step below checks $LASTEXITCODE or
# Test-Path itself instead.
$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$fw   = Split-Path $here -Parent
$node = Split-Path $fw -Parent
$repo = Split-Path $node -Parent
$app  = Join-Path $fw 'app'
$out  = Join-Path $here 'out'
$glue = Join-Path $here 'qemu\semihost.c'
$ld   = Join-Path $here 'qemu\test-qemu.ld'
New-Item -ItemType Directory -Path $out -Force | Out-Null

# --- toolchain ------------------------------------------------------------------------------------
if (-not $CC) {
    $g = Get-ChildItem -LiteralPath (Join-Path $repo 'tools\gcc-arm') -Recurse -Filter 'arm-none-eabi-gcc.exe' `
                       -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($g) { $CC = $g.FullName }
}
if (-not $CC -or -not (Test-Path -LiteralPath $CC)) {
    Write-Host 'SKIP: arm-none-eabi-gcc not found (pass -CC <path>). NOTHING was run.'
    exit 2
}

# --- qemu -----------------------------------------------------------------------------------------
if (-not $Qemu) {
    # The user-local install comes first: it is the one whose DLLs load here (the Program Files copy
    # fails with 0xC0000135 - see work\v36\V3.6_STORAGE_QEMU_VALIDATION.md, "libcrypto-3-x64.dll").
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
    Write-Host 'SKIP: qemu-system-arm not found (pass -Qemu <path>). NOTHING was run.'
    exit 2
}

Write-Host ('compiler: ' + $CC)
Write-Host ('qemu    : ' + $Qemu)

# --- the tests, and the one extra source each may need ---------------------------------------------
$all = @(
    @{ name = 'can_ring_test';        src = @((Join-Path $here 'can_ring_test.c'), (Join-Path $app 'ican_ring.c')) },
    @{ name = 'proto_session_test';   src = @((Join-Path $here 'proto_session_test.c')) },
    @{ name = 'session_expiry_test';  src = @((Join-Path $here 'session_expiry_test.c')) },
    # V3.7 investigation: the REAL proto.c + the REAL ican_ring.c, driven through PROTO_PollCan():
    # one PING (0x2A0 op 0x01) must produce exactly one IDENT (0x2A1). proto.c includes app.h ->
    # board.h -> stm32f10x.h, so this one needs the vendor CMSIS include paths (compile only - the
    # bxCAN registers it names are never read, the test stands in for ican.c's two receive calls).
    @{ name = 'proto_ping_test';
       src   = @((Join-Path $here 'proto_ping_test.c'), (Join-Path $app 'proto.c'), (Join-Path $app 'ican_ring.c'));
       flags = @('-DSTM32F10X_MD',
                 ('-I' + $app), ('-I' + (Join-Path $fw 'shared')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\CoreSupport')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x'))) },
    # V4.3 (S-A): the response identity block, the S1 silence, targeted PING/PROGRESS, the E1 TARGET
    # hand-over and the DLC != 8 reject - the REAL proto.c + ican_ring.c with a functional STORE/UID model.
    @{ name = 'proto_v43_test';
       src   = @((Join-Path $here 'proto_v43_test.c'), (Join-Path $app 'proto.c'), (Join-Path $app 'ican_ring.c'));
       flags = @('-DSTM32F10X_MD',
                 ('-I' + $app), ('-I' + (Join-Path $fw 'shared')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\CoreSupport')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x'))) },
    # V4.4 (S-B1): the identified attempt - BEGIN2 attempt id + high-water, the duplicate no-op, the
    # legacy-command guards, PROGRESS status 6, END2 (status 7/8 with the id echo) and ABORT2.
    @{ name = 'proto_v44_test';
       src   = @((Join-Path $here 'proto_v44_test.c'), (Join-Path $app 'proto.c'), (Join-Path $app 'ican_ring.c'));
       flags = @('-DSTM32F10X_MD',
                 ('-I' + $app), ('-I' + (Join-Path $fw 'shared')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\CoreSupport')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x'))) },
    # V4.6: temporary SID ('S' on 0x7E0, field rate), TARGET_SID (one-frame session open), slotted
    # broadcast answers (periodic DATA ACK, DATA NAK, END2 result, OP_BATCH) + the V4.4 regression.
    @{ name = 'proto_v46_test';
       src   = @((Join-Path $here 'proto_v46_test.c'), (Join-Path $app 'proto.c'), (Join-Path $app 'ican_ring.c'));
       flags = @('-DSTM32F10X_MD',
                 ('-I' + $app), ('-I' + (Join-Path $fw 'shared')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\CoreSupport')),
                 ('-I' + (Join-Path $fw 'vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x'))) }
)
if ($Test.Count) { $all = @($all | Where-Object { $Test -contains $_.name }) }

$failed = 0
$ran    = 0

foreach ($t in $all) {
    $elf = Join-Path $out ($t.name + '.elf')
    $log = Join-Path $out ($t.name + '.build.txt')
    $extra = @()
    if ($t.ContainsKey('flags')) { $extra = @($t.flags) }
    $args = @('-mcpu=cortex-m3', '-mthumb', '-Os', '-g', '-std=gnu99', '-Wall', '-Wextra',
              ('-I' + $here)) + $extra + $t.src + @($glue, '-T', $ld,
              '-specs=nosys.specs', '-specs=nano.specs', '-Wl,--gc-sections', '-o', $elf)
    $o = & $CC @args 2>&1
    ($o | ForEach-Object { [string]$_ }) | Set-Content -LiteralPath $log -Encoding utf8
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $elf)) {
        Write-Host ('FAIL (compile): ' + $t.name + ' - see tests\out\' + $t.name + '.build.txt')
        $failed++
        continue
    }
    $warn = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue | Where-Object { $_ -match '(?i)warning' })
    if ($warn.Count) { $warn | ForEach-Object { Write-Host ('  ' + $_) } }

    Write-Host ('--- ' + $t.name + ' (on mps2-an385) ---')
    $stdout = Join-Path $out ($t.name + '.run.txt')
    $stderr = Join-Path $out ($t.name + '.run.err.txt')
    # ProcessStartInfo, NOT Start-Process -RedirectStandardOutput: in PowerShell 5.1 the Process
    # object that combination returns reports an EMPTY ExitCode, and this runner then calls a test
    # that printed "RESULT: all pass" a failure ("FAIL: can_ring_test exit "). Measured 2026-12-15;
    # the same note is in work\v36\sim\proposed\run-qemu.ps1.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $Qemu
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.Arguments = '-M mps2-an385 -cpu cortex-m3 -nographic -semihosting-config enable=on,target=native -kernel "' + $elf + '"'
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit(60000)
    if (-not $done) {
        try { $p.Kill() } catch { }
        Write-Host ('FAIL (timeout): ' + $t.name)
        $failed++
        continue
    }
    $p.WaitForExit()
    $pOut = ''; $pErr = ''
    try { $pOut = [string]$outTask.Result } catch { }
    try { $pErr = [string]$errTask.Result } catch { }
    # WriteAllText: an empty stream must stay a 0-byte file (Set-Content writes a newline instead)
    [System.IO.File]::WriteAllText($stdout, $pOut)
    [System.IO.File]::WriteAllText($stderr, $pErr)
    $rc = $p.ExitCode
    # The semihosting console (SYS_WRITE0) of this QEMU build goes to STDERR when stdout is a pipe
    # (measured 2026-12-15: outLen=0, errLen=160 for a passing run), so BOTH streams are scanned.
    # Looking at stdout alone is what made every test report "printed no RESULT line".
    $text = ''
    foreach ($f in @($stdout, $stderr)) {
        if (Test-Path -LiteralPath $f) {
            foreach ($ln in Get-Content -LiteralPath $f) {
                Write-Host ('  ' + $ln)
                $text += [string]$ln + "`n"
            }
        }
    }
    $ran++
    if ($rc -ne 0) {
        Write-Host ('FAIL: ' + $t.name + ' exit ' + $rc)
        if (Test-Path -LiteralPath $stderr) { (Get-Content -LiteralPath $stderr) | Select-Object -First 10 | ForEach-Object { Write-Host ('  ' + $_) } }
        $failed++
        continue
    }
    if ($text -notmatch 'RESULT: all pass') {
        Write-Host ('FAIL: ' + $t.name + ' exited 0 but printed no RESULT line')
        $failed++
    }
}

Write-Host ''
if ($failed) { Write-Host ('RESULT: ' + $failed + ' failure(s)'); exit 1 }
if ($ran -eq 0) { Write-Host 'RESULT: nothing was run'; exit 2 }
Write-Host ('RESULT: all ' + $ran + ' test program(s) pass on mps2-an385')
exit 0
