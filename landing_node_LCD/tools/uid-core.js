/*
 *  uid-core.js -- V3.6 (A1): the UID/session primitives used by tools/lcd-can-ident.js.
 *
 *  This module IS the production implementation: tools/lcd-can-ident.js requires it directly, and every rule
 *  below is exercised offline on a host with no dongle, no node and no CAN frames:
 *
 *      node work/v36/host/uid-core.test.js      (54 assertions - this module)
 *      node work/v36/host/ident.test.js         (59 assertions - the tool as integrated)
 *
 *  Why the module exists (V3.6 forensic finding): the tool used to build the UID from discovery, and
 *  discovery carries only 10 of the 12 bytes (firmware proto.h:65 DISC_ANS1 = "uid[6..9], floor, flags").
 *  It then indexed uid12[10] and uid12[11], which were undefined, and hex() threw on them - so UID_HI was
 *  never transmitted and the node (correctly) answered nothing. Every rule below exists to make that class
 *  of failure impossible or loud.
 */
'use strict';

const UID_BYTES = 12;

/* Session answer statuses (firmware proto.h:33-46). */
const STS_SESSION   = 0x8B;
const SES_ACCEPT    = 0;   /* session open                                       */
const SES_UID       = 1;   /* tag hit: send my 96 bits                           */
const SES_UID_BAD   = 2;   /* the 96 bits are not mine                           */
const SES_STALE_GEN = 3;   /* generation not newer                               */
const SES_NET       = 4;   /* not the 500 kbit/s programming bus                 */
const SES_BAD_ID    = 5;   /* session id 0                                       */
const SES_GEN_FAIL  = 6;   /* the generation could not be persisted              */

const SES_NAME = {
  0: 'SES_ACCEPT', 1: 'SES_UID', 2: 'SES_UID_BAD', 3: 'SES_STALE_GEN',
  4: 'SES_NET',    5: 'SES_BAD_ID', 6: 'SES_GEN_FAIL',
};

/* NAK codes that matter here (firmware proto.h:43-46, V4.4 adds 14). */
const NAK = { NO_SESSION: 10, BAD_SESSION: 11, STALE_GEN: 12, UID_MISMATCH: 13, ATTEMPT: 14 };

const OP_TARGET = 0x0B, OP_UID_LO = 0x0C, OP_UID_HI = 0x0D;
const ID_UP = 0x2A0, ID_DOWN = 0x2A1;

/* ------------------------------------------------------------------ UID text -> bytes -------------- */

/**
 * Parse a full 96-bit UID written as 24 hexadecimal characters.
 * Separators (spaces, colons, dashes) are tolerated; the DIGIT COUNT is not.
 * @returns {{ok:true, bytes:number[], hex:string, tag:number}} or {{ok:false, error:string}}
 */
function parseUid24(text) {
  if (typeof text !== 'string') return { ok: false, error: 'no UID text supplied' };
  const clean = text.trim().replace(/[\s:_-]/g, '');
  if (clean.length === 0) return { ok: false, error: 'the UID text is empty' };
  if (clean.length !== UID_BYTES * 2) {
    return { ok: false, error: 'a UID is 24 hex characters (12 bytes); got ' + clean.length +
                              ' character(s) - discovery alone supplies only 20 (10 bytes)' };
  }
  if (!/^[0-9A-Fa-f]+$/.test(clean)) {
    const bad = clean.split('').findIndex(c => !/[0-9A-Fa-f]/.test(c));
    return { ok: false, error: 'not hexadecimal: character ' + bad + ' is "' + clean[bad] + '"' };
  }
  const bytes = [];
  for (let i = 0; i < UID_BYTES; i++) bytes.push(parseInt(clean.substr(i * 2, 2), 16));
  return { ok: true, bytes, hex: clean.toUpperCase(), tag: tagOf(bytes) };
}

/** The 32-bit tag the firmware compares against: UID_Word(0), i.e. uid[0..3] little-endian. */
function tagOf(u) {
  return ((u[0] | (u[1] << 8) | (u[2] << 16) | (u[3] << 24)) >>> 0);
}

/* ------------------------------------------------------------- frames (exactly 8 bytes) ----------- */

function need12(u, what) {
  if (!Array.isArray(u) || u.length !== UID_BYTES) {
    throw new Error(what + ': needs all 12 UID bytes, got ' +
                    (Array.isArray(u) ? u.length + ' (undefined bytes would be emitted)' : 'nothing'));
  }
}

/** TARGET 0x0B: d1..d4 tag LE, d5 = sid(1..127) | op<<7, d6..d7 generation LE. */
function buildTarget(u, sid, gen, op) {
  need12(u, 'TARGET');
  if (!Number.isInteger(sid) || sid < 1 || sid > 127) throw new Error('TARGET: sid must be 1..127 (0 is reserved)');
  if (!Number.isInteger(gen) || gen < 1 || gen > 0xFFFF) throw new Error('TARGET: generation must be 1..65535');
  const t = tagOf(u);
  return [OP_TARGET, t & 0xFF, (t >>> 8) & 0xFF, (t >>> 16) & 0xFF, (t >>> 24) & 0xFF,
          (sid & 0x7F) | ((op & 1) << 7), gen & 0xFF, (gen >>> 8) & 0xFF];
}

/** UID_LO 0x0C: d1..d6 = uid[0..5], d7 = session id. */
function buildUidLo(u, sid) {
  need12(u, 'UID_LO');
  return [OP_UID_LO, u[0], u[1], u[2], u[3], u[4], u[5], sid & 0xFF];
}

/** UID_HI 0x0D: d1..d6 = uid[6..11], d7 = session id. */
function buildUidHi(u, sid) {
  need12(u, 'UID_HI');
  return [OP_UID_HI, u[6], u[7], u[8], u[9], u[10], u[11], sid & 0xFF];
}

/** The SLCAN text line for a frame on 0x2A0/0x2A1 (t<id3><dlc><data>). */
function slcanLine(id, bytes) {
  const h = bytes.map(b => {
    if (!Number.isInteger(b) || b < 0 || b > 255) throw new Error('slcanLine: byte out of range: ' + b);
    return b.toString(16).padStart(2, '0').toUpperCase();
  }).join('');
  const line = 't' + id.toString(16).toUpperCase().padStart(3, '0') + bytes.length.toString(16).toUpperCase() + h;
  if (line.length !== 4 + 1 + bytes.length * 2) throw new Error('slcanLine: bad length: ' + line);
  return line;
}

/* ------------------------------------------------------------------ answers ------------------------ */

/**
 * Classify one 8-byte answer frame. `detail` alone is NOT a verdict: status 1 is a NAK, 0x8B is a
 * session answer and 2 is IDENT, all on the same id.
 */
function classifyAnswer(b) {
  if (!Array.isArray(b) || b.length !== 8) return { kind: 'malformed', text: 'not an 8-byte frame' };
  const status = b[0], detail = b[1];
  if (status === STS_SESSION) {
    const name = SES_NAME[detail] || 'unknown';
    return { kind: 'session', detail, name, accepted: detail === SES_ACCEPT,
             text: 'SES ' + detail + ' (' + name + ')' };
  }
  if (status === 1) {
    const why = detail === NAK.NO_SESSION   ? 'NAK_NO_SESSION (no confirmed session)'
              : detail === NAK.BAD_SESSION  ? 'NAK_BAD_SESSION (session id does not match)'
              : detail === NAK.STALE_GEN    ? 'NAK_STALE_GEN'
              : detail === NAK.UID_MISMATCH ? 'NAK_UID_MISMATCH'
              : detail === NAK.ATTEMPT      ? 'NAK_ATTEMPT (does not name the open identified attempt)'
              : 'NAK ' + detail;
    return { kind: 'nak', detail, text: why };
  }
  if (status === 2) return { kind: 'ident', detail, model: b[2], minor: b[3],
                             text: 'IDENT model ' + b[2] + ', v' + b[3] };
  if (status === 5) return { kind: 'progress', detail, text: 'PROGRESS' };
  /* V4.4: status 6 = PROGRESS of an identified attempt: d1 id_lo, d2..d5 uploaded LE, d6 open, d7 id_hi.
     Status 5 stays exactly what it was (and is sent only while no identified attempt is open). */
  if (status === 6) {
    const id = (b[1] | (b[7] << 8)) & 0xFFFF;
    const uploaded = ((b[2] | (b[3] << 8) | (b[4] << 16) | (b[5] << 24)) >>> 0);
    return { kind: 'progress-id', id, uploaded, open: b[6],
             text: 'PROGRESS attempt ' + id + ' uploaded ' + uploaded + ' open ' + b[6] };
  }
  /* V4.4: statuses 7 / 8 are the END2 result: d1/d2 attempt id LE, d3 code, d4..d7 tag LE. */
  if (status === 7 || status === 8) {
    const id = (b[1] | (b[2] << 8)) & 0xFFFF;
    const tag = ((b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24)) >>> 0);
    return { kind: 'end2', ok: status === 7, id, code: b[3], tag,
             text: (status === 7 ? 'END2 OK' : 'END2 FAIL code ' + b[3]) + ' attempt ' + id };
  }
  if (status === 3) return { kind: 'read', detail, text: 'READ data' };
  return { kind: 'other', detail, text: 'status 0x' + status.toString(16).toUpperCase() + ' detail ' + detail };
}

/**
 * SLCAN line -> {type:'frame'|'bel'|'error'|'malformed'} | null.
 * The dongle answers a REFUSED transmit with BEL (0x07). The production tool discards anything that is
 * not a "t..." line, so a command that never left the dongle looked exactly like a lost frame.
 */
function parseSlcan(line) {
  if (typeof line !== 'string') return null;
  const s = line.replace(/[\r\n]/g, '').trim();
  if (s.length === 0) return null;
  if (s === '\u0007') return { type: 'bel', text: 'the dongle REFUSED to transmit (BEL)' };
  if (/^[Ff][0-9A-Fa-f]*$/.test(s)) return { type: 'error', text: 'SLCAN error/status line: ' + s };
  const m = /^t([0-9A-Fa-f]{3})([0-9A-Fa-f])([0-9A-Fa-f]*)$/.exec(s);
  if (!m) return null;                                  /* banner, prompt, garbage: ignore */
  const id = parseInt(m[1], 16), dlc = parseInt(m[2], 16);
  const data = m[3];
  if (data.length !== dlc * 2) {
    return { type: 'malformed', text: 'DLC ' + dlc + ' but ' + (data.length / 2) + ' byte(s)' };
  }
  const bytes = [];
  for (let i = 0; i < dlc; i++) bytes.push(parseInt(data.substr(i * 2, 2), 16));
  return { type: 'frame', id, bytes };
}

/* --------------------------------------------------------------- correlation ----------------------- */

/**
 * Correlate an answer with the request that asked for it.
 *
 *  * `frames` entries are {seq, at, id, bytes} pushed by the reader with a MONOTONIC seq;
 *  * only frames with seq > cursor belong to the new request (the watermark);
 *  * for an ACCEPT the detail must be EXACTLY SES_ACCEPT. The production tool takes "the last 0x8B in
 *    the window", so a delayed `8B 01` from the TARGET itself is taken as the confirm answer and the
 *    run is reported as a failure even when the session opened a moment later.
 */
function matchAnswer(frames, cursor, want) {
  const stale = [], seen = [];
  for (const f of (frames || [])) {
    if (f.seq <= cursor) { stale.push(f); continue; }
    if (f.id !== ID_DOWN) continue;
    const c = classifyAnswer(f.bytes);
    seen.push({ seq: f.seq, kind: c.kind, detail: c.detail, text: c.text });
    if (want === 'accept' && c.kind === 'session' && c.detail === SES_ACCEPT) {
      return { found: true, frame: f, answer: c, seen, stale };
    }
    if (want === 'any-session' && c.kind === 'session') {
      return { found: true, frame: f, answer: c, seen, stale };
    }
  }
  return { found: false, frame: null, answer: null, seen, stale };
}

/* ------------------------------------------------------------- discovery reconciliation ---------- */

/**
 * Reconcile what the bus told us with the authoritative 96-bit UID.
 *
 * Discovery gives part0 = uid[0..5] (6 bytes) and part1 = uid[6..9] + floor + flags (4 UID bytes), i.e.
 * 10 of 12 bytes (firmware proto.c discovery_tick(), proto.h:65 DISC_ANS1). It can therefore PROVE a
 * UID's first ten bytes and never its last two, and it cannot build UID_HI on its own.
 *
 * @returns {{ok:boolean, uid:number[]|null, ten:number[], errors:string[], proof:string}}
 */
function reconcileDiscovery(part0, part1, explicitUid) {
  const errors = [];
  if (!Array.isArray(part0) || part0.length !== 6) errors.push('discovery part 0 must be 6 bytes');
  if (!Array.isArray(part1) || part1.length !== 6) errors.push('discovery part 1 must be 6 bytes');
  if (errors.length) return { ok: false, uid: null, ten: [], errors, proof: 'incomplete discovery answer' };

  const ten = part0.concat(part1.slice(0, 4));          /* uid[0..9] */
  if (explicitUid === undefined || explicitUid === null || explicitUid === '') {
    errors.push('discovery supplies 10 of the 12 UID bytes: pass the full UID (--uid) from the console ' +
                '"id: uid=" line - UID_HI cannot be built from the bus alone');
    return { ok: false, uid: null, ten, errors, proof: '10/12 bytes' };
  }
  const p = parseUid24(explicitUid);
  if (!p.ok) { errors.push(p.error); return { ok: false, uid: null, ten, errors, proof: 'bad --uid' }; }

  for (let i = 0; i < 10; i++) {
    if (p.bytes[i] !== ten[i]) {
      const hex = v => '0x' + v.toString(16).padStart(2, '0').toUpperCase();
      errors.push('UID byte ' + i + ' differs: discovery ' + hex(ten[i]) + ', --uid ' + hex(p.bytes[i]) +
                  (i >= 6 ? ' (the byte disputed as 0x30 vs 0x01 is uid[7])' : ''));
    }
  }
  return { ok: errors.length === 0, uid: p.bytes, ten, errors,
           proof: errors.length === 0
                 ? 'the first ten bytes agree with the wire; bytes 10..11 come from --uid'
                 : 'the supplied UID is not this board' };
}

/* ------------------------------------------------------------------ generation --------------------- */

/** Mirror of gen.h: 0 is reserved, and only a forward step inside the unambiguous window is "newer". */
function genNewer(n, o) {
  const d = ((n - o) & 0xFFFF);
  return d !== 0 && d < 0x8000;
}
function genUsable(n) { return (n & 0xFFFF) !== 0; }

module.exports = {
  UID_BYTES, STS_SESSION, SES_ACCEPT, SES_UID, SES_UID_BAD, SES_STALE_GEN, SES_NET, SES_BAD_ID,
  SES_GEN_FAIL, SES_NAME, NAK, OP_TARGET, OP_UID_LO, OP_UID_HI, ID_UP, ID_DOWN,
  parseUid24, tagOf, buildTarget, buildUidLo, buildUidHi, slcanLine,
  classifyAnswer, parseSlcan, matchAnswer, reconcileDiscovery, genNewer, genUsable,
};
