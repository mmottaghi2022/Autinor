#!/usr/bin/env node
/*
 *  lcd-can-v46-floor.js -- set ONE node's NODE FLOOR (APPLY_FLOOR) over CAN, the V4.6 way.
 *
 *      node tools/lcd-can-v46-floor.js --uid <24 hex> --floor <0..63>
 *                                      [--gen N] [--ses 1..127] [--host ip] [--port 8090] [--raw]
 *
 *  The legacy frame (OP_APPLY 0x05 05 <floor> ... on 0x2A0, no session - what the CAN doctor's menu
 *  button and Set-LcdFloorCan send) is REFUSED by V4.6 on CAN: OP_APPLY needs a LIVE session and
 *  f[7] == the session id (proto.c:1180-1192 -> NAK_BAD_SESSION).  So this tool does the V4.6 sequence
 *  for one node at a time:
 *
 *    100 kbit/s  'S' trio   SID_LO + SID_HI + SID_SET 1   -> SID_ACK (sid 1 + uid[0..3])
 *                'P' tag 0  BROADCAST wake: EVERY node on the bus leaves 100 kbit/s (a node left at 100
 *                           error-flags every 500 kbit/s frame - the V4.6i lesson).  Only the target
 *                           holds a SID, so only it answers TARGET_SID.
 *    500 kbit/s  TARGET_SID [0x10, sid lo, sid hi, ses|op<<7, gen lo, gen hi, 0, 0]
 *                           -> 0x2A1 status 0x8B detail 0 (ACCEPT); detail 3 (STALE_GEN) retries with
 *                              gen +1, +2, +4 ... (the node's persisted generation may be ahead)
 *                OP_APPLY   [0x05, 5 (APPLY_FLOOR), floor, 0,0,0,0, ses] -> ACK (status 0)
 *    APPLY clears the SID and returns the node to the field rate by itself (proto.c:1202-1217).  The
 *    other woken nodes stay at 500 kbit/s until PROG_IDLE_MS (30 s) of silence, so the tool waits that
 *    out and confirms the clean bus with a targeted PING at 100 kbit/s before it exits (≈ 45 s a node).
 *
 *  Exit: 0 floor written and acknowledged, 1 failed, 4 bad arguments, 5 no SID_ACK, 6 no wake answer,
 *        7 no session ACCEPT, 8 APPLY not acknowledged.
 */
'use strict';

const fs = require('fs');
const path = require('path');
const net = require('net');
const U = require('./uid-core.js');
const K = require('./v46-core.js');
const C = require('./v44-core.js');

const OUT = path.join(__dirname, 'out');
const GEN_FILE = path.join(OUT, 'v36-gen.txt');
const HOST_FILE = path.join(OUT, 'ican-wifi.txt');
const HOST_LOCK = path.join(OUT, 'v36-link.lock');
const COOLDOWN_MS = 6000;
const SCMD = { 100: 'S3', 500: 'S6' };

const opt = { uid: '', floor: -1, gen: 0, ses: 1, host: '', port: 8090, raw: false };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const say = s => console.log(s);
function die(code, msg) { console.error('ERROR: ' + msg); process.exit(code); }

{
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const val = () => { if (i + 1 >= argv.length) die(4, 'missing value for ' + a); return argv[++i]; };
    if (a === '--uid') opt.uid = val();
    else if (a === '--floor') opt.floor = parseInt(val(), 10);
    else if (a === '--gen') opt.gen = parseInt(val(), 10) & 0xFFFF;
    else if (a === '--ses') opt.ses = parseInt(val(), 10);
    else if (a === '--host') opt.host = val();
    else if (a === '--port') opt.port = parseInt(val(), 10);
    else if (a === '--raw') opt.raw = true;
    else if (a === '-h' || a === '--help') {
      say('usage: lcd-can-v46-floor.js --uid <24 hex> --floor <0..63> [--gen N] [--ses 1..127] [--host ip] [--port 8090]');
      process.exit(0);
    } else die(4, 'unknown argument ' + a);
  }
}
if (!opt.uid) die(4, 'need --uid <24 hex>');
if (!(opt.floor >= 0 && opt.floor <= 63)) die(4, 'need --floor 0..63');
if (!(opt.ses >= 1 && opt.ses <= 127)) die(4, '--ses must be 1..127');

let UIDB;
try { UIDB = K.uid12(opt.uid); } catch (e) { die(4, 'uid: ' + e.message); }
const TAG = U.tagOf(UIDB) >>> 0;
const SID = 1;

function hostDefault() {
  if (opt.host) return opt.host;
  try { const m = /(\d{1,3}(?:\.\d{1,3}){3})/.exec(fs.readFileSync(HOST_FILE, 'utf8')); if (m) return m[1]; } catch (e) { }
  return '192.168.1.52';
}
function readGen() {
  let g = 0;
  try { g = parseInt(fs.readFileSync(GEN_FILE, 'utf8').trim(), 10) & 0xFFFF; } catch (e) { }
  return g;
}
function saveGen(g) { try { fs.mkdirSync(OUT, { recursive: true }); fs.writeFileSync(GEN_FILE, String(g)); } catch (e) { } }

/* ------------------------------------------------------------------ transport (SLCAN over TCP) --- */
let sock = null, rxbuf = '', rx = [];
function onLine(ln) {
  const f = U.parseSlcan(ln);
  if (!f || f.type !== 'frame') return;
  if (f.id !== K.ID_DOWN && f.id !== K.ID_DISC) return;   /* 0x2A1 answers and 0x7E0 discovery/wake only */
  if (opt.raw) say('RX ' + f.bytes.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join(' '));
  rx.push({ id: f.id, bytes: f.bytes, at: Date.now() });
}
function tx(id, bytes) {
  if (opt.raw) say('TX ' + id.toString(16).toUpperCase() + ' ' + bytes.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join(' '));
  sock.write(U.slcanLine(id, bytes) + '\r');
}
/* wait for the first received frame `pred` accepts (and take it out of the list) */
function await0(pred, ms) {
  return new Promise(res => {
    const t0 = Date.now();
    (function poll() {
      for (let i = 0; i < rx.length; i++) if (pred(rx[i])) { const f = rx.splice(i, 1)[0]; return res(f); }
      if (Date.now() - t0 >= ms) return res(null);
      setTimeout(poll, 5);
    })();
  });
}

function markDongleUsed() { try { fs.writeFileSync(HOST_LOCK, String(Date.now())); } catch (e) { } }
async function waitDongleFree() {
  let age = Infinity;
  try { age = Date.now() - fs.statSync(HOST_LOCK).mtimeMs; } catch (e) { }
  if (age < COOLDOWN_MS) {
    say('  link: the dongle served a client ' + Math.round(age / 1000) + ' s ago - waiting ' +
        Math.ceil((COOLDOWN_MS - age) / 1000) + ' s');
    await sleep(COOLDOWN_MS - age);
  }
}
async function openAt(rate) {
  const scmd = SCMD[rate] || 'S6';
  const CONNECT_MS = 8000;        /* a dongle that is off answers nothing at all - a bare connect() then
                                     waits for the OS (~60 s per try) and blocks the 8092 route for minutes */
  let err = null;
  for (let t = 0; t < 3; t++) {
    await waitDongleFree();
    try {
      sock = new net.Socket();
      sock.setNoDelay(true);
      sock.on('data', d => {
        rxbuf += d.toString('latin1');
        let i;
        while ((i = rxbuf.indexOf('\r')) >= 0) { const ln = rxbuf.slice(0, i).trim(); rxbuf = rxbuf.slice(i + 1); onLine(ln); }
      });
      sock.on('error', e => say('LINK error: ' + e.message));
      await new Promise((res, rej) => {
        const tm = setTimeout(() => { rej(new Error('connect timeout after ' + CONNECT_MS + ' ms')); }, CONNECT_MS);
        sock.once('connect', () => { clearTimeout(tm); res(); });
        sock.once('error', (e) => { clearTimeout(tm); rej(e); });
        sock.connect(opt.port, hostDefault());
      });
      err = null; markDongleUsed(); break;
    } catch (e) {
      err = e;
      try { sock.destroy(); } catch (e2) { }
      sock = null; markDongleUsed(); await sleep(500);
    }
  }
  if (err) throw new Error('cannot reach the CAN dongle ' + hostDefault() + ':' + opt.port + ' (' + err.message +
                           ') - is the dongle powered? (the upload server and the GUI share this link)');
  rx = []; rxbuf = '';
  for (const c of ['C', scmd, 'O']) { sock.write(c + '\r'); await sleep(200); }
  await sleep(400);
}
function politeClose(s) {
  return new Promise(res => {
    let done = false;
    const fin = (clean) => { if (!done) { done = true; res(!!clean); } };
    s.once('close', () => fin(true));
    s.once('end', () => fin(true));
    try { s.end(); } catch (e) { fin(false); }
    setTimeout(() => fin(false), 2000);
  });
}
async function closeLink() {
  if (!sock) return;
  const s = sock; sock = null;
  try { s.write('C\r'); await sleep(150); } catch (e) { }
  if (await politeClose(s)) { try { s.destroy(); } catch (e) { } }
  markDongleUsed();
}
/* a targeted PING answered = a node listening at THIS rate (the rate-sensitive probe, milestone §8) */
async function pingProbe(ms) {
  rx = [];
  tx(K.ID_UP, K.buildPing(TAG));
  const f = await await0(x => x.id === K.ID_DOWN && x.bytes[0] === 2, ms);
  return !!f;
}
/* the probe is repeated on the SAME link: the first frame after 'O' can be lost before the dongle has
   settled, and a re-open is what the dongle takes badly (it refuses connections for a few seconds after
   a client leaves, and a client that comes straight back can wedge its SLCAN task for good).  So the
   link is opened ONCE per rate and a missed probe is reported, not "fixed" by reconnecting - the
   SID_ACK (100 kbit/s) and the session ACCEPT (500 kbit/s) say whether the link really works. */
async function confirmRate(perMs) {
  for (let i = 0; i < 3; i++) {
    if (await pingProbe(perMs)) return true;
    await sleep(200);
  }
  return false;
}
async function openLink(rate) {
  const at = hostDefault() + ':' + opt.port;
  await openAt(rate);
  if (await confirmRate(700)) { say('LINK ' + rate + ' kbit/s on ' + at + ' (rate confirmed: the node answered a PING)'); return true; }
  say('LINK ' + rate + ' kbit/s on ' + at + ' opened, but NO node answered a PING (rate not confirmed - continuing)');
  return false;
}

/* ------------------------------------------------------------------ the V4.6 sequence ----------- */
async function main() {
  say('V4.6 floor write: uid ' + opt.uid.toUpperCase() + '  tag 0x' + TAG.toString(16).toUpperCase() +
      '  ->  floor ' + opt.floor + '   (session ' + opt.ses + ')');

  /* 1. field rate: SID assignment ('S' trio on 0x7E0) */
  await openLink(100);
  let sidOk = false;
  for (let t = 0; t < 3 && !sidOk; t++) {
    rx = [];
    tx(K.ID_DISC, K.buildSidLo(UIDB)); await sleep(40);
    tx(K.ID_DISC, K.buildSidHi(UIDB)); await sleep(40);
    tx(K.ID_DISC, K.buildSidSet(SID));
    const f = await await0(x => {
      if (x.id !== K.ID_DISC) return false;
      const a = K.parseSidAck(x.bytes);
      return a.ok && a.sid === SID && a.tag === TAG;
    }, 700);
    if (f) sidOk = true;
  }
  if (!sidOk) { await closeLink(); die(5, 'no SID_ACK - the node did not take SID ' + SID + ' (is it at 100 kbit/s and on this bus?)'); }
  say('  SID ' + SID + ' assigned (SID_ACK with uid[0..3])');

  /* 2. wake EVERY node on the bus: ONE BROADCAST 'P' (tag 0 = every node, proto.c:1983), the V4.6i
     lesson.  Waking only the target leaves the other nodes at 100 kbit/s and they error-flag every
     500 kbit/s frame ("the bus is MIXED").  Only the target holds a SID (ours), so TARGET_SID can
     open a session on it alone; the other nodes were never given a SID and, with no live session,
     they ignore the DATA frames and fall back to 100 kbit/s after PROG_IDLE_MS of silence. */
  tx(K.ID_DISC, K.buildWake(0));
  await sleep(400);
  say('  broadcast wake sent - every node on the bus leaves 100 kbit/s');

  /* 3. programming rate: TARGET_SID -> session (500 kbit/s only).  openLink() re-opens the link as a
     FRESH connection at 500 kbit/s (an in-place rate change is unreliable) and confirms the rate with a
     targeted PING - answered only at 500 kbit/s.  No re-open on a missed probe: the session ACCEPT
     below is the real answer. */
  await closeLink(); await sleep(300);
  await openLink(500);
  let gen = opt.gen || readGen();
  const nextGen = () => { gen = (gen >= 65535) ? 1 : gen + 1; saveGen(gen); return gen; };
  const bumpGen = (step) => { gen += step; while (gen > 65535) gen -= 65535; if (gen < 1) gen = 1; saveGen(gen); return gen; };
  let acc = null, stepN = 1;
  for (let t = 0; t < 6 && !acc; t++) {
    const g = (stepN > 1) ? bumpGen(stepN) : nextGen();
    rx = [];
    tx(K.ID_UP, K.buildTargetSid(SID, opt.ses, g, 1));
    const f = await await0(x => {
      if (x.id !== K.ID_DOWN || x.bytes[0] !== C.STS.SESSION) return false;
      const a = K.parseSessionAnswer(x.bytes);
      return a.ok && a.op === K.OP_TARGET_SID && a.tag === TAG;
    }, 700);
    if (!f) { say('  TARGET_SID gen ' + g + ': no answer'); continue; }
    const a = K.parseSessionAnswer(f.bytes);
    if (a.detail === 0) { acc = true; say('  session open (SES_ACCEPT), gen ' + g); break; }
    say('  TARGET_SID gen ' + g + ': SES ' + a.detail + (a.detail === 3 ? ' (generation stale - retrying newer)' : ''));
    if (a.detail === 3) { stepN *= 2; continue; }
    break;
  }
  if (!acc) { await closeLink(); die(7, 'no session ACCEPT (TARGET_SID refused or unanswered)'); }

  /* 4. OP_APPLY APPLY_FLOOR with the session id in d7 - RETRIED.
     Measured 2026-12-29 14:52: this bench's dongle link drops single frames (the session above only
     opened on the 6th TARGET_SID attempt, gens 1619..1623 silent), and the single APPLY got no ACK.
     The node answers every APPLY (ACK 0, or NAK BAD_SESSION/ATTEMPT after the session is gone), so a
     repeat is harmless: once APPLY has been taken the session is dropped and the extra frame is
     ignored (op_needs_session) - it cannot apply twice. */
  let acked = false, a2 = null;
  for (let t = 0; t < 3 && !acked; t++) {
    rx = [];
    tx(K.ID_UP, C.buildApply(C.APPLY.FLOOR, opt.floor, opt.ses));
    const f2 = await await0(x => {
      if (x.id !== K.ID_DOWN) return false;
      if (x.bytes[0] !== C.STS.ACK && x.bytes[0] !== C.STS.NAK) return false;
      const a = K.parseAckNak(x.bytes);
      return a.ok && a.op === C.OP.APPLY && a.tag === TAG;
    }, 900);
    if (!f2) { say('  APPLY_FLOOR try ' + (t + 1) + ': no ACK'); continue; }
    a2 = K.parseAckNak(f2.bytes);
    if (a2.ack) { acked = true; break; }
    say('  APPLY_FLOOR refused: NAK ' + a2.detail);
    break;                                   /* a NAK is the node's answer: no point repeating */
  }
  if (!acked) {
    await closeLink();
    die(8, a2 ? ('APPLY_FLOOR refused: NAK ' + a2.detail)
              : 'APPLY_FLOOR sent 3 times but no ACK from the node - check the floor in the doctor (0x7E0 answer carries it): the node may have taken it and lost only the answer');
  }
  say('  APPLY_FLOOR ' + opt.floor + ' acknowledged -> the node saved the floor, dropped its SID and is back at 100 kbit/s');

  /* 5. the OTHER woken nodes are still at 500 kbit/s until PROG_IDLE_MS (30 s) of silence (proto.c:1932
     extends the window on every frame).  A mixed bus answers nothing, so the tool WAITS here: the next
     action (another floor write, an identify scan, a batch) then starts from a clean all-100 kbit/s bus,
     and the targeted PING at the end is the proof. */
  await closeLink();
  say('  waiting 32 s for the other woken node(s) to fall back to 100 kbit/s (PROG_IDLE_MS 30 s) ...');
  await sleep(32000);
  if (await openLink(100)) say('  bus clean: the node answers a PING at 100 kbit/s again');
  else say('  the node did not answer at 100 kbit/s yet - the bus may need a few more seconds of silence');
  await closeLink();
  say('DONE uid ' + opt.uid.toUpperCase() + ' floor ' + opt.floor);
  return 0;
}

main().then(c => process.exit(c || 0)).catch(e => { try { closeLink(); } catch (e2) { } die(1, e && e.message ? e.message : String(e)); });

