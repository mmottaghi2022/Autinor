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
const opt = { host: '', port: 8090, dry: false, only: 0 };   // host: --host, else discovered below
for (let i = 1; i < args.length; i++) {
  if (args[i] === '--host') opt.host = args[++i];
  else if (args[i] === '--port') opt.port = parseInt(args[++i], 10);
  else if (args[i] === '--obj') opt.only = parseInt(args[++i], 10);
  else if (args[i] === '--dry') opt.dry = true;
}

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
    const m = /^t2A1([0-9A-F]{2})([0-9A-F]{2})/.exec(line);          // node -> PC answers
    if (m) acks.push({ status: parseInt(m[1], 16), detail: parseInt(m[2], 16) });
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
  for (const c of ['C', 'S3', 'O']) { sock.write(c + '\r'); await sleep(120); }
  send(0x2A0, [0x01, 0, 0, 0, 0, 0, 0, 0]);                        // PING
  const id = await waitAck(400);
  console.log('node:', id ? `status ${id.status} detail ${id.detail} (IDENT)` : 'no answer to PING - is the node on this bus?');

  for (const o of objs) {
    if (opt.only && o.id !== opt.only) continue;
    const crc = crc32(o.data);
    // >64 KB needs OP_BEGIN2 (0x08): the 8-byte frame cannot hold kind + u32 length + CRC-32, so the
    // length goes in BEGIN and the CRC-32 in END (f[5] = 1 marks it present).
    const big = o.data.length > 0xFFFF;
    if (big) {
      send(0x2A0, [0x08, o.id, o.data.length & 255, (o.data.length >>> 8) & 255,
                   (o.data.length >>> 16) & 255, (o.data.length >>> 24) & 255, 0, 0]);
    } else {
      send(0x2A0, [0x02, o.id, o.data.length & 255, (o.data.length >> 8) & 255,
                   crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255]);
    }
    await waitAck(200);

    let seq = 0, sent = 0;
    for (let off = 0; off < o.data.length; off += 6) {
      const chunk = [0x03, seq & 255, 0, 0, 0, 0, 0, 0];
      for (let k = 0; k < 6 && off + k < o.data.length; k++) chunk[2 + k] = o.data[off + k];
      send(0x2A0, chunk);
      seq = (seq + 1) & 255; sent++;
      if ((sent % 4) === 0) {
        const a = await waitAck(300);
        if (a && a.status === 0) seq = a.detail;                     // node says what it wants next
        else if (a && a.status === 1) { console.log('  NAK', a.detail, '- aborting object', o.id); break; }
      }
      if ((sent % 200) === 0) process.stdout.write(`  obj ${o.id}: ${off + 6}/${o.data.length} B\r`);
    }
    send(0x2A0, big
      ? [0x04, crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255, 1, 0, 0]
      : [0x04, 0, 0, 0, 0, 0, 0, 0]);                                 // END (+ CRC-32 when it was deferred)
    const done = await waitAck(1500);
    console.log(`  obj ${o.id}: ${o.data.length} B sent, END -> ` +
      (done ? (done.status === 0 ? 'ACK (committed)' : 'NAK ' + done.detail) : 'no reply'));
  }

  send(0x2A0, [0x05, 1, 0, 0, 0, 0, 0, 0]);                          // APPLY active layout
  await sleep(200);
  sock.write('C\r');
  await sleep(100);
  sock.end();
});

sock.on('error', e => { console.error('socket:', e.message); process.exit(1); });
sock.on('close', () => process.exit(0));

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
