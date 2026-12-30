# V4.3 design — node identity in `0x2A1` and a batch-aware uploader

| | |
|---|---|
| **Date** | 2026-12-20 |
| **Status** | **SPECIFICATION — approved design, documentation only.** Nothing is implemented in `firmware_4/`, `tools/`, `Lcd_node_gui/` or the dongle; no firmware, host or dongle source was changed for this document. |
| **Revision** | **rev 2 (2026-12-20)** — DATA flow control rewritten (byte-based completion, §4.3b); first-DATA / PROGRESS entry and recovery (§4.3a); response-attribution limits (§4.3c); targeted vs broadcast PROGRESS policy (§4.2.1); END → APPLY ordering and commit ambiguity (§4.5); mixed-version policy (§4.7). Q1–Q6, §4.1 and §4.4 (E1/E2) are unchanged from rev 1. **rev 3 (2026-12-20)** — recovery safety only (§4.3a): `open == 0` does **not** make a new BEGIN safe; a mandatory host-side **safe transmission boundary** must be established before any re-BEGIN, and the batch stops if it cannot be proven. §4.3c, §4.5, §7 and §8 aligned; no protocol decision changed. |
| **Trigger** | user, 2026-12-20: *"wait before you do that — remember we have batch upload, so the upload must detect how many nodes are supposed to be uploaded, so 0x2A1 must carry which node is replying and upload must check all nodes!"* |
| **Extends** | `V42_CAN_UPLOAD_FAILURE_DIAGNOSIS.md` §11 (the opcode echo in the reply). That proposal put only the answered **opcode** in `d7`; it did **not** carry **who** answered. Batch upload needs both. |
| **Still open** | §8 separates the decisions already taken from implementation parameters to be measured in the host stage (S-B) and from what the protocol cannot decide. |

---

## 0. The requirement in one line

A **batch upload** is one pack to **N nodes on one bus**. Every `0x2A1` answer must say **which node**
produced it, and the uploader must know **how many nodes** it is uploading to and **check all of them** —
a per-node verdict, no success unless every expected node committed.

---

## 1. What the batch path is today (read from the tree)

| piece | file | what it does |
|---|---|---|
| batch engine | `work/phase3/maint-server.ps1` `Start-MaintBatch` `:716`, `Invoke-MaintPump` `:795-869` | **sequential**, one node at a time: `Invoke-MaintSession -Uid $node.uid` → `Send-CanObject` per object → `Invoke-MaintApply` → `completed`; policy `continue`/`stop`; `Invoke-MaintBatchRetry` `:871` re-runs only failed nodes / uncommitted objects |
| batch UI | `work/phase2/maint-batch.html` | nodes textarea (one UID per line), objects to send, policy, per-node result table |
| comms manager | `work/phase2/can-com.ps1` `Open-CanSession` `:302-404`, `Send-CanObject` `:427-522`, `Invoke-CanApply` `:525-551` | TARGET → `8B 01` → UID halves → `8B 00`; BEGIN/BEGIN2 → DATA → END(`sid`) → APPLY(`sid`) |
| single-node sender | `tools/lcd-can-v36-upload.js` | one UID per run (`--uid`), one node; used by the GUI window `#v36up` (`Lcd_node_gui/index.html:2538…`, one UID field `:2549-2550`) |
| discovery | `proto.c:1302-1372` (`0x7E0 'I'`), `DISC_SLOTS 16` / `DISC_SLOT_MS 40` (`proto.h:66-67`), `disc_slot()` `proto.c:145-155` | seeded rounds, UID-derived 40 ms slots, 2 answer halves (`uid[0..5]`, then `uid[6..9] + floor + flags`) |

So "the upload" in a batch is **N sequential per-node transmissions over the same dongle and the same bus**.
Whatever else changes, that is the loop the identity has to serve.

---
## 2. Facts on the wire today (proved from source)

### 2.1 The reply frame and its free bytes

`send_frame(status, detail, payload)` (`proto.c:332-366`): `f[0] = status`, `f[1] = detail`,
`f[2..7] = payload[0..5]` (zeros when `payload == 0`); `ack(status, detail)` = `send_frame(status, detail, 0)`
(`:368-371`).

| status | producer | `d2..d7` today | free |
|---|---|---|---|
| 0 ACK | `ack(0, …)` (BEGIN `:550`, END `:814`, APPLY `:839`, ABORT `:954`, ARM `:978`, READ end `:430`, DATA ack `:714`, dup `:682`) | `00 00 00 00 00 00` | **6** |
| 1 NAK | `ack(1, code)` | `00 00 00 00 00 00` | **6** |
| `0x8B` session | `ack(STS_SESSION, SES_*)` — `:1029, :1039, :1051, :1085, :1154, :1181, :2341, :2351, :2360` | `00 00 00 00 00 00` | **6** |
| 2 IDENT | `send_frame(2, 0, ident)` `:503-513` | model, minor, slots, mask, maps, mode | **0** (`ident[6]`/`ident[7]` are never sent — `send_frame` copies 6) |
| 3 READ | `send_frame(3, 0, buf)` `:413` | 6 data bytes | **0** |
| 5 PROGRESS | `send_frame(5, 0, p)` `:1219-1227` | bytes 0..3 LE, open, 0, 0 | **1** (`d7`) |

**No status carries any node identity.** The two identities the node has:

| identity | source | size | usable when |
|---|---|---|---|
| 32-bit **tag** | `UID_Tag()` = `UID_Word(0)` = `uid[0..3]`, little-endian (`uid.c:38-50`, `uid.h:33`) | 4 B | always (also floor 0 / unprovisioned) — it is what `TARGET` already compares (`proto.c:999`) |
| **floor** | `floor_base` 0..63 (`config.h:20`, `APPLY_FLOOR` `proto.c:467-469`) | 1 B | after commissioning (`0` = "not configured"; the doctor stays silent for it, `:1389`) |

`uid.h:31-33`: the tag is "NOT unique by itself - the host must treat a tag collision as 'ask both nodes for
their full UID'". A batch host must therefore refuse a node list in which two entries share a tag.

### 2.2 Every node on the bus hears every `0x2A0` frame — and answers

The CAN filter accepts everything (mask 0), and `PROTO_OnFrame` hands every `ID_UP` frame to
`handle_frame()` (`proto.c:1422…`). The V3.0 design intent is written down at `proto.c:74-76`:

> *"an upload command is accepted only by a node that has a CONFIRMED session, which is what stops
> 'BEGIN on every node' … **A node that is not selected answers NOTHING at all, so several nodes can
> never collide on an answer.**"*

**The code does not do that.** A node **with no live session** answers:

| opcode | line | what a non-selected node sends today |
|---|---|---|
| BEGIN | `:521-528` | `ack(1, NAK_NO_SESSION)` — on **every** BEGIN |
| BEGIN2 | `:721-725` | `ack(1, NAK_NO_SESSION)` — every time |
| DATA | `:571-579` | `ack(1, NAK_NO_SESSION)` once, then 1 per 64 (V4.2 `data_nak_due`, `:283-290`) |
| END | `:756-760`, `:771-778` | `ack(1, NAK_BAD_SESSION)` |
| APPLY | `:825-831` | `ack(1, NAK_BAD_SESSION)` |
| READ | `:862-866` | `ack(1, NAK_NO_SESSION)` |
| ABORT | `:929-941` | `ack(1, NAK_BAD_SESSION)` |
| ARM | `:963-975` | `ack(1, 7)` |
| PROGRESS | `:1199-1229` | **`send_frame(5, 0, p)` — no session gate at all** |
| PING | `:492-515` | IDENT — from every node |
| unknown opcode | `:1231-1232` | `ack(1, 1)` |

Only `TARGET` is single-answer by construction (`:999-1010`: tag mismatch → `return`, no answer), and the
UID halves are silent unless a session is pending.

---
### 2.3 Why that breaks a batch (the CAN fact)

Two nodes that transmit the **same identifier with different data** collide at the first differing bit: the
recessive sender sees a bit error, emits an error frame, and **both** copies die. Retransmission is
deterministic (same ID, same data), so the collision repeats and the transmit error counter climbs +8 per
failure. The tree already records exactly this for discovery (`tools/lcd-disc-sim.js:7-8`) and for acks
(`docs/lcd-node-identity-milestone.md:141-142`: *"Ack collisions were the reason five nodes could not be
served at once; the slotted answer is the fix"*).

In a batch today, for **every** BEGIN → END → APPLY of node A: A sends `00 01 …` (ACK) while every other
node sends `01 0A …` (NAK 10) / `01 0B …` (NAK 11) on `0x2A1` in the same instant → both destroyed,
repeatedly. Adding an identity field alone does **not** fix that — the collision has to be removed too (§4.2).

### 2.4 Two nodes can hold a session at the same time

`session_alive()` is a per-node boolean (`:204-208`) on a per-node `Session` (`:86-97`). The stream frames do
**not** name the session: the sid is only in `END f[6]` (`:773`), `APPLY f[7]` (`:827`) and `ABORT f[1]`
(`:937`); `BEGIN`/`BEGIN2`/`DATA` carry none. `case OP_BEGIN` accepts a BEGIN from **any** host as long as
**this** node's `session_alive()` is true (`:521`, `:537-551`) and `session_touch()` (`:537`, `:210-213`)
extends it by `SESSION_MS 5000` (`:78`).

Batch sequence: session on A → upload → APPLY (A's session stays alive 5 s after its last in-session frame)
→ TARGET for B. A ignores that TARGET (`:999-1010` returns before any session code) and keeps its session;
B's BEGIN then arrives while A is still alive → **A accepts it and stores B's object**. Both nodes would take
the stream.

### 2.5 The host cannot attribute answers either

| host | where | rule today |
|---|---|---|
| `tools/lcd-can-v36-upload.js` | frames captured `:187-190`; BEGIN verdict `:409-421`; DATA loop `:457-476`; END verdict `:494-524` | "last status-0/1 frame in the window", "first status 1 in the burst" — no field names a node |
| `tools/uid-core.js` | `classifyAnswer` `:118-139` | reads `b[0]`, `b[1]` (+ `b[2]`, `b[3]` for IDENT) only |
| `work/phase2/can-com.ps1` | predicates `:192-197`; BEGIN wait `:461`; DATA scan `:486-493`; END wait `:510`; APPLY wait `:538`; ABORT wait `:559` | any `0x2A1` with status 0/1; **every** status-0 frame's detail is taken as this object's progress (`:489`) |
| `work/phase3/maint-server.ps1` | `Invoke-MaintPump` `:795-869` | the per-node result is keyed on the host's own loop cursor, not on who answered |
| `tools/lcd-upload-uart.ps1` (serial) | `Receive-Ack` `:137-159`; `p` used only for IDENT/READ `:364-368`, `:405` | reads `status`/`detail`; `d2..d7` ignored for ACK/NAK → **safe** for a new payload |

That is the direct cause of the requirement: **nothing in `0x2A1` says which node answered, so a batch cannot
tell the nodes apart** — and a foreign node's ACK/NAK is silently credited to the node being uploaded.

---
## 3. Requirement restated (from the user, 2026-12-20)

1. **`0x2A1` must carry which node is replying.**
2. **The upload must detect how many nodes are supposed to be uploaded** (an expected set, checked against
   what is on the bus).
3. **The upload must check all nodes** — every expected node, every object — before it may report success.

---

## 4. V4.3 wire + behaviour (specification)

### 4.1 An identity block in every ACK / NAK / session answer

`ack()` writes zeros in `d2..d7` today (§2.1). Fill them:

```
d0  status    0 ACK | 1 NAK | 0x8B session answer          unchanged
d1  detail    ack detail / NAK code / SES_*                 unchanged
d2  opcode    the opcode this frame answers:
                0x02 BEGIN     0x03 DATA ack (progress / duplicate / refusal)
                0x04 END       0x05 APPLY      0x06 READ end   0x07 ABORT
                0x09 PROGRESS  0x0A ARM        0x0B TARGET    0x0C / 0x0D UID halves
                0x00 = not applicable
d3  floor     floor_base (0..63; 0 = not provisioned)
d4..d7  tag   UID_Tag() little-endian = uid[0..3]
```

- 6 bytes: exactly what is free today. The frame stays 8 bytes on the same `0x2A1`; no length change.
- **Old hosts are unaffected**: `classifyAnswer` reads `b[0]`/`b[1]` (`uid-core.js:118-139`), the serial
  `Receive-Ack` reads `status`/`detail` (`lcd-upload-uart.ps1:147-152`), `can-com.ps1`'s predicates read
  `data[0]`/`data[1]` (`:192-197`).
- **The new host gets both things at once**:
  - *who* — `tag = LE(d4..d7)` matches the expected node (the same 32 bits `TARGET` already matches on,
    `uid-core.js:66-68`);
  - *what* — `d2` identifies the request, which closes the V4.2 finding (`V42_CAN_UPLOAD_FAILURE_DIAGNOSIS.md`
    §11: seven producers of `00 00 00 00 00 00 00 00`, `detail == 0` every 256 frames). With this:
    `00 00 … 04` = END committed, `00 00 … 02` = BEGIN accepted, `00 kk … 03` = DATA ack.
- **Why the tag and not the floor**: the tag exists on an unprovisioned board (floor 0) and is what `TARGET`
  compares (`proto.c:999`). The floor rides along because it is the operator's name for the node.
- **IDENT (status 2) and READ (status 3) have no free byte** → they stay anonymous; a targeted PING
  (§4.2) is how the host makes exactly one node answer IDENT.
- `0x8B` session answers get the same block (they have 6 free bytes too): a `SES_UID`/`SES_ACCEPT` frame then
  says which node sent it.
- The deferred session answers (`PROTO_ServiceSession`, `proto.c:2341`, `:2351`, `:2360`) have no request
  frame in scope: they carry the opcode of the UID half that completed the pair (`0x0C` or `0x0D`), recorded
  when `uidHave` reaches 3 (`:1143-1145`) — not a constant.
- **Only status 0 / 1 / `0x8B` get this block.** Status 5 (`PROGRESS`) keeps its payload and `d7 = 0`
  (§4.2.1); IDENT (status 2) and READ (status 3) have no free byte and stay anonymous.

### 4.2 A node that is not addressed must be silent (CAN only)

Proposed rule — an upload opcode is answered only when the node is addressed:

| opcode | addressed when | on a node that is NOT addressed |
|---|---|---|
| `PING` (0x01) | `d1..d4` = target tag matches (`0` = any, as today) | tag ≠ mine → **no answer** |
| `PROGRESS` (0x09) | targeted: tag matches **and** `session_alive()`; broadcast (`tag = 0`): `session_alive()` — §4.2.1 | otherwise **no answer** |
| BEGIN / BEGIN2 / DATA / END / APPLY / READ / ABORT / ARM | `session_alive()` | **no answer** (today: NAK 10 / 11 / 7 / 1) |
| TARGET | tag match (`proto.c:999`) | already silent — unchanged |
| UID_LO / UID_HI | pending session | already silent — unchanged |
| unknown opcode | `session_alive()` | **no answer** (today: `ack(1,1)` from every node) |
| `0x7E0` discovery / doctor | unchanged (slotted; doctor one floor at a time `:1386-1399`) | unchanged |

`PING` and `PROGRESS` frames have `d1..d7` free today (the loader sends `[0x01,0,0,0,0,0,0,0]` at
`lcd-can-v36-upload.js:205`/`:289` and never sends `0x09` at all), so the target tag fits without touching any
existing field.

**Cost to name**: the `NAK 10` / `NAK 11` "you have no session" answers disappear on CAN. A V2 host
(`tools/lcd-upload.js`, GUI `?via=can`) already cannot upload to a V3+ node
(`V36_LCGUI_UPLOAD_AUDIT.md` §2: NAK 10 on the first BEGIN); it will now **time out instead of printing
NAK 10**. The serial carrier is untouched (the rule is scoped to `s_srcCan`, exactly like `data_nak_due()` at
`proto.c:589`).

#### 4.2.1 PROGRESS (status 5) — policy, payload, side effects

Payload unchanged: `d2..d5` = uploaded byte count (LE), `d6` = upload open, **`d7 = 0`**. No tag and no other
identity is added to status 5 (there is no room for one).

| request | answered by a V4.3 node when |
|---|---|
| targeted (`d1..d4 = tag ≠ 0`) | `tag == UID_Tag()` **and** `session_alive()` (CAN) |
| broadcast (`d1..d4 = 0`) | `session_alive()` (CAN) — a node with no live session stays silent |
| any node that is not addressed | never (S1) |
| UART / Mini-USB carriers | unchanged: answered as today (serial hosts have no session concept) |

- **Today** the handler has no session, ownership or target check at all (`proto.c:1199-1229`): every node
  answers, and with nothing open it reports `uploaded = 0, open = 0` (`:1216-1217`). The table above is a V4.3
  change.
- **Only once this policy exists** does an answered, correctly targeted PROGRESS prove that the node's session
  is alive. Today it proves nothing about the session. Under the policy, silence means "not answered" (lost
  frame, busy node, or no session) — never a verdict of "session dead" without retries.
- **Side effect — `s_gapGate`:** `OP_PROGRESS` sets `s_gapGate = 1` whenever an upload is open
  (`proto.c:1212-1213`). The gate is cleared only by `OP_BEGIN` (`:548`) and by a failed `STORE_Begin`
  (`:632`) — **not** by END, ABORT, session expiry, and **not** by `OP_BEGIN2` (`:719-747` has no reset).
  Consequences: (a) with the gate armed a duplicate DATA frame is answered **`NAK 9`**, not `ack(0, want)`
  (`:665-673` runs before the duplicate test `:680-684`); (b) a PROGRESS whose *answer is lost* has still
  armed the gate — the host must never assume the gate is off because it saw no answer; (c) **V4.3 adds
  `s_gapGate = 0;` to `OP_BEGIN2`** so both BEGIN forms start from a known state. The handler is read-only
  for the upload: it never calls `STORE_Abort`, `STORE_Begin`, `STORE_Data` or `STORE_End`.
- Compatibility: `tools/lcd-can-upload.js` (`:136`, all-zero tag, no session) is the only host that sends
  PROGRESS on CAN; it already cannot pass BEGIN on a V3+ node and loses only a diagnostic.

Rejected alternative: keep the NAKs and *slot* them (floor × 40 ms). Every refused frame then costs up to
N × 40 ms, and a slot collision still destroys both answers.

---
### 4.3 What the batch host does with it

Per node, sequentially (as `Invoke-MaintPump` already loops):

1. **Know the expected set.** `--nodes uid1,uid2,…` (or the batch's node list). Before any upload: discovery
   (`0x7E0 'I'`, slotted — the only multi-node-safe probe the firmware has) → the set of UIDs present;
   compare `expected N / found M`; an expected node missing, or a discovered node that is not expected →
   **refuse the batch** (§4.7). Discovery carries 10 of 12 UID bytes (`proto.h:55-56`); the tag in
   `uid[0..3]` is among them, so the expected set can be matched on the tag; the full 96 bits are proven by
   the UID handshake (`proto.c:1160`).
2. **Attribute every `0x2A1`.** Status 0 / 1 / `0x8B`: `tag = LE(d4..d7)`, `op = d2` (§4.1).
   - `tag == the node being uploaded` → its answer; `op` binds it (BEGIN ack / DATA ack / END ack / APPLY
     ack) so the "last status-0/1 frame in the window" verdicts are deleted.
   - `tag` = another expected node → never mixed into this node's verdict (kept in that node's record).
   - `tag` unknown → "foreign node on the bus", reported once, ignored.
   - `d2..d7` all zero → **V4.2 or older node**: identity unavailable, batch refused (§4.7).
   - **Status 5 carries no tag** (§4.2.1) → it is attributed only inside a targeted PROGRESS response window
     (§4.3c).
3. **Flow control on the attributed `detail`** — the state machine is §4.3b; entry and recovery are §4.3a;
   the limits of attribution are §4.3c. One code path for one node or N.
4. **Per-node verdict.** `op 0x04`, status 0, detail 0, tag = node → `COMMITTED`. `op 0x05` → applied.
   `COMMIT_UNKNOWN` is a separate outcome (§4.5) and never counts as success. The batch is **complete** only
   when **every expected node** has **every object** `COMMITTED` and applied; exit code and the result
   table are per node (`maint-batch.html` already renders `n.objects[i].committed` per node, `:113-120`).
5. **Exclusivity between nodes** — §4.4. **END → APPLY ordering** — §4.5.

#### 4.3a First DATA and PROGRESS — entry and recovery

**Facts (source).**
- `BEGIN` / `BEGIN2` do **not** open the storage upload: they set `s_pendOn = 1` and call `STORE_Abort()`
  (`proto.c:540, :549`, `:737, :745`).
- The **first accepted DATA frame** calls `STORE_Begin()` (`proto.c:596-612`), which sets `s_upOn = 1`
  (`store.c:643`). `STORE_UploadOpen()` / `STORE_Busy()` are `s_upOn` (`store.c:923-926`, `:946-949`).
- So **`open == 0` right after BEGIN is normal**: it proves neither that BEGIN failed nor that the session
  expired.
- **PROGRESS exposes `uploaded` (bytes) and `open` (`s_upOn`) only — not `s_pendOn`.** `open == 0` therefore
  cannot distinguish:
  - **(A)** a BEGIN still pending, waiting for its first DATA (`s_pendOn = 1`, `s_upOn = 0`);
  - **(B)** a `STORE_Begin()` that failed (rc 2 or 9: pending cleared, `s_upOn = 0`, `ack(1, rc)` was sent,
    `proto.c:613-636`);
  - **(C)** an upload that was aborted or closed (`STORE_Tick` erase failure sets `s_upOn = 0` **silently**,
    `store.c:668-680`; `STORE_Data` failure aborts and answers `ack(1, rc)`, `proto.c:692-702`; ABORT/END).
  **The host must not claim to tell A, B and C apart from PROGRESS alone.**

**Three distinct facts, never interchangeable:**

| observation | proves | does not prove |
|---|---|---|
| `open == 0` | no storage upload is open at this instant | that BEGIN failed; that the session expired; that nothing was ever accepted |
| `uploaded == 0` (with `open == 0`) | nothing is stored right now (`n` is forced to 0 when closed, `proto.c:1216-1217`) | that the first DATA was accepted (it may have been lost) |
| session expiry | nothing by itself — it is inferred from time (`SESSION_MS 5000`, `:78`) and silence. Under §4.2.1 an **answered** PROGRESS proves the session is alive | silence alone does not prove expiry |

**Recovery (bounded; every count and deadline is an implementation parameter, measured in S-B — not a
source guarantee):**

1. after the BEGIN ack: send DATA frame 0 (seq 0), then one targeted PROGRESS;
2. `open == 1` → transfer open; `uploaded` is the exact position (§4.3b); the gap gate is armed from here on;
3. `open == 0` → **retry DATA 0 only** (same pending BEGIN — never a new BEGIN). That is safe at this point:
   nothing is stored, and if DATA 0 had actually landed the node answers `ack(0, 1)` (gate off) or `NAK 9`
   (gate armed) — never a second store. Then PROGRESS again. Still `open == 0` after the budget → report
   `FAILED` for the object and **stop**: the pending BEGIN is still valid, but nothing further is sent until
   the safe transmission boundary below has been established;
4. **no answer** to PROGRESS → the node did not hear it, is busy, or has no session. Retry the probe a
   bounded number of times. Do **not** issue BEGIN again (BEGIN aborts any open transfer, `:549`); do **not**
   TARGET while an upload may still hold bytes (TARGET pre-empts an open transfer, `:1066-1076`). Only when
   the session is certainly expired (silence for at least `SESSION_MS` + margin after the last
   session-refreshing frame, §4.4) may the host re-TARGET — and only after the safe transmission boundary
   below — otherwise report `UNKNOWN`;
5. `open == 0` **during** the DATA stream (after `open == 1` was seen) is case C: the transfer is gone and
   nothing is committed → `FAILED`, or `UNKNOWN` when the evidence is not conclusive. **`open == 0` is not a
   permission to BEGIN again** — see the safe transmission boundary below.

**`open == 0` mid-transfer — the safe transmission boundary (mandatory, not optional)**

`open == 0` reports the **node's storage state**. It does **not** prove that the host, the TCP socket, the
dongle or the CAN transmit path has drained the DATA frames of the failed attempt. A delayed DATA frame that
arrives **after a new BEGIN** would be accepted **silently** as the first DATA of the new pending transfer
(seq 0 is the first expected frame, `proto.c:661`) — the node would store it as the new object's first
6 bytes, and the new object's first PROGRESS would be indistinguishable from the host's own DATA 0 landing.

When PROGRESS reports `open == 0` mid-transfer the host:

1. stops sending DATA for this object;
2. sends **no** END and **no** APPLY;
3. records the object as `FAILED` or `UNKNOWN`, according to the evidence available;
4. does **not** issue a new BEGIN yet;
5. does **not** start the next object or the next node.

**Before a new BEGIN the host must establish that DATA from the previous attempt can no longer arrive.**
The layers are distinct and each has its own (partial) observable evidence:

| layer | observable evidence available today |
|---|---|
| host application queue | the uploader's send loop has stopped; no DATA line is pending in its own buffer |
| TCP / socket writes | `write()` returned for every DATA line; a portable "socket buffer empty" signal does not exist (`TIOCOUTQ`/`SO_LINGER` only where the platform offers them) |
| dongle receive / transmit path | dongle counters stop changing (`Y` → `txOk, txFail, txTmo`, `D` → counters; `slcan.c:900-903`, `:880-883`); its `recv` buffer (128 B, `slcan.c:1005`) is empty |
| CAN frames on the wire | no new `0x2A1` frame attributable to this node; but an accepted delayed DATA frame produces **no answer at all** unless it lands on the 64-frame ack boundary, is a duplicate or hits the armed gate (`NAK 9`) — silence is evidence, not proof |
| node responses still pending | every answer to the last DATA frames has been received or its deadline has passed |

**A host-side quiet interval alone is not proof that these layers have drained**; it is a heuristic. The
implementation must define and validate a conservative procedure on the observable evidence above
(S-B parameter) — no guaranteed drain mechanism exists in the protocol or the dongle today, and no time
interval may be presented as sufficient without measurement.

**If a safe boundary cannot be established:** stop the batch; report the affected object as `UNKNOWN` (or
`FAILED` when the evidence is conclusive) with an explicit recovery reason; do **not** issue another BEGIN;
do **not** move to another object or node; require an explicit recovery procedure or operator intervention.

**Re-BEGIN is permitted only after the previous attempt has reached that boundary** — a mandatory
host-side precondition.

#### 4.3b DATA flow control — byte-based completion

Definitions: `L` = object length in bytes; `N = ceil(L / 6)` = DATA frames; `W = 64` = maximum outstanding
window (`DATA_ACK_EVERY`, `proto.c:271`); `sent` = DATA frames handed to the dongle in this attempt;
`acked` = frame watermark derived from the ACK detail; `ackedBytes` = confirmed byte count.

The node's ACK detail is `floor(STORE_Uploaded() / 6) mod 256` (`proto.c:661`, `:708`, `:714`), and
`STORE_Uploaded()` is the accepted byte count including the page buffer (`store.c:918-921`).

```
delta = (detail - (acked & 0xFF)) & 0xFF     // forward distance from the last acknowledged watermark
cand  = acked + delta                        // the only candidate in [acked, acked + 255]
if cand >  sent:  reject  (stale — the node cannot be ahead of what we sent)
if cand == acked: duplicate — idempotent, no change
else:             acked = cand ;  ackedBytes = min(acked * 6, L)
```

**Completion is byte-based:**

```
DONE  <=>  (sent == N)  &&  (ackedBytes == L)
```

`acked == N` is **not** the condition. `STORE_Data` clamps the last frame to the remaining room
(`store.c:701-703`), so after a partial final frame `STORE_Uploaded() == L` while the detail stays
`floor(L / 6) = N - 1`: a frame-based test can never reach `N` when `L mod 6 != 0`.

- The node sends **no ACK on completion** — the periodic ack fires only at 64 accepted frames (`:710-715`),
  so a final window of fewer than 64 frames produces none. The tail is confirmed by a targeted PROGRESS:
  `U = min(uploaded, L)`; `U == L` → complete (`acked = N`, `ackedBytes = L`); otherwise resume from frame
  `floor(U / 6)` (set `sent = floor(U / 6)`), valid **only while the gap gate is armed** (contiguous prefix:
  out-of-sequence frames were refused with `NAK 9`, not resynced, `:665-685`). The gate is armed by the
  PROGRESS that follows DATA 0 (§4.3a); before that a byte count cannot be mapped to a frame index, so a
  mismatch means "restart the object" — with a new BEGIN only after the §4.3a safe transmission boundary.
- `END` is sent **once**, and only when `DONE` — never because the send queue happens to be empty.

#### 4.3c Response attribution limits and stale responses

- Status 0 / 1 / `0x8B` carry opcode, floor and tag after §4.1.
- **Status 5 carries no node identity** (no room; `d7` stays 0) → it is attributed only inside a targeted
  PROGRESS response window: watermark taken before the request, exactly one answer expected, addressed node
  only (§4.2.1), no other host on the bus.
- **No response carries an object-attempt identifier.** Watermarks, phase checks (`d2` must equal the opcode
  being waited for), opcode + tag checks, deadlines, quiet/drain periods and an unsolicited-response log
  reduce ambiguity; they do **not** mathematically eliminate a stale response that happens to look valid.
- A quiet period only shows that nothing was *heard* for that time; it does **not** prove that every old
  answer has drained.
- The same holds for the host's **own** queued frames: a DATA frame still in the host, the socket or the
  dongle is invisible in `0x2A1`, and a delayed DATA frame matching the next transfer's expected sequence is
  accepted silently. A new BEGIN therefore requires the safe transmission boundary of §4.3a.
- Policy: when an ACK cannot be attributed confidently, reconcile it with PROGRESS or abandon the attempt —
  never guess. Late / unsolicited frames are logged and change no state.
- Worst case of a mis-attributed ACK: a wasted attempt or a re-sent frame (the node answers a duplicate with
  `ack(0, want)` or `NAK 9`, never a second store); `STORE_End`'s length + CRC check (`store.c:775-784`)
  stops a shifted stream from committing.

### 4.4 One node in session at a time (required for a sequential batch)

`§2.4` is the problem: the session is per node and the stream frames carry no sid, so a second node's BEGIN is
accepted by any node whose session is still alive. Three ways out:

| | rule | where | cost |
|---|---|---|---|
| **E1** | a TARGET whose tag is **not mine** drops any pending/open session (and the transfer it owned, as `session_tick()`/`:1066-1076` already do) | `proto.c:999-1010`, the `tag != UID_Tag()` branch of `case OP_TARGET` | ~4 lines; the host already sends TARGET to the next node, so it doubles as "I have moved on" |
| **E2** | host waits `SESSION_MS` + margin (≈5.5 s) of silence after the previous node's last in-session frame before the next BEGIN | host only — works on V4.2 today | no firmware change; +5.5 s per node |
| **E3** | the session id rides in BEGIN: only possible for BEGIN2 (`d6`/`d7` free, `:739-740`); small BEGIN is full (kind + u16 + CRC-32). Moving the CRC to END (`f[5] == 1` already exists, `:790-794`) frees `d4..d7` of BEGIN | `proto.c` + every host | cleanest long term, largest change |

Recommendation: **E1 + E2 together** — E1 makes the hand-over immediate and deterministic, E2 covers a TARGET
that was lost on the bus. E3 is not needed for the batch to work.

With E1, the other nodes are inert for the whole stream: `case OP_DATA` refuses on `!session_alive()` before
`STORE_Data` (`:571-579`), `case OP_BEGIN` refuses on `!session_alive()` (`:521-528`), `case OP_END` checks
owner then session (`:756-778`) — nothing is stored and (with §4.2) nothing is answered.

**What refreshes the session** (`session_touch()`, `proto.c:210-213`; `SESSION_MS 5000`, `:78`): BEGIN
`:537`, DATA `:691`, BEGIN2 `:732`, END `:786`, TARGET with own tag `:1084`, UID halves `:1169`, `:1190`,
`PROTO_ServiceSession` `:2359`. **Not** APPLY, ABORT, ARM, READ, PROGRESS or PING.

- **E2 is measured from the last session-refreshing frame — normally END — never from APPLY.**
- Between objects the host keeps `now - lastInSessionTx` below the session window (parameter, S-B); otherwise
  it re-opens the session with a newer TARGET before the next BEGIN.
- A TARGET for another tag must **not** update `s_lastGen` (`:100`): it is the highest generation this node
  accepted **and persisted** (`:1570`, `:2347-2356`), and a foreign generation was never persisted here.
- Cleanup for E1 mirrors `session_tick()` (`:312-323`) + `session_drop()` (`:219-225`): abort only the
  CAN-owned transfer, clear `s_pendOn/s_xferOn/s_xferCan/s_dataCount/s_dataNak/s_seqExpect`, clear
  `s_gapGate` (which `session_tick` does not do today), stop an in-progress read (`s_rdOn`), drop the session,
  stay silent.
- E1/E2 are **not proven until testable** (two boards, S-C acceptance): whether the hand-over fired on node A
  is not observable on the wire; a CAN acknowledgement only proves that *some* node heard the TARGET.

### 4.5 END → APPLY ordering, commit verification, ambiguity

Order (host):

1. confirm `sent == N && ackedBytes == L` (§4.3b);
2. send END **once**;
3. on the END ACK — status 0, `d2 = 0x04`, detail 0, tag = node — send **APPLY immediately**, with the valid
   session id in `f[7]` (`proto.c:825-839`);
4. **no settle delay and no PING between END and APPLY.** APPLY does not refresh the session deadline and
   requires a live session (`:825-831`); only END refreshed it (`:786`), so the gap must stay well inside
   `SESSION_MS`. (Today's uploader waits quiet × 2 × 500 ms + `--settle 3500` before APPLY —
   `lcd-can-v36-upload.js:494-524`, `:637-646` — and its comment that a PING keeps the session alive
   (`:511-513`) is wrong: PING never touches the session, `:492-515`. That delays APPLY to ≈4.5 s after END,
   inside a 5 s deadline.)
5. the post-commit settle (reload / repaint hold) happens **after** APPLY.

| END answer | meaning | outcome |
|---|---|---|
| `0x04 / 0 / 0` | committed (`STORE_End()` 0, `store.c:816-840`) | `COMMITTED` → APPLY now |
| `0x04 / 1 / 5` | length or CRC mismatch (`store.c:775-784`) | `FAILED` |
| `0x04 / 1 / 6` | plan not ready, NAND or `dir_commit` failure (`store.c:764-774`, `:785-790`, `:819-838`) | `FAILED` |
| `0x04 / 1 / 8` | directory full (`store.c:816-817`) | `FAILED` |
| `0x04 / 1 / 11` | no live session / wrong sid (`:771-778`) | session lost → re-TARGET; a new BEGIN only after the §4.3a safe transmission boundary |
| `0x04 / 1 / 7` | **no upload open** (`store.c:762-763`; or another carrier owns it, `:756-760`) — "never opened" and "already committed and closed" are byte-identical | **ambiguous** |
| timeout | unknown | **ambiguous** |

Ambiguous (NAK 7 or timeout) — **never blindly resend END**:

- probe with a targeted PROGRESS;
- `open == 1` → the upload is still open and END was lost → send END once more; on its ACK → APPLY;
- `open == 0` → the transfer is closed; `COMMITTED` or `FAILED` is decided by reading the object back
  (`OP_READ`, `proto.c:842-918`) and comparing the CRC-32 locally. If the session is about to lapse,
  re-TARGET first (safe: no upload is open), then read back / APPLY with the new sid;
- no answer within the probe budget → **`COMMIT_UNKNOWN`**.

**Boundary note.** In this section the DATA phase is already complete (`sent == N && ackedBytes == L`), so no
DATA frame of this object is outstanding. A late duplicate END cannot store bytes (`STORE_End` with no upload
open answers `NAK 7`, `store.c:762-763`), but a stale END that arrives while a **new** transfer is open would
be judged against that transfer and can abort it (`NAK 5`, `s_upOn = 0`, `store.c:777-778`). Any new BEGIN
that follows a failed, aborted or ambiguous attempt — including the `0x04 / 1 / 11` row — is therefore subject
to the safe transmission boundary of §4.3a.

`COMMITTED` requires the END ACK **or** a successful read-back. `FAILED` and `COMMIT_UNKNOWN` never count as
success, and **a DATA phase that reached 100 % is not proof of a commit**.

### 4.6 What about a broadcast stream (all nodes in parallel) — not proposed

`docs/lcd-node-identity-milestone.md` §5 sketches a broadcast transfer (DATA un-acked, END acks slotted
`floor × 40 ms`, `BEGIN` carries a target). It would need: a broadcast session mode, slotted BEGIN/END acks,
a per-node resync rule when one node missed a frame, and a different CRC/END path. That is a separate
project; the sequential per-node batch the tree already has does the same job with today's session model.

### 4.7 Mixed V4.2 / V4.3 buses — not supported for batch

- A V4.2 node **ignores** the proposed target tag in `PING` and `PROGRESS` (`proto.c:492-515` and
  `:1199-1229` never read `d1..d7`) and answers every PING / PROGRESS; it also answers upload opcodes with
  `NAK 10` / `NAK 11` / status 5 (§2.2). Its answers collide with the V4.3 node's answers on `0x2A1` and
  destroy both.
- A batch therefore requires a **dedicated maintenance bus containing only verified V4.3 nodes**:
  discovery must return exactly the expected set (refuse on a missing **or** an unexpected node); each
  expected node must complete the 96-bit handshake — discovery shows only `uid[0..9]` (`proto.h:55-56`) and
  `UID_Matches` checks all 12 bytes (`proto.c:1160`); and the version probe must show `IDENT d3 == 0x03`.
  That probe is **fail-closed, not proof**: a V4.2 node answering the tagged PING collides with the V4.3
  answer, the host sees no clean single IDENT and refuses.
- A missing discovery answer is not proof that no legacy node exists, and no finite number of silent rounds
  proves absence.
- Mixed V4.2 / V4.3 operation is **unsupported for batch upload**.

---
## 5. Compatibility matrix

| host | firmware | result |
|---|---|---|
| old host (`uid-core.js` tools, `lcd-can-v36-upload.js`, `can-com.ps1`, `lcd-upload-uart.ps1`) | V4.3 | **works** — `d2..d7` of status 0/1/0x8B are ignored (§2.5). **Exception:** a V2 host that expects `NAK 10` on BEGIN gets silence (§4.2) |
| new host | V4.2 or older | identity bytes are zero → fall back to today's single-node rules; print "pre-V4.3 node, batch not possible" |
| new host | V4.3 | full attribution (tag + opcode) and the per-node batch check |
| serial host (UART / Mini-USB) | V4.3 | same 8-byte frame; `Receive-Ack` ignores the new bytes; the silence rule is CAN-only (`s_srcCan`), serial unchanged; PROGRESS on serial is unchanged (§4.2.1) |
| V4.3 host, single node | V4.3 | §4.3b flow control; `COMMITTED` requires the END ACK or a successful read-back (§4.5); `COMMIT_UNKNOWN` is a reported outcome, never success |
| V2 host that sends `PROGRESS` / `ARM` (`tools/lcd-can-upload.js`) | V4.3 | broadcast PROGRESS becomes silent (no session, §4.2.1); it already cannot pass BEGIN on a V3+ node |
| **mixed bus**: V4.3 target + a V4.2 node | — | **unsupported for batch** (§4.7): the V4.2 node ignores the tag and its answers collide with the V4.3 node's |
| legacy `tools/lcd-can-ident.js` | V4.3 | three verdicts expect `NAK 10` (§4.2) and would report "silent" — updated in the compatibility stage (S-E) |

---

## 6. Files that would change (when the go is given)

| file | change |
|---|---|
| `firmware_4/app/proto.c` | `ack()` gains the identity block (opcode + floor + tag, e.g. `ack_for(op, status, detail)`); deferred session answers use the recorded completing half; targeted `PING` / `PROGRESS` (`d1..d4 = tag LE`); PROGRESS answered on CAN only while `session_alive()` (§4.2.1); silence for a non-addressed node (CAN only, incl. unknown opcodes); reject `0x2A0` frames with DLC ≠ 8 before dispatch; TARGET-for-another-tag drops the session (E1, with the §4.4 cleanup); `s_gapGate = 0` in `OP_BEGIN2` |
| `firmware_4/app/proto.h` | the layout constants (opcode in `d2`, floor in `d3`, tag in `d4..d7`; PING/PROGRESS target in `d1..d4`) |
| `firmware_4/app/app.h` | `APP_VERSION_MINOR` 2 → 3 (IDENT `d3 = 0x03`, doctor `04 03`, banner) |
| `firmware_4/VERSION.md`, `docs/lcd-node-protocol.md` | §2 frame layout, the silence rule, ack cadence §4.8 |
| `firmware_4/tests/session_data_model.js` | the model's `acks.push({status, detail})` (`:96`) gains opcode/floor/tag; new cases (§7) |
| `tools/uid-core.js` + `work/v36/host/uid-core.test.js` | `identityOf(bytes)` (op, floor, tag), `isLegacyAck(bytes)`; tests |
| `tools/lcd-can-v36-upload.js` | attribution by `tag` + `op`; §4.3b flow control (byte-based completion, PROGRESS anchor and resume); §4.3a first-DATA recovery; §4.3c window/phase/unsolicited rules; §4.5 END → APPLY ordering and `COMMITTED` / `FAILED` / `COMMIT_UNKNOWN`; `--nodes` batch, expected-set check, per-node verdicts |
| `work/v36/host/mock-node.js`, `v36-upload.test.js` | emit the identity block; new two-node test |
| `work/phase2/can-com.ps1`, `work/phase3/maint-server.ps1` | **frozen legacy batch implementation — not extended.** Their answer matching is identity-blind (`can-com.ps1:192-197`, `:461`, `:486-493`); document only |
| `tools/lcd-upload-uart.ps1`, `tools/lcd-upload.js`, `Lcd_node_gui/index.html` | none required (only the `lcd-upload.js` message if NAK 10 goes) |

---

## 7. Tests (offline first, then bench)

1. `firmware_4/tests/session_data_model.js`: identity block on status 0/1/`0x8B`, including the deferred
   session answer carrying the completing UID half's opcode (§4.1); a node without a session answers
   **nothing**; targeted `PING`/`PROGRESS` answered only by the tag **and** only with a live session;
   `s_gapGate` cleared by `OP_BEGIN` and by `OP_BEGIN2`; a TARGET with another tag drops the session only when
   `GEN_Usable && GEN_Newer`, and never changes `s_lastGen`.
2. `work/v36/host/uid-core.test.js`: identity parsing (LE), opcode, "all-zero identity = legacy".
3. `work/v36/host/v36-upload.test.js` + `mock-node.js`: the existing single-node flow still passes, plus:
   - partial final frame (`L mod 6 != 0`): completion only via PROGRESS (`uploaded == L`), never via the ACK detail;
   - ACK detail wrapping 255 → 0; duplicate ACK; stale ACK rejected by `cand > sent`;
   - lost periodic ACK recovered by PROGRESS; resume from `floor(uploaded/6)` with the gate armed;
   - final window < 64 frames: no periodic ACK, PROGRESS confirms the tail;
   - first DATA lost: PROGRESS `open == 0` → DATA 0 retried, no re-BEGIN;
   - PROGRESS `open == 0` mid-stream → object `FAILED`, **no** new BEGIN until the §4.3a safe transmission
     boundary is established; the batch stops when the boundary cannot be proven; a DATA frame queued into
     the mock behind the failure must never be accepted as the new object's DATA 0;
   - END `NAK 7` / END timeout: no blind re-END; `open == 1` → re-END; `open == 0` → read-back → `COMMITTED`
     or `FAILED`; no answer → `COMMIT_UNKNOWN`;
   - duplicate DATA while the gate is armed → `NAK 9` handled as gap/duplicate (probe PROGRESS);
   - two mock nodes with different tags on one stream — A's frames never enter B's verdict; the batch fails
     if B does not commit.
4. Discovery preflight: expected set vs discovered set — missing node → refuse; unexpected node → refuse;
   `0x81`/`0x82` pairing by adjacency.
5. `work/phase2/tests/run-tests.ps1`, `work/phase3/tests/run-phase3.ps1` keep passing (frozen path).
6. **Hardware (user):** two boards on the programming bus, batch to both, `verify` / doctor both, console
   `I` before and after; E1/E2 observability — no session-expiry line on node A after the hand-over, and a
   stale foreign TARGET does not drop the session.

---

## 8. Decisions, implementation parameters, unresolved items

### 8.1 Decided (Q1–Q6 and the rev 2 corrections)

| # | decision |
|---|---|
| Q1 | **layout A** — status 0 / 1 / `0x8B`: `d2` = answered opcode, `d3` = floor, `d4..d7` = UID tag LE (§4.1); deferred session answers use the completing UID half's opcode |
| Q2 | **S1** — a non-addressed CAN node is silent (§4.2); serial carriers unchanged; PROGRESS on CAN is session-gated (§4.2.1) |
| Q3 | **E1 + E2** — validated session hand-over + host wait measured from the last session-refreshing frame (§4.4) |
| Q4 | **sequential per-node batch** with preflight discovery; refuse on a missing or an unexpected node; no broadcast DATA (§4.3, §4.6, §4.7) |
| Q5 | **one host** — `tools/lcd-can-v36-upload.js`; the GUI/server drives it; `maint-server.ps1` / `can-com.ps1` frozen |
| Q6 | **V4.3** (`APP_VERSION_MINOR 3`, IDENT `d3 = 0x03`, doctor `04 03`) |
| rev 2 | byte-based DATA completion (§4.3b); first-DATA / PROGRESS recovery without claiming A/B/C are distinguishable (§4.3a); attribution limits stated honestly (§4.3c); END → APPLY ordering and `COMMITTED` / `FAILED` / `COMMIT_UNKNOWN` (§4.5); `d7 = 0` on status 5; `s_gapGate = 0` in BEGIN2; DLC ≠ 8 rejected on `0x2A0`; unknown opcodes silent on CAN without a session |
| rev 3 | recovery safety (§4.3a): `open == 0` is **not** a permission to re-BEGIN; a mandatory host-side **safe transmission boundary** must precede any new BEGIN; the batch stops when the boundary cannot be established |

### 8.2 Implementation parameters (measured and fixed in S-B — not source guarantees)

- retry budgets and deadlines: PROGRESS probe retries, DATA-0 retry rounds, object retry rounds, `T_ACK`,
  `T_END`, `T_PROG`;
- the quiet/drain window before BEGIN, before TARGET and between nodes — the earlier "1 s" and "5.5 s"
  figures are placeholders, not proven source guarantees (only 5.5 s = `SESSION_MS` + margin derives from a
  constant, `proto.c:78`);
- the inter-object session-freshness threshold (placeholder);
- the safe transmission boundary (§4.3a): how each layer — host queue, socket writes, dongle counters/buffer,
  wire silence, pending answers — is observed and validated is an implementation parameter; no quiet interval
  is a guarantee.

### 8.3 Unresolved / what the protocol cannot decide

- **No response carries an object-attempt identifier** → stale-vs-current ACK attribution can be reduced but
  not eliminated by the host (§4.3c).
- **No drain acknowledgement exists**: neither the node nor the dongle can prove that an injected DATA frame
  has been consumed or discarded, and a delayed DATA frame can be accepted silently by a later transfer
  (§4.3a). Until such a mechanism exists, re-BEGIN depends on the evidence-based safe transmission boundary.
- **PROGRESS cannot expose `s_pendOn`** → `open == 0` cannot distinguish a pending BEGIN, a failed
  `STORE_Begin` and an aborted upload (§4.3a); the host must not claim to.
- **No length/CRC metadata query exists**: `COMMITTED` is the node's word unless the object is read back with
  `OP_READ` and its CRC-32 recomputed locally (§4.5).
- **Discovery carries 10 of 12 UID bytes and no version** → the 96-bit check happens at session opening and
  the version gate is fail-closed only (§4.7).
- **E1/E2 are unproven until a two-board bench test** (§4.4).
- Whether the stale PING/session comment in `tools/lcd-can-v36-upload.js:511-513` is fixed in S-E, and whether
  `--settle` moves after APPLY in the same stage (recommended).





