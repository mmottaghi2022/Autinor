/*
 *  uid-core-v44.test.js -- the V4.4 additions to tools/uid-core.js (status 6 / 7 / 8, NAK_ATTEMPT),
 *  and the proof that the legacy status-5 parsing and NAK names are unchanged.
 *
 *      node work/v36/host/uid-core-v44.test.js       exit 0 = all pass, 1 = a failure
 */
'use strict';
const U = require('../../../tools/uid-core.js');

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

/* legacy behaviour is untouched */
eq('L1 status 5 still classifies as "progress"', U.classifyAnswer([5, 0, 6, 0, 0, 0, 1, 0]).kind, 'progress');
eq('L2 NAK 11 keeps its name', U.classifyAnswer([1, 11, 0x04, 0, 0, 0, 0, 0]).kind, 'nak');
ok('L3 NAK 11 text unchanged', U.classifyAnswer([1, 11, 0x04, 0, 0, 0, 0, 0]).text.indexOf('NAK_BAD_SESSION') === 0);
eq('L4 status 0 is still "other" with the V4.3 text', U.classifyAnswer([0, 0, 2, 0, 0, 0, 0, 0]).kind, 'other');

/* V4.4: NAK 14 */
eq('V1 NAK_ATTEMPT is 14', U.NAK.ATTEMPT, 14);
const n14 = U.classifyAnswer([1, 14, 0x08, 0, 0, 0, 0, 0]);
eq('V2 NAK 14 is a nak', n14.kind, 'nak');
eq('V3 NAK 14 detail is 14', n14.detail, 14);
ok('V4 NAK 14 text names NAK_ATTEMPT', n14.text.indexOf('NAK_ATTEMPT') === 0);

/* V4.4: status 6 */
const p6 = U.classifyAnswer([6, 0x34, 6, 0, 0, 0, 1, 0x12]);
eq('V5 status 6 kind', p6.kind, 'progress-id');
eq('V6 status 6 id is split over d1 and d7', p6.id, 0x1234);
eq('V7 status 6 uploaded is LE in d2..d5', p6.uploaded, 6);
eq('V8 status 6 open flag', p6.open, 1);

/* V4.4: status 7 / 8 */
const e7 = U.classifyAnswer([7, 0x34, 0x12, 0, 0x92, 0xB9, 0x47, 0x54]);
eq('V9 status 7 kind', e7.kind, 'end2');
eq('V10 status 7 ok, id and tag', [e7.ok, e7.id, e7.code, e7.tag], [true, 0x1234, 0, 0x5447B992]);
const e8 = U.classifyAnswer([8, 0x34, 0x12, 5, 0x92, 0xB9, 0x47, 0x54]);
eq('V11 status 8 is a failed end2 with its code', [e8.kind, e8.ok, e8.id, e8.code], ['end2', false, 0x1234, 5]);

/* the SLCAN line parser still returns 8-byte frames for a status-6 line */
const f = U.parseSlcan('t2A1' + '8' + '06' + '34' + '06000000' + '01' + '12');
eq('V12 SLCAN parse of a status-6 line', [f.type, f.id, f.bytes[0], f.bytes[7]], ['frame', 0x2A1, 6, 0x12]);

console.log('uid-core-v44.test.js: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { fails.forEach(x => console.log('  FAIL ' + x)); process.exit(1); }
process.exit(0);
