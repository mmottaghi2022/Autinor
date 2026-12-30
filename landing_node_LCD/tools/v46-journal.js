/*
 *  v46-journal.js -- the persistent V4.6 batch journal (tools\out\v46-journal.json).
 *
 *  Written by tools/lcd-can-v46-upload.js while a broadcast batch runs, closed when it ends.
 *  A journal whose state is still 'running' means the batch did NOT close (host restart, killed
 *  process, lost dongle): the batch must NOT be resumed and its outcome is NOT success.  The next run
 *  refuses to start until it is reconciled (--recover / POST /v46/recover), which re-runs the same
 *  plan from scratch: SID re-assignment, session re-open, an OP_BATCH check of every node and a
 *  generation newer than the one the node persisted - i.e. reconciliation against the real node state,
 *  never a continuation of the old one.
 *
 *      node work/v36/host/v46-journal.test.js
 */
'use strict';

const fs = require('fs');

const FORMAT = 1;

/** Build a journal snapshot from the engine state (tools/v46-batch.js state()). */
function make(info, st, now) {
  return {
    format: FORMAT,
    batch: info.batch,
    state: 'running',
    ok: null,
    phase: st ? st.phase : 'new',
    error: st ? (st.error || '') : '',
    plan: info.plan,
    session: info.session,
    pack: info.pack || null,
    attempt: { first: info.attemptFirst || 0, last: st ? st.att : 0 },
    sentFrames: st ? st.sentFrames : 0,
    sentBytes: st ? st.sentBytes : 0,
    totalBytes: st ? st.totalBytes : 0,
    nodes: st ? st.nodes.map(function (n) {
      return { uid: n.uidHex, sid: n.sid, sidOk: n.sidOk, session: n.session || '',
               ackSeq: n.ackSeq, progress: n.progress, end2: n.end2, nak: n.nak };
    }) : (info.nodes || []),
    started: info.started || now,
    updated: now,
    closed: '',
  };
}

/** Close a journal: state 'closed' plus the outcome. Never leaves state 'running'. */
function close(j, ok, error, now) {
  const c = Object.assign({}, j);
  c.state = 'closed';
  c.ok = !!ok;
  c.error = error ? String(error) : '';
  c.updated = now;
  c.closed = now;
  return c;
}

function isOpen(j) { return !!(j && j.state === 'running'); }

function read(file) {
  if (!fs.existsSync(file)) return null;
  try {
    const j = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!j || j.format !== FORMAT) return null;
    return j;
  } catch (e) { return null; }
}

/** write atomically: tmp file then rename, so a reader never sees half a journal */
function write(file, j) {
  try {
    const tmp = file + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(j, null, 1));
    fs.renameSync(tmp, file);
    return true;
  } catch (e) { return false; }
}

module.exports = { FORMAT, make, close, isOpen, read, write };
