//
//  bxcan_fifo0_model.js -- executable host model of the STM32F103 bxCAN FIFO0 receive path.
//
//  WHY: the node's 2-answer / 0-answer alternation for ONE physical frame cannot be exercised on a host
//  (QEMU has no bxCAN; see firmware_4/tests/proto_ping_test.c). This model isolates what CAN be isolated:
//
//    * the "read the output mailbox, push it, release the FIFO, look at FMP0 again" loop that
//      ican.c:457-526 fifo_drain() runs,
//    * the ISR / main-loop hand-over of that loop (ican.c:564-569 USB_LP_CAN1_RX0_IRQHandler,
//      ican.c:604-629 ICAN_Service, the PRIMASK save/restore of ican.c:584-596),
//    * the software ring it feeds (ican_ring.c:32-78, same logic as tests/model/ring_model.js).
//
//  The bxCAN register block itself is a PARAMETER, not a claim: the reference manual does not say in
//  which clock RF0R.RFOM0 ("cleared by hardware when the output mailbox has been released") completes,
//  so `releaseDelay` = number of RF0R reads during which the CPU still sees the OLD FMP0 and the OLD
//  output mailbox after a RFOM0 write. releaseDelay = 0 is the clean model.
//
//  WHAT THE TESTS ANSWER:
//    T1  one properly serialised drainer: 1 push per frame (the proto_ping_test.c result, restated)
//    T2  ISR + polling drainer WITH the PRIMASK section (the shipped code): 1 push at every
//        pre-emption point
//    T3  the same WITHOUT the mask: 2 pushes (the hazard the note at ican.c:528-557 prevents)
//    T4  releaseDelay >= 1: EVERY frame duplicates (2,2,2,...) - a duplicate generator, but it does NOT
//        produce 0 and it does NOT alternate
//    T5  the ring cannot invent a 0 or a 2 from a correct 1:1 push stream (producer pre-empting the
//        consumer at every boundary, 2 000 frames)
//    T6  the only documented way the code DROPS a frame (ring full + control frame, ican_ring.c:56-60)
//        needs 31 queued control frames first - impossible at one frame per 3 s
//    T7  the bench sequence (2,0,2,0,...) is not produced by any parameterisation of the documented
//        FIFO behaviour -> something toggles; recorded as an open question, not as a conclusion
//    V4.1 (same file, sections R1 and S1..S6): the FIFO0 snapshot-drain correction. `fifoDrainLegacy` is
//        the loop as it was before V4.1 (re-tests FMP0 after every release); `fifoDrain` is the drain the
//        firmware ships from V4.1 (ONE FMP0 snapshot at entry, that snapshot is the loop bound). R1 is the
//        defect reproduction; S1..S5 are the required invariant (copy/release exactly once, snapshot bound,
//        late frames stay pending, order/data preserved, ring policy unchanged, ISR/polling hand-over);
//        S6 prints the model's behaviour when the undocumented RFOM0 release latency is not zero.
//
//  HOW TO RUN:  node firmware_4/tests/model/bxcan_fifo0_model.js      (exit 0 = all checks pass)
//
'use strict';

const QLEN = 32, CAP = QLEN - 1, ID_UP = 0x2A0, OP_PING = 0x01;
const RF_FMP0 = 0x03, RF_FULL0 = 0x08, RF_FOVR0 = 0x10, RF_RFOM0 = 0x20;

let checks = 0, failures = 0;
function check(cond, what) {
    checks++;
    if (!cond) { failures++; console.log('  FAIL: ' + what); }
}

/* ---------------- ican_ring.c:32-78 (same transcription as ring_model.js) ---------------- */
function ringInit() { return { f: new Array(QLEN), head: 0, tail: 0, lostData: 0, lostControl: 0, overwrote: 0 }; }
function isData(f) { return f.id === ID_UP && f.dlc >= 1 && f.data[0] === 0x03; }
function isControl(f) { return f.id === ID_UP && f.dlc >= 1 && f.data[0] !== 0x03; }
function ringCount(r) { return (r.head + QLEN - r.tail) % QLEN; }
function ringPush(r, f) {
    const next = (r.head + 1) % QLEN;
    if (next !== r.tail) { r.f[r.head] = f; r.head = next; return 'OK'; }
    const newest = (r.head + QLEN - 1) % QLEN;
    if (isData(f)) { r.lostData++; return 'DROPPED'; }
    if (isControl(f) && !isData(r.f[newest])) { r.lostControl++; return 'DROPPED'; }
    r.f[newest] = f; r.overwrote++; return 'OVERWROTE';
}
function ringPop(r) {
    if (r.tail === r.head) return null;
    const f = r.f[r.tail]; r.tail = (r.tail + 1) % QLEN; return f;
}
function ping(tag) { const d = new Array(8).fill(0); d[0] = OP_PING; d[1] = tag | 0; return { id: ID_UP, dlc: 8, data: d }; }
function zeroMsg() { return { id: 0, dlc: 0, data: [0, 0, 0, 0, 0, 0, 0, 0] }; }

/* ---------------- the bxCAN FIFO0 register block, as far as the sheets define it ---------------- */
// The FIFO holds 3 messages; the CPU reads sFIFOMailBox[0] ("output mailbox") and writes RF0R.
// RF0R: FMP0[1:0] pending count (read-only); FULL0/FOVR0 status; RFOM0 = release request, set by
// software and CLEARED BY HARDWARE when the release has been performed (RM0008 / RM0090 wording).
function makeFifo(opts) {
    const o = Object.assign({ releaseDelay: 0, keepOut: true, observe: null }, opts || {});
    const q = [];                 // the real FIFO content
    let out = null;               // what the mailbox registers currently return
    let pending = 0;              // RF0R reads still seeing the pre-release view
    let staleFmp = 0;
    let staleOut = null;
    /* V4.1 counters: what the software actually did to the hardware, step by step. */
    const stat = { copies: 0, releasesRequested: 0, releasesApplied: 0, releasesIgnored: 0, fmpReads: 0 };

    function ev(kind, arg) { if (o.observe) o.observe(kind, arg, stat); }
    function applyRelease() {
        if (q.length) q.shift();
        if (q.length) out = q[0];
        else if (!o.keepOut) out = zeroMsg();
        pending = 0;
        stat.releasesApplied++;
        ev('applied', stat.releasesApplied);
    }

    return {
        stat,
        pendingCount() { return q.length; },
        /* V4.1 model fix: when the FIFO was EMPTY the output mailbox shows the new message (it used to
           keep the last drained one for ever, so a frame arriving after an empty FIFO read back as the
           previous frame). Only the content shown changes; no pending-count behaviour is touched. */
        arrive(msg) {
            const wasEmpty = (q.length === 0 && pending === 0);
            q.push(msg);
            if (out === null || wasEmpty) out = msg;
            ev('arrive', msg);
        },
        readMailbox() { const m = pending > 0 ? staleOut : out; stat.copies++; ev('copy', m); return m; },
        readRf0r() {                                      // one CPU read of the whole register
            stat.fmpReads++;
            if (pending > 0) {
                const r = (staleFmp & RF_FMP0) | (staleFmp >= 3 ? RF_FULL0 : 0) | RF_RFOM0;
                pending--;
                if (pending === 0) applyRelease();
                return r;
            }
            return (q.length & RF_FMP0) | (q.length >= 3 ? RF_FULL0 : 0);
        },
        writeRf0r(v) {                                    // one CPU write of the whole register
            if (!(v & RF_RFOM0)) return;
            stat.releasesRequested++;
            if (pending > 0) { stat.releasesIgnored++; return; }    // a release is in flight: ignored (model)
            if (q.length === 0) { stat.releasesIgnored++; return; } // release on an empty FIFO: no effect (model)
            if (o.releaseDelay === 0) { applyRelease(); return; }
            staleFmp = q.length; staleOut = out; pending = o.releaseDelay;
        }
    };
}

/* ican.c fifo_drain() BEFORE V4.1, statement by statement: the loop re-tests FMP0 after every RFOM0
   release. Kept as the reference of the OLD algorithm (T1..T4, T7 and the before/after section). */
function fifoDrainLegacy(can, ring, st) {
    if (can.readRf0r() & RF_FOVR0) { st.overruns++; can.writeRf0r(can.readRf0r() | RF_FOVR0); }
    while (can.readRf0r() & RF_FMP0) {
        const m = can.readMailbox();
        ringPush(ring, m); st.pushes++;
        /* CAN1->RF0R |= CAN_RF0R_RFOM0;  ->  ldr RF0R; orr #0x20; str RF0R  (read-modify-write) */
        can.writeRf0r(can.readRf0r() | RF_RFOM0);
    }
}

/* ican.c fifo_drain() as SHIPPED (V4.1): ONE FMP0 snapshot at entry; the loop bound is that snapshot,
   never a re-read of FMP0. Same order of work as before: copy the mailbox, push, then release it once.
       fmpLeft = CAN1->RF0R & CAN_RF0R_FMP0;      <- the ONE snapshot
       while (fmpLeft) { fmpLeft--; read RIR/RDTR/RDLR/RDHR; push; RF0R |= RFOM0; }   */
function fifoDrain(can, ring, st) {
    if (can.readRf0r() & RF_FOVR0) { st.overruns++; can.writeRf0r(can.readRf0r() | RF_FOVR0); }
    let left = can.readRf0r() & RF_FMP0;              // ONE snapshot; FMP0 is never read again below
    while (left) {
        left--;
        const m = can.readMailbox();
        ringPush(ring, m); st.pushes++;
        /* CAN1->RF0R |= CAN_RF0R_RFOM0;  ->  ldr RF0R; orr #0x20; str RF0R  (read-modify-write) */
        can.writeRf0r(can.readRf0r() | RF_RFOM0);
    }
}

/* ican.c:604-629 ICAN_Service() and 564-569 the ISR, as cooperating "steps" */
function serviceSteps(can, ring, st) {           // returns the list of steps for one pass
    return [
        () => { st.svcFmp = can.readRf0r() & RF_FMP0; },                 // line 618 (unlocked peek)
        () => { st.primask = 1; },                                       // ican_irq_save(): cpsid i
        () => { if (can.readRf0r() & RF_FMP0) st.pollDrained++; },       // line 623 re-check
        () => { fifoDrain(can, ring, st); },                             // line 626
        () => { st.primask = 0; }                                        // ican_irq_restore()
    ];
}
function isrSteps(can, ring, st) {
    return [
        () => { st.irqCount++; },                                        // line 566
        () => { fifoDrain(can, ring, st); }                              // line 568
    ];
}

/* Run one ICAN_Service() pass, taking the ISR at the first allowed boundary >= isrAtStep.
   The mask is honoured when useMask is true: a pending ISR waits until PRIMASK is 0 again. */
function runPreempt(opts, useMask, isrAtStep) {
    const can = makeFifo(opts); const ring = ringInit();
    const st = { pushes: 0, overruns: 0, irqCount: 0, pollDrained: 0, primask: 0, svcFmp: 0 };
    const steps = serviceSteps(can, ring, st);
    const isr = isrSteps(can, ring, st);
    can.arrive(ping(1));
    let pendingIsr = true;
    for (let i = 0; i <= steps.length; i++) {
        if (pendingIsr && i >= isrAtStep && (!useMask || st.primask === 0)) {
            pendingIsr = false;
            for (const s of isr) s();
        }
        if (i < steps.length) steps[i]();
    }
    return st;
}

console.log('bxCAN FIFO0 receive path (ican.c:457-629, ican_ring.c:32-78):');

/* T1 clean drainer */
console.log('T1 clean FIFO, one drainer:');
{
    const can = makeFifo({ releaseDelay: 0 });
    const ring = ringInit();
    let total = 0;
    for (let i = 0; i < 20; i++) {
        can.arrive(ping(i));
        const st = { pushes: 0, overruns: 0 };
        fifoDrainLegacy(can, ring, st);          /* T1..T4/T7 characterise the OLD (pre-V4.1) loop */
        total += st.pushes;
        while (ringPop(ring)) ;
    }
    check(total === 20, 'T1: 20 frames one at a time -> 20 pushes (1:1)');
}

/* T2 the shipped hand-over: ISR + polling drainer with the PRIMASK section */
console.log('T2 ISR + polling drainer WITH the PRIMASK section (shipped code):');
{
    let allOne = true;
    for (let at = 0; at <= 5; at++) {
        const st = runPreempt({ releaseDelay: 0 }, true, at);
        if (st.pushes !== 1) allOne = false;
    }
    const stNoIsr = runPreempt({ releaseDelay: 0 }, true, 99);
    check(allOne, 'T2: ISR pre-empting at any allowed boundary -> exactly 1 push');
    check(stNoIsr.pushes === 1 && stNoIsr.pollDrained === 1, 'T2: no ISR at all -> the polling drain carries the frame (1 push)');
}

/* T3 the hazard the mask prevents */
console.log('T3 two overlapping drains, mask disabled:');
{
    const can = makeFifo({ releaseDelay: 0 });
    const ring = ringInit();
    const st = { pushes: 0, overruns: 0 };
    can.arrive(ping(1));
    if (can.readRf0r() & RF_FMP0) {                    // service: while-test
        const m1 = can.readMailbox();                  // service: copy the message
        fifoDrainLegacy(can, ring, st);                // ISR pre-empts here and drains the same message
        ringPush(ring, m1); st.pushes++;               // service resumes with the copy it already took
        can.writeRf0r(can.readRf0r() | RF_RFOM0);      // release on an empty FIFO (no effect)
    }
    check(st.pushes === 2, 'T3: one message pushed twice when two drains overlap (why ican.c:528-557 masks)');
}

/* T4 release-delay parameter sweep */
console.log('T4 releaseDelay sweep (FMP0/mailbox still stale after a RFOM0 write):');
{
    for (const d of [1, 2, 3]) {
        const can = makeFifo({ releaseDelay: d });
        const ring = ringInit();
        const per = [];
        for (let i = 0; i < 6; i++) {
            can.arrive(ping(i));
            const st = { pushes: 0, overruns: 0 };
            fifoDrainLegacy(can, ring, st);      /* the OLD loop: this is the behaviour it had */
            per.push(st.pushes);
            while (ringPop(ring)) ;
        }
        check(per.every(n => n === per[0]) && per[0] >= 2,
              'T4 delay ' + d + ': constant duplicate, never 0 and never alternating -> "' + per.join(',') + '"');
        console.log('  T4 delay ' + d + ': ring pushes per frame = ' + per.join(','));
    }
}

/* T5 the ring under arbitrary producer/consumer interleaving */
console.log('T5 ring under arbitrary producer/consumer interleaving (2000 frames):');
{
    let seed = 12345;
    const rnd = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
    const r = ringInit();
    const sent = [], got = [];
    while (got.length < 2000) {
        const room = ringCount(r) < CAP - 4;
        if (sent.length < 2000 && room && (rnd() < 0.5 || got.length === sent.length)) {
            const f = ping(0);
            ringPush(r, f); sent.push(f);
        } else {
            const f = ringPop(r);
            if (f) got.push(f);
        }
    }
    let same = sent.length === got.length;
    for (let i = 0; same && i < sent.length; i++) if (sent[i] !== got[i]) same = false;
    check(same, 'T5: 2000 frames, random interleaving -> same count and same order, no duplicate, no loss');
}

/* T6 the only documented drop */
console.log('T6 the documented drop path needs a full ring:');
{
    const r0 = ringInit();
    check(ringPush(r0, ping(1)) === 'OK', 'T6: an empty ring always accepts the arriving frame');
    const r = ringInit();
    for (let i = 0; i < CAP; i++) ringPush(r, ping(i));
    check(ringCount(r) === CAP, 'T6: the ring is full only after 31 queued control frames');
    check(ringPush(r, ping(99)) === 'DROPPED', 'T6: the 32nd control frame is dropped (ican_ring.c:56-60)');
    check(r.lostControl === 1, 'T6: the drop is counted in lostControl');
}

/* T7 the observed sequence and what the model can / cannot produce */
console.log('T7 the observed bench sequence (cycle_test2, F0..F7 across the dongle reset):');
{
    const observed = [0, 2, 0, 2, 0, 2, 0, 2];
    let alternating = true;
    for (let i = 2; i < observed.length; i++) if (observed[i] !== observed[i - 2]) alternating = false;
    check(alternating, 'T7: the bench sequence alternates 0/2 with period 2');
    let reproduced = false;
    for (const d of [0, 1, 2, 3]) {
        const can = makeFifo({ releaseDelay: d });
        const ring = ringInit();
        const per = [];
        for (let i = 0; i < 8; i++) {
            can.arrive(ping(i));
            const st = { pushes: 0, overruns: 0 };
            fifoDrainLegacy(can, ring, st);      /* the OLD loop: this is the behaviour it had */
            per.push(st.pushes);
            while (ringPop(ring)) ;
        }
        if (per.join() === observed.join()) reproduced = true;
    }
    check(!reproduced, 'T7: no releaseDelay parameterisation reproduces the 0/2 alternation');
    console.log('  T7: the documented FIFO behaviour can duplicate (2,2,2,...) but it cannot toggle - open question');
}

/* ====================================================================================================
 * V4.1 - FIFO0 snapshot-drain regression tests
 *
 * fifoDrain() above is the drain the firmware SHIPS. Until the ican.c change lands it is still the
 * legacy loop; the checks below are written against the REQUIRED invariant, so they FAIL on the old
 * loop and PASS on the snapshot loop:
 *
 *   INV-1  a mailbox is copied at most once per drain operation (no stale re-read of the output mailbox)
 *   INV-2  every mailbox copied is released exactly once (no release without a copy, no double release)
 *   INV-3  no more frames are taken than FMP0 showed at entry (frames arriving later stay pending)
 *   INV-4  the frames taken keep FIFO order, with id, DLC and all 8 data bytes preserved
 *   INV-5  a frame arriving during the drain leaves FIFO0 non-empty for the next interrupt / poll
 * ================================================================================================== */
console.log('R1 reproduction: ONE pending mailbox, release not yet visible (releaseDelay = 1):');
{
    const can = makeFifo({ releaseDelay: 1 });
    const ring = ringInit();
    can.arrive(ping(7));
    const st = { pushes: 0, overruns: 0 };
    fifoDrain(can, ring, st);
    check(can.stat.copies === 1, 'R1 INV-1: one pending mailbox copied once (was ' + can.stat.copies + ')');
    check(st.pushes === 1, 'R1 INV-1: one pending mailbox pushed once (was ' + st.pushes + ')');
    check(can.stat.releasesRequested === 1, 'R1 INV-2: one release for one copy (was ' +
          can.stat.releasesRequested + ' requests, ' + can.stat.releasesIgnored + ' ignored)');
    console.log('  R1: boxes copied=' + can.stat.copies + ' pushed=' + st.pushes +
                ' releases requested=' + can.stat.releasesRequested + ' applied=' + can.stat.releasesApplied +
                ' ignored=' + can.stat.releasesIgnored + ' (one pending frame)');
}

console.log('S1 initial FIFO0 counts 0..3 (the snapshot is the loop bound):');
{
    for (let n = 0; n <= 3; n++) {
        const can = makeFifo({ releaseDelay: 0 });
        const ring = ringInit();
        const sent = [];
        for (let i = 0; i < n; i++) { const f = ping(1 + i); sent.push(f); can.arrive(f); }
        const st = { pushes: 0, overruns: 0 };
        fifoDrain(can, ring, st);
        check(st.pushes === n, 'S1 n=' + n + ': pushes == ' + n + ' (was ' + st.pushes + ')');
        check(can.stat.copies === n, 'S1 n=' + n + ': copies == ' + n + ' (was ' + can.stat.copies + ')');
        check(can.stat.releasesRequested === n && can.stat.releasesApplied === n,
              'S1 n=' + n + ': one release per copy (req ' + can.stat.releasesRequested + ', applied ' + can.stat.releasesApplied + ')');
        check(can.pendingCount() === 0, 'S1 n=' + n + ': FIFO0 empty after the drain');
        let ok = true;
        for (let i = 0; i < n; i++) { const g = ringPop(ring); if (g !== sent[i]) ok = false; }
        check(ok, 'S1 n=' + n + ': ring holds exactly the ' + n + ' frames, in order');
        check(ringPop(ring) === null, 'S1 n=' + n + ': no extra ring entry');
    }
}

console.log('S2 a frame arriving during the drain is not taken by that drain:');
{
    for (let n = 1; n <= 3; n++) {
        for (const where of ['none', 'afterFirstRelease', 'duringLastCopy', 'afterDrain']) {
            let can = null, late = null, injected = false;
            can = makeFifo({
                releaseDelay: 0,
                observe: function (kind) {
                    if (where === 'afterFirstRelease' && kind === 'applied' &&
                        can.stat.releasesApplied === 1 && !injected) {
                        injected = true; can.arrive(late);
                    }
                    if (where === 'duringLastCopy' && kind === 'copy' &&
                        can.stat.copies === n && !injected) {
                        injected = true; can.arrive(late);
                    }
                }
            });
            const ring = ringInit();
            const sent = [];
            for (let i = 0; i < n; i++) { const f = ping(10 + i); sent.push(f); can.arrive(f); }
            late = ping(90);
            const st = { pushes: 0, overruns: 0 };
            fifoDrain(can, ring, st);
            if (where === 'afterDrain') { injected = true; can.arrive(late); }
            const latePending = can.pendingCount();
            const wantPending = (where === 'none') ? 0 : 1;
            check(st.pushes === n, 'S2 n=' + n + ' ' + where + ': this drain takes the ' + n +
                  ' snapshotted frame(s) only (was ' + st.pushes + ')');
            check(can.stat.copies === n, 'S2 n=' + n + ' ' + where + ': copies == ' + n +
                  ' (was ' + can.stat.copies + ')');
            check(latePending === wantPending, 'S2 n=' + n + ' ' + where + ': late frame pending after the drain == ' +
                  wantPending + ' (model ' + latePending + ')');
            if (where !== 'none') {
                const st2 = { pushes: 0, overruns: 0 };
                fifoDrain(can, ring, st2);                // the next interrupt / poll
                check(st2.pushes === 1, 'S2 n=' + n + ' ' + where + ': the next drain takes the late frame once (was ' + st2.pushes + ')');
            }
            let ok = true;
            for (let i = 0; i < n; i++) { const g = ringPop(ring); if (g !== sent[i]) ok = false; }
            check(ok, 'S2 n=' + n + ' ' + where + ': the snapshotted frames are in the ring, in order');
            if (where !== 'none') {
                const g = ringPop(ring);
                check(g === late, 'S2 n=' + n + ' ' + where + ': the late frame follows them, exactly once');
            }
            check(ringPop(ring) === null, 'S2 n=' + n + ' ' + where + ': nothing else in the ring');
        }
    }
}

function mkF(id, bytes) {
    const d = new Array(8).fill(0);
    for (let i = 0; i < bytes.length; i++) d[i] = bytes[i];
    return { id: id, dlc: bytes.length, data: d };
}

console.log('S3 id / DLC / all data bytes preserved, FIFO order, one ring entry per copy:');
{
    const can = makeFifo({ releaseDelay: 0 });
    const ring = ringInit();
    const f0 = { id: 0x2A0, dlc: 8, data: [0x01, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77] };
    const f1 = { id: 0x123, dlc: 3, data: [0xAA, 0xBB, 0xCC, 0, 0, 0, 0, 0] };
    const f2 = { id: 0x7E0, dlc: 8, data: [0x49, 0x81, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06] };
    can.arrive(f0); can.arrive(f1); can.arrive(f2);
    const st = { pushes: 0, overruns: 0 };
    fifoDrain(can, ring, st);
    check(st.pushes === 3 && can.stat.copies === 3, 'S3: 3 pending -> 3 copies, 3 ring pushes');
    check(can.stat.releasesRequested === 3 && can.stat.releasesApplied === 3, 'S3: 3 releases, one per copy');
    const g = [ringPop(ring), ringPop(ring), ringPop(ring)];
    const same = (x, y) => x && y && x.id === y.id && x.dlc === y.dlc &&
                          x.data.slice(0, x.dlc).every((b, i) => b === y.data[i]);
    check(same(g[0], f0), 'S3: frame 0 (id 0x2A0, dlc 8, 8 data bytes) preserved');
    check(same(g[1], f1), 'S3: frame 1 (id 0x123, dlc 3) preserved');
    check(same(g[2], f2), 'S3: frame 2 (id 0x7E0, dlc 8) preserved');
    check(ringPop(ring) === null, 'S3: exactly three ring entries (no duplicate caused by the loop)');
}

console.log('S4 ring policy during the drain (unchanged; a dropped frame is still released):');
{
    const mkData = i => mkF(ID_UP, [0x03, i & 0xFF]);
    /* nearly full: CAP-1 queued, two DATA arrive -> first OK, second DROPPED (lostData) */
    let can = makeFifo({ releaseDelay: 0 });
    let ring = ringInit();
    for (let i = 0; i < CAP - 1; i++) ringPush(ring, mkData(i));
    can.arrive(mkData(200)); can.arrive(mkData(201));
    let st = { pushes: 0, overruns: 0 };
    fifoDrain(can, ring, st);
    check(ringCount(ring) === CAP, 'S4 nearly-full: ring fills to CAP');
    check(ring.lostData === 1, 'S4 nearly-full: the second DATA was DROPPED (lostData=' + ring.lostData + ')');
    check(can.stat.copies === 2 && can.stat.releasesRequested === 2 && can.pendingCount() === 0,
          'S4 nearly-full: both mailboxes copied and RELEASED even when the ring dropped one');
    /* full of DATA + an arriving control frame -> replaces the newest (overwrote) */
    can = makeFifo({ releaseDelay: 0 });
    ring = ringInit();
    for (let i = 0; i < CAP; i++) ringPush(ring, mkData(i));
    can.arrive(ping(55));
    st = { pushes: 0, overruns: 0 };
    fifoDrain(can, ring, st);
    check(ring.overwrote === 1 && ring.lostControl === 0, 'S4 full+control: control frame overwrites the newest DATA');
    check(can.stat.releasesRequested === 1 && can.pendingCount() === 0, 'S4 full+control: the mailbox was released once');
    /* full of DATA + an arriving DATA frame -> DROPPED */
    can = makeFifo({ releaseDelay: 0 });
    ring = ringInit();
    for (let i = 0; i < CAP; i++) ringPush(ring, mkData(i));
    can.arrive(mkData(77));
    st = { pushes: 0, overruns: 0 };
    fifoDrain(can, ring, st);
    check(ring.lostData === 1 && ring.overwrote === 0, 'S4 full+DATA: arriving DATA is DROPPED (V2.53 policy kept)');
    check(can.stat.releasesRequested === 1 && can.pendingCount() === 0, 'S4 full+DATA: the mailbox was released once');
    /* full of CONTROL -> an arriving control frame is DROPPED, never overwrites a control frame */
    can = makeFifo({ releaseDelay: 0 });
    ring = ringInit();
    for (let i = 0; i < CAP; i++) ringPush(ring, ping(i));
    can.arrive(mkF(ID_UP, [0x0C, 0x11]));
    st = { pushes: 0, overruns: 0 };
    fifoDrain(can, ring, st);
    check(ring.lostControl === 1 && ring.overwrote === 0, 'S4 control-full: arriving control is DROPPED, counted lostControl');
    check(can.stat.releasesRequested === 1 && can.pendingCount() === 0, 'S4 control-full: the mailbox was released once');
}

console.log('S5 ISR / polling ownership with the shipped drain (model, not hardware):');
{
    for (let at = 0; at <= 5; at++) {
        const st = runPreempt({ releaseDelay: 0 }, true, at);
        check(st.pushes === 1, 'S5: ISR at boundary ' + at + ' -> 1 push (was ' + st.pushes + ')');
    }
    let st = runPreempt({ releaseDelay: 0 }, true, 0);
    check(st.irqCount === 1 && st.pushes === 1 && st.pollDrained === 0,
          'S5: ISR before the critical section -> polling finds an empty FIFO (pushes=' + st.pushes +
          ', pollDrained=' + st.pollDrained + ')');
    st = runPreempt({ releaseDelay: 0 }, true, 2);
    check(st.irqCount === 1 && st.pushes === 1 && st.pollDrained === 1,
          'S5: ISR pending while PRIMASK=1 runs after the restore -> 1 push (pushes=' + st.pushes +
          ', pollDrained=' + st.pollDrained + ')');
    st = runPreempt({ releaseDelay: 0 }, true, 5);
    check(st.irqCount === 1 && st.pushes === 1 && st.pollDrained === 1, 'S5: ISR after the restore -> 1 push');
}

console.log('S5b a frame arriving inside the polling caller\'s PRIMASK-protected drain:');
{
    let can = null, late = null, injected = false;
    can = makeFifo({
        releaseDelay: 0,
        observe: function (kind) {
            if (kind === 'copy' && can.stat.copies === 1 && !injected) { injected = true; can.arrive(late); }
        }
    });
    const ring = ringInit();
    const st = { pushes: 0, overruns: 0, irqCount: 0, pollDrained: 0, primask: 0, svcFmp: 0 };
    can.arrive(ping(1)); late = ping(2);
    st.svcFmp = can.readRf0r() & RF_FMP0;               // ican.c unlocked peek (line 693)
    check(st.svcFmp === 1, 'S5b: the unlocked peek sees 1 pending');
    st.primask = 1;                                     // ican_irq_save()   (line 708)
    if (can.readRf0r() & RF_FMP0) st.pollDrained++;     // ican.c masked re-check (line 710)
    fifoDrain(can, ring, st);                           // the protected drain: snapshot = 1  (line 713)
    st.primask = 0;                                     // ican_irq_restore(): the pending RX0 IRQ fires now (line 715)
    check(st.pushes === 1, 'S5b: the protected drain takes the snapshotted frame only (was ' + st.pushes + ')');
    check(can.pendingCount() === 1, 'S5b: the late frame is still pending after the protected drain');
    check(can.stat.copies === 1 && can.stat.releasesRequested === 1, 'S5b: one copy, one release in the protected drain');
    fifoDrain(can, ring, st);                           // the deferred ISR
    check(st.pushes === 2, 'S5b: the deferred ISR takes the late frame once (total ' + st.pushes + ')');
    check(can.stat.copies === 2 && can.stat.releasesRequested === 2 && can.pendingCount() === 0,
          'S5b: two copies, two releases, FIFO0 empty (copies=' + can.stat.copies + ', req=' +
          can.stat.releasesRequested + ', pending=' + can.pendingCount() + ')');
    const g1 = ringPop(ring), g2 = ringPop(ring);
    check(g1 === ping(1) || (g1 && g1.data[1] === 1), 'S5b: frame 1 is in the ring first');
    check(g2 && g2.data[1] === 2, 'S5b: the late frame follows it');
    check(ringPop(ring) === null, 'S5b: no duplicate ring entry');
}

console.log('S6 hardware assumption - RFOM0 release latency is undocumented (model releaseDelay 1..3):');
{
    for (const d of [0, 1, 2, 3]) {
        const can = makeFifo({ releaseDelay: d });
        const ring = ringInit();
        can.arrive(ping(3));
        const st = { pushes: 0, overruns: 0 };
        fifoDrain(can, ring, st);
        check(can.stat.copies === 1 && st.pushes === 1 && can.stat.releasesRequested === 1,
              'S6 n=1 releaseDelay=' + d + ': the snapshot loop copies / pushes / releases exactly once');
    }
    for (const d of [1, 2]) {
    for (const n of [2, 3]) {
        const canL = makeFifo({ releaseDelay: d }), ringL = ringInit(), stL = { pushes: 0, overruns: 0 };
        for (let i = 0; i < n; i++) canL.arrive(ping(i));
        fifoDrainLegacy(canL, ringL, stL);
        const canS = makeFifo({ releaseDelay: d }), ringS = ringInit(), stS = { pushes: 0, overruns: 0 };
        for (let i = 0; i < n; i++) canS.arrive(ping(i));
        fifoDrain(canS, ringS, stS);
        console.log('  S6 n=' + n + ' delay=' + d + ': legacy pushes=' + stL.pushes + ' copies=' + canL.stat.copies +
                    ' applied=' + canL.stat.releasesApplied + ' | snapshot pushes=' + stS.pushes +
                    ' copies=' + canS.stat.copies + ' applied=' + canS.stat.releasesApplied +
                    ' queued=' + canS.pendingCount() + '   [model only - release latency on the silicon is unmeasured]');
    }
    }
}

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
process.exit(failures ? 1 : 0);

