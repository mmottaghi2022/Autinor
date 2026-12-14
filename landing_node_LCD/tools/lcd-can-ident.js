/*
 *  lcd-can-ident.js -- V3.1 test tool: seeded discovery rounds, 96-bit confirmation, temporary sessions,
 *  and the two replay tests the Stage-2/3 review asked for.
 *
 *      node tools/lcd-can-ident.js                              discover (seeded rounds, 40 ms slots)
 *      node tools/lcd-can-ident.js --mask                       ...with the host masking what it found
 *      node tools/lcd-can-ident.js --deselect                   prove a broadcast BEGIN is refused
 *      node tools/lcd-can-ident.js --session --uid <24 hex>     target one board (uid -> tag -> confirm)
 *      node tools/lcd-can-ident.js --session --uid <24 hex> --replay      ...then prove a replayed TARGET is refused
 *      node tools/lcd-can-ident.js --session --uid <24 hex> --stale-end   ...then prove a stale END is refused
 *      node tools/lcd-can-ident.js --session --uid <24 hex> --no-wait     ...and prove a session is NOT usable before
 *                                                              its generation has been persisted
 *      node tools/lcd-can-ident.js --session --expire           ...then prove the 5 s timeout
 *
 *  NOTHING HERE UPLOADS GRAPHICS. This is the addressing and replay test; it must pass before a transfer
 *  runs. Every check below is HARDWARE-PENDING until it has been run against a board carrying V3.1: the
 *  numbers printed are the evidence, and the doc (firmware_2/docs/stage3-discovery-and-generation.md)
 *  labels them that way until a run exists.
 *
 *  Two things it verifies that are easy to get wrong:
 *   - the SLOT MODEL. The host predicts which slot a board will answer in (tools/lcd-disc-hash.js mirrors
 *     proto.c's disc_slot). Each answer's ARRIVAL TIME is checked against that prediction: if they ever
 *     disagree the model is wrong and every masked round after it would silence the wrong board. The tool
 *     says so instead of reporting a board as missing.
 *   - the ANSWER/REQUEST distinction. Answers carry d1 = 0x81/0x82; a request carries d1 = 0x00. V3.0 could
 *     not tell them apart, so boards re-armed each other for ever.
 */
'use strict';

const net = require('net');
const fs = require('fs');
const path = require('path');
const H = require('./lcd-disc-hash.js');
// V3.6 (A1): the tested UID/session primitives. Pure functions - no socket, no timers - so the frames this
// tool builds are the frames the offline suite exercises (work/v36/host/uid-core.test.js, 54 assertions).
const U = require('./uid-core.js');

/* Argument parsing is a pure function so it can be tested without a dongle (work/v36/host/ident.test.js). */
const DEFAULTS = {
  host: '', port: 8090, kbps: 500, tag: null, gen: null, sid: null, op: 1,
  session: false, deselect: false, expire: false, replay: false, staleEnd: false, noWait: false,
  rounds: 12, mask: false, quiet: false, uid: null, uidBytes: null, help: false,
};
function parseArgs(argv) {
  const o = Object.assign({}, DEFAULTS);
  const errors = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => (i + 1 < argv.length ? argv[++i] : undefined);
    if (a === '--host') o.host = next();
    else if (a === '--port') o.port = parseInt(next(), 10);
    else if (a === '--kbps') o.kbps = parseInt(next(), 10);
    else if (a === '--tag') o.tag = parseInt(next(), 16) >>> 0;
    else if (a === '--gen') o.gen = parseInt(next(), 10) & 0xFFFF;
    else if (a === '--sid') o.sid = parseInt(next(), 10) & 0x7F;
    else if (a === '--op') o.op = parseInt(next(), 1) & 1;
    else if (a === '--rounds') o.rounds = parseInt(next(), 10);
    else if (a === '--session') o.session = true;
    else if (a === '--deselect') o.deselect = true;
    else if (a === '--expire') o.expire = true;
    else if (a === '--replay') o.replay = true;
    else if (a === '--stale-end') o.staleEnd = true;
    else if (a === '--no-wait') o.noWait = true;
    else if (a === '--mask') o.mask = true;
    else if (a === '--quiet') o.quiet = true;
    else if (a === '--uid') o.uid = next();
    else if (a === '--help' || a === '-h') o.help = true;
    else errors.push('unknown option: ' + a);
  }
  // --uid is validated HERE, before a socket exists, so a typo can never reach the bus.
  if (o.uid !== null && o.uid !== undefined) {
    const p = U.parseUid24(o.uid);
    if (!p.ok) { errors.push('--uid: ' + p.error); o.uid = null; }
    else { o.uid = p.hex; o.uidBytes = p.bytes; }
  }
  return { opt: o, errors };
}
function usage() {
  console.error('usage: lcd-can-ident.js --session --uid <24 hex> [--tag <hex>] [--sid n] [--gen n] [--op 0|1]');
  console.error('                        [--host ip] [--port n] [--kbps n] [--rounds n] [--mask] [--quiet]');
  console.error('                        [--deselect] [--replay] [--stale-end] [--expire] [--no-wait]');
  console.error('  --uid is REQUIRED for a session: the wire carries only 10 of the 12 UID bytes.');
  console.error('  Take it from the node console boot line:  id: uid=<24 hex>');
}
const parsed = parseArgs(process.argv.slice(2));
const opt = parsed.opt;
if (opt.help) { usage(); process.exit(0); }        // exits BEFORE the socket exists
if (parsed.errors.length) {
  for (const e of parsed.errors) console.error(e);
  usage();
  process.exit(2);
}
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

// ---- the link ------------------------------------------------------------------------------------------
const sock = new net.Socket();
sock.setNoDelay(true);
let rx = '';
const frames = [];        // every 0x7E0 answer and every 0x2A1 answer, timestamped
let busErrors = 0;        // SLCAN error frames: a collision is what makes them appear
let frameSeq = 0;         // MONOTONIC: the value a watermark compares against (V3.6)
let belCount = 0;         // the dongle refused to transmit (V3.6: used to be discarded silently)
let malformed = 0;        // a frame whose DLC and payload length disagree
const bels = [];          // {at, line} for the BELs, so a report can say WHEN it happened
sock.on('data', d => {
  rx += d.toString('latin1');
  let i;
  while ((i = rx.indexOf('\r')) >= 0) {
    const ln = rx.slice(0, i).trim();
    rx = rx.slice(i + 1);
    const p = U.parseSlcan(ln);
    if (!p) continue;                                     // banner, prompt, empty line: nothing to do
    if (p.type === 'bel') { belCount++; bels.push({ at: Date.now(), line: ln }); continue; }
    if (p.type === 'error') { busErrors++; continue; }    // SLCAN F-line: a bus error / lost arbitration
    if (p.type === 'malformed') { malformed++; continue; }
    if (p.id !== 0x7E0 && p.id !== 0x2A1) continue;       // only the doctor and upload ids are interpreted
    frames.push({ seq: ++frameSeq, id: p.id, bytes: p.bytes, at: Date.now() });
  }
});

const sleep = ms => new Promise(r => setTimeout(r, ms));
const hex = a => a.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join('');
const since = t => frames.filter(f => f.at >= t);
const say = s => { if (!opt.quiet) console.log(s); };

function send(id, bytes) {
  // SLCAN line: t<id3><dlc1><data 2*dlc>. Built and length-checked, never typed by hand - a literal one
  // hex digit short produced six BELs and hours of confusion on this project.
  const h = hex(bytes);
  const line = 't' + id.toString(16).toUpperCase().padStart(3, '0') + bytes.length.toString(16).toUpperCase() + h;
  if (line.length !== 4 + 1 + bytes.length * 2) throw new Error('bad SLCAN line: ' + line);
  sock.write(line + '\r');
}

// ---- discovery: seeded rounds ---------------------------------------------------------------------------
/* One round = one request + DISC_SLOTS*40 ms of listening. Answers are paired from their two halves; a
   part 1 without its part 0 is dropped (that is a lost frame, not a board). */
function parseAnswers(list) {
  const out = [];
  let pending = null;
  for (const f of list) {
    if (f.id !== 0x7E0 || f.bytes.length !== 8 || f.bytes[0] !== 0x49) continue;
    if (f.bytes[1] === 0x81) {
      pending = { uid6: f.bytes.slice(2, 8), at: f.at };
    } else if (f.bytes[1] === 0x82 && pending) {
      // V3.6 (A1): the wire carries TEN of the twelve UID bytes (proto.h:65 - part 1 is
      // "uid[6..9], floor, flags"). The old code concatenated them into a variable called uid12 and then
      // indexed [10] and [11]; those were undefined, hex() threw, and UID_HI never went out. Now the
      // incomplete value is named for what it is, and completing it is an explicit act (--uid).
      const uid10 = pending.uid6.concat(f.bytes.slice(2, 6));   // uid[0..9] - 10 bytes, proven by the wire
      out.push({ uid10, uidHex: hex(uid10), tag: U.tagOf(uid10),
                 floor: f.bytes[6], flags: f.bytes[7], at: pending.at,
                 uid12: null });                              // filled only when --uid proves the rest
      pending = null;
    }
  }
  return out;
}

async function discover() {
  const known = new Map();        // uidHex -> record
  const model = { ok: 0, bad: 0, detail: [] };
  let barren = 0;

  say('');
  say(`--- 1. discovery: host-seeded rounds, ${H.SLOTS} slots x ${H.SLOT_MS} ms = ${H.SLOTS * H.SLOT_MS} ms per round ---`);
  say(`    mask: ${opt.mask ? 'on (slots of UIDs already found are masked)' : 'off (seed + round only - measured faster)'}`);

  for (let round = 0; round < opt.rounds && barren < 3; round++) {
    const seed = Math.floor(Math.random() * 65536) & 0xFFFF;
    const mask = opt.mask ? H.maskFor([...known.keys()], seed, round) : H.MASK_ALL;
    const t0 = Date.now();
    frames.length = 0;
    // d0 'I', d1 0x00 request, d2..d3 seed, d4 round, d5+d7 mask, d6 flags (bit0 = fresh sweep)
    send(0x7E0, [0x49, 0x00, seed & 0xFF, (seed >> 8) & 0xFF, round,
                 mask & 0xFF, round === 0 ? 0x01 : 0x00, (mask >> 8) & 0xFF]);
    await sleep(H.SLOTS * H.SLOT_MS + 120);

    const got = parseAnswers(since(t0));
    let fresh = 0;
    for (const n of got) {
      // V3.6 (A1): complete this answer's UID if --uid proves the remaining two bytes.
      if (opt.uidBytes && U.tagOf(opt.uidBytes) === n.tag) {
        const rec = U.reconcileDiscovery(n.uid10.slice(0, 6), n.uid10.slice(6, 10).concat([n.floor, n.flags]), opt.uid);
        if (rec.ok) n.uid12 = rec.uid;
      }
      // THE MODEL CHECK: the answer must arrive in the slot this host predicted for that UID.
      // It needs all TWELVE UID bytes (wordsOf builds three words). With ten bytes the third word would
      // silently read two zero bytes and the prediction would be wrong - so it is skipped, not faked.
      if (n.uid12) {
        const pred = H.discSlot(H.wordsOf(n.uid12), seed, round);
        const observed = Math.round((n.at - t0) / H.SLOT_MS);
        if (Math.abs(observed - pred) <= 1) {
          model.ok++;
        } else {
          model.bad++;
          if (model.detail.length < 4) model.detail.push(`${n.uidHex} predicted slot ${pred}, answered at slot ${observed}`);
        }
      } else {
        model.unverifiable = (model.unverifiable || 0) + 1;
      }
      if (!known.has(n.uidHex)) { known.set(n.uidHex, n); fresh++; }
    }
    barren = fresh ? 0 : barren + 1;
    say(`    round ${String(round).padStart(2)} seed ${String(seed).padStart(5)} mask 0x${mask.toString(16).toUpperCase().padStart(4, '0')}` +
        `  heard ${got.length}  new ${fresh}  total ${known.size}` +
        (fresh ? '' : '   (nothing new - counting towards 3 barren rounds)'));
  }

  say('');
  if (!known.size) {
    say('    NO ANSWER AT ALL. Is the board running V3.1, powered, and on this rate?');
  }
  [...known.values()].sort((a, b) => a.uidHex.localeCompare(b.uidHex)).forEach((n, i) => {
    const u = n.uidHex;                       // 20 hex characters = the ten bytes the wire carries
    const full = n.uid12 ? hex(n.uid12) : null;
    say(`    node ${i + 1}: uid=${u.slice(0, 8)} ${u.slice(8, 16)} ${u.slice(16, 20)}` +
        (full ? ' ' + full.slice(20, 24) : ' ??') +
        `  tag=0x${n.tag.toString(16).toUpperCase().padStart(8, '0')}` +
        `  floor=${n.floor}  flags=0x${n.flags.toString(16).padStart(2, '0')}` +
        (full ? '' : '   (last 2 UID bytes not on the bus - pass --uid)'));
  });

  say('');
  if (model.bad === 0 && model.ok > 0) {
    say(`    slot model OK: ${model.ok} answer(s) arrived in the slot this host predicted.`);
  } else if (model.bad > 0) {
    say(`    SLOT MODEL MISMATCH: ${model.bad} of ${model.ok + model.bad} answers came back in another slot`);
    model.detail.forEach(d => say('      ' + d));
    say('    tools/lcd-disc-hash.js and proto.c disc_slot() disagree, or the link adds a variable delay.');
    say('    Do not use --mask until this is understood: a masked round would silence the wrong board.');
  } else if (model.unverifiable) {
    say(`    slot model: NOT CHECKABLE - ${model.unverifiable} answer(s), none with a complete 12-byte UID.`);
    say('    The prediction needs all three UID words; the wire carries two bytes fewer.');
    say('    Pass --uid <24 hex> (console "id: uid=") and it is verified properly.');
  } else {
    say('    slot model: not checked (no answers).');
  }
  if (busErrors) say(`    SLCAN error frames seen: ${busErrors} (two boards in one slot look like this)`);
  if (belCount)  say(`    dongle BEL (refused transmit) seen ${belCount} time(s) - a frame never left the host`);
  return known;
}


// ---- session helpers ------------------------------------------------------------------------------------
/* V3.6 (A1): tag, UID and frame construction live in tools/uid-core.js, so the frames this tool puts on the
   bus are the frames the offline suite asserts. tagOf() stays as a thin alias because the discovered record
   carries only ten bytes - its low four bytes are the tag the firmware compares. */
const tagOf = u => U.tagOf(u);

/* The three session frames, built in one place: used by the runtime AND by the integration test. */
function buildSessionFrames(uid, sid, gen, op) {
  return { target: U.buildTarget(uid, sid, gen, op), lo: U.buildUidLo(uid, sid), hi: U.buildUidHi(uid, sid) };
}

/* Report what the watermark threw away and what the dongle refused, instead of hiding it. */
function noteCorrelation(m) {
  if (!m) return;
  if (m.stale.length) say(`    (${m.stale.length} answer(s) before this request ignored by watermark)`);
  if (m.seen.length > 1) say('    answers seen after the request: ' + m.seen.map(s => s.detail).join(', '));
  if (belCount) say(`    (dongle BEL x${belCount}: a frame was REFUSED and never left the host)`);
}

/* TARGET: d1..d4 tag, d5 = session id 1..127 | op<<7, d6..d7 = 16-bit generation (little endian).
   Returns the SES detail (1 = uid halves wanted, 3 = stale gen, 4 = wrong network, ...) or null. */
async function targetSent(uid, sid, gen, op) {
  const from = frameSeq;                                   // watermark taken BEFORE the frame is written
  send(0x2A0, buildSessionFrames(uid, sid, gen, op).target);
  await sleep(400);
  const m = U.matchAnswer(frames, from, 'any-session');
  noteCorrelation(m);
  return m.found ? m.answer.detail : null;
}

/* Send the two UID halves. THE ACCEPT DOES NOT COME FROM THESE FRAMES: since V3.2 the node answers SES_ACCEPT
   only after it has written the generation to its settings page and read it back. So the answer is a little
   later than V3.1 made it look, and a quiet window is retried once instead of being called a failure.
   V3.6: the frames come from uid-core (12 bytes required - it throws rather than emitting undefined), and the
   returned value is the WATERMARK to listen from, not a timestamp. */
async function uidConfirmSend(uid, sid) {
  const from = frameSeq;
  const f = buildSessionFrames(uid, sid, 1, 0);            // gen/op are irrelevant for the two halves
  send(0x2A0, f.lo);
  await sleep(60);
  send(0x2A0, f.hi);
  return from;
}

/* Wait for the ACCEPT. V3.6: the detail must be EXACTLY 0. Taking "the last 0x8B in the window" made a
   delayed 8B 01 (the TARGET's own answer) look like a failed confirm even when the session opened. */
async function waitSessionAccept(cursor, ms) {
  await sleep(ms);
  const m = U.matchAnswer(frames, cursor, 'accept');
  if (m.found) return 0;
  noteCorrelation(m);
  return m.seen.length ? m.seen[m.seen.length - 1].detail : null;
}

const SES = { 0: 'accepted', 1: 'uid halves wanted', 2: 'uid mismatch', 3: 'stale generation',
              4: 'wrong network - 100k field bus', 5: 'bad session id',
              6: 'generation could NOT be persisted - session refused' };
const sesName = d => (d === null ? 'no answer' : `${d} (${SES[d] || '?'})`);

async function beginBroadcast() {
  const t0 = Date.now();
  frames.length = 0;
  send(0x2A0, [0x02, 1, 0x20, 0x00, 0x11, 0x22, 0x33, 0x44]);     // BEGIN kind 1, len 32
  await sleep(500);
  const a = since(t0).filter(f => f.id === 0x2A1);
  return a.length ? { status: a[a.length - 1].bytes[0], detail: a[a.length - 1].bytes[1] } : null;
}

async function endWithSid(sid) {
  const t0 = Date.now();
  frames.length = 0;
  // END: d1..d4 CRC (zeros = declared in BEGIN2 style), d5 = 1 "CRC present", d6 = session id
  send(0x2A0, [0x04, 0, 0, 0, 0, 0, sid, 0]);
  await sleep(500);
  const a = since(t0).filter(f => f.id === 0x2A1);
  return a.length ? { status: a[a.length - 1].bytes[0], detail: a[a.length - 1].bytes[1] } : null;
}


// ---- the run --------------------------------------------------------------------------------------------
/* V3.6 (A1): the runtime is wrapped so this module can be REQUIRED by the offline integration test
   (work/v36/host/ident.test.js) without opening a socket or contacting a dongle. Running
   `node lcd-can-ident.js ...` behaves exactly as it did before. */
function main() {
return (async () => {
  let pass = 0, check = 0;
  const verdict = (ok, yes, no) => { if (ok) { pass++; say('    PASS: ' + yes); } else { check++; say('    CHECK: ' + no); } };

  // V3.6 (A1 fix): 'open' is an fs-stream event; a net.Socket emits 'connect'. Waiting on 'open' never
  // returned, so this tool hung silently whenever it actually tried to connect (found while building the
  // V3.6 uploader - it is why the discovery run printed nothing).
  await new Promise((res, rej) => { sock.once('connect', res); sock.once('error', rej); sock.connect(opt.port, dongleHost()); });
  for (const c of ['C', SCMD, 'O']) { sock.write(c + '\r'); await sleep(200); }
  say(`bus ${SCMD} (${opt.kbps} kbit/s) - the dedicated PROGRAMMING network, not the 100 kbit/s field bus`);

  const known = await discover();
  const nodes = [...known.values()].sort((a, b) => a.uidHex.localeCompare(b.uidHex));

  if (opt.deselect) {
    say('');
    say('--- 2. broadcast BEGIN with no session (must be refused) ---');
    const r = await beginBroadcast();
    say(`    ${r ? `status ${r.status} detail ${r.detail}` : 'silent (nothing accepted - also correct)'}`);
    verdict(!!r && r.status === 1 && r.detail === 10, 'NAK 10, no session: a broadcast upload moves nothing',
            'expected status 1 detail 10');
  }

  if (opt.session) {
    // V3.6 (A1): a session needs all TWELVE UID bytes and the bus carries ten. The value comes from --uid
    // (validated in parseArgs, before any socket existed) and is verified byte-by-byte against what
    // discovery heard, so a wrong board fails here with a named byte instead of at the node as 8B 02.
    let pick = nodes[0] || null;
    if (opt.tag !== null) pick = nodes.find(n => n.tag === opt.tag) || null;

    let uid = null, uidWhy = '';
    if (!nodes.length) {
      uidWhy = 'no board answered discovery - there is nothing to target';
    } else if (!pick) {
      uidWhy = 'the --tag given does not match any board that answered discovery';
    } else if (!opt.uidBytes) {
      uidWhy = 'discovery supplies 10 of the 12 UID bytes; pass --uid <24 hex> from the console "id: uid=" line';
    } else {
      const rec = U.reconcileDiscovery(pick.uid10.slice(0, 6),
                                       pick.uid10.slice(6, 10).concat([pick.floor, pick.flags]), opt.uid);
      if (rec.ok) { uid = rec.uid; uidWhy = rec.proof; } else { uidWhy = rec.errors.join('; '); }
    }

    if (!uid) {
      say('');
      say('--- 3. session NOT ATTEMPTED: the 96-bit UID is not proven ---');
      say('    ' + uidWhy);
      if (nodes.length) {
        say('    boards heard:');
        nodes.forEach(n => say(`      tag=0x${n.tag.toString(16).toUpperCase().padStart(8, '0')}` +
                               `  uid(10 bytes)=${n.uidHex}  floor=${n.floor}`));
      }
      process.exitCode = 2;
    } else {
      // The generation stays inside 1..32767 so the modular window is unambiguous by construction.
      let gen = (opt.gen !== null) ? opt.gen : ((Date.now() % 32767) | 1);
      if (!gen) gen = 1;
      const sid = opt.sid || (1 + Math.floor(Math.random() * 126));

      say('');
      say(`--- 3. target uid=${hex(uid)} tag=0x${pick.tag.toString(16).toUpperCase().padStart(8, '0')}` +
          ` sid=${sid} gen=${gen} op=${opt.op} ---`);
      say(`    uid proof: ${uidWhy}`);
      const dTag = await targetSent(uid, sid, gen, opt.op);
      say(`    tag answer: ${sesName(dTag)}`);
      verdict(dTag === 1, 'the tag hit and the board asks for its 96-bit UID',
              dTag === 4 ? 'the board is on the 100 kbit/s field bus: sessions are refused there by design'
                         : 'expected 1 (uid halves wanted)');

      const cursor = await uidConfirmSend(uid, sid);
      let dUid = null;

      if (opt.noWait) {
        /* THE ORDERING PROBE. BEGIN is sent the instant the UID halves go out, i.e. before the node can have
           written anything. It must be refused with NAK 10, and the ACCEPT must arrive afterwards. Run this
           to see the promise "no session before persistence" hold on the wire rather than in a comment. */
        say('');
        say('--- 3b. ordering probe: BEGIN fired immediately after the UID halves ---');
        const tBegin = frameSeq;
        send(0x2A0, [0x02, 1, 0x20, 0x00, 0x11, 0x22, 0x33, 0x44]);
        await sleep(1000);
        const nakSeen = frames.filter(f => f.seq > tBegin && f.id === 0x2A1 && f.bytes[0] === 1);
        dUid = await waitSessionAccept(cursor, 1);
        say(`    BEGIN answer: ${nakSeen.length ? `status 1 detail ${nakSeen[0].bytes[1]}` : 'silent'}`);
        say(`    UID confirm answer: ${sesName(dUid)}`);
        verdict(nakSeen.some(f => f.bytes[1] === 10),
                'BEGIN refused with NAK 10 - the session did not exist before its generation was persisted',
                'expected NAK 10 here: a session that answers before the write is the defect this test looks for');
        verdict(dUid === 0, 'the session opened afterwards (ACCEPT came after the write)',
                'expected 0 (accepted) once the generation is on the settings page');
      } else {
        dUid = await waitSessionAccept(cursor, 900);
        if (dUid === null) dUid = await waitSessionAccept(cursor, 900);   /* one retry, see above */
        say(`    uid confirm: ${sesName(dUid)}`);
        verdict(dUid === 0, 'full 96-bit UID matched and the generation was persisted: session open',
                dUid === 6 ? 'the node could NOT persist the generation, so it refused the session (correct answer, ' +
                             'but the settings page needs looking at)'
                           : 'expected 0 (accepted) - if this is "no answer", the write may be slow or failing');
      }


      if (opt.replay) {
        say('');
        say('--- 4. replay: the same TARGET again, then an older generation, then a newer one ---');
        const same = await targetSent(uid, sid, gen, opt.op);
        say(`    same generation ${gen}: ${sesName(same)}`);
        verdict(same === 3, 'the same transaction cannot reopen a session', 'expected 3 (stale generation)');

        const older = (gen > 1) ? (gen - 1) : 0xFFFF;
        const dOld = await targetSent(uid, sid, older, opt.op);
        say(`    older generation ${older}: ${sesName(dOld)}`);
        verdict(dOld === 3, 'an older transaction is refused', 'expected 3 (stale generation)');

        const newer = (gen % 32767) + 1;
        const dNew = await targetSent(uid, sid, newer, opt.op);
        say(`    newer generation ${newer}: ${sesName(dNew)}`);
        verdict(dNew === 1, 'a newer transaction is accepted (the window moves forward)',
                'expected 1 (uid halves wanted)');
        gen = newer;
        say(`    NOTE: the generation is now ${newer}. It is written to the board's settings page, so it`);
        say('    survives a power cut - power-cycle the board and run --replay again: the same generation');
        say('    must STILL be refused with 3. That is the reboot test, and it needs a hand on the switch.');
      }

      if (opt.staleEnd) {
        say('');
        say('--- 5. an END frame that names another session (must be refused) ---');
        const wrong = (sid % 127) + 1;
        const r = await endWithSid(wrong);
        say(`    END with session id ${wrong} (open session is ${sid}): ` +
            (r ? `status ${r.status} detail ${r.detail}` : 'silent'));
        verdict(!!r && r.status === 1 && r.detail === 11,
                'NAK 11: a frame from another transaction cannot end this one',
                'expected status 1 detail 11 (a stale END must not commit anything)');
      }

      if (opt.expire) {
        say('');
        say('--- 6. wait 6.2 s, then BEGIN: the session must be gone ---');
        await sleep(6200);
        const r = await beginBroadcast();
        say(`    ${r ? `status ${r.status} detail ${r.detail}` : 'silent'}`);
        verdict(!!r && r.status === 1 && r.detail === 10, 'timed out: BEGIN refused with NAK 10',
                'expected status 1 detail 10');
      }
    }
  }

  say('');
  say(`${pass} check(s) passed, ${check} to look at.`);
  say('These are HARDWARE-PENDING until this run exists: the doc records them as unrun until then.');
  sock.write('C\r');
  await sleep(150);
  sock.end();
})().catch(e => {
  console.error('link: ' + e.message);
  try { sock.end(); } catch (x) { }
  process.exit(2);
});
}

if (require.main === module) main();

/* V3.6 (A1): the offline-testable surface. Everything here is pure - no socket is opened by requiring this. */
module.exports = { parseArgs, buildSessionFrames, DEFAULTS, SCMD, U, tagOf };

