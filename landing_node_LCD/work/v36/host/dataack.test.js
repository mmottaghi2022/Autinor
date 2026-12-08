/*
 *  dataack.test.js -- the five required scenarios for the first-DATA acknowledgement, plus two that resolve
 *  the reported inconsistency.
 *
 *      node work/v36/host/dataack.test.js          exit 0 = all pass
 *
 *  Pure simulation: no socket, no serial port, no CAN frame, no NAND. The model mirrors
 *  tools/lcd-can-v36-upload.js:150-171, :400-414 and :419-431 (see dataack_model.js).
 */
'use strict';
const { simulate, ACK, BEGIN_RC9, NOT_OPEN } = require('./dataack_model.js');

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail) {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail ? '   [' + String(detail).slice(0, 200) + ']' : '')); }
}
const LEN = 1625;                       // object #1: 271 DATA frames
const FRAMES = Math.ceil(LEN / 6);

console.log('object: ' + LEN + ' B = ' + FRAMES + ' DATA frames, burst 12, gap 4 ms, prime 25 ms\n');
function show(tag, r) {
  console.log(tag + ': nak=' + (r.nak || '-') +
              ' sent=' + r.sentFrames + '/' + FRAMES +
              ' end=' + (r.ended ? ('status ' + r.endStatus + ' detail ' + r.endDetail) : 'not sent') +
              ' t=' + r.tEnd + 'ms');
  r.lines.forEach(l => console.log('    | ' + l));
}

// ---------------------------------------------------------------- S1: NAK arrives BEFORE the first boundary
{
  const cfg = { len: LEN, answers: [{ at: 2, bytes: BEGIN_RC9 }] };   // 2 ms after DATA#0
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S1 old', oldR); show('S1 new', newR);

  ok('S1 old sampler DOES see a delivered NAK before the boundary', oldR.nak === 'NAK 9', oldR.nak);
  ok('S1 old: it is found at the first boundary, i.e. after 12 frames', oldR.sentFrames === 12, oldR.sentFrames);
  ok('S1 new: found immediately, after 1 frame', newR.nak === 'NAK 9' && newR.sentFrames === 1, newR.sentFrames);
  ok('S1 new: the raw frame, rx#, delay and rc are printed',
     newR.lines.length === 1 && /DATA#0 <- 0x2A1 01 09 .* rx#\d+ .*\+2 ms .*rc=9/.test(newR.lines[0]),
     newR.lines.join(' / '));
  ok('S1 new: no END is sent after a confirmed first-DATA NAK', newR.ended === false);
}

// ---------------------------------------------------------------- S2: NAK arrives AFTER the first boundary
{
  const cfg = { len: LEN, answers: [{ at: 40, bytes: BEGIN_RC9 }] };  // boundary 1 is at ~29 ms
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S2 old', oldR); show('S2 new', newR);

  ok('S2 old sampler also sees a late NAK, at a later boundary', oldR.nak === 'NAK 9', oldR.nak);
  ok('S2 old: it needed more than one burst', oldR.sentFrames > 12, oldR.sentFrames);
  ok('S2 new: a 120 ms probe still catches it', newR.nak === 'NAK 9' && newR.sentFrames === 1, newR.sentFrames);
}

// ---------------------------------------------------------------- S3: delayed answer from an EARLIER object
{
  const cfg = { len: LEN, preloaded: [NOT_OPEN] };                    // stale 01 07 already in frames[]
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S3 old', oldR); show('S3 new', newR);

  ok('S3 old: the stale frame is NOT taken as a DATA NAK (mark excludes it)', oldR.nak === null);
  ok('S3 old: nor is it adopted by END (that watermark is taken later still)', oldR.endDetail === null,
     oldR.endDetail);
  ok('S3 new: the DATA#0 watermark excludes it as well', newR.nak === null);
  ok('S3 new: the object still reaches END', newR.ended === true);
}

// S3b: an answer that belongs to the previous object but arrives DURING this one - the residual ambiguity
{
  const cfg = { len: LEN, answers: [{ at: 50, bytes: NOT_OPEN }] };    // stale 01 07, 50 ms in
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S3b old', oldR); show('S3b new', newR);

  ok('S3b old: a stale NAK-7 inside the DATA phase is caught by the DATA sampler', oldR.nak === 'NAK 7',
     oldR.nak);
  ok('S3b old: at the second boundary (24 frames already sent)', oldR.sentFrames === 24, oldR.sentFrames);
  ok('S3b new: the same frame is attributed to DATA#0 - documented limit, same retry, 1 frame not 24',
     newR.nak === 'NAK 7' && newR.sentFrames === 1, newR.nak + ' after ' + newR.sentFrames);
}

// S3c: a stale NAK-7 that arrives AFTER the last DATA boundary - this reproduces the observed log exactly
{
  // DATA phase ends at ~667 ms, END's watermark at ~696 ms, its window closes at ~1096 ms
  const cfg = { len: LEN, answers: [{ at: 750, bytes: NOT_OPEN }] };
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S3c old', oldR); show('S3c new', newR);

  ok('S3c old: END reports status 1 detail 7 - exactly "END: NAK 7 - retrying the object"',
     oldR.endStatus === 1 && oldR.endDetail === 7, oldR.endStatus + '/' + oldR.endDetail);
  ok('S3c new: the 120 ms probe shifts the boundary grid, so the last boundary now catches it as a DATA NAK',
     newR.nak === 'NAK 7', newR.nak);
  ok('S3c new: and it is no longer misreported as the END verdict', newR.endStatus === null && newR.endDetail === null,
     newR.endStatus + '/' + newR.endDetail);
}



// ---------------------------------------------------------------- S4: no response at all
{
  const cfg = { len: LEN, answers: [] };
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S4 old', oldR); show('S4 new', newR);

  ok('S4 old: silence produces no DATA line and no verdict', oldR.nak === null && oldR.lines.length === 0);
  ok('S4 new: the probe waits, finds nothing, and does not abort the object',
     newR.nak === null && newR.sentFrames === FRAMES, newR.sentFrames);
  ok('S4 new: 120 ms is added to the object, no more', newR.tEnd - oldR.tEnd === 120, newR.tEnd - oldR.tEnd);
  ok('S4 both: END is sent and reports silence', newR.ended && newR.endStatus === null && newR.endDetail === null);
}

// ---------------------------------------------------------------- S5: successful first DATA acknowledgement
{
  const cfg = { len: LEN, answers: [{ at: 2, bytes: ACK }, { at: 900, bytes: ACK }] };
  const newR = simulate(Object.assign({}, cfg, { newLogic: true }));
  show('S5 new', newR);

  ok('S5 new: a status-0 answer is not treated as a refusal', newR.nak === null);
  ok('S5 new: every DATA frame is still sent', newR.sentFrames === FRAMES, newR.sentFrames);
  ok('S5 new: the object commits on the END ACK', newR.committed === true, newR.endDetail);
}

// ------------------------------------------------- S6: the inconsistency, resolved - a VERY late Begin NAK
{
  // the DATA phase of 271 frames ends at ~667 ms; END's 400 ms window closes at ~1096 ms
  const cfg = { len: LEN, answers: [{ at: 1000, bytes: BEGIN_RC9 }] };
  const oldR = simulate(Object.assign({}, cfg, { newLogic: false }));
  show('S6 old', oldR);

  ok('S6 old: a NAK that arrives after the DATA phase is adopted by the END window', oldR.endDetail === 9,
     oldR.endDetail);
  ok('S6 old: and it would be reported with ITS OWN detail - 9, not 7', oldR.endDetail !== 7);
}

// ---------------------------------------------------------------- summary
console.log('');
console.log('first-DATA acknowledgement tests: ' + pass + ' passed, ' + fail + ' failed');
if (fail) { for (const f of fails) console.log('  FAIL ' + f); process.exit(1); }
console.log('all checks passed');
process.exit(0);
