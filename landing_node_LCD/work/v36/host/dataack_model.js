/*
 *  dataack_model.js -- model of putObject()'s DATA-phase acknowledgement sampling.
 *
 *  Faithful to tools/lcd-can-v36-upload.js:150-171 (reader -> frames[] with a monotonic seq), :237-250 (ask),
 *  :400-414 (burst loop, watermark `mark`, boundary filter) and :419-431 (END window = LAST status 0/1 frame).
 *  Two modes: `newLogic: false` = the production code as it is, `true` = the proposed patch.
 *
 *  The point of the model is to answer one question with evidence: can the *sampling point* exclude the answer
 *  to DATA frame 0? (Answer: no - see dataack.test.js S1/S2. The loss must happen before the frame reaches the
 *  host, which is what ican_tx()'s three mailboxes do inside the node.)
 */
'use strict';

function hex(b) { return b.map(x => x.toString(16).padStart(2, '0').toUpperCase()).join(' '); }
const ACK = [0, 0];                 // status 0 = ACK
const BEGIN_RC9 = [1, 9];           // NAK 9 = STORE_Begin() refused (alloc/erase)
const NOT_OPEN = [1, 7];            // NAK 7 = no transfer open (every DATA frame after a failed Begin)
const NOT_OPEN_ = [1, 7];

/**
 * @param {object} cfg
 *   len        object length in bytes (6 bytes per DATA frame)
 *   burst      frames per burst before a check (default 12)
 *   gap        ms slept before each boundary check (default 4)
 *   primeMs    ms of prime() before each burst (default 25)
 *   probeMs    ms the patch waits after DATA frame 0 (default 120)
 *   newLogic   true = patched sampling
 *   preloaded  answers already in frames[] when the phase starts (stale, from an earlier object)
 *   answers    [{at, bytes}] answers scheduled at ms after the phase started
 */
function simulate(cfg) {
  const len = cfg.len, burst = cfg.burst || 12;
  const gap = cfg.gap === undefined ? 4 : cfg.gap;
  const primeMs = cfg.primeMs === undefined ? 25 : cfg.primeMs;
  const probeMs = cfg.probeMs === undefined ? 120 : cfg.probeMs;
  const useNew = !!cfg.newLogic;

  let t = 0, seq = 0;
  const frames = [];
  const lines = [];
  for (const b of (cfg.preloaded || [])) frames.push({ seq: ++seq, id: 0x2A1, bytes: b, at: 0 });
  const answers = (cfg.answers || []).map(a => ({ at: a.at, bytes: a.bytes, done: false }));

  const cursor = () => seq;
  function deliverUpTo(tNow) {
    for (const a of answers) {
      if (!a.done && a.at <= tNow) { a.done = true; frames.push({ seq: ++seq, id: 0x2A1, bytes: a.bytes, at: a.at }); }
    }
  }
  function pick(from, nakOnly) {
    deliverUpTo(t);
    return frames.filter(f => f.seq > from && f.id === 0x2A1 && (!nakOnly || f.bytes[0] === 1));
  }

  let s = 0, sent = 0, nak = null, mark = cursor(), said0 = false;
  const fr0Mark = mark, t0 = 0;
  let sentFrames = 0;

  for (let off = 0; off < len && !nak; off += 6) {
    if (sent % burst === 0) t += primeMs;                 // await prime()
    sentFrames++;
    s = (s + 1) & 255; sent++;                            // send(0x2A0, fr)

    if (useNew && sent === 1) {                           // the patch: read the answer to the opening frame
      t += probeMs;
      const a0 = pick(fr0Mark, true);
      if (a0.length) {
        lines.push('DATA#0 <- 0x2A1 ' + hex(a0[0].bytes) + '  rx#' + a0[0].seq + '  +' + (a0[0].at - t0) +
                   ' ms  NAK ' + a0[0].bytes[1] + '  STORE_Begin rc=' + a0[0].bytes[1]);
        nak = 'NAK ' + a0[0].bytes[1]; said0 = true;
        break;                                            // no END
      }
    }

    if (sent % burst === 0) {                             // the production boundary check
      t += gap;
      const a = pick(mark, true);
      mark = cursor();
      if (a.length) {
        lines.push('DATA <- 0x2A1 ' + hex(a[0].bytes) + '  at +' + a[0].at + ' ms  NAK ' + a[0].bytes[1]);
        nak = 'NAK ' + a[0].bytes[1];
      }
    }
  }

  if (nak) {
    if (!said0) lines.push('DATA: ' + nak + ' - retrying the object');
    return { nak: nak, lines: lines, sentFrames: sentFrames, ended: false, committed: false,
             endStatus: null, endDetail: null, tEnd: t };
  }

  // END: quiet gap + prime, then a 400 ms window in which the LAST status 0/1 frame wins
  t += gap + primeMs;
  const c = cursor();
  t += 400;
  const a = pick(c, false);
  const last = a.length ? a[a.length - 1] : null;
  return { nak: null, lines: lines, sentFrames: sentFrames, ended: true,
           committed: !!(last && last.bytes[0] === 0),
           endStatus: last ? last.bytes[0] : null, endDetail: last ? last.bytes[1] : null, tEnd: t };
}

module.exports = { simulate, hex, ACK, BEGIN_RC9, NOT_OPEN, NOT_OPEN_ };
