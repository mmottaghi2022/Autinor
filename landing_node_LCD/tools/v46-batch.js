/*
 *  v46-batch.js -- the V4.6 BROADCAST batch engine.
 *
 *  One shared DATA stream, received by every participating node at the same time:
 *      SID assignment ('S' on 0x7E0, 100 kbit/s) -> wake 'P' -> wake-check (OP_BATCH PING at 500 kbit/s,
 *      a node that missed the burst gets one 'P' of its own) -> TARGET_SID per node -> ONE broadcast
 *      BEGIN2 -> ONE broadcast DATA stream (each frame sent once) -> ONE broadcast END2 -> ONE APPLY.
 *
 *  Deterministic state machine: no socket, no timer, no clock of its own.
 *      tick(now)        -> frames to transmit now: [{id, bytes, label}]
 *      frame(id, bytes) -> feed a received frame (0x7E0 / 0x2A1)
 *  A test drives it with a fake clock and a model bus; the uploader drives it from the SLCAN socket.
 *
 *  CADENCE (proven with one node, unchanged): burst 24, gap 0, settle 15 ms, one OP_BATCH progress
 *  round every 8 bursts (192 frames = 1152 B).  Firmware answers the periodic DATA ACK every 64
 *  accepted frames: a SILENCE WINDOW of windowMs(N) opens at every 64-frame boundary.
 *
 *  AWAITED (firmware V4.6): SID_ACK by tag+sid; 0x8B ACCEPT by tag; BEGIN2 ACK NOT awaited (unslotted
 *  in firmware -> collides with N nodes) - an OP_BATCH PROGRESS round proves the upload opened; DATA ACK
 *  by tag, missing ACK reconciled by OP_BATCH PROGRESS; END2 status 7/8 by tag, missing END2 reconciled
 *  by OP_BATCH STATUS (3 committed / 4 error); APPLY broadcast, its ACK not required (unslotted, SID
 *  cleared at once) - completion is END2 status 7 of EVERY node.
 */
'use strict';

const U = require('./uid-core.js');
const C = require('./v44-core.js');
const K = require('./v46-core.js');

const DEFAULTS = {
  burst: 24, settle: 15, every: 8, ackEvery: 64,          /* proven V4.4 cadence - do not tune here */
  sidGapMs: 10, sidWaitMs: 300, sidTries: 3, sidProbeMs: 250, sidProbeTries: 3,
  wake: true, wakeSpreadMs: 2, wakeWaitMs: 700,
  sessWaitMs: 3000, sessTries: 3,
  batchWaitMs: 120, batchTries: 3, wakeCheckTries: 4,
  rewake: true, rewakeWaitMs: 400, rewakeTries: 1, pingProbeMs: 300,
  settleMs: 33000, wakeCycles: 2,          /* a mixed bus: 30 s window + slack, then re-burst */
  begin2WaitMs: 200, begin2Tries: 3,
  window: {}, latencyMs: 0,
  apply: true,
  ack16: false,        /* V5.0: the node reports the accepted-frame count in 16 bits (d1 | d3<<8).
                          Off by default: a V4.6 node puts floor_base in d3, so the 16-bit read is only
                          right when every node of the batch runs V5.0 or newer. */
};

function mkNode(uidHex, sid, idx) {
  const uid = K.uid12(uidHex);
  return {
    idx, uidHex, uid, tag: U.tagOf(uid) >>> 0, sid,
    sidOk: false, sidTries: 0, session: null, gen: 0, sessTries: 0, pingAt500: false,
    uploadOpen: null, ackSeq: null, ackCount16: null, progress: null, answeredRound: 0, begin2: null,
    nak: null, end2: null, applied: false, lastAt: 0, errors: [],
  };
}

function create(spec) {
  const opts = Object.assign({}, DEFAULTS, spec.opts || {});
  if (!spec || !Array.isArray(spec.nodes) || !spec.nodes.length) throw new Error('v46-batch: nodes required');
  if (spec.nodes.length > K.BATCH_MAX_NODES) throw new Error('v46-batch: at most ' + K.BATCH_MAX_NODES + ' nodes');
  const used = new Set();
  const tags = new Map();
  for (const n of spec.nodes) {
    if (!Number.isInteger(n.sid) || n.sid < 1 || n.sid > K.BATCH_MAX_NODES) throw new Error('v46-batch: sid 1..64');
    if (used.has(n.sid)) throw new Error('v46-batch: SID ' + n.sid + ' used twice');
    used.add(n.sid);
    const t = U.tagOf(K.uid12(n.uidHex)) >>> 0;
    if (tags.has(t)) throw new Error('v46-batch: ' + n.uidHex + ' and ' + tags.get(t) + ' share uid[0..3] - the V4.4/V4.6 answers carry the tag only, attribution would be ambiguous');
    tags.set(t, n.uidHex);
  }
  if (!Array.isArray(spec.objects) || !spec.objects.length) throw new Error('v46-batch: objects required');
  if (typeof spec.nextAttempt !== 'function') throw new Error('v46-batch: nextAttempt() required');
  if (typeof spec.nextGen !== 'function') throw new Error('v46-batch: nextGen() required');

  const nodes = spec.nodes.map((n, i) => mkNode(n.uidHex, n.sid, i));
  /* V4.6f: the OTHER nodes the GUI knows about on the same bus (detected, box NOT ticked).  A SID is
     RAM only and is not unique on a bus: the doctor or an earlier batch may have left SID 1 on a node
     that is not part of this batch, and TARGET_SID addresses by SID ALONE - that node would open a
     session and receive the same DATA stream.  Before the batch assigns its SIDs, every other known
     node gets SID_LO + SID_HI for its own UID and SID_SET 0 (the firmware clears its SID silently).
     Optional: with no spec.others the batch is exactly what it was. */
  const seenUid = new Set(nodes.map(n => n.uidHex.toUpperCase()));
  const others = [];
  for (const o of (Array.isArray(spec.others) ? spec.others : [])) {
    const u = String((o && typeof o === 'object') ? (o.uidHex || o.uid || '') : (o || ''))
      .replace(/[^0-9A-Fa-f]/g, '').toUpperCase();
    if (u.length !== 24 || seenUid.has(u) || others.some(x => x.uidHex === u)) continue;
    others.push({ uidHex: u, uid: K.uid12(u), tag: U.tagOf(K.uid12(u)) >>> 0 });
  }
  const N = nodes.length;
  const byTag = new Map(nodes.map(n => [n.tag, n]));
  const bySid = new Map(nodes.map(n => [n.sid, n]));

  const s = {
    ses: spec.ses || 1, phase: 'sid', t: 0, queue: [], waitUntil: 0,
    sidI: 0, sidTry: 0, sesI: 0, sesTry: 0, othersDone: false,
    round: 0, token: 0x1000, batchDone: null, batchTry: 0, wakeAcks: 0, wakeAsked: 0,
    rewakeQ: [], rewakeTry: 0, probeNode: 0, probeTry: 0, probeMinor: null,
    pingQ: [], pingMissing: [], pingAns: 0, pingTried: false, begin2Try: 0, genStep: 1, wakeCycle: 0,
    objIdx: 0, att: 0, frames: null, pos: 0, bursts: 0, ackAt: 0, ackWant16: 0,
    sentFrames: 0, sentBytes: 0, totalBytes: 0,
    error: null, done: false, events: [], attVerdict: false,
    windowMs: K.windowMs(N, opts.window) + (opts.latencyMs || 0),
  };
  for (const o of spec.objects) s.totalBytes += o.data.length;

  function ev(msg) { s.events.push({ at: Math.round(s.t), msg }); }
  function emit(at, id, bytes, label) { s.queue.push({ at: Math.max(at, s.t), id, bytes, label: label || '' }); }
  function wake() { if (s.waitUntil > s.t) s.waitUntil = s.t; }
  function fail(msg) { if (!s.done) { s.error = msg; s.phase = 'failed'; s.done = true; ev('FAILED: ' + msg); } }

  /* ---- SID assignment ('S' on 0x7E0, field rate) ---------------------------------- */
  function sendSidTrio() {
    const n = nodes[s.sidI];
    const g = opts.sidGapMs;
    s.sidTry++;                                  /* count the attempt when it is sent, not when it times out */
    emit(s.t, K.ID_DISC, K.buildSidLo(n.uid), 'SID_LO ' + n.uidHex);
    emit(s.t + g, K.ID_DISC, K.buildSidHi(n.uid), 'SID_HI ' + n.uidHex);
    emit(s.t + 2 * g, K.ID_DISC, K.buildSidSet(n.sid), 'SID_SET ' + n.uidHex + ' sid=' + n.sid);
    s.waitUntil = s.t + 2 * g + opts.sidWaitMs;
    ev('SID trio -> ' + n.uidHex + ' sid=' + n.sid + ' (attempt ' + s.sidTry + '/' + opts.sidTries + ')');
  }
  function stepSid() {
    /* EVERY node has its SID (s.sidI === N): clear the SIDs of the other nodes on the bus, then wake.
       This branch must come FIRST.  After clearOthers() the phase is still 'sid' and nodes[N] does not
       exist, so the old order read nodes[s.sidI].sidOk there and threw - bench 2026-12-26, right after
       "SID clear -> 2 node(s) ...": "Cannot read properties of undefined (reading 'sidOk')". */
    if (s.sidI >= N) {
      if (others.length && !s.othersDone) { clearOthers(); return; }
      if (opts.wake) { enterWake(); return; }
      beginSessionPhase(); return;
    }
    const n = nodes[s.sidI];
    if (n.sidOk) {
      s.sidI++; s.sidTry = 0;
      if (s.sidI < N) { sendSidTrio(); return; }
      return;                       /* s.sidI === N: the next stepSid clears the others and wakes */
    }
    if (s.sidTry >= opts.sidTries) { startSidProbe(n); return; }
    sendSidTrio();
  }
  /* the nodes that are on the bus but NOT in this batch: SID_LO + SID_HI (its own UID) + SID_SET 0.
     The firmware clears the SID and answers nothing (proto.c sid_request: "batch end / clear"). */
  function clearOthers() {
    const g = opts.sidGapMs;
    let t = s.t;
    for (const o of others) {
      emit(t,           K.ID_DISC, K.buildSidLo(o.uid), 'SID_LO ' + o.uidHex);
      emit(t + g,       K.ID_DISC, K.buildSidHi(o.uid), 'SID_HI ' + o.uidHex);
      emit(t + 2 * g,   K.ID_DISC, K.buildSidSet(0), 'SID_SET ' + o.uidHex + ' sid=0 (clear: not in this batch)');
      t += 3 * g;
    }
    s.othersDone = true;
    s.waitUntil = t + opts.sidWaitMs;
    ev('SID clear -> ' + others.length + ' node(s) on the bus are NOT in this batch (' +
       others.map(o => o.uidHex).join(', ') + '): their SID is set to 0 so TARGET_SID cannot reach them');
  }

  /* ---- no SID_ACK: ask the node WHO it is ------------------------------------------- */
  /* A node that ignores the 'S' trio is one of three things, and a targeted PING at the field rate
     (0x2A0 op 0x01 + uid[0..3], the V4.4/V4.5 presence test) tells which:
       - it answers PING with status 2 (IDENT): the node IS on the 100 kbit/s bus -> look at the IDENT
         answer d1 = APP_VERSION_MINOR: 4 = V4.4, 5 = V4.5 (no SID channel - flash V4.6), 6 = V4.6 (or
         V3.6, which has no SID channel either; or the UID, uid[6..11], does not match the node);
       - it does not answer at all: it is not listening at 100 kbit/s - at 500 kbit/s (woken by an
         earlier run and the 30 s window kept open), powered off, or the UID/tag is not this node's. */
  function pingBytes(tag) { return K.buildPing(tag); }
  function startSidProbe(n) {
    s.phase = 'sidprobe';
    s.probeNode = n.idx; s.probeTry = 0; s.probeMinor = null;
    emit(s.t, K.ID_UP, pingBytes(n.tag), 'PING ' + n.uidHex);
    s.waitUntil = s.t + opts.sidProbeMs;
    ev('SID: no answer from ' + n.uidHex + ' after ' + opts.sidTries + ' trios - PING at 100 kbit/s to see what it is');
  }
  function stepSidProbe() {
    const n = nodes[s.probeNode];
    if (s.probeMinor !== null) { failSidProbe(n); return; }
    s.probeTry++;
    if (s.probeTry >= opts.sidProbeTries) { failSidProbe(n); return; }
    emit(s.t, K.ID_UP, pingBytes(n.tag), 'PING ' + n.uidHex);
    s.waitUntil = s.t + opts.sidProbeMs;
  }
  function failSidProbe(n) {
    let why;
    if (s.probeMinor === null) {
      why = 'no PING answer at 100 kbit/s either - the node is not listening at the field rate ' +
            '(it is at 500 kbit/s, powered off, or the UID/tag is not its own)';
    } else if (s.probeMinor === 5) {
      why = 'it answers PING at 100 kbit/s with IDENT minor 5 = V4.5 firmware, which has no SID channel - flash V4.6';
    } else if (s.probeMinor === 4) {
      why = 'it answers PING at 100 kbit/s with IDENT minor 4 = V4.4 firmware, which has no SID channel - flash V4.6';
    } else if (s.probeMinor === 6) {
      why = 'it answers PING at 100 kbit/s with IDENT minor 6 (V4.6, or V3.6 which has no SID channel) - ' +
            'check that the node really runs V4.6 and that the UID matches it (uid[6..11] is not on the bus: it comes from the cache)';
    } else {
      why = 'it answers PING at 100 kbit/s with IDENT minor ' + s.probeMinor + ' - firmware older than V4.6: no SID channel';
    }
    fail('no SID_ACK from ' + n.uidHex + ' (sid ' + n.sid + '): ' + why);
  }

  /* ---- wake 'P' (V4.5) -------------------------------------------------------------
     V4.6h: wake EVERY node on the bus, not only the nodes of this batch.  The 'P' answer carries the rate
     in d2..d3, so its d1..d4 tag field is 0x0001F400 - no node takes that as a request: there is NO
     cascade (proto.c:1983 + 1986-1995).  A node left at 100 kbit/s error-flags every 500 kbit/s frame and
     the whole 500 phase goes silent ("the bus is MIXED" - bench 2026-12-26, one node ticked, two others
     still at 100: every OP_BATCH round lost).  So the unticked nodes ('others') are woken as well; they
     then stay out of the way: their SID was cleared (no OP_BATCH answer) and without a session they
     ignore DATA (proto.c: handle_frame drops CAN DATA with no live session, silently). */
  function enterWake() {
    s.phase = 'wake';
    s.wakeAcks = 0;
    const list = nodes.map(n => ({ tag: n.tag, uidHex: n.uidHex, other: false }))
      .concat(others.map(o => ({ tag: o.tag, uidHex: o.uidHex, other: true })));
    s.wakeAsked = list.length;
    if (list.length > 1) {
      /* V4.6i: more than one node has to leave 100 kbit/s -> ONE BROADCAST 'P' (tag 0 = every node; the
         firmware accepts tgt == 0, proto.c:1983).  Per-node 'P' frames wake nobody reliably: at 100 kbit/s
         a frame is ~1.1 ms, so the next 'P' at +2 ms lands on the previous node's answer and BOTH are
         destroyed - measured 2026-12-26 (batch 20261226T094438): 3 'P' frames 2 ms apart, ZERO wake
         answers, every OP_BATCH round at 500 silent again.  With the broadcast all nodes switch 6 ms after
         their own answer (the collision of the answers does not stop that); the OP_BATCH wake-check at
         500 kbit/s is the proof, not the answer count. */
      emit(s.t, K.ID_DISC, K.buildWake(0), 'WAKE ALL (' + list.length + ' nodes on the bus)');
    } else {
      emit(s.t, K.ID_DISC, K.buildWake(list[0].tag),
           'WAKE ' + list[0].uidHex + (list[0].other ? ' (not in the batch)' : ''));
    }
    s.waitUntil = s.t + (list.length - 1) * opts.wakeSpreadMs + opts.wakeWaitMs;
    ev('WAKE: ' + (list.length > 1 ? ('broadcast to ' + list.length + ' node(s)') : ("1 'P' request to " + list[0].uidHex)) +
       ' at 100 kbit/s' +
       (others.length ? (' (' + N + ' in the batch + ' + others.length +
                         ' other node(s) on the bus, which must leave 100 kbit/s too or they error-flag every 500 kbit/s frame)') : '') +
       ', ' + opts.wakeWaitMs + ' ms to switch to 500 kbit/s');
  }
  function stepWake() { enterSession(); }
  /* ---- after the wake: is every node really at 500 kbit/s? ------------------------- */
  /* The SID is still valid and OP_BATCH needs no open session, so ONE OP_BATCH PING round at 500
     tells - per node, slotted, by SID - whether the node followed the 'P' wake.  A node that stayed at
     100 (wake lost) or a dongle that is not at 500 is named here, instead of showing up as a silent
     "no session ACCEPT" three seconds later (bench log: TARGET_SID 1318/1319 never answered). */
  function enterSession() {
    s.sesI = 0; s.sesTry = 0;
    s.batchTry = 0;
    s.pingTried = false;
    sendBatchRound(K.BATCH_OP.PING, 'wake-check', 'session');
  }
  /* ---- before re-waking: IS the node at 500 kbit/s at all? -------------------------- */
  /* The V4.4 presence test - a targeted PING (0x2A0 op 0x01 + uid[0..3]) - has no SID and no session
     requirement: a node at 500 kbit/s answers it, a node still at 100 does not.  It tells apart two
     silent failures that look identical in the OP_BATCH round:
       - PING answered, OP_BATCH ignored -> the node IS at 500 kbit/s; the OP_BATCH handler is then the
         suspect (SID still valid? the right V4.6 image?), NOT the wake.  Re-waking would send a
         100 kbit/s frame into a node that is at 500 - it error-flags it and the whole bus dies;
       - PING silent too -> the node is not at 500: the 'P' switch did not happen -> re-wake it. */
  function startPingProbe(missing) {
    s.pingTried = true;
    s.pingMissing = missing.map(n => n.idx);
    s.pingQ = missing.map(n => n.idx);
    nextPing();
  }
  function nextPing() {
    if (!s.pingQ.length) {
      ev('PING at 500 kbit/s: ' + s.pingMissing.map(i => nodes[i].uidHex + (nodes[i].pingAt500 ? ' ANSWERS' : ' silent')).join(' | '));
      const at500 = s.pingMissing.filter(i => nodes[i].pingAt500);
      if (at500.length) {
        fail('node(s) at 500 kbit/s do not answer OP_BATCH: ' + at500.map(i => nodes[i].uidHex).join(', ') +
             ' (a targeted PING at 500 kbit/s IS answered, so the node is on the right rate and took its SID - ' +
             'the OP_BATCH handler / the firmware build is the suspect; no DATA is sent)');
        return;
      }
      /* nobody is at 500: the bus is MIXED (see enterSettle) - wait for the programming window to expire
         and burst again, or fail after the cycles.  NOTE: this is the path the wake-check really takes;
         the same branch in stepBatch() is only reached when the check is repeated later. */
      if (s.wakeCycle < opts.wakeCycles) { s.wakeCycle++; enterSettle(); return; }
      startRewake(s.pingMissing.map(i => nodes[i]));
      return;
    }
    const n = nodes[s.pingQ[0]];
    s.phase = 'pingprobe';                     /* stays at 500 kbit/s */
    s.pingAns = 0;
    emit(s.t, K.ID_UP, pingBytes(n.tag), 'PING ' + n.uidHex);
    s.waitUntil = s.t + opts.pingProbeMs;
    ev('PING at 500 kbit/s -> ' + n.uidHex + ' (is the node really on the programming bus?)');
  }
  function stepPingProbe() {
    const idx = s.pingQ.shift();
    nodes[idx].pingAt500 = s.pingAns > 0;
    nextPing();
  }

  /* ---- a node that missed the wake burst ------------------------------------------- */
  /* V4.5 lesson (tools/lcd-can-v44-upload.js wakeBatch), measured on the bench: the 'P' burst must be
     2 ms apart because a woken node switches 6 ms after its answer and from then on error-flags every
     100 kbit/s frame - so a 'P' that collides with another node's answer (the answer carries no tag,
     same id 0x7E0) leaves THAT node at 100 kbit/s.  And a node still at 100 kbit/s error-flags EVERY
     500 kbit/s frame: the whole 500 kbit/s phase goes deaf ("no OP_BATCH answer from all nodes", with
     1 of 3 wake answers in the log).  So each node that fails the wake-check gets one 'P' of its own
     at 100 kbit/s, then the wake-check is repeated.  A node that still does not answer: no DATA. */
  function startRewake(missing) {
    if (!opts.rewake || s.rewakeTry >= opts.rewakeTries) {
      fail('node(s) not on the 500 kbit/s programming bus: ' + missing.map(n => n.uidHex).join(', ') +
           ' (the wake request did not reach them - a node at 100 kbit/s error-flags every 500 kbit/s frame)');
      return;
    }
    s.rewakeTry++;
    s.rewakeQ = missing.map(n => n.idx);
    ev('REWAKE: ' + missing.length + ' node(s) did not answer after the wake burst - one ' +
       "'P' per node at 100 kbit/s, then the wake-check again");
    beginRewake();
  }
  function beginRewake() {
    if (!s.rewakeQ.length) { s.batchTry = 0; s.pingTried = false; sendBatchRound(K.BATCH_OP.PING, 'wake-check', 'session'); return; }
    const n = nodes[s.rewakeQ[0]];
    s.phase = 'rewake';                        /* rate() = 100 kbit/s for this one frame */
    s.wakeAcks = 0;
    emit(s.t, K.ID_DISC, K.buildWake(n.tag), 'WAKE ' + n.uidHex + ' (again)');
    s.waitUntil = s.t + opts.rewakeWaitMs;
    ev('REWAKE -> ' + n.uidHex + " at 100 kbit/s (one 'P' of its own)");
  }
  /* ---- a MIXED bus: wait for the programming window to expire, then burst again ----- */
  function enterSettle() {
    s.phase = 'settle';                        /* rate() = 100 kbit/s: the transport dials 100 and sends nothing */
    s.wakeAcks = 0;
    s.waitUntil = s.t + opts.settleMs;
    ev('WAKE: the bus is MIXED (not every node reached 500 kbit/s) - a node still at 100 kbit/s error-flags ' +
       'every 500 kbit/s frame, so nothing answers at either rate.  Bus silent for ' +
       Math.round(opts.settleMs / 1000) + ' s so the programming window expires (every woken node falls back to ' +
       '100 kbit/s by itself), then the wake burst is repeated (cycle ' + (s.wakeCycle + 1) + '/' + opts.wakeCycles + ')');
  }
  function stepSettle() { enterWake(); }

  function stepRewake() {
    const n = nodes[s.rewakeQ[0]];
    ev('REWAKE answer ' + (s.wakeAcks ? 'received' : 'MISSING') + ' for ' + n.uidHex);
    s.rewakeQ.shift();
    beginRewake();
  }

  /* ---- per-node session open: TARGET_SID (500 kbit/s) ------------------------------ */
  function beginSessionPhase() {
    s.phase = 'session';
    s.sesI = 0; s.sesTry = 0; s.genStep = 1;
    sendTargetSid();
  }
  function sendTargetSid() {
    const n = nodes[s.sesI];
    /* gen.h: "newer" means ((n - stored) & 0xFFFF) is in 1..32767 - so a node whose persisted
       generation is AHEAD of this host's counter (the counter file was reset, or the node was last
       written by another host) refuses every value below it with SES_STALE_GEN.  V3.6 solved this with
       an exponential probe (n = base+1, +2, +4 ... +16384 covers the whole window in <= 16 probes);
       the V4.6 engine did not, so TARGET_SID failed on a node the V4.4 host had left ahead
       (2026-12-22: gen 1019 refused with SES 3 after everything else had finally worked). */
    n.gen = (s.genStep > 1 && typeof spec.bumpGen === 'function') ? spec.bumpGen(s.genStep) : spec.nextGen();
    emit(s.t, K.ID_UP, K.buildTargetSid(n.sid, s.ses, n.gen, 1),
         'TARGET_SID ' + n.uidHex + ' sid=' + n.sid + ' gen=' + n.gen);
    s.waitUntil = s.t + opts.sessWaitMs;
    ev('TARGET_SID -> ' + n.uidHex + ' sid=' + n.sid + ' ses=' + s.ses + ' gen=' + n.gen);
  }
  function stepSession() {
    const n = nodes[s.sesI];
    if (n.session === 'accepted') {
      s.sesI++; s.sesTry = 0; s.genStep = 1;
      if (s.sesI < N) { sendTargetSid(); return; }
      enterBegin2(); return;
    }
    if (n.session === 'SES 3' && typeof spec.bumpGen === 'function' && s.genStep < 32768) {
      s.genStep *= 2;                          /* V3.6 rule: +1, +2, +4 ... covers the 32767 window */
      n.session = null;
      sendTargetSid();
      ev('TARGET_SID: SES_STALE_GEN - the node is ahead of this host\'s generation counter, retrying with gen ' + n.gen);
      return;
    }
    if (n.session && n.session !== 'accepted') { fail('session refused by ' + n.uidHex + ': ' + n.session); return; }
    s.sesTry++;
    if (s.sesTry >= opts.sessTries) { fail('no session ACCEPT from ' + n.uidHex); return; }
    sendTargetSid();
  }

  /* ---- one OP_BATCH round: one broadcast request, one slotted answer per node ------- */
  function sendBatchRound(op, why, cont) {
    s.phase = 'batch';
    s.round = (s.round % 255) + 1;
    s.token = (s.token + 0x0101) & 0xFFFF; if (!s.token) s.token = 1;
    s.batchOp = op; s.batchWhy = why; s.batchCont = cont || null;
    for (const n of nodes) n.answeredRound = 0;
    emit(s.t, K.ID_UP, K.buildBatch(op, s.round, s.token),
         'OP_BATCH ' + ['', 'PING', 'PROGRESS', 'STATUS'][op] + ' round=' + s.round + ' token=0x' + s.token.toString(16));
    s.waitUntil = s.t + Math.max(s.windowMs, opts.batchWaitMs);
    ev('OP_BATCH ' + ['', 'PING', 'PROGRESS', 'STATUS'][op] + ' round=' + s.round + ' (' + why +
       (s.batchTry ? ' retry ' + s.batchTry : '') + ')');
  }
  function stepBatch() {
    const missing = nodes.filter(n => n.answeredRound !== s.round);
    if (missing.length) {
      s.batchTry++;
      /* V4.7: a progress round gets ONE attempt (it is advisory, see below) - the retries only burned
         2 x window (3 s at 8x) per round for an answer that the stream does not wait for. */
      const tries = (s.batchWhy === 'wake-check') ? opts.wakeCheckTries
                  : (s.batchWhy === 'progress') ? 1
                  /* the STATUS round is the commitment proof: it must outwait a node that is still
                     digesting the tail (measured 8x: 3 tries were not enough after END2) */
                  : (s.batchWhy === 'status') ? Math.max(opts.batchTries, 6)
                  /* the reconcile round decides "ACK lost" vs "upload closed" - it must also outwait a
                     buried node (8x: 3 x 1987 ms was not enough), or the batch dies for nothing */
                  : (s.batchWhy === 'ack-reconcile') ? Math.max(opts.batchTries, 6) : opts.batchTries;
      if (s.batchTry >= tries) {
        if (s.batchWhy === 'wake-check') {
          if (!s.pingTried) { startPingProbe(missing); return; }   /* PING first: is it at 500 at all? */
          /* NOT every node reached 500 kbit/s: the bus is MIXED, and a node still at 100 error-flags EVERY
             500 kbit/s frame (V4.5 lesson) - while that lasts nothing can be heard at either rate, so more
             probing only burns error counters.  Nothing we send fixes a mixed bus: wait with the bus SILENT
             for the programming window to expire (PROG_IDLE_MS 30 s), every woken node falls back to 100 by
             itself, then repeat the wake burst from a clean all-at-100 state.  Bench 2026-12-22, 3 nodes:
             the burst got 1 of 3 answers, two nodes woke, the third stayed at 100, and every 500 kbit/s
             frame was destroyed by its error flags - OP_BATCH, the ping probe and the second wake-check
             were all silent. */
          if (s.wakeCycle < opts.wakeCycles) { s.wakeCycle++; enterSettle(); return; }
          startRewake(missing); return;                             /* last resort: one 'P' per node at 100 */
        }
        /* V4.7 - a PROGRESS round is ADVISORY, never fatal.  It is the only request the node must answer
           while it is still digesting the stream, so at 8x and above its answer regularly lands after the
           round's window (measured 2026-12-27, gate 512: 37 rounds, 19 retries, answers 700-1250 ms, and at
           10x/16x all three tries missed -> the batch aborted at 27 % for a node that had acknowledged
           everything).  A missed progress round proves nothing was lost: the DATA ACK gate is what proves
           reception, and the STATUS round at the end of the object is the commit check.  So resume the
           stream instead of killing the upload; the journal keeps the retry count for the diagnosis. */
        if (s.batchWhy === 'progress') {
          ev('OP_BATCH PROGRESS round got no answer (the node is behind) - ignored, the stream resumes');
          resumeData();
          return;
        }
        fail('no OP_BATCH answer (' + s.batchWhy + ') from ' + missing.map(n => n.uidHex).join(', '));
        return;
      }
      sendBatchRound(s.batchOp, s.batchWhy, s.batchCont);   /* why stays stable across retries */
      return;
    }
    if (s.batchWhy === 'wake-check') {
      ev('every node answers OP_BATCH at 500 kbit/s after the wake - ' + N + ' node(s) on the bus');
      beginSessionPhase();
      return;
    }
    if (s.batchWhy === 'open') {                 /* retired: STORE_Begin runs on the first DATA frame */
      enterData();
      return;
    }
    if (s.batchWhy === 'ack-reconcile') {
      const bad = nodes.filter(n => n.uploadOpen === false);
      if (bad.length) { fail('node ' + bad[0].uidHex + ' reports no upload open after the missing ACK'); return; }
      ev('missing ACK reconciled by OP_BATCH PROGRESS (the ACK was lost, the node is receiving)');
      resumeData();
      return;
    }
    if (s.batchWhy === 'progress') { resumeData(); return; }
    if (s.batchWhy === 'status') {
      for (const n of nodes) {
        if (n.end2 === null && n.progress === K.BATCH_ST.COMMITTED) n.end2 = 'ok';
        else if (n.end2 === null && n.progress === K.BATCH_ST.ERROR) n.end2 = 'fail:status-error';
        else if (n.end2 === null) n.end2 = 'unresolved';
      }
      finishObject();
      return;
    }
  }

  /* ---- one object: broadcast BEGIN2, then the one shared DATA stream ---------------- */
  /* BEGIN2 is answered per node - the answer is SLOTTED since V4.6 Phase A (every ACK/NAK of a node with
     a SID goes out after (SID-1) x RESP_SLOT_MS), so it is attributable and awaited here: detail 0 = the
     node took the attempt, 14 (NAK_ATTEMPT) = the attempt id is not newer than the node's high-water,
     10 = no session...
     There is deliberately NO "is the upload open?" round after it: in the firmware STORE_Begin() is NOT
     called by BEGIN2 - BEGIN2 only sets s_pendOn and the store is opened by the FIRST DATA frame
     (proto.c OP_DATA: if (s_pendOn) rc = STORE_Begin(...)). STORE_UploadOpen() is false until then, so
     an OP_BATCH PROGRESS round would answer 0xFF ("no upload") on a perfectly good BEGIN2 - measured on
     the bench (batch 20261222T094856: session accepted, BEGIN2 sent, PROGRESS 'open' -> 0xFF). */
  function enterBegin2() {
    const o = spec.objects[s.objIdx];
    s.att = spec.nextAttempt();
    s.phase = 'begin2';
    s.frames = C.dataFrames(o.data);
    s.objLen = o.data.length;
    s.pos = 0; s.bursts = 0; s.objSent = 0; s.ackDone = 0; s.ackTry = 0; s.begin2Try = 0;
    s.tailDrained = false;                          /* one drain pause per object (see stepData) */
    s.attVerdict = false;
    for (const n of nodes) { n.end2 = null; n.ackSeq = null; n.uploadOpen = null; n.progress = null; n.begin2 = null; }
    emit(s.t, K.ID_UP, C.buildBegin2(o.kind, o.data.length, s.att),
         'BEGIN2 att=' + s.att + ' len=' + o.data.length);
    ev('BEGIN2 broadcast att=' + s.att + ' kind=' + o.kind + ' len=' + o.data.length);
    s.waitUntil = s.t + Math.max(s.windowMs, opts.begin2WaitMs);
  }
  function stepBegin2() {
    const o = spec.objects[s.objIdx];
    const bad = nodes.filter(n => n.begin2 && n.begin2 !== 'ok');
    if (bad.length) {
      s.attVerdict = true;                          /* the node refused the attempt: a verdict */
      fail('BEGIN2 refused by ' + bad.map(n => n.uidHex + ' (' + n.begin2 + ')').join(', '));
      return;
    }
    const missing = nodes.filter(n => n.begin2 !== 'ok');
    if (missing.length) {
      s.begin2Try++;
      if (s.begin2Try >= opts.begin2Tries) {
        fail('no BEGIN2 ACK from ' + missing.map(n => n.uidHex).join(', ') +
             ' (the node did not take attempt ' + s.att + ')');
        return;
      }
      /* the same attempt id again: the firmware answers a duplicate with ACK 0 and touches nothing */
      emit(s.t, K.ID_UP, C.buildBegin2(o.kind, o.data.length, s.att), 'BEGIN2 (again) att=' + s.att);
      s.waitUntil = s.t + Math.max(s.windowMs, opts.begin2WaitMs);
      return;
    }
    enterData();
  }

  function enterData() {
    s.phase = 'data';
    s.waitUntil = s.t;                          /* a burst can go out now */
    ev('DATA stream: ' + s.frames.length + ' frames, one broadcast each, ' + N + ' node(s)');
  }
  function resumeData() { s.phase = 'data'; s.waitUntil = s.t; }
  /* ---- the shared DATA stream: burst 24, settle, 64-frame silence window, 8-burst progress --- */
  function stepData() {
    if (s.pos >= s.frames.length) {
      /* V4.7 TAIL DRAIN - measured 2026-12-27 at 8x (gate 512): the last frame left while the nodes were
         still ~1.3 s behind (slowest answer 1313 ms, window 1384 ms).  END2 was sent at once -> unanswered
         by BOTH nodes, and the OP_BATCH STATUS round (3 tries, same window) did not get through either, so
         a batch that had delivered every byte died with "no OP_BATCH answer (status)".  The node needs one
         window of silence to finish digesting the tail before it can look at END2 - so wait here, once per
         object, instead of asking immediately. */
      if (!s.tailDrained) {
        const ms = Math.max(400, Math.round(s.windowMs * 0.9));
        s.tailDrained = true;
        s.waitUntil = s.t + ms;
        ev('tail drain ' + ms + ' ms before END2 (the nodes finish the last frames)');
        return;
      }
      enterEnd2();
      return;
    }
    let sent = 0;
    while (s.pos < s.frames.length && sent < opts.burst) {
      const f = s.frames[s.pos++];
      emit(s.t, K.ID_UP, C.buildData(f.seq, f.bytes), 'DATA seq=' + f.seq);
      s.sentFrames++; s.objSent++; s.sentBytes += Math.min(6, s.objLen - f.off);
      sent++;
    }
    s.bursts++;
    const k = Math.floor(s.objSent / opts.ackEvery);
    if (k > s.ackDone) {
      s.ackDone = k;
      s.ackWant = (k * opts.ackEvery) & 0xFF;
      s.ackWant16 = k * opts.ackEvery;            /* V5.0: the absolute count the node reports in d1+d3 */
      s.ackTry = 0;
      for (const n of nodes) { n.ackSeq = null; n.ackCount16 = null; }
      s.phase = 'ackwait';
      s.waitUntil = s.t + s.windowMs;
      ev('silence window ' + s.windowMs + ' ms at frame ' + (k * opts.ackEvery) +
         ' (ACK ' + (opts.ack16 ? 'count ' + s.ackWant16 : 'detail ' + s.ackWant) + ')');
      return;
    }
    if (s.bursts % opts.every === 0) {
      s.batchTry = 0;
      sendBatchRound(K.BATCH_OP.PROGRESS, 'progress');
      return;
    }
    s.waitUntil = s.t + opts.settle;
  }
  /* V5.0: did this node confirm the gate? With ack16 the node's 16-bit count must equal the absolute
     gate; otherwise the old one-byte detail (count & 0xFF) is compared, exactly as before. */
  function ackHit(n) {
    return opts.ack16 ? (n.ackCount16 === s.ackWant16) : (n.ackSeq === s.ackWant);
  }
  function stepAckWait() {
    const missing = nodes.filter(n => !ackHit(n));
    if (missing.length) {
      s.ackTry++;
      /* V4.7 (2026-12-27, 8x): the node answered a gate after 1887 ms and the window was 1987 ms - the ACK
         was LATE, not lost, and the old single half-window retry (993 ms) could never catch it: the host
         went straight to the ack-reconcile round, which the same buried node also missed -> "no OP_BATCH
         answer (ack-reconcile)".  Give the gate up to 3 full windows before asking the bus anything. */
      if (s.ackTry < 3) { s.waitUntil = s.t + s.windowMs; return; }
      ev('missing DATA ACK (' + (opts.ack16 ? ('count ' + s.ackWant16) : ('detail ' + s.ackWant)) +
         ') from ' + missing.map(n => n.uidHex).join(', ') +
         ' - OP_BATCH PROGRESS to reconcile');
      s.batchTry = 0;
      sendBatchRound(K.BATCH_OP.PROGRESS, 'ack-reconcile');
      return;
    }
    if (s.bursts % opts.every === 0 && s.pos < s.frames.length) {
      s.batchTry = 0;
      sendBatchRound(K.BATCH_OP.PROGRESS, 'progress');
      return;
    }
    resumeData();
  }

  /* ---- broadcast END2 (once) and APPLY (once) ------------------------------------ */
  function enterEnd2() {
    const o = spec.objects[s.objIdx];
    s.phase = 'end2';
    const crc = K.crc32(o.data);
    emit(s.t, K.ID_UP, C.buildEnd2(s.att, s.ses, crc), 'END2 att=' + s.att + ' crc=0x' + crc.toString(16));
    ev('END2 broadcast att=' + s.att + ' crc=0x' + crc.toString(16));
    s.waitUntil = s.t + s.windowMs;
  }
  function stepEnd2() {
    const bad = nodes.filter(n => n.end2 !== null && n.end2 !== 'ok');
    if (bad.length) { s.attVerdict = true; fail('END2 failed: ' + bad.map(n => n.uidHex + ' ' + n.end2).join(', ')); return; }
    const missing = nodes.filter(n => n.end2 === null);
    if (missing.length) {
      ev('END2 unanswered by ' + missing.map(n => n.uidHex).join(', ') + ' - OP_BATCH STATUS round');
      s.batchTry = 0;
      sendBatchRound(K.BATCH_OP.STATUS, 'status');
      return;
    }
    finishObject();
  }
  function finishObject() {
    const bad = nodes.filter(n => n.end2 !== 'ok');
    if (bad.length) {
      fail('object ' + (s.objIdx + 1) + ' not committed on ' + bad.map(n => n.uidHex + ' (' + n.end2 + ')').join(', '));
      return;
    }
    s.attVerdict = true;                          /* END2 committed on every node: the attempt is closed */
    ev('object ' + (s.objIdx + 1) + ' committed on all ' + N + ' node(s)');
    s.objIdx++;
    if (s.objIdx < spec.objects.length) { enterBegin2(); return; }
    if (opts.apply) { enterApply(); return; }
    finish();
  }
  function enterApply() {
    s.phase = 'apply';
    emit(s.t, K.ID_UP, C.buildApply(C.APPLY.SETTINGS, 0, s.ses), 'APPLY ses=' + s.ses);
    ev('APPLY broadcast (session ' + s.ses + ') - nodes apply and clear their SID');
    s.waitUntil = s.t + s.windowMs;
  }
  function stepApply() { finish(); }
  function finish() { s.phase = 'done'; s.done = true; ev('BATCH DONE ok=' + resultOk()); }
  /* V4.6c: the attempt counter is fail-closed: 'allocating' until the attempt reaches a VERDICT.  A
     verdict is: END2 committed on every node, END2 failed (status 8), BEGIN2 refused (NAK), or a DATA
     NAK - the node itself said what happened to attempt att.  Anything else (no answer, link lost,
     unresolved STATUS) is AMBIGUOUS and must stay 'allocating' -> operator recovery. */
  function verdict() { if (!s.done || s.att === 0) return false; return s.attVerdict === true; }
  /* ---- the clock and the receive path ------------------------------------------- */
  function step() {
    switch (s.phase) {
      case 'sid': stepSid(); break;
      case 'sidprobe': stepSidProbe(); break;
      case 'wake': stepWake(); break;
      case 'pingprobe': stepPingProbe(); break;
      case 'settle': stepSettle(); break;
      case 'rewake': stepRewake(); break;
      case 'session': stepSession(); break;
      case 'begin2': stepBegin2(); break;
      case 'batch': stepBatch(); break;
      case 'data': stepData(); break;
      case 'ackwait': stepAckWait(); break;
      case 'end2': stepEnd2(); break;
      case 'apply': stepApply(); break;
      default: break;
    }
  }
  function tick(now) {
    if (now !== undefined && now > s.t) s.t = now;
    let guard = 0;
    while (!s.done && s.waitUntil <= s.t && guard++ < 24) step();
    const out = [];
    for (let i = 0; i < s.queue.length; ) {
      if (s.queue[i].at <= s.t) out.push(s.queue.splice(i, 1)[0]); else i++;
    }
    return out;
  }
  function frame(id, bytes) {
    if (s.done || !Array.isArray(bytes) || bytes.length !== 8) return;
    if (id === K.ID_DISC) {
      const a = K.parseSidAck(bytes);
      if (a.ok) {
        const n = byTag.get(a.tag);
        if (n && n.sid === a.sid) {
          n.sidOk = true; n.lastAt = s.t;
          if (s.phase === 'sid' && n.idx === s.sidI) wake();
        }
        return;
      }
      const w = K.parseWakeAck(bytes);
      if (w.ok) { s.wakeAcks++; ev('WAKE answer: a node is at ' + w.rate + ' kbit/s (' + s.wakeAcks + '/' + (s.wakeAsked || N) + ')'); }
      return;
    }
    if (id !== K.ID_DOWN) return;
    const st = bytes[0];
    if (st === 2) {                                    /* IDENT: d2 = model, d3 = APP_VERSION_MINOR (uid-core: minor = b[3]) */
      if (s.phase === 'sidprobe') { s.probeMinor = bytes[3]; wake(); }
      else if (s.phase === 'pingprobe') { s.pingAns = 1; wake(); }
      return;
    }
    if (st === K.STS_BATCH) {
      const b = K.parseBatch(bytes);
      if (!b.ok) return;
      const n = bySid.get(b.sid);
      if (!n || b.round !== s.round || b.token !== s.token) return;   /* stale round/token: rejected */
      n.answeredRound = b.round; n.lastAt = s.t;
      if (b.op === K.BATCH_OP.PROGRESS) { n.progress = b.st; n.uploadOpen = (b.st !== 0xFF); }
      else if (b.op === K.BATCH_OP.STATUS) { n.progress = b.st; }
      return;
    }
    if (st === C.STS.SESSION) {
      const a = K.parseSessionAnswer(bytes);
      if (!a.ok) return;
      const n = byTag.get(a.tag);
      if (!n) return;
      n.lastAt = s.t;
      if (s.phase === 'session' && n.idx === s.sesI && a.op === K.OP_TARGET_SID) {
        n.session = (a.detail === 0) ? 'accepted' : ('SES ' + a.detail);
        wake();
      }
      return;
    }
    if (st === C.STS.END2_OK || st === C.STS.END2_FAIL) {
      const e = C.parseEnd2(bytes);
      if (!e.ok) return;
      const n = byTag.get(e.tag);
      if (!n || n.end2 !== null || e.id !== s.att) return;
      n.end2 = e.success ? 'ok' : ('fail:' + e.code);
      n.lastAt = s.t;
      return;
    }
    if (st === C.STS.ACK || st === C.STS.NAK) {
      const a = K.parseAckNak(bytes);
      if (!a.ok) return;
      const n = byTag.get(a.tag);
      if (!n) return;
      n.lastAt = s.t;
      if (a.op === C.OP.DATA) {
        if (a.ack) {
          n.ackSeq = a.detail;
          n.ackCount16 = a.count16;              /* V5.0: the same ACK read as 16 bits (d1 | d3<<8) */
          if (s.phase === 'ackwait' && nodes.every(ackHit)) wake();
        } else {
          n.nak = { code: a.detail };
          s.attVerdict = true;                      /* the node refused the stream: a verdict */
          fail('DATA NAK from ' + n.uidHex + ' code ' + a.detail + ' after ' + s.objSent +
               ' frame(s) of object ' + (s.objIdx + 1));
        }
        return;
      }
      if (a.op === C.OP.BEGIN2 && s.phase === 'begin2' && n.begin2 === null) {
        /* slotted since V4.6 Phase A -> attributable by tag; detail 0 = taken, else a NAK code */
        n.begin2 = a.ack ? 'ok' : ('NAK ' + a.detail);
        if (nodes.every(x => x.begin2 !== null)) wake();
      }
      return;                                   /* APPLY ACKs: not awaited (completion = END2 status 7) */
    }
  }

  /* ---- results ------------------------------------------------------------------- */
  function resultOk() { return s.phase === 'done' && nodes.every(n => n.end2 === 'ok'); }
  function state() {
    return {
      phase: s.phase, done: s.done, ok: s.done && resultOk(), error: s.error,
      obj: s.objIdx, objCount: spec.objects.length, att: s.att,
      sentFrames: s.sentFrames, sentBytes: s.sentBytes, totalBytes: s.totalBytes,
      windowMs: s.windowMs, attemptVerdict: verdict(),
      /* the verdict of the object in flight, whether or not the batch as a whole is done: the attempt
         counter is fail-closed and holds ONE id at a time, so the transport has to close object N's
         attempt before object N+1 can allocate (V4.6e: measured - object 1 committed with att 64,
         object 2 was refused "allocating" and sent att=1 -> NAK 14) */
      verdictNow: s.attVerdict === true,
      nodes: nodes.map(n => ({
        uidHex: n.uidHex, sid: n.sid, sidOk: n.sidOk, session: n.session,
        ackSeq: n.ackSeq, progress: n.progress, end2: n.end2, nak: n.nak,
      })),
    };
  }
  function result() { return s.done ? { ok: resultOk(), error: s.error, nodes: state().nodes } : null; }
  function rate() {
    return (s.phase === 'sid' || s.phase === 'sidprobe' || s.phase === 'wake' || s.phase === 'rewake' ||
            s.phase === 'settle') ? 100 : 500;
  }
  function done() { return s.done; }
  /* The SLCAN link's round trip is NOT part of the CAN slot formula.  windowMs() answers "how long
     after a broadcast frame does the LAST node's answer hit the wire"; the WiFi dongle then carries it
     to the host tens or hundreds of milliseconds later (measured 60-460 ms on this bench; 217 ms in the
     run of 2026-12-22: the targeted PING was sent at 1413 ms and answered at 1630 ms).  With the bare
     window (2 ms for one node, batchWaitMs 120 ms) every OP_BATCH answer arrived after the round had
     already moved on and was rejected as a stale round - the batch reported "no OP_BATCH answer" from
     a node that HAD answered.  The transport measures the round trip on every open and sets it here. */
  function setLatency(ms) {
    s.windowMs = K.windowMs(N, opts.window) + Math.max(0, Math.round(ms) || 0);
    return s.windowMs;
  }
  /* SID cleanup of an aborted batch: a full UID-verified trio with SID 0 per assigned node. */
  function cleanup() {
    const out = [];
    const g = opts.sidGapMs;
    let t0 = s.t;
    for (const n of nodes) {
      if (!n.sidOk) continue;
      out.push({ at: t0, id: K.ID_DISC, bytes: K.buildSidLo(n.uid), label: 'SID clear LO ' + n.uidHex });
      out.push({ at: t0 + g, id: K.ID_DISC, bytes: K.buildSidHi(n.uid), label: 'SID clear HI ' + n.uidHex });
      out.push({ at: t0 + 2 * g, id: K.ID_DISC, bytes: K.buildSidSet(0), label: 'SID clear ' + n.uidHex });
      t0 += 2 * g + 20;
    }
    return out;
  }

  return { tick, frame, state, result, rate, done, cleanup, setLatency, get events() { return s.events; } };
}
module.exports = { create, DEFAULTS };
