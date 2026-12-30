//
//  expiry_model.js -- executable mirror of tests/session_expiry_test.c  (V3.6 R5)
//
//  WHY: proto.c cannot be compiled off-target (app.h + vendor CMSIS), and this machine has no x86 C
//  compiler, so the C test is built for the Cortex-M3 but cannot be RUN here (the local QEMU install
//  cannot start: qemu-system-arm.exe fails with STATUS_DLL_NOT_FOUND - libcrypto-3-x64.dll and
//  libssl-3-x64.dll are absent from C:\Program Files\qemu). This file transcribes the same model so the
//  decision table is EXECUTED on this machine, and the two files must stay in step.
//
//      node firmware_4/tests/model/expiry_model.js
//
//  It mirrors, statement for statement:
//      proto.c:201-205   session_alive()   pure predicate (V3.6);  buggy=true re-creates the V3.5
//                                          side effect `s_ses.state = SES_NONE`
//      proto.c:207-210   session_touch()
//      proto.c:216-222   session_drop()
//      proto.c:255-281   session_tick()    OPEN only, and it releases ownership ONLY when the
//                                          transfer is CAN-owned
//      proto.c:1957-2006 PROTO_PollCan()   tick -> drain -> service
//      proto.c:2122-2167 PROTO_ServiceSession()
//      proto.c:439-472 / 474-650 / 652-745 OP_BEGIN / OP_DATA / OP_END guards
//      proto.c:2085-2088 PROTO_IsBusy()
//
'use strict';

const SESSION_MS = 5000;
const NONE = 0, PENDING = 1, OPEN = 2;
const NAK_TRANSFER = 7, NAK_NO_SESSION = 10, NAK_BAD_SESSION = 11;
const CAN = 1, SERIAL = 0;

let checks = 0, failures = 0;
function check(cond, what) {
    checks++;
    if (!cond) { failures++; console.log('  FAIL: ' + what); }
}

/* (int16_t)(now - deadline) > 0 : unsigned wrap, then a signed compare */
function past(m) {
    const d = (m.now - m.deadline) & 0xFFFF;
    return (((d ^ 0x8000) - 0x8000) > 0);
}

function reset(buggy) {
    return {
        state: NONE, netAllow: 1, id: 0, op: 0, uidHave: 0, uidOk: 1,
        gen: 0, deadline: 0, lastGen: 0,
        xferOn: 0, xferCan: 0, pendOn: 0, dataCount: 0, gapGate: 0, storeOpen: 0,
        pendingN: 0, doneN: 0, expN: 0, genFailN: 0,
        storeAborts: 0, tickAborts: 0, releases: 0, accepts: 0, persists: 0,
        buggy: buggy, now: 1000
    };
}

function alive(m) {
    if (m.state !== OPEN) return false;
    if (past(m)) {
        if (m.buggy) m.state = NONE;            /* the V3.5 side effect, reproduced on purpose */
        return false;
    }
    return true;
}
const touch = (m) => { m.deadline = (m.now + SESSION_MS) & 0xFFFF; };
const drop  = (m) => { m.state = NONE; m.netAllow = 0; m.id = 0; m.uidHave = 0; };
const busy  = (m) => (m.storeOpen || m.pendOn) ? 1 : 0;

function tick(m) {
    if (m.state !== OPEN) return;
    if (!past(m)) return;
    if (m.xferOn && m.xferCan) {                /* ONLY the transfer this session's carrier owns */
        m.storeAborts++; m.tickAborts++; m.releases++;
        m.storeOpen = 0; m.pendOn = 0; m.xferOn = 0; m.xferCan = 0; m.dataCount = 0;
    }
    m.expN++;
    drop(m);
}

function service(m, persistOk) {
    if (m.state !== PENDING) return 0;
    if (past(m)) { drop(m); m.expN++; return -1; }
    if (!m.netAllow) { drop(m); return -2; }
    if (!persistOk) { drop(m); m.genFailN++; return -3; }
    m.persists++; m.lastGen = m.gen; m.state = OPEN; m.doneN++; m.accepts++;
    touch(m);
    return 1;
}

function target(m, sid, gen) {
    m.id = sid; m.gen = gen; m.uidHave = 0; m.state = NONE; m.netAllow = 1; touch(m);
}

function half(m, bit) {
    if (m.state !== NONE) return 0;
    if (past(m)) return 0;
    m.uidHave |= bit;
    if (m.uidHave !== 3) { touch(m); return 0; }
    if (!m.uidOk) { drop(m); return 0; }
    m.state = PENDING; m.pendingN++; touch(m);
    return 1;
}

function begin(m, can) {
    if (!alive(m)) return NAK_NO_SESSION;
    if (m.xferOn && can !== m.xferCan) return NAK_TRANSFER;
    touch(m);
    m.xferCan = can; m.xferOn = 1; m.pendOn = 1; m.dataCount = 0; m.gapGate = 0;
    m.storeAborts++; m.storeOpen = 0;
    return 0;
}

function data(m, can) {
    if (can && !alive(m)) return NAK_NO_SESSION;
    if (m.xferOn && can !== m.xferCan) return NAK_TRANSFER;
    if (m.pendOn) { m.storeOpen = 1; m.pendOn = 0; }
    if (!m.storeOpen) return NAK_TRANSFER;
    if (alive(m)) touch(m);
    m.dataCount++;
    return 0;
}

function end(m, can, sid) {
    if (m.xferOn && can !== m.xferCan) return NAK_TRANSFER;
    if (can) { if (!alive(m) || sid === 0 || sid !== m.id) return NAK_BAD_SESSION; }
    else if (sid !== 0 && sid !== m.id) return NAK_BAD_SESSION;
    if (alive(m)) touch(m);
    m.storeOpen = 0; m.xferOn = 0; m.xferCan = 0; m.dataCount = 0;
    return 0;
}

function pass(m, persistOk) { tick(m); service(m, persistOk); }

function openTransfer(m) {
    target(m, 1, 100);
    half(m, 1); half(m, 2);
    pass(m, 1);
    begin(m, CAN);
    data(m, CAN);
}

/* ---------------------------------------------------------------- the scenarios ------------------- */

function tDefectReproduced() {
    const m = reset(true);                      /* the V3.5 rule */
    openTransfer(m);
    check(m.state === OPEN && m.storeOpen === 1 && m.xferOn === 1, 'repro: open session, open transfer');

    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;
    const rc = data(m, CAN);
    check(rc === NAK_NO_SESSION, 'repro: the late frame is refused (NAK 10)');
    check(m.state === NONE, 'repro: V3.5 - asking the question DESTROYED the OPEN state');

    tick(m);
    check(m.expN === 0, 'repro: V3.5 - the expiry is never counted');
    check(m.tickAborts === 0 && m.releases === 0, 'repro: V3.5 - no abort, no release');
    check(m.storeOpen === 1, 'repro: V3.5 - THE STORE IS STILL OPEN');
    check(m.xferOn === 1 && m.xferCan === CAN, 'repro: V3.5 - a dead transfer still owns the carrier');
    check(busy(m) === 1, 'repro: V3.5 - PROTO_IsBusy() stays true for ever');
    tick(m); tick(m);
    check(m.storeOpen === 1 && m.expN === 0, 'repro: V3.5 - repeated ticks cannot recover it');
}

function tFixedLifecycle() {
    const m = reset(false);
    openTransfer(m);
    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;

    check(data(m, CAN) === NAK_NO_SESSION, 'fix: the late frame is refused (NAK 10)');
    check(m.state === OPEN, 'fix: req 3 - the session is STILL OPEN, waiting for session_tick()');
    check(m.tickAborts === 0 && m.storeOpen === 1 && m.xferOn === 1,
          'fix: the refused frame performed no partial cleanup');

    tick(m);
    check(m.storeOpen === 0, 'fix: req 1 - the active NAND transfer was aborted');
    check(m.tickAborts === 1, 'fix: req 4 - STORE_Abort() EXACTLY once');
    check(m.releases === 1 && m.xferOn === 0 && m.xferCan === 0, 'fix: req 5 - ownership released EXACTLY once');
    check(m.pendOn === 0 && m.dataCount === 0, 'fix: pending flag and progress counter cleared');
    check(m.expN === 1, 'fix: the expiry is counted exactly once');
    check(m.state === NONE && busy(m) === 0, 'fix: dropped, node idle again');
}

function tTickIdempotent() {
    const m = reset(false);
    openTransfer(m);
    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;
    tick(m);
    const aborts = m.storeAborts;
    for (let i = 0; i < 5; i++) tick(m);
    check(m.expN === 1, 'idempotent: five more ticks add no expiry');
    check(m.tickAborts === 1, 'idempotent: five more ticks add no abort');
    check(m.releases === 1, 'idempotent: five more ticks add no release');
    check(m.storeAborts === aborts, 'idempotent: five more ticks do not touch the store');
    check(m.state === NONE, 'idempotent: the state stays dropped');
}

function tOtherOwner() {
    const m = reset(false);
    target(m, 1, 100); half(m, 1); half(m, 2); pass(m, 1);
    check(m.state === OPEN && m.xferOn === 0, 'owner: CAN session open and idle');

    check(begin(m, SERIAL) === 0, 'owner: a serial BEGIN is accepted while nothing is in flight');
    check(m.xferCan === SERIAL && m.xferOn === 1, 'owner: the serial carrier owns the transfer');
    check(data(m, SERIAL) === 0 && m.storeOpen === 1, 'owner: the serial DATA opened the store');

    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;
    const deadlineBefore = m.deadline;
    check(data(m, SERIAL) === 0, 'owner: the serial frame is still served');
    check(m.deadline === deadlineBefore, 'owner: ... and it did NOT revive the expired CAN session');
    check(m.state === OPEN, 'owner: the stale OPEN state is left for session_tick()');

    tick(m);
    check(m.expN === 1, 'owner: the CAN session expired');
    check(m.storeOpen === 1 && m.xferOn === 1 && m.xferCan === SERIAL,
          'owner: req 7 - the SERIAL transfer was NOT aborted');
    check(m.tickAborts === 0 && m.releases === 0, 'owner: req 7 - no abort and no release of it');
    tick(m);
    check(m.storeOpen === 1, 'owner: and it stays untouched on every later tick');
}

function tNewSessionSafe() {
    const m = reset(false);
    openTransfer(m);
    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;
    tick(m);
    check(m.expN === 1 && m.state === NONE, 'new: the old session is gone');

    target(m, 2, 101); half(m, 1); half(m, 2); pass(m, 1);
    check(m.state === OPEN && m.id === 2, 'new: the new session is open');
    check(begin(m, CAN) === 0 && data(m, CAN) === 0, 'new: its transfer is open');

    tick(m);
    check(m.expN === 1, 'new: req 7 - the old expiry is not applied twice');
    check(m.xferOn === 1 && m.storeOpen === 1 && m.tickAborts === 1,
          'new: req 7 - the new transfer was NOT aborted');
    check(m.state === OPEN, 'new: the new session is untouched');

    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;
    tick(m);
    check(m.expN === 2 && m.tickAborts === 2 && m.state === NONE,
          'new: the new session expires on its own deadline, once');
}

function tWraparound() {
    const m = reset(false);
    m.now = 65530;
    openTransfer(m);
    check(m.state === OPEN, 'wrap: the session opened across the wrap');
    check(m.deadline === 4994, 'wrap: the deadline really did wrap (4994)');

    m.now = 4994;
    check(alive(m) === true, 'wrap: exactly at the deadline it is still alive');
    tick(m);
    check(m.expN === 0 && m.storeOpen === 1, 'wrap: tick leaves it alone');

    m.now = 4995;
    check(alive(m) === false, 'wrap: one millisecond later it is not alive');
    check(m.state === OPEN, 'wrap: the state is still OPEN');
    tick(m);
    check(m.expN === 1 && m.tickAborts === 1 && m.storeOpen === 0, 'wrap: expiry cleans up once');

    const n = reset(false);
    n.now = 4000; openTransfer(n);              /* deadline 9000 */
    n.now = 65500;                              /* signed delta = -9068 */
    check(alive(n) === true, 'wrap: a now beyond the wrap is seen as BEFORE the deadline');
    tick(n);
    check(n.expN === 0, 'wrap: no false expiry from the unsigned difference');
}

function tNormalSession() {
    const m = reset(false);
    target(m, 1, 100); half(m, 1); half(m, 2);
    check(m.state === PENDING, 'normal: the UID pair makes it pending');
    check(service(m, 1) === 1, 'normal: the service call opens it');
    check(m.state === OPEN && m.accepts === 1 && m.persists === 1, 'normal: one persist, one ACCEPT');
    check(alive(m) === true, 'normal: a fresh session is alive');

    for (let i = 0; i < 20; i++) {
        m.now = (m.now + 200) & 0xFFFF;
        if (i === 0) check(begin(m, CAN) === 0, 'normal: BEGIN accepted');
        if (data(m, CAN) !== 0) { check(false, 'normal: every DATA accepted'); break; }
        tick(m);
    }
    check(m.state === OPEN, 'normal: the session is kept alive by traffic');
    check(m.expN === 0 && m.tickAborts === 0 && m.releases === 0, 'normal: nothing expired');
    check(m.storeOpen === 1 && m.xferOn === 1, 'normal: the transfer is intact');

    check(end(m, CAN, 1) === 0, 'normal: END commits');
    check(m.storeOpen === 0 && m.xferOn === 0 && m.releases === 0, 'normal: the commit released it');
    check(m.state === OPEN, 'normal: the session survives the commit');
}

function tPersistFailure() {
    const m = reset(false);
    target(m, 1, 100); half(m, 1); half(m, 2);
    check(service(m, 0) === -3, 'genfail: the service refuses (SES_GEN_FAIL)');
    check(m.state === NONE && m.genFailN === 1, 'genfail: dropped and counted');
    check(m.accepts === 0 && m.persists === 0, 'genfail: nothing answered, nothing written');
    check(m.tickAborts === 0 && m.releases === 0 && busy(m) === 0, 'genfail: no transfer state touched');

    target(m, 1, 100); half(m, 1); half(m, 2);
    check(service(m, 1) === 1, 'genfail: a retry with the same generation works');
    check(m.state === OPEN && m.accepts === 1 && m.persists === 1 && m.lastGen === 100,
          'genfail: one ACCEPT, one persist');
}

function tAcceptanceCriterion() {
    const m = reset(false);
    openTransfer(m);
    m.now = (m.now + SESSION_MS + 1) & 0xFFFF;

    check(begin(m, CAN) === NAK_NO_SESSION, 'criterion: BEGIN refused (NAK 10)');
    check(data(m, CAN) === NAK_NO_SESSION, 'criterion: DATA refused (NAK 10)');
    check(end(m, CAN, 1) === NAK_BAD_SESSION, 'criterion: END refused (NAK 11)');
    check(m.state === OPEN, 'criterion: the state is untouched by all three');
    check(m.storeOpen === 1 && m.xferOn === 1 && m.xferCan === CAN, 'criterion: no partial cleanup');
    check(m.expN === 0 && m.tickAborts === 0, 'criterion: no frame recorded the expiry');

    pass(m, 1);
    check(m.expN === 1, 'criterion: exactly one expiry');
    check(m.storeOpen === 0, 'criterion: the store was aborted');
    check(m.xferOn === 0 && m.xferCan === 0, 'criterion: ownership released');
    check(m.releases === 1 && m.tickAborts === 1, 'criterion: both exactly once');
    check(m.state === NONE && busy(m) === 0, 'criterion: the node is idle again');
}

function tPurity() {
    const a = reset(false);
    openTransfer(a);
    const snap = () => JSON.stringify(a);

    const live = snap();
    for (let i = 0; i < 5; i++) alive(a);
    check(snap() === live, 'purity: asking a LIVE session changes nothing');

    a.now = (a.now + SESSION_MS + 1) & 0xFFFF;
    const exp = snap();
    for (let i = 0; i < 5; i++) check(alive(a) === false, 'purity: an expired session answers false');
    check(snap() === exp, 'purity: asking an EXPIRED session changes nothing either');
    check(a.state === OPEN, 'purity: it is still OPEN - only session_tick() may drop it');
}

console.log('expiry_model -- V3.6 R5 mirror of tests/session_expiry_test.c (deadline ' + SESSION_MS + ' ms)');
tDefectReproduced();
tFixedLifecycle();
tTickIdempotent();
tOtherOwner();
tNewSessionSafe();
tWraparound();
tNormalSession();
tPersistFailure();
tAcceptanceCriterion();
tPurity();

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
if (failures) { console.log('RESULT: ' + failures + ' FAILED'); process.exit(1); }
console.log('RESULT: all pass');
process.exit(0);
