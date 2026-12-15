/*
 *  lcd-can-v36-upload.js -- CAN pack upload for V3.x firmware (UID-authenticated session).
 *
 *  WHY A SEPARATE TOOL. tools/lcd-upload.js is the V2 sender: it begins a transfer with no session, so a V3
 *  node answers NAK 10 (NAK_NO_SESSION) to the very first BEGIN and nothing moves. Extending it would put a
 *  session state machine inside the tool the serial path and the old GUI still rely on. This one is additive and
 *  self-contained; the serial sender (lcd-upload-uart.ps1) and the V2 CAN sender are untouched.
 *
 *  PROTOCOL (firmware_4/app/proto.c):
 *      PING    0x01                     -> 0x2A1 status 2 IDENT (d3 = minor)
 *      TARGET  0x0B tag(4) sid gen(2)   -> 8B 01 SES_UID     (rate must be exactly 500 kbit/s)
 *      UID_LO  0x0C uid[0..5] sid       -> (no answer: a lone half is never answered)
 *      UID_HI  0x0D uid[6..11] sid      -> 8B 00 SES_ACCEPT  (only after the generation is persisted)
 *      BEGIN   0x02 kind len(2) crc(4)  -> ACK 0            (or BEGIN2 0x08 for >64 KB)
 *      DATA    0x03 seq + 6 bytes       -> ACK every 16 frames, detail = next seq it wants
 *      END     0x04 … 1 sid 0           -> ACK 0 = committed (CRC here when it was deferred)
 *      APPLY   0x05 1 … sid             -> ACK 0
 *
 *  USAGE
 *      node tools/lcd-can-v36-upload.js <pack.bin> --uid <24 hex> [--sid 1] [--gen N]
 *           [--host 192.168.1.52] [--port 8090] [--kbps 500] [--obj <id>] [--dry]
 *
 *  EXIT   0 every object committed and applied
 *         1 an object failed         2 no link to the dongle
 *         3 the session was refused  4 the pack could not be read
 */
'use strict';

const net = require('net');
const fs = require('fs');
const path = require('path');
const U = require('./uid-core.js');

// ------------------------------------------------------------------ arguments ----------------------
const args = process.argv.slice(2);
const opt = { host: '', port: 8090, kbps: 500, uid: null, sid: 1, gen: 0, dry: false,
              burst: 12, gap: 6, tries: 4, only: 0, onlyIndex: 0, onlyList: null, identify: false, raw: false,
              settle: 3500 };
/* SETTLE. After an object is committed the node holds a 3 s post-commit window (main.c: g_lastCommitMs) and
   then reloads the fonts/layouts out of NAND and repaints. BEGIN frames sent in that window are simply not
   drained, which the tool reports as "BEGIN unanswered" (the node is busy, not dead). So wait settle ms
   before opening the next object instead of hammering the bus straight after "committed (END ACK)". */
let file = null;
for (let i = 0; i < args.length; i++) {
  const a = args[i], nx = () => args[++i];
  if (a === '--host') opt.host = nx();
  else if (a === '--port') opt.port = parseInt(nx(), 10);
  else if (a === '--kbps') opt.kbps = parseInt(nx(), 10);
  else if (a === '--uid') opt.uid = nx();
  else if (a === '--sid') opt.sid = parseInt(nx(), 10) & 0x7F;
  else if (a === '--gen') opt.gen = parseInt(nx(), 10) & 0xFFFF;
  else if (a === '--obj') opt.only = parseInt(nx(), 10);
  else if (a === '--only-index' || a === '--index') opt.onlyIndex = Math.max(0, parseInt(nx(), 10) || 0);
  else if (a === '--only-list') opt.onlyList = String(nx() || '').split(',')
        .map(v => parseInt(v, 10)).filter(v => v > 0);
  else if (a === '--settle') opt.settle = Math.max(0, parseInt(nx(), 10) || 0);
  else if (a === '--burst') opt.burst = Math.max(1, parseInt(nx(), 10));
  else if (a === '--gap') opt.gap = Math.max(0, parseInt(nx(), 10));
  else if (a === '--tries') opt.tries = Math.max(1, parseInt(nx(), 10));
  else if (a === '--dry') opt.dry = true;
  else if (a === '--identify') opt.identify = true;
  else if (a === '--raw') opt.raw = true;
  else if (!a.startsWith('--')) file = a;
}
function die(code, m) { console.error(m); process.exit(code); }
function say(s) { console.log(s); }

if (!file && !opt.identify) die(4, 'usage: lcd-can-v36-upload.js <pack.bin> --uid <24 hex> [--sid 1] [--gen N] [--host ip]');
let UID = null;
if (!opt.identify) {
  const p = U.parseUid24(opt.uid);
  if (!p.ok) die(4, '--uid: ' + p.error);
  UID = p.bytes;
  if (!opt.sid) die(4, '--sid must be 1..127 (0 is reserved by the protocol)');
}
// A session's generation must be NEWER than the last one the node persisted, and the node remembers it across
// reboots (proto.c:947, gen.h). Date.now()%32767 is not monotonic - a later run can easily be "older" and the
// node answers 8B 03 SES_STALE_GEN, which is exactly what happened after a successful session persisted 28333.
// So the counter lives in a file and only ever goes up.
const GEN_FILE = path.join(__dirname, 'out', 'v36-gen.txt');
function loadGen() { try { return parseInt(fs.readFileSync(GEN_FILE, 'utf8'), 10) || 0; } catch (e) { return 0; } }
function saveGen(g) { try { fs.mkdirSync(path.dirname(GEN_FILE), { recursive: true }); fs.writeFileSync(GEN_FILE, String(g)); } catch (e) { } }
let GEN = 0;
if (opt.gen) { GEN = opt.gen; }
else {
  const last = loadGen();
  /* gen.h: GEN_Usable(n) is "n != 0" - the usable range is 1..65535 - and "newer" is
     ((n - stored) & 0xFFFF) in 1..32767. So 65535 wraps to 1 with delta 2, which is still newer.
     (This used to stop at 32767, which parked the counter exactly where nothing looks newer.) */
  GEN = (last >= 1 && last < 65535) ? (last + 1) : 1;
}
saveGen(GEN);

// pack (PK01/PK02 - same reader as the V2 tool and the designer) - not needed for --identify
const objs = [];
if (file) {
  if (!fs.existsSync(file)) die(4, 'no such file: ' + file);
  const bin = fs.readFileSync(file);
  const magic = bin.slice(0, 4).toString('latin1');
  if (magic !== 'PK01' && magic !== 'PK02') die(4, 'not a node pack (magic "' + magic + '")');
  const lenBytes = (magic === 'PK02') ? 4 : 2;
  let q = 5;
  for (let i = 0; i < bin[4]; i++) {
    const id = bin[q];
    const len = (lenBytes === 4)
      ? (bin[q + 1] | (bin[q + 2] << 8) | (bin[q + 3] << 16) | (bin[q + 4] << 24)) >>> 0
      : (bin[q + 1] | (bin[q + 2] << 8));
    const start = q + 1 + lenBytes;
    objs.push({ id, data: bin.slice(start, start + len) });
    q = start + len;
  }
  say('pack ' + path.basename(file) + ': ' + bin.length + ' B, ' + objs.length + ' object(s), ' + magic);
  say('uid ' + p_hex(UID) + '  tag 0x' + U.tagOf(UID).toString(16).toUpperCase().padStart(8, '0') +
      '  sid ' + opt.sid + '  gen ' + GEN + '  ' + opt.kbps + ' kbit/s');
  /* The pack's contents with a POSITION for each object, so "upload only #7" is a number the operator can read
     off this list instead of guessing. --only-index N sends exactly that one; --obj <kind> sends every object of
     one kind. */
  objs.forEach((o, k) => say('  #' + (k + 1) + '  id ' + o.id + '  ' + String(o.data.length).padStart(6) +
                             ' B  ' + o.data.slice(0, 4).toString('latin1')));
  if (opt.onlyIndex) say('  only object #' + opt.onlyIndex + ' will be sent');
  if (opt.only) say('  only kind id ' + opt.only + ' will be sent');
}
function p_hex(u) { return u.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join(''); }

// ------------------------------------------------------------------ CRC-32 (the designer's) --------
const CRC_T = (() => {
  const t = new Uint32Array(256);
  for (let i = 0; i < 256; i++) { let c = i; for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1); t[i] = c >>> 0; }
  return t;
})();
function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; i++) c = CRC_T[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

// ------------------------------------------------------------------ link ---------------------------
/* THE DONGLE DOES NOT SURVIVE RAPID RECONNECTS. It is an ESP32 SLCAN bridge with a single client slot; a
   handful of connect/abandon cycles in a few seconds took it off the network entirely (no ping, no :8090),
   which is why nothing - not even the GUI - could talk to it until it was power-cycled.
   So a run refuses to open the link if another run opened it within COOLDOWN_MS. A one-shot CLI run is
   serialised by nature; this guard exists for the case that actually broke it: a page, or a script, firing
   identify / probe / upload back to back. */
const COOLDOWN_MS = 6000;
const LOCK = path.join(__dirname, 'out', 'v36-link.lock');
function lockAgeMs() {
  try { return Date.now() - fs.statSync(LOCK).mtimeMs; } catch (e) { return Infinity; }
}
function stampLock() {
  try { fs.mkdirSync(path.dirname(LOCK), { recursive: true }); fs.writeFileSync(LOCK, String(Date.now())); } catch (e) { }
}
// The dongle serves ONE SLCAN client, and it does not free the slot the moment a one-shot socket closes:
// the next connect is accepted by TCP but its frames are ignored. Measured on the bench - run 1 answers,
// run 2 is silent, run 3 answers - while a PING through the GUI's persistent link answers instantly. So the
// link is created per attempt and silence is treated as "reopen", never as "the node is dead".
let sock = null;
let rx = '', seq = 0, bel = 0, errLines = 0, txLines = 0, dongleLines = [];
const frames = [];
const T0 = Date.now();
function ts() { return String(Date.now() - T0).padStart(6) + ' ms'; }
function newSock() {
  const s = new net.Socket();
  s.setNoDelay(true);
  s.on('data', d => {
  rx += d.toString('latin1');
  let i;
  while ((i = rx.indexOf('\r')) >= 0) {
    const ln = rx.slice(0, i).trim();
    rx = rx.slice(i + 1);
    const f = U.parseSlcan(ln);
    if (opt.raw) say('RX ' + ts() + '  ' + (ln || '(empty line = CR: the dongle accepted the command)'));
    if (!f) {
      /* Anything that is not an SLCAN frame and not empty is a dongle diagnostic answer (V1013, P<state>...,
         D<counters>, F<flags>) or a banner. Keep it so a run can report what the bridge said about itself. */
      if (ln && ln !== '\u0007' && !/^[Ff][0-9A-Fa-f]*$/.test(ln)) { dongleLines.push(ln); if (opt.raw) say('    (dongle text)'); }
      continue;
    }
    if (f.type === 'bel') {
      /* THE DONGLE REFUSED A TRANSMIT. twai_transmit() in slcan.c returns BEL when it could not queue the frame
         (TX queue full after 20 ms) or the bus is closed. Counted before, but never SHOWN - so a BEGIN that
         never left the dongle looked exactly like a frame lost on the bus. */
      bel++;
      say('    RX BEL at ' + ts() + ' - the dongle REFUSED a transmit (' + f.text + ')');
      continue;
    }
    if (f.type === 'error') { errLines++; dongleLines.push(ln); say('    RX SLCAN status line at ' + ts() + ': ' + ln); continue; }
    if (f.type !== 'frame') continue;
    if (f.id !== 0x2A0 && f.id !== 0x2A1 && f.id !== 0x7E0) continue;   // 0x7E0 matters for --identify
    frames.push({ seq: ++seq, id: f.id, bytes: f.bytes, at: Date.now() });
  }
  });
  return s;
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
function send(id, bytes) {
  const line = U.slcanLine(id, bytes);
  txLines++;
  if (opt.raw) say('TX ' + ts() + '  ' + line);
  sock.write(line + '\r');
}
/* The bridge drops the first frame after a quiet gap (measured with the node's DIAG console). Every burst is
   therefore preceded by a PING - a frame the node always answers and that costs nothing - so the loss lands
   on the PING instead of on a DATA frame whose absence would break the sequence. Duplicating a DATA frame
   instead is NOT allowed: the node's sequence check would answer NAK 3. */
async function prime() { send(0x2A0, [0x01, 0, 0, 0, 0, 0, 0, 0]); await sleep(25); }
function cursor() { return seq; }
function classify(b) { return U.classifyAnswer(b); }
/* Every frame the node put on 0x2A0/0x2A1 since `c`, verbatim. Without this a refusal and a deaf node
   look identical, which is the trap V3.4 was diagnosed through. */
function dumpSince(c) {
  const list = frames.filter(f => f.seq > c);
  if (!list.length) { say('    (nothing came back on 0x2A1 at all)'); return; }
  list.forEach(f => say('    <- 0x' + f.id.toString(16).toUpperCase() + '  ' + p_hex(f.bytes)));
}

function scmd() { return { 100: 'S3', 125: 'S4', 250: 'S5', 500: 'S6', 800: 'S7', 1000: 'S8' }[opt.kbps] || 'S6'; }
async function openLink() {
  const age = lockAgeMs();
  if (age < COOLDOWN_MS) {
    const wait = Math.ceil((COOLDOWN_MS - age) / 1000);
    say('  link: the dongle served a client ' + Math.round(age / 1000) + ' s ago - waiting ' + wait +
        ' s (rapid reconnects take it off the network)');
    await sleep(COOLDOWN_MS - age);
  }
  stampLock();
  // A net.Socket emits 'connect', NOT 'open' ('open' is an fs stream event).
  sock = newSock();
  rx = '';
  await new Promise((res, rej) => { sock.once('connect', res); sock.once('error', rej); sock.connect(opt.port, opt.host); });
  for (const c of ['C', scmd(), 'O']) { sock.write(c + '\r'); await sleep(200); }
  await sleep(400);            // the dongle drops the first frame sent immediately after 'O' (measured)
  if (opt.raw) await dongleReport('dongle at open');
  return scmd();
}
/* DONGLE SELF-REPORT (read-only SLCAN commands, no CAN frame): V version, P TWAI link counters
   (state/TEC/REC/arb_lost/bus_err/tx_failed/rx_missed/rx_overrun), D diagnostic counters
   (twaiFrames,records,usbFlushes,tcpSends,drops), F status flags. P and D are per driver install (the
   'O' at open reinstalls TWAI), so calling this at open and again before 'C' gives the run's DELTA:
   non-zero arb_lost/bus_err/tx_failed means the dongle itself retransmitted or dropped frames,
   which is the only way a duplicated 0x2A0 can reach the node (the node's bxCAN cannot duplicate). */
async function dongleReport(tag) {
  dongleLines = [];
  for (const c of ['V', 'P', 'D', 'F']) { sock.write(c + '\r'); await sleep(120); }
  say('  ' + tag + ': ' + (dongleLines.length ? dongleLines.join(' | ') : '(no self-report lines)'));
  return dongleLines.slice();
}
async function closeLink() {
  if (!sock) return;
  try { sock.write('C\r'); await sleep(250); } catch (e) { }
  try { sock.end(); } catch (e) { }
  sock = null;
}

if (opt.dry) {
  objs.forEach(o => say('  (dry) obj ' + o.id + '  ' + o.data.length + ' B  ' + o.data.slice(0, 4).toString('latin1') +
                        '  crc 0x' + crc32(o.data).toString(16).toUpperCase().padStart(8, '0')));
  say('dry run: nothing was transmitted, no socket was opened');
  process.exit(0);
}

// ------------------------------------------------------------------ session ------------------------
/* THE LEAD LOSES ANSWERS. work/can-upload-com.ps1:255 says it in this repo's own words - "the node loses
   every other answer on this lead (seen with PING too)" - so a single unanswered request means nothing.
   Every request is therefore retried on silence, and silence is never read as a verdict:
     - PING     is harmless to repeat.
     - TARGET   repeats with the SAME generation: before activation the node answers 8B 01 every time, so a
                duplicate is not harmful. After activation the same generation answers 8B 03 SES_STALE_GEN,
                which is exactly how this lead PROVES a session was persisted (can-upload-com.ps1:271-273).
     - UID halves are NOT repeated blindly: once the node has them its state is no longer SES_NONE and it
                rejects the pair silently (proto.c:1022). A missing ACCEPT is therefore verified with the
                TARGET probe above instead of being re-sent.
*/
async function ask(frame, want, tries, waitMs, label) {
  for (let t = 1; t <= tries; t++) {
    const c = cursor();
    send(0x2A0, frame);
    const until = Date.now() + waitMs;
    while (Date.now() < until) {
      await sleep(100);
      const hit = frames.filter(f => f.seq > c && f.id === 0x2A1 && want(f.bytes));
      if (hit.length) return hit[0];
    }
    if (t < tries) say('    (' + label + ': no answer, retry ' + (t + 1) + '/' + tries + ')');
  }
  return null;
}

async function openSession() {
  const ident = await ask([0x01, 0, 0, 0, 0, 0, 0, 0], b => b[0] === 2, 3, 900, 'PING');
  if (!ident) {
    say('  PING: no IDENT in 3 tries - the node did not answer at ' + opt.kbps + ' kbit/s' +
        (bel ? ' (dongle BEL x' + bel + ')' : ''));
    return false;
  }
  say('  IDENT: model ' + ident.bytes[2] + ', version byte 0x' +
      ident.bytes[3].toString(16).toUpperCase().padStart(2, '0') +
      (ident.bytes[3] < 16 ? '  (V3 line)' : '  (V2 line - this tool needs V3 firmware)'));

  let tgt = U.buildTarget(UID, opt.sid, GEN, 0);
  let a = await ask(tgt, b => b[0] === 0x8B || b[0] === 1, 4, 900, 'TARGET');
  /* STALE = "THE STORED GENERATION IS AHEAD OF OURS". "Newer" means ((n - stored) & 0xFFFF) is in 1..32767,
     i.e. n is accepted when stored lies anywhere in the 32767 values below it. An exponential search
     (n = GEN+1, +2, +4, ... +16384) covers that whole window in at most 16 probes and finds the first
     acceptable value; the common case - the node stored exactly what we sent last time - is hit on probe 1.
     n is kept in 1..65535, where 65535 wraps to 1 with delta 2 (still newer) and 0 is never used. */
  let step = 1;
  for (let bump = 0; bump < 18 && a && a.bytes[0] === 0x8B && a.bytes[1] === 3; bump++) {
    let n = GEN + step;
    while (n > 65535) n -= 65535;                    // 1..65535, never 0
    if (n === GEN) break;
    GEN = n;
    saveGen(GEN);
    say('  TARGET: 8B 03 SES_STALE_GEN - the node is ahead of our counter, retrying with gen ' + GEN);
    tgt = U.buildTarget(UID, opt.sid, GEN, 0);
    a = await ask(tgt, b => b[0] === 0x8B || b[0] === 1, 4, 900, 'TARGET');
    step *= 2;
  }
  if (!a) {
    say('  TARGET: no answer in 4 tries - the tag never hit (check the UID), or the node is not V3');
    return false;
  }
  if (a.bytes[0] === 1) { say('  TARGET: NAK ' + a.bytes[1] + ' - ' + U.classifyAnswer(a.bytes).text); return false; }
  if (a.bytes[1] === 0) { say('  TARGET: 8B 00 - the session was already open'); return true; }
  if (a.bytes[1] !== 1) { say('  TARGET: ' + U.classifyAnswer(a.bytes).text); return false; }
  say('  TARGET: 8B 01 SES_UID - the tag hit, the node wants its 96 bits');

  /* LET A LATE DUPLICATE TARGET DRAIN FIRST.
     The answer to TARGET #1 is frequently lost, so ask() sends TARGET #2 - which the node also answers. If the
     dongle holds TARGET #1 for a moment (its own TX mailbox), it lands on the bus AFTER the UID halves, and a
     TARGET handler resets uidHave to 0 and aborts the pending session (proto.c:965-979) and answers 8B 01
     again. Observed exactly that with --raw: a stray 8B 01 both before the halves and after them.
     One second of silence costs nothing and lets every duplicate land before the pair goes out. */
  await sleep(1200);

  for (let round = 1; round <= 3; round++) {
    if (round > 1) say('  UID confirm: the halves did not land - resending (round ' + round + '/3)');
    const c2 = cursor();
    /* EVERY FRAME TWICE, BECAUSE THE BRIDGE EATS THE FIRST ONE.
       Measured with the node's own DIAG console: of each pair, only the second frame reaches the bus - the
       first frame after a quiet gap is dropped by the dongle. That is also why PING and TARGET always needed
       "retry 2" (ask() retries on silence, so it hid the problem). With the halves, losing the first of each
       pair meant uidHave never reached 3: the console showed "have=1" or "have=2" for ever, never 3.
       So each half goes out twice; one of the two always lands, and a duplicate half is harmless (the bitmask
       ORs, UID_Matches compares all twelve bytes). A TARGET must not be repeated inside this loop: it resets
       uidHave to 0 (proto.c:979). */
    for (let rep = 0; rep < 2; rep++) {
      send(0x2A0, U.buildUidLo(UID, opt.sid));
      await sleep(45);
      send(0x2A0, U.buildUidLo(UID, opt.sid));
      await sleep(45);
      send(0x2A0, U.buildUidHi(UID, opt.sid));
      await sleep(45);
      send(0x2A0, U.buildUidHi(UID, opt.sid));
      await sleep(45);
    }
    let acc = null, refusal = null, lateUid = 0, seen = new Set();
    let mark = c2;
    for (let t = 0; t < 15 && !acc; t++) {                       // the ACCEPT follows the flash write
      await sleep(200);
      const ans = frames.filter(f => f.seq > mark && f.id === 0x2A1 && f.bytes[0] === 0x8B);
      mark = cursor();                                           // count each frame ONCE
      for (const f of ans) {
        if (seen.has(f.seq)) continue;
        seen.add(f.seq);
        if (f.bytes[1] === 0) acc = f;
        else if (f.bytes[1] === 1) lateUid++;                    // a late TARGET answer, NOT a verdict:
                                                                 // 8B 01 only ever comes from the TARGET
                                                                 // handler (proto.c:983), and the lead delays
                                                                 // answers by hundreds of ms
        else if (f.bytes[1] !== 3) refusal = f;                  // 3 = stale generation: see below
      }
    }
    if (acc) { say('  UID confirm: 8B 00 SES_ACCEPT - session open'); return true; }
    if (lateUid) say('  UID confirm: (' + lateUid + ' late 8B 01 answer(s) to the TARGET - ignored)');
    if (refusal) { say('  UID confirm: ' + U.classifyAnswer(refusal.bytes).text); return false; }

    /* No ACCEPT. Either the halves were lost, or they landed and the node is now silent because its state
       is no longer SES_NONE. Ask instead of guessing: the same generation answers 8B 03 once persisted. */
    const probe = await ask(tgt, b => b[0] === 0x8B && (b[1] === 3 || b[1] === 1 || b[1] === 0), 3, 900, 'verify');
    if (probe && probe.bytes[1] === 3) {
      say('  UID confirm: activated - a second TARGET reports 8B 03, so the generation was persisted');
      say('  UID confirm: session open (ACCEPT was lost on the lead, not withheld)');
      return true;
    }
    if (probe && probe.bytes[1] === 0) { say('  UID confirm: 8B 00 - session open'); return true; }
    if (probe && probe.bytes[1] === 1) say('  UID confirm: TARGET still answers 8B 01 - the halves did not land');
    if (!probe) say('  UID confirm: verify TARGET silent too (round ' + round + '/3)');
  }
  say('  UID confirm: no ACCEPT and no proof of activation - refused silently (check the node console)');
  return false;
}

// ------------------------------------------------------------------ one object ---------------------
async function putObject(o) {
  const data = o.data, len = data.length, crc = crc32(data), big = len > 0xFFFF;
  const beg = big ? [0x08, o.id, len & 255, (len >>> 8) & 255, (len >>> 16) & 255, (len >>> 24) & 255, 0, 0]
                  : [0x02, o.id, len & 255, (len >> 8) & 255, crc & 255, (crc >>> 8) & 255,
                     (crc >>> 16) & 255, (crc >>> 24) & 255];
  for (let attempt = 1; attempt <= opt.tries; attempt++) {
    let begun = false, c = cursor();
    let noSession = false;
    for (let t = 0; t < 8 && !begun; t++) {                    // 1+2+...+8 s = up to ~36 s for one BEGIN
      c = cursor();
      const tTry = Date.now();
      const bel0 = bel, err0 = errLines;
      await prime();                                          // first-frame loss: land it on a PING
      send(0x2A0, beg);
      await sleep(1000 * (t + 1));
      const a = frames.filter(f => f.seq > c && f.id === 0x2A1);
      if (a.some(f => f.bytes[0] === 0)) {
        /* WHICH frame satisfied BEGIN? ack(0,0) is the node's BEGIN answer; ack(0,want) (status 0, detail != 0)
           is the 16-frame DATA progress ack of the PREVIOUS object and proves this BEGIN was never answered. */
        const hit = a.find(f => f.bytes[0] === 0);
        say('    BEGIN answered by 0x2A1 ' + p_hex(hit.bytes) + '  (+' + (hit.at - tTry) + ' ms)' +
            (hit.bytes[1] === 0 ? '  ack(0,0)' : '  WARNING: detail ' + hit.bytes[1] +
             ' - a DATA progress ack, not a BEGIN ack(0,0)'));
        begun = true; break;
      }
      const nak = a.find(f => f.bytes[0] === 1);
      if (nak) {
        say('    BEGIN refused: ' + U.classifyAnswer(nak.bytes).text + '  0x2A1 ' + p_hex(nak.bytes) +
            '  (+' + (nak.at - tTry) + ' ms)');
        if (nak.bytes[1] === 10 || nak.bytes[1] === 11) noSession = true;   // NAK_NO_SESSION / BAD_SESSION
        break;
      }
      /* No verdict in the window: say what came back, so "nothing" can be told from "only the priming PING". */
      say('    try ' + (t + 1) + '/8  BEGIN unanswered (' + (1000 * (t + 1)) + ' ms) - 0x2A1 in window: ' +
          (a.length ? a.map(f => p_hex(f.bytes) + '@+' + (f.at - tTry) + 'ms').join(' ') : 'none') +
          (bel !== bel0 ? '   dongle BEL +' + (bel - bel0) : '') +
          (errLines !== err0 ? '   SLCAN error lines +' + (errLines - err0) : ''));
    }
    if (!begun) {
      if (!noSession) {
        /* SILENCE IS NOT A DEAD SESSION. After committing a font the node reads it back out of NAND and does
           not drain the bus for a while, so BEGIN goes unanswered while the session is perfectly alive.
           Reopening on silence sends a TARGET - and a TARGET aborts whatever transfer is open (proto.c:965-974)
           and its delayed duplicate lands inside the NEXT object's DATA stream, so that object then ends with
           "END: NAK 7". That is exactly the pattern in the 14/22 run: every failure followed a reopen.
           So: only reopen on an explicit NAK_NO_SESSION/NAK_BAD_SESSION; on silence just wait and ask again. */
        say('    BEGIN unanswered (attempt ' + attempt + '/' + opt.tries + ') - the node is busy, retrying');
        await sleep(2500);
        continue;
      }
      say('    BEGIN refused for lack of a session - reopening it');
      if (!(await openSession())) {
        say('    cannot reopen the session - stopping');
        return false;
      }
      continue;
    }

    let s = 0, sent = 0, nak = null, mark = cursor();
    for (let off = 0; off < len && !nak; off += 6) {
      if (sent % opt.burst === 0) await prime();          // absorb the bridge's dropped first frame
      const fr = [0x03, s & 255, 0, 0, 0, 0, 0, 0];
      for (let k = 0; k < 6 && off + k < len; k++) fr[2 + k] = data[off + k];
      send(0x2A0, fr);
      s = (s + 1) & 255; sent++;
      if (sent % opt.burst === 0) {
        await sleep(opt.gap);
        const a = frames.filter(f => f.seq > mark && f.id === 0x2A1 && f.bytes[0] === 1);
        mark = cursor();
        if (a.length) nak = U.classifyAnswer(a[0].bytes).text;
      }
    }
    if (nak) { say('    DATA: ' + nak + ' - retrying the object'); await sleep(300); continue; }

    await sleep(opt.gap);
    c = cursor();
    const tEnd = Date.now();
    await prime();                                        // same reason: END must not be the dropped frame
    send(0x2A0, big ? [0x04, crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255,
                       1, opt.sid, 0]
                    : [0x04, 0, 0, 0, 0, 0, opt.sid, 0]);
    let end = null;
    for (let t = 0; t < 16 && end === null; t++) {
      await sleep(500);
      // status 2 is IDENT (the answer to a priming PING) - it must never be read as this object's END ack
      const a = frames.filter(f => f.seq > c && f.id === 0x2A1 && (f.bytes[0] === 0 || f.bytes[0] === 1));
      if (a.length) end = a[a.length - 1];
    }
    if (end) {
      /* PROVENANCE of the END verdict: a real END answer is ack(0,0) (or a NAK with the store's rc). A status-0
         frame whose detail is not 0 is the 16-frame DATA progress ack, which can only reach this window late. */
      const cands = frames.filter(f => f.seq > c && f.id === 0x2A1 && (f.bytes[0] === 0 || f.bytes[0] === 1));
      say('    END answer 0x2A1 ' + p_hex(end.bytes) + '  status-0/1 frames in window: ' +
          cands.map(f => p_hex(f.bytes) + '@+' + (f.at - tEnd) + 'ms').join(' ') +
          (end.bytes[0] === 0 && end.bytes[1] !== 0 ? '   WARNING: detail ' + end.bytes[1] +
           ' - a DATA progress ack, NOT an END ack(0,0)' : ''));
    }
    if (end && end.bytes[0] === 0) {
      say('    ' + len + ' B committed (END ACK)');
      /* settle: let the node leave its 3 s post-commit window and finish the NAND reload/repaint before the
         next object's BEGIN is sent (otherwise it lands in the busy window and goes unanswered). A PING
         every second keeps the session alive meanwhile - it dies after 5 s without an in-session frame. */
      if (opt.settle) {
        say('    settle ' + opt.settle + ' ms …');
        let until = Date.now() + opt.settle;
        while (Date.now() < until) {
          await sleep(Math.min(1000, until - Date.now()));
          try { await prime(); } catch (e) { }
        }
      }
      return true;
    }
    say('    END: ' + (end ? U.classifyAnswer(end.bytes).text : 'no reply') + ' - retrying the object');
    await sleep(300);
  }
  return false;
}

/* Retries are per FRAME, on the SAME socket (ask()). This wrapper no longer reconnects: it used to reopen on
   silence, and a probe run left the dongle answering "connect ETIMEDOUT" for minutes - the dongle serves one
   client and wedges when a run closes a socket it is still holding. */
async function openSessionRetry() {
  return await openSession();
}

// ------------------------------------------------------------------ main ---------------------------
async function main() {
  const sc0 = await openLink();
  say('bus ' + sc0 + ' (' + opt.kbps + ' kbit/s) on ' + opt.host + ':' + opt.port);

  // --identify: the identity request (0x7E0 'I') and its two answer halves. READ-ONLY: no session, no object,
  // nothing written. The wire carries TEN of the twelve UID bytes (proto.h:65 - part 1 is "uid[6..9], floor,
  // flags"), which is why the window can fill 10 bytes by itself and needs the last two once.
  if (opt.identify) {
    for (let attempt = 1; attempt <= 3; attempt++) {
      if (attempt > 1) say('  attempt ' + (attempt - 1) + ': silence - resending on the SAME socket (reconnecting wedges the dongle)');
      bel = 0;                                                   // BEL from THIS attempt only
      const seed = (Date.now() & 0xFFFF);
      const c0 = cursor();
      // d0 'I', d1 0 = DISC_REQ, d2..d3 seed (a new one each run), d4 round, d5/d7 mask 0 = every slot,
      // d6 bit0 = DISC_FRESH. proto.h:54.
      send(0x7E0, [0x49, 0x00, seed & 0xFF, (seed >>> 8) & 0xFF, 0x00, 0x00, 0x01, 0x00]);
      await sleep(1400);
      const ans = frames.filter(f => f.seq > c0 && f.id === 0x7E0 && f.bytes[0] === 0x49);
      const p0 = ans.find(f => f.bytes[1] === 0x81);
      const p1 = ans.find(f => f.bytes[1] === 0x82);
      if (!p0 || !p1) continue;
      const ten = p0.bytes.slice(2, 8).concat(p1.bytes.slice(2, 6));
      say('IDENT10 ' + p_hex(ten));
      say('TAG     0x' + U.tagOf(ten).toString(16).toUpperCase().padStart(8, '0'));
      say('FLOOR   ' + p1.bytes[6]);
      say('FLAGS   0x' + p1.bytes[7].toString(16).padStart(2, '0').toUpperCase());
      // proto.c:1939  flags = bit0 ready | bit1 pictures. The bus RATE lives in the FIND answer (d0='N'), not here.
      say('READY   ' + ((p1.bytes[7] & 1) ? 'yes' : 'no') + '   PACK    ' + ((p1.bytes[7] & 2) ? 'stored' : 'none'));
      say('RESULT: node identified at ' + opt.kbps + ' kbit/s');
      await closeLink();
      return 0;
    }
    say('IDENT10 -');
    say('RESULT: no identity answer after 3 attempts at ' + opt.kbps + ' kbit/s' +
        (bel ? ' (dongle BEL x' + bel + ')' : ' (the dongle never answered: is it power-cycled?)'));
    await closeLink();
    return 3;
  }

  if (!(await openSessionRetry())) {
    say('RESULT: no session - nothing was written');
    await closeLink();
    return 3;
  }

  let committed = 0, failed = 0;
  /* WHICH OBJECTS. --only <kind> selects a kind (all ARR1, all BGD1 ...); --only-index N selects exactly one
     object by its position in the pack; --only-list 1,3,5 selects a subset (the GUI's checkboxes).
     The plan is built first so the progress bar's total is the truth (1 object, not 18). */
  const pickSet = (opt.onlyList && opt.onlyList.length) ? new Set(opt.onlyList) : null;
  const plan = [];
  objs.forEach((o, k) => {
    if (opt.only && o.id !== opt.only) return;
    if (opt.onlyIndex && (k + 1) !== opt.onlyIndex) return;
    if (pickSet && !pickSet.has(k + 1)) return;
    plan.push({ o: o, n: k + 1 });
  });
  if (opt.onlyIndex && !plan.length) {
    say('RESULT: object #' + opt.onlyIndex + ' does not exist in this pack (' + objs.length + ' object(s))');
    await closeLink();
    return 4;
  }
  if (pickSet && !plan.length) {
    say('RESULT: none of the chosen objects exist in this pack (' + objs.length + ' object(s))');
    await closeLink();
    return 4;
  }
  if (pickSet) say('  chosen objects: ' + plan.map(p => '#' + p.n).join(' '));
  const totalBytes = plan.reduce((a, p) => a + p.o.data.length, 0);
  let doneBytes = 0, idx = 0;
  for (const p of plan) {
    const o = p.o;
    idx++;
    const kind = o.data.slice(0, 4).toString('latin1');
    /* MACHINE-READABLE PROGRESS. The window parses exactly this line to drive a bar: which object of how many,
       how many bytes are committed of the pack total, and the percentage. One before the object, one after, so
       the bar moves even while an object is being retried. */
    const pct = totalBytes ? Math.round(doneBytes * 100 / totalBytes) : 0;
    say('PROGRESS ' + idx + '/' + plan.length + ' ' + doneBytes + '/' + totalBytes + ' ' + pct + ' ' + kind + ' ' + o.data.length);
    say('  obj #' + p.n + '  id ' + o.id + '  ' + o.data.length + ' B  ' + kind);
    if (await putObject(o)) { committed++; doneBytes += o.data.length; } else failed++;
    const pct2 = totalBytes ? Math.round(doneBytes * 100 / totalBytes) : 0;
    say('PROGRESS ' + idx + '/' + plan.length + ' ' + doneBytes + '/' + totalBytes + ' ' + pct2 + ' ' + kind + ' 0');
  }

  if (!objs.length) {
    // probe: the session is the whole result. APPLY with no object is meaningless and its silence would
    // otherwise be reported as a failure ("APPLY: no reply", exit 1) on a perfectly good session.
    say('RESULT: session open, nothing to send (probe) - press "2" to upload the designer pack');
    await closeLink();
    return 0;
  }

  const c = cursor();
  send(0x2A0, [0x05, 1, 0, 0, 0, 0, 0, opt.sid]);              // APPLY layout 1, carrying the sid
  await sleep(900);
  // status 2 is IDENT from a priming PING; only 0 (ACK) or 1 (NAK) answer APPLY
  const ap = frames.filter(f => f.seq > c && f.id === 0x2A1 && (f.bytes[0] === 0 || f.bytes[0] === 1));
  const apOk = !!(ap.length && ap[ap.length - 1].bytes[0] === 0);
  say('APPLY: ' + (apOk ? 'ACK (layout 1 active)'
                        : (ap.length ? U.classifyAnswer(ap[ap.length - 1].bytes).text : 'no reply')));

  say('RESULT: ' + committed + ' committed, ' + failed + ' failed, ' + objs.length + ' in the pack' +
      '   tx lines ' + txLines + '   rx frames ' + seq +
      (bel ? '   dongle BEL x' + bel : '') + (errLines ? '   SLCAN error lines ' + errLines : ''));
  if (opt.raw && sock) await dongleReport('dongle at close');
  await closeLink();
  return (failed || !apOk) ? 1 : 0;
}

main().then(code => process.exit(code))
      .catch(e => { console.error('link: ' + e.message); try { if (sock) sock.end(); } catch (x) { } process.exit(2); });
