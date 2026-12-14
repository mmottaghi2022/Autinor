# V3.6 — CAN RX cache: implementation recommendation

Companions: `CAN_RX_CACHE_RAM_FEASIBILITY.md` (RAM, reception path, NAND timing),
`CAN_RX_CACHE_ARCHITECTURE_COMPARISON.md` (capacity maths, four architectures).
Investigation only — **no source, host tool, test, protocol or build file was modified.**

---

## 1. Host-side behaviour (compatibility analysis only, `tools/lcd-can-v36-upload.js`)

| question | finding | reference |
|---|---|---|
| does the sender stream continuously? | **yes** — one frame per 6 bytes, no per-frame wait | `:400-413` |
| does it wait for progress ACKs? | **no** — it never reads `status 0` during DATA; only `status 1` (NAK) frames are collected | `:409-411` |
| what does a NAK cause? | **retransmission of the whole object** from offset 0, not of the frame | `:414` |
| does it pace itself? | after every `opt.burst` frames it sleeps `opt.gap` ms, then looks for NAKs; it also PINGs every burst to absorb a dropped first frame on the bridge | `:402`, `:407-412` |
| does it understand a "storage preparing" answer? | no — an unknown NAK goes through `classifyAnswer` and fails the object | `:411`, `:414` |
| does queue capacity change any protocol behaviour? | **no** — capacity is invisible to the host | — |
| is a credit protocol **necessary** after S1? | **no.** The host ignores status 0, so a credit frame would be ignored unless the host is changed. It becomes necessary only if the node cannot bound its own stall. | — |

Two consequences shape the recommendation:

1. **The host's only recovery is "restart the object".** Every avoidable NAK costs a full
   object re-send, so a design whose normal path produces NAKs is unacceptable even if safe.
2. **Credit would be a host+firmware change with no benefit while the stall is bounded.**

---

## 2. Decision

**Recommendation: architecture A — keep the existing ring, make the erase incremental.**

No additional CAN receive cache. **0 bytes** of new buffering.

### 2.1 Why, in the priority order given

| priority | how A satisfies it |
|---|---|
| 1. **No lost CAN DATA frames** | the longest stall becomes one erase (≤16 frames worst-derived) against 31 slots → **15 frames of margin (48 %)**, plus the untouched 3-deep FIFO. Today the same object needs 158 frames → 127 lost. |
| 2. **Sequence / duplicate handling** | untouched: `proto.c:570-594` is not modified, the `want`-based gate stays the only authority |
| 3. **COW and directory recovery** | untouched: `alloc_run()` and `dir_commit()` are not modified; a partially erased unreferenced run is harmless because neither directory names it |
| 4. **Abort / session expiry** | **improves**: a queued ABORT is seen after ≤3.5 ms instead of ≤26.3 ms, and `session_tick()` (`proto.c:1957`) is delayed ≤3.5 ms instead of ≤26.3 ms |
| 5. **500 kbit/s reliability** | ring window 6.9 ms nominal / 8.1 ms worst against a 3.5 ms worst step |
| 6. **RAM reserve** | **+34 B**, leaving **2,734 B** of margin and the 2,048 B stack reserve intact |
| 7. Performance | one extra loop pass per block: a 1-block object pays ~1 pass; a 10-block object pays 10 (≈ its own erase time, unchanged) |

### 2.2 Why not B, C or D

* **B (enlarge the ring).** Absorbing ten erases needs 127 usable slots → QLEN 128 →
  **+1,140 B**, leaving 1,628 B. It fits, but it does **not** bound the stall: an object of 12
  blocks (1.5 MB) needs 142 frames and defeats it again, and the 26.3 ms block also delays
  ABORT and `session_tick()` by 26.3 ms — a direct conflict with priority 4.
* **C (separate staging cache).** Same capacity need (≈1,428 B) **plus** a second ordering
  authority for sequence/duplicate/ownership/abort. The 2 KB page buffer already provides the
  runway needed (feasibility doc §3), so C duplicates a buffer that exists. Rejected on
  complexity and testability.
* **D (hybrid).** Only defensible **after a measurement** shows a pass longer than the ring
  window for a reason A does not remove. The single candidate is the `ican_tx` spin
  (`ican.c:679-691`, up to 3.3 ms per ack). If the bench measures it, add **8 frames = 96 B**
  — the smallest size that closes 6.9 → 8.7 ms — and no more.

### 2.3 The conditions A depends on (not optional)

1. **One erase per pass, never more.** `STORE_Tick()` erases exactly one block and returns.
2. **Exactly one call site** — inside `PROTO_PollCan()` after the drain
   (`proto.c:1968-1969`), so all three loops inherit it (`main.c:508`, `menu.c:239`,
   `menu.c:326`).
3. **No page program before the plan completes**; refuse (do not drop, do not ack) if the page
   buffer would overflow while preparing.
4. **`ican_tx`'s 40 000-iteration spin must be bounded or measured** — at 3.3 ms it can eat 15
   of the 31 slots in one pass. Bounding it to 2 000 iterations (0.17 ms) is a one-line change
   with no protocol effect.
5. **Instrumentation must prove the bound on hardware** (§4): without `eraseMaxUs` and
   `drainMaxUs`, "≤3.5 ms" stays a derivation, not evidence.

---

## 3. Implementation risks

| risk | severity | mitigation |
|---|---|---|
| `STORE_Tick()` called from two places → a block erased twice or state corrupted | high | one call site by construction; a test asserts `eraseN` increments by exactly 1 per call |
| abort during `UP_PREP` leaves an erased, unreferenced run | low | harmless under COW; counted, and `alloc_run` may reuse it (erase is idempotent) |
| NAK 8 unknown to the host → whole-object retry | medium | reachable only if the loop is starved >76 ms with a transfer open; the bench must show `dataRej == 0` |
| RAM/flash growth from the state machine | low | +34 B state, +46 B counters, measured against the 2,768 B margin |
| `ican_tx` spin remains | medium | bound it, or size D from measurement |
| the erase is still 3.5 ms inside one pass | accepted | 16 of 31 slots; the remaining 15 + 3 FIFO are the margin |
| an object larger than 66.8 MB | none | the object area itself bounds it (`store.c:34`) |

---

## 4. Tests required **before** any hardware validation

Ordered so that a failure stops the sequence. "Store harness" = production `store.c` +
`work/v36/sim/nand_stub.c` under QEMU.

| # | test | asserts |
|---|---|---|
| 1 | `STORE_Begin()` performs **no** NAND operation | `eraseN == 0`, `progN == 0` after the call |
| 2 | one block per `STORE_Tick()` | after *k* calls `eraseN == k`, `upErased == k` |
| 3 | plan completion | after `blocks` calls the state is READY; one more call changes nothing |
| 4 | 1-, 3- and 10-block objects | exactly `blocks` erases — no more, no fewer |
| 5 | erase failure at block *k* | returns 9, state IDLE, **nothing committed**, previous object still readable |
| 6 | page-buffer overflow while preparing | `STORE_Data` returns 8, `s_upFill` and the CRC unchanged, nothing programmed |
| 7 | duplicate first DATA frame | accepted once; `STORE_Uploaded()` advances once (`proto.c:589-593`) |
| 8 | abort during preparation | state IDLE, `s_upFill == 0`, no further erase on later ticks |
| 9 | session expiry during preparation | the tick aborts the store exactly once (`abortN == 1`), and the abort issues no NAND command |
| 10 | second BEGIN during preparation | previous plan discarded, new plan starts at `eraseN == 0`, no double erase inside one plan |
| 11 | normal object end-to-end | CRC verified, directory committed and read back, `commitFailN == 0` |
| 12 | recovery | a cut between commit and read-back leaves the previous generation selectable |
| 13 | ring policy (existing `can_ring_test.c`) | unchanged, plus a control frame arriving on a full ring |

**Environment caveat, unchanged:** this machine's QEMU cannot start
(`STATUS_DLL_NOT_FOUND` — `libcrypto-3-x64.dll` / `libssl-3-x64.dll` missing from
`C:\Program Files\qemu`, which needs elevation). The C tests can be **built** here and
**reported NOT RUN**; the JS mirrors run. Without an emulator, items 1-12 stay unproven.

---

## 5. Bench validation procedure — to be executed later, **not** by this task

Prerequisites: a node with the new image, the fitted NAND part identified, the dongle and one
other CAN node on a terminated pair.

| step | action | pass criterion |
|---|---|---|
| 0 | record image SHA-256 and the NAND ID (console `n`) | ID matches the part assumed in the timing table |
| 1 | 500 kbit/s, 120 Ω terminated pair, node + one listener | no error frames, `ICAN_Counters` clean |
| 2 | read counters **before**: `eraseN/eraseMaxUs/drainMaxUs/ringHighWater/lostData/dataRej` | baseline |
| 3 | upload one small object (1 625 B) | `eraseN == 1`, `lostData == 0`, `dataRej == 0` |
| 4 | upload a multi-block object (≈400 KB) | `eraseN == blocks`, `eraseMaxUs ≤ 3 500`, `lostData == 0` |
| 5 | upload a 1.2 MB raw 24-bit background — the case that fails today | `eraseN == 10`, `ringHighWater ≤ 16`, `lostData == 0`, object committed and painted |
| 6 | abort an upload mid-object | abort acknowledged, `abortN == 1`, nothing committed, previous object still painted |
| 7 | power-cycle during an upload, twice | node boots, previous generation selected, `commitFailN` consistent |
| 8 | repeat step 5 three times | identical results, no counter growth |
| 9 | read counters **after** and diff against step 2 | the deltas are the measured evidence for `eraseMaxUs`, `drainMaxUs`, `ringHighWater` |

**Not executed here.** No flash, no COM5, no CAN frame, no NAND operation, no upload.

---

## 6. What this task did **not** do

* No production source, host tool, test, protocol or build configuration was modified.
* No cache, no S1, no S2 was implemented.
* No new protocol status, capability bit or wire change was created.
* No hardware was touched.
* The three documents are **new, untracked, uncommitted** files in the working tree; the branch
  and its history are unchanged (`HEAD` = `992d9b1`, the previous task's documentation commit).
