/*
 *  v46_slot_model.js -- V4.6 slotted broadcast answers and the server silence window.
 *
 *  Mirrors the rule implemented in app/proto.c (slotted_send / resp_tick):
 *      a node with SID n answers a broadcast-triggered event after (n - 1) x RESP_SLOT_MS.
 *  The model checks, for every node count N = 1..BATCH_MAX_NODES:
 *      - every SID has its own start time, and the frame intervals never overlap;
 *      - the worst case of a node (three pending answers: ACK, NAK/END2, OP_BATCH) still fits
 *        inside one slot;
 *      - the server window formula covers the last node's last frame plus a guard;
 *      - an answer from an earlier round (round/token mismatch) is rejected, a missing SID is
 *        reported explicitly.
 *  Run:  node firmware_4\tests\model\v46_slot_model.js
 */
'use strict';

const RESP_SLOT_MS = 3;          /* app/proto.h */
const BATCH_MAX_NODES = 64;      /* app/proto.h */
const FRAME_MS = 0.26;           /* one 8-byte CAN frame at 500 kbit/s */
const RSP_N = 3;                 /* pending answers per node: 0 ACK, 1 NAK/END2, 2 batch */
const GUARD_MS = 1;              /* server tolerance */

let checks = 0, failures = 0;
function check(cond, what) { checks++; if (!cond) { failures++; console.log('  FAIL: ' + what); } }

/* server window: from the broadcast frame to the end of the last node's last answer */
function windowMs(n) {
  return (n - 1) * RESP_SLOT_MS + RSP_N * FRAME_MS + GUARD_MS;
}
/* the simulated answers of one broadcast: [{sid, t0, t1}] for the worst case */
function answers(n) {
  const out = [];
  for (let sid = 1; sid <= n; sid++) {
    const t0 = (sid - 1) * RESP_SLOT_MS;
    for (let k = 0; k < RSP_N; k++) out.push({ sid, t0: t0 + k * FRAME_MS, t1: t0 + (k + 1) * FRAME_MS });
  }
  return out;
}

for (let n = 1; n <= BATCH_MAX_NODES; n++) {
  const a = answers(n).sort((x, y) => x.t0 - y.t0);
  /* 1. no two frames overlap (same CAN id 0x2A1: an overlap would destroy both) */
  let overlap = false;
  for (let i = 1; i < a.length; i++) if (a[i].t0 < a[i - 1].t1) overlap = true;
  check(!overlap, 'N=' + n + ': no two answers overlap in time');
  /* 2. the worst case of one node fits in its slot (3 x 0.26 ms < 3 ms) */
  check(RSP_N * FRAME_MS < RESP_SLOT_MS, 'N=' + n + ': ' + RSP_N + ' pending answers fit one slot');
  /* 3. the window formula covers the last frame of the last node */
  const last = Math.max.apply(null, a.map(x => x.t1));
  check(windowMs(n) >= last, 'N=' + n + ': window ' + windowMs(n).toFixed(2) + ' ms >= last answer ' + last.toFixed(2) + ' ms');
  /* 4. every SID has a unique start time */
  const starts = new Set(a.filter(x => x.t0 % RESP_SLOT_MS === 0).map(x => x.t0));
  check(starts.size === n, 'N=' + n + ': ' + n + ' distinct slots');
}

/* the rule is SID-1, not SID & 15: SID 1 and SID 17 must differ */
check((1 - 1) * RESP_SLOT_MS !== (17 - 1) * RESP_SLOT_MS, 'slot = SID - 1 (SID 1 and SID 17 differ; SID & 15 would collide)');
/* the numbers the host needs */
const table = [1, 2, 3, 8, 64].map(n => n + ':' + windowMs(n).toFixed(2));
console.log('  window ms (N:value) = ' + table.join('  '));

/* attribution: an answer is accepted only with the current round and token */
function accept(ans, round, token) {
  return ans && ans.status === 9 && ans.round === round && ans.token === token;
}
const cur = { status: 9, round: 5, token: 0x1234 };
check(accept(cur, 5, 0x1234), 'an answer of the current round is accepted');
check(!accept({ status: 9, round: 4, token: 0x1234 }, 5, 0x1234), 'an answer from the previous round is rejected');
check(!accept({ status: 9, round: 5, token: 0x9999 }, 5, 0x1234), 'same round, other token: rejected');

/* missing answers are reported per SID (server side of a round) */
function round(collected, n) {
  const got = new Set(collected.map(x => x.sid));
  const missing = [];
  for (let s = 1; s <= n; s++) if (!got.has(s)) missing.push(s);
  return missing;
}
check(JSON.stringify(round([{ sid: 1 }, { sid: 3 }], 3)) === '[2]', 'a missing SID is reported explicitly');
check(JSON.stringify(round([{ sid: 1 }, { sid: 2 }, { sid: 3 }], 3)) === '[]', 'all answered: nothing missing');

console.log('  ' + checks + ' checks, ' + failures + ' failure(s)');
console.log(failures ? 'RESULT: ' + failures + ' FAILED' : 'RESULT: all pass');
process.exit(failures ? 1 : 0);
