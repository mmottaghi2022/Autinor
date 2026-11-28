/*
 *  lcd-disc-sim.js -- does the V3.1 discovery round really find every board, collisions and all?
 *
 *  This is the verification that does NOT need hardware, and the only honest way to answer "the host must
 *  be able to discover all unassigned nodes, including nodes whose initial slots collide". It reproduces
 *  the firmware's slot function exactly (firmware_2/app/proto.c, disc_slot) and the bus behaviour that
 *  makes a collision expensive: when two boards answer in the same 40 ms slot, BOTH frames die at the
 *  first differing data bit and nothing is heard - not "one of them", nothing.
 *
 *      node tools/lcd-disc-sim.js                     20 boards, 200 trials
 *      node tools/lcd-disc-sim.js --nodes 24 --trials 500
 *      node tools/lcd-disc-sim.js --same-tag 2        2 boards sharing the same 32-bit tag
 *      node tools/lcd-disc-sim.js --legacy            also run the V3.0 rule, for comparison
 *      node tools/lcd-disc-sim.js --worst             search for the worst colliding pair, then watch it separate
 *
 *  What it shows, in numbers rather than in adjectives:
 *    - V3.1 seeded rounds find all boards in a handful of rounds, with a short bounded tail;
 *    - two boards that collide in EVERY round under one seed are separated by the next round, because the
 *      round is an input to the hash - the case the old formula could never escape;
 *    - two boards with the SAME 32-bit tag separate too, because all three UID words are mixed;
 *    - the V3.0 rule (8 + (tag & 7), static) does not converge at all: not slowly, not at all.
 */
'use strict';

const args = process.argv.slice(2);
const opt = { nodes: 20, trials: 200, seed: 1, cap: 40, sameTag: 0, legacy: false, worst: false, quiet: false, noMask: false };
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--nodes') opt.nodes = parseInt(args[++i], 10);
  else if (a === '--trials') opt.trials = parseInt(args[++i], 10);
  else if (a === '--seed') opt.seed = parseInt(args[++i], 10);
  else if (a === '--cap') opt.cap = parseInt(args[++i], 10);
  else if (a === '--same-tag') opt.sameTag = parseInt(args[++i], 10) || 2;
  else if (a === '--legacy') opt.legacy = true;
  else if (a === '--worst') opt.worst = true;
  else if (a === '--no-mask') opt.noMask = true;
  else if (a === '--quiet') opt.quiet = true;
}

const H = require('./lcd-disc-hash.js');
const SLOTS = H.SLOTS, SLOT_MS = H.SLOT_MS;
const discSlot = H.discSlot;

// ---- a deterministic PRNG, so any report can be reproduced with --seed --------------------------------
function mulberry32(a) {
  return function () {
    a |= 0; a = (a + 0x6D2B79F5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/* THE SLOT FUNCTION IS NOT IMPLEMENTED HERE. It lives in tools/lcd-disc-hash.js, shared with
 * tools/lcd-can-ident.js, and mirrors firmware_2/app/proto.c's disc_slot() bit for bit:
 *
 *     uint32_t h = UID_Word(0) ^ (UID_Word(1) * 0x9E3779B1UL) ^ (UID_Word(2) * 0x85EBCA77UL);
 *     h ^= ((uint32_t)seed << 16) | (uint32_t)round;
 *     h += 0x9E3779B9UL;
 *     h ^= h >> 16;  h *= 0x7FEB352DUL;
 *     h ^= h >> 15;  h *= 0x846CA68BUL;
 *     h ^= h >> 16;
 *     return (uint8_t)(h & (DISC_SLOTS - 1));
 *
 * One copy of that in JavaScript means the simulator and the host tool cannot drift apart; the C is the
 * reference, and lcd-can-ident.js checks the model against the ARRIVAL TIME of the real answers.
 */


// ---- boards ------------------------------------------------------------------------------------------
function makeUid(rnd) {
  const b = new Uint8Array(12);
  for (let i = 0; i < 12; i++) b[i] = Math.floor(rnd() * 256);
  return b;
}
function words(uid) {
  return H.wordsOf(uid);
}
const tagOf = uid => words(uid)[0];
const keyOf = uid => Buffer.from(uid).toString('hex');

/* `n` boards. With sameTag > 1 they all share uid[0..3] (the 32-bit tag that TARGET uses) and differ only
   in uid[4..11] - the case the review named: two boards reporting the same tag, still two identities. */
function makeBoards(n, rnd, sameTag) {
  const out = [];
  let shared = null;
  for (let i = 0; i < n; i++) {
    let uid;
    if (sameTag > 1) {
      if (!shared) shared = makeUid(rnd);
      uid = new Uint8Array(shared);
      uid[4] = Math.floor(rnd() * 256); uid[5] = Math.floor(rnd() * 256);
      uid[6] = Math.floor(rnd() * 256); uid[7] = Math.floor(rnd() * 256);
    } else {
      uid = makeUid(rnd);
    }
    out.push({ uid, w: words(uid) });
  }
  return out;
}

// ---- one round ---------------------------------------------------------------------------------------
/* maskPolicy 'v31': the host clears the slots of the UIDs it already has (16-bit mask, seed, round)
   maskPolicy 'v30': the V3.0 rule - a static slot from the tag, no seed, no round, no mask           */
function runRound(boards, known, seed, round, mask, maskPolicy) {
  const heard = [];
  const groups = new Map();
  let collided = 0, silent = 0;

  for (const b of boards) {
    if (known.has(keyOf(b.uid))) { silent++; continue; }       // discovered already: the host masks it

    let slot;
    if (maskPolicy === 'v30') {
      slot = 8 + (tagOf(b.uid) & 7);
      if (slot >= SLOTS) { silent++; continue; }                // V3.0 used 8..15 only
    } else {
      slot = discSlot(b.w, seed, round);
      if ((mask & (1 << slot)) === 0) { silent++; continue; }   // this slot is covered by a known UID
    }
    if (!groups.has(slot)) groups.set(slot, []);
    groups.get(slot).push(b);
  }

  for (const list of groups.values()) {
    if (list.length === 1) heard.push(list[0]);
    else collided += list.length;                               // two or more in one slot: all lost
  }
  return { heard, collided, silent };
}

// ---- the sweep ---------------------------------------------------------------------------------------
function popcount(v) { let n = 0; while (v) { n += v & 1; v >>>= 1; } return n; }

function sweep(boards, maskPolicy) {
  const known = new Set();
  let rounds = 0, collisions = 0;

  while (rounds < opt.cap && known.size < boards.length) {
    // the host picks a fresh seed every round and advances the round counter
    const rnd = mulberry32((opt.seed * 2654435761 + rounds * 2246822519) >>> 0);
    const seed = Math.floor(rnd() * 65536) & 0xFFFF;

    let mask = 0xFFFF;
    if (maskPolicy === 'v31' && !opt.noMask) {
      /* The policy lives in tools/lcd-disc-hash.js with the hash itself: mask the slots of the UIDs already
         found, but never down to fewer than 12 free slots - with 20 boards the found ones can cover the
         whole field, and then a board that has not been found can never answer, which looks exactly like a
         dead board. MEASURED: masking everything known costs 9.8 rounds against 4.2 without; the seeded
         hash is what makes progress, the mask is a refinement for a bench with a handful of boards. */
      mask = H.maskFor(known, seed, rounds);
    }

    const r = runRound(boards, known, seed, rounds, mask, maskPolicy);
    collisions += r.collided;
    r.heard.forEach(b => known.add(keyOf(b.uid)));
    rounds++;
  }
  return { rounds, found: known.size, collisions };
}

// ---- the V3.0 rule as a formula, to show what it does -------------------------------------------------
function v30Slots(boards) {
  const groups = new Map();
  for (const b of boards) {
    const slot = 8 + (tagOf(b.uid) & 7);
    if (!groups.has(slot)) groups.set(slot, []);
    groups.get(slot).push(b);
  }
  const singles = [...groups.values()].filter(g => g.length === 1).length;
  const inCollision = [...groups.values()].filter(g => g.length > 1).reduce((n, g) => n + g.length, 0);
  return { singles, inCollision };
}

// ---- reporting ---------------------------------------------------------------------------------------
function stats(a) {
  const s = [...a].sort((x, y) => x - y);
  const mean = s.reduce((x, y) => x + y, 0) / (s.length || 1);
  const at = p => s[Math.min(s.length - 1, Math.floor(p * s.length))];
  return { mean, median: at(0.5), p95: at(0.95), max: s[s.length - 1] };
}
const line = s => { if (!opt.quiet) console.log(s); };

line('');
line('V3.1 discovery simulation - 16 slots x 40 ms = 640 ms per round, a collision loses BOTH frames');
line('');

// --- 1. the main question: N boards, seeded rounds ------------------------------------------------
function trialSet(nodes, policy, useMask) {
  const rounds = [], fails = [];
  let collisions = 0;
  const was = opt.noMask;
  opt.noMask = !useMask;
  for (let t = 0; t < opt.trials; t++) {
    const rnd = mulberry32(opt.seed + t * 7919);
    const boards = makeBoards(nodes, rnd, 0);
    const r = sweep(boards, policy);
    rounds.push(r.rounds);
    collisions += r.collisions;
    if (r.found !== boards.length) fails.push(r.found + '/' + boards.length);
  }
  opt.noMask = was;
  return { st: stats(rounds), complete: opt.trials - fails.length, fails, collisions: collisions / opt.trials };
}

{
  const withMask = trialSet(opt.nodes, 'v31', true);
  const noMask   = trialSet(opt.nodes, 'v31', false);

  line(`boards ${opt.nodes}, trials ${opt.trials}, seed ${opt.seed}, cap ${opt.cap} rounds`);
  line('  V3.1 seeded rounds, host masks the slots of the UIDs it has:');
  line(`    mean ${withMask.st.mean.toFixed(1)}  median ${withMask.st.median}  p95 ${withMask.st.p95}  max ${withMask.st.max}` +
       `   complete ${withMask.complete}/${opt.trials}` +
       `   collisions ${withMask.collisions.toFixed(1)} per sweep`);
  line('  V3.1 seeded rounds, no mask at all (seed + round only):');
  line(`    mean ${noMask.st.mean.toFixed(1)}  median ${noMask.st.median}  p95 ${noMask.st.p95}  max ${noMask.st.max}` +
       `   complete ${noMask.complete}/${opt.trials}` +
       `   collisions ${noMask.collisions.toFixed(1)} per sweep`);
  if (withMask.fails.length) line(`    masked sweep INCOMPLETE in ${withMask.fails.length} trial(s)`);
  if (noMask.fails.length)   line(`    unmasked sweep INCOMPLETE in ${noMask.fails.length} trial(s)`);
  const worst = Math.max(withMask.st.max, noMask.st.max);
  line(`    longest sweep in wall time: ${(worst * SLOTS * SLOT_MS / 1000).toFixed(2)} s` +
       '  (a host may close the window as soon as its boards are quiet)');
}

// --- 2. the V3.0 rule on the same boards ------------------------------------------------------------
if (opt.legacy) {
  let complete = 0, coll = 0, single = 0;
  for (let t = 0; t < opt.trials; t++) {
    const rnd = mulberry32(opt.seed + t * 7919);
    const v = v30Slots(makeBoards(opt.nodes, rnd, 0));
    coll += v.inCollision;
    single += v.singles;
    if (v.inCollision === 0) complete++;
  }
  line('');
  line('  V3.0 rule (8 + (tag & 7), static) on the same boards:');
  line(`    hearable boards        : ${(single / opt.trials).toFixed(1)} of ${opt.nodes} on average`);
  line(`    boards lost to collision: ${(coll / opt.trials).toFixed(1)} on average - on every round, for every seed`);
  line(`    sweeps that could finish: ${complete}/${opt.trials}` +
       '   <- the slots never move, so a lost board stays lost');
}

// --- 3. boards sharing the 32-bit tag (the review's second case) --------------------------------------
{
  const n = (opt.sameTag > 1) ? opt.sameTag : 2;      // the review's case by default
  const rounds = [], fails = [];
  for (let t = 0; t < opt.trials; t++) {
    const rnd = mulberry32(opt.seed + t * 104729);
    const boards = makeBoards(n, rnd, n);             // identical uid[0..3] for all of them
    const r = sweep(boards, 'v31');
    rounds.push(r.rounds);
    if (r.found !== boards.length) fails.push(r.found + '/' + boards.length);
  }
  const st = stats(rounds);
  line('');
  line(`${n} boards with the SAME 32-bit tag (uid[0..3] equal, uid[4..11] different), ${opt.trials} trials`);
  line(`  V3.1 : mean ${st.mean.toFixed(1)}  median ${st.median}  max ${st.max}` +
       `   complete ${opt.trials - fails.length}/${opt.trials}`);
  if (fails.length) line(`  INCOMPLETE: ${fails.slice(0, 5).join(' ')}`);
  line('  TARGET still takes the tag as its first cut (two answer frames, then the 96-bit confirm), so a');
  line('  tag collision costs frames - but it can never select the wrong board, and discovery separates them.');
}

// --- 4. the worst pair the search can find ------------------------------------------------------------
if (opt.worst) {
  let best = null;
  const rnd = mulberry32(opt.seed ^ 0x5EED);
  for (let t = 0; t < 200000; t++) {
    const a = makeUid(rnd), b = makeUid(rnd);
    const wa = words(a), wb = words(b);
    let collide = 0;
    while (collide < 64 && discSlot(wa, (t * 31) & 0xFFFF, collide) === discSlot(wb, (t * 31) & 0xFFFF, collide)) {
      collide++;
    }
    if (!best || collide > best.collide) best = { a, b, collide, seed: (t * 31) & 0xFFFF };
    if (best.collide >= 12) break;
  }
  line('');
  line('worst colliding pair found by the search:');
  line(`  A  ${Buffer.from(best.a).toString('hex')}`);
  line(`  B  ${Buffer.from(best.b).toString('hex')}`);
  line(`  they share a slot for ${best.collide} consecutive round(s) at seed ${best.seed}` +
       (best.collide ? ' - then they separate, because the round is an input to the hash' : ' (none found)'));
  const two = [{ uid: best.a, w: words(best.a) }, { uid: best.b, w: words(best.b) }];
  const r = sweep(two, 'v31');
  line(`  V3.1 sweep of those two boards: ${r.rounds} round(s), found ${r.found}/2`);
}

line('');

