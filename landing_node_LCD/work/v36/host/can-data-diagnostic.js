/*
 *  can-data-diagnostic.js -- V3.6 host-side DATA observation engine (DIAGNOSTIC ONLY, NOT PRODUCTION).
 *
 *  Why this exists
 *  ---------------
 *  The production uploader (tools/lcd-can-v36-upload.js) samples DATA answers only at 12-frame boundaries,
 *  takes the first NAK in each window, and never samples the final partial burst of an object
 *  (1625 B = 271 frames, 271 mod 12 = 7 -> frames 265..271 are sent and never checked). It also cannot tell
 *  which frame an answer belongs to, because the firmware answer carries no sequence number
 *  (work/v36/CAN_DATA_PATH_ROOT_CAUSE_DIAGNOSIS.md sections 4 and 6).
 *
 *  This module observes EVERY response boundary and records every received frame with its raw bytes, its
 *  monotonic timestamp and its receive watermark, then classifies each one conservatively. It never claims a
 *  correlation the protocol does not support: anything it cannot attribute is AMBIGUOUS_RESPONSE.
 *
 *  Safety by construction
 *  ----------------------
 *  This file contains NO transport. It cannot open a socket, a serial port or a child process: it does not
 *  require 'net', 'tls', 'dgram', 'http', 'child_process', 'serialport', 'fs' or 'path', and the only
 *  function that can transmit is the caller-supplied `bus.send()`. createDiagnostic() throws if no bus is
 *  supplied - there is no default, no "connect if missing", and no flag that would create one. The offline
 *  test suite asserts all of this (can-data-diagnostic.test.js).
 *
 *  Usage (offline/analysis only; a hardware adapter must be supplied by the caller):
 *
 *      const D = require('./can-data-diagnostic.js');
 *      const diag = D.createDiagnostic({
 *        bus:   { now(), sleep(ms), send(id, bytes), frames() },   // caller-supplied
 *        windowMs: 400, burst: 12, object: { kind: 1, index: 1, data: buf, crc: 0 },
 *        session: { uid: [ 12 bytes ], sid: 1, gen: 42 },
 *      });
 *      const report = diag.run();
 *      D.summarise(report).forEach(console.log);
 *
 *  Protocol honoured unchanged: id 0x2A0 up / 0x2A1 down / 0x7E0 doctor untouched; opcodes 0x01 PING,
 *  0x02 BEGIN, 0x03 DATA, 0x04 END, 0x08 BEGIN2, 0x0B/0x0C/0x0D session; 6 payload bytes per DATA frame;
 *  UID authentication and generation handling exactly as tools/uid-core.js implements them.
 */
'use strict';

const U = require('../../../tools/uid-core.js');   /* pure primitives: that module has no I/O either */

/* ------------------------------------------------------------------ classes ------------------------- */
const C = {
  EXPECTED_ACK:       'EXPECTED_ACK',
  EXPECTED_NAK:       'EXPECTED_NAK',
  DELAYED_RESPONSE:   'DELAYED_RESPONSE',
  STALE_RESPONSE:     'STALE_RESPONSE',
  UNRELATED_FRAME:    'UNRELATED_FRAME',
  AMBIGUOUS_RESPONSE: 'AMBIGUOUS_RESPONSE',
  NO_RESPONSE:        'NO_RESPONSE',
};

const OP = { PING: 0x01, BEGIN: 0x02, DATA: 0x03, END: 0x04, BEGIN2: 0x08 };
const ID_UP = U.ID_UP, ID_DOWN = U.ID_DOWN;

/* Boundary kinds. Observing every DATA frame would cost 271 x 400 ms = 108 s per object, so the defined
 * boundaries are: frame 0 alone (the only frame that can carry STORE_Begin()'s verdict), then each burst of
 * `burst` frames, then the final partial burst, then END. Every transmitted frame belongs to exactly one
 * boundary and every boundary is observed. */
const B = { BEGIN: 'BEGIN', DATA0: 'DATA0', BURST: 'BURST', TAIL: 'TAIL', END: 'END' };

const hex2 = b => (b & 0xFF).toString(16).padStart(2, '0').toUpperCase();
const hexBytes = a => a.map(hex2).join(' ');

/* The designer's CRC-32 (same polynomial as firmware crc32.c and the production uploader). */
function crc32(bytes) {
  let c, crc = 0xFFFFFFFF;
  for (let i = 0; i < bytes.length; i++) {
    c = (crc ^ bytes[i]) & 0xFF;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    crc = ((crc >>> 8) ^ c) >>> 0;
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}

/* ------------------------------------------------------------------ classification ------------------ */
/*
 * Classifies ONE received frame against ONE observation boundary. Deliberately conservative:
 *
 *  - wrong CAN id, malformed DLC/bytes, or a status that cannot answer this request (IDENT 2, READ 3,
 *    PROGRESS 5, session 0x8B)                       -> UNRELATED_FRAME
 *  - receive seq not above the boundary watermark    -> STALE_RESPONSE (it was on the bus before we asked)
 *  - stamped before the window opened                -> DELAYED_RESPONSE
 *  - NAK (status 1) inside the window                -> EXPECTED_NAK
 *  - ACK (status 0) inside the window                -> EXPECTED_ACK only when one is genuinely due
 *    (a 16-frame progress ack inside a DATA boundary, or any ACK at END). Otherwise AMBIGUOUS_RESPONSE,
 *    because status 0 is also how the PREVIOUS object's END was acknowledged.
 *  - anything else                                   -> AMBIGUOUS_RESPONSE
 *
 * `progressDue` is set when the boundary contains a DATA frame whose 1-based index is a multiple of 16
 * (the firmware's periodic ack, proto.c:615-619).
 */
function classifyFrame(f, boundary, ctx) {
  const rec = {
    seq: f.seq,
    atMs: f.tMs,
    relMs: f.tMs - boundary.startMs,
    id: f.id,
    dlc: f.dlc,
    bytes: Array.isArray(f.bytes) ? f.bytes.slice(0) : null,
    boundaryKind: boundary.kind,
    boundaryId: boundary.id,
    frameNo: boundary.frameNo,
    dataSeq: boundary.dataSeq,
    class: C.AMBIGUOUS_RESPONSE,
    reason: '',
  };

  if (!rec.bytes || rec.dlc !== 8 || rec.bytes.length !== 8) {
    rec.class = C.UNRELATED_FRAME;
    rec.reason = 'malformed answer: dlc=' + rec.dlc + ' bytes=' + (rec.bytes ? rec.bytes.length : 'none');
    return rec;
  }
  if (rec.id !== ID_DOWN) {
    rec.class = C.UNRELATED_FRAME;
    rec.reason = 'CAN id 0x' + (rec.id >>> 0).toString(16).toUpperCase() + ' is not 0x2A1';
    return rec;
  }
  if (rec.seq <= boundary.mark) {
    if (typeof boundary.prevEndMs === 'number' && rec.atMs > boundary.prevEndMs) {
      rec.class = C.DELAYED_RESPONSE;
      rec.reason = 'arrived ' + (rec.atMs - boundary.prevEndMs) + ' ms after the previous window closed but ' +
                   'before this request (seq ' + rec.seq + ' <= watermark ' + boundary.mark + ')';
    } else {
      rec.class = C.STALE_RESPONSE;
      rec.reason = 'receive seq ' + rec.seq + ' is not above the boundary watermark ' + boundary.mark +
                   ' (it was on the bus before this request)';
    }
    return rec;
  }
  if (rec.atMs < boundary.startMs) {
    rec.class = C.DELAYED_RESPONSE;
    rec.reason = 'stamped ' + (boundary.startMs - rec.atMs) + ' ms before this window opened';
    return rec;
  }

  const status = rec.bytes[0], detail = rec.bytes[1];
  const cls = U.classifyAnswer(rec.bytes);
  rec.status = status;
  rec.detail = detail;
  rec.text = cls.text;

  if (status === 2 || status === 3 || status === 5 || status === U.STS_SESSION) {
    rec.class = C.UNRELATED_FRAME;
    rec.reason = 'status ' + status + ' (' + cls.text + ') cannot answer a ' + boundary.kind + ' request';
    return rec;
  }
  if (status === 1) {
    if (rec.atMs > boundary.endMs) {
      rec.class = C.DELAYED_RESPONSE;
      rec.reason = 'NAK ' + detail + ' arrived ' + (rec.atMs - boundary.endMs) + ' ms after the window closed';
      return rec;
    }
    /* A NAK that arrives before a multi-frame burst could have been transmitted, when the previous window
       was silent, is most likely the answer that was owed to that silent window. It is preserved as
       AMBIGUOUS_RESPONSE - never silently credited to this boundary. */
    if (boundary.prevSilent && boundary.burstMs && (rec.atMs - boundary.startMs) < boundary.burstMs) {
      rec.class = C.AMBIGUOUS_RESPONSE;
      rec.reason = 'NAK ' + detail + ' arrived ' + (rec.atMs - boundary.startMs) + ' ms into a ' +
                   boundary.burstMs.toFixed(1) + ' ms burst whose predecessor was silent: it may answer the ' +
                   'previous request, so it is not credited to this one';
      return rec;
    }
    rec.class = C.EXPECTED_NAK;
    rec.reason = 'NAK ' + detail + ' inside the ' + (boundary.endMs - boundary.startMs) + ' ms window';
    return rec;
  }
  if (status === 0) {
    if (rec.atMs > boundary.endMs) {
      rec.class = C.DELAYED_RESPONSE;
      rec.reason = 'ACK arrived ' + (rec.atMs - boundary.endMs) + ' ms after the window closed';
      return rec;
    }
    const pend = (ctx && ctx.pendingProgress) || [];
    const lateFor = pend.find(p => p.seq === detail);

    /* END is acknowledged with ack(0,0) (proto.c:714), so detail must be 0. A status-0 carrying a
       16-frame progress detail here is a late progress ack, not this END's answer. */
    if (boundary.kind === B.END) {
      if (detail === 0) {
        rec.class = C.EXPECTED_ACK;
        rec.reason = 'END acknowledgement (detail 0)';
        return rec;
      }
      if (lateFor) {
        rec.class = C.DELAYED_RESPONSE;
        rec.reason = 'status 0 detail ' + detail + ' during the END window names the progress point of boundary ' +
                     lateFor.id + ' (frame ' + lateFor.frame + '), not this END';
        return rec;
      }
      rec.class = C.AMBIGUOUS_RESPONSE;
      rec.reason = 'status 0 detail ' + detail + ' is not an END acknowledgement (detail 0) and names no ' +
                   'outstanding progress point';
      return rec;
    }
    /* BEGIN, BEGIN2 and ABORT are all acknowledged with ack(0,0) (proto.c:471, :649, :853). */
    if (boundary.kind === B.BEGIN) {
      if (detail === 0) {
        rec.class = C.EXPECTED_ACK;
        rec.reason = 'BEGIN / session acknowledgement (detail 0)';
        return rec;
      }
      rec.class = C.AMBIGUOUS_RESPONSE;
      rec.reason = 'status 0 detail ' + detail + ' is not a BEGIN acknowledgement (detail 0)';
      return rec;
    }

    /* A DATA boundary. The firmware acks every 16 ACCEPTED frames with ack(0, s_seqExpect), where the
       detail is the next expected sequence - the 1-based index of the frame just stored, mod 256
       (proto.c:613-618). Only a detail that names THIS boundary's progress point is progress. */
    if (boundary.progressDue && detail === boundary.progressSeq) {
      if (boundary.burstMs && (rec.atMs - boundary.startMs) < boundary.burstMs) {
        rec.class = C.AMBIGUOUS_RESPONSE;
        rec.reason = 'status 0 detail ' + detail + ' arrived ' + (rec.atMs - boundary.startMs) +
                     ' ms into a ' + boundary.burstMs.toFixed(1) + ' ms burst: the frame it names could not ' +
                     'have been transmitted yet';
        return rec;
      }
      if (ctx && ctx.alreadyProgressAcked) {
        rec.class = C.AMBIGUOUS_RESPONSE;
        rec.reason = 'duplicate of the progress ack already accepted for this boundary (detail ' + detail + ')';
        return rec;
      }
      rec.class = C.EXPECTED_ACK;
      rec.reason = 'periodic progress ack: detail ' + detail + ' names frame ' + boundary.progressFrame +
                   ', the 16-frame point inside this boundary';
      return rec;
    }
    if (lateFor) {
      rec.class = C.DELAYED_RESPONSE;
      rec.reason = 'status 0 detail ' + detail + ' names the progress point of boundary ' + lateFor.id +
                   ' (frame ' + lateFor.frame + '), not this boundary';
      return rec;
    }
    if (boundary.progressDue) {
      rec.class = C.AMBIGUOUS_RESPONSE;
      rec.reason = 'status 0 detail ' + detail + ' does not match this boundary\'s 16-frame point (' +
                   boundary.progressSeq + ', frame ' + boundary.progressFrame + '): not progress for it';
      return rec;
    }
    rec.class = C.AMBIGUOUS_RESPONSE;
    rec.reason = 'status 0 with no answer due for this boundary (no 16-frame point here, and no outstanding ' +
                 'progress point matches detail ' + detail + ') - not treated as success';
    return rec;
  }

  rec.class = C.AMBIGUOUS_RESPONSE;
  rec.reason = 'status 0x' + status.toString(16).toUpperCase() + ' is not an answer this engine models';
  return rec;
}

/* ------------------------------------------------------------------ engine ------------------------- */

function intOr(v, d) { return Number.isInteger(v) && v > 0 ? v : d; }

function needBus(bus) {
  if (!bus || typeof bus.send !== 'function' || typeof bus.frames !== 'function' ||
      typeof bus.now !== 'function' || typeof bus.sleep !== 'function') {
    throw new Error('can-data-diagnostic: a caller-supplied bus is required with send/frames/now/sleep. ' +
                    'This module has no transport of its own and will never open a socket, a serial port ' +
                    'or a child process.');
  }
}

/*
 * One observation window. `mark` is the receive watermark taken BEFORE the request was transmitted, so a
 * frame that was already on the bus cannot be mistaken for the answer. `prevEndMs` lets a frame that
 * arrives after the previous window closed be reported as DELAYED rather than STALE.
 */
function createDiagnostic(cfg) {
  if (!cfg || typeof cfg !== 'object') throw new Error('can-data-diagnostic: a config object is required');
  const bus = cfg.bus;
  needBus(bus);

  const windowMs    = intOr(cfg.windowMs, 400);      /* the 400 ms END window, now the default everywhere */
  const burst       = intOr(cfg.burst, 12);
  const beginTries  = intOr(cfg.beginTries, 4);
  const endWindows  = intOr(cfg.endWindows, 2);
  const obj         = cfg.object || null;
  const sess        = cfg.session || null;

  const events = [], boundaries = [], responses = [], log = [];
  const reported = new Set();
  let boundaryId = 0, lastEndMs = null, lastSilent = false, sentData = 0, dataSeq = 0;
  let aborted = null, ended = false, beginAck = null;
  const t0 = bus.now();

  function note(tag, text, extra) {
    const e = Object.assign({ tag, atMs: bus.now(), relMs: bus.now() - t0, text }, extra || {});
    events.push(e); log.push(e);
    return e;
  }
  function lastSeq() {
    const f = bus.frames();
    return f.length ? f[f.length - 1].seq : 0;
  }
  function send(tag, id, bytes) {
    bus.send(id, bytes.slice(0));
    note(tag, 'TX 0x' + id.toString(16).toUpperCase() + ' [' + hexBytes(bytes) + ']', { id, bytes: bytes.slice(0) });
  }
  /* A boundary is opened with a watermark, closed after `ms`, then every not-yet-reported frame is
     classified against it exactly once. Nothing is ever re-used for a second boundary. */
  function openBoundary(kind, extra) {
    boundaryId++;
    const b = Object.assign({
      id: boundaryId, kind, mark: lastSeq(), startMs: bus.now(), prevEndMs: lastEndMs,
      prevSilent: lastSilent, burstMs: null,
      endMs: bus.now() + windowMs, frameNo: null, dataSeq: null, progressDue: false, responses: [],
    }, extra || {});
    boundaries.push(b);
    return b;
  }
  function closeBoundary(b) {
    bus.sleep(Math.max(0, b.endMs - bus.now()));
    b.closedAtMs = bus.now();
    const all = bus.frames();
    /* Progress points of earlier boundaries that no answer has confirmed yet: a status-0 whose detail
       names one of them is a DELAYED answer, not progress for the boundary it happens to land in. */
    const pendingProgress = boundaries
      .filter(x => x.id !== b.id && x.progressDue && !x.progressConfirmed)
      .map(x => ({ id: x.id, seq: x.progressSeq, frame: x.progressFrame }));
    for (const f of all) {
      if (reported.has(f.seq)) continue;
      reported.add(f.seq);
      const ctx = {
        object: obj,
        pendingProgress,
        alreadyProgressAcked: b.responses.some(r => r.class === C.EXPECTED_ACK && r.detail === b.progressSeq),
      };
      const rec = classifyFrame(f, b, ctx);
      b.responses.push(rec); responses.push(rec);
    }
    if (b.responses.length === 0) {
      const nr = { class: C.NO_RESPONSE, boundaryKind: b.kind, boundaryId: b.id, frameNo: b.frameNo,
                   dataSeq: b.dataSeq, atMs: b.closedAtMs, relMs: b.closedAtMs - b.startMs,
                   reason: 'nothing arrived within the ' + (b.endMs - b.startMs) + ' ms window' };
      b.responses.push(nr); responses.push(nr);
    }
    /* A progress point counts as confirmed when a status-0 naming it arrived, early or late. */
    for (const bb of boundaries) {
      if (!bb.progressDue) continue;
      bb.progressConfirmed = responses.some(r =>
        r.detail === bb.progressSeq && r.boundaryKind !== B.END && r.boundaryKind !== B.BEGIN &&
        (r.class === C.EXPECTED_ACK || r.class === C.DELAYED_RESPONSE));
    }
    lastEndMs = b.closedAtMs;
    lastSilent = (b.responses.length === 1 && b.responses[0].class === C.NO_RESPONSE);
    return b;
  }
  function firstOf(b, cls) { return b.responses.find(r => r.class === cls) || null; }
  function nakIn(b) {
    return b.responses.find(r => r.class === C.EXPECTED_NAK ||
                                 r.class === C.AMBIGUOUS_RESPONSE && r.status === 1 ||
                                 (r.class === C.DELAYED_RESPONSE && r.status === 1)) || null;
  }

  /* ---- session (uid-core rules preserved verbatim: tag, 12-byte UID, generation) ------------------ */
  function openSession() {
    if (!sess) return { ok: false, reason: 'no session config supplied (uid/sid/gen)' };
    if (!Array.isArray(sess.uid) || sess.uid.length !== 12) return { ok: false, reason: 'session.uid must be 12 bytes' };
    if (!Number.isInteger(sess.sid) || sess.sid < 1 || sess.sid > 127) return { ok: false, reason: 'session.sid must be 1..127' };
    if (!Number.isInteger(sess.gen) || sess.gen < 1 || sess.gen > 0xFFFF) return { ok: false, reason: 'session.gen must be 1..65535' };

    send('TARGET_TX', ID_UP, U.buildTarget(sess.uid, sess.sid, sess.gen, 0));
    let b = closeBoundary(openBoundary(B.BEGIN, { label: 'TARGET' }));
    let ans = b.responses.find(r => r.bytes && r.bytes[0] === U.STS_SESSION) ||
              b.responses.find(r => r.bytes && r.bytes[0] === 1) || null;
    note('SESSION', 'TARGET -> ' + (ans ? ans.reason + ' / ' + (ans.text || '') : 'no answer'));
    if (!ans) return { ok: false, reason: 'TARGET unanswered' };
    if (ans.bytes[0] === 1) return { ok: false, reason: 'TARGET refused: ' + (ans.text || '') };
    if (ans.bytes[1] === 0) return { ok: true, reason: 'session already open (8B 00)' };
    if (ans.bytes[1] === 3) return { ok: false, reason: 'SES_STALE_GEN: the node is ahead of our generation' };
    if (ans.bytes[1] !== 1) return { ok: false, reason: 'TARGET answered ' + (ans.text || '') };

    for (let rep = 0; rep < 2; rep++) {
      send('UID_LO_TX', ID_UP, U.buildUidLo(sess.uid, sess.sid));
      bus.sleep(45);
      send('UID_LO_TX', ID_UP, U.buildUidLo(sess.uid, sess.sid));
      bus.sleep(45);
      send('UID_HI_TX', ID_UP, U.buildUidHi(sess.uid, sess.sid));
      bus.sleep(45);
      send('UID_HI_TX', ID_UP, U.buildUidHi(sess.uid, sess.sid));
      bus.sleep(45);
    }
    for (let round = 0; round < 3; round++) {
      b = closeBoundary(openBoundary(B.BEGIN, { label: 'SESSION_ACCEPT' }));
      const acc = b.responses.find(r => r.bytes && r.bytes[0] === U.STS_SESSION && r.bytes[1] === U.SES_ACCEPT);
      if (acc) { note('SESSION', 'session open (8B 00 SES_ACCEPT)'); return { ok: true, reason: 'accepted' }; }
      const rej = b.responses.find(r => r.bytes && r.bytes[0] === U.STS_SESSION && r.bytes[1] !== 1);
      if (rej) return { ok: false, reason: 'session refused: ' + (rej.text || '') };
    }
    return { ok: false, reason: 'no SES_ACCEPT after the UID halves' };
  }

  /* ---- BEGIN: protocol pending state only; STORE_Begin() is NOT called here ----------------------- */
  function sendBegin() {
    const len = obj.data.length;
    const crc = (obj.crc === undefined) ? crc32(obj.data) : obj.crc;
    const big = len > 0xFFFF;
    const frame = big
      ? [OP.BEGIN2, obj.kind, len & 255, (len >>> 8) & 255, (len >>> 16) & 255, (len >>> 24) & 255, 0, 0]
      : [OP.BEGIN, obj.kind, len & 255, (len >> 8) & 255, crc & 255, (crc >>> 8) & 255,
         (crc >>> 16) & 255, (crc >>> 24) & 255];
    for (let t = 0; t < beginTries; t++) {
      const b = openBoundary(B.BEGIN, { label: 'BEGIN try ' + (t + 1) });
      if (t === 0) send('BEGIN_TX', ID_UP, frame);
      else { send('BEGIN_TX', ID_UP, frame); }
      closeBoundary(b);
      const ack = firstOf(b, C.EXPECTED_ACK);
      const nak = nakIn(b);
      if (nak) { aborted = { where: 'BEGIN', record: nak }; return { ok: false, nak }; }
      if (ack) { beginAck = ack; return { ok: true, ack }; }
      note('BEGIN', 'attempt ' + (t + 1) + ' unanswered - not treated as success');
    }
    return { ok: false, nak: null };
  }

  /* ---- DATA: one boundary per burst, frame 0 alone, and the final partial burst ------------------- */
  function sendDataFrame(i) {
    const d = obj.data, off = i * 6;
    const fr = [OP.DATA, dataSeq & 0xFF, 0, 0, 0, 0, 0, 0];   /* exactly 8 bytes: DATA is a DLC-8 frame */
    for (let k = 0; k < 6 && off + k < d.length; k++) fr[2 + k] = d[off + k];
    send('DATA_TX', ID_UP, fr);
    sentData++; dataSeq = (dataSeq + 1) & 0xFF;
    return fr;
  }
  function runGroup(first, last, kind) {
    /* The firmware acks every 16 ACCEPTED frames (proto.c:614-618) and the detail is the next expected
       sequence, i.e. the 1-based index of the frame just stored, mod 256. A 12-frame boundary therefore
       contains at most one such point; record which one, so an ACK can be checked against it. */
    let progressDue = false, progressSeq = null, progressFrame = null;
    for (let i = first; i <= last; i++) {
      if ((i + 1) % 16 === 0) { progressDue = true; progressFrame = i + 1; progressSeq = (i + 1) & 0xFF; }
    }
    const b = openBoundary(kind, { frameNo: last + 1, firstFrame: first, lastFrame: last,
                                   progressDue, progressSeq, progressFrame });
    /* 8-byte standard frame at 500 kbit/s is ~0.22-0.27 ms; 0.3 ms/frame is a safe upper bound. An answer
       that arrives before a multi-frame burst could physically have been transmitted cannot belong to it. */
    b.burstMs = (last - first + 1) * 0.3;
    for (let i = first; i <= last; i++) sendDataFrame(i);
    b.dataSeq = (dataSeq + 255) & 0xFF;
    closeBoundary(b);
    const nak = nakIn(b);
    if (nak) { aborted = aborted || { where: kind, record: nak }; }
    return b;
  }

  /* ---- run --------------------------------------------------------------------------------------- */
  function run() {
    note('START', 'windowMs=' + windowMs + ' burst=' + burst);
    const report = { windowMs, burst, object: obj ? { kind: obj.kind, index: obj.index, len: obj.data.length,
                     frames: Math.ceil(obj.data.length / 6) } : null,
                     session: null, begin: null, boundaries, responses, events, aborted: null,
                     ended: false, sentData: 0, analysis: null };

    if (!obj || !obj.data || typeof obj.data.length !== 'number' || obj.data.length === 0) {
      note('ERROR', 'no object data supplied');
      report.analysis = { verdict: 'INCONCLUSIVE', reason: 'no object supplied' };
      return report;
    }

    if (!cfg.skipSession) {
      const s = openSession();
      report.session = s;
      note('SESSION', 'session result: ' + (s.ok ? 'open' : 'NOT open') + ' - ' + s.reason);
      if (!s.ok) {
        report.analysis = { verdict: 'INCONCLUSIVE', reason: 'session not established: ' + s.reason,
                            earliestKnownFailure: null, earliestPossibleFailure: null };
        return report;
      }
    } else {
      report.session = { ok: true, reason: 'skipped by configuration (caller asserts a live session)' };
      note('SESSION', 'skipped: caller asserts a live session');
    }

    const bg = sendBegin();
    report.begin = { ok: bg.ok, ack: bg.ack || null, nak: bg.nak || null };
    if (!bg.ok) {
      report.analysis = analyse(report, bg.nak ? 'BEGIN_REFUSED' : 'BEGIN_UNANSWERED');
      return report;
    }

    const frames = Math.ceil(obj.data.length / 6);
    runGroup(0, 0, B.DATA0);                                  /* frame 0 alone: STORE_Begin() verdict */
    if (!aborted) {
      for (let i = 1; i < frames && !aborted; i += burst) {
        const last = Math.min(i + burst - 1, frames - 1);
        const partial = (last - i + 1) < burst;
        runGroup(i, last, (last === frames - 1 && partial) ? B.TAIL : B.BURST);
      }
    }
    report.sentData = sentData;

    if (aborted) {
      note('ABORT', 'stopped after a ' + (aborted.record.class === C.EXPECTED_NAK ? 'NAK' : 'delayed NAK') +
                    ' at ' + aborted.where + ' (detail ' + (aborted.record.detail === undefined ? '-' : aborted.record.detail) +
                    '); no END is sent after a known abort');
      report.aborted = { where: aborted.where, detail: aborted.record.detail === undefined ? null : aborted.record.detail,
                         class: aborted.record.class, boundaryId: aborted.record.boundaryId };
      report.analysis = analyse(report, 'DATA_ABORT');
      return report;
    }

    /* END is only sent when every DATA frame was accepted and no abort is known. */
    const len = obj.data.length;
    const crc = (obj.crc === undefined) ? crc32(obj.data) : obj.crc;
    const endFrame = [OP.END, 0, 0, 0, 0, 0, sess ? sess.sid : 0, 0];
    if (len > 0xFFFF) { endFrame[1] = crc & 255; endFrame[2] = (crc >>> 8) & 255; endFrame[3] = (crc >>> 16) & 255; endFrame[4] = (crc >>> 24) & 255; endFrame[5] = 1; }
    for (let w = 0; w < endWindows; w++) {
      const b = openBoundary(B.END, { label: 'END window ' + (w + 1) });
      if (w === 0) send('END_TX', ID_UP, endFrame);
      closeBoundary(b);
      if (firstOf(b, C.EXPECTED_ACK) || nakIn(b)) break;
    }
    ended = true;
    report.ended = true;
    report.analysis = analyse(report, 'COMPLETED');
    return report;
  }

  /* ---- analysis: the first failure versus its consequences ---------------------------------------- */
  function inferPath(rec) {
    const d = rec.detail, k = rec.boundaryKind;
    if (k === B.BEGIN) {
      if (d === 10) return { cause: 'BEGIN refused: no confirmed session (NAK_NO_SESSION)', identifiable: true };
      if (d === 11) return { cause: 'BEGIN refused: session id mismatch (NAK_BAD_SESSION)', identifiable: true };
      if (d === 7)  return { cause: 'BEGIN refused: transfer owned by the other carrier', identifiable: true };
      return { cause: 'BEGIN refused with detail ' + d, identifiable: false };
    }
    if (k === B.DATA0) {                    /* the only frame that can carry STORE_Begin()'s verdict */
      if (d === 9) return { cause: 'STORE_Begin() rc 9 - no safe block run, or the erase was refused ' +
                                   '(store.c:583-600); nothing was dropped or committed', identifiable: true };
      if (d === 2) return { cause: 'STORE_Begin() rc 2 - zero length or a kind outside FONT..BG ' +
                                   '(store.c:540-541)', identifiable: true };
      return { cause: 'NAK ' + d + ' on the first DATA is not a STORE_Begin() code (2 or 9): it cannot be ' +
                            'attributed to the store', identifiable: false };
    }
    if (k === B.BURST || k === B.TAIL) {
      if (d === 6) return { cause: 'STORE_Data() rc 6 - a 2048-byte page program was refused ' +
                                   '(store.c:634-638); the object is aborted', identifiable: true };
      if (d === 7) return { cause: 'abort symptom: !STORE_Busy() -> ack(1,7) (proto.c:551-555). The transfer ' +
                                   'was ALREADY dead; this is not the first cause', identifiable: false };
      if (d === 9) return { cause: 'NAK 9 here is the gap gate (proto.c:580) - only armed after a resumable ' +
                                   'sender asks for progress', identifiable: false };
      return { cause: 'NAK ' + d + ' is not produced by STORE_Data() (only 6 and 7 are): ambiguous', identifiable: false };
    }
    if (k === B.END) {
      if (d === 5) return { cause: 'STORE_End() rc 5 - length or CRC-32 mismatch (store.c:664-673)', identifiable: true };
      if (d === 6) return { cause: 'STORE_End() rc 6 - final page write or directory commit refused ' +
                                   '(store.c:674-679, 707-727)', identifiable: true };
      if (d === 8) return { cause: 'STORE_End() rc 8 - directory full (store.c:704-705)', identifiable: true };
      if (d === 7) return { cause: 'NAK 7 at END is EITHER STORE_End() rc 7 (nothing open, store.c:662-663) OR a ' +
                                   'late DATA NAK 7 (proto.c:553): identical bytes, not separable from this frame', identifiable: false };
      return { cause: 'END refused with detail ' + d, identifiable: false };
    }
    return { cause: 'NAK outside a known boundary', identifiable: false };
  }

  function analyse(report, phase) {
    const naks = responses.filter(r => r.class === C.EXPECTED_NAK ||
                                       (r.class === C.DELAYED_RESPONSE && r.status === 1));
    const silences = responses.filter(r => r.class === C.NO_RESPONSE &&
                                           (r.boundaryKind === B.DATA0 || r.boundaryKind === B.BURST ||
                                            r.boundaryKind === B.TAIL));
    const firstNak = naks.length ? naks[0] : null;
    const firstSilence = silences.length ? silences[0] : null;

    const out = { phase, verdict: 'INCONCLUSIVE', firstNak: null, laterNak7: null, path: null,
                  earliestKnownFailure: null, earliestPossibleFailure: null, candidates: [] };

    if (firstNak) {
      out.firstNak = { detail: firstNak.detail === undefined ? null : firstNak.detail,
                       boundaryKind: firstNak.boundaryKind, frameNo: firstNak.frameNo, atMs: firstNak.atMs,
                       class: firstNak.class, bytes: firstNak.bytes };
      out.path = inferPath(firstNak);
    }
    const later7 = naks.find(r => r !== firstNak && r.detail === 7);
    if (later7) {
      out.laterNak7 = { boundaryKind: later7.boundaryKind, frameNo: later7.frameNo, atMs: later7.atMs,
                        note: 'a later NAK 7 is a consequence, never the original failure' };
    }

    const known = firstNak || firstSilence;
    if (known) {
      out.earliestKnownFailure = {
        boundaryKind: known.boundaryKind, boundaryId: known.boundaryId, frameNo: known.frameNo,
        dataSeq: known.dataSeq === undefined ? null : known.dataSeq, atMs: known.atMs, class: known.class,
        detail: known.detail === undefined ? null : known.detail,
        directlyObserved: known.class !== C.NO_RESPONSE,
        note: known.reason,
      };
    }
    const possible = (firstNak && firstSilence && firstSilence.atMs < firstNak.atMs) ? firstSilence
                   : (firstSilence || firstNak);
    if (possible) {
      out.earliestPossibleFailure = {
        boundaryKind: possible.boundaryKind, boundaryId: possible.boundaryId, frameNo: possible.frameNo,
        atMs: possible.atMs, class: possible.class,
        directlyObserved: possible.class !== C.NO_RESPONSE,
        reason: possible.class === C.NO_RESPONSE
          ? 'this boundary produced no answer at all: any failure whose answer was dropped here is invisible'
          : 'first answer that was not a success',
      };
    }

    const nakAt = (k, d) => !!(firstNak && firstNak.boundaryKind === k && firstNak.detail === d);
    out.candidates = [
      { cause: 'STORE_Begin() refused the object on the first DATA frame',
        status: nakAt(B.DATA0, 9) || nakAt(B.DATA0, 2) ? 'OBSERVED_AND_IDENTIFIABLE'
              : (firstNak && firstNak.boundaryKind === B.DATA0 ? 'OBSERVED_BUT_AMBIGUOUS'
              : (firstSilence && firstSilence.boundaryKind === B.DATA0 ? 'POSSIBLE_ANSWER_LOST' : 'NOT_OBSERVED')) },
      { cause: 'STORE_Data() refused a page during later DATA',
        status: nakAt(B.BURST, 6) || nakAt(B.TAIL, 6) ? 'OBSERVED_AND_IDENTIFIABLE'
              : (firstNak && firstNak.detail === 7 ? 'POSSIBLE - the transfer was already dead when first heard'
              : 'NOT_OBSERVED') },
      { cause: 'node produced no answer for a boundary (mailbox submission failure inside the node)',
        status: firstSilence ? 'POSSIBLE_ANSWER_LOST - confirm with the node-side txnom delta' : 'NOT_OBSERVED' },
      { cause: 'dongle or host lost an answer the node did send',
        status: 'NOT_DISTINGUISHABLE here - needs a dongle-side trace' },
      { cause: 'host correlated a delayed answer with the wrong request',
        status: responses.some(r => r.class === C.DELAYED_RESPONSE || r.class === C.AMBIGUOUS_RESPONSE)
                ? 'POSSIBLE - see the DELAYED_RESPONSE / AMBIGUOUS_RESPONSE records' : 'NOT_OBSERVED' },
    ];

    /* What was actually observed on the frame that opens the object - never silently assumed. */
    const d0 = boundaries.find(b => b.kind === B.DATA0);
    if (d0 && d0.responses.length) {
      const r0 = d0.responses[0];
      out.firstDataObservation = r0.class +
        (r0.detail === undefined ? '' : ' detail ' + r0.detail) +
        (r0.class === C.NO_RESPONSE ? '  [the STORE_Begin() verdict was never heard - INCONCLUSIVE]' : '');
    } else if (d0) {
      out.firstDataObservation = C.NO_RESPONSE;
    } else {
      out.firstDataObservation = 'NOT_SENT';
    }

    if (phase === 'COMPLETED') {
      const endBounds = boundaries.filter(b => b.kind === B.END);
      const endAck = endBounds.some(b => b.responses.some(r => r.class === C.EXPECTED_ACK));
      const endNakRec = endBounds.map(nakIn).find(Boolean);
      if (endAck && endNakRec) {
        out.verdict = 'END_AMBIGUOUS';
        out.path = { cause: 'an ACK and a NAK arrived in the END window: the ACK may be this END, the NAK may ' +
                            'be a late DATA answer - not separable', identifiable: false };
      } else if (endAck) {
        out.verdict = 'COMMITTED';
      } else if (endNakRec) {
        out.verdict = 'END_REFUSED';
        out.path = inferPath(endNakRec);
      } else {
        out.verdict = 'INCONCLUSIVE_NO_END_ANSWER';
      }
    } else if (phase === 'DATA_ABORT') {
      if (firstNak && out.path && out.path.identifiable) out.verdict = 'FIRST_FAILURE_IDENTIFIED';
      else if (firstNak && firstNak.detail === 7) out.verdict = 'ABORT_SYMPTOM_ONLY';
      else out.verdict = 'FIRST_FAILURE_AMBIGUOUS';
    } else if (phase === 'BEGIN_REFUSED') {
      out.verdict = 'BEGIN_REFUSED';
    } else {
      out.verdict = 'BEGIN_UNANSWERED';
    }
    return out;
  }

  return { run, boundaries, responses, events };
}

/* ------------------------------------------------------------------ rendering ----------------------- */
function summarise(report) {
  const L = [];
  const a = report.analysis || {};
  L.push('window ' + report.windowMs + ' ms, burst ' + report.burst +
         (report.object ? ', object kind ' + report.object.kind + ' index ' + report.object.index +
          ', ' + report.object.len + ' B = ' + report.object.frames + ' DATA frames' : ''));
  L.push('verdict: ' + (a.verdict || '?'));
  if (a.path) L.push('  path              : ' + a.path.cause + (a.path.identifiable ? '  [identifiable]' : '  [NOT identifiable]'));
  if (a.earliestKnownFailure) {
    const k = a.earliestKnownFailure;
    L.push('  earliest observed : ' + k.class + ' at ' + k.boundaryKind + ' boundary ' + k.boundaryId +
           (k.frameNo ? ' (frame ' + k.frameNo + ')' : '') + ' +' + k.atMs + ' ms' +
           (k.detail === null ? '' : ' detail ' + k.detail) +
           (k.directlyObserved ? '' : '  [inferred]'));
  }
  if (a.earliestPossibleFailure) {
    const p = a.earliestPossibleFailure;
    L.push('  earliest possible : ' + p.class + ' at ' + p.boundaryKind + ' boundary ' + p.boundaryId +
           ' +' + p.atMs + ' ms');
  }
  if (a.laterNak7) {
    L.push('  later NAK 7       : ' + a.laterNak7.boundaryKind + ' frame ' + a.laterNak7.frameNo +
           ' (consequence only)');
  }
  for (const c of (a.candidates || [])) L.push('  - ' + c.cause + ': ' + c.status);
  const counts = {};
  for (const r of report.responses) counts[r.class] = (counts[r.class] || 0) + 1;
  L.push('responses: ' + (Object.keys(counts).sort().map(k => k + '=' + counts[k]).join(' ') || 'none') +
         '   (total ' + report.responses.length + ')');
  return L;
}

module.exports = {
  C, B, OP, ID_UP, ID_DOWN,
  crc32, classifyFrame,
  createDiagnostic, summarise, needBus,
};
