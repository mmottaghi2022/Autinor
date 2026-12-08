/*
 *  v36-upload.test.js -- proves tools/lcd-can-v36-upload.js without hardware.
 *
 *      node work/v36/host/v36-upload.test.js        exit 0 = all pass
 *
 *  A mock V3.6 node (mock-node.js) listens on a real TCP socket and speaks the same SLCAN text protocol the
 *  dongle would. The sender is spawned exactly as the GUI will spawn it: no CAN bus, no dongle, no COM port.
 */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const mock = require('./mock-node.js');

const HERE = __dirname;
const TOOL = path.resolve(HERE, '..', '..', '..', 'tools', 'lcd-can-v36-upload.js');
const UID_OK  = '92B947543138350141323433';
const UID_BAD = '92B947543138353041323433';       // byte 7 = 0x30 instead of 0x01
const UID_TEN = '92B94754313835014132';

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail ? '   [' + String(detail).slice(0, 160) + ']' : '')); }
}

function buildPack(file) {
  const o1 = Buffer.concat([Buffer.from('SET1', 'latin1'), Buffer.from([0, 1, 2, 3, 4, 5])]);
  const o2 = Buffer.concat([Buffer.from('ARR1', 'latin1'), Buffer.alloc(9, 0xA5)]);
  const objs = [{ id: 4, data: o1 }, { id: 5, data: o2 }];
  const parts = [Buffer.from('PK02', 'latin1'), Buffer.from([objs.length])];
  for (const o of objs) {
    const len = Buffer.alloc(4); len.writeUInt32LE(o.data.length, 0);
    parts.push(Buffer.from([o.id]), len, o.data);
  }
  fs.writeFileSync(file, Buffer.concat(parts));
  return objs;
}

const MODES = ['MOCK_NO_ACCEPT', 'MOCK_OLD_FW', 'MOCK_SILENT'];

/* The child must run ASYNCHRONOUSLY: spawnSync would block this process's event loop, and the mock node lives
   in this process - a blocked loop means the mock never accepts or answers, and the child waits for a reply
   that cannot come. (That cost one debugging round; the symptom was a 60 s timeout with no output.) */
function run(envShim, extraArgs) {
  return new Promise(resolve => {
    const tmp = path.join(os.tmpdir(), 'v36-pack-' + Date.now() + '.bin');
    const objs = buildPack(tmp);
    const prev = {};
    for (const k of MODES) { prev[k] = process.env[k]; if (envShim[k]) process.env[k] = envShim[k]; else delete process.env[k]; }
    mock.start(0, (server, st, port) => {
      const argv = [TOOL, tmp, '--uid', UID_OK, '--host', '127.0.0.1', '--port', String(port),
                    '--kbps', '500', '--gen', '1000'].concat(extraArgs || []);
      const ch = spawn(process.execPath, argv, { stdio: ['ignore', 'pipe', 'pipe'] });
      let out = '';
      ch.stdout.on('data', d => { out += d.toString(); });
      ch.stderr.on('data', d => { out += d.toString(); });
      const timer = setTimeout(() => { try { ch.kill(); } catch (e) { } }, 45000);
      ch.on('close', code => {
        clearTimeout(timer);
        try { server.close(); } catch (e) { }
        for (const k of MODES) { if (prev[k] === undefined) delete process.env[k]; else process.env[k] = prev[k]; }
        try { fs.unlinkSync(tmp); } catch (e) { }
        resolve({ code, out, st, objs });
      });
    });
  });
}

(async () => {
  /* 1. the happy path: session opens, both objects commit, APPLY is acked -------------------- */
  const a = await run({});
  ok('A1 exit 0', a.code === 0, 'exit ' + a.code + ' out ' + a.out);
  ok('A2 the session opened (8B 00 seen)', /8B 00 SES_ACCEPT/.test(a.out), a.out);
  ok('A3 TARGET was answered with 8B 01', /8B 01 SES_UID/.test(a.out), a.out);
  ok('A4 both objects committed', /2 committed, 0 failed/.test(a.out),
     (a.out.split('\n').filter(l => /RESULT/.test(l)).join('') || a.out));
  ok('A5 the mock received both objects', a.st.objects.length === 2, 'got ' + a.st.objects.length);
  ok('A6 the bytes arrived intact',
     a.st.objects.length === 2 && Buffer.from(a.st.objects[0].data).equals(a.objs[0].data) &&
     Buffer.from(a.st.objects[1].data).equals(a.objs[1].data), 'payload mismatch');
  ok('A7 APPLY carried the session id and was accepted', a.st.applied === 1, 'applied=' + a.st.applied);
  ok('A8 no NAK was issued at all', a.st.naks.length === 0, 'naks: ' + a.st.naks.join(','));

  /* 2. a node that never accepts: stop, do not write a single object ------------------------- */
  const b = await run({ MOCK_NO_ACCEPT: '1' });
  ok('B1 exit 3 (no session)', b.code === 3, 'exit ' + b.code);
  ok('B2 it says no session', /no session/.test(b.out), b.out);
  ok('B3 nothing was committed', b.st.objects.length === 0, 'objects: ' + b.st.objects.length);

  /* 3. wrong UID byte: the node answers 8B 02 and the tool reports it ------------------------ */
  const c = await run({}, ['--uid', UID_BAD]);
  ok('C1 exit 3', c.code === 3, 'exit ' + c.code + ' ' + c.out);
  ok('C2 SES_UID_BAD is reported by name', /SES_UID_BAD/.test(c.out), c.out);
  ok('C3 nothing committed', c.st.objects.length === 0);

  /* 4. a V2 node: TARGET is an unknown opcode -> NAK 1 --------------------------------------- */
  const d = await run({ MOCK_OLD_FW: '1' });
  ok('D1 exit 3', d.code === 3, 'exit ' + d.code + ' ' + d.out);
  ok('D2 the NAK is surfaced', /NAK 1|bad opcode/i.test(d.out), d.out);

  /* 5. silence: no IDENT -> a clear message, not a hang -------------------------------------- */
  const e = await run({ MOCK_SILENT: '1' });
  ok('E1 exit 3', e.code === 3, 'exit ' + e.code);
  ok('E2 it says the node did not answer', /no IDENT/.test(e.out), e.out);

  /* 6. --dry: parses the pack, opens nothing ------------------------------------------------- */
  const tmp = path.join(os.tmpdir(), 'v36-dry-' + Date.now() + '.bin');
  buildPack(tmp);
  const f = spawnSync(process.execPath, [TOOL, tmp, '--uid', UID_OK, '--dry'], { encoding: 'utf8', timeout: 20000 });
  try { fs.unlinkSync(tmp); } catch (x) { }
  ok('F1 --dry exits 0', f.status === 0, 'exit ' + f.status);
  ok('F2 --dry says nothing was transmitted', /nothing was transmitted/.test(f.stdout || ''));
  ok('F3 --dry never opens the bus', !/bus S\d/.test(f.stdout || ''));

  /* 7. a 10-byte UID is refused before anything else ----------------------------------------- */
  const g = spawnSync(process.execPath, [TOOL, 'x.bin', '--uid', UID_TEN], { encoding: 'utf8', timeout: 20000 });
  ok('G1 a short UID exits 4 with the reason', g.status === 4 && /12 bytes/.test(g.stderr || ''),
     g.status + ' ' + (g.stderr || ''));

  console.log('v36-upload.test.js: ' + pass + ' passed, ' + fail + ' failed');
  if (fail) { fails.forEach(x => console.log('  FAIL ' + x)); process.exit(1); }
  process.exit(0);
})().catch(e => { console.error('harness: ' + e.message); process.exit(2); });

