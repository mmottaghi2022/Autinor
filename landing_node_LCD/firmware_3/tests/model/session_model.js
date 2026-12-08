//
//  session_model.js -- executable mirror of tests/proto_session_test.c
//
//  WHY: proto.c cannot be compiled on a host (it includes app.h + CMSIS), and this machine has no host C
//  compiler anyway. This file transcribes the servicing decision of V3.3 and V3.4 so it is executed.
//      node firmware_3/tests/model/session_model.js
//
'use strict';

const SESSION_MS = 5000;
const NONE = 0, PENDING = 1, OPEN = 2;
const WIRE_V33 = 0, WIRE_V34 = 1, MODE_MAIN = 0, MODE_MENU = 1;

let checks = 0, failures = 0;
function check(cond, what) {
    checks++;
    if (!cond) { failures++; console.log('  FAIL: ' + what); }
}
function past(now, deadline) {
    /* the C test is (int16_t)(now - deadline) > 0: uint16 wraparound, then a signed compare */
    const d = (now - deadline) & 0xFFFF;
    return (((d ^ 0x8000) - 0x8000) > 0);
}

function sesReset() {
    return { state: NONE, sid: 0, allowNet: 1, uidHave: 0, uidOk: 1, gen: 0, deadline: 0,
             pendingN: 0, doneN: 0, expN: 0, rejNet: 0, rejUid: 0, genFailN: 0,
             persistCalls: 0, accepts: 0, serviceCalls: 0 };
}
function sesTarget(s, sid, gen, now) {
    s.sid = sid; s.gen = gen; s.uidHave = 0; s.state = NONE; s.deadline = (now + SESSION_MS) & 0xFFFF;
}
function sesHalf(s, op, sid, now) {
    if (s.state !== NONE || sid !== s.sid) return;          /* silent guard 1 */
    if (past(now, s.deadline)) return;                      /* silent guard 2 */
    s.uidHave |= (op === 0x0C) ? 1 : 2;
    if (s.uidHave !== 3) { s.deadline = (now + SESSION_MS) & 0xFFFF; return; }
    if (!s.allowNet) { s.state = NONE; s.rejNet++; return; }
    if (!s.uidOk)    { s.state = NONE; s.rejUid++; return; }
    s.state = PENDING; s.pendingN++; s.deadline = (now + SESSION_MS) & 0xFFFF;
}
function sesTick(s, now) {
    if (s.state !== OPEN) return;                           /* OPEN only - the V3.3 trap */
    if (!past(now, s.deadline)) return;
    s.state = NONE; s.expN++;
}
function sesService(s, now, persistOk) {
    s.serviceCalls++;
    if (s.state !== PENDING) return 0;                      /* re-entrancy guard */
    if (past(now, s.deadline)) { s.state = NONE; s.expN++; return -1; }
    if (!s.allowNet) { s.state = NONE; s.rejNet++; return -2; }
    if (!persistOk)  { s.state = NONE; s.genFailN++; return -3; }
    s.persistCalls++; s.state = OPEN; s.doneN++; s.accepts++;
    s.deadline = (now + SESSION_MS) & 0xFFFF;
    return 1;
}
function pass(s, now, wiring, mode, persistOk, frames) {
    let acc = 0, r;
    sesTick(s, now);
    for (const fr of frames) {
        if (fr.op === 0x0B) sesTarget(s, fr.sid, 7, now);
        else if (fr.op === 0x0C) sesHalf(s, 0x0C, fr.sid, now);
        else if (fr.op === 0x0D) sesHalf(s, 0x0D, fr.sid, now);
    }
    if (wiring === WIRE_V34) { r = sesService(s, now, persistOk); if (r === 1) acc++; }
    else if (mode === MODE_MAIN) { r = sesService(s, now, persistOk); if (r === 1) acc++; }
    return acc;
}

const F3 = [{ op: 0x0B, sid: 1 }, { op: 0x0C, sid: 1 }, { op: 0x0D, sid: 1 }];

console.log('session servicing (proto.c, main.c, menu.c):');

/* 1 the V3.3 failure */
let s = sesReset(), now = 1000;
check(pass(s, now, WIRE_V33, MODE_MENU, true, F3) === 0, 'V3.3/menu: the pass sends no ACCEPT');
check(s.state === PENDING, 'V3.3/menu: the session is PENDING');
check(s.pendingN === 1, 'V3.3/menu: the pending state was created');
check(s.doneN === 0 && s.accepts === 0, 'V3.3/menu: nothing open, nothing answered');
check(s.persistCalls === 0, 'V3.3/menu: the generation was never persisted');
now = (now + SESSION_MS + 1) & 0xFFFF;
check(pass(s, now, WIRE_V33, MODE_MENU, true, []) === 0, 'V3.3/menu: still no ACCEPT after the deadline');
check(s.state === PENDING, 'V3.3/menu: the session LINGERS - the V3.3 defect');
check(s.expN === 0, 'V3.3/menu: it is not even expired; no code path could expire it');
pass(s, now, WIRE_V33, MODE_MENU, true, [{ op: 0x0D, sid: 1 }]);
check(s.uidHave === 3 && s.accepts === 0, 'V3.3/menu: a repeated half changes nothing, nothing reaches the bus');

/* 2 the V3.4 fix */
s = sesReset(); now = 1000;
check(pass(s, now, WIRE_V34, MODE_MENU, true, F3) === 1, 'V3.4/menu: the same pass answers the ACCEPT');
check(s.state === OPEN, 'V3.4/menu: the session is OPEN');
check(s.doneN === 1 && s.accepts === 1 && s.persistCalls === 1, 'V3.4/menu: one completion, one ACCEPT, one persist');
check(s.expN === 0, 'V3.4/menu: nothing expired');

/* 3 main loop, both wirings */
s = sesReset();
check(pass(s, 1000, WIRE_V34, MODE_MAIN, true, F3) === 1, 'V3.4/main: completes in one pass');
check(s.state === OPEN && s.accepts === 1, 'V3.4/main: open, answered');
s = sesReset();
check(pass(s, 1000, WIRE_V33, MODE_MAIN, true, F3) === 1, 'V3.3/main: still completes (the main loop was never the problem)');

/* 4 timeout */
s = sesReset(); now = 1000;
pass(s, now, WIRE_V33, MODE_MENU, true, F3);
check(s.state === PENDING, 'timeout: pending before the deadline');
now = (now + SESSION_MS + 1) & 0xFFFF;
check(pass(s, now, WIRE_V34, MODE_MAIN, true, []) === 0, 'timeout: no ACCEPT is sent');
check(s.state === NONE, 'timeout: the session is dropped');
check(s.expN === 1, 'timeout: it is COUNTED (observable, no longer silent)');
check(s.persistCalls === 0 && s.accepts === 0, 'timeout: nothing persisted, nothing sent');
check(SESSION_MS === 5000, 'timeout: the 5 s window is unchanged');

/* 5 duplicate halves */
s = sesReset();
check(pass(s, 1000, WIRE_V34, MODE_MENU, true, F3.concat([{ op: 0x0D, sid: 1 }])) === 1, 'duplicate HI: exactly one ACCEPT');
check(s.accepts === 1 && s.persistCalls === 1 && s.uidHave === 3, 'duplicate HI: one persist, one ACCEPT, pair complete');
check(s.state === OPEN, 'duplicate HI: open, not re-opened');

/* 6 no double persist */
s = sesReset();
pass(s, 1000, WIRE_V33, MODE_MENU, true, F3);
check(sesService(s, 1000, true) === 1, 'no double persist: the first call opens the session');
check(sesService(s, 1000, true) === 0, 'no double persist: the second call does nothing');
check(sesService(s, 1000, true) === 0, 'no double persist: and so does a third');
check(s.persistCalls === 1 && s.accepts === 1 && s.doneN === 1, 'no double persist: one persist, one ACCEPT, one completion');

/* 7 persistence failure */
s = sesReset();
pass(s, 1000, WIRE_V33, MODE_MENU, true, F3);
check(sesService(s, 1000, false) === -3, 'persist failure: the session is refused');
check(s.state === NONE && s.genFailN === 1, 'persist failure: dropped and counted');
check(s.accepts === 0 && s.persistCalls === 0, 'persist failure: no ACCEPT, nothing persisted');
check(pass(s, 1000, WIRE_V34, MODE_MENU, true, F3) === 1, 'persist failure: the retry completes');
check(s.doneN === 1 && s.persistCalls === 1, 'persist failure: one open after the retry');

/* 8 re-entrancy */
s = sesReset();
pass(s, 1000, WIRE_V33, MODE_MENU, true, F3);
const a = sesService(s, 1000, true), b = sesService(s, 1000, true);
check(a === 1 && b === 0, 're-entrancy: the second completion is refused');
check(s.persistCalls === 1 && s.accepts === 1, 're-entrancy: one persist, one ACCEPT');
check(s.serviceCalls === 2, 're-entrancy: both calls were made, the second was harmless');

/* 9 a new TARGET clears a lingering session */
s = sesReset();
pass(s, 1000, WIRE_V33, MODE_MENU, true, F3);
check(s.state === PENDING, 'pre-empt: pending to start with');
pass(s, 1000, WIRE_V34, MODE_MENU, true, [{ op: 0x0B, sid: 2 }]);
check(s.state === NONE && s.sid === 2 && s.uidHave === 0, 'pre-empt: a new TARGET clears the lingering session');
check(s.accepts === 0, 'pre-empt: the new TARGET alone answers nothing');

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
process.exit(failures ? 1 : 0);

