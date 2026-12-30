/*
 *  lcd-can-identify.js -- find EVERY node on the programming bus (up to 64), read-only.
 *
 *      node tools/lcd-can-identify.js [--host ip] [--port 8090] [--kbps 500]
 *                                     [--max-rounds N] [--quiet N] [--raw]
 *
 *  WHY THIS EXISTS.  The identity request (0x7E0 'I' DISC_REQ, proto.h) is answered in TIME SLOTS:
 *  every node computes slot = disc_slot(uid, seed, round) & 15 (firmware proto.c) and answers its two
 *  halves (0x81 = uid[0..5], 0x82 = uid[6..9] + floor + flags) 40 ms apart per slot, so one round is
 *  16 x 40 ms = 640 ms.  Two nodes that land in the SAME slot transmit the same CAN id with different
 *  data: the frames destroy each other and the firmware sends answers once (NART - no retry), so both
 *  are lost for that round.  With 3 nodes that happens in ~18 % of the rounds; with 64 nodes almost
 *  every round.
 *
 *  The firmware takes the ROUND as an input precisely for this: a new round re-hashes every node, so
 *  a collision in one round is not a collision in the next.  This tool therefore repeats rounds with
 *  a fresh seed and the next round number, keeps every node it sees (keyed by the 10 UID bytes the
 *  wire carries), and stops when `--quiet` rounds in a row found nothing new (or after --max-rounds,
 *  or when 64 nodes are known).
 *
 *  OUTPUT (one per node, in the order found):
 *      NODE <uid10> floor <n> flags 0x<hh> round <r>
 *      SCAN round <r> nodes <n> (new <k>)     (progress)
 *      FOUND <n> node(s) in <r> round(s)
 *  and, for the FIRST node found, the legacy single-node lines the servers already parse:
 *      IDENT10 <uid10> / TAG 0x.... / FLOOR n / FLAGS 0x.. / READY .. PACK ..
 *  Exit 0 = at least one node, 3 = none.
 *
 *  READ-ONLY: no session is opened, no object, no settings, nothing is written to any node.  The
 *  dongle needs the shared link (tools\out\v36-link.lock cooldown), exactly like the uploaders.
 */
'use strict';

const fs = require('fs');
const path = require('path');
const net = require('net');
const U = require('./uid-core.js');

const OUT = path.join(__dirname, 'out');
const HOST_FILE = path.join(OUT, 'ican-wifi.txt');
const HOST_LOCK = path.join(OUT, 'v36-link.lock');
const COOLDOWN_MS = 6000;

const DISC_CHAR = 0x49;          /* 'I'                          proto.h */
const DISC_REQ   = 0x00;         /* d1: a request                proto.h */
const DISC_ANS0  = 0x81;         /* d1: uid[0..5]                proto.h */
const DISC_ANS1  = 0x82;         /* d1: uid[6..9], floor, flags  proto.h */
const DISC_ANS2  = 0x83;         /* V4.5: d1: uid[6..11] - the real second half */
const DISC_SLOTS = 16;           /* slots per round              proto.h */
const DISC_SLOT_MS = 40;         /* ms per slot                  proto.h */
const DISC_FRESH = 0x01;         /* d6 bit0: forget the last (seed,round) */
const MAX_NODES = 64;

const opt = { host: '', port: 8090, kbps: 100, maxRounds: 400, quiet: 4, raw: false };

const die = (code, msg) => { console.error('ERROR: ' + msg); process.exit(code); };
const say = s => console.log(s);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const hex2 = n => n.toString(16).toUpperCase().padStart(2, '0');

const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  const val = () => { if (i + 1 >= argv.length) die(4, 'missing value for ' + a); return argv[++i]; };
  if (a === '--host') opt.host = val();
  else if (a === '--port') opt.port = parseInt(val(), 10);
  else if (a === '--kbps') opt.kbps = parseInt(val(), 10);
  else if (a === '--max-rounds') opt.maxRounds = Math.max(1, parseInt(val(), 10) || 400);
  else if (a === '--quiet') opt.quiet = Math.max(1, parseInt(val(), 10) || 4);
  else if (a === '--raw') opt.raw = true;
  else if (a === '-h' || a === '--help') {
    say('usage: lcd-can-identify.js [--host ip] [--port 8090] [--kbps 500] [--max-rounds 400] [--quiet 4]');
    process.exit(0);
  } else die(4, 'unknown argument ' + a);
}

function hostDefault() {
  if (opt.host) return opt.host;
  if (process.env.ICAN_DONGLE_IP) return process.env.ICAN_DONGLE_IP;
  try {
    const m = /(\d{1,3}(?:\.\d{1,3}){3})/.exec(fs.readFileSync(HOST_FILE, 'utf8'));
    if (m) return m[1];
  } catch (e) { }
  return '192.168.1.52';
}

/* ------------------------------------------------------------------ link --------------------------- */

let sock = null, rx = '', seq = 0, bel = 0;
const frames = [];

function send(id, bytes) {
  const line = U.slcanLine(id, bytes);
  if (opt.raw) say('TX ' + line);
  sock.write(line + '\r');
}

async function openLink() {
  let age = Infinity;
  try { age = Date.now() - fs.statSync(HOST_LOCK).mtimeMs; } catch (e) { }
  if (age < COOLDOWN_MS) {
    say('  link: the dongle served a client ' + Math.round(age / 1000) + ' s ago - waiting ' +
        Math.ceil((COOLDOWN_MS - age) / 1000) + ' s');
    await sleep(COOLDOWN_MS - age);
  }
  try { fs.writeFileSync(HOST_LOCK, String(Date.now())); } catch (e) { }
  sock = new net.Socket();
  sock.setNoDelay(true);
  sock.on('data', d => {
    rx += d.toString('latin1');
    let i;
    while ((i = rx.indexOf('\r')) >= 0) {
      const ln = rx.slice(0, i).trim();
      rx = rx.slice(i + 1);
      const f = U.parseSlcan(ln);
      if (!f) continue;
      if (f.type === 'bel') { bel++; continue; }
      if (f.type !== 'frame' || f.id !== 0x7E0) continue;
      frames.push({ seq: ++seq, bytes: f.bytes, at: Date.now() });
      if (opt.raw) say('RX ' + f.bytes.map(hex2).join(' '));
    }
  });
  await new Promise((res, rej) => { sock.once('connect', res); sock.once('error', rej); sock.connect(opt.port, hostDefault()); });
  const scmd = { 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7', 1000: 'S8' }[opt.kbps] || 'S6';
  for (const c of ['C', scmd, 'O']) { sock.write(c + '\r'); await sleep(200); }
  await sleep(400);            /* the dongle drops the first frame sent right after 'O' */
}

async function closeLink() {
  if (!sock) return;
  const s = sock;
  sock = null;
  try { s.write('C\r'); await sleep(200); } catch (e) { }
  /* THE DONGLE DOES NOT SURVIVE AN ABRUPT CLOSE (icangui-web.ps1 /api/can/close): a RST kills its SLCAN
     task and it then answers ICMP but not 8090 until power-cycled.  Both directions down, its FIN
     awaited, and the handle dropped only when the dongle closed its side too. */
  const clean = await new Promise(res => {
    let done = false;
    const fin = (ok) => { if (!done) { done = true; res(!!ok); } };
    s.once('close', () => fin(true));
    s.once('end', () => fin(true));
    try { s.end(); } catch (e) { fin(false); }
    setTimeout(() => fin(false), 2000);
  });
  if (clean) { try { s.destroy(); } catch (e) { } }
  /* the dongle just lost its client: stamp the shared cooldown rule (v36-link.lock) so the next tool -
     an uploader, or the next "detect nodes" - waits COOLDOWN_MS instead of connecting into a dongle
     that still holds the old connection (that connect times out and wedges it) */
  try { fs.writeFileSync(HOST_LOCK, String(Date.now())); } catch (e) { }
}

/* ------------------------------------------------------------------ scan --------------------------- */

/* A round is DISC_SLOTS x DISC_SLOT_MS = 640 ms of slots plus the dongle's own round trip (measured
   60-460 ms on this bench), so wait for both before judging the round. */
const ROUND_WAIT_MS = DISC_SLOTS * DISC_SLOT_MS + 460;

async function main() {
  await openLink();
  say('bus ' + opt.kbps + ' kbit/s on ' + hostDefault() + ':' + opt.port);
  say('scan: up to ' + MAX_NODES + ' node(s), ' + DISC_SLOTS + ' slots of ' + DISC_SLOT_MS + ' ms; stop after ' +
      opt.quiet + ' round(s) with nothing new, at most ' + opt.maxRounds + ' round(s)');

  const found = new Map();          /* uid10 -> { uid10, ten, floor, flags, round } */
  let idle = 0, round = 0, first = null;

  while (round < opt.maxRounds && idle < opt.quiet && found.size < MAX_NODES) {
    round++;
    const seed = ((Date.now() & 0xFFFF) ^ ((round * 40503) & 0xFFFF)) & 0xFFFF;
    const c0 = seq;
    /* d0 'I', d1 DISC_REQ, d2..d3 seed, d4 round, d5/d7 mask 0 = every slot, d6 DISC_FRESH.
       The mask stays 0 ("all slots") on purpose: masking the slots of KNOWN nodes starves the tail of
       the scan (once ~40 nodes are known nearly every slot is masked and the last unknown ones never
       get a free one).  A new round re-hashes everybody, which is what frees them. */
    send(0x7E0, [DISC_CHAR, DISC_REQ, seed & 0xFF, (seed >>> 8) & 0xFF, round & 0xFF, 0x00, DISC_FRESH, 0x00]);
    await sleep(ROUND_WAIT_MS);

    const ans = frames.filter(f => f.seq > c0 && f.bytes[0] === DISC_CHAR && f.bytes.length === 8);
    /* ONE NODE = ONE BURST OF FRAMES 3 ms APART (proto.c: s_discAt = msTimer + 3); different slots
       are 40 ms apart.  So the answers are grouped into clusters by time, and each cluster is read on
       its own - a lost frame can no longer pair one node's 0x81 with another node's 0x82/0x83 (that
       produced phantom nodes: "found 5 of 3").
       V4.5 firmware sends a third frame: 0x83 = uid[6..11], the real second half (0x81 + 0x83 = the
       full 24-hex UID).  0x82 is unchanged (uid[6..9], floor, flags), so an old-firmware node still
       yields the 20-hex prefix it always did. */
    const clusters = [];
    for (const f of ans) {
      const c = clusters[clusters.length - 1];
      if (!c || (f.at - c.at0) > 20) clusters.push({ at0: f.at, f: [f] });
      else c.f.push(f);
    }
    let fresh = 0;
    for (const c of clusters) {
      const a0 = c.f.filter(f => f.bytes[1] === DISC_ANS0);     /* uid[0..5]                 */
      const a1 = c.f.filter(f => f.bytes[1] === DISC_ANS1);     /* uid[6..9], floor, flags   */
      const a2 = c.f.filter(f => f.bytes[1] === DISC_ANS2);     /* V4.5: uid[6..11]          */
      /* A cluster that holds two frames of the same kind, or no 0x81 at all, is not one node: a
         pairing across two nodes produced a phantom 24-hex UID (uid[0..5] of one node with
         uid[6..11] of another) - such a cluster is DROPPED, the next round has a fresh seed. */
      if (a0.length !== 1 || a1.length > 1 || a2.length > 1) continue;
      const p0 = a0[0], p1 = a1[0] || null, p2 = a2[0] || null;
      /* 0x82 and 0x83 both carry uid[6..9]: they must name the same bytes, or the cluster mixes
         two nodes. */
      if (p1 && p2) {
        let same = true;
        for (let k = 0; k < 4; k++) if (p1.bytes[2 + k] !== p2.bytes[2 + k]) same = false;
        if (!same) continue;
      }
      if (!p1 && !p2) continue;                                 /* 0x81 alone: nothing to complete it */
      let uid, floor = null, flags = null;
      if (p2) uid = p0.bytes.slice(2, 8).concat(p2.bytes.slice(2, 8)).map(hex2).join('');
      else if (p1) uid = p0.bytes.slice(2, 8).concat(p1.bytes.slice(2, 6)).map(hex2).join('');
      else continue;                                            /* 0x81 alone: nothing to complete it */
      if (p1) { floor = p1.bytes[6]; flags = p1.bytes[7]; }
      else if (p2) { floor = -1; flags = -1; }
      if (found.has(uid)) continue;
      found.set(uid, { uid, floor, flags, round, full: !!p2 && uid.length === 24 });
      fresh++;
      say('NODE ' + uid + ' floor ' + floor + ' flags ' + (flags === null ? '-' : ('0x' + hex2(flags))) +
          ' round ' + round + (uid.length === 24 ? '' : ' (old firmware: 20 of 24 hex)'));
      if (!first) {
        /* the legacy single-node contract (lcd-can-v36-upload.js --identify) - the servers parse
           these lines, so they keep working unchanged */
        const ten = p0.bytes.slice(2, 8).concat(p1 ? p1.bytes.slice(2, 6) : p2.bytes.slice(2, 6));
        first = { uid, ten };
        say('IDENT10 ' + ten.map(hex2).join(''));
        say('TAG     0x' + U.tagOf(ten).toString(16).toUpperCase().padStart(8, '0'));
        if (floor !== null) say('FLOOR   ' + floor);
        if (flags !== null) {
          say('FLAGS   0x' + hex2(flags));
          say('READY   ' + ((flags & 1) ? 'yes' : 'no') + '   PACK    ' + ((flags & 2) ? 'stored' : 'none'));
        }
      }
    }
    idle = fresh ? 0 : idle + 1;
    if (fresh || round % 10 === 0) say('SCAN round ' + round + ' nodes ' + found.size + ' (new ' + fresh + ')');
  }

  say('FOUND ' + found.size + ' node(s) in ' + round + ' round(s)');
  if (found.size) {
    say('RESULT: ' + found.size + ' node(s) identified at ' + opt.kbps + ' kbit/s');
  } else {
    say('IDENT10 -');
    say('RESULT: no identity answer after ' + round + ' round(s) at ' + opt.kbps + ' kbit/s' +
        (bel ? ' (dongle BEL x' + bel + ')' : ' (the dongle never answered: is it power-cycled?)'));
  }
  say('NOTE: the bus carries 10 of the 12 UID bytes. The last two are on the node (console "id: uid=" or the ' +
      'label) and are remembered per node by GET /remember?uid=<24 hex>.');
  await closeLink();
  return found.size ? 0 : 3;
}

main().then(code => process.exit(code || 0)).catch(e => { say('ERROR: ' + (e && e.message)); process.exit(3); });
