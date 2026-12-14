#!/usr/bin/env node
/**
 * lcd-upload.js -- push a Lcd_node_gui pack to the LCD node over CAN-V, through the dongle.
 *
 *   node tools/lcd-upload.js lcd-node-pack.bin            (the dongle is found automatically)
 *   node tools/lcd-upload.js pack.bin --host 192.168.1.77 --port 8090
 *   node tools/lcd-upload.js pack.bin --dry               (check the pack only, no bus traffic)
 *
 * The dongle serves SLCAN on TCP 8090; the node listens on 0x2A0 (commands) and answers on
 * 0x2A1. Protocol: docs/lcd-node-protocol.md. Only one client may hold 8090, so stop the web GUI
 * (tools\stop-gui.ps1) or use its /panel/lcd route instead of this script.
 */
'use strict';
const fs = require('fs');
const net = require('net');
const os = require('os');
const path = require('path');

const args = process.argv.slice(2);
const file = args[0];
if (!file) { console.error('usage: lcd-upload.js <pack.bin> [--host ip] [--port n] [--dry] [--obj id]'); process.exit(2); }
// V3.5: `sid` is the session id of an OPEN V3 session. On a V3 node OP_END over CAN is refused unless
// f[6] != 0 and f[6] == the session id ("a zero id is not a legacy courtesy over the bus"), and OP_APPLY
// needs the same in f[7]. A V2 node ignores both bytes, so the default 0 changes nothing there.
const opt = { host: '', port: 8090, dry: false, only: 0, force: false, sid: 0 };   // host: --host, else discovered below
// V2.39: --kbps selects the SLCAN bit rate. The node is fixed at 100 kbit/s unless it is the dedicated
// build (`-Define CAN_RATE_KBPS=500`, which prints "can: pinned to 500 kbit/s" at boot), so 100 is the
// default and anything else needs the whole bus at that rate - controller included.
//
// V2.47: accept BOTH spellings, `--kbps=500` and `--kbps 500`. Only the first was understood, and the
// server passed the second, so every GUI "send over CAN-V at 500 kbit/s" silently ran at 100: the frames
// went out (5.3 KB/s, 0 NAK) while the node, listening at 500, answered nothing - "node: no answer to
// PING" and "END -> no reply" for every object, with the page insisting it was sending at 500.
const kbpsArg = process.argv.find(a => /^--kbps=/.test(a) || a === '--kbps');
// V2.49: one rate for the whole bench. The dongle has a single SLCAN channel and its rate lives on the device,
// so this tool no longer has a private default: unless --kbps is given it uses the rate the web GUI recorded in
// tools/out/can-kbps.txt. Two defaults are how "the doctor saw the node but the upload did not" happened.
function sharedKbps() {
  try {
    const f = path.join(__dirname, '..', '..', 'tools', 'out', 'can-kbps.txt');
    const v = fs.readFileSync(f, 'utf8').trim();
    if (/^\d+$/.test(v)) return parseInt(v, 10);
  } catch (e) { }
  return 100;
}
let KBPS = sharedKbps();
if (kbpsArg) {
  KBPS = kbpsArg.includes('=') ? parseInt(kbpsArg.split('=')[1], 10)
                               : parseInt(process.argv[process.argv.indexOf(kbpsArg) + 1], 10);
  if (!isFinite(KBPS) || KBPS <= 0) KBPS = sharedKbps();
}
// The dongle's SLCAN table: S0 10k, S1 20k, S2 50k, S3 100k, S4 125k, S5 250k, S6 500k, S7 800k, S8 1M.
const SCMD = { 10: 'S0', 20: 'S1', 50: 'S2', 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7', 1000: 'S8' }[KBPS] || 'S3';
// V2.48: the outcome of this run. It used to be implicit: `sock.on('close', () => process.exit(0))` reported
// SUCCESS for anything that ended the socket - a dropped WiFi link, a dongle reset, a killed node - and the
// server then showed "sent ... applied" for a pack that had never been committed.
let finished = false, fails = 0, committed = 0;
for (let i = 1; i < args.length; i++) {
  if (args[i] === '--host') opt.host = args[++i];
  else if (args[i] === '--port') opt.port = parseInt(args[++i], 10);
  else if (args[i] === '--obj') opt.only = parseInt(args[++i], 10);
  else if (args[i] === '--dry') opt.dry = true;
  else if (args[i] === '--force') opt.force = true;      /* send even when no node answers the PING (wire test) */
  else if (args[i] === '--gap')   opt.gap   = parseInt(args[++i], 10);   /* V2.53: ms between 12-frame bursts */
  else if (args[i] === '--burst') opt.burst = parseInt(args[++i], 10);   /* V2.53: frames per burst */
  else if (args[i] === '--wipe')  opt.wipe  = true;                      /* V2.54: wipe the store first (CAN) */
  else if (args[i] === '--sid')   opt.sid   = parseInt(args[++i], 10) & 0x7F;   /* V3.5: session id for END/APPLY */
  else if (/^--sid=/.test(args[i])) opt.sid = parseInt(args[i].split('=')[1], 10) & 0x7F;
}
if (opt.sid) console.log(`V3 session id ${opt.sid}: END/APPLY will carry it (a V3 node refuses f[6]=0 over CAN)`);

const bin = fs.readFileSync(file);
const magic = bin.slice(0, 4).toString('latin1');
if (magic !== 'PK01' && magic !== 'PK02') { console.error(`not a node pack (magic "${magic}", expected PK01 or PK02)`); process.exit(1); }
// PK01 stores each object length as u16, PK02 as u32 (that is what allows an object above 64 KB at all).
const lenBytes = (magic === 'PK02') ? 4 : 2;
const objs = [];
let p = 5;
const count = bin[4];
for (let i = 0; i < count; i++) {
  const id = bin[p];
  const len = (lenBytes === 4)
    ? (bin[p + 1] | (bin[p + 2] << 8) | (bin[p + 3] << 16) | (bin[p + 4] << 24)) >>> 0
    : (bin[p + 1] | (bin[p + 2] << 8));
  const start = p + 1 + lenBytes;
  objs.push({ id, data: bin.slice(start, start + len) });
  p = start + len;
}
console.log(`pack ${file}: ${bin.length} B, ${objs.length} object(s)`);
objs.forEach(o => console.log(`   obj ${o.id}  ${o.data.length} B  ${o.data.slice(0, 4).toString('latin1')}`));
if (p !== bin.length) console.log(`   (warning: ${bin.length - p} trailing byte(s))`);
if (opt.dry) { console.log('dry run: nothing sent'); process.exit(0); }

// ---- CRC-32 (same polynomial as the designer) ------------------------------
function crc32(buf) {
  let c, crc = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) {
    c = (crc ^ buf[i]) & 0xFF;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    crc = (crc >>> 8) ^ c;
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}

const sock = new net.Socket();   // connected once the dongle has been located - see the end of this file
sock.setNoDelay(true);
let rx = '';
const acks = [];
sock.on('data', d => {
  rx += d.toString('latin1');
  let i;
  while ((i = rx.indexOf('\r')) >= 0) {
    const line = rx.slice(0, i).trim();
    rx = rx.slice(i + 1);
    // An SLCAN line is  t<id:3><dlc:1><data:2*dlc>. The answer's D0 is the status and D1 the detail, so the
    // DLC sits BETWEEN the id and the status. The old regex here was
    //     /^t2A1([0-9A-F]{2})([0-9A-F]{2})/
    // i.e. it read the DLC as the status: every real answer looked like status 8, so no PING ever found an
    // IDENT (status 2), no BEGIN was ever "acked" and every object ended with "END -> no reply" - while the
    // node had actually stored the object. This one character was the whole "CAN upload never works" story.
    const m = /^t2A1([0-9A-F])([0-9A-F]{2})([0-9A-F]{2})([0-9A-F]*)$/i.exec(line);
    if (m) acks.push({ dlc: parseInt(m[1], 16), status: parseInt(m[2], 16),
                       detail: parseInt(m[3], 16), data: m[4].toUpperCase() });
  }
});
const sleep = ms => new Promise(r => setTimeout(r, ms));
function send(id, bytes) {
  const hex = bytes.map(b => (b & 255).toString(16).padStart(2, '0')).join('').toUpperCase();
  sock.write('t' + id.toString(16).toUpperCase().padStart(3, '0') + bytes.length + hex + '\r');
}
async function waitAck(ms = 250) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (acks.length) return acks.shift();
    await sleep(5);
  }
  return null;
}

sock.on('connect', async () => {
  for (const c of ['C', SCMD, 'O']) { sock.write(c + '\r'); await sleep(120); }
  // V2.48: state what this run expects. The old fixed tail "- node fixed at 100 kbit/s = S3" was simply wrong
  // the moment a dedicated 500 kbit/s pair was used, and it made a correct run look like a mistake.
  console.log(`bus: SLCAN ${SCMD} (${KBPS} kbit/s)` +
    (KBPS === 100 ? '  - plain firmware build listens at 100 kbit/s'
                  : `  - the node must be the dedicated build (boot prints "can: pinned to ${KBPS} kbit/s")`));
  send(0x2A0, [0x01, 0, 0, 0, 0, 0, 0, 0]);                        // PING
  let id = null;
  // V2.49: the PING answer is not free on the node side - OP_PING prints its clock, panel id, store report and
  // a NAND self test on the console BEFORE it sends IDENT, so on a busy board the answer arrives well after a
  // 400 ms wait. That read as "the node is not on this bus" while the same node answered the doctor's 0x7E0 in
  // under a second. Fewer attempts, much longer waits.
  for (let t = 0; t < 2 && !id; t++) {
    if (t) send(0x2A0, [0x01, 0, 0, 0, 0, 0, 0, 0]);
    id = await waitAck(3000);
  }
  // V2.50: A PING ANSWER HAS TWO FORMS and both mean "the node is here".
  //    status 2 (+ D2 model, D3 version, D4 slots, D5 objects, D6 maps, D7 mode) - a node with graphics/floor
  //    any other status/detail       - the UID-only report of a node that has no pack yet (docs/lcd-node-identity
  //                                    -milestone.md, `0x7E0 d0='I'`). Treating it as "no answer" was wrong: the
  //                                    node had answered, and the run aborted before sending anything.
  const answered = !!id;
  const pinged   = !!(id && id.status === 2);
  if (pinged) {
    // IDENT payload: model, version (ONE byte = the minor, 0x2E for 2.46 - the major lives in the doctor's
    // two-byte answer, so decoding this as nibbles printed "2.14"), font slots, object mask, map count, mode.
    const b = [];
    for (let k = 0; k + 1 < id.data.length; k += 2) b.push(parseInt(id.data.substr(k, 2), 16));
    console.log('node: IDENT model ' + b[0] + ', version 2.' + String(b[1]).padStart(2, '0') +
                ' (byte 0x' + (b[1] || 0).toString(16).toUpperCase() + ')' +
                ', font slots ' + b[2] + ', objects 0x' + (b[3] || 0).toString(16).toUpperCase() +
                ', maps ' + b[4] + ', mode ' + b[5]);
  } else if (answered) {
    console.log('node: answered with status ' + id.status + ' detail ' + id.detail +
                ' [' + id.data + '] - a node without a pack reports its identity only; sending anyway');
  } else {
    console.log('node: no answer to PING');
  }
  // V2.48 BUG FIX: this used to carry on regardless and push the whole pack blind. A 2.7 MB pack at 5 KB/s is
  // ten minutes of frames that cannot commit anything, and the operator only learned that at the end
  // ("END -> no reply" per object). A missing PING now stops the run with an explanation.
  if (!answered && !opt.force) {
    console.error('ABORT: no node answered the PING, so nothing could commit - the pack was NOT sent.');
    console.error(`       check: is the node on this pair? does its build match ${KBPS} kbit/s? is the dongle`);
    console.error(`       really at ${KBPS} (tools\\lcd-can-doctor.js --kbps ${KBPS} shows the same picture)?`);
    console.error('       --force sends anyway (wire test only).');
    try { sock.write('C\r'); } catch (e) { }
    await sleep(100);
    process.exit(3);
  }
  if (!pinged) console.log('WARNING: --force given, sending without a node answer (expect END -> no reply)');

  // V2.54: wipe the store over CAN before the pack. The store is copy-on-write and never reclaims pages, so a
  // bench that has taken a dozen 2.7 MB packs fills the page allocation and objects stop committing (NAK 5 /
  // NAK 7). APPLY_WIPE clears the directory AND resets the allocation counter; no console lead needed.
  if (opt.wipe) {
    while (acks.length) acks.shift();
    send(0x2A0, [0x05, 0x06, 0, 0, 0, 0, 0, opt.sid & 255]);   // OP_APPLY, APPLY_WIPE = 6 (4 is APPLY_VENDOR)
    const w = await waitAck(5000);
    console.log('wipe:', w ? ('answered status ' + w.status + ' detail ' + w.detail +
                (w.status === 0 ? '  (store cleared)' : '  (refused - the node may be older than v2.54)'))
                : 'no answer (the node may be older than v2.54)');
    await sleep(400);
  }

  for (const o of objs) {
    if (opt.only && o.id !== opt.only) continue;
    const crc = crc32(o.data);
    // >64 KB needs OP_BEGIN2 (0x08): the 8-byte frame cannot hold kind + u32 length + CRC-32, so the
    // length goes in BEGIN and the CRC-32 in END (f[5] = 1 marks it present).
    const big = o.data.length > 0xFFFF;
    const begFrame = big
      ? [0x08, o.id, o.data.length & 255, (o.data.length >>> 8) & 255,
         (o.data.length >>> 16) & 255, (o.data.length >>> 24) & 255, 0, 0]
      : [0x02, o.id, o.data.length & 255, (o.data.length >> 8) & 255,
         crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255];
    // V2.48: each object gets up to 3 attempts. A NAK used to `return` out of the socket handler, which
    // stopped the run silently - the process stayed alive holding the dongle and never printed a verdict.
    // The node needs a moment after a NAND commit (its RX queue is 32 deep and V2.44 keeps the newest frame,
    // so a burst into a busy node loses the BEGIN), so a failed attempt now waits and starts over.
    let ok = false;
    for (let attempt = 0; attempt < 3 && !ok; attempt++) {
      if (attempt) {
        await sleep(250);
        console.log(`  obj ${o.id}: attempt ${attempt + 1}/3`);
      }
      let begun = false;
      // Drop acks left over from the previous object/attempt. The node's answers are not instantaneous, so a
      // late END-ack used to be consumed as this object's BEGIN-ack: the tool then streamed DATA into a store
      // the node had never opened, and the node answered NAK 7 ("transfer not open") half an object later.
      while (acks.length) acks.shift();
    for (let a = 0; a < 6 && !begun; a++) {
      send(0x2A0, begFrame);
      // V2.53: 400 ms was too short, and 3 tries were not enough. Right after an END the node runs its deferred
      // content reload (FONT_Load/LAYOUT_LoadAll read the new objects out of NAND for ~1-3 s), and a BEGIN that
      // lands inside that window is not acknowledged: "BEGIN not acked (try 1..3)" was the 3 objects that failed
      // in every CAN pass. Six tries at 1.2 s rides through the reload instead of losing the object.
      const r = await waitAck(1200);
      begun = !!(r && r.status === 0);
      if (!begun && a < 5) console.log(`  obj ${o.id}: BEGIN not acked (try ${a + 1}/6)`);
    }
    if (!begun) {
      console.log(`  obj ${o.id}: BEGIN refused (attempt ${attempt + 1}/3, nothing sent)`);
      continue;                                    // next attempt of THIS object
    }

    // V2.39: PACING. On CAN nothing is paced by the ack interval - it is paced by the node's receive queue
    // and by the wire:
    //   * ican.c:  #define QLEN 8   ->  the node holds SEVEN frames; the eighth is dropped, a dropped frame is
    //     one sequence gap, and a sequence gap costs the whole object ("NAK 3"). So a burst must stay <= 6.
    //   * 100 kbit/s: an 8-byte standard frame is ~120 bits = 1.2 ms on the wire, i.e. ~830 frames/s max.
    //     Six frames per 1 ms lets the dongle's own TX queue pace the bus instead of our timers (Node cannot
    //     schedule below ~1 ms reliably - a 5 ms sleep per burst measured 306 frames/s, 1.8 KB/s).
    // The old loop waited for an ack every 4 frames; the firmware now acks every 64, so 15 of every 16 waits
    // timed out at 300 ms each: 24 B per 300 ms, which is the 0.83 KB/s the docs record.
    const BURST  = opt.burst || 12;   // the measured-good CAN burst (12 frames per 4 ms = 3000 frames/s)
    // V2.53: BACK TO THE PACING THAT WORKED. Measured ~4 h ago on this bench (v2.46 node): "1625 B sent in
    // 0.3 s = 6.2 KB/s (1054 frames/s, 0 NAK) ... END -> ACK (committed)" with 12 frames per 4 ms and no
    // ack waiting. Replacing that with "wait for an ack every burst" is what capped CAN at 0.3 KB/s, and the
    // ack-based rewind oscillated (160 resends for 271 frames) because the firmware resyncs the sequence on a
    // gap (V2.13) while the host was rewinding - the two policies fight. Fire and forget, drain the acks,
    // and let END/CRC + the per-object retry decide. V2.53 in the firmware now guarantees a dropped DATA frame
    // is a tail hole (drop, not replace), which is exactly what a whole-object retry can repair.
    const GAP_MS = (opt.gap || 4) * (1 << attempt);

    const t0 = Date.now();
    let seq = 0, sent = 0, naks = 0, batch = '', aborted = false, resent = 0;
    const flush = () => { if (batch) { sock.write(batch); batch = ''; } };
    sendLoop: for (let off = 0; off < o.data.length; off += 6) {
      const chunk = [0x03, seq & 255, 0, 0, 0, 0, 0, 0];
      for (let k = 0; k < 6 && off + k < o.data.length; k++) chunk[2 + k] = o.data[off + k];
      const hex = chunk.map(b => (b & 255).toString(16).padStart(2, '0')).join('').toUpperCase();
      batch += 't2A0' + chunk.length + hex + '\r';
      seq = (seq + 1) & 255; sent++;

      if ((sent % BURST) === 0) {
        flush();
        await sleep(GAP_MS);
        while (acks.length) {
          const a = acks.shift();
          if (a.status === 1) {
            naks++;
            console.log(`  NAK ${a.detail} at frame ${sent} of object ${o.id} - the node rejected; retry this object`);
            aborted = true;
            break sendLoop;
          }
        }
      }
      if ((sent % 800) === 0) {
        const kb = (sent * 6) / 1024, dt = (Date.now() - t0) / 1000;
        process.stdout.write(`  obj ${o.id}: ${Math.min(off + 6, o.data.length)}/${o.data.length} B  ${(kb / dt).toFixed(1)} KB/s\r`);
      }
    }
    flush();
    if (aborted) { continue; }                       // the store was never opened for this attempt
    {
      const dt = (Date.now() - t0) / 1000;
      const kbs = (sent * 6) / 1024 / dt;
      console.log(`  obj ${o.id}: ${o.data.length} B sent in ${dt.toFixed(1)} s = ${kbs.toFixed(1)} KB/s ` +
                  `(${Math.round(sent / dt)} frames/s, ${naks} NAK, ${resent} resent, gap ${GAP_MS} ms)`);
    }
    send(0x2A0, big
      ? [0x04, crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255, 1, opt.sid & 255, 0]
      : [0x04, 0, 0, 0, 0, 0, opt.sid & 255, 0]);                    // END (+ CRC-32 when deferred, + V3 sid)
    const done = await waitAck(2500);
    const endOk = !!(done && done.status === 0);
    if (endOk) {
      ok = true;
      committed++;
      console.log(`  obj ${o.id}: ${o.data.length} B sent, END -> ACK (committed)`);
    } else {
      console.log(`  obj ${o.id}: ${o.data.length} B sent, END -> ` +
        (done ? 'NAK ' + done.detail : 'no reply') + ' - retrying the object');
    }
    }                                                  // end of the attempt loop
    if (!ok) {
      fails++;
      console.log(`  obj ${o.id}: gave up after 3 attempts`);
    }
  }

  send(0x2A0, [0x05, 1, 0, 0, 0, 0, 0, opt.sid & 255]);              // APPLY active layout
  await sleep(200);
  console.log(`RESULT: ${committed} object(s) committed, ${fails} failed, ${objs.length} in the pack`);
  finished = true;
  sock.write('C\r');
  await sleep(100);
  sock.end();
});

sock.on('error', e => { console.error('socket:', e.message); process.exit(1); });
sock.on('close', () => {
  // V2.48: the exit code is the verdict. 0 = every object committed, 1 = the link died mid-transfer,
  // 4 = at least one object did not commit, 3 = no node answered the PING (aborted before sending).
  if (!finished) { console.error('link closed before the transfer finished - nothing may have been committed'); process.exit(1); }
  process.exit(fails ? 4 : 0);
});

// --- where is the dongle? -----------------------------------------------------------------------
// Never a literal address in this file: --host, then ICAN_DONGLE_IP, then tools/out/ican-wifi.txt
// (the cache the web GUI provisions), then a TCP sweep of this PC's own subnets - the same policy as
// tools/can/dongle-ip.ps1, so a tree copied to another network keeps working.
function cachedHost() {
  try {
    const p = path.join(__dirname, '..', '..', 'tools', 'out', 'ican-wifi.txt');
    const v = fs.readFileSync(p, 'utf8').trim();
    return /^\d+\.\d+\.\d+\.\d+$/.test(v) ? v : '';
  } catch (e) { return ''; }
}

function probe(host, port, ms) {
  return new Promise((resolve) => {
    const s = net.connect({ host, port });
    const fin = (ok) => { try { s.destroy(); } catch (e) { } resolve(ok); };
    s.setTimeout(ms);
    s.once('connect', () => fin(true));
    s.once('timeout', () => fin(false));
    s.once('error', () => fin(false));
  });
}

async function sweep(port) {
  const hosts = [];
  const ifs = os.networkInterfaces();
  for (const name of Object.keys(ifs)) {
    for (const a of (ifs[name] || [])) {
      if ((a.family !== 'IPv4' && a.family !== 4) || a.internal) continue;
      if (String(a.address).startsWith('169.254.')) continue;
      const o = String(a.address).split('.').map(Number);
      const m = String(a.netmask || '255.255.255.0').split('.').map(Number);
      let bits = 0;
      for (const x of m) for (const ch of x.toString(2)) if (ch === '1') bits++;
      if (bits < 22 || bits > 30) continue;            // wider than /22 is not a bench LAN
      const size = Math.pow(2, 32 - bits);
      const base = ((o[0] << 24) >>> 0) + (o[1] << 16) + (o[2] << 8) + o[3];
      const net0 = base - (base % size);
      for (let h = 1; h < size - 1 && hosts.length < 1024; h++) {
        const v = (net0 + h) >>> 0;
        const ip = [(v >>> 24) & 255, (v >>> 16) & 255, (v >>> 8) & 255, v & 255].join('.');
        if (ip !== a.address) hosts.push(ip);
      }
    }
  }
  const hits = await Promise.all(hosts.map(h => probe(h, port, 700).then(ok => (ok ? h : ''))));
  return hits.find(Boolean) || '';
}

async function resolveHost(port) {
  if (opt.host) return opt.host;                                   // --host wins
  const cached = process.env.ICAN_DONGLE_IP || cachedHost();
  if (cached && await probe(cached, port, 600)) return cached;
  const found = await sweep(port);
  if (found) console.log(`dongle found at ${found}:${port}`);
  return found;
}

resolveHost(opt.port).then((h) => {
  if (!h) {
    console.error('no iCAN dongle found on this network - pass --host <ip> or set ICAN_DONGLE_IP');
    process.exit(1);
  }
  opt.host = h;
  sock.connect(opt.port, h);
}).catch((e) => { console.error('discovery:', e.message); process.exit(1); });
