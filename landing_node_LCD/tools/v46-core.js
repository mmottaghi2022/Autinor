/*
 *  v46-core.js -- V4.6 multi-node broadcast primitives: frame builders, response parsers, the response
 *  window formula.  Pure functions only (no socket, no timer) so every rule is testable offline:
 *
 *      node work/v36/host/v46-core.test.js
 *
 *  Wire contract, taken from firmware_4/app/proto.h + proto.c (V4.6) - do not change one without the other:
 *
 *    'S' channel on 0x7E0 (FIELD rate only, firmware: ICAN_Rate() != 500):
 *      SID_LO   ['S'(0x53), 0x01, uid[0..5]]
 *      SID_HI   ['S', 0x02, uid[6..11]]
 *      SID_SET  ['S', 0x03, sidLo, sidHi, 0, 0, 0, 0]          sid 0 = clear, no answer
 *      SID_ACK  ['S', 0x83, sidLo, sidHi, uid[0..3]]            answer, once, only from the UID owner
 *      (firmware stage timing: LO -> HI within 200 ms, HI -> SET within 500 ms)
 *
 *    'P' wake on 0x7E0 (V4.5, unchanged): ['P'(0x50), tag LE 4 bytes, 0, 0, 0]
 *      answer ['P', 0, rateLo, rateHi, 0, 0, 0, 0]   (carries no tag: counted, not attributed)
 *
 *    OP_TARGET_SID 0x10 (500 kbit/s only): [0x10, sidLo, sidHi, ses | op<<7, genLo, genHi, 0]
 *      answer 0x8B, detail SES_* (ACCEPT 0, STALE_GEN 3, NET 4, BAD_ID 5, GEN_FAIL 6), identity block
 *      d2 = 0x10, d3 = floor, d4..d7 = uid tag  -> attributable to the node by its tag
 *
 *    OP_BATCH 0x11 (500 kbit/s only, node with a SID):
 *      request [0x11, op, round, tokenLo, tokenHi, 0, 0, 0]
 *      answer  STS_BATCH 9: [9, op, round, sidLo, sidHi, tokenLo, tokenHi, st]
 *      st: PING 0; PROGRESS percent 0..100 or 0xFF = no upload open; STATUS 0 idle, 1 session open,
 *          2 uploading, 3 committed, 4 error
 *
 *    BEGIN2 0x08 / DATA 0x03 / END2 0x0E / APPLY 0x05 are the V4.4 frames, unchanged (tools/v44-core.js).
 *    Answers: ACK/NAK identity block d2 = op, d3 = floor, d4..d7 = tag; END2 result status 7/8 with
 *    attempt id (d1/d2), code (d3) and tag (d4..d7); PROGRESS status 5/6.
 */
'use strict';

const C = require('./v44-core.js');
const U = require('./uid-core.js');

const SID_CHAR = 0x53;             /* 'S'  */
const SID_REQ_LO = 0x01, SID_REQ_HI = 0x02, SID_REQ_SET = 0x03, SID_ANS = 0x83;
const PROG_CHAR = 0x50;            /* 'P'  */
const ID_DISC = 0x7E0;
const ID_UP = 0x2A0, ID_DOWN = 0x2A1;

const OP_TARGET_SID = 0x10, OP_BATCH = 0x11;
const STS_BATCH = 9;
const BATCH_OP = { PING: 1, PROGRESS: 2, STATUS: 3 };
const BATCH_ST = { IDLE: 0, SESSION: 1, UPLOADING: 2, COMMITTED: 3, ERROR: 4, NO_UPLOAD: 0xFF };

const BATCH_MAX_NODES = 64;        /* SIDs 1..64, firmware BATCH_MAX_NODES */
const RESP_SLOT_MS = 3;            /* firmware RESP_SLOT_MS: delay = (SID-1) * this */
const RESP_PER_NODE = 3;           /* firmware RSP_N: ACK, NAK/END2, batch answer   */
const FRAME_MS = 0.26;             /* one 8-byte frame at 500 kbit/s                */
const WINDOW_GUARD_MS = 1;         /* default server guard                          */

const SID_STAGE_LO_HI_MS = 200;    /* firmware: SID_HI must follow SID_LO within 200 ms */
const SID_STAGE_HI_SET_MS = 500;   /* firmware: SID_SET must follow SID_HI within 500 ms */

function uid12(text) {
  const p = U.parseUid24(text);
  if (!p.ok) throw new Error('uid: ' + p.error);
  return p.bytes;
}

/* ---------------------------------------------------------------- builders ------------------------- */

function buildSidLo(u) {
  if (!u || u.length !== 12) throw new Error('SID_LO: 12 UID bytes');
  return [SID_CHAR, SID_REQ_LO, u[0], u[1], u[2], u[3], u[4], u[5]];
}
function buildSidHi(u) {
  if (!u || u.length !== 12) throw new Error('SID_HI: 12 UID bytes');
  return [SID_CHAR, SID_REQ_HI, u[6], u[7], u[8], u[9], u[10], u[11]];
}
function buildSidSet(sid) {
  if (!Number.isInteger(sid) || sid < 0 || sid > BATCH_MAX_NODES) throw new Error('SID_SET: sid 0..' + BATCH_MAX_NODES);
  return [SID_CHAR, SID_REQ_SET, sid & 0xFF, (sid >> 8) & 0xFF, 0, 0, 0, 0];
}
/** 'P' wake (V4.5): d1..d4 = uid[0..3] tag LE. */
function buildWake(tag) {
  return [PROG_CHAR, tag & 0xFF, (tag >>> 8) & 0xFF, (tag >>> 16) & 0xFF, (tag >>> 24) & 0xFF, 0, 0, 0];
}
/** OP_TARGET_SID 0x10: SID, session id | op<<7, generation.  ALWAYS 8 bytes: proto.c rejects any
 *  0x2A0 frame whose DLC is not 8 before it reads a single payload byte (proto.c PROTO_OnFrame). */
function buildTargetSid(sid, ses, gen, op) {
  if (!Number.isInteger(sid) || sid < 1 || sid > BATCH_MAX_NODES) throw new Error('TARGET_SID: sid 1..' + BATCH_MAX_NODES);
  if (!Number.isInteger(ses) || ses < 1 || ses > 127) throw new Error('TARGET_SID: session id 1..127');
  if (!Number.isInteger(gen) || gen < 1 || gen > 0xFFFF) throw new Error('TARGET_SID: generation 1..65535');
  return [OP_TARGET_SID, sid & 0xFF, (sid >> 8) & 0xFF, ((ses & 0x7F) | ((op ? 1 : 0) << 7)) & 0xFF,
          gen & 0xFF, (gen >> 8) & 0xFF, 0, 0];
}
/** Targeted PING (the V4.4/V4.5 presence test, unchanged): 0x2A0 op 0x01 + uid[0..3] tag, LE.
 *  It is also the RATE-SENSITIVE probe of the transport: a node answers it at whatever rate it is
 *  listening on and stays silent at any other, so one PING after an open says whether the dongle
 *  really took the rate that was asked for (work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md §8) and
 *  whether a node is on the programming bus (v46-batch.js pingprobe). */
function buildPing(tag) {
  return [0x01, tag & 0xFF, (tag >>> 8) & 0xFF, (tag >>> 16) & 0xFF, (tag >>> 24) & 0xFF, 0, 0, 0];
}
/** OP_BATCH 0x11: op, round, 16-bit token. */
function buildBatch(op, round, token) {
  if (!Number.isInteger(round) || round < 1 || round > 255) throw new Error('OP_BATCH: round 1..255');
  return [OP_BATCH, op & 0xFF, round & 0xFF, token & 0xFF, (token >>> 8) & 0xFF, 0, 0, 0];
}

/* ---------------------------------------------------------------- parsers -------------------------- */

/** SID_ACK on 0x7E0: ['S', 0x83, sidLo, sidHi, uid0..3]. */
function parseSidAck(b) {
  if (!Array.isArray(b) || b.length !== 8) return { ok: false, error: 'not an 8-byte frame' };
  if (b[0] !== SID_CHAR) return { ok: false, error: 'not an S frame' };
  if (b[1] !== SID_ANS) return { ok: false, error: 'not SID_ACK (d1=' + b[1] + ')' };
  return { ok: true, sid: b[2] | (b[3] << 8), tag: ((b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24)) >>> 0) };
}

/** 'P' answer on 0x7E0: ['P', 0, rateLo, rateHi, ...]. */
function parseWakeAck(b) {
  if (!Array.isArray(b) || b.length !== 8 || b[0] !== PROG_CHAR) return { ok: false };
  if (b[1] !== 0) return { ok: false };
  return { ok: true, rate: b[2] | (b[3] << 8) };
}

/** Session answer 0x8B: detail = SES code, identity block op/floor/tag. */
function parseSessionAnswer(b) {
  if (!Array.isArray(b) || b.length !== 8 || b[0] !== C.STS.SESSION) return { ok: false };
  return { ok: true, detail: b[1], op: b[2], floor: b[3],
           tag: ((b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24)) >>> 0) };
}

/** ACK/NAK (status 0/1) with the V4.3 identity block.
 *  V5.0: a DATA ACK carries the accepted-frame count in 16 bits - d1 = count & 0xFF, d3 = count >> 8
 *  (proto.c ack_for_data). On a V4.6 or older node d3 is floor_base instead, so `count16` is only
 *  meaningful for op DATA on a V5 node; the gate engine uses it only when the caller says so (ack16). */
function parseAckNak(b) {
  if (!Array.isArray(b) || b.length !== 8) return { ok: false };
  if (b[0] !== C.STS.ACK && b[0] !== C.STS.NAK) return { ok: false };
  return { ok: true, ack: b[0] === C.STS.ACK, op: b[2], floor: b[3], detail: b[1],
           count16: (b[2] === C.OP.DATA) ? ((b[1] | (b[3] << 8)) & 0xFFFF) : null,
           tag: ((b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24)) >>> 0) };
}

/** STS_BATCH (9): [9, op, round, sidLo, sidHi, tokenLo, tokenHi, st]. */
function parseBatch(b) {
  if (!Array.isArray(b) || b.length !== 8 || b[0] !== STS_BATCH) return { ok: false };
  return { ok: true, op: b[1], round: b[2], sid: b[3] | (b[4] << 8), token: b[5] | (b[6] << 8), st: b[7] };
}

/* ------------------------------------------------------ response window (server silence) ----------- */

/**
 * How long the server must stay silent after the frame that may trigger answers, for N participating
 * nodes: the last node starts at (N-1) * slotMs, sends up to `perNode` frames, then the guard.
 * Configurable: the firmware numbers (3 ms slot, 3 pending answers, 0.26 ms frame) are the defaults,
 * NOT a guarantee - the caller can widen them without touching the engine.
 */
function windowMs(n, o) {
  const opt = o || {};
  const slot = opt.slotMs === undefined ? RESP_SLOT_MS : opt.slotMs;
  const per = opt.responsesPerNode === undefined ? RESP_PER_NODE : opt.responsesPerNode;
  const frame = opt.frameMs === undefined ? FRAME_MS : opt.frameMs;
  const guard = opt.guardMs === undefined ? WINDOW_GUARD_MS : opt.guardMs;
  if (!Number.isInteger(n) || n < 1) throw new Error('windowMs: node count 1..' + BATCH_MAX_NODES);
  return Math.ceil((n - 1) * slot + per * frame + guard);
}

/** CRC-32 (the same table the V4.4 uploader uses for END2). */
let crcTable = null;
function crc32(buf) {
  if (!crcTable) {
    crcTable = new Uint32Array(256);
    for (let n = 0; n < 256; n++) {
      let c = n;
      for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      crcTable[n] = c >>> 0;
    }
  }
  let c = 0xFFFFFFFF;
  for (const v of buf) c = crcTable[(c ^ v) & 255] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

module.exports = {
  crc32,
  SID_CHAR, SID_REQ_LO, SID_REQ_HI, SID_REQ_SET, SID_ANS, PROG_CHAR, ID_DISC, ID_UP, ID_DOWN,
  OP_TARGET_SID, OP_BATCH, STS_BATCH, BATCH_OP, BATCH_ST, BATCH_MAX_NODES, RESP_SLOT_MS, FRAME_MS,
  SID_STAGE_LO_HI_MS, SID_STAGE_HI_SET_MS,
  uid12, buildSidLo, buildSidHi, buildSidSet, buildWake, buildPing, buildTargetSid, buildBatch,
  parseSidAck, parseWakeAck, parseSessionAnswer, parseAckNak, parseBatch, windowMs,
};

