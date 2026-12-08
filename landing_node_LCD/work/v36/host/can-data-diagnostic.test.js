/*
 *  can-data-diagnostic.test.js -- offline tests for work/v36/host/can-data-diagnostic.js
 *
 *      node work/v36/host/can-data-diagnostic.test.js        exit 0 = every assertion passed
 *
 *  Pure simulation: a mock monotonic clock and a mock CAN bus. No socket, no serial port, no child
 *  process, no CAN frame leaves this process. The harness actively BOOBY-TRAPS the hardware entry points
 *  (net.connect, net.Socket, child_process.exec/spawn) before the module under test is loaded, so any
 *  attempt to reach hardware fails the run loudly instead of silently passing.
 */
'use strict';

const fs = require('fs');
const path = require('path');
const net = require('net');
const cp = require('child_process');

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail === undefined ? '' : '   [' + String(detail).slice(0, 220) + ']')); }
}

/* ---------------------------------------------------------------- hardware booby-trap ----------------- */
let hardwareTripped = null;
const boom = what => function () { hardwareTripped = what; throw new Error('HARDWARE ACCESS ATTEMPTED: ' + what); };
const origNetConnect = net.connect, origNetCreate = net.createConnection;
const origSockConnect = net.Socket.prototype.connect;
const origExec = cp.exec, origSpawn = cp.spawn, origExecSync = cp.execSync, origSpawnSync = cp.spawnSync;
/* net.Socket itself is NOT replaced: node uses that constructor for piped stdio. The three ways to reach
   the network are trapped instead, which is what a hardware adapter would have to call. */
net.connect = boom('net.connect');
net.createConnection = boom('net.createConnection');
net.Socket.prototype.connect = boom('net.Socket#connect');
cp.exec = boom('child_process.exec');
cp.spawn = boom('child_process.spawn');
cp.execSync = boom('child_process.execSync');
cp.spawnSync = boom('child_process.spawnSync');

const D = require('./can-data-diagnostic.js');

/* ---------------------------------------------------------------- mock clock + bus ------------------- */
const ACK0 = [0, 0, 0, 0, 0, 0, 0, 0];
const nak = d => [1, d, 0, 0, 0, 0, 0, 0];

function makeBus() {
  const clock = { t: 0 };
  const frames = [];
  const tx = [];
  const pending = [];
  const counts = {};
  const rules = [];
  let seq = 0;

  function deliver() {
    pending.sort((a, b) => (a.at - b.at) || (a.n - b.n));
    while (pending.length && pending[0].at <= clock.t) {
      const p = pending.shift();
      frames.push({ seq: ++seq, tMs: p.at, id: p.r.id === undefined ? 0x2A1 : p.r.id,
                    dlc: p.r.dlc === undefined ? p.r.bytes.length : p.r.dlc,
                    bytes: p.r.bytes.slice(0) });
    }
  }
  const bus = {
    clock, tx, rules, frames: () => frames,
    now: () => clock.t,
    sleep(ms) { clock.t += ms; deliver(); },
    send(id, bytes) {
      tx.push({ t: clock.t, id, bytes: bytes.slice(0) });
      const op = bytes[0];
      const kind = (op === 0x02 || op === 0x08) ? 'BEGIN' : op === 0x03 ? 'DATA' : op === 0x04 ? 'END' : ('OP' + op);
      counts[kind] = (counts[kind] || 0) + 1;
      for (const r of rules) {
        if (r.on !== kind && r.on !== '*') continue;
        if (r.nth !== undefined && r.nth !== counts[kind]) continue;
        pending.push({ at: clock.t + (r.delay || 0), r, n: pending.length });
      }
      deliver();
    },
    /* answer the nth send of `kind` after `delay` ms */
    on(kind, nth, delay, bytes, extra) {
      rules.push(Object.assign({ on: kind, nth, delay, bytes }, extra || {}));
      return bus;
    },
    /* inject a frame that is already on the bus (no request involved) */
    inject(bytes, extra) {
      frames.push({ seq: ++seq, tMs: clock.t, id: (extra && extra.id) !== undefined ? extra.id : 0x2A1,
                    dlc: (extra && extra.dlc) !== undefined ? extra.dlc : bytes.length, bytes: bytes.slice(0) });
      return bus;
    },
    count: kind => counts[kind] || 0,
  };
  return bus;
}

const LEN = 1625;                                   /* object #1: FNT1 index 1 */
const OBJ = Buffer.alloc(LEN);
for (let i = 0; i < LEN; i++) OBJ[i] = (i * 31 + 7) & 0xFF;
const FRAMES = Math.ceil(LEN / 6);                  /* 271 */

function run(script, cfg) {
  const bus = makeBus();
  if (script) script(bus);
  const diag = D.createDiagnostic(Object.assign({
    bus, skipSession: true, windowMs: 400, burst: 12,
    object: { kind: 1, index: 1, data: OBJ },
  }, cfg || {}));
  const report = diag.run();
  return { bus, report, diag };
}
const classes = r => r.responses.map(x => x.class);
const bufHex = a => a.map(x => (x & 0xFF).toString(16).padStart(2, '0').toUpperCase()).join(' ');
const has = (r, cls) => r.responses.some(x => x.class === cls);
const dataBoundaries = r => r.boundaries.filter(b => b.kind === 'DATA0' || b.kind === 'BURST' || b.kind === 'TAIL');
const txOps = bus => bus.tx.map(t => t.bytes[0]);

console.log('object: ' + LEN + ' B = ' + FRAMES + ' DATA frames; observation window 400 ms, burst 12\n');

/* ============================================================ 1. normal BEGIN ACK ===================== */
{
  const { bus, report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 5, [0, 16, 0, 0, 0, 0, 0, 0]);   /* the 16-frame progress ack: detail = frame 16 */
    b.on('END', 1, 10, ACK0);
  });
  ok('1 normal BEGIN ACK: BEGIN is accepted', report.begin.ok === true);
  ok('1 normal BEGIN ACK: the ack is recorded as EXPECTED_ACK',
     !!report.begin.ack && report.begin.ack.class === 'EXPECTED_ACK');
  ok('1 normal BEGIN ACK: the progress ack at frame 16 is EXPECTED_ACK, not ambiguous',
     report.responses.some(r => r.class === 'EXPECTED_ACK' && r.reason.indexOf('progress') >= 0));
  ok('1 normal BEGIN ACK: END Acknowledged -> COMMITTED', report.analysis.verdict === 'COMMITTED',
     report.analysis.verdict);
  ok('1 normal BEGIN ACK: all 271 frames were sent', report.sentData === FRAMES, report.sentData);
  ok('1 normal BEGIN ACK: no APPLY opcode was ever emitted', txOps(bus).indexOf(0x05) === -1);
}

/* ============================================================ 2. delayed BEGIN ACK =================== */
{
  const { report } = run(b => { b.on('BEGIN', 1, 350, ACK0); b.on('END', 1, 10, ACK0); });
  ok('2 delayed BEGIN ACK at +350 ms is still inside the 400 ms window', report.begin.ok === true);
}

/* ============================================================ 3. stale ACK before the watermark ====== */
{
  const { report } = run(b => { b.inject(ACK0); });     /* an ACK already on the bus before we asked */
  ok('3 stale ACK: it is reported as STALE_RESPONSE', has(report, 'STALE_RESPONSE'), classes(report).join(','));
  ok('3 stale ACK: it is NOT taken as the BEGIN ack', report.begin.ok === false);
  ok('3 stale ACK: the run is reported BEGIN_UNANSWERED, never success',
     report.analysis.verdict === 'BEGIN_UNANSWERED', report.analysis.verdict);
}

/* ============================================================ 4. first DATA NAK ======================= */
{
  const { bus, report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 10, nak(9)); });
  ok('4 first DATA NAK: exactly one DATA frame was sent', report.sentData === 1, report.sentData);
  ok('4 first DATA NAK: it is recorded as EXPECTED_NAK with detail 9',
     report.analysis.firstNak && report.analysis.firstNak.detail === 9,
     report.analysis.firstNak && report.analysis.firstNak.detail);
  ok('4 first DATA NAK: verdict FIRST_FAILURE_IDENTIFIED', report.analysis.verdict === 'FIRST_FAILURE_IDENTIFIED',
     report.analysis.verdict);
  ok('4 first DATA NAK: the path names STORE_Begin() rc 9',
     /STORE_Begin\(\) rc 9/.test(report.analysis.path.cause), report.analysis.path.cause);
  ok('4 first DATA NAK: no END is sent after a known abort', txOps(bus).indexOf(0x04) === -1,
     txOps(bus).join(','));
}

/* ============================================================ 5. first DATA with no response ========= */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('END', 1, 10, ACK0); });
  ok('5 no first-DATA answer: it is reported, not assumed',
     /NO_RESPONSE/.test(report.analysis.firstDataObservation) &&
     /INCONCLUSIVE/.test(report.analysis.firstDataObservation), report.analysis.firstDataObservation);
  ok('5 no first-DATA answer: the STORE_Begin candidate is POSSIBLE_ANSWER_LOST',
     report.analysis.candidates[0].status === 'POSSIBLE_ANSWER_LOST', report.analysis.candidates[0].status);
  ok('5 no first-DATA answer: a missing response is never counted as an ACK',
     report.responses.filter(r => r.class === 'EXPECTED_ACK')
                     .every(r => r.boundaryKind === 'END' || r.boundaryKind === 'BEGIN'));
}

/* ============================================================ 6. later DATA NAK ======================= */
{
  const { bus, report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 20, 5, nak(6)); });
  ok('6 later DATA NAK: it stops inside the burst that carried frame 20', report.sentData === 25, report.sentData);
  ok('6 later DATA NAK: detail 6 is identified as STORE_Data() rc 6',
     report.analysis.firstNak.detail === 6 && /STORE_Data\(\) rc 6/.test(report.analysis.path.cause),
     report.analysis.path.cause);
  ok('6 later DATA NAK: no END after the abort', txOps(bus).indexOf(0x04) === -1);
}

/* ============================================================ 7. abort -> repeated NAK 7 ============= */
{
  const { bus, report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 30, 5, nak(7)); });
  ok('7 NAK 7 first heard: it is NOT reported as the original cause',
     report.analysis.verdict === 'ABORT_SYMPTOM_ONLY', report.analysis.verdict);
  ok('7 NAK 7 first heard: the path is explicitly not identifiable',
     report.analysis.path.identifiable === false);
  ok('7 NAK 7 first heard: the STORE_Data candidate is only "POSSIBLE"',
     /^POSSIBLE/.test(report.analysis.candidates[1].status), report.analysis.candidates[1].status);
  ok('7 NAK 7 first heard: sending stops (no further bursts, no END)',
     report.sentData === 37 && txOps(bus).indexOf(0x04) === -1, report.sentData);
}

/* ============================================================ 8. delayed DATA response in END window == */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('END', 1, 100, nak(7)); });
  ok('8 late NAK 7 inside the END window: verdict END_REFUSED', report.analysis.verdict === 'END_REFUSED',
     report.analysis.verdict);
  ok('8 late NAK 7 inside the END window: the cause is NOT claimed (rc 7 vs a late DATA NAK 7)',
     report.analysis.path.identifiable === false && /EITHER/.test(report.analysis.path.cause));
}

/* ============================================================ 9. several responses in one window ==== */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 1, 10, nak(9));
    b.on('DATA', 1, 25, nak(9));          /* a duplicate of the same NAK, later in the window */
  });
  const d0 = report.boundaries.find(x => x.kind === 'DATA0');
  ok('9 two answers in one window: both are recorded', d0.responses.length === 2, d0.responses.length);
  ok('9 two answers in one window: both are EXPECTED_NAK',
     d0.responses.every(r => r.class === 'EXPECTED_NAK'));
  ok('9 two answers in one window: they are distinct frames, not one frame counted twice',
     d0.responses[0].seq !== d0.responses[1].seq);
  ok('9 two answers in one window: only one abort happens', report.aborted !== null && report.sentData === 1);
}

/* ============================================================ 10. boundary timing 0/399/400/401 ====== */
{
  for (const delay of [0, 399, 400]) {
    const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, delay, nak(9)); });
    const d0 = report.boundaries.find(x => x.kind === 'DATA0');
    ok('10 NAK at +' + delay + ' ms is inside the window -> EXPECTED_NAK',
       d0.responses[0].class === 'EXPECTED_NAK', d0.responses[0].class);
  }
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 401, nak(9)); });
  const d0 = report.boundaries.find(x => x.kind === 'DATA0');
  ok('10 NAK at +401 ms is NOT in the window -> the boundary reports NO_RESPONSE',
     d0.responses[0].class === 'NO_RESPONSE', d0.responses[0].class);
  ok('10 the +401 ms frame is preserved, and NOT credited to the next burst (AMBIGUOUS_RESPONSE)',
     report.responses.some(r => r.class === 'AMBIGUOUS_RESPONSE' && r.detail === 9),
     classes(report).join(','));
  ok('10 a NAK is still treated as a dead transfer, whichever boundary it belongs to',
     report.aborted !== null, JSON.stringify(report.aborted));
}

/* ============================================================ 11. unrelated 0x2A1 frame ============== */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 5, [2, 0, 1, 6, 3, 0, 0, 0]); });
  ok('11 IDENT on 0x2A1 is UNRELATED_FRAME', report.responses.some(r => r.class === 'UNRELATED_FRAME' &&
     /status 2/.test(r.reason)), classes(report).join(','));
  ok('11 an IDENT cannot satisfy a DATA boundary',
     !report.boundaries.find(x => x.kind === 'DATA0').responses.some(r => r.class === 'EXPECTED_ACK') &&
     report.aborted === null);
}

/* ============================================================ 12. unrelated CAN identifier =========== */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 5, nak(9), { id: 0x7E0 }); });
  ok('12 a frame on 0x7E0 is UNRELATED_FRAME', report.responses.some(r => r.class === 'UNRELATED_FRAME' &&
     /0x7E0/.test(r.reason)), classes(report).join(','));
}

/* ============================================================ 13. malformed DLC ======================= */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 5, nak(9), { dlc: 4 }); });
  ok('13 dlc=4 with 8 bytes is malformed -> UNRELATED_FRAME',
     report.responses.some(r => r.class === 'UNRELATED_FRAME' && /malformed/.test(r.reason)),
     classes(report).join(','));
}

/* ============================================================ 14. malformed response bytes ============ */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 5, [0x77, 1, 2, 3, 4, 5, 6, 7]); });
  ok('14 status 0x77 is AMBIGUOUS_RESPONSE, never an ACK',
     report.responses.some(r => r.class === 'AMBIGUOUS_RESPONSE'), classes(report).join(','));
}

/* ============================================================ 15. duplicate response ================= */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 1, 5, nak(9));
    b.on('DATA', 1, 6, nak(9));
  });
  const naks = report.responses.filter(r => r.class === 'EXPECTED_NAK');
  ok('15 a duplicate NAK is recorded twice (nothing is silently dropped)', naks.length === 2, naks.length);
  ok('15 the duplicate is not re-used as an answer for a later boundary',
     new Set(naks.map(r => r.seq)).size === 2 && report.sentData === 1);
}

/* ============================================================ 16. missing answer at the final boundary = */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); });   /* BEGIN acked, nothing else answers */
  const tail = report.boundaries.find(b => b.kind === 'TAIL');
  ok('16 the final partial burst exists and is observed', !!tail, report.boundaries.length);
  ok('16 its missing answer is recorded as NO_RESPONSE', tail.responses[0].class === 'NO_RESPONSE',
     tail.responses[0].class);
  ok('16 no END answer -> INCONCLUSIVE, never success',
     report.analysis.verdict === 'INCONCLUSIVE_NO_END_ANSWER', report.analysis.verdict);
}

/* ============================================================ 17. END answer after delayed DATA acks == */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('END', 1, 50, nak(7));            /* a late DATA NAK from the unsampled tail */
    b.on('END', 1, 200, ACK0);             /* and this END's own ack */
  });
  ok('17 an ACK and a NAK in the END window is END_AMBIGUOUS',
     report.analysis.verdict === 'END_AMBIGUOUS', report.analysis.verdict);
  ok('17 the ambiguity is stated, not resolved into a success',
     report.analysis.path.identifiable === false && /not separable/.test(report.analysis.path.cause));
}

/* ============================================================ 18. ambiguous status-0 answer =========== */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 5, ACK0); b.on('END', 1, 5, ACK0); });
  const d0 = report.boundaries.find(x => x.kind === 'DATA0');
  ok('18 a status-0 answer with nothing due is AMBIGUOUS_RESPONSE',
     d0.responses[0].class === 'AMBIGUOUS_RESPONSE', d0.responses[0].class);
  ok('18 it is not treated as success and does not stop the transfer',
     report.sentData === FRAMES && report.aborted === null);
  ok('18 the run still needs its own END ack to be called COMMITTED',
     report.analysis.verdict === 'COMMITTED', report.analysis.verdict);
}

/* ============================================================ 19/20. safety after a storage NAK ====== */
{
  const first = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 1, 10, nak(9)); });
  ok('19 stop-after-first-confident-NAK: one DATA frame, then silence',
     first.report.sentData === 1 && first.report.aborted.detail === 9);
  const later = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('DATA', 20, 5, nak(6)); });
  ok('19 stop-after-first-confident-NAK: a mid-stream NAK stops the object at that burst',
     later.report.sentData === 25 && later.report.aborted.detail === 6);
  ok('20 no END is sent in either aborted run',
     txOps(first.bus).indexOf(0x04) === -1 && txOps(later.bus).indexOf(0x04) === -1);
  ok('20 no session is reopened and no second BEGIN is sent after an abort',
     first.bus.count('BEGIN') === 1 && later.bus.count('BEGIN') === 1);
}

/* ============================================================ 21/22. no APPLY, no retransmission ==== */
{
  const { bus, report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('END', 1, 5, ACK0); });
  ok('21 no APPLY (0x05) was emitted in a full run', txOps(bus).indexOf(0x05) === -1, txOps(bus).join(','));
  ok('21 no PING (0x01) was invented for the DATA path', txOps(bus).indexOf(0x01) === -1);
  const dataTx = bus.tx.filter(t => t.bytes[0] === 0x03);
  ok('22 every DATA frame was transmitted exactly once (count)', dataTx.length === FRAMES, dataTx.length);
  let firstBad = -1;
  for (let i = 0; i < dataTx.length && firstBad < 0; i++) {
    if (dataTx[i].bytes[1] !== (i & 0xFF)) { firstBad = i; break; }
    for (let k = 0; k < 6; k++) {
      const want = (i * 6 + k < LEN) ? OBJ[i * 6 + k] : 0;
      if (dataTx[i].bytes[2 + k] !== want) { firstBad = i; break; }
    }
  }
  ok('22 the DATA payloads are in order with no frame sent twice', firstBad === -1,
     firstBad >= 0 ? ('first mismatch at frame ' + firstBad + ' seq ' + (firstBad & 0xFF) +
                      ' got ' + bufHex(dataTx[firstBad].bytes)) : '');
}

/* ============================================================ 23/24/25. 271 frames, tail, 271%12 === */
{
  const { report } = run(b => { b.on('BEGIN', 1, 5, ACK0); b.on('END', 1, 5, ACK0); });
  ok('23 all 271 DATA frames were sent', report.sentData === 271, report.sentData);
  const bounds = dataBoundaries(report);
  ok('23 the transfer used 24 DATA observation boundaries (1 + 22 bursts + tail)', bounds.length === 24, bounds.length);
  ok('23 exactly one boundary is the first-DATA boundary', bounds.filter(b => b.kind === 'DATA0').length === 1);
  const tail = bounds[bounds.length - 1];
  ok('24 the last boundary covers frames 265..270 (1-based 266..271)', tail.firstFrame === 265 && tail.lastFrame === 270,
     tail.firstFrame + '..' + tail.lastFrame);
  ok('24 the last frame carries DATA seq ' + (270 & 0xFF), tail.dataSeq === (270 & 0xFF), tail.dataSeq);
  ok('25 271 mod 12 = 7, which is why the production tool never samples the tail',
     (271 % 12) === 7);
  let covered = 0, contiguous = true, expectedNext = 0;
  for (const b of bounds) {
    if (b.firstFrame !== expectedNext) { contiguous = false; break; }
    covered += (b.lastFrame - b.firstFrame + 1);
    expectedNext = b.lastFrame + 1;
  }
  ok('25 every frame 0..270 belongs to exactly one boundary, with no gap and no overlap',
     contiguous && covered === 271 && expectedNext === 271, covered + ' frames, contiguous=' + contiguous);
}

/* ============================================================ 26. periodic ACK correlation (audit) ===== */
/* Firmware: proto.c:613-618 - after storing a frame, s_seqExpect = (STORE_Uploaded()/6)&0xFF and, every
   16th ACCEPTED frame, ack(0, s_seqExpect). The detail therefore IS the 1-based frame number (mod 256).
   Boundaries are 12 frames wide, so a progress point falls in a boundary at offset 3, 7 or 11. */
{
  const ack = d => [0, d & 0xFF, 0, 0, 0, 0, 0, 0];
  const { bus, report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    /* frames 16, 32, 48, 64 ... 256 -> detail = frame & 0xFF, delivered 5 ms after the burst (a 12-frame
       burst needs ~3.6 ms on the wire, so 5 ms is the earliest physically possible answer) */
    for (let f = 16; f <= 256; f += 16) b.on('DATA', f, 5, ack(f));
    b.on('END', 1, 5, ACK0);
  });
  const progress = report.responses.filter(r => r.class === 'EXPECTED_ACK' && r.boundaryKind !== 'END' &&
                                                 r.boundaryKind !== 'BEGIN');
  ok('26 sixteen 16-frame progress acks were sent and every one is EXPECTED_ACK', progress.length === 16,
     progress.length);
  ok('26 each progress ack is credited to the boundary whose 16-frame point it names',
     progress.every(r => {
       const b = report.boundaries.find(x => x.id === r.boundaryId);
       return !!b && b.progressDue && b.progressSeq === r.detail;
     }),
     progress.map(r => 'b' + r.boundaryId + ':d' + r.detail).join(','));
  ok('26 the ack for frame 16 is NOT credited to the first-DATA boundary',
     !report.boundaries.find(x => x.kind === 'DATA0').responses.some(r => r.class === 'EXPECTED_ACK'));
  ok('26 the run still commits', report.analysis.verdict === 'COMMITTED', report.analysis.verdict);
}

/* 27: an ACK whose detail is not this boundary's progress point must NOT be progress */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 5, [0, 99, 0, 0, 0, 0, 0, 0]);      /* expected detail at frame 16 is 16, not 99 */
    b.on('END', 1, 5, ACK0);
  });
  const rec = report.responses.find(r => r.boundaryKind === 'BURST' && r.detail === 99);
  ok('27 an unexpected next-expected sequence is AMBIGUOUS, never progress',
     !!rec && rec.class === 'AMBIGUOUS_RESPONSE', rec && rec.class);
  ok('27 it is not counted as successful progress',
     !report.responses.some(r => r.class === 'EXPECTED_ACK' && r.detail === 99));
  ok('27 the 16-frame point stays unconfirmed when its detail does not match',
     !report.boundaries.find(b => b.progressDue && b.progressSeq === 16).progressConfirmed);
}

/* 28: the ACK for a progress point arrives in the NEXT 12-frame window */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 430, [0, 16, 0, 0, 0, 0, 0, 0]);   /* 30 ms after the window that owns frame 16 */
    b.on('END', 1, 5, ACK0);
  });
  const rec = report.responses.find(r => r.detail === 16);
  ok('28 a progress ack that misses its own window is DELAYED_RESPONSE', !!rec && rec.class === 'DELAYED_RESPONSE',
     rec && rec.class);
  ok('28 it is not credited to the window it landed in',
     !report.boundaries.filter(x => x.progressSeq === 32).some(x =>
        x.responses.some(r => r.class === 'EXPECTED_ACK')));
  ok('28 the delay is stated with the boundary it really belongs to', !!rec && /boundary \d+/.test(rec.reason));
}

/* 29: the ACK arrives just inside the 400 ms window */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 399, [0, 16, 0, 0, 0, 0, 0, 0]);
    b.on('END', 1, 5, ACK0);
  });
  ok('29 an ACK at +399 ms is inside the window and is EXPECTED_ACK',
     report.responses.some(r => r.detail === 16 && r.class === 'EXPECTED_ACK'),
     classes(report).join(','));
}

/* 30: the ACK arrives just after the 400 ms window (401 ms) */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 401, [0, 16, 0, 0, 0, 0, 0, 0]);
    b.on('END', 1, 5, ACK0);
  });
  const owner = report.boundaries.find(x => x.progressSeq === 16);
  ok('30 an ACK at +401 ms did not reach its own window', owner.responses[0].class === 'NO_RESPONSE',
     owner.responses[0].class);
  ok('30 it is retained as DELAYED_RESPONSE, naming frame 16', report.responses.some(r =>
     r.class === 'DELAYED_RESPONSE' && r.detail === 16 && /frame 16/.test(r.reason)),
     classes(report).join(','));
}

/* 31: the ACK arrives after a LATER boundary has already started (two windows late) */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 900, [0, 16, 0, 0, 0, 0, 0, 0]);
    b.on('END', 1, 5, ACK0);
  });
  const rec = report.responses.find(r => r.detail === 16);
  ok('31 a very late progress ack is still DELAYED, never progress for a later boundary',
     !!rec && rec.class === 'DELAYED_RESPONSE', rec && rec.class);
  ok('31 no later DATA boundary claims it', !report.boundaries
     .filter(x => x.kind === 'BURST' || x.kind === 'TAIL')
     .some(x => x.responses.some(r => r.class === 'EXPECTED_ACK')));
}

/* 32: duplicate ACK for the same progress point */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 16, 5, [0, 16, 0, 0, 0, 0, 0, 0]);
    b.on('DATA', 16, 8, [0, 16, 0, 0, 0, 0, 0, 0]);
    b.on('END', 1, 5, ACK0);
  });
  const at16 = report.responses.filter(r => r.detail === 16 && r.boundaryKind === 'BURST');
  ok('32 both copies are recorded', at16.length === 2, at16.length);
  ok('32 exactly one is EXPECTED_ACK and the other is AMBIGUOUS (duplicate)',
     at16.filter(r => r.class === 'EXPECTED_ACK').length === 1 &&
     at16.some(r => /duplicate/.test(r.reason)), at16.map(r => r.class + ':' + r.reason).join(' | '));
}

/* 33: stale ACK from a previous object, on the bus before we asked */
{
  const { report } = run(b => { b.inject(ACK0); });     /* detail 0, status 0, already received */
  ok('33 a stale status-0 is STALE_RESPONSE', has(report, 'STALE_RESPONSE'));
  ok('33 it does not satisfy BEGIN', report.begin.ok === false);
}

/* 34: a NAK arrives at a boundary that also expects a progress ack */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 32, 5, nak(6));
    b.on('END', 1, 5, ACK0);
  });
  const owner = report.boundaries.find(x => x.progressSeq === 32);
  ok('34 the NAK at the 16-frame boundary is EXPECTED_NAK', owner.responses.some(r => r.class === 'EXPECTED_NAK'));
  ok('34 the progress point stays unconfirmed', owner.progressConfirmed === false);
  ok('34 the cause is identified as STORE_Data() rc 6', /STORE_Data\(\) rc 6/.test(report.analysis.path.cause),
     report.analysis.path.cause);
}

/* 35: storage failure followed by the NAK 7 symptom, in the same window */
{
  const { bus, report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 20, 5, nak(6));           /* STORE_Data() refused a page */
    b.on('DATA', 20, 12, nak(7));          /* the node's next answers are "no transfer open" */
  });
  ok('35 the first NAK (6) is the identified cause', report.analysis.firstNak.detail === 6 &&
     report.analysis.verdict === 'FIRST_FAILURE_IDENTIFIED', report.analysis.verdict);
  ok('35 the following NAK 7 is recorded as a consequence, not as the cause',
     !!report.analysis.laterNak7 && /consequence/.test(report.analysis.laterNak7.note));
  ok('35 the engine stops and sends no END', txOps(bus).indexOf(0x04) === -1);
}

/* 36: the final partial burst has no 16-frame point. A status-0 there is never progress - and detail 0 is
   the frame-256 progress point (256 & 0xFF = 0), which is exactly the mod-256 wrap the audit must handle. */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 271, 5, ACK0);            /* the 271st frame: s_dataCount is 15, no ack is due */
    b.on('END', 1, 5, ACK0);
  });
  const tail = report.boundaries.find(x => x.kind === 'TAIL');
  ok('36 the tail boundary has no 16-frame point', tail.progressDue === false && tail.progressSeq === null);
  ok('36 a status-0 there is never progress', tail.responses[0].class !== 'EXPECTED_ACK',
     tail.responses[0].class);
  ok('36 detail 0 is attributed to the outstanding frame-256 point (256 & 0xFF = 0), not to the tail',
     tail.responses[0].class === 'DELAYED_RESPONSE' && /frame 256/.test(tail.responses[0].reason),
     tail.responses[0].reason);
}
/* 36b: once frame 256 has been acknowledged, the same status-0 becomes unattributable */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 256, 5, [0, 0, 0, 0, 0, 0, 0, 0]);   /* the frame-256 progress ack: detail 0 */
    b.on('DATA', 271, 5, ACK0);                        /* an unexplained status-0 in the tail */
    b.on('END', 1, 5, ACK0);
  });
  const b256 = report.boundaries.find(x => x.progressSeq === 0);
  ok('36b the frame-256 progress ack is accepted as progress', b256.responses.some(r =>
     r.class === 'EXPECTED_ACK' && r.detail === 0), b256.responses.map(r => r.class).join(','));
  const tail = report.boundaries.find(x => x.kind === 'TAIL');
  ok('36b with that point confirmed, the tail status-0 is AMBIGUOUS', tail.responses[0].class === 'AMBIGUOUS_RESPONSE',
     tail.responses[0].class);
}

/* 37: a late progress ack arrives during the END window and must not be taken as the END ack */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('END', 1, 60, [0, 16, 0, 0, 0, 0, 0, 0]);   /* detail 16 = the progress point, never an END ack */
  });
  ok('37 a status-0 with a progress detail is not an END acknowledgement',
     !report.responses.some(r => r.boundaryKind === 'END' && r.class === 'EXPECTED_ACK'),
     classes(report).join(','));
  ok('37 it is retained as DELAYED_RESPONSE', report.responses.some(r =>
     r.boundaryKind === 'END' && r.class === 'DELAYED_RESPONSE' && r.detail === 16));
  ok('37 the object is NOT reported committed on the strength of it',
     report.analysis.verdict === 'INCONCLUSIVE_NO_END_ANSWER', report.analysis.verdict);
}

/* 38: a status-0 that matches nothing is reported as unattributable */
{
  const { report } = run(b => {
    b.on('BEGIN', 1, 5, ACK0);
    b.on('DATA', 5, 5, [0, 7, 0, 0, 0, 0, 0, 0]);    /* detail 7 names no outstanding progress point */
    b.on('END', 1, 5, ACK0);
  });
  const rec = report.responses.find(r => r.detail === 7);
  ok('38 an unattributable status-0 is AMBIGUOUS_RESPONSE', !!rec && rec.class === 'AMBIGUOUS_RESPONSE',
     rec && rec.class);
  ok('38 it is never converted into progress', !report.responses.some(r =>
     r.class === 'EXPECTED_ACK' && r.detail === 7));
}

/* ============================================================ hardware exclusion ==================== */
{
  const src = fs.readFileSync(path.join(__dirname, 'can-data-diagnostic.js'), 'utf8');
  const forbidden = ['net', 'tls', 'dgram', 'http', 'https', 'child_process', 'serialport', 'fs', 'path'];
  for (const m of forbidden) {
    const re = new RegExp("require\\(\\s*['\"]" + m + "['\"]\\s*\\)");
    ok('HW the module never requires "' + m + '"', !re.test(src));
  }
  ok('HW the module never calls .connect(', !/\.connect\s*\(/.test(src));
  ok('HW the module never calls .listen(', !/\.listen\s*\(/.test(src));
  ok('HW the module never constructs a socket', !/new\s+net\.Socket|new\s+Socket\s*\(/.test(src));
  ok('HW no hardware entry point was tripped while the suite ran', hardwareTripped === null, hardwareTripped);

  let threw = null;
  try { D.createDiagnostic({}); } catch (e) { threw = e.message; }
  ok('HW createDiagnostic without a bus throws (there is no default transport)', !!threw &&
     /caller-supplied bus is required/.test(threw), threw);

  let threw2 = null;
  try { D.createDiagnostic({ bus: { send() {} } }); } catch (e) { threw2 = e.message; }
  ok('HW an incomplete bus object is rejected', !!threw2 && /caller-supplied bus is required/.test(threw2), threw2);
}

/* ============================================================ restore + summary ==================== */
net.connect = origNetConnect; net.createConnection = origNetCreate;
net.Socket.prototype.connect = origSockConnect;
cp.exec = origExec; cp.spawn = origSpawn; cp.execSync = origExecSync; cp.spawnSync = origSpawnSync;

console.log('');
if (fail) {
  console.log('FAILED ' + fail + ' of ' + (pass + fail) + ' assertions:');
  for (const f of fails) console.log('  x ' + f);
} else {
  console.log('all ' + pass + ' assertions passed');
  console.log('  - hardware entry points armed and never tripped (net.connect, net.Socket, child_process.*)');
  console.log('  - 38 boundary/timing/ACK-correlation cases + hardware exclusion');
}
process.exit(fail ? 1 : 0);
