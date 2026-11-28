/*
 *  lcd-can-upload.js -- CAN pack upload that RESUMES instead of failing.
 *
 *  Why a separate tool: the working upload path (tools/lcd-upload.js over the UART lead, and the designer's
 *  serial send) stays exactly as it is. This one exists because a CAN frame can be lost, and the classic
 *  streaming protocol cannot recover from that: the byte stream shifts and only OP_END's CRC notices, so a
 *  1 229 770 B background (205 000 frames) could never be delivered.
 *
 *  Firmware V2.55 adds OP_PROGRESS (0x09): the node answers with how many bytes of the open object it has
 *  really accepted, and whether a transfer is open. So this sender:
 *
 *      BEGIN  ->  send a window of frames  ->  ask OP_PROGRESS  ->  continue from the byte the node reports
 *
 *  A lost frame therefore costs one window, not the object. END still verifies the CRC; a NAK restarts that
 *  object at half the rate. Nothing here is used by the existing pages.
 *
 *  Usage:
 *      node tools/lcd-can-upload.js <pack.bin> [--host 192.168.1.52] [--port 8090] [--kbps 500]
 *                                   [--wipe] [--window 24] [--gap 4]
 *
 *  Exit: 0 every object committed, 1 some object failed, 2 no node / no link, 3 firmware too old.
 */
'use strict';

const net = require('net');
const fs  = require('fs');
const path = require('path');

const args = process.argv.slice(2);
const opt = { host: '', port: 8090, kbps: 0, wipe: false, window: 200, gap: 3, burst: 10 };
let file = null;
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--host') opt.host = args[++i];
  else if (a === '--port') opt.port = parseInt(args[++i], 10);
  else if (a === '--kbps') opt.kbps = parseInt(args[++i], 10);
  else if (/^--kbps=/.test(a)) opt.kbps = parseInt(a.split('=')[1], 10);
  else if (a === '--wipe') opt.wipe = true;
  else if (a === '--window') opt.window = parseInt(args[++i], 10);
  else if (a === '--burst') opt.burst = parseInt(args[++i], 10);
  else if (a === '--gap') opt.gap = parseInt(args[++i], 10);
  else if (!a.startsWith('--')) file = a;
}
if (!file) { console.error('usage: node lcd-can-upload.js <pack.bin> [--host ip] [--port 8090] [--kbps 500] [--wipe]'); process.exit(2); }

function sharedKbps() {
  try {
    const v = fs.readFileSync(path.join(__dirname, '..', '..', 'tools', 'out', 'can-kbps.txt'), 'utf8').trim();
    if (/^\d+$/.test(v)) return parseInt(v, 10);
  } catch (e) { }
  return 500;
}
if (!opt.kbps) opt.kbps = sharedKbps();
const SCMD = { 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7', 1000: 'S8' }[opt.kbps] || 'S6';
function dongleHost() {
  if (opt.host) return opt.host;
  if (process.env.ICAN_DONGLE_IP) return process.env.ICAN_DONGLE_IP;
  try {
    const m = fs.readFileSync(path.join(__dirname, 'out', 'ican-wifi.txt'), 'utf8').match(/(\d{1,3}(?:\.\d{1,3}){3})/);
    if (m) return m[1];
  } catch (e) { }
  return '192.168.1.52';
}

// ---------------------------------------------------------------- pack parsing ---
// Same container the working uploader reads: "PK01"/"PK02", count at byte 4, then per object
// {u8 id, length (u16 for PK01, u32 for PK02), payload}. The object index travels in DATA byte 4, as the
// firmware expects; there is no index byte in the container.
const bin = fs.readFileSync(file);
const magic = bin.toString('latin1', 0, 4);
if (magic !== 'PK01' && magic !== 'PK02') { console.error('not a node pack (magic "' + magic + '")'); process.exit(2); }
const count = bin[4];
const lenBytes = (magic === 'PK02') ? 4 : 2;
const objs = [];
let p = 5;
for (let i = 0; i < count; i++) {
  const id = bin[p];
  const len = (lenBytes === 4) ? bin.readUInt32LE(p + 1) : bin.readUInt16LE(p + 1);
  const start = p + 1 + lenBytes;
  objs.push({ id, data: bin.subarray(start, start + len) });
  p = start + len;
}
console.log(`pack ${path.basename(file)}: ${bin.length} B (${magic}), ${objs.length} object(s)`);
objs.forEach(o => console.log(`   kind ${o.id}  ${o.data.length} B  ${o.data.subarray(0, 4).toString('latin1')}`));
if (p !== bin.length) console.log(`   (warning: ${bin.length - p} trailing byte(s))`);

// ---------------------------------------------------------------- link ---
const sock = new net.Socket();
sock.setNoDelay(true);
let rx = '';
const replies = [];             // 0x2A1 frames: { status, detail, data }
sock.on('data', d => {
  rx += d.toString('latin1');
  let i;
  while ((i = rx.indexOf('\r')) >= 0) {
    const ln = rx.slice(0, i).trim();
    rx = rx.slice(i + 1);
    const m = /^t2A1([0-9A-F])([0-9A-F]{2})([0-9A-F]{2})([0-9A-F]*)$/i.exec(ln);
    if (m) replies.push({ status: parseInt(m[2], 16), detail: parseInt(m[3], 16), data: m[4].toUpperCase() });
  }
});
const sleep = ms => new Promise(r => setTimeout(r, ms));
function send(id, bytes) {
  const hex = bytes.map(b => (b & 255).toString(16).padStart(2, '0')).join('').toUpperCase();
  sock.write('t' + id.toString(16).toUpperCase().padStart(3, '0') + bytes.length + hex + '\r');
}
async function take(ms) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) {
    if (replies.length) return replies.shift();
    await sleep(3);
  }
  return null;
}
async function takeStatus(want, ms) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) {
    const r = await take(20);
    if (r && (r.status === want || r.status === 1)) return r;
  }
  return null;
}
const flush = () => { replies.length = 0; };

function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c & 1) ? ((c >>> 1) ^ 0xEDB88320) : (c >>> 1);
  }
  return (c ^ 0xFFFFFFFF) >>> 0;
}

async function progress() {
  flush();
  send(0x2A0, [0x09, 0, 0, 0, 0, 0, 0, 0]);
  const t0 = Date.now();
  while (Date.now() - t0 < 1500) {
    const r = await take(20);
    if (!r) continue;
    if (r.status === 5) {
      const b = [];
      for (let k = 0; k + 1 < r.data.length; k += 2) b.push(parseInt(r.data.substr(k, 2), 16));
      return { accepted: (b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24)) >>> 0, open: b[4] };
    }
    /* NAK 9 = the node rejected a frame that was not next (a gap) and did not store it. The progress answer
       we asked for is behind that ack, so keep waiting instead of treating it as "no reply". */
    if (r.status === 1 && r.detail === 9) gapAcks++;
  }
  return null;
}

let committed = 0, failed = 0, finished = false, gapAcks = 0;

async function sendObject(o, attempt) {
  const gap = opt.gap * (1 << attempt);
  const len = o.data.length;
  const big = len > 0xFFFF;
  const crc = crc32(o.data);

  // BEGIN. The object index rides in DATA byte 4 of the first frame, as the firmware expects.
  const beg = big
    ? [0x08, o.id, len & 255, (len >>> 8) & 255, (len >>> 16) & 255, (len >>> 24) & 255, 0, 0]
    : [0x02, o.id, len & 255, (len >> 8) & 255,
       crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255];
  let begun = false;
  for (let a = 0; a < 8 && !begun; a++) {
    flush();
    send(0x2A0, beg);
    const r = await takeStatus(0, 1200);
    begun = !!(r && r.status === 0);
  }
  if (!begun) { console.log(`  kind ${o.id} ${len} B: BEGIN refused`); return false; }

  /* Arm the gap gate before the first DATA frame (V2.56). Until this frame arrives the node keeps the old
     resync behaviour, and a loss in the very first window would shift the whole object - so it goes here,
     before any payload, and its ACK is required. */
  let armed = false;
  for (let a = 0; a < 4 && !armed; a++) {
    flush();
    send(0x2A0, [0x0A, 0, 0, 0, 0, 0, 0, 0]);
    const r = await takeStatus(0, 1000);
    armed = !!(r && r.status === 0);
  }
  if (!armed) console.log(`  kind ${o.id}: OP_ARM not acked (firmware older than v2.56?) - a loss will cost the object`);

  let off = 0, stalls = 0, rounds = 0;
  const t0 = Date.now();
  const gapsAtStart = gapAcks;
  while (off < len) {
    let seq = Math.floor(off / 6) & 255;
    let batch = '';
    let inBurst = 0;
    const end = Math.min(off + opt.window * 6, len);
    for (let q = off; q < end; q += 6) {
      const chunk = [0x03, seq & 255, 0, 0, 0, 0, 0, 0];
      for (let k = 0; k < 6 && q + k < len; k++) chunk[2 + k] = o.data[q + k];
      // NOTE: no index byte is written here. The object index lives *inside* the object's own header (byte 4 of
      // its first 6-byte payload), which the firmware reads - the container has no index field. Overwriting
      // chunk[4] would corrupt the first frame of every object.
      batch += 't2A0' + chunk.length + chunk.map(b => (b & 255).toString(16).padStart(2, '0')).join('').toUpperCase() + '\r';
      seq = (seq + 1) & 255;
      // Pacing INSIDE the window. Dumping a whole window on the socket is what made the first run advance only
      // ~35 B per 144 B window: the dongle sprays the burst, the node's RX queue (32) overflows, and every frame
      // after a drop is refused by the gap gate - correctly, but the window then only reaches the first drop.
      // Small sub-bursts keep the queue fed without overflowing it.
      if (++inBurst >= opt.burst) {
        sock.write(batch);
        batch = '';
        inBurst = 0;
        await sleep(gap);
      }
    }
    if (batch) { sock.write(batch); await sleep(gap); }

    const pr = await progress();
    rounds++;
    if (pr && pr.accepted > off) { off = pr.accepted; stalls = 0; }
    else if (pr && pr.open === 0 && pr.accepted === 0 && off === 0) {
      /* nothing has started yet (the whole first window was lost, or BEGIN's DATA has not landed):
         resend the same window instead of failing the object */
      stalls++;
      if (stalls >= 8) { console.log(`  kind ${o.id}: the node never started the transfer (first window lost 8x)`); return false; }
    }
    else if (pr && pr.open === 0) { console.log(`  kind ${o.id}: node closed the transfer at ${off}/${len}`); return false; }
    else if (++stalls >= 6) { console.log(`  kind ${o.id}: no progress at ${off}/${len} after 6 windows`); return false; }

    if (rounds % 8 === 0) {
      const dt = (Date.now() - t0) / 1000;
      process.stdout.write(`  kind ${o.id}: ${off}/${len} B  ${(off / 1024 / dt).toFixed(1)} KB/s\r`);
    }
  }

  flush();
  send(0x2A0, big
    ? [0x04, crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255, 1, 0, 0]
    : [0x04, 0, 0, 0, 0, 0, 0, 0]);
  const e = await takeStatus(0, 4000);
  const dt = (Date.now() - t0) / 1000;
  const gaps = gapAcks - gapsAtStart;
  if (e && e.status === 0) {
    console.log(`  kind ${o.id}: ${len} B in ${dt.toFixed(1)} s = ${(len / 1024 / dt).toFixed(1)} KB/s  END -> ACK (committed)` +
                (gaps ? `  [${gaps} gap(s) repaired]` : ''));
    return true;
  }
  console.log(`  kind ${o.id}: ${len} B  END -> ${e ? ('NAK ' + e.detail) : 'no reply'}` + (gaps ? `  [${gaps} gap(s)]` : ''));
  return false;
}

// ---------------------------------------------------------------- main ---
sock.on('error', e => { console.log('ABORT: socket ' + e.message); process.exit(2); });
sock.on('close', () => { if (!finished) { console.log('ABORT: link closed before the pack finished'); process.exit(2); } });

sock.connect(opt.port, dongleHost(), async () => {
  for (const c of ['C', SCMD, 'O']) { sock.write(c + '\r'); await sleep(200); }
  console.log(`bus: ${SCMD} (${opt.kbps} kbit/s), window ${opt.window} frames = ${opt.window * 6} B, ` +
              `sub-burst ${opt.burst} frames every ${opt.gap} ms`);

  flush();
  send(0x2A0, [0x01, 0, 0, 0, 0, 0, 0, 0]);
  const id = await takeStatus(2, 3000);
  if (!id) { console.log('ABORT: no answer to PING - is the node on this bus at this rate?'); process.exit(2); }
  const b = [];
  for (let k = 0; k + 1 < id.data.length; k += 2) b.push(parseInt(id.data.substr(k, 2), 16));
  console.log(`node: IDENT model ${b[0]}, version 2.${String(b[1]).padStart(2, '0')}, ` +
              `${b[2]} font slots, objects 0x${(b[3] || 0).toString(16).toUpperCase()}, maps ${b[4]}`);
  if (b[1] < 56) {
    console.log(`ABORT: v2.${b[1]} cannot report upload progress reliably - needs v2.56 (OP_PROGRESS + gap gate), flash FLASH-ME-v2.56-bench-500k-full.bin`);
    process.exit(3);
  }

  if (opt.wipe) {
    flush();
    send(0x2A0, [0x05, 0x06, 0, 0, 0, 0, 0, 0]);          // APPLY_WIPE = 6
    const w = await takeStatus(0, 5000);
    console.log('wipe:', (w && w.status === 0) ? 'store cleared' : 'refused (firmware older than v2.54?)');
    await sleep(400);
  }

  for (const o of objs) {
    let ok = false;
    for (let attempt = 0; attempt < 3 && !ok; attempt++) {
      if (attempt) { console.log(`  kind ${o.id}: retry ${attempt + 1}/3 at half the rate`); await sleep(300); }
      ok = await sendObject(o, attempt);
    }
    if (ok) committed++; else failed++;
  }

  flush();
  send(0x2A0, [0x05, 1, 0, 0, 0, 0, 0, 0]);              // APPLY design 1
  await sleep(200);
  send(0x2A0, [0x01, 0, 0, 0, 0, 0, 0, 0]);              // final IDENT
  const fin = await takeStatus(2, 3000);
  if (fin) {
    const f = [];
    for (let k = 0; k + 1 < fin.data.length; k += 2) f.push(parseInt(fin.data.substr(k, 2), 16));
    console.log(`IDENT after: fonts ${f[2]}, objects 0x${(f[3] || 0).toString(16).toUpperCase()}, maps ${f[4]}`);
  }
  console.log(`RESULT: ${committed} object(s) committed, ${failed} failed, ${objs.length} in the pack`);
  finished = true;
  sock.write('C\r');
  await sleep(150);
  sock.end();
  process.exit(failed ? 1 : 0);
});
