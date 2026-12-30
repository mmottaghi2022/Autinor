#
#  run-tests.ps1 -- build and run the host-side unit tests of the CAN session hardening.
#
#      powershell -File firmware_3\tests\run-tests.ps1
#      powershell -File firmware_3\tests\run-tests.ps1 -CC C:\path\to\gcc.exe
#
#  Exit codes:  0 = every test passed
#               1 = a test failed
#               2 = no host C compiler found, so the C tests were NOT run
#
#  What is tested where:
#    can_ring_test.c       the real app/ican_ring.c, compiled on the host. No mocks, no hardware.
#    proto_session_test.c  a model of the session servicing order (proto.c cannot be compiled on a host:
#                          it pulls in app.h and the CMSIS headers).
#    session_expiry_test.c a model of the V3.6 expiry lifecycle: session_alive() is a pure predicate,
#                          session_tick() is the only owner of the expiry, of the transfer abort and of
#                          the ownership release. It also reproduces the V3.5 defect it fixes.
#    model\*.js            the same policies in JavaScript, run when `node` is available. They are a
#                          MIRROR for machines without a C compiler - the C is the authority.
#
#  No host C compiler? run-c-tests-qemu.ps1 builds the same C tests for the Cortex-M3 and runs them on
#  QEMU, and model\expiry_model.js executes the lifecycle model here. Neither is used to claim that a
#  test that was skipped has passed.
#
param(
    [string]$CC = ''
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$app  = Join-Path (Split-Path $here -Parent) 'app'
$out  = Join-Path $here 'out'
New-Item -ItemType Directory -Path $out -Force | Out-Null

function Find-CC {
    if ($CC) { if (Test-Path -LiteralPath $CC) { return $CC } else { Write-Host ('no compiler at ' + $CC); return '' } }
    foreach ($n in @('gcc','clang','tcc','cc')) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    return ''
}

$cc = Find-CC
$failed = 0
$ran    = 0

if (-not $cc) {
    Write-Host 'SKIP: no host C compiler found (gcc, clang, tcc or cc).'
    Write-Host '      The C tests were NOT run. Pass -CC <path>, install a compiler, or run'
    Write-Host '      tests\run-c-tests-qemu.ps1 (ARM toolchain + QEMU).'
} else {
    Write-Host ('compiler: ' + $cc)

    $jobs = @(
        @{ name = 'can_ring_test';      src = @((Join-Path $here 'can_ring_test.c'), (Join-Path $app 'ican_ring.c')) },
        @{ name = 'proto_session_test'; src = @((Join-Path $here 'proto_session_test.c')) },
        @{ name = 'session_expiry_test'; src = @((Join-Path $here 'session_expiry_test.c')) }
    )

    foreach ($j in $jobs) {
        $exe = Join-Path $out ($j.name + '.exe')
        $args = @('-std=gnu99','-Wall','-Wextra','-O1','-I' + $here) + $j.src + @('-o',$exe)
        $o = & $cc @args 2>&1
        if ($o) { $o | ForEach-Object { Write-Host ('  ' + [string]$_) } }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exe)) {
            Write-Host ('FAIL (compile): ' + $j.name)
            $failed++
            continue
        }
        Write-Host ('--- ' + $j.name + ' ---')
        & $exe
        $rc = $LASTEXITCODE
        $ran++
        if ($rc -ne 0) { Write-Host ('FAIL: ' + $j.name + ' exit ' + $rc); $failed++ }
    }
}

# --- the JavaScript mirrors, when node exists ---------------------------------
$node = Get-Command node -ErrorAction SilentlyContinue
if ($node) {
    foreach ($f in @('ring_model.js','session_model.js','expiry_model.js','prep_model.js','tx_budget_model.js','holdoff_model.js','v46_slot_model.js')) {
        $p = Join-Path $here ('model\' + $f)
        if (-not (Test-Path -LiteralPath $p)) { continue }
        Write-Host ('--- mirror ' + $f + ' ---')
        & $node.Source $p
        if ($LASTEXITCODE -ne 0) { Write-Host ('FAIL (mirror): ' + $f); $failed++ }
        $ran++
    }
}

Write-Host ''
if ($failed) { Write-Host ('RESULT: ' + $failed + ' failure(s)'); exit 1 }
if ($ran -eq 0) { Write-Host 'RESULT: nothing was run'; exit 2 }
if (-not $cc) {
    Write-Host ('RESULT: all ' + $ran + ' JavaScript mirror program(s) pass; the 3 C program(s) were NOT run (no host compiler)')
    exit 0
}
Write-Host ('RESULT: all ' + $ran + ' test program(s) pass')
exit 0
