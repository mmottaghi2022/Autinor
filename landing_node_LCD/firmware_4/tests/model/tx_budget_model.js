//
//  tx_budget_model.js -- executable mirror of ican_tx_budget() after the V3.6 C1 correction.
//
//      node firmware_4/tests/model/tx_budget_model.js
//
//  WHY A MODEL: the function reads ICAN_Rate() and lives in ican.c, which pulls in app.h and the
//  vendor CMSIS headers, so it cannot be compiled off-target; and this machine's QEMU cannot start
//  (STATUS_DLL_NOT_FOUND). The ARITHMETIC is what C1 changed, and it is transcribed here exactly:
//
//      ican.c  #define ICAN_TX_FRAME_BITS      130
//      ican.c  #define ICAN_TX_CYCLES_PER_ITER  26
//      ican.c  if (!kbps) kbps = 100;
//      ican.c  return (130 * (SYSCLK_HZ/1000)) / ((uint32_t)kbps * 26);
//
//  WHAT IT CANNOT PROVE: the real cost per iteration (that came from the disassembly audit), any
//  wall-clock timing, or that the compiler emits this expression - verified separately with objdump
//  (`mov.w r2,#26`, `muls r3,r2`, `udiv r2, 9 360 000, r3` at 0x08009572..0x08009580).
//
'use strict';

const FRAME_BITS   = 130;      /* 111-bit 8-byte frame + 19 stuff bits, worst case */
const CYCLES       = 26;       /* measured 23-26 on the compiled loop; the top is taken */
const SYSCLK_KHZ   = 72000;    /* board.h:22  SYSCLK_HZ 72000000UL, divided by 1000 in the C code */

let checks = 0, failures = 0;
function check(c, what) { checks++; if (!c) { failures++; console.log('  FAIL: ' + what); } }

/* uint16_t kbps, the (!kbps) guard, then the 32-bit multiply and truncating division. */
function budget(kbps) {
    let k = kbps & 0xFFFF;
    if (k === 0) k = 100;
    return Math.floor((FRAME_BITS * SYSCLK_KHZ) / (k * CYCLES));
}

/* the wait that budget buys, in microseconds, at 72 MHz and `cyc` cycles per iteration:
   72 MHz = 72 cycles per microsecond, so us = cycles / (SYSCLK_KHZ / 1000) */
function waitUs(b, cyc) { return (b * cyc) / (SYSCLK_KHZ / 1000); }

/* the intended target: one worst-case frame, in microseconds */
function frameUs(kbps) { return (FRAME_BITS * 1000) / kbps; }

console.log('tx_budget_model -- V3.6 C1: ican_tx_budget() arithmetic');
console.log('  formula: 130 x 72000 / (kbps x 26)');

/* 1. the three rates the firmware can actually run at (s_rates: 100 / 250 / 500, no zero entry) */
check(budget(500) === 720,  '500 kbit/s -> 720 iterations');
check(budget(250) === 1440, '250 kbit/s -> 1 440 iterations');
check(budget(100) === 3600, '100 kbit/s -> 3 600 iterations');
check(budget(0) === 3600,   '0 kbit/s    -> falls back to 100 kbit/s (3 600)');

/* 2. the budget buys AT MOST one worst-case frame at the slowest measured loop cost */
for (const r of [100, 250, 500]) {
    const b = budget(r);
    check(waitUs(b, 26) <= frameUs(r) + 1e-9, r + ': wait at 26 cycles never exceeds the frame time');
    check(Math.abs(waitUs(b, 26) - frameUs(r)) < 1e-9, r + ': wait at 26 cycles equals the frame time');
    check(waitUs(b, 23) < frameUs(r), r + ': at the fast end (23 cycles) the wait is shorter, never longer');
}
check(Math.abs(waitUs(720, 26) - 260) < 1e-9,  '500 kbit/s: 260 us  (was ~750-850 us before C1)');
check(Math.abs(waitUs(1440, 26) - 520) < 1e-9, '250 kbit/s: 520 us');
check(Math.abs(waitUs(3600, 26) - 1300) < 1e-9, '100 kbit/s: 1 300 us');

/* 3. truncation direction: floor, so the wait can only be short, never long */
for (const r of [100, 250, 500, 1, 7, 333, 65535]) {
    const exact = (FRAME_BITS * SYSCLK_KHZ) / ((r === 0 ? 100 : r) * CYCLES);
    check(budget(r) <= Math.floor(exact) + 1e-9, r + ': budget never rounds up');
}

/* 4. boundaries: no zero, no overflow, monotonic */
check(budget(1) === 360000, '1 kbit/s -> 360 000 (largest reachable budget)');
check(budget(65535) === 5,  '65535 kbit/s -> 5 (smallest reachable budget, never 0)');
let prev = Infinity;
for (const r of [100, 250, 500]) {
    const b = budget(r);
    check(b > 0, r + ': budget is never zero');
    check(b < prev, r + ': budget decreases as the rate increases');
    prev = b;
}
/* 32-bit safety: dividend and divisor, exactly as the C code forms them */
check(FRAME_BITS * SYSCLK_KHZ === 9360000, 'dividend is 9 360 000 (fits uint32)');
check(65535 * CYCLES === 1703910, 'largest divisor is 1 703 910 (fits uint32)');
check(9360000 / 1703910 > 5, 'the smallest quotient is > 5, so no divide-to-zero');

/* 5. the correction is strictly shorter than what it replaced (the old x8 constant) */
for (const r of [100, 250, 500]) {
    const oldB = Math.floor((FRAME_BITS * SYSCLK_KHZ) / (r * 8));
    check(budget(r) < oldB, r + ': corrected budget (' + budget(r) + ') is smaller than the old one (' + oldB + ')');
    check(waitUs(oldB, 26) > waitUs(budget(r), 26), r + ': the old budget waited longer in real time');
}

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
if (failures) { console.log('RESULT: ' + failures + ' FAILED'); process.exit(1); }
console.log('RESULT: all pass');
process.exit(0);
