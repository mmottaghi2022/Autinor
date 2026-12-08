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
    foreach ($c in @('C:\Program Files\qemu\qemu-system-arm.exe',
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
    @{ name = 'session_expiry_test';  src = @((Join-Path $here 'session_expiry_test.c')) }
)
if ($Test.Count) { $all = @($all | Where-Object { $Test -contains $_.name }) }

$failed = 0
$ran    = 0

foreach ($t in $all) {
    $elf = Join-Path $out ($t.name + '.elf')
    $log = Join-Path $out ($t.name + '.build.txt')
    $args = @('-mcpu=cortex-m3', '-mthumb', '-Os', '-g', '-std=gnu99', '-Wall', '-Wextra',
              ('-I' + $here)) + $t.src + @($glue, '-T', $ld,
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
    $p = Start-Process -FilePath $Qemu -PassThru -NoNewWindow `
            -ArgumentList @('-M', 'mps2-an385', '-cpu', 'cortex-m3', '-nographic',
                            '-semihosting-config', 'enable=on,target=native', '-kernel', $elf) `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $done = $p.WaitForExit(60000)
    if (-not $done) {
        try { $p.Kill() } catch { }
        Write-Host ('FAIL (timeout): ' + $t.name)
        $failed++
        continue
    }
    $p.Refresh()
    $rc = $p.ExitCode
    $text = ''
    if (Test-Path -LiteralPath $stdout) {
        foreach ($ln in Get-Content -LiteralPath $stdout) {
            Write-Host ('  ' + $ln)
            $text += [string]$ln + "`n"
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
