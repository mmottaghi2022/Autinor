/*
 *  v46-others.test.js -- V4.6f: nodes on the bus that are NOT in the batch.
 *
 *  The GUI's tick list sends the unticked nodes as `others`; the plan carries `other=<uid>` and the engine
 *  clears their SID (SID_LO + SID_HI + SID_SET 0) before it assigns its own.  Reason: a SID is RAM only and
 *  is NOT unique on a bus - after a doctor scan the nodes held SID 1/2/3, and a one-node batch that re-uses
 *  SID 1 would have opened a session on a second node too, because TARGET_SID addresses by SID alone.
 *
 *  Regression: the first cut of this ran nodes[s.sidI].sidOk after the clear, when s.sidI === N and
 *  nodes[N] is undefined - bench 2026-12-26: "Cannot read properties of undefined (reading 'sidOk')"
 *  immediately after "SID clear -> 2 node(s) ...".  Check 3 is that path.
 *
 *      node work/v36/host/v46-others.test.js       exit 0 = all pass, 1 = a failure
 */
'use strict';

const fs = require('fs');
const path = require('path');
const os = require('os');

const U = require('../../../tools/uid-core.js');
const K = require('../../../tools/v46-core.js');
const B = require('../../../tools/v46-batch.js');
const P = require('../../../tools/v46-batch-plan.js');

const U1 = '56FF70067586534959411167';        /* ticked */
const U2 = '39FF6B063139583344501243';        /* on the bus, NOT ticked */

let pass = 0, fail = 0; const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++; else { fail++; fails.push(name + (detail ? '  [' + detail + ']' : '')); }
  console.log((cond ? 'PASS ' : 'FAIL ') + name + (cond || !detail ? '' : '  ' + detail));
}

/* ---- the engine ---------------------------------------------------------------- */
const spec = {
  nodes: [{ uidHex: U1, sid: 1 }], ses: 1,
  objects: [{ kind: 1, data: Buffer.alloc(16, 0xAA) }],
  others: [U2],
  nextAttempt: () => 1, nextGen: () => 1,
  opts: { wake: true },
};
const eng = B.create(spec);
let labels = [];
const drain = (t) => { labels = labels.concat(eng.tick(t).map(f => f.label)); };
drain(0); drain(10); drain(20); drain(50);
ok('1 the SID trio for the ticked node goes out first',
   labels.some(l => /^SID_LO /.test(l)) && labels.some(l => l === 'SID_SET ' + U1 + ' sid=1'), labels.join(' | '));
ok('2 no clear frame before the ticked node has its SID', !labels.some(l => /sid=0/.test(l)), labels.join(' | '));

const uid = K.uid12(U1);
eng.frame(K.ID_DISC, [K.SID_CHAR, K.SID_ANS, 1, 0, uid[0], uid[1], uid[2], uid[3]]);   /* SID_ACK */
labels = [];
for (let t = 400; t <= 2000; t += 5) drain(t);
ok('3 the unticked node gets SID_LO + SID_HI + SID_SET 0 (and nothing threw on the way)',
   labels.some(l => l === 'SID_LO ' + U2) && labels.some(l => l === 'SID_HI ' + U2) &&
   labels.some(l => l === 'SID_SET ' + U2 + ' sid=0 (clear: not in this batch)'), labels.join(' | '));
const ev = eng.events.map(e => e.msg).join('\n');
ok('4 the event names the unticked node',
   /SID clear -> 1 node\(s\) on the bus are NOT in this batch \(39FF6B/.test(ev), ev.split('\n').slice(-2).join(' / '));
ok('5 the wake still follows the clear', labels.some(l => /^WAKE /.test(l)), labels.join(' | '));
ok('5b with an unticked node on the bus ONE broadcast P wakes every node (tag 0, proto.c:1983)',
   labels.filter(l => /^WAKE /.test(l)).length === 1 && labels.some(l => l === 'WAKE ALL (2 nodes on the bus)'),
   labels.join(' | '));
ok('5c that wake frame really carries tag 0 (not the batch node\'s tag)',
   (function () {
     const e2 = B.create(spec);
     const frames = [];
     for (let t = 0; t <= 60; t += 5) frames.push(...e2.tick(t));
     e2.frame(K.ID_DISC, [K.SID_CHAR, K.SID_ANS, 1, 0, uid[0], uid[1], uid[2], uid[3]]);
     for (let t = 400; t <= 3000; t += 5) frames.push(...e2.tick(t));
     const wakes = frames.filter(f => f.bytes[0] === K.PROG_CHAR);
     return wakes.length === 1 && wakes[0].bytes[1] === 0 && wakes[0].bytes[2] === 0 &&
            wakes[0].bytes[3] === 0 && wakes[0].bytes[4] === 0;
   })());
ok('6 the ticked node never gets sid=0',
   !labels.some(l => l === 'SID_SET ' + U1 + ' sid=0 (clear: not in this batch)'));
/* a batch without `others` must behave exactly as before: no clear frame at all */
const plain = B.create({
  nodes: [{ uidHex: U1, sid: 1 }], ses: 1, objects: spec.objects,
  nextAttempt: () => 1, nextGen: () => 1, opts: { wake: true },
});
let pl = [];
const drain2 = (t) => { pl = pl.concat(plain.tick(t).map(f => f.label)); };
drain2(0); drain2(10); drain2(20); drain2(50);
plain.frame(K.ID_DISC, [K.SID_CHAR, K.SID_ANS, 1, 0, uid[0], uid[1], uid[2], uid[3]]);
for (let t = 400; t <= 2000; t += 5) drain2(t);
ok('7 without others no SID_SET 0 is sent and the wake still happens',
   !pl.some(l => /sid=0/.test(l)) && pl.some(l => /^WAKE /.test(l)), pl.join(' | '));

/* ---- the planner --------------------------------------------------------------- */
const pack = Buffer.concat([Buffer.from('PK02', 'latin1'), Buffer.from([1, 1]), Buffer.from([4, 0, 0, 0]), Buffer.from([1, 2, 3, 4])]);
const req = { nodes: [{ uid: U1, sid: 1, packName: 'p.pkr', pack: pack.toString('base64') }], others: [U2, U1] };
const v = P.validate(req);
ok('8 the planner accepts others and drops the ticked node from them',
   v.ok && v.others.length === 1 && v.others[0] === U2, JSON.stringify(v.others || v.error));
const bad = P.validate({ nodes: req.nodes, others: ['XYZ'] });
ok('9 a bad other UID is refused', bad.ok === false, bad.error);
ok('10 no others -> an empty list, nothing else changes', P.validate({ nodes: req.nodes }).others.length === 0);

console.log('v46-others.test.js: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { console.log(fails.map(f => '  FAIL ' + f).join('\n')); process.exit(1); }
