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
/* V4.2: the two constants of proto.c (DATA_ACK_EVERY / DATA_NAK_EVERY) - both 64 there, both 64 here. */
const DATA_ACK_EVERY = 64, DATA_NAK_EVERY = 64;

/* V4.3: the opcodes (proto.h) and the identity block a status 0 / 1 / 0x8B answer carries:
 *   d2 = the answered opcode, d3 = floor_base, d4..d7 = UID tag LE (here the constants MYFLOOR/MYTAG).
 * Status 2 (IDENT), 3 (READ data) and 5 (PROGRESS) do NOT carry it (status 5 keeps d7 = 0). */
const OP_PING = 0x01, OP_BEGIN = 0x02, OP_DATA = 0x03, OP_END = 0x04, OP_APPLY = 0x05,
      OP_READ = 0x06, OP_ABORT = 0x07, OP_BEGIN2 = 0x08, OP_PROGRESS = 0x09, OP_ARM = 0x0A,
      OP_TARGET = 0x0B, OP_UID_LO = 0x0C, OP_UID_HI = 0x0D;
const MYTAG = 0x44332211, MYFLOOR = 5;

function node(rate) {
  return {
    now: 1000, rate: rate === undefined ? 500 : rate, srcCan: true,
    ses: { state: SES_NONE, id: 0, netAllow: 0, deadline: 0, opDone: 0 },
    lastGen: 0, gen: 0,
    xferCan: 0, xferOn: 0, pendOn: 0, gapGate: 0, dataCount: 0, dataNak: 0, seqExpect: 0,
    store: { open: false, busy: false, uploaded: 0, capacity: 1e9 },
    acks: [],
    ask(op, d) { this.acks.push({ status: 0, detail: d, op: op, floor: MYFLOOR, tag: MYTAG }); },
    nak(op, d) { this.acks.push({ status: 1, detail: d, op: op, floor: MYFLOOR, tag: MYTAG }); },
    sesA(op, d) { this.acks.push({ status: 0x8B, detail: d, op: op, floor: MYFLOOR, tag: MYTAG }); },
    clear() { this.acks = []; },
    last() { return this.acks.length ? this.acks[this.acks.length - 1] : null; },
    count() { return this.acks.length; }
  };
}
/* V4.2: proto.c data_nak_due() - 1 on the first refused frame, then once per DATA_NAK_EVERY refusals. */
function nakDue(n) {
  const due = (n.dataNak === 0);
  if (++n.dataNak >= DATA_NAK_EVERY) n.dataNak = 0;
  return due;
}

/* ---- predicates, transcribed from proto.c ---- */
function netOk(n) { return !n.srcCan || n.rate === CAN_PROG_KBPS; }
function alive(n) { return n.ses.state === SES_OPEN && n.now <= n.ses.deadline; }
/* V3.3 AUDIT: the carrier that opened the upload owns it until END or ABORT. */
function ownerOk(n) { return !n.xferOn || (!!n.srcCan === !!n.xferCan); }
function drop(n) { n.ses.state = SES_NONE; n.ses.netAllow = 0; n.ses.id = 0; n.ses.opDone = 0; }
function tick(n) {
  if (n.ses.state !== SES_OPEN) return;
  if (n.now <= n.ses.deadline) return;
  if (n.xferOn && n.xferCan) {
    n.store.open = false; n.pendOn = 0;
    n.acks.push({ status: 1, detail: 'ABORTED' });
  }
  n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.dataNak = 0;
  /* V4.3 §4.2.1: an expiry does NOT clear gapGate (nor do END and ABORT). It is cleared only by
     OP_BEGIN, OP_BEGIN2, a failed STORE_Begin and the E1 hand-over - and it cannot be read until an
     upload is open, which only BEGIN / BEGIN2 can do, both of which clear it first. */
  drop(n);
}

/* ---- frames ---- */
/* V4.3 E1: a TARGET for ANOTHER tag (tag !== MYTAG, CAN only) drops this node's session and its
   CAN-owned transfer, but only when the frame is valid: right rate, sid != 0, newer generation.
   s_lastGen is never touched by a foreign TARGET (it records what THIS node persisted). Silent. */
function foreignDrop(n) {
  if (n.xferOn && n.xferCan) { n.store.open = false; n.acks.push({ status: 1, detail: 'ABORTED' }); }
  n.pendOn = 0; n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.dataNak = 0;
  n.seqExpect = 0; n.gapGate = 0; drop(n);
}
function target(n, sid, gen, tag) {
  if (tag !== undefined && tag !== MYTAG) {
    if (n.srcCan && netOk(n) && sid !== 0 && gen !== 0 && gen > n.lastGen) foreignDrop(n);
    return;
  }
  if (n.srcCan && n.rate !== CAN_PROG_KBPS) { n.sesA(OP_TARGET, 'SES_NET'); return; }
  if (sid === 0) { n.sesA(OP_TARGET, 'SES_BAD_ID'); return; }
  if (gen <= n.lastGen) { n.sesA(OP_TARGET, 'SES_STALE_GEN'); return; }
  if (n.pendOn || n.store.open) { n.store.open = false; n.pendOn = 0; }
  n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.dataNak = 0;     /* V3.3 AUDIT: no owner survives the pre-emption */
  n.ses.id = sid; n.gen = gen; n.ses.state = SES_NONE; n.ses.opDone = 0;
  n.ses.netAllow = netOk(n) ? 1 : 0; n.ses.deadline = n.now + 5000;
  n.sesA(OP_TARGET, 'SES_UID');
}
/* half = the UID half that arrived (OP_UID_LO / OP_UID_HI); defaults to HI so older calls keep working */
function uidConfirm(n, matches, half) {
  const op = half === undefined ? OP_UID_HI : half;
  if (n.ses.state !== SES_NONE) return;
  if (n.now > n.ses.deadline) return;
  if (!netOk(n) || !n.ses.netAllow) { drop(n); n.sesA(op, 'SES_NET'); return; }
  if (!matches) { drop(n); n.sesA(op, 'SES_UID_BAD'); return; }
  n.ses.state = SES_PENDING; n.ses.deadline = n.now + 5000;
  n.ses.opDone = op;                               /* V4.3: the completing half, for service() */
}
function service(n, persistOk) {
  const op = n.ses.opDone;                         /* V4.3: read before any drop() clears it */
  if (n.ses.state !== SES_PENDING) return;
  if (n.now > n.ses.deadline) { drop(n); return; }
  if (!n.ses.netAllow) { drop(n); n.sesA(op, 'SES_NET'); return; }
  if (!persistOk) { drop(n); n.sesA(op, 'SES_GEN_FAIL'); return; }
  n.lastGen = n.gen; n.ses.state = SES_OPEN; n.ses.deadline = n.now + 5000;
  n.sesA(op, 'SES_ACCEPT');
}
function begin(n) {
  if (n.srcCan && !alive(n)) return;                  /* V4.3 S1: silent on CAN without a session */
  if (!alive(n)) { n.nak(OP_BEGIN, NAK_NO_SESSION); return; }   /* serial only */
  if (n.xferOn && !ownerOk(n)) { n.nak(OP_BEGIN, 7); return; }  /* V3.3: no cross-carrier takeover */
  if (n.srcCan) n.ses.deadline = n.now + 5000;
  n.xferCan = n.srcCan; n.xferOn = 1; n.pendOn = 1;
  n.gapGate = 0; n.dataCount = 0; n.dataNak = 0; n.seqExpect = 0;
  n.store.open = false; n.ask(OP_BEGIN, 0);
}
/* V4.3: OP_BEGIN2 (the 32-bit length form) starts from a known gate state too */
function begin2(n) {
  if (n.srcCan && !alive(n)) return;
  if (!alive(n)) { n.nak(OP_BEGIN2, NAK_NO_SESSION); return; }
  if (n.xferOn && !ownerOk(n)) { n.nak(OP_BEGIN2, 7); return; }
  if (n.srcCan) n.ses.deadline = n.now + 5000;
  n.xferCan = n.srcCan; n.xferOn = 1; n.pendOn = 1;
  n.gapGate = 0; n.dataCount = 0; n.dataNak = 0; n.seqExpect = 0;
  n.store.open = false; n.ask(OP_BEGIN2, 0);
}
function want(n) { return (Math.floor(n.store.uploaded / 6) & 0xFF); }
function data(n, seq, storeFails, beginFails) {
  /* V4.3 S1: a CAN DATA frame with no live session is SILENT (it used to be NAK 10, rate-limited by
     data_nak_due). The remaining PERSISTENT refusals are still rate-limited for CAN (V4.2). */
  if (n.srcCan && !alive(n)) return;
  if (!ownerOk(n)) { if (!n.srcCan || nakDue(n)) n.nak(OP_DATA, 7); return; }
  if (n.pendOn) {
    n.pendOn = 0;
    if (beginFails) {                 /* V3.3.2: STORE_Begin refused the object - no transfer exists */
      n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.dataNak = 0; n.gapGate = 0; n.seqExpect = 0;
      n.nak(OP_DATA, 5); return;
    }
    n.store.open = true; n.store.busy = true;
  }
  if (!n.store.open) { if (!n.srcCan || nakDue(n)) n.nak(OP_DATA, 7); return; }

  const w = want(n);
  if (seq !== w) {
    if (n.gapGate) { n.nak(OP_DATA, 9); return; }
    if (n.store.uploaded !== 0 && seq === ((w - 1) & 0xFF)) { n.ask(OP_DATA, w); return; }
  }
  if (n.ses.state === SES_OPEN) n.ses.deadline = n.now + 5000;

  if (storeFails || n.store.uploaded + 6 > n.store.capacity) {
    n.store.open = false; n.nak(OP_DATA, storeFails || 5); return;
  }
  n.store.uploaded += 6;
  n.seqExpect = want(n);
  n.dataNak = 0;                                   /* V4.2: a healthy stream resets the refusal count */
  n.dataCount++;
  if (n.dataCount >= DATA_ACK_EVERY) { n.dataCount = 0; n.ask(OP_DATA, n.seqExpect); }
}
function end(n, sid) {
  if (n.srcCan && !alive(n)) return;               /* V4.3 S1: silent on CAN without a session */
  if (!ownerOk(n)) { n.nak(OP_END, 7); return; }
  if (n.srcCan) {
    if (sid === 0 || sid !== n.ses.id) { n.nak(OP_END, NAK_BAD_SESSION); return; }
  } else if (sid !== 0 && sid !== n.ses.id) { n.nak(OP_END, NAK_BAD_SESSION); return; }
  if (n.ses.state === SES_OPEN) n.ses.deadline = n.now + 5000;
  if (!n.store.open) { n.nak(OP_END, 7); return; }  /* C: STORE_End() fails with no transfer open */
  n.store.open = false; n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.dataNak = 0; n.ask(OP_END, 0);
}
function apply(n, sid) {
  if (n.srcCan && !alive(n)) return;               /* V4.3 S1 */
  if (n.srcCan) {
    if (sid === 0 || sid !== n.ses.id) { n.nak(OP_APPLY, NAK_BAD_SESSION); return; }
  } else if (sid !== 0 && sid !== n.ses.id) { n.nak(OP_APPLY, NAK_BAD_SESSION); return; }
  n.ask(OP_APPLY, 0);
}
function abort(n, sid) {
  if (n.srcCan && !alive(n)) return;               /* V4.3 S1 */
  if (!ownerOk(n)) { n.nak(OP_ABORT, 7); return; }
  if (n.srcCan) {
    if (sid === 0 || sid !== n.ses.id) { n.nak(OP_ABORT, NAK_BAD_SESSION); return; }
  } else if (sid !== 0 && sid !== n.ses.id) { n.nak(OP_ABORT, NAK_BAD_SESSION); return; }
  n.store.open = false; n.pendOn = 0; n.xferOn = 0; n.xferCan = 0; n.dataCount = 0; n.dataNak = 0; n.ask(OP_ABORT, 0);
}
function arm(n) {
  if (n.srcCan && !alive(n)) return;               /* V4.3 S1 */
  if (!n.xferOn || !ownerOk(n)) { n.nak(OP_ARM, 7); return; }   /* V3.3: ARM needs an OPEN transfer */
  n.gapGate = 1; n.seqExpect = 0; n.ask(OP_ARM, 0);
}
/* V4.3: PING carries an optional target tag in d1..d4 (0 = broadcast: every node answers, as before).
   CAN only: a non-zero tag that is not mine -> silent. The answer is the anonymous IDENT (status 2). */
function ping(n, tag) {
  if (n.srcCan && tag !== undefined && tag !== 0 && tag !== MYTAG) return null;
  const p = { status: 2, detail: 0 };
  n.acks.push(p);
  return p;
}
/* V4.3 §4.2.1: PROGRESS on CAN is answered only while a session is alive, and a targeted one only by
   its tag; the UART / Mini-USB carriers are unchanged. The status-5 payload is unchanged - uploaded
   LE (d2..d5), open (d6), d7 = 0 - and carries NO identity block. Read-only for the upload itself. */
function progress(n, tag) {
  if (n.srcCan) {
    if (!alive(n)) return null;
    if (tag !== undefined && tag !== 0 && tag !== MYTAG) return null;
  }
  if (n.store.open) n.gapGate = 1;                 /* the V2.56 gate is armed only while a transfer is open */
  const p = { status: 5, detail: 0, uploaded: n.store.open ? n.store.uploaded : 0,
              open: n.store.open ? 1 : 0, d7: 0 };
  n.acks.push(p);
  return p;
}
/* V4.3: an ID_UP frame is ALWAYS eight bytes; any other DLC is refused before a payload byte is read */
function dlcOk(dlc) { return dlc === 8; }
function openSession(n, sid, gen) {
  target(n, sid, gen === undefined ? 1 : gen); uidConfirm(n, true); service(n, true); n.clear();
}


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

  /* V4.3 S1: on CAN a node without a live session answers NOTHING to these opcodes - the NAK 10 /
     NAK 11 it used to send collided with the addressed node's ACK on 0x2A1 and destroyed both. */
  const before = n.store.uploaded;
  data(n, 0, false);
  check((n.store.uploaded === before + 6) === (st === 'open'), 'DATA with session=' + st);
  if (st !== 'open') eq(n.count(), 0, '  V4.3 S1: DATA is silent (' + st + ')');

  n.clear(); end(n, st === 'none' ? 0 : 9);
  if (st === 'open') eq(n.last().status, 0, 'END with session=open');
  else eq(n.count(), 0, 'V4.3 S1: END is silent with session=' + st);
  n.clear(); apply(n, st === 'none' ? 0 : 9);
  if (st === 'open') eq(n.last().status, 0, 'APPLY with session=open');
  else eq(n.count(), 0, 'V4.3 S1: APPLY is silent with session=' + st);
  n.clear(); abort(n, st === 'none' ? 0 : 9);
  if (st === 'open') eq(n.last().status, 0, 'ABORT with session=open');
  else eq(n.count(), 0, 'V4.3 S1: ABORT is silent with session=' + st);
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
  n.clear(); data(n, 1, false); eq(n.count(), 0, 'V4.3 S1: it cannot continue unauthenticated - and is silent');
  n.clear(); end(n, 4);         eq(n.count(), 0, 'V4.3 S1: and it cannot be committed afterwards - silent');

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
  /* V4.2: the periodic progress ack is every 64 accepted frames again (DATA_ACK_EVERY; it was 16
     since V2.49). The last 16-frame block must produce NO ack of its own: 63 frames = 0 answers. */
  const n = node(500); openSession(n, 3); begin(n); n.clear();
  for (let i = 0; i < 63; i++) data(n, i, false);
  eq(n.count(), 0, '63 frames - no periodic ack yet (interval is 64, not 16)');
  data(n, 63, false);
  eq(n.count(), 1, 'a clean 64-frame run produces exactly one periodic ack');
  eq(n.last().status, 0, 'and it is a success ack');
  eq(n.last().detail, 64, 'reporting the authoritative next sequence');
  eq(n.store.uploaded, 384, 'the store really holds 64 frames');
  n.clear();
  for (let i = 64; i < 128; i++) data(n, i, false);
  eq(n.count(), 1, 'frames 64..127 produce exactly one more ack');
  eq(n.last().detail, 128, 'detail is the next sequence mod 256 (128) - it is 0 again at frame 256');
}

/* ======================= V4.2: persistent-refusal rate limit (data_nak_due) ======================= */
console.log('V4.2 - a refused stream is answered once, then once per DATA_NAK_EVERY');
{
  /* V4.3 S1: a dead session is no longer answered AT ALL (was: one NAK 10, then one per 64 frames) */
  const n = node(500); openSession(n, 3); begin(n); data(n, 0, false);
  n.now += 5001; tick(n);
  n.clear();
  for (let i = 0; i < 130; i++) data(n, 1, false);
  eq(n.count(), 0, 'V4.3 S1: 130 frames into a dead session -> total silence');
}
{
  /* the store is closed (STORE_Begin refused the object): the opening failure answers at once,
     then the stream is throttled */
  const n = node(500); openSession(n, 3); begin(n); n.clear();
  data(n, 0, false, true);
  eq(n.last().detail, 5, 'the STORE_Begin failure is answered immediately');
  n.clear();
  for (let i = 0; i < 10; i++) data(n, 1, false);
  eq(n.count(), 1, '10 frames into the closed transfer -> one NAK 7, not ten');
  eq(n.last().detail, 7, 'and it is the not-open NAK');
}
{
  /* a new BEGIN resets the count: its first refused frame is answered at once again */
  const n = node(500); openSession(n, 3); begin(n); n.clear();
  data(n, 0, false, true);                       /* object refused -> closed */
  for (let i = 0; i < 3; i++) data(n, 1, false); /* 1 NAK, 2 silent; counter now 3 */
  n.clear();
  begin(n);                                      /* resets the refusal count */
  data(n, 1, false, true);                       /* fails at once -> NAK 5 (not rate-limited) */
  eq(n.last().detail, 5, 'BEGIN reset: the next object fails with its own NAK');
  n.clear();
  data(n, 1, false);                             /* closed again */
  eq(n.count(), 1, 'and the following stream is refused once again, immediately');
}
{
  /* the serial carriers keep the old per-frame answer (proto.c: !s_srcCan || data_nak_due()) */
  const n = node(500); n.srcCan = false; n.clear();
  for (let i = 0; i < 10; i++) data(n, 0, false);
  eq(n.count(), 10, 'UART: every refused frame is still answered');
  eq(n.last().detail, 7, 'with NAK 7 (no transfer open)');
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
  const n = node(500); openSession(n, 5); n.clear(); arm(n);
  eq(n.last().status, 1, '3a ARM with no transfer open is refused');
  eq(n.gapGate, 0, '3a and the gap gate stays off');

  const c = node(500); c.clear(); arm(c);
  eq(c.count(), 0, 'V4.3 S1: ARM without a session is silent on CAN');
  eq(c.gapGate, 0, 'and the gap gate stays off there too');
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

/* ================================ V4.3 section ================================ */
console.log('V4.3 - identity block, S1 silence, targeted PING/PROGRESS, E1 hand-over');

/* the identity block: answered opcode, floor and tag on every status 0 / 1 / 0x8B answer */
{
  const n = node(500);
  target(n, 9, 1);
  eq(n.last().op, OP_TARGET, 'V4.3: the 0x8B TARGET answer names OP_TARGET (0x0B)');
  uidConfirm(n, true); service(n, true);                 /* the HI half completes the pair */
  eq(n.last().op, OP_UID_HI, 'V4.3: SES_ACCEPT names the completing half (0x0D)');
  eq(n.last().floor, MYFLOOR, 'V4.3: d3 is the floor');
  eq(n.last().tag, MYTAG, 'V4.3: d4..d7 is the UID tag');
  n.clear(); begin(n);
  eq(n.last().op, OP_BEGIN, 'V4.3: the BEGIN ack names OP_BEGIN');
  n.clear(); data(n, 0, false);
  eq(n.count(), 0, 'V4.3: DATA 0 is answered nothing');
  n.clear(); end(n, 9);
  eq(n.last().op, OP_END, 'V4.3: the END ack names OP_END');
  n.clear(); apply(n, 9);
  eq(n.last().op, OP_APPLY, 'V4.3: the APPLY ack names OP_APPLY');
  n.clear(); abort(n, 9);
  eq(n.last().op, OP_ABORT, 'V4.3: the ABORT ack names OP_ABORT');

  const m = node(500);
  target(m, 9, 1); uidConfirm(m, true, OP_UID_LO); service(m, true);   /* the LO half completed */
  eq(m.last().op, OP_UID_LO, 'V4.3: the completing half is 0x0C when LO was second');
}
{
  const n = node(500); openSession(n, 3, 1); begin(n); n.clear();
  for (let i = 0; i < 64; i++) data(n, i, false);
  eq(n.last().op, OP_DATA, 'V4.3: the periodic DATA ack names OP_DATA');
  eq(n.last().detail, 64, 'V4.3: and its detail is unchanged');
  n.clear(); data(n, 63, false);
  eq(n.last().op, OP_DATA, 'V4.3: the duplicate ack names OP_DATA too');
}

/* S1: silence without a session, for every upload opcode */
{
  const n = node(500); n.clear();
  begin(n);          eq(n.count(), 0, 'S1 BEGIN silent');
  begin2(n);         eq(n.count(), 0, 'S1 BEGIN2 silent');
  data(n, 0, false); eq(n.count(), 0, 'S1 DATA silent');
  end(n, 1);         eq(n.count(), 0, 'S1 END silent');
  apply(n, 1);       eq(n.count(), 0, 'S1 APPLY silent');
  abort(n, 1);       eq(n.count(), 0, 'S1 ABORT silent');
  arm(n);            eq(n.count(), 0, 'S1 ARM silent');

  const s = node(500); s.srcCan = false; s.clear();
  begin(s);
  eq(s.last().op, OP_BEGIN, 'serial BEGIN without a session still answers (with the identity block)');
  eq(s.last().detail, NAK_NO_SESSION, '... with NAK 10, unchanged');
}

/* targeted PING */
{
  const n = node(500); n.clear();
  check(ping(n, 0) !== null, 'broadcast PING (tag 0) answers');
  check(ping(n, MYTAG) !== null, 'targeted PING (my tag) answers');
  check(ping(n, 0x11223344) === null, 'targeted PING (another tag) is silent');
  eq(n.last().status, 2, 'the answer is IDENT (status 2)');
  eq(n.last().op, undefined, 'IDENT carries no identity block');
  const s = node(500); s.srcCan = false;
  check(ping(s, 0x11223344) !== null, 'serial PING ignores the tag (CAN-only rule)');
}

/* PROGRESS: session gate, target gate, unchanged payload, read-only storage */
{
  const n = node(500); n.clear();
  check(progress(n, 0) === null, 'no session: broadcast PROGRESS silent');
  check(progress(n, MYTAG) === null, 'no session: targeted PROGRESS silent');
  openSession(n, 4, 1);
  const p = progress(n, 0);
  check(p !== null, 'live session: broadcast PROGRESS answered');
  eq(p.status, 5, 'status 5');
  eq(p.uploaded, 0, 'uploaded 0');
  eq(p.open, 0, 'open 0');
  eq(p.d7, 0, 'd7 = 0');
  eq(p.op, undefined, 'status 5 carries no identity block');
  check(progress(n, MYTAG) !== null, 'live session: targeted PROGRESS answered');
  check(progress(n, 0x11223344) === null, 'live session: foreign-tag PROGRESS silent');

  begin(n); data(n, 0, false); data(n, 1, false);
  const before = n.store.uploaded;
  const q = progress(n, MYTAG);
  eq(q.uploaded, before, 'PROGRESS reports the exact uploaded count');
  eq(q.open, 1, 'open = 1 while the upload is open');
  eq(q.d7, 0, 'd7 stays 0');
  eq(n.store.uploaded, before, 'PROGRESS did not change the storage');
  eq(n.gapGate, 1, 'an open upload arms the gate when PROGRESS is asked');
  n.clear(); data(n, 1, false);
  eq(n.last().detail, 9, 'armed gate: a duplicate is NAK 9');

  const s = node(500); s.srcCan = false; s.clear();
  check(progress(s, 0) !== null, 'serial PROGRESS is answered without a session (unchanged)');
}

/* BEGIN2 clears the gap gate */
{
  const n = node(500); openSession(n, 6, 1);
  begin(n); data(n, 0, false); progress(n, MYTAG);
  eq(n.gapGate, 1, 'the gate is armed by PROGRESS');
  abort(n, 6);
  eq(n.gapGate, 1, 'ABORT leaves the gate armed (as before)');
  begin2(n);
  eq(n.gapGate, 0, 'V4.3: BEGIN2 clears the gap gate');
  data(n, 0, false); n.clear(); data(n, 0, false);
  eq(n.last().status, 0, 'V4.3: the duplicate is an ack again, not NAK 9');
  eq(n.last().detail, 1, 'ack detail = the next sequence');
}

/* the gate's lifecycle (V4.3 §4.2.1): ONLY BEGIN, BEGIN2, a failed STORE_Begin and the E1 hand-over
   clear it. END, ABORT and session expiry leave it as the sender armed it - and a gate that survives
   can never reach the gate test, because that test needs an open upload and an upload is only opened
   by BEGIN / BEGIN2, both of which clear the gate first. */
{
  const n = node(500); openSession(n, 6, 1);
  begin(n); data(n, 0, false); progress(n, MYTAG);
  eq(n.gapGate, 1, 'the gate is armed by PROGRESS in an open transfer');
  n.clear(); end(n, 6);
  eq(n.gapGate, 1, 'END does not clear the gate (spec §4.2.1)');
  n.clear(); abort(n, 6);
  eq(n.gapGate, 1, 'ABORT does not clear the gate (spec §4.2.1)');
  eq(n.store.open, false, 'and the transfer is closed');
}
{
  /* the expiry rule itself: an armed gate REMAINS armed when the session expires */
  const e = node(500); openSession(e, 6, 1);
  begin(e); data(e, 0, false); progress(e, MYTAG);
  eq(e.gapGate, 1, 'the gate is armed before the expiry');
  e.now += 5001; tick(e);
  eq(e.gapGate, 1, 'V4.3: session expiry does NOT clear the gate');
  eq(e.store.open, false, 'the expiry aborted the CAN-owned transfer');
  e.clear(); data(e, 0, false);
  eq(e.count(), 0, 'after the expiry no DATA is answered (no session, no transfer)');

  /* ... and it still cannot do any harm: the next BEGIN clears it before the transfer exists */
  openSession(e, 6, 2);
  eq(e.gapGate, 1, 'the stale gate is still set after the new session (TARGET / UID do not clear it)');
  e.clear(); begin(e);
  eq(e.gapGate, 0, 'the next BEGIN clears it');
  data(e, 0, false);
  eq(e.last().status, 0, 'so the first DATA of the new transfer is an ack, never NAK 9');
  eq(e.last().detail, 1, '... the duplicate ack of frame 0 (6 bytes already stored)');
}
{
  /* BEGIN2 clears it too - arm the gate with ARM, then start a second transfer */
  const b = node(500); openSession(b, 6, 1);
  begin(b); arm(b);                        /* ARM on a fresh transfer, nothing stored yet */
  eq(b.gapGate, 1, 'ARM arms the gate');
  begin2(b);
  eq(b.gapGate, 0, 'V4.3: BEGIN2 clears the gate');
  b.clear(); data(b, 0, false); b.clear(); data(b, 0, false);
  eq(b.last().status, 0, 'after BEGIN2 the duplicate is an ack, not NAK 9');
  eq(b.last().detail, 1, 'ack detail = the next sequence');
}
{
  /* a failed STORE_Begin (the first DATA of an object) still clears the gate */
  const f = node(500); openSession(f, 6, 1);
  begin(f); arm(f);
  eq(f.gapGate, 1, 'ARM arms the gate');
  f.clear(); data(f, 0, false, true);      /* STORE_Begin refuses the object */
  eq(f.gapGate, 0, 'a failed STORE_Begin clears the gate');
}

/* E1: TARGET for another tag */
{
  const n = node(500); openSession(n, 7, 1); begin(n); data(n, 0, false);
  eq(n.store.open, true, 'the upload is open before the hand-over');
  n.clear();
  target(n, 5, 4, 0x11223344);
  check(n.acks.every(a => a.detail === 'ABORTED'),
        'a foreign TARGET is silent (no bus answer, only the internal abort marker)');
  eq(n.store.open, false, 'E1: a valid foreign TARGET aborts the CAN-owned transfer');
  eq(n.ses.state, SES_NONE, 'E1: and drops the session');
  eq(n.lastGen, 1, 'E1: s_lastGen is NOT changed by a foreign TARGET');
}
{
  const n = node(500); openSession(n, 7, 1); begin(n);
  target(n, 5, 1, 0x11223344);              /* equal generation: stale */
  target(n, 5, 0, 0x11223344);              /* gen 0: not usable */
  target(n, 0, 5, 0x11223344);              /* sid 0: reserved */
  eq(n.ses.state, SES_OPEN, 'E1: stale / gen 0 / sid 0 foreign TARGETs drop nothing');
  n.clear(); data(n, 0, false);
  eq(n.store.open, true, 'E1: the transfer still works');
  const r = node(500); openSession(r, 7, 1); r.rate = 250;
  target(r, 5, 4, 0x11223344);
  eq(r.ses.state, SES_OPEN, 'E1: a foreign TARGET at the wrong link rate drops nothing');
  const s = node(500); openSession(s, 7, 1); s.srcCan = false;
  target(s, 5, 4, 0x11223344);
  eq(s.ses.state, SES_OPEN, 'E1: a serial foreign TARGET drops nothing (CAN only)');
}

/* DLC */
{
  check(dlcOk(8) === true, 'DLC 8 is accepted');
  for (let d = 0; d < 8; d++) check(dlcOk(d) === false, 'DLC ' + d + ' is rejected');
  check(dlcOk(12) === false, 'a DLC above 8 is rejected too');
}

console.log('\n' + checks + ' checks, ' + failures + ' failure(s)');
process.exit(failures ? 1 : 0);

}
