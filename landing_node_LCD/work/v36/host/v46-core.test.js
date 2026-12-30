/*
 *  v46-core.test.js -- offline tests for the V4.6 wire primitives (tools/v46-core.js).
 *      node work/v36/host/v46-core.test.js
 */
'use strict';
const K = require('../../../tools/v46-core.js');
const C = require('../../../tools/v44-core.js');

let pass = 0, fail = 0; const fails = [];
function ok(name, cond, detail) { if (cond) pass++; else { fail++; fails.push(name + (detail ? '   [' + detail + ']' : '')); } }
function eq(name, got, want) {
  const g = JSON.stringify(got), w = JSON.stringify(want);
  ok(name, g === w, 'got ' + g + ' want ' + w);
}

const UID = K.uid12('112233445566778899AABBCC');

/* ---------------------------------------------------------------- SID channel (0x7E0) ------------ */
eq('SID_LO carries uid[0..5]', K.buildSidLo(UID), [0x53, 0x01, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]);
eq('SID_HI carries uid[6..11]', K.buildSidHi(UID), [0x53, 0x02, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC]);
eq('SID_SET carries the SID LE', K.buildSidSet(3), [0x53, 0x03, 3, 0, 0, 0, 0, 0]);
eq('SID_SET(0) clears', K.buildSidSet(0), [0x53, 0x03, 0, 0, 0, 0, 0, 0]);
ok('SID_SET refuses > 64', (() => { try { K.buildSidSet(65); return false; } catch (e) { return true; } })());
eq('SID_ACK parse: SID + uid[0..3]',
   K.parseSidAck([0x53, 0x83, 3, 0, 0x11, 0x22, 0x33, 0x44]), { ok: true, sid: 3, tag: 0x44332211 });
ok('parseSidAck rejects another d1', K.parseSidAck([0x53, 0x01, 3, 0, 0x11, 0x22, 0x33, 0x44]).ok === false);
eq('wake frame: P + tag LE', K.buildWake(0x44332211), [0x50, 0x11, 0x22, 0x33, 0x44, 0, 0, 0]);
/* the RATE-SENSITIVE probe of the transport (milestone §8): the V4.4/V4.5 targeted PING, op 0x01 + tag LE.
   A node answers it at whatever rate it listens on and at no other, so the transport uses it to confirm
   that the dongle really took S3 / S6 - not to assume it. */
eq('targeted PING (rate probe): op 0x01 + tag LE', K.buildPing(0x44332211), [0x01, 0x11, 0x22, 0x33, 0x44, 0, 0, 0]);
eq('targeted PING with tag 0 is the broadcast form (bit-for-bit the V4.4 PING)', K.buildPing(0), [0x01, 0, 0, 0, 0, 0, 0, 0]);
eq('wake answer', K.parseWakeAck([0x50, 0, 0xF4, 0x01, 0, 0, 0, 0]), { ok: true, rate: 500 });

/* ---------------------------------------------------------------- TARGET_SID / OP_BATCH --------- */
eq('TARGET_SID: sid, session|op<<7, gen LE - 8 bytes (proto.c drops any 0x2A0 frame with DLC != 8)',
   K.buildTargetSid(2, 1, 0x1234, 1), [0x10, 2, 0, 0x81, 0x34, 0x12, 0, 0]);
/* every 0x2A0 builder of this module is an 8-byte frame: the node rejects a short frame before it
   reads a single payload byte, so a 7-byte TARGET_SID was simply ignored on the bench */
ok('every V4.6 builder produces an 8-byte frame',
   [K.buildSidLo(UID), K.buildSidHi(UID), K.buildSidSet(1), K.buildWake(1), K.buildPing(1), K.buildTargetSid(1, 1, 1, 1),
    K.buildBatch(1, 1, 1), C.buildBegin2(1, 6, 1), C.buildEnd2(1, 1, 0), C.buildApply(1, 0, 1),
    C.buildData(0, [1, 2, 3, 4, 5, 6])].every(f => f.length === 8),
   'lengths ' + [K.buildSidLo(UID), K.buildSidHi(UID), K.buildSidSet(1), K.buildWake(1), K.buildPing(1), K.buildTargetSid(1, 1, 1, 1),
    K.buildBatch(1, 1, 1), C.buildBegin2(1, 6, 1), C.buildEnd2(1, 1, 0), C.buildApply(1, 0, 1),
    C.buildData(0, [1, 2, 3, 4, 5, 6])].map(f => f.length).join(','));
eq('OP_BATCH request', K.buildBatch(2, 7, 0xABCD), [0x11, 2, 7, 0xCD, 0xAB, 0, 0, 0]);
eq('STS_BATCH answer parse',
   K.parseBatch([9, 2, 7, 5, 0, 0xCD, 0xAB, 50]), { ok: true, op: 2, round: 7, sid: 5, token: 0xABCD, st: 50 });
ok('parseBatch rejects other status', K.parseBatch([0, 2, 7, 5, 0, 0xCD, 0xAB, 50]).ok === false);

/* ---------------------------------------------------------------- session / ACK / END2 ----------- */
eq('session ACCEPT parse',
   K.parseSessionAnswer([0x8B, 0, 0x10, 0, 0x11, 0x22, 0x33, 0x44]), { ok: true, detail: 0, op: 0x10, floor: 0, tag: 0x44332211 });
eq('ACK identity block parse',
   K.parseAckNak([0, 0, C.OP.DATA, 0, 0x11, 0x22, 0x33, 0x44]), { ok: true, ack: true, op: C.OP.DATA, floor: 0, detail: 0, count16: 0, tag: 0x44332211 });
eq('NAK identity block parse',
   K.parseAckNak([1, 7, C.OP.DATA, 0, 0x11, 0x22, 0x33, 0x44]), { ok: true, ack: false, op: C.OP.DATA, floor: 0, detail: 7, count16: 7, tag: 0x44332211 });
/* V5.0: a DATA ACK carries the accepted-frame count in 16 bits - d1 = count & 0xFF, d3 = count >> 8 - so a
   gate above 256 frames can be verified (op DATA only; every other opcode keeps floor_base in d3) */
eq('V5 DATA ACK: 16-bit count (512 frames)',
   K.parseAckNak([0, 0x00, C.OP.DATA, 0x02, 0x11, 0x22, 0x33, 0x44]), { ok: true, ack: true, op: C.OP.DATA, floor: 2, detail: 0, count16: 512, tag: 0x44332211 });
eq('V5 DATA ACK: 16-bit count (300 frames)',
   K.parseAckNak([0, 0x2C, C.OP.DATA, 0x01, 0x11, 0x22, 0x33, 0x44]), { ok: true, ack: true, op: C.OP.DATA, floor: 1, detail: 0x2C, count16: 300, tag: 0x44332211 });
eq('a non-DATA ack has no count16 (d3 is floor_base)',
   K.parseAckNak([0, 0, C.OP.BEGIN2, 5, 0x11, 0x22, 0x33, 0x44]), { ok: true, ack: true, op: C.OP.BEGIN2, floor: 5, detail: 0, count16: null, tag: 0x44332211 });
ok('parseAckNak rejects non-ACK/NAK', K.parseAckNak([9, 0, 0, 0, 0, 0, 0, 0]).ok === false);

/* ---------------------------------------------------------------- response window ----------------- */
eq('window 1 node = ceil(0 + 3*0.26 + 1)', K.windowMs(1), 2);
eq('window 3 nodes', K.windowMs(3), 8);
eq('window 64 nodes', K.windowMs(64), 191);
ok('window grows with N', K.windowMs(8) < K.windowMs(16) && K.windowMs(16) < K.windowMs(64));
ok('window is configurable (slot / responses / guard)',
   K.windowMs(64, { slotMs: 5, guardMs: 10 }) === 64 * 5 - 5 + 1 + 10 || K.windowMs(64, { slotMs: 5, guardMs: 10 }) > 191);
ok('windowMs refuses N < 1', (() => { try { K.windowMs(0); return false; } catch (e) { return true; } })());

/* ---------------------------------------------------------------- CRC-32 (END2) -------------------- */
eq('crc32 of "123456789" is the standard 0xCBF43926', K.crc32(Buffer.from('123456789')), 0xCBF43926);

console.log('  ' + pass + ' passed, ' + fail + ' failed');
for (const f of fails) console.log('  FAIL: ' + f);
console.log(fail ? ('RESULT: ' + fail + ' FAILED') : 'RESULT: all pass');
process.exit(fail ? 1 : 0);
