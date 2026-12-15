// session_data_model.js -- a Node MODEL of the V3.3 Phase 1 / Phase 2 rules in proto.c.
//
// WHAT THIS IS: an executable statement of the rules, used because this machine has no host C compiler,
// so the C in proto.c cannot be executed here at all (and can_ring_test.c cannot be run either).
// WHAT THIS IS NOT: evidence that the C behaves this way. It is a second implementation of the same
// decision table; where the two disagree, the C is authoritative and this model is the bug.
//
// Run:  node firmware_2/tests/session_data_model.js
'use strict';

let checks = 0, failures = 0;
function check(cond, what) {
  checks++;
  if (!cond) { failures++; console.log('  FAIL: ' + what); }
}
function eq(a, b, what) {
  check(a === b, what + ' (got ' + JSON.stringify(a) + ', want ' + JSON.stringify(b) + ')');
}

const SES_NONE = 0, SES_PENDING = 1, SES_OPEN = 2;
const NAK_NO_SESSION = 10, NAK_BAD_SESSION = 11;
const CAN_PROG_KBPS = 500;

function node(rate) {
  return {
    now: 1000, rate: rate === undefined ? 500 : rate, srcCan: true,
    ses: { state: SES_NONE, id: 0, netAllow: 0, deadline: 0 },
    lastGen: 0, gen: 0,
    xferCan: 0, xferOn: 0, pendOn: 0, gapGate: 0, dataCount: 0, seqExpect: 0,
    store: { open: false, busy: false, uploaded: 0, capacity: 1e9 },
    acks: [],
    ask(d) { this.acks.push({ status: 0, detail: d }); },
    nak(d) { this.acks.push({ status: 1, detail: d }); },
    clear() { this.acks = []; },
    last() { return this.acks.length ? this.acks[this.acks.length - 1] : null; },
    count() { return this.acks.length; }
  };
}

/* ---- predicates, transcribed from proto.c ---- */
function netOk(n) { return !n.srcCan || n.rate === CAN_PROG_KBPS; }
function alive(n) { return n.ses.state === SES_OPEN && n.now <= n.ses.deadline; }
/* V3.3 AUDIT: the carrier that opened the upload owns it until END or ABORT. */
function ownerOk(n) { return !n.xferOn || (!!n.srcCan === !!n.xferCan); }
function drop(n) { n.ses.state = SES_NONE; n.ses.netAllow = 0; n.ses.id = 0; }
function tick(n) {
  if (n.ses.state !== SES_OPEN) return;
  if (n.now <= n.ses.deadline) return;
  if (n.xferOn && n.xferCan) {
    n.store.open = false; n.pendOn = 0;
    n.acks.push({ status: 1, detail: 'ABORTED' });
  }
  n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; drop(n);
}

/* ---- frames ---- */
function target(n, sid, gen) {
  if (n.srcCan && n.rate !== CAN_PROG_KBPS) { n.acks.push({ status: 0x8B, detail: 'SES_NET' }); return; }
  if (sid === 0) { n.acks.push({ status: 0x8B, detail: 'SES_BAD_ID' }); return; }
  if (gen <= n.lastGen) { n.acks.push({ status: 0x8B, detail: 'SES_STALE_GEN' }); return; }
  if (n.pendOn || n.store.open) { n.store.open = false; n.pendOn = 0; }
  n.xferOn = 0; n.xferCan = 0; n.dataCount = 0;     /* V3.3 AUDIT: no owner survives the pre-emption */
  n.ses.id = sid; n.gen = gen; n.ses.state = SES_NONE;
  n.ses.netAllow = netOk(n) ? 1 : 0; n.ses.deadline = n.now + 5000;
  n.acks.push({ status: 0x8B, detail: 'SES_UID' });
}
function uidConfirm(n, matches) {
  if (n.ses.state !== SES_NONE) return;
  if (n.now > n.ses.deadline) return;
  if (!netOk(n) || !n.ses.netAllow) { drop(n); n.acks.push({ status: 0x8B, detail: 'SES_NET' }); return; }
  if (!matches) { drop(n); n.acks.push({ status: 0x8B, detail: 'SES_UID_BAD' }); return; }
  n.ses.state = SES_PENDING; n.ses.deadline = n.now + 5000;
}
function service(n, persistOk) {
  if (n.ses.state !== SES_PENDING) return;
  if (n.now > n.ses.deadline) { drop(n); return; }
  if (!n.ses.netAllow) { drop(n); n.acks.push({ status: 0x8B, detail: 'SES_NET' }); return; }
  if (!persistOk) { drop(n); n.acks.push({ status: 0x8B, detail: 'SES_GEN_FAIL' }); return; }
  n.lastGen = n.gen; n.ses.state = SES_OPEN; n.ses.deadline = n.now + 5000;
  n.acks.push({ status: 0x8B, detail: 'SES_ACCEPT' });
}
function begin(n) {
  if (!alive(n)) { n.nak(NAK_NO_SESSION); return; }   /* C: OP_BEGIN requires a session on ANY carrier */
  if (n.xferOn && !ownerOk(n)) { n.nak(7); return; }  /* V3.3: no cross-carrier takeover */
  if (n.srcCan) n.ses.deadline = n.now + 5000;
  n.xferCan = n.srcCan; n.xferOn = 1; n.pendOn = 1;
  n.gapGate = 0; n.dataCount = 0; n.seqExpect = 0;
  n.store.open = false; n.acks.push({ status: 0, detail: 0 });
}
function want(n) { return (Math.floor(n.store.uploaded / 6) & 0xFF); }
function data(n, seq, storeFails, beginFails) {
  if (n.srcCan && !alive(n)) { n.nak(NAK_NO_SESSION); return; }
  if (!ownerOk(n)) { n.nak(7); return; }
  if (n.pendOn) {
    n.pendOn = 0;
    if (beginFails) {                 /* V3.3.2: STORE_Begin refused the object - no transfer exists */
      n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.gapGate = 0; n.seqExpect = 0;
      n.nak(5); return;
    }
    n.store.open = true; n.store.busy = true;
  }
  if (!n.store.open) { n.nak(7); return; }

  const w = want(n);
  if (seq !== w) {
    if (n.gapGate) { n.nak(9); return; }
    if (n.store.uploaded !== 0 && seq === ((w - 1) & 0xFF)) { n.ask(w); return; }
  }
  if (n.ses.state === SES_OPEN) n.ses.deadline = n.now + 5000;

  if (storeFails || n.store.uploaded + 6 > n.store.capacity) {
    n.store.open = false; n.nak(storeFails || 5); return;
  }
  n.store.uploaded += 6;
  n.seqExpect = want(n);
  n.dataCount++;
  if (n.dataCount >= 16) { n.dataCount = 0; n.ask(n.seqExpect); }
}
function end(n, sid) {
  if (!ownerOk(n)) { n.nak(7); return; }
  if (n.srcCan) {
    if (!alive(n) || sid === 0 || sid !== n.ses.id) { n.nak(NAK_BAD_SESSION); return; }
  } else if (sid !== 0 && sid !== n.ses.id) { n.nak(NAK_BAD_SESSION); return; }
  if (n.ses.state === SES_OPEN) n.ses.deadline = n.now + 5000;
  if (!n.store.open) { n.nak(7); return; }          /* C: STORE_End() fails with no transfer open */
  n.store.open = false; n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.ask(0);
}
function apply(n, sid) {
  if (n.srcCan) {
    if (!alive(n) || sid === 0 || sid !== n.ses.id) { n.nak(NAK_BAD_SESSION); return; }
  } else if (sid !== 0 && sid !== n.ses.id) { n.nak(NAK_BAD_SESSION); return; }
  n.ask(0);
}
function abort(n, sid) {
  if (!ownerOk(n)) { n.nak(7); return; }
  if (n.srcCan) {
    if (!alive(n) || sid === 0 || sid !== n.ses.id) { n.nak(NAK_BAD_SESSION); return; }
  } else if (sid !== 0 && sid !== n.ses.id) { n.nak(NAK_BAD_SESSION); return; }
  n.store.open = false; n.pendOn = 0; n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.ask(0);
}
function arm(n) {
  if (!n.xferOn || !ownerOk(n)) { n.nak(7); return; }   /* V3.3: ARM needs an OPEN transfer */
  n.gapGate = 1; n.seqExpect = 0; n.ask(0);
}
function openSession(n, sid) { target(n, sid, 1); uidConfirm(n, true); service(n, true); n.clear(); }


/* ================================ Phase 1 tests ================================ */
console.log('Phase 1 - transfer authorization and network safety');

for (const r of [100, 125, 200, 250, 500]) {
  const n = node(r); target(n, 7, 1);
  eq(n.last().detail, r === 500 ? 'SES_UID' : 'SES_NET', 'TARGET at ' + r + ' kbit/s');
}
{
  const n = node(500); target(n, 7, 1); n.rate = 250; uidConfirm(n, true);
  eq(n.last().detail, 'SES_NET', 'activation refused after the link dropped off 500 kbit/s');
  eq(n.ses.state, SES_NONE, 'and no session was created');
}
for (const st of ['none', 'pending', 'open', 'expired']) {
  const n = node(500);
  if (st !== 'none') { target(n, 9, 1); uidConfirm(n, true); if (st === 'open' || st === 'expired') service(n, true); }
  if (st === 'expired') n.now += 6001;
  if (st === 'open' || st === 'expired') { n.store.open = true; n.pendOn = 0; }
  n.clear();

  const before = n.store.uploaded;
  data(n, 0, false);
  check((n.store.uploaded === before + 6) === (st === 'open'), 'DATA with session=' + st);
  if (st !== 'open') eq(n.last().detail, NAK_NO_SESSION, '  refused with NAK 10 (' + st + ')');

  n.clear(); end(n, st === 'none' ? 0 : 9);
  eq(n.last().status, st === 'open' ? 0 : 1, 'END with session=' + st);
  n.clear(); apply(n, st === 'none' ? 0 : 9);
  eq(n.last().status, st === 'open' ? 0 : 1, 'APPLY with session=' + st);
  n.clear(); abort(n, st === 'none' ? 0 : 9);
  eq(n.last().status, st === 'open' ? 0 : 1, 'ABORT with session=' + st);
}
{
  /* Each case needs its own OPEN TRANSFER now: STORE_End() answers NAK 7 when nothing is open
     (store.c:400), so an END with no transfer says nothing about session-id handling. */
  const mk = (sid, can) => {
    const n = node(500); openSession(n, 9); n.srcCan = can;
    begin(n); data(n, 0, false); n.clear(); return n;
  };
  for (const sid of [0, 8, 9]) {
    let n = mk(sid, true); end(n, sid);   eq(n.last().status, sid === 9 ? 0 : 1, 'CAN END   sid=' + sid);
    n = mk(sid, true);     apply(n, sid); eq(n.last().status, sid === 9 ? 0 : 1, 'CAN APPLY sid=' + sid);
    n = mk(sid, true);     abort(n, sid); eq(n.last().status, sid === 9 ? 0 : 1, 'CAN ABORT sid=' + sid);
  }
  let s = mk(0, false); end(s, 0);   eq(s.last().status, 0, 'UART END   with sid 0 still accepted (V2.56)');
  s = mk(0, false);     apply(s, 0); eq(s.last().status, 0, 'UART APPLY with sid 0 still accepted');
  s = mk(0, false);     abort(s, 0); eq(s.last().status, 0, 'UART ABORT with sid 0 still accepted');
  s = mk(8, false);     end(s, 8);   eq(s.last().status, 1, 'UART END with a WRONG nonzero sid is refused');
}
{
  const n = node(500); openSession(n, 4); begin(n);
  check(n.xferCan === true, 'a CAN BEGIN marks the transfer as CAN-originated');
  data(n, 0, false);
  n.now += 5001; tick(n);
  eq(n.store.open, false, 'expiry aborts the CAN transfer it owned');
  check(n.acks.some(a => a.detail === 'ABORTED'), 'and the abort is recorded');
  n.clear(); data(n, 1, false); eq(n.last().detail, NAK_NO_SESSION, 'it cannot continue unauthenticated');
  n.clear(); end(n, 4);         eq(n.last().status, 1, 'and it cannot be committed afterwards');

  const s = node(500); s.srcCan = false; openSession(s, 4); begin(s); data(s, 0, false);
  check(s.xferCan === false, 'a serial BEGIN marks the transfer as serial');
  s.now += 5001; tick(s);
  eq(s.store.open, true, 'expiry leaves a serial transfer open');
}
{
  const n = node(500); openSession(n, 4); begin(n); data(n, 0, false);
  target(n, 5, 2);
  eq(n.store.open, false, 'a newer TARGET clears an abandoned transfer');
  eq(n.last().detail, 'SES_UID', 'and asks for the UID');

/* ================================ Phase 2 tests ================================ */
console.log('Phase 2 - DATA integrity and ACK behaviour');

{
  const n = node(500); openSession(n, 3); begin(n); n.clear();
  for (let i = 0; i < 16; i++) data(n, i, false);
  eq(n.count(), 1, 'a clean 16-frame run produces exactly one periodic ack');
  eq(n.last().status, 0, 'and it is a success ack');
  eq(n.last().detail, 16, 'reporting the authoritative next sequence');
  eq(n.store.uploaded, 96, 'the store really holds 16 frames');
}
{
  const n = node(500); openSession(n, 3); begin(n); n.gapGate = 1;
  data(n, 0, false); data(n, 1, false); n.clear();
  data(n, 3, false);
  eq(n.last().status, 1, 'a gap is refused');
  eq(n.last().detail, 9, 'with the resend marker');
  eq(n.store.uploaded, 12, 'and nothing was appended');
  eq(n.seqExpect, 2, 'expectation still points at the real next frame');
  n.clear(); data(n, 2, false);
  check(n.last() === null || n.last().status === 0, 'the retransmitted frame is accepted');
  eq(n.store.uploaded, 18, 'the stream stays contiguous');
  eq(n.seqExpect, 3, 'expectation follows the store');
}
{
  const n = node(500); openSession(n, 3); begin(n); n.gapGate = 1;
  data(n, 0, false); n.clear(); data(n, 0, false);
  eq(n.last().status, 1, 'duplicate (resumable sender) is not appended');
  eq(n.store.uploaded, 6, 'the store did not grow');
}
{
  const n = node(500); openSession(n, 3); begin(n);
  data(n, 0, false); data(n, 1, false); n.clear(); data(n, 1, false);
  eq(n.last().status, 0, 'duplicate (legacy sender) is answered success');
  eq(n.store.uploaded, 12, 'but not appended twice');
  eq(n.last().detail, 2, 'with the authoritative next sequence');
}
{
  const n = node(500); openSession(n, 3); begin(n);
  data(n, 0, false); n.clear(); data(n, 5, false);
  eq(n.store.uploaded, 12, 'legacy out-of-order frame still stored (V2.13 resync kept)');
  eq(n.seqExpect, 2, 'expectation mirrors the store afterwards');
}
{
  const n = node(500); openSession(n, 3); begin(n);
  for (let i = 0; i < 15; i++) data(n, i, false);
  n.clear(); data(n, 15, true);
  eq(n.count(), 1, 'a failed store produces exactly one answer');
  eq(n.last().status, 1, 'and it is the NAK, never a success ack');
  eq(n.store.uploaded, 90, 'the failed frame was not counted');
}
{
  const n = node(500); openSession(n, 3); begin(n);
  n.store.uploaded = 255 * 6;
  data(n, 255, false);
  eq(n.store.uploaded, 256 * 6, 'frame 255 accepted');
  n.clear(); data(n, 0, false);
  eq(n.store.uploaded, 257 * 6, 'frame 0 accepted after the wrap');
  eq(n.seqExpect, 1, 'expectation wraps to 1');
}

/* ============================ Phase 1/2 audit: transport ownership ============================ */
console.log('Audit - the carrier that opens an upload owns it');

/* 1. CAN BEGIN -> CAN DATA -> CAN END */
{
  const n = node(500); openSession(n, 6); begin(n);
  data(n, 0, false); n.clear(); end(n, 6);
  eq(n.last().status, 0, '1 CAN BEGIN -> CAN DATA -> CAN END permitted');
  eq(n.xferOn, 0, '1 the transfer is released by END');
}
/* 2. UART BEGIN -> UART DATA -> UART END (legacy) */
{
  const n = node(500); openSession(n, 6); n.srcCan = false;
  begin(n); data(n, 0, false); n.clear(); end(n, 0);
  eq(n.last().status, 0, '2 UART BEGIN -> UART DATA -> UART END keeps the legacy path');
}
/* 3. CAN BEGIN -> UART DATA */
{
  const n = node(500); openSession(n, 6); begin(n); data(n, 0, false);
  const before = n.store.uploaded;
  n.srcCan = false; n.clear(); data(n, 1, false);
  eq(n.last().status, 1, '3 CAN BEGIN -> UART DATA rejected');
  eq(n.store.uploaded, before, '3 and the store did not grow');
}
/* 4. CAN BEGIN -> UART END with zero session id */
{
  const n = node(500); openSession(n, 6); begin(n); data(n, 0, false);
  n.srcCan = false; n.clear(); end(n, 0);
  eq(n.last().status, 1, '4 CAN BEGIN -> UART END (sid 0) rejected');
  eq(n.store.open, true, '4 the CAN transfer is still open (not committed)');
}
/* 5. CAN BEGIN -> UART ABORT */
{
  const n = node(500); openSession(n, 6); begin(n); data(n, 0, false);
  n.srcCan = false; n.clear(); abort(n, 0);
  eq(n.last().status, 1, '5 CAN BEGIN -> UART ABORT rejected');
  eq(n.store.open, true, '5 the CAN transfer survived the foreign abort');
}
/* 6. UART BEGIN -> CAN DATA */
{
  const n = node(500); openSession(n, 6); n.srcCan = false;
  begin(n); data(n, 0, false);
  const before = n.store.uploaded;
  n.srcCan = true; n.clear(); data(n, 1, false);
  eq(n.last().status, 1, '6 UART BEGIN -> CAN DATA rejected even with a live CAN session');
  eq(n.store.uploaded, before, '6 and the store did not grow');
}
/* 7. UART BEGIN -> CAN END */
{
  const n = node(500); openSession(n, 6); n.srcCan = false;
  begin(n); data(n, 0, false);
  n.srcCan = true; n.clear(); end(n, 6);
  eq(n.last().status, 1, '7 UART BEGIN -> CAN END rejected');
  eq(n.store.open, true, '7 the UART transfer is still open');
}
/* 7b. UART BEGIN -> CAN ARM (policy, not data) */
{
  const n = node(500); openSession(n, 6); n.srcCan = false;
  begin(n); data(n, 0, false);
  n.srcCan = true; n.clear(); arm(n);
  eq(n.last().status, 1, '7b UART BEGIN -> CAN ARM rejected');
  eq(n.gapGate, 0, '7b and the serial transfer did not become resumable-gated');
}
/* 8. an expired CAN session aborts its transfer before any carrier can commit it */
{
  const n = node(500); openSession(n, 6); begin(n); data(n, 0, false);
  n.now += 5001; tick(n);
  n.srcCan = false; n.clear(); end(n, 0);
  eq(n.last().status, 1, '8 after expiry neither carrier can commit the CAN transfer');
  eq(n.store.open, false, '8 the store was closed by the expiry');
}
/* 9. a new TARGET leaves no owner behind */
{
  const n = node(500); openSession(n, 6); begin(n); data(n, 0, false);
  target(n, 7, 2);
  eq(n.xferOn, 0, '9 TARGET releases the abandoned transfer');
  eq(n.xferCan, 0, '9 and clears its owner');
  n.srcCan = false; n.clear(); data(n, 0, false);
  eq(n.last().status, 1, '9 no carrier can continue the pre-empted transfer');
}

/* ============================ Phase 3: ownership edge cases ============================ */
console.log('Phase 3 - ARM/BEGIN state, quiet time');

/* ARM with no transfer open must not arm anything */
{
  const n = node(500); n.clear(); arm(n);
  eq(n.last().status, 1, '3a ARM with no transfer open is refused');
  eq(n.gapGate, 0, '3a and the gap gate stays off');
}
/* ARM on an open transfer of the owner's carrier still works */
{
  const n = node(500); openSession(n, 5); begin(n); n.clear(); arm(n);
  eq(n.last().status, 0, '3b ARM on the owner carrier is accepted');
  eq(n.gapGate, 1, '3b and it arms the gate');
}
/* BEGIN cannot take over another carrier's open transfer */
{
  const n = node(500); openSession(n, 5); n.srcCan = false; begin(n); data(n, 0, false);
  n.srcCan = true; n.clear(); begin(n);
  eq(n.last().status, 1, '3c CAN BEGIN cannot replace an open UART transfer');
  eq(n.xferCan, false, '3c the UART carrier still owns it');
  eq(n.store.open, true, '3c and the transfer was not aborted');
}
/* the owner may restart its own object */
{
  const n = node(500); openSession(n, 5); begin(n); data(n, 0, false);
  n.clear(); begin(n);
  eq(n.last().status, 0, '3d the owner may BEGIN again (restart of its own object)');
}

/* quiet-time: PROTO_QuietAll() transcribed (unsigned subtraction, wrap-safe) */
function quietAll(now, lastSerial, canSeen, lastCan, ms) {
  if (((now - lastSerial) >>> 0) <= ms) return 0;
  if (canSeen && ((now - lastCan) >>> 0) <= ms) return 0;
  return 1;
}
eq(quietAll(10000, 9900, false, 0, 1500), 0, '4a serial-only traffic is never quiet');
eq(quietAll(10000, 1000, true, 9500, 1500), 0, '4b CAN-only traffic is never quiet');
eq(quietAll(10000, 9900, true, 9900, 1500), 0, '4c mixed recent traffic is never quiet');
eq(quietAll(10000, 1000, true, 1000, 1500), 1, '4d both stale -> quiet');
eq(quietAll(10000, 1000, true, 9000, 1500), 0, '4e serial stale but CAN fresh -> not quiet');
eq(quietAll(10000, 9000, true, 1000, 1500), 0, '4f CAN stale but serial fresh -> not quiet');
eq(quietAll(10000, 8500, true, 1000, 1500), 0, '4g boundary: elapsed == ms -> still ACTIVE (not quiet)');
eq(quietAll(10000, 8499, true, 1000, 1500), 1, '4h boundary: elapsed == ms+1 -> quiet');
eq(quietAll(10000, 1000, false, 0, 1500), 1, '4i s_canSeen=0 must not count as CAN activity');
/* wraparound: msTimer is 32-bit and wraps after ~49 days */
eq(quietAll(0x00000100, 0xFFFFFF00, false, 0, 1500), 0, '4j wrap: 512 ms elapsed across 0xFFFFFFFF');
eq(quietAll(0x00000100, 0xFFFFF000, false, 0, 1500), 1, '4k wrap: 4352 ms elapsed across 0xFFFFFFFF');
eq(quietAll(0x00000100, 0xFFFFFF00, true, 0xFFFFFF80, 1500), 0, '4l wrap: CAN timestamp wraps too');

/* ============================ Phase 3.2: two corrections ============================ */
console.log('Phase 3.2 - STORE_Begin failure ownership, READ range validation');

/* 5a. UART BEGIN -> STORE_Begin failure -> the CAN carrier can BEGIN afterwards */
{
  const n = node(500); openSession(n, 6); n.srcCan = false;
  begin(n);
  data(n, 0, false, true);                    /* first DATA: STORE_Begin refuses */
  eq(n.last().status, 1, '5a the failure NAK is preserved');
  eq(n.xferOn, 0, '5a no transfer is left open');
  eq(n.store.open, false, '5a and nothing was opened in the store');

  n.srcCan = true; n.clear(); begin(n);
  eq(n.last().status, 0, '5a CAN can subsequently BEGIN (the UART owner was released)');
  eq(n.xferCan, true, '5a and the CAN carrier owns it now');
}
/* 5b. CAN BEGIN -> STORE_Begin failure -> no stale CAN ownership remains */
{
  const n = node(500); openSession(n, 6); begin(n);
  data(n, 0, false, true);
  eq(n.xferOn, 0, '5b no stale ownership after the failure');
  eq(n.xferCan, 0, '5b the owner is cleared');
  eq(n.gapGate, 0, '5b the gap gate is off (a transfer that never opened is not resume-gated)');
  eq(n.dataCount, 0, '5b the progress counter is reset');
}
/* 5c. a subsequent valid BEGIN/DATA sequence succeeds */
{
  const n = node(500); openSession(n, 6); begin(n);
  data(n, 0, false, true);
  n.clear(); begin(n); data(n, 0, false); data(n, 1, false);
  eq(n.store.uploaded, 12, '5c a later BEGIN + DATA works and stores');
  eq(n.xferOn, 1, '5c and owns the transfer again');
}

/* 6. READ range validation, transcribed from OP_READ (V3.3.2) */
function readOk(olen, off, len) {
  if (olen === 0) return false;                       /* missing or empty: indistinguishable */
  if (off > olen) return false;
  if (off === olen && len !== 0) return false;
  if (len !== 0 && len > olen - off) return false;
  return true;
}
eq(readOk(0, 0, 1), false, '6a missing/empty object is refused');
eq(readOk(0, 0, 0), false, '6b ... even for a zero-length request');
eq(readOk(100, 0, 0), true, '6c zero-length read at offset 0 is accepted (ack only)');
eq(readOk(100, 0, 100), true, '6d whole object');
eq(readOk(100, 0, 101), false, '6e one byte past the end is refused, not clamped');
eq(readOk(100, 99, 1), true, '6f last byte');
eq(readOk(100, 100, 0), true, '6g zero-length read exactly at the end is accepted');
eq(readOk(100, 100, 1), false, '6h a read AT the end is refused');
eq(readOk(100, 101, 0), false, '6i offset beyond the end is refused, even with len 0');
eq(readOk(100, 101, 1), false, '6j offset beyond the end is refused');
eq(readOk(65535, 0, 65535), true, '6k maximum 16-bit length over a full object');
eq(readOk(65535, 1, 65535), false, '6l maximum length one byte too far');
eq(readOk(0x100000, 0xFFFFFF, 0), false, '6m max 24-bit offset past the object is refused');
eq(readOk(0x100000, 0xFFFFF, 1), true, '6n 24-bit offset inside a large object is accepted');

console.log('\n' + checks + ' checks, ' + failures + ' failure(s)');
process.exit(failures ? 1 : 0);

}
