/*
 *  v44-core.test.js -- offline tests for the V4.4 attempt primitives (tools/v44-core.js).
 *  No hardware, no dongle, no node.
 *
 *      node work/v36/host/v44-core.test.js        exit 0 = all pass, 1 = a failure
 */
'use strict';
const C = require('../../../tools/v44-core.js');

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail ? '   [' + detail + ']' : '')); }
}
function eq(name, got, want) {
  const g = JSON.stringify(got), w = JSON.stringify(want);
  ok(name, g === w, 'got ' + g + ' want ' + w);
}

/* ---------------------------------------------------------------- builders ---------------------- */
eq('B1 BEGIN2 carries the attempt id in d6..d7',
   C.buildBegin2(1, 120, 0x1234), [0x08, 1, 120, 0, 0, 0, 0x34, 0x12]);
eq('B2 BEGIN2 length is 32-bit LE', C.buildBegin2(2, 0x12345678, 1), [0x08, 2, 0x78, 0x56, 0x34, 0x12, 1, 0]);
eq('B3 END2 layout', C.buildEnd2(0x1234, 9, 0xAABBCCDD),
   [0x0E, 0xDD, 0xCC, 0xBB, 0xAA, 0x34, 0x12, 9]);
eq('B4 ABORT2 layout', C.buildAbort2(0x0102, 7), [0x0F, 0x02, 0x01, 7, 0, 0, 0, 0]);
eq('B5 PROGRESS request: tag LE, rest 0', C.buildProgress(0x5447B992), [0x09, 0x92, 0xB9, 0x47, 0x54, 0, 0, 0]);
eq('B6 APPLY carries the session id in d7', C.buildApply(2, 0, 5), [0x05, 2, 0, 0, 0, 0, 0, 5]);
eq('B7 DATA keeps six payload bytes', C.buildData(3, [1, 2, 3, 4, 5, 6]), [0x03, 3, 1, 2, 3, 4, 5, 6]);

let threw = false;
try { C.buildBegin2(1, 120, 0); } catch (e) { threw = true; }
ok('B8 attempt id 0 is refused by the builders (0 = no id)', threw);
threw = false;
try { C.buildEnd2(65536, 1, 0); } catch (e) { threw = true; }
ok('B9 attempt id 65536 is refused', threw);
threw = false;
try { C.buildAbort2(1, 0); } catch (e) { threw = true; }
ok('B10 ABORT2 needs a session id 1..127', threw);

/* ---------------------------------------------------------------- dataFrames --------------------- */
const fr = C.dataFrames(Buffer.from([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13]));
eq('D1 13 bytes -> 3 frames', fr.length, 3);
eq('D2 first frame seq 0, six bytes', [fr[0].seq, fr[0].bytes], [0, [1, 2, 3, 4, 5, 6]]);
eq('D3 last frame is zero-padded', fr[2].bytes, [13, 0, 0, 0, 0, 0]);
eq('D4 seq wraps modulo 256', C.dataFrames(Buffer.alloc(6 * 258)).map(f => f.seq)[256], 0);

/* ---------------------------------------------------------------- parseProgress6 ----------------- */
eq('P1 status 6 parse: id split over d1/d7, uploaded LE, open',
   C.parseProgress6([6, 0x34, 6, 0, 0, 0, 1, 0x12]), { ok: true, id: 0x1234, uploaded: 6, open: 1 });
ok('P2 open=0 with uploaded!=0 is malformed',
   C.parseProgress6([6, 1, 6, 0, 0, 0, 0, 0]).ok === false);
ok('P3 open must be 0/1', C.parseProgress6([6, 1, 0, 0, 0, 0, 2, 0]).ok === false);
ok('P4 a status-5 frame is not a status-6 parse', C.parseProgress6([5, 0, 0, 0, 0, 0, 0, 0]).ok === false);
ok('P5 a short frame is malformed', C.parseProgress6([6, 1, 2, 3]).ok === false);

/* ---------------------------------------------------------------- parseEnd2 / attributeEnd2 ------ */
const TAG = 0x5447B992;
function end2frame(status, id, code, tag) {
  return [status, id & 0xFF, (id >> 8) & 0xFF, code,
          tag & 0xFF, (tag >> 8) & 0xFF, (tag >> 16) & 0xFF, (tag >> 24) & 0xFF];
}
eq('E1 END2 ok parse', C.parseEnd2(end2frame(7, 0x1234, 0, TAG)),
   { ok: true, success: true, id: 0x1234, code: 0, tag: TAG });
eq('E2 status 7 with the matching id and tag -> committed',
   C.attributeEnd2(end2frame(7, 0x1234, 0, TAG), { attemptId: 0x1234, tag: TAG }).verdict, 'committed');
eq('E3 an END2 answer for ANOTHER attempt is not ours',
   C.attributeEnd2(end2frame(7, 0x1233, 0, TAG), { attemptId: 0x1234, tag: TAG }).verdict, 'other-attempt');
eq('E4 an END2 answer for another node is not ours',
   C.attributeEnd2(end2frame(7, 0x1234, 0, 0x11111111), { attemptId: 0x1234, tag: TAG }).verdict, 'other-node');
eq('E5 a delayed END2 answer from the PREVIOUS attempt cannot authorise this one',
   C.attributeEnd2(end2frame(7, 0x1233, 0, TAG), { attemptId: 0x1234, tag: TAG }).verdict, 'other-attempt');
eq('E6 a plain ACK is never an END2 result',
   C.attributeEnd2([0, 0, 0x0E, 0, 1, 2, 3, 4], { attemptId: 0x1234, tag: TAG }).verdict, 'not-end2');
eq('E7 a NAK is never an END2 result',
   C.attributeEnd2([1, 14, 0x0E, 0, 1, 2, 3, 4], { attemptId: 0x1234, tag: TAG }).verdict, 'not-end2');
eq('E8 a PROGRESS status 6 is never an END2 result',
   C.attributeEnd2([6, 0x34, 6, 0, 0, 0, 1, 0x12], { attemptId: 0x1234, tag: TAG }).verdict, 'not-end2');
eq('E9 status 7 with a non-zero code is malformed',
   C.attributeEnd2(end2frame(7, 0x1234, 5, TAG), { attemptId: 0x1234, tag: TAG }).verdict, 'malformed');

/* the failure codes: 5/6/8 definitive, 7/11/14 UNKNOWN */
eq('F1 code 5 (CRC/length) -> failed', C.attributeEnd2(end2frame(8, 1, 5, TAG), { attemptId: 1, tag: TAG }).verdict, 'failed');
eq('F2 code 6 (store) -> failed', C.attributeEnd2(end2frame(8, 1, 6, TAG), { attemptId: 1, tag: TAG }).verdict, 'failed');
eq('F3 code 8 (directory) -> failed', C.attributeEnd2(end2frame(8, 1, 8, TAG), { attemptId: 1, tag: TAG }).verdict, 'failed');
eq('F4 code 7 (no store open) -> unknown', C.attributeEnd2(end2frame(8, 1, 7, TAG), { attemptId: 1, tag: TAG }).verdict, 'unknown');
eq('F5 code 11 (session) -> unknown', C.attributeEnd2(end2frame(8, 1, 11, TAG), { attemptId: 1, tag: TAG }).verdict, 'unknown');
eq('F6 code 14 (attempt) -> unknown', C.attributeEnd2(end2frame(8, 1, 14, TAG), { attemptId: 1, tag: TAG }).verdict, 'unknown');
eq('F7 an unknown failure code is UNKNOWN, never success', C.attributeEnd2(end2frame(8, 1, 99, TAG), { attemptId: 1, tag: TAG }).verdict, 'unknown');

/* ---------------------------------------------------------------- attributeProgress -------------- */
function prog6(id, uploaded, open) {
  return [6, id & 0xFF, uploaded & 0xFF, (uploaded >> 8) & 0xFF, (uploaded >> 16) & 0xFF,
          (uploaded >> 24) & 0xFF, open, (id >> 8) & 0xFF];
}
const ctx = { attemptId: 10, len: 120, sentBytes: 60, highest: 0 };
eq('G1 matching status 6 is attributable', C.attributeProgress(prog6(10, 30, 1), ctx).verdict, 'attributable');
eq('G2 matching status 6 carries the uploaded count', C.attributeProgress(prog6(10, 30, 1), ctx).uploaded, 30);
eq('G3 a DIFFERENT status-6 id is stale, not a rejection',
   C.attributeProgress(prog6(11, 0, 0), ctx).verdict, 'stale-id');
eq('G4 status 5 is legacy/unattributable - never proof the attempt is absent',
   C.attributeProgress([5, 0, 0, 0, 0, 0, 0, 0], ctx).verdict, 'legacy');
eq('G5 uploaded > declared length is a protocol error',
   C.attributeProgress(prog6(10, 121, 1), ctx).verdict, 'protocol');
eq('G6 uploaded > bytes the host sent is a protocol error',
   C.attributeProgress(prog6(10, 66, 1), ctx).verdict, 'protocol');
eq('G7 uploaded going backwards is a regression',
   C.attributeProgress(prog6(10, 30, 1), { attemptId: 10, len: 120, sentBytes: 60, highest: 36 }).verdict, 'regression');
eq('G8 an equal count is NOT a regression',
   C.attributeProgress(prog6(10, 36, 1), { attemptId: 10, len: 120, sentBytes: 60, highest: 36 }).verdict, 'attributable');
eq('G9 uploaded need not be a multiple of six (the node clips the last frame)',
   C.attributeProgress(prog6(10, 119, 1), { attemptId: 10, len: 120, sentBytes: 120, highest: 0 }).verdict, 'attributable');
eq('G10 an ACK is "not-progress"', C.attributeProgress([0, 0, 3, 0, 0, 0, 0, 0], ctx).verdict, 'not-progress');
eq('G11 a truncated frame is malformed', C.attributeProgress([6, 1, 2], ctx).verdict, 'malformed');

/* ---------------------------------------------------------------- isAckFor ----------------------- */
function ack(op, code, tag) {
  return [code === 0 ? 0 : 1, code, op, 0, tag & 0xFF, (tag >> 8) & 0xFF, (tag >> 16) & 0xFF, (tag >> 24) & 0xFF];
}
ok('H1 isAckFor: ACK to BEGIN2 with our tag', C.isAckFor(ack(0x08, 0, TAG), 0x08, TAG) === true);
ok('H2 isAckFor: NAK 14 to BEGIN2 with our tag', C.isAckFor(ack(0x08, 14, TAG), 0x08, TAG) === true);
ok('H3 isAckFor: another opcode is not ours', C.isAckFor(ack(0x02, 0, TAG), 0x08, TAG) === false);
ok('H4 isAckFor: another tag is not ours', C.isAckFor(ack(0x08, 0, 0x11111111), 0x08, TAG) === false);
ok('H5 isAckFor: a status-7 frame is not an ACK', C.isAckFor(end2frame(7, 1, 0, TAG), 0x08, TAG) === false);

/* ---------------------------------------------------------------- batch advancement -------------- */
/* the driver rule, executed: advance only on a fully attributed commit; stop on anything else */
function advance(v) { return v === 'committed' ? 'next-node' : (v === 'failed' ? 'stop-failed' : 'stop-unknown'); }
eq('I1 committed -> next node', advance(C.attributeEnd2(end2frame(7, 5, 0, TAG), { attemptId: 5, tag: TAG }).verdict), 'next-node');
eq('I2 END2 code 5 -> stop, failed', advance(C.attributeEnd2(end2frame(8, 5, 5, TAG), { attemptId: 5, tag: TAG }).verdict), 'stop-failed');
eq('I3 END2 timeout (unknown) -> stop', advance('unknown'), 'stop-unknown');
eq('I4 an END2 answer for another attempt -> never "next"',
   advance(C.attributeEnd2(end2frame(7, 4, 0, TAG), { attemptId: 5, tag: TAG }).verdict), 'stop-unknown');
eq('I5 a plain ACK after END2 -> never "next"',
   advance(C.attributeEnd2([0, 0, 0x0E, 0, 1, 2, 3, 4], { attemptId: 5, tag: TAG }).verdict), 'stop-unknown');

console.log('v44-core.test.js: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { fails.forEach(x => console.log('  FAIL ' + x)); process.exit(1); }
process.exit(0);

