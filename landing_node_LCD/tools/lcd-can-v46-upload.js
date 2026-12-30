#!/usr/bin/env node
/*
 *  lcd-can-v46-upload.js -- V4.6 multi-node BROADCAST batch upload.
 *
 *      node tools/lcd-can-v46-upload.js --plan <file> [--gen N] [--host ip] [--port 8090] [--dry] [--raw]
 *                                       [--ackevery N] [--every N]   (V4.7 pacing, see the --ackevery note)
 *
 *  ONE shared DATA stream: every participating node receives the same DATA frame at the same time.
 *  Plan line (same shape as V4.4, one session and one pack per batch):
 *      uid=<24 hex>  sid=<session id 1..127>  pack=<file>
 *  SIDs (1..N) are assigned by this tool: 'S' trio on 0x7E0 at 100 kbit/s -> wake 'P' -> fresh
 *  connection at 500 kbit/s -> TARGET_SID per node -> ONE broadcast BEGIN2 -> ONE DATA stream ->
 *  ONE broadcast END2 -> ONE broadcast APPLY.  The engine is tools/v46-batch.js (tested offline in
 *  work/v36/host/v46-batch.test.js); this file is only its SLCAN transport.
 *
 *  EXIT: 0 every node committed (END2 status 7 for all), 1 the batch failed (the log names the node),
 *        3 the attempt counter is not usable, 4 bad arguments / plan / pack.
 *  The V4.4 sequential uploader (tools/lcd-can-v44-upload.js) is untouched and stays the default mode.
 */
'use strict';

const fs = require('fs');
const path = require('path');
const net = require('net');
const U = require('./uid-core.js');
const K = require('./v46-core.js');
const B = require('./v46-batch.js');
const A = require('./v44-attempt.js');
const J = require('./v46-journal.js');

const OUT = path.join(__dirname, 'out');
const GEN_FILE = path.join(OUT, 'v36-gen.txt');
const HOST_FILE = path.join(OUT, 'ican-wifi.txt');
const JOURNAL = path.join(OUT, 'v46-journal.json');
const STOP_FILE = path.join(OUT, 'v46-stop.txt');
const HOST_LOCK = path.join(OUT, 'v36-link.lock');
const COOLDOWN_MS = 6000;
const SCMD = { 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7', 1000: 'S8' };

const opt = { host: '', port: 8090, plan: '', gen: 0, dry: false, raw: false, apply: true, latency: 0, recover: false,
              ackEvery: 0, every: 0, ack16: false };
const sleep = ms => new Promise(r => setTimeout(r, ms));
const say = s => console.log(s);
function die(code, msg) { console.error('ERROR: ' + msg); process.exit(code); }

const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  const val = () => { if (i + 1 >= argv.length) die(4, 'missing value for ' + a); return argv[++i]; };
  if (a === '--plan') opt.plan = val();
  else if (a === '--host') opt.host = val();
  else if (a === '--port') opt.port = parseInt(val(), 10);
  else if (a === '--gen') opt.gen = parseInt(val(), 10) & 0xFFFF;
  else if (a === '--latency') opt.latency = parseInt(val(), 10) || 0;
  /* V4.7 SPEED: how often the host stops and waits for a DATA ACK (frames) and how often a PROGRESS
     round goes out (bursts of 24).  The node ACKs every 64 frames (proto.c DATA_ACK_EVERY); the host
     only has to LOOK at one of those boundaries, and every pause costs one full round trip through
     the dongle (measured 2026-12-27: ping RTT 118 ms, DATA ACK back ~410 ms -> the 64-frame gate held
     the stream at 74 frames/s = 440 B/s, a 43 KB pack took 110 s).  Both are multiples of 64 frames
     so the detail the node reports still matches what the host expects. */
  else if (a === '--ackevery') opt.ackEvery = parseInt(val(), 10) || 0;
  else if (a === '--ack16') opt.ack16 = true;      /* V5.0 nodes: 16-bit accepted count (d1 | d3<<8) */
  else if (a === '--every') opt.every = parseInt(val(), 10) || 0;
  else if (a === '--dry') opt.dry = true;
  else if (a === '--raw') opt.raw = true;
  else if (a === '--no-apply') opt.apply = false;
  else if (a === '--recover') opt.recover = true;
  else if (a === '-h' || a === '--help') {
    say('usage: lcd-can-v46-upload.js --plan <file> [--gen N] [--host ip] [--port 8090] [--dry] [--raw] [--no-apply] [--ackevery N] [--every N] [--ack16]');
    process.exit(0);
  } else die(4, 'unknown argument ' + a);
}
if (!opt.plan) die(4, 'need --plan <file> (V4.6 is a batch mode; there is no single-node form)');

function hostDefault() {
  if (opt.host) return opt.host;
  try { const m = /(\d{1,3}(?:\.\d{1,3}){3})/.exec(fs.readFileSync(HOST_FILE, 'utf8')); if (m) return m[1]; } catch (e) { }
  return '192.168.1.52';
}

function readPlan(file) {
  if (!fs.existsSync(file)) die(4, 'no such plan: ' + file);
  const nodes = [];
  const others = [];                 /* V4.6f: nodes on the bus that are NOT in this batch (SID cleared) */
  let packPath = '', ses = 0;
  for (const raw of fs.readFileSync(file, 'utf8').split(/\r?\n/)) {
    const ln = raw.trim();
    if (!ln || ln.startsWith('#')) continue;
    const mo = /^other=([0-9A-Fa-f]{24})$/.exec(ln);
    if (mo) { others.push(mo[1].toUpperCase()); continue; }
    const m = /^uid=([0-9A-Fa-f]{24})\s+sid=(\d+)\s+pack=(.*)$/.exec(ln);
    if (!m) die(4, 'plan line needs uid=<24 hex> sid=<session id> pack=<path>: ' + ln);
    const p = U.parseUid24(m[1]);
    if (!p.ok) die(4, 'plan uid: ' + p.error);
    const s = parseInt(m[2], 10);
    if (!ses) ses = s; else if (ses !== s) die(4, 'a V4.6 batch is ONE session: sid differs on: ' + ln);
    const pp = m[3].trim();
    const abs = path.isAbsolute(pp) ? pp : path.join(__dirname, '..', pp);
    if (!packPath) packPath = abs;
    else if (path.resolve(abs) !== path.resolve(packPath)) die(4, 'a V4.6 batch is ONE broadcast pack - two packs on the plan: ' + pp);
    nodes.push({ uidHex: p.hex });
  }
  if (!nodes.length) die(4, 'plan is empty: ' + file);
  if (!packPath) die(4, 'plan names no pack=');
  if (nodes.length > K.BATCH_MAX_NODES) die(4, 'V4.6: at most ' + K.BATCH_MAX_NODES + ' nodes per batch');
  if (ses < 1 || ses > 127) die(4, 'plan sid must be the session id 1..127');
  return { nodes, ses, packPath, others };
}

function parsePack(file) {
  if (!fs.existsSync(file)) die(4, 'no such pack: ' + file);
  const bin = fs.readFileSync(file);
  const magic = bin.slice(0, 4).toString('latin1');
  if (magic !== 'PK01' && magic !== 'PK02') die(4, 'not a node pack (magic "' + magic + '"): ' + file);
  const lb = (magic === 'PK02') ? 4 : 2;
  let q = 5;
  const objs = [];
  for (let i = 0; i < bin[4] && q + 1 + lb <= bin.length; i++) {
    const kind = bin[q];
    const len = lb === 4
      ? ((bin[q + 1] | (bin[q + 2] << 8) | (bin[q + 3] << 16) | (bin[q + 4] << 24)) >>> 0)
      : (bin[q + 1] | (bin[q + 2] << 8));
    const start = q + 1 + lb;
    objs.push({ kind, data: bin.slice(start, start + len) });
    q = start + len;
  }
  return { name: path.basename(file), objs, size: bin.length };
}

function readGen() {
  let g = 0;
  try { g = parseInt(fs.readFileSync(GEN_FILE, 'utf8').trim(), 10) & 0xFFFF; } catch (e) { }
  return g;
}
function saveGen(g) { try { fs.mkdirSync(OUT, { recursive: true }); fs.writeFileSync(GEN_FILE, String(g)); } catch (e) { } }
/* ------------------------------------------------------------------ transport (SLCAN over TCP) --- */

let sock = null, rxbuf = '', eng = null;
let probeTag = 0;              /* the first node of the plan: the tag of the rate-sensitive probe */
let probeTags = [];            /* every node's tag: ANY answer confirms the rate (a single node may be at
                                  the OTHER rate in a mixed bus - 3-node run of 2026-12-22: the probe was
                                  pinned to node 1, which was still at 100 while nodes 2/3 were at 500,
                                  and the link was declared "not taken" twice in a row) */
let identSeen = 0;             /* IDENT answers (status 2 on 0x2A1) seen on the current link */
let lastRtt = 0;               /* ms from the rate-probe PING to its answer: the dongle round trip */
let docSeen = [];              /* doctor answers on the current link (V4.6g pre-flight, see doctorPreflight) */

/* V4.7: THE iCAN CONTROLLER ON THE VERTICAL BUS.
   A V4.6 BROADCAST batch needs a DEDICATED bus.  The controller (iCan board) stays at 100 kbit/s
   while the 'P' wake moves every NODE to 500 kbit/s, so every one of its periodic frames is an error
   frame inside the programming window: measured 2026-12-29 15:5x with the controller powered -
   SID trio ok, OP_BATCH PING at 500 kbit/s still answered by all 3 nodes, then
   TARGET_SID gens 1636..1638 silence -> "no session ACCEPT from 50FF6C…".
   IDs below are CONTROLLER -> NODE only (docs\ican-canio-node.md §1): 0x023 door command,
   0x024/0x031 car LEDs, 0x02C/0x02D landing LEDs, and 0x010 floor/arrow/lantern (a car-display node
   may send 0x010 too, so it only counts when it repeats - it is periodic from the controller).
   0x01D/0x01E (door inputs) and 0x020/0x021 (car buttons) are NODE-originated and are NOT used. */
const CTL_IDS = new Set([0x010, 0x023, 0x024, 0x02C, 0x02D, 0x031]);
const CTL_HARD = [0x023, 0x024, 0x02C, 0x02D, 0x031];
const ctlSeen = new Map();     /* id -> frames seen on this link */

function onLine(ln) {
  const f = U.parseSlcan(ln);
  if (!f || f.type !== 'frame') return;
  if (CTL_IDS.has(f.id)) { ctlSeen.set(f.id, (ctlSeen.get(f.id) || 0) + 1); return; }
  if (f.id !== K.ID_DOWN && f.id !== K.ID_DISC) return;
  if (opt.raw) say('RX ' + f.bytes.map(x => x.toString(16).padStart(2, '0').toUpperCase()).join(' '));
  if (f.id === K.ID_DOWN && f.bytes[0] === 2) identSeen++;
  /* doctor answer: 0x7E0, d0 'N', d1 floor, d2 version major, d3 minor, d4 flags (8 = CAN not at 100 kbit/s) */
  if (f.id === K.ID_DISC && f.bytes[0] === 0x4E) {
    docSeen.push({ floor: f.bytes[1], major: f.bytes[2], minor: f.bytes[3], flags: f.bytes[4] });
  }
  if (eng) {
    /* V4.7: a frame that arrives while the engine WAITS for an answer measures that answer's latency -
       from the moment the last frame LEFT THE HOST (lastTxAt), not from a phase change: a phase that
       retries (OP_BATCH rounds) or a dongle reconnect inside a wait (dial waits 6 s) must not count. */
    if (WAIT_PHASES[phaseNow] && lastTxAt) noteAnswer(Date.now() - lastTxAt);
    eng.frame(f.id, f.bytes);
  }
}

/* PRE-FLIGHT (V4.6g): a node that CANNOT be woken is INVISIBLE to the tick list.  The identity scan
   (0x7E0 'I') is answered by V4.5+ firmware only, while the doctor request (0x7E0, d2 bit0 = 1,
   d3 = floor) is answered by every firmware (proto.c 2076-2120).  Bench 2026-12-26: a V2.44 node
   (floor 1) sat on the bus next to three V4.6 nodes; it has no 'P' handler, stayed at 100 kbit/s
   through the wake and error-flagged every 500 kbit/s frame - the batch went MIXED twice, named no
   node, and the operator could not see why (that node is not in the list).  So ask the doctor floor by
   floor BEFORE the first frame of the batch and refuse when something older than V4.5 answers. */
async function doctorPreflight() {
  docSeen = [];
  ctlSeen.clear();
  for (let floor = 0; floor <= 63; floor++) {
    try { sock.write(U.slcanLine(K.ID_DISC, [0, 0, 1, floor & 0x3F, 0, 0, 0, 0]) + '\r'); } catch (e) { return; }
    const t1 = Date.now();
    while (Date.now() - t1 < 40) await sleep(5);
  }
  await sleep(300);                          /* the dongle's own round trip is 60-460 ms */
  /* V4.7: the iCAN controller on this bus -> refuse BEFORE the first frame (see CTL_IDS): it keeps
     sending at 100 kbit/s while the nodes are woken to 500 kbit/s and the session phase then gets
     no clean answer ("no session ACCEPT from …").  Nothing is written to any node. */
  const ctlHard = CTL_HARD.filter(id => ctlSeen.has(id));
  if (ctlHard.length || (ctlSeen.get(0x010) || 0) >= 2) {
    const kinds = [...ctlSeen.entries()].filter(([id]) => CTL_IDS.has(id))
      .sort((a, b) => b[1] - a[1])
      .map(([id, n]) => '0x' + id.toString(16).toUpperCase().padStart(3, '0') + ' x' + n).join(', ');
    throw new Error('the iCAN CONTROLLER is on this bus (' + kinds + ' at 100 kbit/s) - a V4.6 BROADCAST batch ' +
      'needs a DEDICATED bus: the controller stays at 100 kbit/s while the nodes are woken to 500 kbit/s, so every ' +
      'one of its frames is an error frame in the programming window (measured 2026-12-29: SID trio ok, OP_BATCH ' +
      'PING answered, then TARGET_SID silent -> "no session ACCEPT"). ' +
      'Power the controller OFF (or unplug its CAN pair), then start again. Nothing was written to any node.');
  }
  const uniq = [];
  for (const d of docSeen) {
    if (!uniq.some(u => u.floor === d.floor && u.major === d.major && u.minor === d.minor)) uniq.push(d);
  }
  if (!uniq.length) { say('  pre-flight: no doctor answer at 100 kbit/s (a node may be at 500 - not checked)'); return; }
  const old = uniq.filter(d => d.major < 4 || (d.major === 4 && d.minor < 5));
  say('  pre-flight: ' + uniq.length + ' doctor answer(s) at 100 kbit/s - ' +
      uniq.map(d => 'floor ' + d.floor + ' v' + d.major + '.' + d.minor + (d.flags & 8 ? ' (CAN not at 100 kbit/s)' : '')).join(', '));
  if (old.length) {
    throw new Error('a node on this bus CANNOT be woken: ' +
      old.map(d => 'floor ' + d.floor + ' runs v' + d.major + '.' + d.minor).join(', ') +
      ' - the \'P\' wake needs V4.5 or newer, so that node stays at 100 kbit/s and error-flags every 500 kbit/s frame ' +
      '(the 500 kbit/s phase then answers nobody: "the bus is MIXED"). Disconnect it or flash V4.6, then start again. ' +
      'Nothing was sent to any node.');
  }
}

/* The server that started this batch owns the bus.  Closing it - or tools\stop-v36-upload.ps1, which kills
   the server - must not leave a V4.6 uploader behind that nobody can see or stop: it would keep the
   dongle's single SLCAN socket and leave the journal 'running' (the next start then refuses with
   RECOVERY REQUIRED).  Windows does not reparent a child, so process.ppid is still the server's pid and
   an unanswerable ppid means the server is gone.  The batch then stops the same way as the "stop V4.6
   batch" button: no more frames, SID cleanup at 100 kbit/s, journal closed - so no recovery is needed. */
function serverGone() {
  const pp = process.ppid || 0;
  if (pp <= 1) return false;                     /* no real parent (started by hand): cannot tell */
  try { process.kill(pp, 0); return false; }
  catch (e) { return !!(e && e.code === 'ESRCH'); }
}

/* The dongle (192.168.1.52:8090) serves ONE TCP client and needs a few seconds after a client goes away
   before it accepts the next connection.  Every tool therefore follows ONE rule through
   tools/out/v36-link.lock - its mtime is "the dongle last served a client": wait COOLDOWN_MS since then
   before connecting.  tools/lcd-can-identify.js and tools/lcd-can-v44-upload.js already do this; this
   uploader did not, so it reconnected 300 ms after closing its own socket: "connect ETIMEDOUT", and a
   dongle that then answered nobody until it was power-cycled.  It also never stamped the lock, so the
   GUI's "detect nodes" (lcd-can-identify.js) connected right after a batch for the same result. */
function markDongleUsed() { try { fs.writeFileSync(HOST_LOCK, String(Date.now())); } catch (e) { } }
async function waitDongleFree() {
  let age = Infinity;
  try { age = Date.now() - fs.statSync(HOST_LOCK).mtimeMs; } catch (e) { }
  if (age < COOLDOWN_MS) {
    say('  link: the dongle served a client ' + Math.round(age / 1000) + ' s ago - waiting ' +
        Math.ceil((COOLDOWN_MS - age) / 1000) + ' s for it to free the connection');
    await sleep(COOLDOWN_MS - age);
  }
}

/* Connect and open the SLCAN channel at one rate.  Whether the dongle really took that rate is NOT
   visible here - dial() confirms it with a rate-sensitive probe. */
async function openAt(rate) {
  const scmd = SCMD[rate] || 'S6';
  let err = null;
  for (let t = 0; t < 4; t++) {
    await waitDongleFree();            /* one client at a time, and the dongle needs its cooldown */
    try {
      sock = new net.Socket();
      sock.setNoDelay(true);
      sock.on('data', d => {
        rxbuf += d.toString('latin1');
        let i;
        while ((i = rxbuf.indexOf('\r')) >= 0) { const ln = rxbuf.slice(0, i).trim(); rxbuf = rxbuf.slice(i + 1); onLine(ln); }
      });
      sock.on('error', e => say('LINK error: ' + e.message));
      await new Promise((res, rej) => { sock.once('connect', res); sock.once('error', rej); sock.connect(opt.port, hostDefault()); });
      err = null;
      markDongleUsed();
      break;
    } catch (e) {
      err = e;
      try { sock.destroy(); } catch (e2) { }
      sock = null;
      markDongleUsed();                /* a failed dial counts too: do not hammer the dongle */
      await sleep(500);
    }
  }
  if (err) throw new Error('cannot reach the CAN dongle ' + hostDefault() + ':' + opt.port + ' (' + err.message + ')' +
                           ' - the dongle\'s TCP server is not accepting: power-cycle the dongle (it answers ping but not 8090)');
  for (const c of ['C', scmd, 'O']) { sock.write(c + '\r'); await sleep(200); }
  await sleep(400);
}

/* Milestone work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md §8 (retained, never fixed): THIS DONGLE DOES
   NOT ALWAYS HONOUR A BIT-RATE CHANGE (C / S3 | S6 / O).  Measured in V4.5: an in-place S3 produced 0
   answers for 3 nodes, twice; the identify tool, which always opens a fresh connection, always reaches
   them.  §8 therefore requires the rate to be CONFIRMED, never assumed:
       "the first frame after each open is a rate-sensitive probe (an identity answer at 100, a targeted
        PING at 500); no answer -> re-open the connection, do not take the rate on faith".
   The working V4.4 uploader does exactly that (onProgBus -> pingHere -> reconnectAt -> pingHere); this
   uploader did not - it wrote C / S6 / O, slept 400 ms and took the rate on faith.  So a dongle that
   stayed at 100 kbit/s looked exactly like a node that never woke: batch 20261222T102458 got SID_ACK and
   the 'P' answer at 100 kbit/s, then every OP_BATCH round and the targeted PING at "500" were silent,
   and the batch failed with "node(s) not on the 500 kbit/s programming bus" - the node, not the dongle,
   was blamed.  A targeted PING (0x2A0 op 0x01 + the node's tag) is answered by a node listening at THAT
   rate and by nobody at another, so it confirms the rate and the node's presence in one frame. */
const RATE_TRIES = 2;             /* one re-open of the connection per rate switch */
const RATE_PROBE_MS = 700;        /* the dongle's own round trip is 60-460 ms on this bench */
let lastRateConfirmed = true;     /* did the last dial() prove the rate with a targeted PING? */

/** One targeted PING on the current link; true when an IDENT (status 2 on 0x2A1) came back.
 *  Also measures the round trip: this is the dongle's own latency (60-460 ms on this bench), which the
 *  engine has to add to its response window or every answer arrives after its round has moved on. */
async function pingProbe(ms) {
  if (!sock || !probeTag) return false;
  const before = identSeen;
  const t0 = Date.now();
  try {
    for (const t of (probeTags.length ? probeTags : [probeTag])) sock.write(U.slcanLine(K.ID_UP, K.buildPing(t)) + '\r');
  } catch (e) { return false; }
  while (Date.now() - t0 < ms) {
    if (identSeen > before) { lastRtt = Math.max(lastRtt, Date.now() - t0); return true; }
    await sleep(5);
  }
  return false;
}

/** Wait for the node to answer a targeted PING at 100 kbit/s (after a batch the node is still at
 *  500: the session expiry and PROG_IDLE_MS (30 s) both call back_to_field_rate()).  Used before the
 *  SID cleanup so the cleanup is not sent into the void. */
async function waitNodeBack(maxMs) {
  const t0 = Date.now();
  while (Date.now() - t0 < maxMs) {
    if (await pingProbe(1000)) { lastRateConfirmed = true; return true; }
    await sleep(500);
  }
  return false;
}

/** What the engine adds to its response window.  --latency overrides it (0 = use the measurement).
 *
 *  V4.7: the window has to cover the round trip of an ANSWER, and that is NOT the probe's round trip.
 *  Measured 2026-12-27: the targeted PING (probe) came back in 118 ms, the DATA ACK after the 64th
 *  frame only ~410 ms later; in the 16x run (1 node, gate 1024 frames) the probe said 166 ms, the
 *  window was 368 ms and the batch died at frame 1024: "missing DATA ACK", then three OP_BATCH
 *  reconcile rounds (each waiting only 368 ms) unanswered - the node was answering, just after the
 *  window had closed.  So: 2 x probe RTT + 250 ms, floor 500 ms, cap 1500 ms.
 *
 *  The node count is NOT a multiplier any more: the slotted answers spread over (N-1) x 3 ms and that
 *  spread is already inside K.windowMs(N).  Multiplying by N gave one node 368 ms and two nodes 641 ms
 *  for the very same link - the 1-node run was the one that failed. */
/* cap 2500 ms since 2026-12-27: at 8x the answers measured 1313 ms and the window sat at 1384 ms - the
 * END2 / OP_BATCH STATUS rounds missed by a hair.  A slow answer must never be what ends a batch. */
const WIN_CAP = 2500;
function latencyMs() {
  if (opt.latency) return opt.latency;
  return Math.min(WIN_CAP, Math.max(500, lastRtt * 2 + 250));
}

/* ---- V4.7 ADAPTIVE RESPONSE WINDOW -------------------------------------------------------------
 * The window is no longer a fixed guess: it is the SLOWEST ANSWER SEEN so far + 5 %, floor 500 ms,
 * cap 1500 ms - and it only ever grows during a run.
 *
 *   noteAnswer(dt)  called every time a frame arrives while the engine is in a phase that WAITS for
 *                   an answer (SID / wake / session / BEGIN2 / DATA ACK / OP_BATCH round / END2) with
 *                   dt = ms since that wait opened.  This is the real answer latency, not the probe's.
 *   a missed DATA ACK grows the window 25 %: the answer came after the window had already closed.
 *
 * Start value = latencyMs() (2 x probe RTT + 250, floor 500) so the FIRST wait is already sane; from
 * then on the run teaches it.  Measured on this bench: probe 118-166 ms, DATA ACK ~410-460 ms, so the
 * 500 ms start holds and a slow answer pushes it up from there.
 */
let curLatency = 0, maxAnsMs = 0;
let phaseNow = '';                   /* the engine phase we are in (only WAIT_PHASES are measured) */
let lastTxAt = 0;                    /* when the last frame left the host - an answer is timed from here */
const WAIT_PHASES = { sid: 1, wake: 1, session: 1, begin2: 1, ackwait: 1, batch: 1, end2: 1, pingprobe: 1 };
function applyLatency(ms) {
  curLatency = Math.min(WIN_CAP, Math.max(500, Math.round(ms) || 0));
  if (eng) eng.setLatency(curLatency);
  return curLatency;
}
function noteAnswer(dt) {
  if (!(dt > 0) || dt > 2500) return;      /* > 2.5 s is a reconnect / stale frame, not an answer */
  if (dt > maxAnsMs) maxAnsMs = dt;
  const want = Math.ceil(maxAnsMs * 1.05);
  if (want > curLatency) {
    applyLatency(want);
    say('  window: slowest answer ' + dt + ' ms + 5 % -> response window ' + eng.state().windowMs + ' ms');
  }
}

/** Open the link at `rate` and CONFIRM the rate; a silent probe re-opens the connection (§8). */
async function dial(rate) {
  const at = hostDefault() + ':' + opt.port;
  lastRateConfirmed = false;
  for (let a = 0; a < RATE_TRIES; a++) {
    await openAt(rate);
    if (!probeTag) { lastRateConfirmed = true; say('LINK ' + rate + ' kbit/s on ' + at); return; }
    if (await pingProbe(RATE_PROBE_MS)) {
      lastRateConfirmed = true;
      say('LINK ' + rate + ' kbit/s on ' + at + ' (rate confirmed: the node answered a targeted PING)');
      return;
    }
    say('  link: NO answer to the targeted PING at ' + rate + ' kbit/s after the open - the dongle did not ' +
        'take the rate (V4.6 milestone §8)' + ((a + 1 < RATE_TRIES) ? ' - re-opening the connection' : ''));
    if (a + 1 < RATE_TRIES) { await closeLink(); await sleep(300); }
  }
  say('LINK ' + rate + ' kbit/s on ' + at + ' (rate NOT confirmed by a PING - the engine will say what answers)');
}

/* THE DONGLE DOES NOT SURVIVE AN ABRUPT CLOSE (icangui-web.ps1 /api/can/close, measured 2026-12-02):
   a RST from a client that goes away without finishing the handshake kills its SLCAN task - the device
   then answers ICMP but NOT 8090 (or accepts a connection and answers nothing) until it is power-cycled.
   Every client here therefore closes the way the GUI does: channel closed first ('C', let it be
   processed), then the socket shut down in BOTH directions, the dongle's own FIN awaited, and only then
   the handle dropped.  process.exit() with a half-closed socket still carrying unread RX frames is
   exactly the RST this avoids. */
function politeClose(s) {
  return new Promise(res => {
    let done = false;
    const fin = (clean) => { if (!done) { done = true; res(!!clean); } };
    s.once('close', () => fin(true));
    s.once('end', () => fin(true));    /* the dongle closed its side */
    try { s.end(); } catch (e) { fin(false); }
    setTimeout(() => fin(false), 2000);   /* never hang on a dongle that does not answer */
  });
}

async function closeLink() {
  if (!sock) return;
  const s = sock;
  sock = null;
  try { s.write('C\r'); await sleep(150); } catch (e) { }
  /* destroy() ONLY when the dongle closed its side too.  A destroy while the peer still holds the
     connection is the RST that kills its SLCAN task; if it never answers the FIN, the handle is left to
     the process exit (the OS then closes it without an abort). */
  if (await politeClose(s)) { try { s.destroy(); } catch (e) { } }
  /* stamp the shared rule: the dongle just lost its client and needs COOLDOWN_MS before the next one -
     this is what keeps the GUI's "detect nodes" (lcd-can-identify.js) from connecting too early and
     reporting "the dongle did not answer - power-cycle it" right after an upload */
  markDongleUsed();
}

/* V4.7: was the attempt id of this run ever put ON THE WIRE?  BEGIN2 (0x08) carries it (d6..d7).  An
   attempt that was allocated and then never reached a node (dongle unreachable, link lost, killed
   before the session opened) is NOT an ambiguous outcome: the counter is closed again instead of
   staying 'allocating' and refusing the next run with exit 3. */
let attOnWire = false;
function sendFrame(f) {
  if (f.bytes[0] === 0x08) attOnWire = true;
  lastTxAt = Date.now();            /* V4.7: an answer is timed from the last frame WE sent */
  if (opt.raw) say('TX ' + f.label + '  ' + f.bytes.map(x => x.toString(16).padStart(2, '0').toUpperCase()).join(' '));
  sock.write(U.slcanLine(f.id, f.bytes) + '\r');
}

/* ------------------------------------------------------------------ main ------------------------- */
async function main() {
  const plan = readPlan(opt.plan);
  const pack = parsePack(plan.packPath);
  const objects = pack.objs.map(o => ({ kind: o.kind, data: o.data }));
  const nodes = plan.nodes.map((n, i) => ({ uidHex: n.uidHex, sid: i + 1 }));
  probeTag = U.tagOf(K.uid12(nodes[0].uidHex)) >>> 0;   /* the rate-sensitive probe of dial() targets it */
  probeTags = nodes.map(n => U.tagOf(K.uid12(n.uidHex)) >>> 0);

  say('V4.6 BROADCAST batch: ' + nodes.length + ' node(s), session ' + plan.ses + ', pack ' + pack.name +
      ' (' + pack.objs.length + ' object(s), ' + pack.size + ' B)');
  nodes.forEach(n => say('  ' + n.uidHex + '  SID ' + n.sid));
  say('  one shared DATA stream, each frame transmitted ONCE, ' + nodes.length + ' node(s) receive it');
  if (plan.others.length) {
    say('  ' + plan.others.length + ' other node(s) on the bus are NOT in this batch - their SID is cleared (SID_SET 0) before the batch assigns its own: ' +
        plan.others.join(', '));
  }
  /* V4.7 pacing (see the --ackevery note at the top): the engine's defaults are the V4.4 cadence
     (64 / 8) and stay untouched so work\v36\host\v46-batch.test.js keeps testing exactly that; the
     SENDER asks for the faster cadence.  Overridable: --ackevery N --every N, or the environment
     ICAN_V46_ACK_EVERY / ICAN_V46_EVERY (the upload server's child inherits its own environment). */
  let ackEvery = opt.ackEvery || parseInt(process.env.ICAN_V46_ACK_EVERY || '', 10) || 192;
  let everyBursts = opt.every || parseInt(process.env.ICAN_V46_EVERY || '', 10) || 24;
  if (ackEvery % 64 !== 0) die(4, '--ackevery must be a multiple of 64 frames (the node ACKs every 64)');
  /* V4.7 - THE GATE CANNOT BE BIGGER THAN 256 FRAMES.  proto.c sends the DATA ACK detail as
     s_seqExpect = (STORE_Uploaded()/6) & 0xFF - ONE BYTE, the accepted frame count mod 256 - and sends an
     ACK every 64 accepted frames.  A gate of 512 frames therefore asks for detail 0, and the node emits
     detail 0 after 256 accepted frames as well: the host takes the HALF-gate ACK for the whole gate and
     streams the next 512 while the node is still 256 behind -> the backlog grows by half a gate per gate.
     Measured 2026-12-27 (graphic pack, 8x, FNT object 145 066 B = 24 178 frames): 47 gates all "answered"
     (detail 0), every OP_BATCH PROGRESS round unanswered, then END2 and 6 x STATUS rounds unanswered ->
     FAILED.  The 271- and 101-frame objects before it committed fine because they never reach a gate.
     With 64 / 128 / 256 no other count inside the gate carries the same detail, so those are exact; the
     biggest safe gate is 256 (4x). */
  /* V5.0 - THE GATE ABOVE 256 FRAMES.  proto.c ack_for_data now sends the accepted-frame count in 16 bits:
     d1 = count & 0xFF, d3 = count >> 8, so a gate of 512 / 1024 frames asks for a value only that many
     accepted frames can produce. `--ack16` (or ICAN_V46_COUNT16=1, which the upload server sets from the
     page) turns that read on; without it the V4.7 clamp below stays exactly as it was, because a V4.6 node
     puts floor_base in d3 and the 16-bit read would be wrong. */
  const ack16 = !!(opt.ack16 || process.env.ICAN_V46_COUNT16 === '1');
  if (ackEvery > 256 && !ack16) {
    const early = ackEvery & 0xFF;
    say('  pacing: a gate of ' + ackEvery + ' frames is NOT checkable on a V4.6 node - it reports (accepted frames & 0xFF)' +
        ' and ACKs every 64: detail ' + early + ' comes back after ' + (early || 256) +
        ' accepted frames, i.e. ' + (early ? 'a fraction' : 'half') + ' of the gate');
    say('          -> clamped to 256 frames (4x), the highest gate whose ACK detail is unambiguous');
    say('          (a V5.0 node reports the count in 16 bits: pass --ack16 - or ICAN_V46_COUNT16=1 - to use it)');
    ackEvery = 256;
  }
  if (ack16 && ackEvery > 32768)
    die(4, '--ackevery is limited to 32768 frames with --ack16 (the 16-bit count wraps at 65536)');
  /* V4.7 ALIGNMENT - why the big objects died at 10x / 16x and never at 4x:
     the OP_BATCH PROGRESS round is the one request the node must answer WHILE it is still digesting the
     stream.  At 4x (gate 256) the progress round (every 64 bursts = 1536 frames = 6 gates) always fell
     ON a gate boundary, i.e. right after the ACK pause had drained the node - answered.  At 10x (640)
     1536 = 2.4 gates and at 16x (1024) 1536 = 1.5 gates: the progress round landed 256 frames after a
     gate, on a node still ~0.7 s behind (that is what its ACK latency said: 677-684 ms) - the answer
     arrived after the round's own window, 3 rounds were missed and the batch aborted.  Small objects
     never reached a progress round at all (271 / 115 frames), which is why they "always worked".
     Fix, host only: make the progress interval a whole number of gates - every x 24 frames must be a
     multiple of ackEvery (lcm), so the round always lands after a pause instead of mid-stream. */
  {
    const lcm = (a, b) => { let x = a, y = b; while (y) { const t = x % y; x = y; y = t; } return (a / x) * b; };
    const aligned = lcm(ackEvery, 24) / 24;              /* bursts of 24 frames, exact */
    if ((everyBursts * 24) % ackEvery !== 0) {
      say('  pacing: progress every ' + everyBursts + ' burst(s) = ' + (everyBursts * 24) +
          ' frame(s) is NOT a whole number of ' + ackEvery + '-frame gates - a round would land mid-stream');
      say('          -> aligned to ' + aligned + ' burst(s) = ' + (aligned * 24) + ' frame(s) = ' +
          ((aligned * 24) / ackEvery) + ' gate(s)');
      everyBursts = aligned;
    }
  }
  say('  pacing: DATA ACK gate every ' + ackEvery + ' frame(s), OP_BATCH progress round every ' +
      everyBursts + ' burst(s) = ' + (everyBursts * 24) + ' frame(s) (on a gate boundary)');
  if (opt.dry) { say('dry run: nothing was sent, no socket was opened'); return 0; }

  /* V4.6 Phase D: a journal still 'running' means the previous batch did not close (host restart,
     killed process, lost dongle).  Its outcome is NOT success and it is never resumed: --recover
     reconciles from scratch - new SIDs, a new generation, an OP_BATCH check of every node before
     any DATA is sent. */
  const prev = J.read(JOURNAL);
  if (J.isOpen(prev) && !opt.recover) {
    die(9, 'RECOVERY REQUIRED - the previous V4.6 batch did not close (journal state=running, batch ' +
           prev.batch + ', phase ' + prev.phase + '): its outcome is NOT success. Re-run with --recover ' +
           '(POST /v46/recover) to reconcile every node from scratch.');
  }
  if (opt.recover) {
    say(J.isOpen(prev) ? ('RECOVER: journal batch ' + prev.batch + ' was left in phase ' + prev.phase +
                          ' - reconciling from scratch (new SIDs, new generation, fresh OP_BATCH checks)')
                       : 'RECOVER: no unclosed journal - starting a fresh batch');
  }

  /* V4.7: an attempt left 'allocating' with NOTHING running any more is STALE (host killed mid-run,
     operator stop, a crash).  The fail-closed rule exists for an AMBIGUOUS outcome - a node that may
     still be holding the attempt - not for a host that is no longer there: when no upload lock is
     held and the journal is closed, close the attempt and go on.  The id is consumed either way (the
     next allocate is last + 1, an id is never reused).  Without this the next upload died with
     "attempt counter status allocating - provision it first" and needed a hand repair. */
  let st = A.load(OUT);
  if (st.status === 'allocating') {
    const lk = A.readLock(OUT);
    const jr = J.read(JOURNAL);
    if (!lk && !J.isOpen(jr)) {
      const f = A.finish(OUT);
      if (f && f.ok) say('attempt counter: attempt ' + st.last + ' was left allocating with nothing running - closed, state idle');
      st = A.load(OUT);
    }
  }
  if (st.status !== 'ok') die(3, 'attempt counter status ' + st.status + ' - provision it first (v44-attempt.js)');

  let gen = opt.gen || readGen();
  let lastAtt = 0;
  eng = B.create({
    nodes, ses: plan.ses, objects, others: plan.others,
    opts: { apply: opt.apply, latencyMs: opt.latency, ackEvery: ackEvery, every: everyBursts, ack16: ack16 },
    nextAttempt: () => {
      /* V4.6e: the attempt counter is fail-closed and holds ONE id at a time (v44-attempt.js: allocate
         needs state=idle).  The engine asks for a fresh id per object, so the id of the object that just
         reached its verdict (END2 committed / failed, BEGIN2 refused, DATA NAK) must be closed here
         before the next one is allocated.  Bench 2026-12-22: object 1 committed with att 64, object 2
         got "attempt counter refused: allocating", was sent with att=1 and the node refused it
         NAK 14 (stale attempt id, s_attHigh = 64). */
      if (lastAtt && eng && eng.state().verdictNow) {
        const f = A.finish(OUT);
        if (f && f.ok) say('attempt counter: attempt ' + lastAtt + ' closed - state idle');
      }
      const a = A.allocate(OUT);
      if (!a.ok) { say('attempt counter refused: ' + a.reason + ' - object ' + (eng ? eng.state().obj + 1 : '?') + ' cannot start'); return 1; }
      lastAtt = a.id;
      return a.id;
    },
    nextGen: () => { gen = (gen >= 65535) ? 1 : gen + 1; saveGen(gen); return gen; },
    /* V4.6d: the node's persisted generation can be AHEAD of tools\out\v36-gen.txt (a reset counter, or
       the node was last written by another host - the V4.4 host left this bench node ahead on
       2026-12-22 and TARGET_SID answered SES 3).  The engine probes upward exactly as V3.6 does
       (n = base+1, +2, +4 ...); this keeps the counter file in step with the value that was accepted. */
    bumpGen: (step) => { gen += step; while (gen > 65535) gen -= 65535; if (gen < 1) gen = 1; saveGen(gen); return gen; },
  });

  /* V4.6 Phase D: the persistent journal - open while the batch runs, closed with the outcome */
  const info = { batch: new Date().toISOString().replace(/[-:.]/g, '').slice(0, 15), plan: opt.plan,
                 session: plan.ses, pack: { name: pack.name, bytes: pack.size, objects: pack.objs.length },
                 nodes: nodes.map(n => ({ uid: n.uidHex, sid: n.sid })), started: new Date().toISOString() };
  try { fs.unlinkSync(STOP_FILE); } catch (e) { }
  J.write(JOURNAL, J.make(info, null, new Date().toISOString()));

  let rate = 100;
  await dial(rate);
  await doctorPreflight();           /* V4.6g: refuses when a node older than V4.5 is on the bus */
  /* V4.7: the window is ONE answer round trip plus the slot spread K.windowMs(N); it is no longer
     multiplied by the node count (that gave 368 ms for 1 node and 641 ms for 2 on the same link) and
     it is ADAPTIVE from here on - every answer the run sees teaches it (noteAnswer). */
  applyLatency(latencyMs());
  say('  link: round trip ' + lastRtt + ' ms -> response window ' + eng.state().windowMs +
      ' ms (' + curLatency + ' ms answer window + ' + K.windowMs(nodes.length) + ' ms slot for ' + nodes.length + ' node(s)); adaptive: slowest answer + 5 %');
  if (lastRtt > 0) noteAnswer(lastRtt);
  const t0 = Date.now();
  let lastEv = 0, lastJ = 0, stopped = false, stopWhy = '', stall = 0;
  while (!eng.done()) {
    try { if (fs.existsSync(STOP_FILE)) { stopped = true; stopWhy = 'stopped by operator'; break; } } catch (e) { }
    if (serverGone()) { stopped = true; stopWhy = 'the upload server is gone'; break; }
    const out = eng.tick(Date.now() - t0 - stall);
    /* V4.7: which phase the engine is in - a frame that arrives while it WAITS for an answer measures
       that answer (see noteAnswer / onLine); sendFrame stamps lastTxAt. */
    phaseNow = eng.state().phase;
    /* the rate FIRST, the frames after: the tick that opens the session phase also emits the first
       TARGET_SID - sending it on the old (100 kbit/s) link lost it (gen 1317 in the bench log). */
    const want = eng.rate();
    if (eng.done()) break;         /* a failed batch must not dial 500 kbit/s for nothing */
    if (want !== rate) {           /* fresh connection per rate (V4.5 finding: in-place S3/S6 unreliable) */
      const d0 = Date.now();
      await closeLink();
      await sleep(300);            /* the dongle frees its one connection a moment after the close */
      rate = want;
      await dial(rate);
      /* the probe re-measured the round trip on this link: never SHRINK an adapted window */
      applyLatency(Math.max(curLatency, latencyMs()));
      stall += Date.now() - d0;    /* the reconnect is downtime: do not count it against the wait windows */
    }
    for (const f of out) sendFrame(f);
    while (lastEv < eng.events.length) {
      const evm = eng.events[lastEv++].msg;
      say('  ' + eng.events[lastEv - 1].at + ' ms  ' + evm);
      /* the answer came after the window had closed: widen it 25 % and carry on */
      if (/^missing DATA ACK/.test(evm)) {
        const before = eng.state().windowMs;
        applyLatency(curLatency * 1.25);
        say('  window: ' + before + ' ms was too short for this answer - widened to ' + eng.state().windowMs + ' ms');
      }
    }
    if (Date.now() - lastJ > 200) {
      lastJ = Date.now();
      J.write(JOURNAL, J.make(info, eng.state(), new Date().toISOString()));
    }
    await sleep(1);
  }
  while (lastEv < eng.events.length) say('  ' + eng.events[lastEv].at + ' ms  ' + eng.events[lastEv++].msg);

  const res = eng.result() || { ok: false, error: stopped ? (stopWhy || 'stopped by operator') : 'no result', nodes: eng.state().nodes };
  say('RESULT: ' + (res.ok ? 'batch committed on all ' + nodes.length + ' node(s)' : ('FAILED - ' + res.error)));
  res.nodes.forEach(n => say('  ' + n.uidHex + '  SID ' + n.sid + '  END2 ' + (n.end2 || '-') + '  ack ' + (n.ackSeq === null ? '-' : n.ackSeq)));
  if (!res.ok && !lastRateConfirmed) {
    say('  NOTE: the ' + rate + ' kbit/s link was NOT confirmed by a targeted PING after its open.');
    if (rate === 100) {
      say('        Commonest cause: the NODE is still at 500 kbit/s (it was woken by the previous run and its' +
          ' return to 100 kbit/s failed) or parked in CAN init mode - it answers nothing at any rate.');
      say('        -> POWER-CYCLE THE NODE.  Power-cycling the dongle does not change this.  V4.6b' +
          ' (firmware_4/out/lcdnode-full-v4.6.bin) retries the rate switch every 20 ms and recovers by itself.');
    } else {
      say('        Either the dongle did not take the rate (S6) or no node is on the programming bus: power-cycle' +
          ' the dongle (its SLCAN task can die when a client goes away) and check the node is powered.');
    }
  }

  if (!res.ok) {
    /* safe cleanup: clear the SIDs that were assigned (uid-verified trio, SID 0) */
    const cl = eng.cleanup();
    if (cl.length) {
      try {
        if (rate !== 100) { await closeLink(); rate = 100; await dial(100); }
        /* after a batch the node is normally still at 500 kbit/s (the session expiry and PROG_IDLE_MS,
           30 s, are what call back_to_field_rate()): the cleanup is a 100 kbit/s frame, so wait for the
           node instead of sending it into the void */
        if (!lastRateConfirmed) {
          say('  waiting up to 35 s for the node to come back to 100 kbit/s (its window is 30 s) ...');
          if (await waitNodeBack(35000)) say('  the node answers at 100 kbit/s again');
          else say('  the node did NOT come back to 100 kbit/s in 35 s - power-cycle the NODE');
        }
        if (lastRateConfirmed) {
          const t1 = Date.now();
          for (const f of cl) {
            while (Date.now() - t1 < f.at) await sleep(1);
            sendFrame(f);
          }
          await sleep(60);
          say('SID cleanup sent to ' + (cl.length / 3) + ' node(s)');
        } else {
          say('SID cleanup NOT sent - a node at 500 kbit/s cannot hear it');
        }
      } catch (e) { say('SID cleanup failed: ' + e.message); }
    }
  }
  /* close the journal: state 'closed' + the outcome (it is never left 'running' by a normal exit) */
  J.write(JOURNAL, J.close(J.make(info, eng.state(), new Date().toISOString()), res.ok,
                           res.error || (stopped ? (stopWhy || 'stopped by operator') : ''), new Date().toISOString()));
  /* the attempt counter is fail-closed: 'allocating' until the attempt reaches a VERDICT.  A failure the
     node itself answered (END2 committed / END2 failed / BEGIN2 refused / DATA NAK) is closed here, so
     the next run is not refused with "attempt counter status allocating" - measured: a failed V4.6 batch
     left attempt 62 'allocating' and the next start died with exit 3.
     V4.7 closes two more cases that are NOT ambiguous: an operator STOP (the batch was aborted on
     purpose, nothing committed) and an attempt whose BEGIN2 never left the host (!attOnWire).  An
     AMBIGUOUS outcome (frames sent, no answer, link lost) still stays 'allocating' on purpose; the
     next run then closes it itself if nothing is running any more (see the check at A.load above). */
  if (res.ok || eng.state().attemptVerdict || !attOnWire || stopped) {
    try {
      const f = A.finish(OUT);
      if (f && f.ok) say('attempt counter: attempt ' + eng.state().att + ' closed - state idle' +
                         (attOnWire ? '' : ' (the attempt never reached a node)'));
    } catch (e) { }
  }
  await closeLink();
  return stopped ? 7 : (res.ok ? 0 : 1);
}

main().then(code => process.exit(code || 0))
  .catch(async e => {
    say('ERROR: ' + (e && e.message));
    /* NEVER leave the journal 'running' on an exception (dongle unreachable, socket error, ...): a batch
       that died before its first frame is a closed, failed batch - the next start must not demand a
       recovery for it (that is what left "journal state=running, phase new" on the bench). */
    try {
      const cur = J.read(JOURNAL);
      if (J.isOpen(cur)) {
        J.write(JOURNAL, J.close(cur, false, (e && e.message) || 'uploader error', new Date().toISOString()));
        say('journal closed as failed: ' + (e && e.message));
      }
    } catch (e2) { }
    /* the attempt id was allocated but no BEGIN2 reached a node (dongle unreachable, link lost
       before the session): close it, or the next run dies with "attempt counter status allocating" */
    if (!attOnWire) {
      try {
        const f = A.finish(OUT);
        if (f && f.ok) say('attempt counter: nothing was sent on this attempt - state idle');
      } catch (e4) { }
    }
    try { await closeLink(); } catch (e3) { }        /* never exit with the socket half-closed (RST) */
    process.exit(1);
  });

