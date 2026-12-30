//
//  prep_model.js -- executable mirror of the V3.6 R6 incremental-erase state machine in app/store.c
//
//      node firmware_4/tests/model/prep_model.js
//
//  WHY A MODEL: store.c includes app.h and the vendor CMSIS headers, so it cannot be compiled off-target,
//  and this machine's QEMU cannot start (STATUS_DLL_NOT_FOUND - libcrypto-3-x64.dll / libssl-3-x64.dll
//  are missing from C:\Program Files\qemu). The decision table below is transcribed statement for
//  statement from store.c so that it is at least EXECUTED here.
//
//  MIRRORS
//      store.c:657-686  STORE_Tick()   UP_PREP -> one NAND_EraseBlock per call -> UP_READY;
//                                      failure abandons the upload (s_upOn = 0, state IDLE)
//      store.c:600-645  STORE_Begin()  validate + alloc_run + record the plan, NO NAND
//      store.c:705-720  STORE_Data()   refuse BEFORE copying when the page buffer would overflow and
//                                      the plan is not READY
//      store.c:764-774  STORE_End()    refuse when state != UP_READY
//      store.c:855-866  STORE_Abort()  state/plan cleared, no NAND command
//
//  WHAT IT CANNOT PROVE: any NAND behaviour, erase/program duration, or that the compiler produces this
//  code. It proves the state machine's own invariants: one erase per call, the first payload is kept
//  exactly once, an aborted plan performs no further erase, END is impossible before READY.
//
'use strict';

const PAGE = 2048, PAGES_PER_BLK = 64;
const UP_IDLE = 0, UP_PREP = 1, UP_READY = 2;
const RC_OK = 0, RC_LEN_CRC = 5, RC_STORE = 6, RC_NOT_OPEN = 7, RC_NO_RUN = 9;

let checks = 0, failures = 0;
function check(c, what) { checks++; if (!c) { failures++; console.log('  FAIL: ' + what); } }

function store(failAtBlock) {
    return {
        upOn: 0, upState: UP_IDLE, upBlocks: 0, upErased: 0,
        upKind: 0, upIdx: 0, upLen: 0, upCrc: 0, upCrcRun: 0xFFFFFFFF,
        upStart: 128, upPages: 0, upWritten: 0, upFill: 0, buf: [],
        eraseN: 0, progN: 0, committed: 0, failAtBlock: (failAtBlock === undefined ? null : failAtBlock),
        pages: {}, dirEntry: null
    };
}

function crc32(bytes) {
    let c = 0xFFFFFFFF;
    for (const b of bytes) {
        c ^= b;
        for (let k = 0; k < 8; k++) c = (c & 1) ? ((c >>> 1) ^ 0xEDB88320) : (c >>> 1);
    }
    return (c ^ 0xFFFFFFFF) >>> 0;
}

/* store.c STORE_Begin(): plan only. alloc_run() is not modelled beyond "there is room". */
function begin(s, kind, idx, len, crc) {
    if (s.upOn) abortStore(s);
    if (!len || kind < 1 || kind > 6) return 2;
    s.upKind = kind; s.upIdx = idx; s.upLen = len; s.upCrc = crc;
    s.upCrcRun = 0xFFFFFFFF; s.upWritten = 0; s.upFill = 0; s.buf = [];
    s.upPages = Math.ceil(len / PAGE);
    s.upBlocks = Math.ceil(s.upPages / PAGES_PER_BLK);
    s.upErased = 0; s.upState = UP_PREP; s.upOn = 1;
    return 0;                                    /* NO NAND happened here - that is the point */
}

/* store.c STORE_Tick(): at most ONE block. */
function tick(s) {
    if (s.upState !== UP_PREP) return 0;
    if (s.upErased >= s.upBlocks) { s.upState = UP_READY; return 0; }
    if (s.failAtBlock !== null && s.upErased === s.failAtBlock) {
        s.upOn = 0; s.upState = UP_IDLE; s.upFill = 0; s.upBlocks = 0; s.upErased = 0;
        return RC_NO_RUN;
    }
    s.eraseN++;
    s.upErased++;
    if (s.upErased >= s.upBlocks) s.upState = UP_READY;
    return 1;
}

/* store.c STORE_Data(): the guard is BEFORE the copy, so a refused frame consumes nothing. */
function data(s, bytes) {
    if (!s.upOn) return RC_NOT_OPEN;
    let len = bytes.length;
    const room = s.upLen - (s.upWritten + s.upFill);
    if (len > room) len = room;
    if (s.upFill + len > PAGE && s.upState !== UP_READY) return RC_STORE;   /* refused, nothing copied */
    for (let i = 0; i < len; i++) {
        const b = bytes[i];
        s.upCrcRun ^= b;
        for (let k = 0; k < 8; k++) s.upCrcRun = (s.upCrcRun & 1) ? ((s.upCrcRun >>> 1) ^ 0xEDB88320) : (s.upCrcRun >>> 1);
        s.buf.push(b);
        s.upFill++;
        if (s.upFill >= PAGE) {
            s.pages[s.upStart + s.upWritten / PAGE] = s.buf.slice();
            s.progN++; s.upWritten += PAGE; s.upFill = 0; s.buf = [];
        }
    }
    return RC_OK;
}

/* store.c STORE_End(): READY required, then length + CRC, tail page, commit. */
function end(s) {
    if (!s.upOn) return RC_NOT_OPEN;
    if (s.upState !== UP_READY) { s.upOn = 0; s.upState = UP_IDLE; s.upFill = 0; return RC_STORE; }
    if (s.upWritten + s.upFill !== s.upLen) { s.upOn = 0; return RC_LEN_CRC; }
    if (((s.upCrcRun ^ 0xFFFFFFFF) >>> 0) !== s.upCrc) { s.upOn = 0; return RC_LEN_CRC; }
    if (s.upFill) { s.pages[s.upStart + s.upWritten / PAGE] = s.buf.slice(); s.progN++; }
    s.dirEntry = { kind: s.upKind, index: s.upIdx, len: s.upLen, crc: s.upCrc, pages: s.upPages };
    s.committed++;
    s.upOn = 0; s.upState = UP_IDLE;
    return 0;
}

function abortStore(s) { s.upOn = 0; s.upFill = 0; s.upState = UP_IDLE; s.upBlocks = 0; s.upErased = 0; }

function payload(len, seed) {
    const a = new Uint8Array(len);
    for (let i = 0; i < len; i++) a[i] = (seed + i * 7) & 0xFF;
    return a;
}

/* ---------------------------------------------------------------- the tests ----------------------- */

function t_begin_does_not_erase() {
    const s = store();
    const p = payload(1229770, 3);
    check(begin(s, 6, 0, p.length, crc32(p)) === 0, 'begin: accepted');
    check(s.eraseN === 0, 'begin: NO block was erased (the whole point of R6)');
    check(s.upState === UP_PREP, 'begin: the plan is PREP');
    check(s.upBlocks === 10, 'begin: a 1.2 MB object needs 10 blocks');
}

function t_one_block_per_tick() {
    const s = store();
    begin(s, 6, 0, 1229770, 0);
    for (let k = 1; k <= 10; k++) {
        check(tick(s) === 1, 'tick: returned 1 for block ' + k);
        check(s.eraseN === k, 'tick: exactly ' + k + ' erases so far');
    }
    check(s.upState === UP_READY, 'tick: READY after the last block');
    check(tick(s) === 0 && s.eraseN === 10, 'tick: further calls do nothing');
}

function t_sizes() {
    const cases = [[1625, 1], [131072, 1], [262144, 2], [1229770, 10]];
    for (const c of cases) {
        const s = store();
        begin(s, 1, 0, c[0], 0);
        let n = 0;
        while (tick(s) === 1) n++;
        check(n === c[1] && s.eraseN === c[1], 'size ' + c[0] + ': exactly ' + c[1] + ' erase(s)');
        check(s.upState === UP_READY, 'size ' + c[0] + ': READY');
    }
}

function t_first_payload_preserved() {
    const s = store();
    const p = payload(1625, 11);
    begin(s, 1, 0, p.length, crc32(p));
    check(data(s, p.slice(0, 6)) === 0, 'payload: first frame accepted during PREP');
    check(s.buf.length === 6 && s.buf[0] === p[0], 'payload: the bytes are in the buffer');
    tick(s);
    check(data(s, p.slice(6, 12)) === 0, 'payload: second frame accepted');
    check(s.buf.length === 12, 'payload: no duplication, no loss');
    check(s.upCrcRun !== 0xFFFFFFFF, 'payload: the CRC is running');
}

function t_guard_before_copy() {
    const s = store();
    const p = payload(4096, 5);
    begin(s, 1, 0, p.length, crc32(p));
    s.upFill = 2040;
    const before = s.upFill;
    check(data(s, p.slice(0, 12)) === RC_STORE, 'guard: refused while PREP would overflow');
    check(s.upFill === before && s.buf.length === 0, 'guard: nothing was copied');
    while (tick(s) === 1) ;
    check(data(s, p.slice(0, 12)) === 0, 'guard: the same frame is accepted once READY');
}

function t_guard_unreachable_for_real_objects() {
    /* worst case: the ring is full at every pass (31 frames = 186 B), one erase per pass */
    const s = store();
    const p = payload(1229770, 9);
    begin(s, 6, 0, p.length, crc32(p));
    let off = 0, passes = 0;
    while (s.upState !== UP_READY) {
        const chunk = p.slice(off, off + 186); off += chunk.length;
        const rc = data(s, chunk);
        if (rc !== 0) { check(false, 'worst case: 186 B accepted in pass ' + passes); break; }
        tick(s);
        passes++;
    }
    check(s.upState === UP_READY && passes === 10, 'worst case: prepared in 10 passes');
    check(s.upFill <= PAGE, 'worst case: buffer never overflowed (' + s.upFill + ' of 2048 B)');
    check(passes < 11, 'worst case: the plan finishes inside the 11-pass buffer runway');
}

function t_abort_during_prep() {
    const s = store();
    begin(s, 6, 0, 1229770, 0);
    tick(s); tick(s);
    const erased = s.eraseN;
    abortStore(s);
    check(s.upState === UP_IDLE && s.upOn === 0, 'abort: idle, upload closed');
    check(tick(s) === 0 && s.eraseN === erased, 'abort: no further erase on later ticks');
}

function t_end_before_ready() {
    const s = store();
    begin(s, 1, 0, 262144, 0);            /* 2 blocks: after one tick the plan is still incomplete */
    tick(s);
    check(s.upState === UP_PREP, 'end-early: still PREP after 1 of 2 blocks');
    check(end(s) === RC_STORE, 'end-early: refused with an existing store code');
    check(s.committed === 0 && s.upOn === 0, 'end-early: nothing committed, upload closed');
}

function t_erase_failure() {
    const s = store(3);
    begin(s, 6, 0, 1229770, 0);
    tick(s); tick(s); tick(s);
    check(tick(s) === RC_NO_RUN, 'erase-fail: the failing step reported 9');
    check(s.upOn === 0 && s.upState === UP_IDLE, 'erase-fail: the upload was abandoned');
    check(s.committed === 0, 'erase-fail: nothing committed');
}

function t_end_to_end() {
    const s = store();
    const p = payload(1625, 21);
    begin(s, 1, 0, p.length, crc32(p));
    while (tick(s) === 1) ;
    for (let off = 0; off < p.length; off += 6) {
        if (data(s, p.slice(off, off + 6)) !== 0) { check(false, 'e2e: every frame accepted'); break; }
    }
    check(end(s) === 0, 'e2e: committed');
    check(s.committed === 1 && s.dirEntry.len === 1625, 'e2e: one entry, right length');
    check(s.progN === 1, 'e2e: one page programmed');

    const bad = store();
    const q = payload(600, 33);
    begin(bad, 1, 0, q.length, (crc32(q) + 1) >>> 0);
    while (tick(bad) === 1) ;
    for (let off = 0; off < q.length; off += 6) data(bad, q.slice(off, off + 6));
    check(end(bad) === RC_LEN_CRC, 'e2e: a wrong CRC is refused');
    check(bad.committed === 0, 'e2e: nothing committed on a CRC failure');
}

console.log('prep_model -- V3.6 R6 mirror of app/store.c incremental preparation');
t_begin_does_not_erase();
t_one_block_per_tick();
t_sizes();
t_first_payload_preserved();
t_guard_before_copy();
t_guard_unreachable_for_real_objects();
t_abort_during_prep();
t_end_before_ready();
t_erase_failure();
t_end_to_end();

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
if (failures) { console.log('RESULT: ' + failures + ' FAILED'); process.exit(1); }
console.log('RESULT: all pass');
process.exit(0);

