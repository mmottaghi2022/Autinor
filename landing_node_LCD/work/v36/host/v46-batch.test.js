/*
 *  v46-batch.test.js -- the V4.6 BROADCAST batch engine (tools/v46-batch.js) on a mocked SLCAN bus:
 *  N mock nodes implement the firmware V4.6 rules (SID trio, TARGET_SID, BEGIN2, DATA + ACK every 64,
 *  END2, APPLY, OP_BATCH answered in the node's slot (SID-1)*3 ms).
 *
 *      node work/v36/host/v46-batch.test.js
 */
'use strict';
const U = require('../../../tools/uid-core.js');
const C = require('../../../tools/v44-core.js');
const K = require('../../../tools/v46-core.js');
const B = require('../../../tools/v46-batch.js');

let pass = 0, fail = 0; const fails = [];
function ok(name, cond, detail) { if (cond) pass++; else { fail++; fails.push(name + (detail ? '   [' + detail + ']' : '')); } }

function tagLE(tag) { return [tag & 0xFF, (tag >>> 8) & 0xFF, (tag >>> 16) & 0xFF, (tag >>> 24) & 0xFF]; }

/* one mock STM32 node: implements the firmware V4.6 answers (proto.c) */
function mkMock(uidHex, sid) {
  const uid = K.uid12(uidHex), tag = U.tagOf(uid) >>> 0;
  const m = { uidHex, uid, tag, sid, sidSet: false, stage: 0, stageAt: 0, session: 0, gen: 0,
              upload: false, uploaded: 0, ackCount: 0, att: 0, applied: false, lastCommit: false,
              dropAck: false, dropEnd2: false, dropBatch: false, nakAt: -1, badCrc: false, sessions: 0,
              woke: false, wakeMisses: 0, minor: 6, sidSilent: false, pingSilent: false, at: 100,
              pending: false, nakBegin2: 0 };
  function slot() { return (m.sid - 1) * K.RESP_SLOT_MS; }
  function same(a, off) { for (let i = 0; i < 6; i++) if (a[off + i] !== m.uid[i]) return false; return true; }
  m.rx = function (f, at, tx, rate) {
    if (m.silent) return;
    const b = f.bytes;
    if (b.length !== 8) return;                             /* proto.c: a 0x2A0 frame with DLC != 8 is dropped */
    if (f.id === K.ID_DISC && b[0] === K.PROG_CHAR && rate !== 500) {   /* V4.5 wake 'P' */
      const t = ((b[1] | (b[2] << 8) | (b[3] << 16) | (b[4] << 24)) >>> 0);
      if (t === 0 || t === m.tag) {
        if (m.wakeMisses > 0) { m.wakeMisses--; return; }               /* the 'P' collided: node stays at 100 */
        m.woke = true; m.at = 500;
        tx.push({ at: at + 1, id: K.ID_DISC, bytes: [K.PROG_CHAR, 0, 0xF4, 0x01, 0, 0, 0, 0] });  /* 'P' answer: 500 */
      }
      return;
    }
    if (f.id === K.ID_DISC && b[0] === K.SID_CHAR) {
      if (m.sidSilent) return;                              /* firmware without the V4.6 SID channel */
      if (rate === 500) return;                             /* field rate only */
      if (b[1] === K.SID_REQ_LO) { m.stage = same(b, 2) ? 1 : 0; m.stageAt = at; }
      else if (b[1] === K.SID_REQ_HI) {
        let okHi = true; for (let i = 0; i < 6; i++) if (b[2 + i] !== m.uid[6 + i]) okHi = false;
        m.stage = (m.stage === 1 && at - m.stageAt <= K.SID_STAGE_LO_HI_MS && okHi) ? 2 : 0; m.stageAt = at;
      } else if (b[1] === K.SID_REQ_SET) {
        if (m.stage === 2 && at - m.stageAt <= K.SID_STAGE_HI_SET_MS) {
          const sid = b[2] | (b[3] << 8);
          if (sid === 0) { m.sidSet = false; }
          else if (sid <= K.BATCH_MAX_NODES) {
            m.sid = sid; m.sidSet = true;
            tx.push({ at: at + 1, id: K.ID_DISC, bytes: [K.SID_CHAR, K.SID_ANS, sid & 0xFF, sid >> 8, uid[0], uid[1], uid[2], uid[3]] });
          }
        }
        m.stage = 0;
      }
      return;
    }
    if (f.id !== K.ID_UP) return;
    const op = b[0];
    if (op === 0x01) {                                      /* OP_PING: targeted by tag, IDENT answer (status 2) */
      if (m.pingSilent || m.at !== rate) return;            /* a node only hears frames at its own rate */
      const t = ((b[1] | (b[2] << 8) | (b[3] << 16) | (b[4] << 24)) >>> 0);
      /* firmware send_frame(2, 0, ident): d0 status 2, d1 detail 0, d2 model 1, d3 APP_VERSION_MINOR */
      if (t === 0 || t === m.tag) tx.push({ at: at + 1, id: K.ID_DOWN, bytes: [2, 0, 1, m.minor, 3, 0, 0, 0] });
      return;
    }
    if (op === K.OP_TARGET_SID) {
      const sid = b[1] | (b[2] << 8), ses = b[3] & 0x7F, gen = b[4] | (b[5] << 8);
      if (!m.sidSet || m.sid !== sid) return;               /* not addressed: silent */
      if (rate !== 500) { tx.push({ at: at + 1, id: K.ID_DOWN, bytes: [0x8B, 4, op, 0].concat(tagLE(tag)) }); return; }
      if (m.gen !== 0 && gen <= m.gen) { tx.push({ at: at + 1, id: K.ID_DOWN, bytes: [0x8B, 3, op, 0].concat(tagLE(tag)) }); return; }
      m.gen = gen; m.session = ses; m.sessions++;
      tx.push({ at: at + 1, id: K.ID_DOWN, bytes: [0x8B, 0, op, 0].concat(tagLE(tag)) });
      return;
    }
    if (op === C.OP.BEGIN2) {
      if (!m.session) return;
      if (m.nakBegin2) {                                  /* refuse the attempt (e.g. 14 = stale attempt id) */
        tx.push({ at: at + slot() + 1, id: K.ID_DOWN, bytes: [1, m.nakBegin2, op, 0].concat(tagLE(tag)) });
        return;
      }
      /* firmware: BEGIN2 only sets s_pendOn - the upload (STORE_Begin) opens on the FIRST DATA frame,
         so STORE_UploadOpen() is still false right after BEGIN2 (an OP_BATCH PROGRESS here = 0xFF) */
      m.pending = true; m.upload = false; m.uploaded = 0; m.ackCount = 0; m.att = b[6] | (b[7] << 8); m.lastCommit = false;
      m.objLen = ((b[2] | (b[3] << 8) | (b[4] << 16) | (b[5] << 24)) >>> 0);
      tx.push({ at: at + 1, id: K.ID_DOWN, bytes: [0, 0, op, 0].concat(tagLE(tag)) });   /* slotted since Phase A */
      return;
    }
    if (op === C.OP.DATA) {
      if (!m.session) return;
      if (m.pending) { m.pending = false; m.upload = true; m.uploaded = 0; m.ackCount = 0; }
      if (!m.upload) { tx.push({ at: at + slot() + 1, id: K.ID_DOWN, bytes: [1, 7, op, 0].concat(tagLE(tag)) }); return; }
      const want = (m.uploaded / 6) & 0xFF;
      if (b[1] !== want) { tx.push({ at: at + slot() + 1, id: K.ID_DOWN, bytes: [1, 7, op, 0].concat(tagLE(tag)) }); return; }
      m.uploaded += 6; m.ackCount++;
      if (m.nakAt >= 0 && m.ackCount === m.nakAt) {
        tx.push({ at: at + slot() + 1, id: K.ID_DOWN, bytes: [1, 5, op, 0].concat(tagLE(tag)) }); return;
      }
      if (m.ackCount % 64 === 0 && !m.dropAck) {
        /* V5.0 (minor 0): d3 carries the HIGH BYTE of the accepted-frame count (proto.c ack_for_data), so
           the count is 16 bits. A V4.6 node (minor 6) puts floor_base - 0 here - in d3. */
        const cnt = m.uploaded / 6;
        const hi = (m.minor === 0) ? ((cnt >> 8) & 0xFF) : 0;
        tx.push({ at: at + slot() + 1, id: K.ID_DOWN, bytes: [0, cnt & 0xFF, op, hi].concat(tagLE(tag)) });
      }
      return;
    }
    if (op === C.OP.END2) {
      if (!m.session || !m.upload) return;
      m.upload = false;
      const good = !m.badCrc;
      if (good) m.lastCommit = true;                      /* firmware s_lastCommit -> STATUS 3 */
      if (!m.dropEnd2) {
        tx.push({ at: at + slot() + 1, id: K.ID_DOWN,
                  bytes: [good ? 7 : 8, m.att & 0xFF, (m.att >> 8) & 0xFF, good ? 0 : 5].concat(tagLE(tag)) });
      }
      return;
    }
    if (op === C.OP.APPLY) {
      if (!m.session || b[7] !== m.session) return;
      m.applied = true; m.session = 0; m.sidSet = false;   /* firmware: sid_clear() on APPLY */
      tx.push({ at: at + 1, id: K.ID_DOWN, bytes: [0, 0, op, 0].concat(tagLE(tag)) });
      return;
    }
    if (op === K.OP_BATCH) {
      if (!m.sidSet || rate !== 500 || m.at !== 500 || m.dropBatch) return;   /* a node at 100 kbit/s is deaf */
      const bop = b[1], round = b[2], tok = b[3] | (b[4] << 8);
      let st = 0;
      if (bop === K.BATCH_OP.PROGRESS) st = (m.upload && m.objLen) ? Math.floor(m.uploaded * 100 / m.objLen) : K.BATCH_ST.NO_UPLOAD;
      else if (bop === K.BATCH_OP.STATUS) st = m.upload ? 2 : (m.lastCommit ? 3 : (m.session ? 1 : 0));
      tx.push({ at: at + slot() + 1, id: K.ID_DOWN,
                bytes: [K.STS_BATCH, bop, round, m.sid & 0xFF, m.sid >> 8, tok & 0xFF, (tok >> 8) & 0xFF, st] });
      return;
    }
  };
  return m;
}
/* the mocked SLCAN bus: engine <-> N mock nodes, one millisecond per step */
function run(nodesSpec, objects, opts, hook, busLat) {
  const mocks = nodesSpec.map(s => mkMock(s.uidHex, s.sid));
  let att = 100, gen = 0;
  const verdictAtNext = [];
  const spec = { nodes: nodesSpec, ses: 1, objects, opts,
    nextAttempt: () => { verdictAtNext.push(eng ? eng.state().verdictNow : null); return ++att; },
    nextGen: () => ++gen };
  /* the uploader's bumpGen: gen + step, 1..65535 (V3.6's exponential probe of the generation window);
     opts.__noBumpGen lets a test drive an engine without it */
  if (!(opts && opts.__noBumpGen)) spec.bumpGen = (step) => { gen += step; while (gen > 65535) gen -= 65535; return gen; };
  const eng = B.create(spec);
  const log = { frames: [], dataAt: [], windows: [], batchAt: [] };
  const txq = [];
  let now = 0;
  while (!eng.done() && now < 600000) {
    now++;
    for (let i = 0; i < txq.length; ) {
      if (txq[i].at + (busLat || 0) <= now) { const f = txq.splice(i, 1)[0]; eng.frame(f.id, f.bytes); } else i++;
    }
    const out = eng.tick(now);
    const rate = eng.rate();
    for (const f of out) {
      if (f.bytes[0] === C.OP.DATA) log.dataAt.push(now);
      if (f.bytes[0] === K.OP_BATCH) log.batchAt.push(now);
      log.frames.push({ at: now, id: f.id, bytes: f.bytes, label: f.label });
      if (hook) hook(f, now, mocks);
      const copy = { id: f.id, bytes: f.bytes };
      for (const m of mocks) m.rx(copy, now, txq, rate);
    }
  }
  for (const e of eng.events) if (/^silence window /.test(e.msg)) log.windows.push(e);
  return { eng, log, mocks, now, verdictAtNext };
}

/* the DATA frames of one object as they left the host, grouped by the BEGIN2 that opened it */
function dataGroups(log) {
  const groups = []; let cur = null;
  for (const f of log.frames) {
    if (f.bytes[0] === C.OP.BEGIN2) { cur = []; groups.push(cur); }
    else if (f.bytes[0] === C.OP.DATA && cur) cur.push(f.bytes);
  }
  return groups;
}

const U1 = '112233445566778899AABBCC', U2 = '2233445566778899AABBCCDD', U3 = '33445566778899AABBCCDDEE';
const N3 = [{ uidHex: U1, sid: 1 }, { uidHex: U2, sid: 2 }, { uidHex: U3, sid: 3 }];
const OBJ = [{ kind: 1, data: Buffer.alloc(400, 0xA5) }, { kind: 2, data: Buffer.alloc(30, 0x5A) }];

/* ---------------------------------------------------------------- T1: full broadcast batch -------- */
{
  const r = run(N3, OBJ, {});
  const res = r.eng.result();
  ok('T1 batch completes ok', r.eng.done() && res && res.ok === true, JSON.stringify(res && res.error));
  ok('T1 every node opened a session and applied', r.mocks.every(m => m.sessions === 1 && m.applied === true));
  const g = dataGroups(r.log);
  ok('T1 two BEGIN2 broadcasts (one per object)', g.length === 2);
  let same = true;
  for (let i = 0; i < OBJ.length; i++) {
    const want = C.dataFrames(OBJ[i].data);
    if (!g[i] || g[i].length !== want.length) { same = false; break; }
    for (let k = 0; k < want.length; k++) {
      const wb = C.buildData(want[k].seq, want[k].bytes);
      if (JSON.stringify(g[i][k]) !== JSON.stringify(wb)) { same = false; break; }
    }
  }
  ok('T1 DATA: every frame of every object transmitted exactly once, in order', same,
     'groups ' + g.map(x => x.length).join('+') + ' vs ' + OBJ.map(o => C.dataFrames(o.data).length).join('+'));
  ok('T1 a silence window opened at the 64-frame boundary', r.log.windows.length >= 1, 'windows ' + r.log.windows.length);
  const w = r.log.windows[0];
  const ms = parseInt(/silence window (\d+) ms/.exec(w.msg)[1], 10);
  ok('T1 window for 3 nodes = ceil(2*3 + 3*0.26 + 1)', ms === K.windowMs(3), 'got ' + ms + ' want ' + K.windowMs(3));
  ok('T1 no DATA frame inside the silence window',
     r.log.dataAt.every(t => !(t > w.at && t < w.at + ms)), 'window ' + w.at + '..' + (w.at + ms));
  ok('T1 every node reports END2 ok', res.ok === true && res.nodes.every(n => n.end2 === 'ok'));
}
/* ---------------------------------------------------------------- T1b: V4.7 fast pacing ----------- */
/* The sender (tools\lcd-can-v46-upload.js) asks for ackEvery 192 / every 24 bursts: the node still
   ACKs every 64 frames, the host only stops at every third one and sends a PROGRESS round every
   576 frames instead of every 192.  Every pause costs one dongle round trip (~410 ms measured), so
   the 64-frame gate held a 43 KB pack at 110 s. */
{
  const r = run(N3, OBJ, { ackEvery: 192, every: 24 });
  const res = r.eng.result();
  ok('T1b fast pacing completes ok', r.eng.done() && res && res.ok === true, JSON.stringify(res && res.error));
  const g = dataGroups(r.log);
  ok('T1b every DATA frame still transmitted exactly once',
     g.length === OBJ.length && g.every((grp, i) => grp.length === C.dataFrames(OBJ[i].data).length));
  ok('T1b no silence window before the 192-frame gate (67-frame object)', r.log.windows.length === 0,
     'windows ' + r.log.windows.length);
}
/* ---------------------------------------------------------------- T1c: V5.0 16-bit ACK gate ---------- */
/* A V5.0 node reports the accepted-frame count in 16 bits: d1 = count & 0xFF, d3 = count >> 8
   (proto.c ack_for_data). With opts.ack16 the engine verifies the gate on that count, so 512 / 1024 frames
   are unambiguous; a V4.6 node puts floor_base in d3, which is why ack16 is opt-in. */
{
  const BIG = [{ kind: 1, data: Buffer.alloc(3600, 0x3C) }];            /* 600 frames: crosses a 512 gate */
  const v5 = (f, now, mocks) => { mocks.forEach(m => { m.minor = 0; }); };
  const r = run(N3, BIG, { ackEvery: 512, every: 24, ack16: true }, v5);
  const res = r.eng.result();
  ok('T1c V5: a 512-frame gate is verified on the 16-bit count', r.eng.done() && res && res.ok === true,
     JSON.stringify(res && res.error));
  ok('T1c V5: the silence window names count 512 (not detail 0)',
     r.log.windows.some(x => /count 512/.test(x.msg)),
     r.log.windows.map(x => x.msg).slice(0, 3).join(' | '));
  /* the same bus WITHOUT ack16: the engine still compares the one-byte detail (0 at 256 frames), which is
     the V4.7 defect - it must still complete, so an old node is not broken by the new option */
  const r46 = run(N3, OBJ, { ackEvery: 192, every: 24 });
  ok('T1c V4.6 path unchanged without ack16', r46.eng.done() && r46.eng.result().ok === true);
}

/* ---------------------------------------------------------------- T2: NAK stops the batch -------- */
{
  const r = run(N3, OBJ, {}, (f, now, mocks) => { mocks[1].nakAt = 5; });
  ok('T2 a DATA NAK fails the batch', r.eng.done() && r.eng.result().ok === false);
  ok('T2 the failing node is named', r.eng.result().error.indexOf(U2) >= 0, r.eng.result().error);
  const g = dataGroups(r.log);
  ok('T2 no DATA retransmission loop after the NAK', g.length === 1 && g[0].length <= 24, 'sent ' + g[0].length);
}

/* ---------------------------------------------------------------- T3: missing ACK reconciled ------ */
{
  const r = run(N3, OBJ, {}, (f, now, mocks) => { mocks[2].dropAck = true; });
  ok('T3 a lost DATA ACK does not fail the batch', r.eng.done() && r.eng.result().ok === true, r.eng.result().error);
  ok('T3 the host reconciles with OP_BATCH PROGRESS',
     r.eng.events.some(e => /reconcile/.test(e.msg)), r.eng.events.map(e => e.msg).filter(m => /ACK/.test(m)).join(' | '));
}

/* ---------------------------------------------------------------- T4: missing END2 reconciled ---- */
{
  const r = run(N3, OBJ, {}, (f, now, mocks) => { mocks[1].dropEnd2 = true; });
  ok('T4 a lost END2 answer is reconciled by OP_BATCH STATUS', r.eng.done() && r.eng.result().ok === true, r.eng.result().error);
  ok('T4 STATUS round was used', r.eng.events.some(e => /OP_BATCH STATUS/.test(e.msg)),
     r.eng.events.map(e => e.msg).filter(m => /END2/.test(m)).join(' | '));
}

/* ---------------------------------------------------------------- T5: one node fails its CRC --- */
{
  const r = run(N3, OBJ, {}, (f, now, mocks) => { mocks[2].badCrc = true; });
  ok('T5 an END2 failure fails the batch', r.eng.done() && r.eng.result().ok === false);
  ok('T5 the node is named', r.eng.result().error.indexOf(U3) >= 0, r.eng.result().error);
}

/* ---------------------------------------------------------------- T6: a node stops answering --- */
{
  const r = run(N3, OBJ, {}, (f, now, mocks) => { mocks[1].dropBatch = true; });
  ok('T6 a node that never answers OP_BATCH fails the batch', r.eng.done() && r.eng.result().ok === false);
  ok('T6 the missing node is named', r.eng.result().error.indexOf(U2) >= 0, r.eng.result().error);
}

/* ---------------------------------------------------------------- T7: a node never takes a SID -- */
{
  let once7 = false;
  const r = run(N3, OBJ, {}, (f, now, mocks) => { if (!once7) { once7 = true; mocks[1].silent = true; } });
  ok('T7 silent node: batch fails, no data sent', r.eng.done() && r.eng.result().ok === false && r.log.dataAt.length === 0);
  const cl = r.eng.cleanup();
  ok('T7 cleanup clears the SIDs that were assigned (node 1 only)', cl.length === 3 && cl.every(f => f.id === K.ID_DISC));
  ok('T7 cleanup ends with SID_SET 0', (cl[2].bytes[2] | (cl[2].bytes[3] << 8)) === 0);
}

/* ---------------------------------------------------------------- T8: validation of the inputs --- */
{
  let threw = false;
  try { B.create({ nodes: [{ uidHex: 'AABBCCDDEEFF001122334455', sid: 1 }, { uidHex: 'AABBCCDDEEFF001122334456', sid: 2 }],
                   objects: OBJ, ses: 1, nextAttempt: () => 1, nextGen: () => 1 }); } catch (e) { threw = /uid\[0\.\.3\]/.test(e.message); }
  ok('T8 two UIDs that share uid[0..3] are refused (answers carry the tag only)', threw);
  threw = false;
  try { B.create({ nodes: [{ uidHex: U1, sid: 1 }, { uidHex: U2, sid: 1 }], objects: OBJ, ses: 1,
                   nextAttempt: () => 1, nextGen: () => 1 }); } catch (e) { threw = /SID 1 used twice/.test(e.message); }
  ok('T8 a duplicate SID is refused', threw);
  threw = false;
  try { B.create({ nodes: N3, objects: OBJ, ses: 1, nextAttempt: () => 1, nextGen: () => 1 }); } catch (e) { threw = /SID 1 used twice/.test(e.message); }
  ok('T8 the 3-node fixture itself is valid (N3 has SIDs 1,2,3)', threw === false);
}
/* ---------------------------------------------------------------- T9: 64 nodes (the maximum) ---- */
{
  const nodes = [];
  for (let i = 0; i < 64; i++) {
    const head = (0x10000000 + i * 0x01010101).toString(16).toUpperCase().padStart(8, '0').slice(-8);
    nodes.push({ uidHex: head + 'A1B2C3D4E5F60718', sid: i + 1 });
  }
  const obj = [{ kind: 1, data: Buffer.alloc(420, 0x3C) }];        /* 70 frames -> one 64-frame window */
  const r = run(nodes, obj, {});
  const res = r.eng.result();
  ok('T9 64 nodes: batch completes ok', r.eng.done() && res && res.ok === true, JSON.stringify(res && res.error));
  ok('T9 64 nodes: 70 DATA frames, one broadcast each', dataGroups(r.log)[0].length === 70);
  ok('T9 64 nodes: window = ceil(63*3 + 0.78 + 1) = 191 ms', r.eng.state().windowMs === K.windowMs(64) && K.windowMs(64) === 191,
     'state ' + r.eng.state().windowMs + ' K ' + K.windowMs(64));
  ok('T9 64 nodes: every node committed', res.ok === true && res.nodes.length === 64 && res.nodes.every(n => n.end2 === 'ok'));
  const w = r.log.windows[0];
  ok('T9 no DATA inside the 64-node window', r.log.dataAt.every(t => !(t > w.at && t < w.at + 191)), 'w ' + w.at);
}
/* ---------------------------------------------------------------- T10: the cadence is unchanged --- */
{
  const r = run(N3, [{ kind: 1, data: Buffer.alloc(24 * 6 * 2, 1) }], {});     /* 48 frames = 2 bursts */
  const at = r.log.dataAt;
  ok('T10 first burst is 24 frames at the same ms', at.filter(t => t === at[0]).length === 24);
  ok('T10 the second burst follows after the 15 ms settle', at.filter(t => t > at[0]).every(t => t === at[0] + 15),
     'first ' + at[0] + ' next ' + at.filter(t => t > at[0])[0]);
}

/* ---------------------------------------------------------------- T11: wake-check at 500 kbit/s --- */
{
  const r = run(N3, OBJ, {});
  const evs = r.eng.events.map(e => e.msg);
  const iPing = evs.findIndex(m => /^OP_BATCH PING /.test(m));
  const iTgt = evs.findIndex(m => /^TARGET_SID -> /.test(m));
  ok('T11 an OP_BATCH PING round (wake-check) precedes the first TARGET_SID', iPing >= 0 && iTgt > iPing,
     'ping ' + iPing + ' target ' + iTgt);
  const fr = r.log.frames;
  const iFp = fr.findIndex(f => f.bytes[0] === K.OP_BATCH && f.bytes[1] === K.BATCH_OP.PING);
  const iFt = fr.findIndex(f => f.bytes[0] === K.OP_TARGET_SID);
  ok('T11 the PING frame is transmitted before the first TARGET_SID frame', iFp >= 0 && iFt > iFp,
     'ping frame ' + iFp + ' target frame ' + iFt);
  ok('T11 the wake-check is answered by every node (event names all nodes)',
     evs.some(m => /every node answers OP_BATCH at 500 kbit\/s/.test(m)));
  /* a node that did not follow the 'P' wake (still at 100 kbit/s: deaf to everything at 500) */
  const r2 = run(N3, OBJ, {}, (f, now, mocks) => { mocks[1].dropBatch = true; mocks[1].pingSilent = true; });
  const e2 = r2.eng.result().error || '';
  ok('T11 a node still at 100 kbit/s is caught by the wake-check and named',
     r2.eng.result().ok === false && /not on the 500 kbit\/s programming bus/.test(e2) && e2.indexOf(U2) >= 0, e2);
  ok('T11 no TARGET_SID was sent when the wake-check fails',
     !r2.log.frames.some(f => f.bytes[0] === K.OP_TARGET_SID));
  ok('T11 the SID attempt counter starts at 1', /\(attempt 1\/3\)/.test(evs[0] || ''), evs[0]);
  ok('T11 every node answers the wake P (3 wake answers logged)',
     evs.filter(m => /^WAKE answer/.test(m)).length === 3, evs.filter(m => /^WAKE/.test(m)).join(' | '));
  ok('T11 all three nodes followed the wake', r.mocks.every(m => m.woke === true));
}

/* ---------------------------------------------------------------- T12: a lost wake is repaired ----- */
{
  let once12 = false;
  const r = run(N3, OBJ, {}, (f, now, mocks) => { if (!once12) { once12 = true; mocks[1].wakeMisses = 1; } });
  const res = r.eng.result();
  const evs = r.eng.events.map(e => e.msg);
  ok('T12 a node whose wake request was lost still completes the batch',
     r.eng.done() && res && res.ok === true, JSON.stringify(res && res.error));
  /* 2026-12-22: a partially woken bus is MIXED (a node still at 100 error-flags every 500 kbit/s frame),
     so the engine no longer blindly re-requests one node: it settles (33 s, bus silent, the programming
     window expires), then repeats the WHOLE wake burst.  The single-node rewake is only the last resort. */
  /* V4.6i: with more than one node the burst is ONE broadcast 'P' (tag 0), so the event says
     "broadcast to N node(s) at 100 kbit/s" instead of "N 'P' request(s)" - count either wording. */
  ok('T12 the engine settled for the programming window and repeated the whole wake burst',
     evs.some(m => /bus is MIXED/.test(m)) && evs.filter(m => /at 100 kbit\/s/.test(m) && /^WAKE: /.test(m)).length >= 2,
     evs.filter(m => /MIXED|^WAKE: /.test(m)).join(' | '));
  ok('T12 the wake-check was repeated after the rewake',
     evs.filter(m => /^OP_BATCH PING .*\(wake-check\)/.test(m)).length >= 2,
     evs.filter(m => /wake-check/.test(m)).join(' | '));
  ok('T12 the repeated burst was sent at 100 kbit/s (the settle phase)',
     r.log.frames.some(f => f.bytes[0] === K.PROG_CHAR && f.label.indexOf('WAKE ') === 0));
  ok('T12 the node that missed the first wake answered the second one', r.mocks[1].woke === true);
  /* a node that never wakes: the batch refuses to start, names the node, sends no DATA */
  let once12b = false;
  const r2 = run(N3, OBJ, {}, (f, now, mocks) => { if (!once12b) { once12b = true; mocks[1].wakeMisses = 9; } });
  const e2 = r2.eng.result().error || '';
  ok('T12 a node that never wakes stops the batch before any DATA',
     r2.eng.result().ok === false && r2.log.dataAt.length === 0 && e2.indexOf(U2) >= 0, e2);
}

/* ---------------------------------------------------------------- T13: no SID_ACK -> PING probe ---- */
{
  /* a node that ignores the 'S' trio (firmware without the SID channel) but answers PING with its IDENT */
  let once13 = false;
  const r = run(N3, OBJ, {}, (f, now, mocks) => {
    if (!once13) { once13 = true; mocks[0].sidSilent = true; mocks[0].minor = 5; }
  });
  const e = r.eng.result().error || '';
  const evs = r.eng.events.map(x => x.msg);
  ok('T13 no SID_ACK -> the engine PINGs the node before failing',
     evs.some(m => /no answer from .* - PING at 100 kbit\/s/.test(m)), evs.filter(m => /^SID:/.test(m)).join(' | '));
  ok('T13 the failure carries the firmware minor from the IDENT answer (V4.5 = 5)',
     /IDENT minor 5/.test(e) && e.indexOf(U1) >= 0, e);
  ok('T13 the probe PING is an 8-byte 0x2A0 frame with the node tag',
     r.log.frames.some(f => f.id === K.ID_UP && f.bytes[0] === 0x01 && f.bytes.length === 8));
  ok('T13 the probe runs at 100 kbit/s (no rate switch to 500 for a failed batch)',
     evs.some(m => /^FAILED/.test(m)) && !r.log.frames.some(f => f.bytes[0] === K.OP_TARGET_SID));
  /* a node that answers neither the trio nor the PING: it is not at 100 kbit/s at all */
  let once13b = false;
  const r2 = run(N3, OBJ, {}, (f, now, mocks) => {
    if (!once13b) { once13b = true; mocks[0].sidSilent = true; mocks[0].pingSilent = true; }
  });
  const e2 = r2.eng.result().error || '';
  ok('T13 a node that answers neither says it is not at the field rate',
     /no PING answer at 100 kbit\/s either/.test(e2) && e2.indexOf(U1) >= 0, e2);
}

/* ---------------------------------------------------------------- T14: at 500 but OP_BATCH ignored -- */
/* A node that answers the V4.4-style targeted PING at 500 kbit/s is provably ON the programming bus, so
   a silent OP_BATCH is not a wake problem - re-waking it (a 100 kbit/s 'P') would be error-flagged by that
   very node and take the bus down.  The engine names it instead. */
{
  let once14 = false;
  const r = run(N3, OBJ, {}, (f, now, mocks) => { if (!once14) { once14 = true; mocks[1].dropBatch = true; } });
  const e = r.eng.result().error || '';
  const evs = r.eng.events.map(x => x.msg);
  ok('T14 a node that answers PING at 500 but not OP_BATCH is named as such',
     r.eng.result().ok === false && /do not answer OP_BATCH/.test(e) && e.indexOf(U2) >= 0, e);
  ok('T14 the PING probe ran before any rewake', evs.some(m => /^PING at 500 kbit\/s -> /.test(m)) &&
     !evs.some(m => /^REWAKE -> /.test(m)), evs.filter(m => /^PING at 500|^REWAKE/.test(m)).join(' | '));
  ok('T14 the probe result says PING was answered', evs.some(m => /ANSWERS/.test(m)),
     evs.filter(m => /^PING at 500 kbit\/s:/.test(m)).join(' | '));
  ok('T14 no DATA was sent and no 100 kbit/s rewake frame went out', r.log.dataAt.length === 0 &&
     !r.log.frames.some(f => f.bytes[0] === K.PROG_CHAR && /\(again\)/.test(f.label)));
}

/* ---------------------------------------------------------------- T15: BEGIN2 answer, no 'open' round -- */
/* The firmware opens the upload (STORE_Begin) on the FIRST DATA frame, not in BEGIN2 - so an OP_BATCH
   PROGRESS round right after BEGIN2 answers 0xFF "no upload" on a perfectly good BEGIN2 (measured:
   batch 20261222T094856).  The engine now waits for the (slotted) BEGIN2 ACK of every node and streams. */
{
  const r = run(N3, OBJ, {});
  const evs = r.eng.events.map(x => x.msg);
  ok('T15 no OP_BATCH "open" round is sent after BEGIN2', !evs.some(m => /\(open\)/.test(m)),
     evs.filter(m => /BEGIN2|open/.test(m)).slice(0, 4).join(' | '));
  ok('T15 the batch completes without it', r.eng.result() && r.eng.result().ok === true, r.eng.result() && r.eng.result().error);
  ok('T15 the DATA stream starts after the BEGIN2 ACKs', r.log.dataAt.length > 0);

  /* a node that refuses the attempt (NAK 14) stops the batch before any DATA, with the code named */
  let once15 = false;
  const r2 = run(N3, OBJ, {}, (f, now, mocks) => { if (!once15) { once15 = true; mocks[1].nakBegin2 = 14; } });
  const e2 = r2.eng.result().error || '';
  ok('T15 a BEGIN2 NAK fails the batch before any DATA and names the node and code',
     r2.eng.result().ok === false && r2.log.dataAt.length === 0 &&
     /BEGIN2 refused by /.test(e2) && e2.indexOf(U2) >= 0 && /NAK 14/.test(e2), e2);
}

/* ---------------------------------------------------------------- T16: attempt verdict for the counter */
/* The attempt-id counter is fail-closed: it stays 'allocating' until the attempt has a VERDICT from the
   node.  Only then may the uploader call A.finish() (state back to idle) - otherwise the next run is
   refused with "attempt counter status allocating". */
{
  const rOk = run(N3, OBJ, {});
  ok('T16 a committed batch has an attempt verdict', rOk.eng.state().attemptVerdict === true);
  let once16a = false;
  const rNak = run(N3, OBJ, {}, (f, now, mocks) => { if (!once16a) { once16a = true; mocks[0].nakBegin2 = 14; } });
  ok('T16 a BEGIN2 NAK is a verdict (the counter can return to idle)', rNak.eng.state().attemptVerdict === true);
  let once16b = false;
  const rEnd = run(N3, OBJ, {}, (f, now, mocks) => { if (!once16b) { once16b = true; mocks[2].badCrc = true; } });
  ok('T16 an END2 failure is a verdict', rEnd.eng.state().attemptVerdict === true);
  let once16c = false;
  const rNo = run(N3, OBJ, {}, (f, now, mocks) => { if (!once16c) { once16c = true; mocks[1].dropBatch = true; mocks[1].pingSilent = true; } });
  ok('T16 a batch that dies without a node verdict is NOT a verdict (counter stays allocating)',
     rNo.eng.state().attemptVerdict === false, String(rNo.eng.result().error));
}

/* ---------------------------------------------------------------- T17: the SLCAN bridge's round trip --- */
/* The dongle carries an answer to the host tens or hundreds of milliseconds after the node put it on the
   wire (measured 60-460 ms on this bench; 217 ms in the run of 2026-12-22: PING sent at 1413 ms, answered
   at 1630 ms).  windowMs() is the CAN slot only, so with 120 ms per OP_BATCH round every answer arrived
   after the next round was already current and was rejected as stale - the batch reported "no OP_BATCH
   answer" from a node that HAD answered.  setLatency() adds the measured round trip to the window. */
{
  const lat = 217;
  const r0 = run(N3, OBJ, {}, null, lat);
  ok('T17 a 217 ms bridge round trip fails the batch when the window has no latency',
     r0.eng.result().ok === false && /OP_BATCH/.test(r0.eng.result().error || ''), String(r0.eng.result().error));
  const r1 = run(N3, OBJ, { latencyMs: lat * 2 }, null, lat);
  ok('T17 the same bus commits when the window carries the round trip',
     r1.eng.result().ok === true, String(r1.eng.result().error));
  const eng = B.create({ nodes: N3, ses: 1, objects: OBJ, opts: {}, nextAttempt: () => 1, nextGen: () => 1 });
  const w0 = eng.state().windowMs;
  ok('T17 setLatency widens the window by exactly the round trip',
     eng.setLatency(400) === w0 + 400 && eng.state().windowMs === w0 + 400, w0 + ' -> ' + eng.state().windowMs);
  ok('T17 setLatency ignores a negative or junk value', eng.setLatency(-5) === w0 && eng.setLatency(undefined) === w0);
}

/* ------------------------------------------------ T18: the node's generation is ahead of the counter --- */
/* gen.h: "newer" is ((n - stored) & 0xFFFF) in 1..32767, so a node whose persisted generation is AHEAD of
   this host's counter file refuses every value below it with SES_STALE_GEN (the counter was reset, or the
   node was last written by another host).  V3.6 probes upward (n = base+1, +2, +4 ...); V4.6 did not and
   TARGET_SID failed on the bench (2026-12-22, gen 1019 -> SES 3) after everything before it had worked. */
{
  let once18 = false;
  const r = run(N3, OBJ, {}, (f, now, mocks) => { if (!once18) { once18 = true; mocks[0].gen = 400; } });
  ok('T18 a node whose persisted generation is ahead of the host counter is recovered by the probe',
     r.eng.result().ok === true, String(r.eng.result().error));
  ok('T18 the probe is reported as SES_STALE_GEN', r.eng.events.some(e => /SES_STALE_GEN/.test(e.msg)));
  const r2 = run(N3, OBJ, {}, (f, now, mocks) => { mocks.forEach(m => { m.gen = 30000; }); });
  ok('T18 three nodes 30000 ahead are recovered too', r2.eng.result().ok === true, String(r2.eng.result().error));
  let once18b = false;
  const r3 = run(N3, OBJ, { __noBumpGen: true }, (f, now, mocks) => { if (!once18b) { once18b = true; mocks[0].gen = 400; } });
  ok('T18 without bumpGen the refusal is still a hard failure (the callback is the switch)',
     r3.eng.result().ok === false && /session refused by /.test(r3.eng.result().error || '') &&
     /SES 3/.test(r3.eng.result().error || ''), String(r3.eng.result().error));
}

/* ------------------------------------------------ T19: one attempt id per object, verdict visible --- */
/* The attempt-id counter is fail-closed and holds ONE id at a time (v44-attempt.js: allocate needs
   state=idle), while the engine asks for a fresh id per object.  So when it asks for object N+1's id the
   verdict of object N must already be visible (state().verdictNow), or the transport cannot close it:
   bench 2026-12-22 - object 1 committed with att 64, object 2 got "attempt counter refused: allocating",
   was sent with att=1 and the node refused it NAK 14 (s_attHigh = 64). */
{
  const r = run(N3, OBJ, {});
  ok('T19 the engine asks for one attempt id per object', r.verdictAtNext.length === OBJ.length,
     JSON.stringify(r.verdictAtNext));
  ok('T19 the first object has no prior verdict, every later one does',
     r.verdictAtNext[0] === false && r.verdictAtNext.slice(1).every(v => v === true),
     JSON.stringify(r.verdictAtNext));
  ok('T19 all objects carry different attempt ids',
     r.log.frames.filter(f => f.bytes[0] === C.OP.BEGIN2).map(f => f.bytes[6] | (f.bytes[7] << 8))
       .every((v, i, a) => i === 0 || v !== a[i - 1]));
  ok('T19 the batch still commits every object', r.eng.result().ok === true, String(r.eng.result().error));
}

console.log('  ' + pass + ' passed, ' + fail + ' failed');
for (const f of fails) console.log('  FAIL: ' + f);
console.log(fail ? ('RESULT: ' + fail + ' FAILED') : 'RESULT: all pass');
process.exit(fail ? 1 : 0);



