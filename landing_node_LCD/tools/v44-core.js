/*
 *  v44-core.js -- V4.4 (S-B1) identified-attempt primitives: frame builders, response parsers and the
 *  attribution rules.  Pure functions only, so every rule is exercised offline with no dongle and no node:
 *
 *      node work/v36/host/v44-core.test.js
 *
 *  The firmware side is firmware_4/app/proto.c (V4.4).  The wire contract, in one place:
 *
 *    BEGIN2   0x08  d1 kind, d2..d5 length u32 LE, d6..d7 attempt id LE   (0 = legacy, no id)
 *    END2     0x0E  d1..d4 CRC-32 LE (mandatory), d5..d6 attempt id LE, d7 session id
 *    ABORT2   0x0F  d1..d2 attempt id LE, d3 session id, d4..d7 0
 *    PROGRESS 0x09  request d1..d4 tag LE (0 = broadcast) ; answer:
 *                      status 5  (legacy, s_attId == 0): 05 00 <up u32> <open> 00 00 00
 *                      status 6  (identified):          06 <id_lo> <up u32> <open> <id_hi>
 *    END2 answer:      status 7 (ok) / 8 (fail): d1 id_lo, d2 id_hi, d3 code (0 on success), d4..d7 tag LE
 *
 *  A plain ACK (status 0), a NAK (status 1) or a PROGRESS (status 5/6) NEVER authorise APPLY or the next
 *  object: only a status-7 END2 answer whose 16-bit attempt id AND uid tag both match does.
 */
'use strict';

const OP = {
  PING: 0x01, BEGIN: 0x02, DATA: 0x03, END: 0x04, APPLY: 0x05, READ: 0x06, ABORT: 0x07,
  BEGIN2: 0x08, PROGRESS: 0x09, ARM: 0x0A, TARGET: 0x0B, UID_LO: 0x0C, UID_HI: 0x0D,
  END2: 0x0E, ABORT2: 0x0F,
};

const STS = {
  ACK: 0, NAK: 1, IDENT: 2, READ: 3, PROGRESS: 5, PROGRESS_ID: 6,
  END2_OK: 7, END2_FAIL: 8, SESSION: 0x8B,
};

const NAK = { NO_SESSION: 10, BAD_SESSION: 11, STALE_GEN: 12, UID_MISMATCH: 13, ATTEMPT: 14 };

const APPLY = { MODE: 1, SETTINGS: 2, RESET: 3, VENDOR: 4, FLOOR: 5, WIPE: 6 };

const ATT_MAX = 0xFFFF;            /* 16 bits; 0 is reserved for "no attempt id" */

function u16le(n) { return [n & 0xFF, (n >>> 8) & 0xFF]; }
function u32le(n) { return [n & 0xFF, (n >>> 8) & 0xFF, (n >>> 16) & 0xFF, (n >>> 24) & 0xFF]; }
function rd16(b, o) { return (b[o] | (b[o + 1] << 8)) & 0xFFFF; }
function rd32(b, o) { return ((b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)) >>> 0); }

function checkId(att, what) {
  if (!Number.isInteger(att) || att < 1 || att > ATT_MAX) {
    throw new Error(what + ': attempt id must be 1..65535 (0 means "no attempt id")');
  }
}
function checkSid(sid, what) {
  if (!Number.isInteger(sid) || sid < 1 || sid > 127) throw new Error(what + ': session id must be 1..127');
}

/** BEGIN2 0x08: kind, 32-bit length, 16-bit attempt id in d6..d7. */
function buildBegin2(kind, len, att) {
  if (!Number.isInteger(kind) || kind < 1 || kind > 6) throw new Error('BEGIN2: kind must be 1..6');
  if (!Number.isInteger(len) || len < 1 || len > 0xFFFFFFFF) throw new Error('BEGIN2: bad length');
  checkId(att, 'BEGIN2');
  return [OP.BEGIN2, kind].concat(u32le(len), u16le(att));
}

/** END2 0x0E: CRC-32 LE (mandatory), attempt id LE, session id. */
function buildEnd2(att, sid, crc) {
  checkId(att, 'END2'); checkSid(sid, 'END2');
  const c = (crc >>> 0);
  return [OP.END2].concat(u32le(c), u16le(att), [sid & 0xFF]);
}

/** ABORT2 0x0F: attempt id LE, session id, 4 reserved zero bytes. */
function buildAbort2(att, sid) {
  checkId(att, 'ABORT2'); checkSid(sid, 'ABORT2');
  return [OP.ABORT2].concat(u16le(att), [sid & 0xFF, 0, 0, 0, 0]);
}

/** PROGRESS 0x09: targeted request (the node answers about ITS attempt; the answer carries the id). */
function buildProgress(tag) {
  return [OP.PROGRESS].concat(u32le((tag >>> 0)), [0, 0, 0]);
}

function buildArm() { return [OP.ARM, 0, 0, 0, 0, 0, 0, 0]; }

/** APPLY 0x05: command, argument, session id in d7. */
function buildApply(cmd, arg, sid) {
  checkSid(sid, 'APPLY');
  return [OP.APPLY, cmd & 0xFF, arg & 0xFF, 0, 0, 0, 0, sid & 0xFF];
}

/** DATA 0x03: sequence + six payload bytes (the six-byte payload is unchanged in V4.4). */
function buildData(seq, six) {
  if (!six || six.length !== 6) throw new Error('DATA: exactly six payload bytes');
  return [OP.DATA, seq & 0xFF, six[0], six[1], six[2], six[3], six[4], six[5]];
}

/** Split an object into `{seq, bytes, off}` frames: seq = (offset/6) & 0xFF, the last frame zero-padded. */
function dataFrames(buf) {
  const out = [];
  for (let off = 0, seq = 0; off < buf.length; off += 6, seq++) {
    const six = [0, 0, 0, 0, 0, 0];
    for (let k = 0; k < 6 && off + k < buf.length; k++) six[k] = buf[off + k];
    out.push({ seq: seq & 0xFF, bytes: six, off });
  }
  return out;
}

/* ------------------------------------------------------------------ parsers ------------------------ */

/** Parse a status-6 identified PROGRESS.  Strict: every impossible payload is rejected. */
function parseProgress6(b) {
  if (!Array.isArray(b) || b.length !== 8) return { ok: false, error: 'not an 8-byte frame' };
  if (b[0] !== STS.PROGRESS_ID) return { ok: false, error: 'not status 6 (got ' + b[0] + ')' };
  const id = (b[1] | (b[7] << 8)) & 0xFFFF;
  const uploaded = rd32(b, 2);
  const open = b[6];
  if (open !== 0 && open !== 1) return { ok: false, error: 'open flag is ' + open + ' (not 0/1)' };
  if (open === 0 && uploaded !== 0) {
    return { ok: false, error: 'open=0 with uploaded=' + uploaded + ' - the node never reports that' };
  }
  return { ok: true, id, uploaded, open };
}

/** Parse a status-7/8 END2 answer. */
function parseEnd2(b) {
  if (!Array.isArray(b) || b.length !== 8) return { ok: false, error: 'not an 8-byte frame' };
  if (b[0] !== STS.END2_OK && b[0] !== STS.END2_FAIL) {
    return { ok: false, error: 'not an END2 answer (status ' + b[0] + ')' };
  }
  return { ok: true, success: b[0] === STS.END2_OK, id: rd16(b, 1), code: b[3], tag: rd32(b, 4) };
}

/** True for an 8-byte ACK/NAK answer (status 0/1) to `op`, with the node tag in d4..d7. */
function isAckFor(b, op, tag) {
  if (!Array.isArray(b) || b.length !== 8) return false;
  if (b[0] !== STS.ACK && b[0] !== STS.NAK) return false;
  if (b[2] !== op) return false;
  if (tag !== undefined && tag !== null && rd32(b, 4) !== (tag >>> 0)) return false;
  return true;
}

/* -------------------------------------------------------------- attribution ------------------------ */

/**
 * Attribute a PROGRESS answer to the current attempt.  ctx = {attemptId, len, sentBytes, highest}.
 * verdicts:
 *   'attributable'  status 6, id matches, every count legal
 *   'stale-id'      status 6 for ANOTHER attempt: says nothing about ours (not a rejection)
 *   'legacy'        status 5: the node holds no identified attempt - never proof ours is absent/done
 *   'regression'    matching id but uploaded went backwards
 *   'protocol'      matching id but an impossible count (uploaded > len, or > bytes we sent)
 *   'malformed'     the payload cannot be a status-6 answer
 *   'not-progress'  some other status
 */
function attributeProgress(b, ctx) {
  if (!Array.isArray(b) || b.length !== 8) return { verdict: 'malformed', error: 'not an 8-byte frame' };
  if (b[0] === STS.PROGRESS) return { verdict: 'legacy' };
  if (b[0] !== STS.PROGRESS_ID) return { verdict: 'not-progress' };
  const p = parseProgress6(b);
  if (!p.ok) return { verdict: 'malformed', error: p.error };
  if (p.id !== ctx.attemptId) return { verdict: 'stale-id', id: p.id };
  if (p.uploaded > ctx.len) {
    return { verdict: 'protocol', error: 'uploaded ' + p.uploaded + ' > declared length ' + ctx.len };
  }
  if (ctx.sentBytes !== undefined && ctx.sentBytes !== null && p.uploaded > ctx.sentBytes) {
    return { verdict: 'protocol', error: 'uploaded ' + p.uploaded + ' > bytes sent ' + ctx.sentBytes };
  }
  if (ctx.highest !== undefined && ctx.highest !== null && p.uploaded < ctx.highest) {
    return { verdict: 'regression', error: 'uploaded ' + p.uploaded + ' < earlier ' + ctx.highest };
  }
  return { verdict: 'attributable', id: p.id, uploaded: p.uploaded, open: p.open };
}

/**
 * Classify an END2 answer.  ctx = {attemptId, tag}.
 * verdicts: 'committed' | 'failed' (definitive, nothing committed) | 'unknown' (ambiguous) |
 *           'other-attempt' | 'other-node' | 'not-end2'
 */
function attributeEnd2(b, ctx) {
  if (!Array.isArray(b) || b.length !== 8) return { verdict: 'not-end2' };
  if (b[0] !== STS.END2_OK && b[0] !== STS.END2_FAIL) return { verdict: 'not-end2' };
  if (ctx.tag !== undefined && ctx.tag !== null && rd32(b, 4) !== (ctx.tag >>> 0)) {
    return { verdict: 'other-node' };
  }
  const e = parseEnd2(b);
  if (e.id !== ctx.attemptId) return { verdict: 'other-attempt', id: e.id };
  if (e.success) {
    if (e.code !== 0) return { verdict: 'malformed', error: 'success with code ' + e.code };
    return { verdict: 'committed', id: e.id };
  }
  return { verdict: end2FailVerdict(e.code), id: e.id, code: e.code };
}

/**
 * An END2 failure code.  The STORE_End codes 5 (length/CRC), 6 (store) and 8 (directory full) are
 * definitive: store.c commits only on the success path, so nothing was written.  7 (no store open),
 * 11 (session) and 14 (attempt) contradict what the host believed: the outcome is UNKNOWN.
 */
function end2FailVerdict(code) {
  if (code === 5 || code === 6 || code === 8) return 'failed';
  return 'unknown';
}

module.exports = {
  OP, STS, NAK, APPLY, ATT_MAX,
  u16le, u32le, rd16, rd32,
  buildBegin2, buildEnd2, buildAbort2, buildProgress, buildArm, buildApply, buildData, dataFrames,
  parseProgress6, parseEnd2, isAckFor, attributeProgress, attributeEnd2, end2FailVerdict,
};

