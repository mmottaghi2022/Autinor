/*
 *  v44-attempt.test.js -- offline tests for the V4.4 attempt counter (tools/v44-attempt.js), fail closed.
 *  Everything runs in a temporary directory; no hardware, no dongle, no repository file is touched.
 *
 *      node work/v36/host/v44-attempt.test.js        exit 0 = all pass, 1 = a failure
 */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const A = require('../../../tools/v44-attempt.js');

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

const root = fs.mkdtempSync(path.join(os.tmpdir(), 'v44-test-'));
let n = 0;
function freshDir() { const d = path.join(root, 'd' + (++n)); fs.mkdirSync(d, { recursive: true }); return d; }

/* ------------------------------------------------------------- missing file ---------------------- */
let dir = freshDir();
eq('A1 a missing counter file is "unprovisioned"', A.load(dir).status, 'unprovisioned');
eq('A2 allocate refuses on an unprovisioned counter', A.allocate(dir).ok, false);
eq('A3 the refused allocate did not create the file', fs.existsSync(A.counterFile(dir)), false);
eq('A4 provision without --confirm is refused', A.provision(dir, {}).reason, 'confirm');

/* ------------------------------------------------------------- provisioning --------------------- */
dir = freshDir();
ok('B1 provision with --confirm on a new installation works', A.provision(dir, { confirm: true }).ok === true);
let st = A.load(dir);
eq('B2 the counter is now ok, last 0, idle', [st.status, st.last, st.state], ['ok', 0, 'idle']);
ok('B3 a series id is recorded', /^[0-9A-Za-z-]+$/.test(st.series));
eq('B4 a second plain provision is refused (already provisioned)', A.provision(dir, { confirm: true }).reason, 'exists');

dir = freshDir();
fs.writeFileSync(path.join(dir, 'v36-gen.txt'), '17');            /* this host has run uploads before */
eq('B5 a host that has run before must retire, not provision', A.provision(dir, { confirm: true, genFileExists: true }).reason, 'established');
ok('B6 --retire-attempt-series is accepted with --confirm', A.retire(dir, { confirm: true, genFileExists: true }).ok === true);
eq('B7 retire without confirm is refused', A.retire(dir, { genFileExists: true }).reason, 'confirm');

/* ------------------------------------------------------------- allocation ----------------------- */
dir = freshDir();
A.provision(dir, { confirm: true });
const a1 = A.allocate(dir);
eq('C1 first allocation is id 1', [a1.ok, a1.id], [true, 1]);
eq('C2 the counter is state=allocating after allocation', A.load(dir).state, 'allocating');
eq('C3 a second allocate while allocating is refused (crash window)', A.allocate(dir).reason, 'allocating');
eq('C4 finish returns the counter to idle', A.finish(dir).ok, true);
eq('C5 idle again, last still 1', [A.load(dir).state, A.load(dir).last], ['idle', 1]);
const a2 = A.allocate(dir);
eq('C6 next allocation is id 2 (never reused)', a2.id, 2);
A.finish(dir);

/* crash point: state=allocating is what a crash between allocate and finish leaves behind */
dir = freshDir();
A.provision(dir, { confirm: true });
A.allocate(dir);                                                  /* "crash" here */
eq('D1 a crash after allocate reads as allocating', A.load(dir).status, 'allocating');
eq('D2 and every identified upload is refused until recovery', A.allocate(dir).ok, false);
eq('D3 finish (the operator release) returns it to idle', A.finish(dir).ok, true);
eq('D4 the aborted id is NOT reused: the next id is 2', A.allocate(dir).id, 2);
A.finish(dir);

/* crash point: a torn/corrupt file */
dir = freshDir();
A.provision(dir, { confirm: true });
fs.writeFileSync(A.counterFile(dir), 'format=1\nseries=\nlast=oops\nstate=idle\n');
eq('E1 a corrupt counter is reported corrupt', A.load(dir).status, 'corrupt');
eq('E2 allocate refuses on a corrupt counter', A.allocate(dir).ok, false);
fs.writeFileSync(A.counterFile(dir), 'format=99\nseries=X\nlast=5\nstate=idle\n');
eq('E3 an unknown format is corrupt', A.load(dir).status, 'corrupt');
fs.writeFileSync(A.counterFile(dir), 'format=1\nseries=X\nlast=70000\nstate=idle\n');
eq('E4 an out-of-range last is corrupt', A.load(dir).status, 'corrupt');

/* exhaustion: never wraps */
dir = freshDir();
A.provision(dir, { confirm: true });
let txt = fs.readFileSync(A.counterFile(dir), 'utf8').replace('last=0', 'last=65535');
fs.writeFileSync(A.counterFile(dir), txt);
const ex = A.allocate(dir);
eq('F1 allocate at last=65535 refuses (exhausted)', ex.reason, 'exhausted');
eq('F2 the counter is marked recovery', A.load(dir).status, 'recovery');
eq('F3 a recovery counter refuses every allocate', A.allocate(dir).ok, false);
ok('F4 markRecovery is refused on a recovery counter', A.markRecovery(dir).ok === false);

/* ------------------------------------------------------------- state transitions --------------- */
dir = freshDir();
A.provision(dir, { confirm: true });
A.allocate(dir);
eq('G1 markRecovery from allocating works', A.markRecovery(dir).ok, true);
eq('G2 the counter is recovery', A.load(dir).status, 'recovery');
eq('G3 finish refuses on a recovery counter', A.finish(dir).ok, false);

/* ------------------------------------------------------------- lock ----------------------------- */
dir = freshDir();
const held = A.acquireLock(dir, 'v44', process.pid);
ok('H1 the first acquire succeeds', held.ok === true);
const again = A.acquireLock(dir, 'v44', process.pid);
eq('H2 a second acquire is refused while the holder is alive', again.ok, false);
eq('H3 the holder is reported', [again.holder.kind, again.holder.pid], ['v44', process.pid]);
ok('H4 a legacy kind is excluded the same way', A.acquireLock(dir, 'can', process.pid).ok === false);
ok('H5 release by the holder works', A.releaseLock(dir, process.pid) === true);
ok('H6 the lock is free again', A.readLock(dir) === null);
fs.writeFileSync(A.lockFile(dir), 'kind=can\npid=2147483000\nstarted=x\n');
ok('H7 a lock whose pid is gone is stale and removed', A.readLock(dir) === null && fs.existsSync(A.lockFile(dir)) === false);
ok('H8 a fresh acquire works after the stale lock was cleared', A.acquireLock(dir, 'v44', process.pid).ok === true);
A.releaseLock(dir, process.pid);

/* ------------------------------------------------------------- atomic write --------------------- */
dir = freshDir();
A.provision(dir, { confirm: true });
A.allocate(dir);
ok('I1 writeAtomic leaves no .tmp behind', fs.existsSync(A.counterFile(dir) + '.tmp') === false);
ok('I2 the file parses back', A.parse(fs.readFileSync(A.counterFile(dir), 'utf8')).ok === true);
ok('I3 pidAlive(own pid) is true', A.pidAlive(process.pid) === true);
ok('I4 pidAlive(0) is false', A.pidAlive(0) === false);

try { fs.rmSync(root, { recursive: true, force: true }); } catch (e) { }

console.log('v44-attempt.test.js: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { fails.forEach(x => console.log('  FAIL ' + x)); process.exit(1); }
process.exit(0);

