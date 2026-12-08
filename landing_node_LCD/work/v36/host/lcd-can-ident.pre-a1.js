/*
 *  lcd-can-ident.js -- V3.1 test tool: seeded discovery rounds, 96-bit confirmation, temporary sessions,
 *  and the two replay tests the Stage-2/3 review asked for.
 *
 *      node tools/lcd-can-ident.js                              discover (seeded rounds, 40 ms slots)
 *      node tools/lcd-can-ident.js --mask                       ...with the host masking what it found
 *      node tools/lcd-can-ident.js --deselect                   prove a broadcast BEGIN is refused
 *      node tools/lcd-can-ident.js --session --tag 1A2B3C4D     target one board (tag -> uid -> confirm)
 *      node tools/lcd-can-ident.js --session --replay           ...then prove a replayed TARGET is refused
 *      node tools/lcd-can-ident.js --session --stale-end        ...then prove a stale END is refused
 *      node tools/lcd-can-ident.js --session --no-wait          ...and prove a session is NOT usable before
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

const args = process.argv.slice(2);
const opt = {
  host: '', port: 8090, kbps: 500, tag: null, gen: null, sid: null, op: 1,
  session: false, deselect: false, expire: false, replay: false, staleEnd: false, noWait: false,
  rounds: 12, mask: false, quiet: false,
};
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--host') opt.host = args[++i];
  else if (a === '--port') opt.port = parseInt(args[++i], 10);
  else if (a === '--kbps') opt.kbps = parseInt(args[++i], 10);
  else if (a === '--tag') opt.tag = parseInt(args[++i], 16) >>> 0;
  else if (a === '--gen') opt.gen = parseInt(args[++i], 10) & 0xFFFF;
  else if (a === '--sid') opt.sid = parseInt(args[++i], 10) & 0x7F;
  else if (a === '--op') opt.op = parseInt(args[++i], 1) & 1;
  else if (a === '--rounds') opt.rounds = parseInt(args[++i], 10);
  else if (a === '--session') opt.session = true;
  else if (a === '--deselect') opt.deselect = true;
  else if (a === '--expire') opt.expire = true;
  else if (a === '--replay') opt.replay = true;
  else if (a === '--stale-end') opt.staleEnd = true;
  else if (a === '--no-wait') opt.noWait = true;
  else if (a === '--mask') opt.mask = true;
  else if (a === '--quiet') opt.quiet = true;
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
sock.on('data', d => {
  rx += d.toString('latin1');
  let i;
  while ((i = rx.indexOf('\r')) >= 0) {
    const ln = rx.slice(0, i).trim();
    rx = rx.slice(i + 1);
    const m = /^t(7E0|2A1)([0-9A-F])([0-9A-F]*)$/i.exec(ln);
    if (!m) {
      if (/^[FE]/.test(ln)) busErrors++;      // an error frame: two boards answered at once
      continue;
    }
    const dlc = parseInt(m[2], 16);
    const bytes = [];
    for (let k = 0; k < dlc; k++) bytes.push(parseInt(m[3].substr(k * 2, 2), 16));
    frames.push({ id: parseInt(m[1], 16), bytes, at: Date.now() });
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
      const uid12 = pending.uid6.concat(f.bytes.slice(2, 6));
      out.push({ uid12, uidHex: hex(uid12), floor: f.bytes[6], flags: f.bytes[7], at: pending.at });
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
      // THE MODEL CHECK: the answer must arrive in the slot this host predicted for that UID.
      const pred = H.discSlot(H.wordsOf(n.uid12), seed, round);
      const observed = Math.round((n.at - t0) / H.SLOT_MS);
      if (Math.abs(observed - pred) <= 1) {
        model.ok++;
      } else {
        model.bad++;
        if (model.detail.length < 4) model.detail.push(`${n.uidHex} predicted slot ${pred}, answered at slot ${observed}`);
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
    const u = n.uidHex;
    say(`    node ${i + 1}: uid=${u.slice(0, 8)} ${u.slice(8, 16)} ${u.slice(16, 24)}` +
        `  tag=${u.slice(0, 8)}  floor=${n.floor}  flags=0x${n.flags.toString(16).padStart(2, '0')}`);
  });

  say('');
  if (model.bad === 0 && model.ok > 0) {
    say(`    slot model OK: ${model.ok} answer(s) arrived in the slot this host predicted.`);
  } else if (model.bad > 0) {
    say(`    SLOT MODEL MISMATCH: ${model.bad} of ${model.ok + model.bad} answers came back in another slot`);
    model.detail.forEach(d => say('      ' + d));
    say('    tools/lcd-disc-hash.js and proto.c disc_slot() disagree, or the link adds a variable delay.');
    say('    Do not use --mask until this is understood: a masked round would silence the wrong board.');
  } else {
    say('    slot model: not checked (no answers).');
  }
  if (busErrors) say(`    SLCAN error frames seen: ${busErrors} (two boards in one slot look like this)`);
  return known;
}


// ---- session helpers ------------------------------------------------------------------------------------
const tagOf = uid12 => (uid12[0] | (uid12[1] << 8) | (uid12[2] << 16) | (uid12[3] << 24)) >>> 0;

/* TARGET: d1..d4 tag, d5 = session id 1..127 | op<<7, d6..d7 = 16-bit generation (little endian). */
async function targetSent(uid12, sid, gen, op) {
  const tag = tagOf(uid12);
  const t0 = Date.now();
  frames.length = 0;
  send(0x2A0, [0x0B, tag & 0xFF, (tag >>> 8) & 0xFF, (tag >>> 16) & 0xFF, (tag >>> 24) & 0xFF,
               (sid & 0x7F) | ((op & 1) << 7), gen & 0xFF, (gen >>> 8) & 0xFF]);
  await sleep(400);
  const a = since(t0).filter(f => f.id === 0x2A1 && f.bytes[0] === 0x8B);
  return a.length ? a[a.length - 1].bytes[1] : null;
}

/* Send the two UID halves. THE ACCEPT DOES NOT COME FROM THESE FRAMES: since V3.2 the node answers SES_ACCEPT
   only after it has written the generation to its settings page and read it back. So the answer is a little
   later than V3.1 made it look, and a quiet window is retried once instead of being called a failure. */
async function uidConfirmSend(uid12, sid) {
  frames.length = 0;
  const t0 = Date.now();
  send(0x2A0, [0x0C, uid12[0], uid12[1], uid12[2], uid12[3], uid12[4], uid12[5], sid]);
  await sleep(60);
  send(0x2A0, [0x0D, uid12[6], uid12[7], uid12[8], uid12[9], uid12[10], uid12[11], sid]);
  return t0;
}

async function waitSessionAccept(t0, ms) {
  await sleep(ms);
  const a = since(t0).filter(f => f.id === 0x2A1 && f.bytes[0] === 0x8B);
  return a.length ? a[a.length - 1].bytes[1] : null;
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
(async () => {
  let pass = 0, check = 0;
  const verdict = (ok, yes, no) => { if (ok) { pass++; say('    PASS: ' + yes); } else { check++; say('    CHECK: ' + no); } };

  await new Promise((res, rej) => { sock.once('open', res); sock.once('error', rej); sock.connect(opt.port, dongleHost()); });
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
    let pick = nodes[0] || null;
    if (opt.tag !== null) pick = nodes.find(n => tagOf(n.uid12) === opt.tag) || null;
    if (!pick) {
      say('');
      say(nodes.length ? '    no board carries that tag (see the discovery list above)'
                       : '    nothing to target: no board answered discovery');
    } else {
      // The generation stays inside 1..32767 so the modular window is unambiguous by construction.
      let gen = (opt.gen !== null) ? opt.gen : ((Date.now() % 32767) | 1);
      if (!gen) gen = 1;
      const sid = opt.sid || (1 + Math.floor(Math.random() * 126));

      say('');
      say(`--- 3. target uid=${pick.uidHex} tag=0x${tagOf(pick.uid12).toString(16).toUpperCase().padStart(8, '0')}` +
          ` sid=${sid} gen=${gen} op=${opt.op} ---`);
      const dTag = await targetSent(pick.uid12, sid, gen, opt.op);
      say(`    tag answer: ${sesName(dTag)}`);
      verdict(dTag === 1, 'the tag hit and the board asks for its 96-bit UID',
              dTag === 4 ? 'the board is on the 100 kbit/s field bus: sessions are refused there by design'
                         : 'expected 1 (uid halves wanted)');

      const tUid = await uidConfirmSend(pick.uid12, sid);
      let dUid = null;

      if (opt.noWait) {
        /* THE ORDERING PROBE. BEGIN is sent the instant the UID halves go out, i.e. before the node can have
           written anything. It must be refused with NAK 10, and the ACCEPT must arrive afterwards. Run this
           to see the promise "no session before persistence" hold on the wire rather than in a comment. */
        say('');
        say('--- 3b. ordering probe: BEGIN fired immediately after the UID halves ---');
        const tBegin = Date.now();
        send(0x2A0, [0x02, 1, 0x20, 0x00, 0x11, 0x22, 0x33, 0x44]);
        await sleep(1000);
        const nak = since(tBegin).filter(f => f.id === 0x2A1 && f.bytes[0] === 1);
        dUid = await waitSessionAccept(tUid, 1);
        say(`    BEGIN answer: ${nak.length ? `status 1 detail ${nak[0].bytes[1]}` : 'silent'}`);
        say(`    UID confirm answer: ${sesName(dUid)}`);
        verdict(nak.some(f => f.bytes[1] === 10),
                'BEGIN refused with NAK 10 - the session did not exist before its generation was persisted',
                'expected NAK 10 here: a session that answers before the write is the defect this test looks for');
        verdict(dUid === 0, 'the session opened afterwards (ACCEPT came after the write)',
                'expected 0 (accepted) once the generation is on the settings page');
      } else {
        dUid = await waitSessionAccept(tUid, 900);
        if (dUid === null) dUid = await waitSessionAccept(tUid, 900);   /* one retry, see above */
        say(`    uid confirm: ${sesName(dUid)}`);
        verdict(dUid === 0, 'full 96-bit UID matched and the generation was persisted: session open',
                dUid === 6 ? 'the node could NOT persist the generation, so it refused the session (correct answer, ' +
                             'but the settings page needs looking at)'
                           : 'expected 0 (accepted) - if this is "no answer", the write may be slow or failing');
      }


      if (opt.replay) {
        say('');
        say('--- 4. replay: the same TARGET again, then an older generation, then a newer one ---');
        const same = await targetSent(pick.uid12, sid, gen, opt.op);
        say(`    same generation ${gen}: ${sesName(same)}`);
        verdict(same === 3, 'the same transaction cannot reopen a session', 'expected 3 (stale generation)');

        const older = (gen > 1) ? (gen - 1) : 0xFFFF;
        const dOld = await targetSent(pick.uid12, sid, older, opt.op);
        say(`    older generation ${older}: ${sesName(dOld)}`);
        verdict(dOld === 3, 'an older transaction is refused', 'expected 3 (stale generation)');

        const newer = (gen % 32767) + 1;
        const dNew = await targetSent(pick.uid12, sid, newer, opt.op);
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

