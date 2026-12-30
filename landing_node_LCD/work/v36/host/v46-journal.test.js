/*
 *  v46-journal.test.js -- the persistent V4.6 batch journal (tools/v46-journal.js) and the V4.6
 *  batch-plan validation (tools/v46-batch-plan.js).  No socket, no dongle, no hardware.
 *      node work/v36/host/v46-journal.test.js
 */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const J = require('../../../tools/v46-journal.js');
const P = require('../../../tools/v46-batch-plan.js');

let pass = 0, fail = 0; const fails = [];
function ok(name, cond, detail) { if (cond) pass++; else { fail++; fails.push(name + (detail ? '   [' + detail + ']' : '')); } }

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'v46j-'));
const file = path.join(dir, 'v46-journal.json');

/* ---------------------------------------------------------------- journal lifecycle ---------------- */
const info = { batch: '20261222T101500', plan: 'x\\v46-plan.txt', session: 1,
               pack: { name: 'design.pkr', bytes: 100, objects: 2 },
               nodes: [{ uid: '112233445566778899AABBCC', sid: 1 }, { uid: '2233445566778899AABBCCDD', sid: 2 }],
               started: '2026-12-22T10:15:00.000Z' };
const st = { phase: 'data', error: '', att: 44, sentFrames: 96, sentBytes: 576, totalBytes: 1000,
             nodes: [{ uidHex: '112233445566778899AABBCC', sid: 1, sidOk: true, session: 'accepted', ackSeq: 64, progress: 60, end2: null, nak: null },
                     { uidHex: '2233445566778899AABBCCDD', sid: 2, sidOk: true, session: 'accepted', ackSeq: 64, progress: 60, end2: null, nak: null }] };

let j = J.make(info, st, '2026-12-22T10:15:10.000Z');
ok('J1 a running journal says state=running, ok=null', j.state === 'running' && j.ok === null);
ok('J2 it carries batch, plan, session, pack, attempt and per-node state',
   j.batch === info.batch && j.plan === info.plan && j.session === 1 && j.pack.name === 'design.pkr' &&
   j.attempt.last === 44 && j.nodes.length === 2 && j.nodes[0].ackSeq === 64 && j.nodes[0].progress === 60);
ok('J3 j1 is open, a closed one is not', J.isOpen(j) === true && J.isOpen(J.close(j, true, '', 'x')) === false);
ok('J4 write + read round trip', J.write(file, j) && J.read(file).phase === 'data' && J.read(file).nodes[1].sid === 2);
ok('J5 the tmp file is gone (atomic rename)', !fs.existsSync(file + '.tmp'));

/* a host restart: the process dies, the journal stays 'running' -> recovery required */
ok('J6 an unclosed journal after a restart is still open', J.isOpen(J.read(file)) === true);
const closed = J.close(j, false, 'DATA NAK from 2233', '2026-12-22T10:16:00.000Z');
J.write(file, closed);
ok('J7 a closed journal carries the outcome and is not open',
   J.read(file).state === 'closed' && J.read(file).ok === false && /NAK/.test(J.read(file).error) && J.isOpen(J.read(file)) === false);
fs.writeFileSync(file, '{"format":2,"state":"running"}');
ok('J8 a journal of another format is not trusted', J.read(file) === null && !J.isOpen(J.read(file)));
ok('J9 a missing journal is null, not an error', J.read(path.join(dir, 'nope.json')) === null);

/* ---------------------------------------------------------------- batch-plan validation ------------- */
function pk(byte) {
  const d = Buffer.alloc(30, byte);
  return Buffer.concat([Buffer.from('PK02', 'latin1'), Buffer.from([1, 1]), Buffer.from([d.length & 255, (d.length >> 8) & 255, 0, 0]), d]);
}
const b64 = b => b.toString('base64');
const node = (uid, pack, sid) => ({ uid, sid: sid === undefined ? 1 : sid, packName: 'design.pkr', pack: b64(pack) });
const U1 = '112233445566778899AABBCC', U2 = '2233445566778899AABBCCDD', U3 = '33445566778899AABBCCDDEE';

let v = P.validate({ nodes: [node(U1, pk(1)), node(U2, pk(1))] });
ok('P1 one shared pack on every node is accepted', v.ok === true && v.nodes.length === 2 && v.pack.objects === 1, v.error);
ok('P2 the node indexes are 1..N in plan order (the uploader assigns SID 1..N from them)',
   v.nodes[0].index === 1 && v.nodes[1].index === 2);
ok('P3 a different pack on a node is refused (V4.6 is one broadcast stream)',
   P.validate({ nodes: [node(U1, pk(1)), node(U2, pk(2))] }).ok === false &&
   /same pack/.test(P.validate({ nodes: [node(U1, pk(1)), node(U2, pk(2))] }).error));
ok('P4 a different session id is refused',
   P.validate({ nodes: [node(U1, pk(1), 1), node(U2, pk(1), 2)] }).ok === false);
ok('P5 two UIDs that share uid[0..3] are refused',
   P.validate({ nodes: [node('AABBCCDD0000111122223333', pk(1)), node('AABBCCDD4444555566667777', pk(1))] }).ok === false);
ok('P6 a bad UID / empty node list / >64 nodes are refused',
   P.validate({ nodes: [node('XYZ', pk(1))] }).ok === false &&
   P.validate({ nodes: [] }).ok === false &&
   P.validate({ nodes: new Array(65).fill(0).map((_, i) => node((0x10000000 + i).toString(16).toUpperCase().padStart(8, '0') + 'A1B2C3D4E5F60718', pk(1))) }).ok === false);
let big = [];
for (let i = 0; i < 64; i++) {
  big.push(node((0x10000000 + i * 0x01010101).toString(16).toUpperCase().padStart(8, '0').slice(-8) + 'A1B2C3D4E5F60718', pk(1)));
}
ok('P7 64 nodes (the maximum) are accepted', P.validate({ nodes: big }).ok === true, P.validate({ nodes: big }).error);
ok('P8 a pack that is not a PK01/PK02 blob is refused', P.validate({ nodes: [node(U1, Buffer.from('NOPE00000000'))] }).ok === false);

try { fs.rmSync(dir, { recursive: true, force: true }); } catch (e) { }
console.log('  ' + pass + ' passed, ' + fail + ' failed');
for (const f of fails) console.log('  FAIL: ' + f);
console.log(fail ? ('RESULT: ' + fail + ' FAILED') : 'RESULT: all pass');
process.exit(fail ? 1 : 0);
