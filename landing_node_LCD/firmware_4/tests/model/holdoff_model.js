//
//  holdoff_model.js -- executable mirror of the V4.1 DIAGNOSTIC-ONLY FIFO0 hold-off
//                      (ican.c: ICAN_DiagHoldOff, console W / X / Y = k 1 / 2 / 3)
//                      and of the [DRN] per-drain record emitted by fifo_drain().
//
//      node firmware_4/tests/model/holdoff_model.js
//
//  WHY A MODEL: ICAN_DiagHoldOff() lives in ican.c (app.h + vendor CMSIS) and touches PRIMASK, CAN1,
//  IWDG and DWT, so it cannot be compiled off-target. The DECISION LOGIC - every precondition, the
//  mask/restore pairing, the guard, the refusal codes - is transcribed here statement for statement
//  from ican.c; the C is the authority. What this model cannot prove is hardware behaviour (the
//  release timing question); that needs the bench (work/v36/V41_FIFO0_MULTI_FRAME_HARDWARE_TEST_PLAN.md).
//
//  SOURCE CHECKS at the end read app/ican.c, app/ican.h and app/proto.c and assert the structural
//  invariants of work/v36/V41_HOLD_OFF_MECHANISM_SAFETY_REVIEW.md (C1-C16): no RF0R write in the
//  hold-off routine, the mask helpers on every exit path, the IWDG reload inside the loop, the DWT
//  guard, the three single-letter console commands under DIAG_TRACE, and the [DRN] record pushed
//  after the loop (nothing inserted between the RFOM0 store and the next mailbox read).
//
'use strict';

const fs = require('fs');
const path = require('path');

let checks = 0, failures = 0;
function check(c, what) { checks++; if (!c) { failures++; console.log('  FAIL: ' + what); } }

/* ---- constants mirrored from ican.c --------------------------------------------------------------- */
const HOLDOFF_MS      = 250;       /* DIAG_HOLDOFF_MS      */
const HOLDOFF_MAXITER = 4000000;   /* DIAG_HOLDOFF_MAXITER */
const CORE_HZ         = 72000000;  /* g_core_hz at 72 MHz (the C uses the real value) */

/* status codes (DIAG_ARM_*), mirrored 1:1 */
const OK = 0, TIMEOUT = 1, REF_FMP = 2, REF_FMPIE0 = 3, REF_PM = 4, REF_BUSY = 5, REF_NOCOUNT = 6;

/* ---- the environment the hold-off sees ---------------------------------------------------------- */
function mkEnv(o) {
    const e = Object.assign({
        fmp: 0,             /* CAN1->RF0R & FMP0[1:0]                                              */
        fmpie0: 1,          /* CAN1->IER & CAN_IER_FMPIE0                                          */
        primask: 0,         /* PRIMASK as the main loop sees it                                    */
        busy: 0,            /* PROTO_IsBusy()                                                      */
        dwt: 1000,          /* DWT->CYCCNT                                                         */
        dwtStep: 1,         /* cycles per model step; 0 = a frozen counter                         */
        coreHz: CORE_HZ,
        ms: 0,              /* "msTimer": never advanced by the mirror, never read by the routine  */
        schedule: null,     /* optional function(env, iteration) that stores host frames            */
        reads: 0,           /* FMP0 reads made by the hold-off                                     */
        rf0rWrites: 0,      /* RF0R writes made by the hold-off (must stay 0)                       */
        iwdg: 0,            /* IWDG->KR = 0xAAAA reloads made inside the loop                       */
        recs: [],           /* DIAG records pushed                                                  */
        lines: [],          /* text printed                                                         */
    }, o || {});
    return e;
}

function pushRec(env, rec) { env.recs.push(rec); }

/* ---- ICAN_DiagHoldOff(k), transcribed from ican.c ------------------------------------------------ */
function holdOff(env, k) {
    if (k < 1 || k > 3) return { rc: 0, st: null };

    /* preconditions, checked BEFORE masking (C4/C5) */
    const pm0  = env.primask;
    let   ier  = env.fmpie0 ? 1 : 0;
    let   fmp  = env.fmp & 3;
    const busy = env.busy ? 1 : 0;
    let   st;

    if (busy)              st = REF_BUSY;
    else if (pm0 !== 0)    st = REF_PM;
    else if (!ier)         st = REF_FMPIE0;
    else if (fmp !== 0)    st = REF_FMP;
    else                   st = 0xFF;          /* all clear: arm */

    if (st !== 0xFF) {
        env.lines.push('[ARM] refused k=' + k + ' reason=' + st + ' fmp=' + fmp +
                       ' pm=' + (pm0 ? 1 : 0) + ' ie=' + ier + ' busy=' + busy);
        pushRec(env, { kind: 'ARM', k: k, st: st, fmp: fmp, pm: pm0 ? 1 : 0, ie: ier, it: 0 });
        return { rc: 0, st: st };
    }

    env.lines.push('[ARM] k=' + k);

    /* ican_irq_save(): save PRIMASK, then mask */
    const primask = env.primask;
    env.primask = 1;

    /* re-check under the mask */
    ier = env.fmpie0 ? 1 : 0;
    fmp = env.fmp & 3;
    let it = 0;
    st = OK;
    if (!ier)              st = REF_FMPIE0;
    else if (fmp !== 0)    st = REF_FMP;

    if (st === OK) {
        /* the cycle counter must advance (else the time bound does not exist) */
        const t0 = env.dwt;
        env.dwt += env.dwtStep * 8;                  /* the C spin: 8 volatile iterations */
        if (env.dwt === t0) {
            st = REF_NOCOUNT;
        } else {
            const limit  = Math.floor(env.coreHz / 1000) * HOLDOFF_MS;   /* (g_core_hz/1000)*250 */
            const tStart = env.dwt;
            while ((env.fmp & 3) < k) {
                env.reads++;
                it++;
                env.dwt += env.dwtStep;
                if (env.schedule) env.schedule(env, it);                 /* frames arriving from the bus */
                if (((env.dwt - tStart) >= limit) || (it >= HOLDOFF_MAXITER)) { st = TIMEOUT; break; }
                env.iwdg++;                          /* IWDG->KR = 0xAAAA - NOT the timeout */
            }
            fmp = env.fmp & 3;
            if (st === OK && fmp < k) st = TIMEOUT;
        }
    }

    /* record while still masked, then restore the saved PRIMASK on EVERY path */
    pushRec(env, { kind: 'ARM', k: k, st: st, fmp: fmp, pm: pm0 ? 1 : 0, ie: ier, it: it });
    env.primask = primask;

    if (st === OK || env.fmp > 0) {
        /* the pending RX0 interrupt runs the unchanged fifo_drain() with FMP0 = snapshot; it releases
           what it copies, so FMP0 is 0 afterwards. ctx=I (an interrupt). */
        const snap = env.fmp & 3;
        pushRec(env, { kind: 'DRN', k: snap, n: snap, ctx: 'I', fovr: 0,
                       full: snap === 3 ? 1 : 0, fmp_end: 0 });
        env.fmp = 0;
    }

    return { rc: st === OK ? 1 : 0, st: st };
}

/* ---- [DRN] record + snapshot loop, mirrored from ican.c fifo_drain() (DIAG_TRACE block) ----------- */
function drnRec(snapshot, copies, ctxFlag, fovrAtEntry, fullAtEntry, fmpEnd) {
    return { kind: 'DRN', k: snapshot, n: copies, ctx: ctxFlag ? 'I' : 'P',
             fovr: fovrAtEntry, full: fullAtEntry, fmp_end: fmpEnd };
}
/* one drain call over a tiny FIFO: snapshot at entry, copy+release that many, then the [DRN] record */
function drainTrace(ctxFlag, fifo, fovrAtEntry, fullAtEntry) {
    const snap = fifo.length & 3;
    const got = [];
    let left = snap;
    while (left) {
        left--;
        got.push(fifo.shift());
    }
    return { rec: drnRec(snap, got.length, ctxFlag, fovrAtEntry, fullAtEntry, fifo.length & 3), got };
}

/* schedules: frames are stored by the bus while the hold-off is masked (one per 10 iterations) */
function arrivalSchedule(target) {
    return function (e, it) {
        if (it % 10 === 0 && (e.fmp & 3) < target) e.fmp = (e.fmp + 1) & 3;
    };
}

console.log('holdoff_model -- V4.1 diagnostic-only FIFO0 hold-off (ican.c ICAN_DiagHoldOff)');

/* ---- 1. arming k = 1, 2, 3: success, mask restored, nothing written to RF0R ---------------------- */
for (const k of [1, 2, 3]) {
    const env = mkEnv({ schedule: arrivalSchedule(k) });
    const r = holdOff(env, k);
    check(r.rc === 1 && r.st === OK, 'k=' + k + ': arms and returns ok');
    check(env.primask === 0, 'k=' + k + ': saved PRIMASK restored to 0 (interrupts enabled again)');
    check(env.fmp === 0, 'k=' + k + ': the pending drain took the frames (FMP0 back to 0)');
    check(env.rf0rWrites === 0, 'k=' + k + ': no RF0R write in the hold-off');
    check(env.iwdg > 0, 'k=' + k + ': the IWDG was reloaded inside the loop');
    check(env.lines[0] === '[ARM] k=' + k, 'k=' + k + ': "[ARM] k=' + k + '" printed before masking');
    const arm = env.recs.filter(x => x.kind === 'ARM')[0];
    check(!!arm && arm.st == OK && arm.k === k && arm.fmp === k, 'k=' + k + ': [ARM] record st=0, fmp=k');
    check(arm.pm === 0 && arm.ie === 1, 'k=' + k + ': [ARM] record carries pm=0 ie=1');
    const drn = env.recs.filter(x => x.kind === 'DRN')[0];
    check(!!drn && drn.k === k && drn.n === k && drn.ctx === 'I', 'k=' + k + ': [DRN] k=n=' + k + ' ctx=I');
    check(drn.full === (k === 3 ? 1 : 0), 'k=' + k + ': [DRN] full=' + (k === 3 ? 1 : 0));
    check(drn.fovr === 0, 'k=' + k + ': [DRN] fovr=0');
}

/* ---- 2. refusal: FMP0 already non-zero ---------------------------------------------------------- */
{
    const env = mkEnv({ fmp: 2, schedule: arrivalSchedule(3) });
    const r = holdOff(env, 2);
    check(r.rc === 0 && r.st === REF_FMP, 'FMP0=2: refused with st=2');
    check(env.primask === 0, 'FMP0=2: no mask was taken (primask untouched)');
    check(env.reads === 0 && env.iwdg === 0, 'FMP0=2: no wait, no IWDG reload');
    check(env.rf0rWrites === 0, 'FMP0=2: no RF0R write');
    check(env.lines[0].indexOf('[ARM] refused') === 0, 'FMP0=2: refusal text printed');
    check(env.recs[0].st === REF_FMP && env.recs[0].fmp === 2, 'FMP0=2: [ARM] record st=2 fmp=2');
    check(env.recs.length === 1, 'FMP0=2: no drain record (nothing was armed)');
    check(env.fmp === 2, 'FMP0=2: the FIFO was left as it was');
}

/* ---- 3. refusal: FMPIE0 disabled ------------------------------------------------------------------ */
{
    const env = mkEnv({ fmpie0: 0 });
    const r = holdOff(env, 1);
    check(r.rc === 0 && r.st === REF_FMPIE0, 'FMPIE0=0: refused with st=3');
    check(env.primask === 0 && env.reads === 0, 'FMPIE0=0: no mask, no wait');
    check(env.recs[0].ie === 0 && env.recs[0].st === REF_FMPIE0, 'FMPIE0=0: [ARM] record ie=0 st=3');
}

/* ---- 4. refusal: protocol busy -------------------------------------------------------------------- */
{
    const env = mkEnv({ busy: 1 });
    const r = holdOff(env, 1);
    check(r.rc === 0 && r.st === REF_BUSY, 'busy: refused with st=5');
    check(env.primask === 0 && env.reads === 0, 'busy: no mask, no wait');
    check(env.recs[0].st === REF_BUSY, 'busy: [ARM] record st=5');
    /* precedence: busy wins over the other refusal causes */
    const env2 = mkEnv({ busy: 1, fmp: 1, fmpie0: 0, primask: 1 });
    check(holdOff(env2, 1).st === REF_BUSY, 'busy + others: busy is checked first');
}

/* ---- 5. refusal: saved PRIMASK not zero ---------------------------------------------------------- */
{
    const env = mkEnv({ primask: 1 });
    const r = holdOff(env, 2);
    check(r.rc === 0 && r.st === REF_PM, 'PRIMASK=1: refused with st=4');
    check(env.primask === 1, 'PRIMASK=1: the mask is untouched (never enabled behind the caller)');
    check(env.reads === 0 && env.iwdg === 0, 'PRIMASK=1: no wait');
    check(env.recs[0].pm === 1 && env.recs[0].st === REF_PM, 'PRIMASK=1: [ARM] record pm=1 st=4');
}

/* ---- 6. timeout, guard bound, interrupt restoration ----------------------------------------------- */
{
    /* coreHz scaled to 1 kHz in the mirror: (1000/1000)*250 = 250 model iterations for the 250 ms guard */
    const env = mkEnv({ coreHz: 1000 });           /* no frames arrive */
    const r = holdOff(env, 2);
    check(r.rc === 0 && r.st === TIMEOUT, 'timeout: st=1');
    check(env.primask === 0, 'timeout: PRIMASK restored (the RX0 interrupt can run)');
    check(env.iwdg > 0, 'timeout: the loop reloaded the IWDG while waiting');
    check(env.reads === 250, 'timeout: stopped at the cycle guard (250 iterations at coreHz=1000)');
    check(env.recs[0].st === TIMEOUT && env.recs[0].it === 250, 'timeout: [ARM] record st=1 it=250');
    check(env.fmp === 0 && env.recs.length === 1, 'timeout with 0 frames: nothing drained, no drain rec');

    /* one of the two frames arrives: timeout still restores, the pending drain takes the 1 frame */
    const env2 = mkEnv({ coreHz: 1000, schedule: arrivalSchedule(1) });
    const r2 = holdOff(env2, 2);
    check(r2.st === TIMEOUT, 'partial: st=1 (only 1 of 2 arrived)');
    check(env2.primask === 0, 'partial: PRIMASK restored');
    check(env2.fmp === 0, 'partial: the pending drain took the frame that had arrived');
    const drn = env2.recs.filter(x => x.kind === 'DRN')[0];
    check(!!drn && drn.k === 1 && drn.n === 1 && drn.ctx === 'I', 'partial: [DRN] k=1 n=1 ctx=I');
    check(env2.recs[0].st === TIMEOUT && env2.recs[0].fmp === 1, 'partial: [ARM] record st=1 fmp=1');
}

/* ---- 7. the IWDG reload is not the timeout; a frozen cycle counter refuses ------------------------- */
{
    const env = mkEnv({ coreHz: 1000 });
    holdOff(env, 3);
    check(env.iwdg > 0 && env.recs[0].st === TIMEOUT, 'reload is not the timeout: guard fired while reloading');
    check(env.reads === 250 && env.iwdg >= env.reads - 1, 'IWDG reloaded on (nearly) every iteration');

    /* the guard must be shorter than the worst-case IWDG period (0.667 s at f_LSI 60 kHz) */
    const limit72 = Math.floor(72000000 / 1000) * HOLDOFF_MS;      /* 18 000 000 cycles */
    const iwdgMin = Math.floor(0.667 * 72000000);                   /* ~48 000 000 cycles */
    check(limit72 === 18000000, 'guard at 72 MHz is 18 000 000 cycles (250 ms)');
    check(limit72 < iwdgMin, 'guard (250 ms) is shorter than the worst-case IWDG period (667 ms)');

    const envFrozen = mkEnv({ dwtStep: 0 });
    const rf = holdOff(envFrozen, 1);
    check(rf.rc === 0 && rf.st === REF_NOCOUNT, 'frozen DWT: refused with st=6');
    check(envFrozen.primask === 0, 'frozen DWT: PRIMASK restored');
    check(envFrozen.reads === 0, 'frozen DWT: no unbounded wait started');
}

/* ---- 8. no RF0R write anywhere in the hold-off (model) -------------------------------------------- */
{
    const envs = [mkEnv({ schedule: arrivalSchedule(3) }), mkEnv({ fmp: 1 }), mkEnv({ fmpie0: 0 }),
                  mkEnv({ busy: 1 }), mkEnv({ primask: 1 }), mkEnv({ coreHz: 1000 }),
                  mkEnv({ dwtStep: 0 })];
    for (const e of envs) { holdOff(e, 2); check(e.rf0rWrites === 0, 'every path: rf0rWrites stays 0'); }
}

/* ---- 9. [DRN] record: zero-copy entries kept, ISR vs polling context identified ------------------- */
{
    const z = drainTrace(1, [], 0, 0);
    check(z.rec.k === 0 && z.rec.n === 0 && z.rec.ctx === 'I', 'zero-copy ISR entry: [DRN] k=0 n=0 ctx=I kept');
    check(z.got.length === 0, 'zero-copy entry copies nothing');

    const d2 = drainTrace(1, ['A', 'B'], 0, 0);
    check(d2.rec.k === 2 && d2.rec.n === 2 && d2.rec.ctx === 'I', 'two frames, ISR: [DRN] k=2 n=2 ctx=I');
    check(d2.got.join('') === 'AB' && d2.rec.fmp_end === 0, 'two frames: A then B, FMP0 0 after the loop');

    const d3 = drainTrace(1, ['A', 'B', 'C'], 0, 1);
    check(d3.rec.k === 3 && d3.rec.n === 3 && d3.rec.full === 1, 'three frames: [DRN] k=3 n=3 full=1');
    check(d3.got.join('') === 'ABC', 'three frames: A B C in order');

    const dp = drainTrace(0, ['A', 'B'], 0, 0);
    check(dp.rec.ctx === 'P' && dp.rec.n === 2, 'polling drain: [DRN] ctx=P');

    const df = drainTrace(1, ['A'], 1, 0);
    check(df.rec.k === 1 && df.rec.n === 1 && df.rec.fovr === 1, '[DRN] fovr=1 when FOVR0 was seen at entry');

    const z2 = drnRec(0, 0, 0, 0, 0, 0);
    check(z2.k === 0 && z2.n === 0 && z2.ctx === 'P', 'zero-copy polling entry is recorded too (ctx=P)');
}

/* ---- 10. SOURCE checks: the C invariants of the safety review (C1-C16) --------------------------- */
{
    const appDir   = path.join(__dirname, '..', '..', 'app');
    /* the repository files are CRLF: normalise so the line-based checks below are EOL-independent */
    const srcIcan  = fs.readFileSync(path.join(appDir, 'ican.c'), 'utf8').replace(/\r\n/g, '\n');
    const srcIcanH = fs.readFileSync(path.join(appDir, 'ican.h'), 'utf8').replace(/\r\n/g, '\n');
    const srcProto = fs.readFileSync(path.join(appDir, 'proto.c'), 'utf8').replace(/\r\n/g, '\n');

    const hoStart = srcIcan.indexOf('uint8_t ICAN_DiagHoldOff(uint8_t k)');
    const hoEnd   = srcIcan.indexOf('#endif /* DIAG_TRACE */', hoStart);
    const hoBody  = (hoStart >= 0 && hoEnd > hoStart) ? srcIcan.slice(hoStart, hoEnd) : '';
    check(hoBody.length > 1000, 'source: ICAN_DiagHoldOff found in ican.c');
    check(!/RF0R\s*(\|=|=)(?!=)/.test(hoBody), 'source: no RF0R write in the hold-off routine');
    check(/CAN1->RF0R\s*&\s*CAN_RF0R_FMP0/.test(hoBody), 'source: the hold-off reads FMP0 (read-only)');
    check(hoBody.indexOf('ican_irq_save(') >= 0 && hoBody.indexOf('ican_irq_restore(') >= 0,
          'source: PRIMASK save/restore helpers used');
    check((hoBody.match(/ican_irq_restore\(/g) || []).length >= 2,
          'source: PRIMASK restored on the refusal path too');
    check(hoBody.indexOf('IWDG->KR = 0xAAAA') >= 0, 'source: IWDG reload inside the hold-off loop');
    check(hoBody.indexOf('DIAG_HOLDOFF_MS') >= 0 && hoBody.indexOf('DIAG_DWT_CYCCNT') >= 0,
          'source: DWT-bounded guard in the hold-off');
    check(hoBody.indexOf('msTimer') < 0, 'source: the hold-off never uses msTimer');
    check(hoBody.indexOf('fifo_drain') < 0, 'source: the hold-off never calls fifo_drain itself');
    check(hoBody.indexOf('PROTO_IsBusy') >= 0, 'source: PROTO_IsBusy is a refusal condition');
    check(/DIAG_ARM_REF_FMP\b/.test(hoBody) && /DIAG_ARM_REF_FMPIE0\b/.test(hoBody) &&
          /DIAG_ARM_REF_PM\b/.test(hoBody) && /DIAG_ARM_REF_BUSY\b/.test(hoBody),
          'source: the four refusal codes are present');
    check(/UART_Debug\("\[ARM\] k="\);[\s\S]*?ican_irq_save\(\)/.test(hoBody),
          'source: "[ARM] k=" printed BEFORE the mask');

    const guardIdx = srcIcan.lastIndexOf('#if defined(DIAG_TRACE)', hoStart);
    const endifIdx = srcIcan.lastIndexOf('#endif', hoStart);
    check(guardIdx >= 0 && endifIdx < guardIdx, 'source: the hold-off is inside #if defined(DIAG_TRACE)');

    /* fifo_drain: nothing between the RFOM0 store and the end of the loop body except the DX-B block */
    const storeIdx = srcIcan.indexOf('CAN1->RF0R |= CAN_RF0R_RFOM0;');
    const whileEnd = srcIcan.indexOf('\n    }\n', storeIdx);
    check(storeIdx > 0 && whileEnd > storeIdx, 'source: the release store found in fifo_drain');
    let afterStore = srcIcan.slice(storeIdx + 'CAN1->RF0R |= CAN_RF0R_RFOM0;'.length, whileEnd);
    afterStore = afterStore.replace(/#if defined\(DIAG_TRACE\) && defined\(CAN_DIAG_RFOM_WAIT\)[\s\S]*?#endif/g, '');
    afterStore = afterStore.replace(/\/\*[\s\S]*?\*\//g, '');   /* the store line's trailing comment */
    check(afterStore.trim() === '',
          'source (DX-A): nothing after the RFOM0 store inside the loop except the DX-B block');
    check(srcIcan.indexOf('DIAG_REC_DRN, 0, 0, q') > whileEnd, 'source: [DRN] pushed AFTER the drain loop');
    const rxPush = srcIcan.indexOf('diag_push(DIAG_REC_RX');
    check(rxPush > 0 && rxPush < storeIdx, 'source: [RX] pushed BEFORE the RFOM0 store');
    check(/#if defined\(DIAG_TRACE\) && defined\(CAN_DIAG_RFOM_WAIT\)/.test(srcIcan),
          'source: DX-B blocks guarded by DIAG_TRACE && CAN_DIAG_RFOM_WAIT');
    check(/#if defined\(CAN_DIAG_RFOM_WAIT\)/.test(srcIcan), 'source: DX-B guarded by CAN_DIAG_RFOM_WAIT');

    /* console commands: three single letters, once each, behind #ifdef DIAG_TRACE, k 1/2/3 */
    check((srcProto.match(/b == 'W'/g) || []).length === 1 &&
          (srcProto.match(/b == 'X'/g) || []).length === 1 &&
          (srcProto.match(/b == 'Y'/g) || []).length === 1,
          'source: W / X / Y each used exactly once in proto.c');
    check(/b == 'W'\)\s*\{\s*\(void\)ICAN_DiagHoldOff\(1\);/.test(srcProto) &&
          /b == 'X'\)\s*\{\s*\(void\)ICAN_DiagHoldOff\(2\);/.test(srcProto) &&
          /b == 'Y'\)\s*\{\s*\(void\)ICAN_DiagHoldOff\(3\);/.test(srcProto),
          'source: W -> k=1, X -> k=2, Y -> k=3');
    const pW = srcProto.indexOf("b == 'W'");
    check(srcProto.lastIndexOf('#ifdef DIAG_TRACE', pW) > srcProto.lastIndexOf('#endif', pW),
          'source: the W/X/Y commands are inside #ifdef DIAG_TRACE');
    check(/uint8_t ICAN_DiagHoldOff\(uint8_t k\);/.test(srcIcanH),
          'source: ICAN_DiagHoldOff declared in ican.h');
    check(/\[DRN\]/.test(srcIcan) && /\[ARM\]/.test(srcIcan) && /\[REL\]/.test(srcIcan),
          'source: [DRN] / [ARM] / [REL] print branches present');
}

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
if (failures) { console.log('RESULT: ' + failures + ' FAILED'); process.exit(1); }
console.log('RESULT: all pass');
process.exit(0);




