# V4.6 — Batch SID handshake: UID identity, temporary SID, broadcast batch acknowledgements

**Status:** milestone specification — **revised 2026-12-21**. This revision replaces the earlier
"persistent `id16` / `SETID` provisioning" draft that lived in this file; that draft is withdrawn and
nothing of it is implemented.
**Basis:** the V4.5 bench session (3 nodes on one pair: 100 kbit/s field bus, 500 kbit/s programming
window) and the source as it stands today (`firmware_4/app/proto.h`, `proto.c`, `uid.c`,
`tools/v44-core.js`, `tools/uid-core.js`; allocation audit in §11).

## 0. Architectural principle

> **The STM32 UID identifies the physical node permanently. The server assigns a unique temporary SID
> for the current batch. All subsequent targeted communication uses that SID, while batch-wide
> monitoring uses one broadcast request and independently scheduled SID-attributable responses.**

## 1. Why this milestone exists (what V4.5 costs on the bench)

| # | V4.5 behaviour | cost measured on the bench |
|---|---|---|
| 1 | session open = 3 host frames (`TARGET`, `UID_LO`, `UID_HI`) + 2 answers (`SES_UID`, deferred `SES_ACCEPT`) | the most fragile part of the uploader: TARGET retry loop, 40 ms half gap, ACCEPT window widened 1.5 s → 3 s |
| 2 | the node is addressed by **tag = uid[0..3]** (32 bit) | identification is the only source of node identity; the tag is not an identity (collisions not excluded) |
| 3 | the answer to `PING` (status 2 IDENT) has **no room for an id** (`send_frame` copies 6 payload bytes: model, version, fontslots, masks, mapcount, mode) | a broadcast ping is unattributable → presence is checked **one node at a time**: N × up to 1.5 s |
| 4 | identification (100 kbit/s, `0x7E0`): 16 slots × 40 ms, 3 frames per node (`0x81`, `0x82`, `0x83`) | slot collisions (~18 % of rounds at 3 nodes, almost every round at 64); host-side time clustering cross-paired two nodes into a **phantom 24-hex UID** (seen: uid[0..5] of one node + uid[6..11] of another) |

## 2. Identity model

### 2.1 Permanent identity: the complete STM32 UID (96 bit)

- source: `uid.c` — 96-bit device ID at `0x1FFFF7E8`, three 32-bit words = 12 bytes (`UID_Bytes()`,
  `UID_WORDS 3`, `UID_BYTES 12`);
- on the wire (discovery `0x7E0` `'I'`): `0x81` = `uid[0..5]`, `0x82` = `uid[6..9] · floor · flags`,
  `0x83` = `uid[6..11]` (V4.5). `0x81` + `0x83` = the complete 96-bit UID;
- `UID_Tag()` = `UID_Word(0)` = `uid[0..3]` is a **32-bit correlation handle, not an identity**. It stays
  in the V4.3/V4.4/V4.5 frames (identity block of ACK/NAK/0x8B, targeted PING/PROGRESS) and is valid
  only inside a mapping that was built from the complete UID;
- rule: **never truncate the UID and treat the truncated value as globally unique.**

### 2.2 Temporary runtime identity: the SID

| property | rule |
|---|---|
| width | 16 bit, little-endian |
| values | 1..64 for a batch (`BATCH_MAX_NODES = 64` = the identify `MAX_NODES`); **0 = invalid / unassigned**; > 64 refused by the server allocator |
| storage | **volatile RAM** on the node (`s_rtSid`, `s_rtSidValid`) — never written to settings |
| who assigns | the server, once per batch, after discovery (§3) |
| binding | to the node that owns the complete UID carried in the assignment: the node checks **all 12 UID bytes** before it takes a SID |
| duplicate | the allocator hands each SID out once; two acks naming one SID, or a silent slot while every other slot answers → safe abort (§6) |
| exhaustion | a batch of more than 64 verified nodes is refused **before any frame/session**: `batch exceeds BATCH_MAX_NODES 64` |
| naming | the existing 7-bit host-chosen **session id** (`f[5] & 0x7F` of TARGET, `d7` of UID_LO/UID_HI, `SESSION_MS 5000` expiry) is a different field and stays unchanged. In this document it is always **session id**; the new per-node value is always **SID** |

| Node | Complete STM32 UID | SID |
|---|---|---|
| A | UID-A (12 bytes) | 1 |
| B | UID-B (12 bytes) | 2 |
| C | UID-C (12 bytes) | 3 |

### 2.3 Verified identity before any SID is assigned

1. discovery rounds (`0x7E0` `'I'`, 16 slots × 40 ms, seed + round) until `quiet` rounds find nothing new;
2. a node is accepted only from `0x81` **and** `0x83` in one cluster (20 ms, at most one frame of each
   kind) whose `0x82`, when present, agrees with `0x83` on `uid[6..9]` (the phantom-node rule, already
   tightened in `tools/lcd-can-identify.js`);
3. dedupe by the **complete 24-hex UID**; a candidate that cannot be completed to 96 bits is dropped —
   never padded with another node's half;
4. only a verified 96-bit UID can be assigned a SID.

## 3. Handshake and assignment (100 kbit/s, `0x7E0` channel `'S'`)

Sequence — one pass, before any 500 kbit/s frame:

| step | who | what |
|---|---|---|
| 1 | server | fresh TCP connection at **100 kbit/s** (`C`/`S3`/`O`), rate confirmed by an identity answer (§8) |
| 2 | server | discovery `'I'` rounds → complete UID per node (§2.3) |
| 3 | server | verify the UID list: no duplicates, no ambiguous/phantom entries |
| 4 | server | allocate SIDs 1..N in plan order (`SID = slot + 1`, N ≤ 64) |
| 5 | server | per node: `SID_LO` → `SID_HI` → `SID_SET` (the UID trio, §3.1) |
| 6 | node | verifies all 12 UID bytes, takes the SID, answers `SID_ACK` (§3.1) |
| 7 | server | verifies the complete UID ↔ SID mapping from the acks; a missing/incorrect ack is retried (3×), then the batch is refused |
| 8 | server | wake `'P'` + tag (V4.5, unchanged); close the 100 kbit/s connection; **fresh connection at 500 kbit/s** |
| 9 | server | `TARGET_SID` (§5) and later frames address the node by SID |

### 3.1 Frames on `0x7E0`, `d0 = 'S'` (0x53)

Request sub-commands in `d1 = 0x01..0x7F`, answers carry bit 7 set in `d1` — the same convention the
discovery uses (`d1 = 0x00` request, `0x81/0x82/0x83` answers). Every frame is exactly 8 bytes.

| frame | d0 | d1 | d2 | d3 | d4 | d5 | d6 | d7 |
|---|---|---|---|---|---|---|---|---|
| `SID_LO` | 'S' | 0x01 | uid[0] | uid[1] | uid[2] | uid[3] | uid[4] | uid[5] |
| `SID_HI` | 'S' | 0x02 | uid[6] | uid[7] | uid[8] | uid[9] | uid[10] | uid[11] |
| `SID_SET` | 'S' | 0x03 | SID lo | SID hi | 0 | 0 | 0 | 0 |
| `SID_ACK` | 'S' | 0x83 | SID lo | SID hi | uid[0] | uid[1] | uid[2] | uid[3] |

`SID_ACK` names the SID **and** the 4 most significant UID bytes, so the server can match the
acknowledgement to the UID it read in step 2.

### 3.2 Node rules for `SID_*`

- accept only at the **field rate** (`ICAN_Rate() != 500`; a node in the programming window ignores
  `SID_*`) and only while no session is alive (`!session_alive()`);
- `SID_LO`: `d2..d7 == uid[0..5]` → `s_sidStage = 1`, `s_sidAt = msTimer`; else `s_sidStage = 0`;
- `SID_HI`: `d2..d7 == uid[6..11]` **and** `s_sidStage == 1` **and** `msTimer - s_sidAt ≤ 200 ms` →
  `s_sidStage = 2`; else `s_sidStage = 0`;
- `SID_SET`: `s_sidStage == 2` and `≤ 500 ms` since `SID_HI`, `SID != 0`, `SID ≤ 64` →
  `s_rtSid = SID; s_rtSidValid = 1; s_sidStage = 0;` and `SID_ACK` is sent **once**; otherwise silent,
  and the current SID is left untouched;
- re-assignment is allowed (a new batch): a valid `SID_SET` overwrites `s_rtSid` — this is also how an
  interrupted assignment is repaired;
- `SID_SET` with `SID = 0` = **clear** the SID (no ack; the node stops answering batch requests);
- every rejection is **silent**; a wrong or stale frame can never clear or change a SID except through
  a complete, UID-verified trio.

### 3.3 Server timing, retries, failure

| event | timeout / retry |
|---|---|
| `SID_LO` → `SID_HI` → `SID_SET` spacing | 10 ms |
| `SID_ACK` wait after `SID_SET` | 300 ms (dongle round trip measured 60–460 ms on this bench) |
| retries of the whole trio | 3 |
| after the last retry | the node is **not** enrolled: the batch is refused before any session is opened (`no SID for <uid> - batch not started`); no attempt counter, no store state was touched |
| duplicate-SID evidence | two `SID_ACK`s with the same SID and different uid[0..3], or an ack for a SID never sent → abort the batch (safe failure) |
| interrupted assignment (server dies, operator stops) | the next run starts again at steps 1–5; nodes that already hold a SID are simply re-assigned; nothing else in the node changed |

A SID assignment is never assumed from the fact that the request was transmitted: only the `SID_ACK`
enrols the node, and the server checks SID **and** uid[0..3] against the table built in step 2.

## 4. Broadcast batch request and individual responses (500 kbit/s only)

`OP_BATCH = 0x11` on `0x2A0`; the answer is `STS_BATCH = 9` on `0x2A1`.

| byte | request | answer |
|---|---|---|
| d0 | 0x11 (`OP_BATCH`) | 9 (`STS_BATCH`) |
| d1 | op: 1 PING, 2 PROGRESS, 3 STATUS | op (echo) |
| d2 | round (8 bit, 1..255; 0 = no round) | round (echo) |
| d3 | token lo | SID lo |
| d4 | token hi | SID hi |
| d5 | 0 | token lo |
| d6 | 0 | token hi |
| d7 | 0 | st (op-specific) |

`st` by op:

| op | meaning | st |
|---|---|---|
| 1 PING | presence | 0 |
| 2 PROGRESS | progress of the object currently open on that node, percent | 0..100; 0xFF = no upload open |
| 3 STATUS | node state | 0 idle, 1 session open, 2 uploading, 3 committed (after APPLY), 4 error/aborted |

### 4.1 Collision-free response schedule

```
slot(SID)      = SID - 1                      SID 1..64  →  slot 0..63   (unique by construction)
t_ref          = msTimer stamped in the CAN RX interrupt when the request frame was received
t_answer(SID)  = t_ref + BATCH_GUARD_MS + slot(SID) × BATCH_SLOT_MS
BATCH_GUARD_MS = 2 ms     the request frame is clear of the bus
BATCH_SLOT_MS  = 3 ms     frame (0.26 ms @ 500 kbit/s) + msTimer granularity (1 ms) + guard
```

- **not `SID & 15`**: two SIDs 16 apart would share a slot. Over the allocated range 1..64,
  `SID - 1` gives every active SID its own slot: no hash, no seed, no reliance on CAN arbitration for
  ordering.
- **maximum supported nodes = 64** (`BATCH_MAX_NODES`, the identify `MAX_NODES`): last slot starts at
  2 + 63 × 3 = **191 ms**; the round window is 2 + 64 × 3 = **194 ms** + 10 ms tolerance. The proof that
  the schedule accommodates every node is the bijection `SID → slot = SID - 1` over 1..64, which is
  exactly the range the allocator hands out (§2.2).
- the common time reference is the reception of the single broadcast frame (the frame is on the wire
  once; every node receives it at the same bit time). The stamp must be taken in the **RX interrupt**
  (`ican_ring_push`), not in the main loop — a main-loop pass would jitter the slot (§12.6).
- a node transmits **only** inside its own slot; if its TX mailbox is busy at that moment it does
  **not** send late (that would land in another node's slot): the answer is lost and the server reports
  the node missing.
- a node answers only when `s_rtSidValid`, `ICAN_Rate() == 500`, `1 ≤ s_rtSid ≤ 64`, the frame is a
  request (`d0 == 0x11`) and it is not a repeat of the last answered `(round, token)`.
- a broadcast never changes node state: no session, no store, no attempt. Monitoring only.

### 4.2 Server side of a round

1. send one `OP_BATCH` (round r, token t), remember `t_sent`;
2. collect answers in `[t_sent, t_sent + 300 ms]` (194 ms schedule + dongle latency);
3. accept an answer only if `d0 == 9`, `d1 == op`, `d2 == r`, `d5..d6 == token`; anything else — an
   earlier round, an earlier token — is **rejected as stale**;
4. a SID seen twice in one round → duplicate → abort (§6);
5. report `BATCH op=<op> round=<r> n/N answered, missing SID …`; retry with round **r+1 and a new
   token**, up to 3 rounds;
6. after 3 rounds with a SID still missing → the node is declared missing (batch stops, policy as for a
   failed node).

### 4.3 Bus load

A full round (64 nodes) is 64 answers × 0.26 ms = 16.6 ms of a 194 ms round ≈ **8.6 %** at 500 kbit/s.
`OP_BATCH` is honoured at 500 kbit/s only, so a batch request creates **no load at 100 kbit/s**.

## 5. Targeted communication and sequential upload

### 5.1 Session open with one frame — `OP_TARGET_SID = 0x10`

```
request : 0x2A0 [0x10, SID lo, SID hi, session id | op<<7, gen lo, gen hi, 0]
answer  : STS_SESSION (0x8B) detail = SES_*   (ACCEPT 0, STALE_GEN 3, NET 4, BAD_ID 5, GEN_FAIL 6)
```

Node checks, in this order: `session_net_ok()` → 500 kbit/s only (`SES_NET`); a SID that is not this
node's (or `!s_rtSidValid`) → **silent** (never answered — the addressed node answers); session id 0 →
`SES_BAD_ID`; `GEN_Usable && GEN_Newer(gen, s_lastGen)` → else `SES_STALE_GEN`; then the **same path as
the UID-confirmed TARGET**: session skeleton, `CFG_SetGen()` persisted in `PROTO_ServiceSession()`,
`SES_ACCEPT` (deferred, as today).

The V4.5 three-frame path (`TARGET` 0x0B + `UID_LO` 0x0C + `UID_HI` 0x0D) stays byte-for-byte: fallback
for a node without a SID and the path of V4.4/V4.5 hosts.

### 5.2 Upload frames: unchanged

`BEGIN2` 0x08, `DATA` 0x03, `PROGRESS` 0x09, `ARM` 0x0A, `END2` 0x0E, `ABORT2` 0x0F, `APPLY` 0x05,
`READ` 0x06 keep their layout and their gates, scoped to the session that `TARGET_SID` opened:

- **DATA is never broadcast** and does not change; it is accepted only inside an open session (a node
  without a session is silent by `op_needs_session` + `!session_alive()`);
- every answer of the V4.4 frames keeps the V4.3 identity block `[op, floor, tag(4)]`; the tag maps to a
  UID and the UID to a SID in the batch table (`SID ↔ UID ↔ tag`, fixed for the batch), so a NAK, a
  PROGRESS or an END2 result is attributable to the SID without changing a byte of those frames;
- V4.4 attempt identity, its fail-closed counter/recovery behaviour, generation validation, session
  expiry (`SESSION_MS 5000`) and the 500 kbit/s-only rule are preserved exactly;
- a successful `OP_BATCH` presence answer never proves that a session opened: `SES_ACCEPT` is waited for
  and verified per node, as today.

## 6. Session lifecycle and safety

| event | SID | session | notes |
|---|---|---|---|
| discovery + assignment (100 kbit/s) | set by `SID_SET` after the full-UID match | — | `SID_ACK` verified; no session exists at 100 kbit/s |
| wake `'P'` → 500 kbit/s | unchanged | — | V4.5 wake, by uid[0..3] tag |
| `TARGET_SID` accepted | unchanged | open (after the generation is persisted) | `SES_ACCEPT` |
| transfer open / DATA / END2 | unchanged | alive, refreshed each valid in-session frame | 5000 ms expiry |
| APPLY ok | **cleared** | ended | node returns to the field rate (`back_to_field_rate`) |
| session expiry | **cleared** | dropped | `session_drop()` + `back_to_field_rate` |
| node reboot | **cleared** (RAM) | none | `s_rtSidValid = 0` at boot |
| `SID_SET` with SID 0 | cleared | — | batch end |
| next batch | fresh SIDs 1..N | — | never reused from a previous batch record |

- **ownership / pre-emption**: unchanged — a TARGET (by UID or by SID) with a newer generation pre-empts
  an abandoned transfer; a stale generation is refused (`SES_STALE_GEN`); the session id must match.
- **node reboot**: no SID, no session → silent to `TARGET_SID` and to `OP_BATCH`; the server must
  re-discover (the 24-hex UID is unchanged) and re-assign.
- **dongle disconnects**: the server re-opens (fresh connection, §8); a node keeps its SID until APPLY /
  expiry / reboot / clear.
- **server restarts**: a new run repeats discovery + assignment (idempotent); the generation counter is
  persisted on the node, so the new run cannot replay an earlier one.
- **two nodes holding the same SID** (only through a server bug): both answer in the same slot with the
  same CAN id and different data → the frames destroy each other (NART, no retry) → that slot yields
  nothing while the others answer → the server reports a **duplicate/collision** and aborts the batch; a
  duplicate at assignment shows as two `SID_ACK`s for one SID.
- **stale frames**: an earlier batch cannot control a new session because (a) SIDs are fresh per batch,
  (b) the generation must be strictly newer and is persisted, (c) the session expires after 5000 ms,
  (d) the SID is cleared on APPLY, expiry and reboot.
- **the SID never authorises an upload by itself**: it gates `TARGET_SID` only; every frame after it
  still needs a live session, the matching session id, a valid generation and non-expiry.

## 7. Compatibility

| host ↓ / firmware → | V4.5 firmware | V4.6 firmware |
|---|---|---|
| **V4.5 host** | unchanged (works today) | unchanged: `TARGET` + `UID_LO`/`UID_HI`, tag-addressed PING/PROGRESS; the V4.6 firmware keeps every legacy path, `TARGET_SID` and `OP_BATCH` are additive |
| **V4.6 host** | discovery works (V4.5 has `0x81`/`0x83`); `'S'` is an unknown `0x7E0` char → no `SID_ACK` → the host falls back to the V4.5 path (3-frame TARGET + UID halves, targeted pings) and logs `no SID (V4.5 firmware) - legacy path` | full V4.6 path |

Rules:

- a node that does not answer `SID_SET` is **not dead**: it is a V4.5 node → legacy path. A V4.6
  uploader never reports a node dead because it does not support `OP_BATCH`;
- a node whose 96-bit UID cannot be completed in discovery (`0x81` without `0x83`) is an old-firmware
  node → the legacy 20-hex identify path, no SID, no V4.6 batch membership; it can still be uploaded
  through the V4.5 path if the plan names it;
- `OP_BATCH` and `TARGET_SID` are ignored (no answer) by V4.5 firmware; a V4.6 host never waits for them
  on a node that has no SID;
- no existing field changes meaning: the V4.3 identity block, the V4.4 attempt fields, the V4.5 `0x83`
  discovery answer and the `'P'` wake are untouched.

## 8. Dongle bitrate transition

Retained V4.5 finding (kept, **not fixed**): this dongle does not always honour a bit-rate change
(`C` / `S3` / `S6` / `O`) on an already-open TCP connection. The identify tool always opens a fresh
connection at 100 kbit/s and reaches the nodes; an in-place `S3` produced 0 answers for 3 nodes, twice.

Intended sequence (V4.6):

1. **fresh** TCP connection at 100 kbit/s — discovery and SID assignment (and the V4.5 `'P'` wake);
2. close the connection;
3. **fresh** TCP connection at 500 kbit/s — session open by SID and the upload;
4. close, and a **fresh** connection at 100 kbit/s when the bus returns to its field rate.

- the configured rate is **confirmed**, never assumed: the first frame after each open is a
  rate-sensitive probe (an identity answer at 100, a targeted PING at 500); no answer → re-open the
  connection, do not take the rate on faith;
- exactly one SLCAN owner at a time: `tools/out/v36-link.lock` (6 s cooldown) is refreshed by every
  `reconnectAt()`;
- this issue is **not claimed fixed** until hardware validation proves it.

## 9. Work breakdown

| phase | scope | acceptance |
|---|---|---|
| **P0 protocol + audit** (this document) | source compatibility audit (§11), wire layouts (§3–§5), schedule proof (§4.1) | review; no code in this task |
| **P1 firmware — SID** | `proto.h`: `'S'` channel + `OP_TARGET_SID 0x10`; volatile `s_rtSid`/`s_rtSidValid` + `s_sidStage`; `SID_LO/HI/SET` on `0x7E0`; `TARGET_SID` reusing the TARGET path; `session_drop()` and `back_to_field_rate()` clear the SID; unit tests in `firmware_4/tests` | V-unit tests green (trio accepted, wrong UID silent, stage expiry, `SID_*` refused at 500 kbit/s, `TARGET_SID` refusals); FLASH ≤ 55 KB, RAM ≤ 20 KB |
| **P2 firmware — batch** | `OP_BATCH 0x11`, `STS_BATCH 9`, ISR-side `msTimer` stamp of the RX frame, schedule `SID-1` × 3 ms, round/token dedupe, `st` per op; unit tests | two-node bench: one request → two answers, no collision over 100 rounds; a delayed answer is rejected by the server core |
| **P3 uploader — SID path** | `lcd-can-identify.js`: verified 96-bit UID list + `--assign-sid` step (trio + ack verify, 3 retries); `lcd-can-v44-upload.js`: SID in plan/rows, `TARGET_SID` open, `OP_BATCH` presence/progress rounds, fallback to V4.5 when a node has no SID | 3-node batch: 1 frame opens a session; presence round ≤ 200 ms; log `BATCH ping round=r 3/3`; a V4.5 node uploads through the legacy path |
| **P4 GUI** | per row: 24-hex UID, SID, ALIVE from the batch round, progress from op=2 | GUI detect + batch rows carry the SID |
| **P5 regression** | host tests + V4.5/V4.4 paths and firmware | `v44-core` 56, `v44-attempt` 44, `v44-batch-plan` 50, `v44-uploader-args` 13, `v44-gui-model` 84, `v44-server-mock` 35, `uid-core-v44` 16; PowerShell parse 0 |
| **P6 bench validation** | §10 on hardware, 3 nodes | all twelve tests |

## 10. Acceptance tests (bench)

1. Three nodes identified by their **complete** UIDs (24 hex each, no phantom).
2. Three unique SIDs (1, 2, 3) assigned and verified by `SID_ACK` (SID + uid[0..3]).
3. One broadcast presence request (`OP_BATCH` op=1) → three correctly attributed `STS_BATCH` answers.
4. One broadcast progress request (op=2) → three correctly attributed answers.
5. No response collisions across repeated rounds (≥ 100 rounds with 3 nodes; 8 nodes if available).
6. Delayed responses from a previous round are rejected (round/token mismatch).
7. A duplicate SID is detected and causes a safe failure (batch aborted, nothing committed, counter idle).
8. Reboot invalidates the temporary SID (node silent to `TARGET_SID` and `OP_BATCH` until re-assigned).
9. An interrupted SID assignment can be recovered safely (re-run enrols the node again, no stale state).
10. Sequential DATA upload remains restricted to one SID at a time (no DATA on a broadcast; a second node has no session).
11. V4.5 compatibility and legacy fallback: a V4.5 firmware node uploaded by a V4.6 host; a V4.5 host uploads a V4.6 node.
12. APPLY and session expiry invalidate the SID as specified.

## 11. Source allocation audit (checked in the working tree at this revision)

| item | used today | free / proposed for V4.6 |
|---|---|---|
| opcodes (`0x2A0`, `proto.h:16-46`) | `0x01` PING, `0x02` BEGIN, `0x03` DATA, `0x04` END, `0x05` APPLY, `0x06` READ, `0x07` ABORT, `0x08` BEGIN2, `0x09` PROGRESS, `0x0A` ARM, `0x0B` TARGET, `0x0C` UID_LO, `0x0D` UID_HI, `0x0E` END2, `0x0F` ABORT2 | `0x10` `OP_TARGET_SID`, `0x11` `OP_BATCH` |
| answer statuses (`proto.h:70-77`, `tools/v44-core.js:28-31`) | 0 ACK, 1 NAK, 2 IDENT, 3 READ data, 4 never used, 5 PROGRESS, 6 PROGRESS_ID, 7 END2_OK, 8 END2_FAIL, `0x8B` SESSION | 9 `STS_BATCH` (4 stays unused) |
| `0x7E0` chars | `'I'` 0x49 identity (`d1` 0x00 request, 0x81/0x82/0x83 answers), `'N'` 0x4E doctor, `'P'` 0x50 wake (answer `'P' 0 rateLo rateHi`) | `'S'` 0x53, `d1` 0x01/0x02/0x03 requests, 0x83 answer |
| answer payload (`send_frame`, `proto.c:381-415`) | 6 bytes (`d2..d7`); ACK/NAK/0x8B identity block `[op, floor, tag(4)]` (`ack_for`, `proto.c:422-434`) | `STS_BATCH` carries its own layout (no identity block) |
| session id | 7 bit (`f[5] & 0x7F`, `op` in bit 7), `SESSION_MS 5000` (`proto.c:87`) | unchanged; **distinct from the SID** |
| discovery | `DISC_SLOTS 16`, `DISC_SLOT_MS 40`, seed + round slot, mask (`proto.h:92-103`) | reused as is |
| rate rule | `session_net_ok()`: `!s_srcCan \|\| ICAN_Rate() == 500` (`CAN_PROG_KBPS 500`) | `TARGET_SID` and `OP_BATCH` at 500 kbit/s only |
| UID | `uid.c`: 96 bit at `0x1FFFF7E8`; `UID_Tag()` = `UID_Word(0)` = uid[0..3] | the tag stays a correlation handle only |

No existing V4.4/V4.5 field is reused or redefined by this proposal.

## 12. Open questions / decisions still needed

1. **Name clash**: "SID" vs the existing 7-bit *session id* (`sid`). Proposal: SID = the new 16-bit node
   id (`s_rtSid`); session id = the existing field (`s_ses.id`). Code and tools must keep them apart.
2. **SID invalidation on session expiry**: per the recommended lifecycle a > 5 s pause ends the session
   and the SID → the node must be re-assigned at 100 kbit/s before its next upload. Alternative: keep the
   SID until APPLY / `SID_SET 0` / an explicit SID idle timeout (e.g. 60 s). Needs a decision.
3. `OP_BATCH` at 500 kbit/s only (proposal, bound used in §4.3) or also at 100 kbit/s?
4. `st` for op=2: progress percent 0..100 with 0xFF = no upload open (proposal) — or a 16-bit counter in
   place of the token?
5. Should the V4.5 `'P'` wake also accept a SID (today: uid[0..3] tag)? Proposal: leave `'P'` as is.
6. `msTimer` stamp of a received frame: today `PROTO_OnFrame` runs in the main loop (jitter up to one
   loop pass). §4.1 requires the stamp in the CAN RX interrupt (`ican_ring_push` path) — firmware impact
   to confirm in P2.
7. Maximum nodes: 64 (`MAX_NODES` in identify). A larger batch would need a smaller `BATCH_SLOT_MS` or a
   two-tier schedule.
8. A node that has no SID (never assigned, or cleared) stays **silent** to `OP_BATCH` (proposal) rather
   than answering with a "no SID" state.


