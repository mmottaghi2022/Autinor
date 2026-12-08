/*
 *  uid-core.test.js -- offline tests for the V3.6 host UID correction. No hardware, no dongle, no node.
 *
 *      node work/v36/host/uid-core.test.js        exit 0 = all pass, 1 = a failure
 */
'use strict';
const U = require('./uid-core.js');

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) { pass++; }
  else { fail++; fails.push(name + (detail ? '   [' + detail + ']' : '')); }
}
function eq(name, got, want) {
  const g = JSON.stringify(got), w = JSON.stringify(want);
  ok(name, g === w, 'got ' + g + ' want ' + w);
}
const throws = (name, fn) => { try { fn(); ok(name, false, 'did not throw'); } catch (e) { ok(name, true); } };

/* The two UID texts in dispute. They differ ONLY at byte 7 (0x01 on the wire, 0x30 in the brief). */
const UID_WIRE  = '92B947543138' + '3501' + '4132' + '3433';
const UID_BRIEF = '92B947543138' + '3530' + '4132' + '3433';

/* ============================================================ A. parseUid24 ================== */
const p1 = U.parseUid24(UID_WIRE);
ok('A1 valid 24-hex parses', p1.ok === true, p1.error);
eq('A2 parsed byte count', p1.bytes.length, 12);
eq('A3 tag of the wire UID', '0x' + p1.tag.toString(16).toUpperCase(), '0x5447B992');
ok('A4 separators tolerated', U.parseUid24('92 B9 47 54 31 38 35 01 41 32 34 33').ok === true);
const p20 = U.parseUid24('92B94754313835014132');
ok('A5 20 chars (discovery width) rejected', p20.ok === false && /24 hex/.test(p20.error), p20.error);
ok('A6 error names the discovery limit', /10 bytes/.test(p20.error || ''), p20.error);
ok('A7 22 chars rejected', U.parseUid24('92B9475431383501413233').ok === false);
const pG = U.parseUid24('92B94754313835014132343G');
ok('A8 non-hex rejected', pG.ok === false && /hexadecimal/.test(pG.error), pG.error);
ok('A9 empty rejected', U.parseUid24('').ok === false);
ok('A10 non-string rejected', U.parseUid24(null).ok === false);

/* ============================================================ B. the tag cannot see byte 7 === */
const tWire = U.parseUid24(UID_WIRE), tBrief = U.parseUid24(UID_BRIEF);
ok('B1 both texts parse', tWire.ok && tBrief.ok);
eq('B2 same tag for both (byte 7 sits above the tag)', tWire.tag, tBrief.tag);
ok('B3 but the bytes differ at index 7', tWire.bytes[7] !== tBrief.bytes[7],
   '0x' + tWire.bytes[7].toString(16) + ' vs 0x' + tBrief.bytes[7].toString(16));

/* ============================================================ C. frame construction ========= */
const uid = U.parseUid24(UID_WIRE).bytes;
eq('C1 UID_LO', U.buildUidLo(uid, 1), [0x0C, 0x92, 0xB9, 0x47, 0x54, 0x31, 0x38, 0x01]);
eq('C2 UID_HI', U.buildUidHi(uid, 1), [0x0D, 0x35, 0x01, 0x41, 0x32, 0x34, 0x33, 0x01]);
throws('C3 UID_HI refuses a 10-byte UID', () => U.buildUidHi(uid.slice(0, 10), 1));
eq('C4 TARGET tag/gen/sid', U.buildTarget(uid, 1, 10000, 0), [0x0B, 0x92, 0xB9, 0x47, 0x54, 0x01, 0x10, 0x27]);
eq('C5 TARGET op=1 sets bit 7 of d5', U.buildTarget(uid, 1, 10000, 1)[5], 0x81);
throws('C6 TARGET refuses sid 0', () => U.buildTarget(uid, 0, 10000, 0));
throws('C7 TARGET refuses gen 0', () => U.buildTarget(uid, 1, 0, 0));
eq('C8 SLCAN line', U.slcanLine(0x2A0, U.buildUidLo(uid, 1)), 't2A080C92B94754313801');
throws('C9 SLCAN refuses an out-of-range byte', () => U.slcanLine(0x2A0, [1, 300, 0, 0, 0, 0, 0, 0]));

/* ============================================================ D. answer classification ====== */
ok('D1 8B 00 is ACCEPT', U.classifyAnswer([0x8B, 0, 0, 0, 0, 0, 0, 0]).accepted === true);
const d2 = U.classifyAnswer([0x8B, 1, 0, 0, 0, 0, 0, 0]);
ok('D2 8B 01 is not an accept', d2.kind === 'session' && d2.accepted === false && d2.name === 'SES_UID');
eq('D3 8B 04 names the rate gate', U.classifyAnswer([0x8B, 4, 0, 0, 0, 0, 0, 0]).name, 'SES_NET');
ok('D4 01 0A is NAK_NO_SESSION', /NO_SESSION/.test(U.classifyAnswer([1, 10, 0, 0, 0, 0, 0, 0]).text));
ok('D5 01 0B is NAK_BAD_SESSION', /BAD_SESSION/.test(U.classifyAnswer([1, 11, 0, 0, 0, 0, 0, 0]).text));
const d6 = U.classifyAnswer([2, 0, 1, 6, 3, 0, 0, 0]);
ok('D6 IDENT carries minor 6', d6.kind === 'ident' && d6.minor === 6, d6.text);
eq('D7 a short frame is malformed', U.classifyAnswer([0x8B, 0, 0]).kind, 'malformed');

/* ============================================================ E. SLCAN parsing =============== */
const e1 = U.parseSlcan('t2A180200010603000000\r');
ok('E1 frame parses', !!e1 && e1.type === 'frame' && e1.id === 0x2A1 && e1.bytes.length === 8);
ok('E2 value check', e1.bytes[0] === 2 && e1.bytes[3] === 6);
eq('E3 BEL is reported, not discarded', (U.parseSlcan('\u0007') || {}).type, 'bel');
eq('E4 F-line is an error', (U.parseSlcan('F00') || {}).type, 'error');
ok('E5 banner text is ignored', U.parseSlcan('dongle ready') === null);
eq('E6 DLC/byte mismatch', (U.parseSlcan('t2A1800102') || {}).type, 'malformed');

/* ============================================================ F. watermarks and late answers == */
const f = (seq, b) => ({ seq, at: seq, id: 0x2A1, bytes: b });
const frames = [
  f(1, [0x8B, 1, 0, 0, 0, 0, 0, 0]),   /* TARGET answer, before the cursor below                  */
  f(2, [0x8B, 1, 0, 0, 0, 0, 0, 0]),   /* a DELAYED repeat of the same 8B 01 after the cursor     */
  f(3, [0x02, 0, 1, 6, 3, 0, 0, 0]),   /* noise: an IDENT                                         */
  f(4, [0x8B, 0, 0, 0, 0, 0, 0, 0]),   /* the ACCEPT                                              */
];
const m1 = U.matchAnswer(frames, 1, 'accept');
ok('F1 accept found', m1.found === true);
eq('F2 it is the 8B 00 frame (seq 4)', m1.frame.seq, 4);
eq('F3 the pre-cursor frame is stale', m1.stale.length, 1);
ok('F4 the delayed 8B 01 was seen but never accepted',
   m1.seen.some(s => s.detail === 1) && m1.answer.detail === 0);
const m2 = U.matchAnswer(frames, 4, 'accept');
ok('F5 nothing after cursor 4 -> no accept', m2.found === false && m2.seen.length === 0);
const m3 = U.matchAnswer(frames, 1, 'any-session');
ok('F6 any-session returns the first 8B after the cursor', m3.found === true && m3.answer.detail === 1);

/* ============================================================ G. discovery reconciliation ===== */
const part0 = [0x92, 0xB9, 0x47, 0x54, 0x31, 0x38];
const part1 = [0x35, 0x01, 0x41, 0x32, 0x01, 0x00];   /* uid[6..9]=35 01 41 32, floor 1, flags 0 */
const g1 = U.reconcileDiscovery(part0, part1, UID_WIRE);
ok('G1 the wire UID reconciles with discovery', g1.ok === true, g1.errors.join(' | '));
eq('G2 it yields 12 bytes', g1.uid.length, 12);
const g2 = U.reconcileDiscovery(part0, part1, UID_BRIEF);
ok('G3 the "35 30" UID is rejected', g2.ok === false);
ok('G4 and the error names byte 7', /UID byte 7 differs/.test(g2.errors.join(' ')), g2.errors.join(' | '));
const g3 = U.reconcileDiscovery(part0, part1, null);
ok('G5 without --uid it refuses to guess', g3.ok === false && /10 of the 12/.test(g3.errors.join(' ')));
ok('G6 a malformed --uid is rejected', U.reconcileDiscovery(part0, part1, '12').ok === false);
ok('G7 a short discovery part is rejected', U.reconcileDiscovery([0x92], part1, UID_WIRE).ok === false);

/* ============================================================ H. generation window (gen.h) ==== */
ok('H1 +1 is newer', U.genNewer(6, 5) === true);
ok('H2 the same value is not newer', U.genNewer(5, 5) === false);
ok('H3 +32767 is newer', U.genNewer((5 + 32767) & 0xFFFF, 5) === true);
ok('H4 +32768 is refused', U.genNewer((5 + 32768) & 0xFFFF, 5) === false);
ok('H5 wrap 0xFFFF -> 0x0002 is newer', U.genNewer(2, 0xFFFF) === true);
ok('H6 generation 0 is not usable', U.genUsable(0) === false);

/* ---------------------------------------------------------------- summary --------------------- */
console.log('uid-core.test.js: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { fails.forEach(x => console.log('  FAIL ' + x)); process.exit(1); }
process.exit(0);

