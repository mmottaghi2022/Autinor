//
//  ring_model.js -- executable mirror of tests/can_ring_test.c
//
//  WHY: this machine has no host C compiler, so the C tests can be compiled and linked but not RUN. This
//  file transcribes the same policy so the assertions execute now. The C is the authority; keep in step.
//      node firmware_3/tests/model/ring_model.js
//
'use strict';

const QLEN = 32, CAP = QLEN - 1;
const ID_UP = 0x2A0, OP_DATA = 0x03;

let checks = 0, failures = 0;
function check(cond, what) {
    checks++;
    if (!cond) { failures++; console.log('  FAIL: ' + what); }
}

function ringInit() { return { f: new Array(QLEN), head: 0, tail: 0, lostData: 0, lostControl: 0, overwrote: 0 }; }
function isData(f) { return f.id === ID_UP && f.dlc >= 1 && f.data[0] === OP_DATA; }
function isControl(f) { return f.id === ID_UP && f.dlc >= 1 && f.data[0] !== OP_DATA; }
function count(r) { return (r.head + QLEN - r.tail) % QLEN; }
function lost(r) { const t = r.lostData + r.lostControl + r.overwrote; return t > 0xFFFF ? 0xFFFF : t; }

function push(r, f) {
    const next = (r.head + 1) % QLEN;
    if (next !== r.tail) { r.f[r.head] = f; r.head = next; return 'OK'; }
    const newest = (r.head + QLEN - 1) % QLEN;
    if (isData(f)) { r.lostData++; return 'DROPPED'; }
    if (isControl(f) && !isData(r.f[newest])) { r.lostControl++; return 'DROPPED'; }
    r.f[newest] = f; r.overwrote++; return 'OVERWROTE';
}
function pop(r) {
    if (r.tail === r.head) return null;
    const f = r.f[r.tail]; r.tail = (r.tail + 1) % QLEN; return f;
}
function mk(id, op, tag) { const d = new Array(8).fill(0); d[0] = op; d[1] = tag || 0; return { id: id, dlc: 8, data: d }; }
function fillData(r, n) { for (let i = 0; i < n; i++) push(r, mk(ID_UP, OP_DATA, i)); }

console.log('ring policy (ican_ring.c):');

/* 1 empty */
let r = ringInit();
check(count(r) === 0, 'empty: count is 0');
check(pop(r) === null, 'empty: pop reports empty');
check(lost(r) === 0, 'empty: nothing lost');

/* 2 one frame */
r = ringInit();
check(push(r, mk(ID_UP, 0x42, 0x42)) === 'OK', 'one: push accepted');
const one = pop(r);
check(one && one.id === ID_UP && one.data[0] === 0x42, 'one: frame survived intact');
check(count(r) === 0, 'one: count back to 0');

/* 3 capacity */
r = ringInit();
for (let i = 1; i <= CAP; i++) push(r, mk(0x100 + i, i, i));
check(count(r) === CAP, 'full: capacity is QLEN-1');
check(lost(r) === 0, 'full: filling exactly to capacity loses nothing');
check(push(r, mk(0x2A1, 0xEE)) === 'OVERWROTE', 'full: an ordinary frame reports an overwrite');
check(lost(r) === 1, 'full: the overwrite is counted as a loss');

/* 5 full + bulk DATA */
r = ringInit(); fillData(r, CAP);
check(push(r, mk(ID_UP, OP_DATA, 0xEE)) === 'DROPPED', 'data-full: arriving DATA is DROPPED (V2.53 policy kept)');
check(r.lostData === 1 && r.lostControl === 0, 'data-full: counted as a DATA loss only');

/* 6 full + TARGET */
r = ringInit(); fillData(r, CAP);
check(push(r, mk(ID_UP, 0x0B, 0x11)) === 'OVERWROTE', 'full+TARGET: replaces the newest queued frame');
check(r.overwrote === 1 && r.lostControl === 0 && r.lostData === 0, 'full+TARGET: not lost, counted as an overwrite');
for (let i = 0; i < CAP - 1; i++) pop(r);
const t = pop(r);
check(t && t.data[0] === 0x0B, 'full+TARGET: the TARGET is queued last and readable');

/* 7 full + UID_LO / UID_HI */
for (const op of [0x0C, 0x0D]) {
    r = ringInit(); fillData(r, CAP);
    check(push(r, mk(ID_UP, op, 0x22)) === 'OVERWROTE', 'full+UID ' + op.toString(16) + ': replaces the newest frame');
    check(r.lostControl === 0, 'full+UID ' + op.toString(16) + ': the half is not lost');
    for (let i = 0; i < CAP - 1; i++) pop(r);
    const h = pop(r);
    check(h && h.data[0] === op, 'full+UID ' + op.toString(16) + ': the half is readable');
}

/* 8 full of CONTROL */
r = ringInit();
for (let i = 0; i < CAP; i++) push(r, mk(ID_UP, 0x0B, i));
check(push(r, mk(ID_UP, 0x0C, 0x33)) === 'DROPPED', 'ctl-full: arriving control is dropped, never overwrites a control frame');
check(r.lostControl === 1, 'ctl-full: lostControl counts the documented failure');
check(push(r, mk(ID_UP, OP_DATA, 0x44)) === 'DROPPED', 'ctl-full: arriving DATA is dropped as usual');
check(r.lostData === 1, 'ctl-full: lostData counts it');
let n = 0, f;
while ((f = pop(r))) if (f.data[0] === 0x0B) n++;
check(n === CAP, 'ctl-full: not one queued control frame was overwritten');

/* 9 several control frames over DATA: only the FIRST can be preserved (see the note in can_ring_test.c) */
r = ringInit(); fillData(r, CAP);
for (const op of [0x0B, 0x0C, 0x0D]) push(r, mk(ID_UP, op, 0x50 + op));
check(r.overwrote === 1, 'many ctl: exactly one DATA frame displaced');
check(r.lostControl === 2, 'many ctl: the two later control frames are dropped and counted');
for (let i = 0; i < CAP - 1; i++) pop(r);
const last = pop(r);
check(last && last.data[0] === 0x0B, 'many ctl: the first control frame is the one that survives');

/* 10 counters */
r = ringInit(); fillData(r, CAP);
push(r, mk(ID_UP, OP_DATA, 1)); push(r, mk(ID_UP, 0x0B, 2)); push(r, mk(ID_UP, OP_DATA, 3));
check(r.lostData === 2 && r.overwrote === 1 && lost(r) === 3, 'counters: two DATA drops, one overwrite, total 3');
check(isData(mk(ID_UP, OP_DATA)) === true, 'classifier: OP_DATA is bulk data');
check(isData(mk(ID_UP, 0x0B)) === false, 'classifier: TARGET is not bulk data');
check(isData(mk(0x010, OP_DATA)) === false, 'classifier: another id is never bulk data');

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
process.exit(failures ? 1 : 0);
