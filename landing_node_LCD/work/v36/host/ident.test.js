/*
 *  ident.test.js -- V3.6 (A1) integration tests for the REAL tool: tools/lcd-can-ident.js
 *
 *      node work/v36/host/ident.test.js      exit 0 = all pass, 1 = a failure
 *
 *  No dongle, no CAN frame, no socket: the tool's runtime is guarded by `require.main === module`, so
 *  requiring it here executes only the pure surface (parseArgs / buildSessionFrames / tagOf). The black-box
 *  cases spawn the CLI with arguments that make it exit at parse time, before a socket exists.
 */
'use strict';
const path = require('path');
const fs = require('fs');
const { spawnSync } = require('child_process');

const HERE = __dirname;
const TOOL = path.resolve(HERE, '..', '..', '..', 'tools', 'lcd-can-ident.js');
const M = require(TOOL);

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

const UID_WIRE = '92B947543138350141323433';
const UID_TEN  = '92B94754313835014132';              // what discovery alone can prove

/* ============================================================ A. defaults are unchanged ========== */
const d = M.parseArgs([]).opt;
eq('A1 host default', d.host, '');
eq('A2 port default', d.port, 8090);
eq('A3 kbps default', d.kbps, 500);
eq('A4 tag default', d.tag, null);
eq('A5 gen default', d.gen, null);
eq('A6 sid default', d.sid, null);
eq('A7 op default', d.op, 1);
eq('A8 rounds default', d.rounds, 12);
ok('A9 all boolean switches default false',
   !d.session && !d.deselect && !d.expire && !d.replay && !d.staleEnd && !d.noWait && !d.mask && !d.quiet);
eq('A10 uid default', d.uid, null);
eq('A11 no parse errors for empty argv', M.parseArgs([]).errors, []);
eq('A12 SCMD map unchanged', [M.SCMD], ['S6']);

/* ============================================================ B. every pre-existing flag still parses */
const b = M.parseArgs(['--host', '10.0.0.5', '--port', '9000', '--kbps', '100', '--tag', '5447B992',
                       '--gen', '1234', '--sid', '7', '--op', '0', '--rounds', '3', '--session',
                       '--deselect', '--expire', '--replay', '--stale-end', '--no-wait', '--mask',
                       '--quiet']).opt;
eq('B1 host', b.host, '10.0.0.5');
eq('B2 port', b.port, 9000);
eq('B3 kbps', b.kbps, 100);
eq('B4 tag (hex, unsigned)', b.tag, 0x5447B992);
eq('B5 gen', b.gen, 1234);
eq('B6 sid', b.sid, 7);
eq('B7 op', b.op, 0);
eq('B8 rounds', b.rounds, 3);
ok('B9 switches', b.session && b.deselect && b.expire && b.replay && b.staleEnd && b.noWait && b.mask && b.quiet);
eq('B10 kbps 100 is accepted at parse time', [M.parseArgs(['--kbps', '100']).opt.kbps], [100]);

/* ============================================================ C. --uid: accepted forms ============ */
const c1 = M.parseArgs(['--uid', UID_WIRE]).opt;
eq('C1 uid normalised to upper case', c1.uid, UID_WIRE);
eq('C2 uidBytes is 12 bytes', c1.uidBytes.length, 12);
eq('C3 tag from the firmware byte order', '0x' + M.tagOf(c1.uidBytes).toString(16).toUpperCase(), '0x5447B992');
const c2 = M.parseArgs(['--uid', '92 B9 47 54 31 38 35 01 41 32 34 33']).opt;
eq('C4 separators tolerated', c2.uid, UID_WIRE);
eq('C5 no parse errors for a valid uid', M.parseArgs(['--uid', UID_WIRE]).errors, []);

/* ============================================================ D. --uid: rejected forms ============= */
for (const [name, val, re] of [
  ['D1 too short (discovery width)', UID_TEN, /24 hex/],
  ['D2 too long', UID_WIRE + '00', /24 hex/],
  ['D3 non-hex', '92B94754313835014132343G', /hexadecimal/],
  ['D4 empty string', '', /empty/],
]) {
  const r = M.parseArgs(['--uid', val]);
  ok(name, r.errors.length === 1 && re.test(r.errors[0]) && r.opt.uid === null, JSON.stringify(r.errors));
}
ok('D5 unknown option is reported', M.parseArgs(['--bogus']).errors.some(e => /unknown option/.test(e)));
ok('D6 a uid error does not leave a half-parsed value', M.parseArgs(['--uid', '12']).opt.uidBytes === null);
ok('D7 --help is recognised (it exits before the socket)', M.parseArgs(['--help']).opt.help === true);

/* ============================================================ E. frame construction (the real one) = */
const uid = M.parseArgs(['--uid', UID_WIRE]).opt.uidBytes;
const f = M.buildSessionFrames(uid, 1, 10000, 0);
eq('E1 TARGET', f.target, [0x0B, 0x92, 0xB9, 0x47, 0x54, 0x01, 0x10, 0x27]);
eq('E2 UID_LO = uid[0..5]', f.lo, [0x0C, 0x92, 0xB9, 0x47, 0x54, 0x31, 0x38, 0x01]);
eq('E3 UID_HI = uid[6..11]', f.hi, [0x0D, 0x35, 0x01, 0x41, 0x32, 0x34, 0x33, 0x01]);
eq('E4 all three frames are 8 bytes', [f.target.length, f.lo.length, f.hi.length], [8, 8, 8]);
const f2 = M.buildSessionFrames(uid, 5, 0x1234, 1);
eq('E5 op bit travels in d5', f2.target[5], 0x85);
eq('E6 generation little-endian', [f2.target[6], f2.target[7]], [0x34, 0x12]);
eq('E7 sid travels in the halves', [f2.lo[7], f2.hi[7]], [5, 5]);
let threwTen = false;
try { M.buildSessionFrames(uid.slice(0, 10), 1, 10000, 0); } catch (e) { threwTen = /12 UID bytes/.test(e.message); }
ok('E8 a 10-byte UID CANNOT be turned into frames', threwTen);
let threwSid = false;
try { M.buildSessionFrames(uid, 0, 10000, 0); } catch (e) { threwSid = true; }
ok('E9 sid 0 is refused by the builder', threwSid);

/* ============================================================ F. discovery vs an explicit UID ====== */
const p0 = [0x92, 0xB9, 0x47, 0x54, 0x31, 0x38];
const p1 = [0x35, 0x01, 0x41, 0x32, 0x01, 0x00];
ok('F1 the wire UID reconciles', M.U.reconcileDiscovery(p0, p1, UID_WIRE).ok === true);
const wrong = M.U.reconcileDiscovery(p0, p1, '92B947543138353041323433');
ok('F2 a wrong byte 7 is refused (no throw)', wrong.ok === false && /UID byte 7 differs/.test(wrong.errors.join(' ')));
let threwRec = false;
try { M.U.reconcileDiscovery(p0, p1, '92B947543138353041323433'); } catch (e) { threwRec = true; }
ok('F3 the refusal is a value, not an exception', threwRec === false);
ok('F4 without --uid it refuses to guess', M.U.reconcileDiscovery(p0, p1, null).ok === false);

/* ============================================================ G. the defect cannot come back ====== */
const src = fs.readFileSync(TOOL, 'utf8');
ok('G1 no undefined UID byte is indexed any more', !/uid12\[\s*1[01]\s*\]/.test(src));
ok('G2 the tool requires the shared core', /require\('\.\/uid-core/.test(src));
ok('G3 the runtime is guarded', /require\.main === module/.test(src));
ok('G4 BEL is classified', /parseSlcan\(ln\)/.test(src));
ok('G5 ACCEPT requires detail 0 (via matchAnswer)', /matchAnswer\(frames, cursor, 'accept'\)/.test(src));

/* ============================================================ H. black-box CLI paths ============== */
function cli(args) {
  return spawnSync(process.execPath, [TOOL].concat(args), { encoding: 'utf8', timeout: 15000 });
}
const h1 = cli(['--help']);
ok('H1 --help exits 0', h1.status === 0, 'status ' + h1.status);
ok('H2 --help prints the usage', /usage: lcd-can-ident\.js/.test((h1.stderr || '') + (h1.stdout || '')));
const h3 = cli(['--session', '--uid', UID_TEN]);
ok('H3 a 10-byte --uid exits 2', h3.status === 2, 'status ' + h3.status);
ok('H4 and says why', /24 hex characters/.test(h3.stderr || ''), (h3.stderr || '').split('\n')[0]);
ok('H5 and names the discovery limit', /discovery alone supplies only 20/.test(h3.stderr || ''));
const h6 = cli(['--nope']);
ok('H6 an unknown option exits 2', h6.status === 2, 'status ' + h6.status);
ok('H7 and names it', /unknown option: --nope/.test(h6.stderr || ''));

/* ---------------------------------------------------------------- summary --------------------- */
console.log('ident.test.js: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { fails.forEach(x => console.log('  FAIL ' + x)); process.exit(1); }
process.exit(0);

