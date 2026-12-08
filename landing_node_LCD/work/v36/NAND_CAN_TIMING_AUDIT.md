# V3.6 — NAND / CAN graphics-upload timing audit

Status: **investigation complete, no source modified.** Companion documents:
`NAND_CAN_FLOW_CONTROL_DESIGN.md` (proposed architecture) and, once the code lands,
`NAND_CAN_IMPLEMENTATION_REPORT.md`.

Branch: `fix/v36-nand-can-flow-control` (based on `main` = `cc758bd`, with the V3.6 R5
session-lifecycle fix merged as `539c936`).

---

## 1. Method, and what this audit does not claim

Every statement below was read from the current source in `landing_node_LCD/firmware_4/app/`.
Line numbers are the file's own, as committed at `cc758bd` plus the R5 merge.

Three different kinds of number appear, and they are never mixed:

| kind | meaning here |
|---|---|
| **derived** | computed from source constants and the CPU clock (loop iterations × cycles) |
| **declared** | a value the source asserts in a comment, with no measurement in this tree |
| **not verified** | needs the fitted part's datasheet or the bench; listed as an open item |

This audit did **not** run anything on hardware, did not read the NAND datasheet, and did
not measure any duration. Where the source comment and the arithmetic disagree, both are
shown.

---

## 2. Constants that bound everything else

| constant | value | source |
|---|---|---|
| CPU clock | 72 MHz | `board.h:22` |
| NAND page | 2048 B + 64 B spare | `board.h:103`, `nand.h:4` |
| pages per erase block | 64 (128 KB) | `board.h:105` |
| first object page | 128 | `store.c:24` |
| last object page | 32 768 | `store.c:34` × `disk.h:53` |
| object area | 32 640 pages = **66.8 MB** | derived |
| directory pages | 0 and 64 | `store.c:22-23` |
| directory entries | 24 | `store.c:20` |
| upload page buffer | 2048 B | `store.c:112` |
| CAN receive ring | 32 slots, **31 usable** | `ican_ring.h:58` |
| CAN hardware RX FIFO | 3 frames (bxCAN FIFO0) | `ican.c:467-498` |
| CAN TX mailboxes | 3 | `ican.c:677-691` |
| session lifetime | 5000 ms | `proto.c:75` |
| progress-ACK cadence | every 16 accepted DATA | `proto.c:615-618` |

Device identity: `nand.h:2` names **K9F2G08U / S34ML** (2 Gbit, 2048+64 page, 64-page
block). The task also names **W29N01HVSINA** (1 Gbit). The firmware does not branch on the
ID — `NAND_Init()` only rejects `0` and `0xFFFFFFFF` (`nand.c:120`). **The fitted part is an
open item (§7); the two candidates' timings are NOT assumed identical.**

---

## 3. The path, operation by operation

"Blocks" = the operation is a fixed-delay busy loop. "IRQ on" = interrupts are not masked;
there is no critical section anywhere in `nand.c`, `store.c` or the frame handlers.

| # | operation | entry point | blocks? | IRQ on | RX ISR runs? | ring drained? | USB / IWDG | ACK before success? | leak on failure |
|---|---|---|---|---|---|---|---|---|---|
| 1 | OP_BEGIN | `proto.c:439-472` | no NAND | yes | yes | yes (next pass) | ok | no | ownership cleared if `STORE_Begin` never ran |
| 2 | first OP_DATA → object id from `payload[4]` | `proto.c:510-525` | **yes — see #3** | yes | yes | **no** | **no** | **yes: BEGIN's `ack(0,0)` at `:471` came first** | — |
| 3 | `STORE_Begin` → `alloc_run` → **erase loop** | `store.c:536-604`, loop `:595-600` | **YES: 1.7-3.5 ms × N blocks** | yes | yes (ring fills) | **no** | **no** | n/a (BEGIN already acked) | `s_upOn=0`; directory untouched (R1) |
| 4 | allocation only | `store.c:497-533` | RAM | yes | yes | no | ok | — | none |
| 5 | page-buffer accumulation | `store.c:622-642` | RAM + CRC | yes | yes | no | ok | — | — |
| 6 | NAND page program (buffer full) | `store.c:631-641` → `nand.c:299-320` | **0.44-0.93 ms** | yes | yes | no | no | **no: `ack(0,seq)` at `:615` comes after** | `s_needWrap=1`, returns 6 |
| 7 | periodic progress ACK | `proto.c:613-619` | no | — | — | — | — | it means *retained in RAM+NAND*, not committed | — |
| 8 | OP_END | `proto.c:652-745` | calls `STORE_End` | yes | yes | n/a (host waits) | **no** | no | see #13 |
| 9 | final partial page program | `store.c:674-679` | 0.44-0.93 ms | yes | yes | n/a | no | no | `s_upOn=0`, returns 6 |
| 10 | length + CRC verification | `store.c:664-673` | RAM | yes | yes | n/a | ok | — | returns 5 |
| 11 | directory commit + read-back | `store.c:386-446`, from `STORE_End` | **erase 1.7-3.5 ms + program + page read** | yes | yes | n/a | no | **no: ack follows `:696` returning 0** | `dir_commit_failed()` + R3 rollback |
| 12 | final ACK `ack(0,0)` | `proto.c:711-714` | no | — | — | — | — | only after `STORE_End()` == 0 | — |
| 13 | OP_ABORT / session expiry | `proto.c:848-853`, `:255-281` | **no NAND command at all** | yes | yes | yes | ok | — | flags cleared; blocks not reclaimed (COW by design) |

`STORE_Abort()` (`store.c:743-750`) clears `s_upOn` and `s_upFill` and issues **no NAND
command**, so aborting *between* operations is safe. Aborting *during* an erase is not
possible today: the erase loop cannot be interrupted by a frame, because a frame handler is
its caller.

### The ordering fact that matters

`proto.c:471` answers BEGIN **before any storage work exists**. Storage starts on the first
DATA frame (`proto.c:525`), inside the frame handler, by which time the host has already been
told "go" — so the erase burst happens while the host is streaming.

---

## 4. Timing quantification

### 4.1 CAN frame duration (derived, not assumed)

Standard 11-bit-ID data frame, DLC 8 — the format this protocol uses (`proto.h` ID_UP 0x2A0):

```
SOF 1 + ID 11 + RTR 1 + IDE 1 + r0 1 + DLC 4 + data 64 + CRC 15 + CRCdel 1
    + ACK 1 + ACKdel 1 + EOF 7 + IFS 3                     = 111 bits (no stuffing)
worst-case bit stuffing (a stuff bit after every 4 identical bits)   + 19  = 130 bits
```

| rate | nominal 111 bits | worst case 130 bits |
|---|---|---|
| **500 kbit/s** | **222 µs** | **260 µs** |
| 100 kbit/s | 1.11 ms | 1.30 ms |

The 250 µs figure in older notes is **not** used anywhere in this document.

### 4.2 How long the main loop may stall before DATA is lost

While a handler blocks, frames still enter the ring from the RX interrupt
(`ican.c:467-498`). Capacity is 31 ring + 3 FIFO slots, but the ring's overflow policy
(`ican_ring.h:14-45`) **drops arriving bulk DATA** and counts it in `lostData` — so the
usable stall budget is the ring alone:

| rate | 31 × nominal | 31 × worst |
|---|---|---|
| **500 kbit/s** | **6.9 ms** | **8.1 ms** |
| 100 kbit/s | 34.4 ms | 40.3 ms |

At 100 kbit/s no upload can run at all: TARGET requires exactly 500 (`proto.c:171-176`,
`:925`). That row is given only because the task asks for it.

### 4.3 NAND operation cost (derived)

`nand_wait(loops)` (`nand.c:63-82`) is **not** an R/B wait on this board: the R/B input does
not read back (`nand.c:57-59`), so it is a blind fixed delay followed by one status read.

| op | iterations | @4 cyc | @6.3 cyc | @8.4 cyc | source comment |
|---|---|---|---|---|---|
| page program | 8 000 (`nand.c:316`) | 0.44 ms | **0.70 ms** | 0.93 ms | "tPROG ~700 µs" |
| block erase | 30 000 (`nand.c:335`) | 1.67 ms | **2.63 ms** | 3.50 ms | "tBERS ~3.5 ms" |
| page read | 800 fixed (`nand.c:102`) | — | ~44 µs | — | "~44 µs at 72 MHz" |
| reset | 40 000 (`nand.c:117`) | — | ~3.5 ms | — | "tRST ~5 ms" |

The corners that agree with the source's own comments are 6.3 cycles (program) and 8.4
(erase); the spread is the honest uncertainty of a loop whose body is a GPIO read. **The true
value is bench-measured (open item).**

Datasheet maxima are **not** quoted here: the fitted part is unconfirmed and the two
candidates do not have identical specifications. What the firmware guarantees is that it
waits 8 000 / 30 000 iterations and then *reads the status byte* (`nand.c:71-80`). A part
slower than the loop therefore produces `NAND_FAIL` — a hard failure, not a slow success.

### 4.4 Object size → blocks → erase burst

`blocks = ceil(len / (2048 × 64)) = ceil(len / 131072)`

| object | bytes | pages | blocks | erase burst @2.63 ms/blk | slack @500k (6.9 ms) |
|---|---|---|---|---|---|
| FNT1 #1 (field log) | 1 625 | 1 | 1 | 2.6 ms | no loss |
| FNT2 #3 (field log) | 31 849 | 16 | 1 | 2.6 ms | no loss |
| whole observed pack | 41 910 | 21 | 1 | 2.6 ms | no loss |
| 128 KB picture | 131 000 | 64 | 1 | 2.6 ms | no loss |
| 256 KB picture | 262 000 | 128 | 2 | 5.3 ms | marginal |
| 480×272 raw 24-bit | 391 680 | 192 | 3 | 7.9 ms | **overflow begins** |
| **854×480 raw 24-bit** | **1 229 770** | **601** | **10** | **26.3 ms** | **~87 frames lost** |
| largest expressible | 66.8 MB | 32 640 | 510 | 1.34 s | ~6 000 frames lost |

**Threshold: from 3 blocks (~393 KB) an object's own erase burst can exceed the receive
window at 500 kbit/s.** The 1.2 MB background — which the GUI offers by name
(`Lcd_node_gui/index.html:1503`, "854x480 raw 24-bit = 1 229 770 B") — is four times over.

### 4.5 The page program is *not* the problem

One program (0.70 ms) is ~3 frames at 500 kbit/s against 31 slots, and it happens once per
341 DATA frames (2048/6): inside budget by a factor of ~10. The erase burst is the only
operation that scales with the object while the budget stays fixed.

### 4.6 Other blocking points found while tracing

| site | cost | note |
|---|---|---|
| `ican_tx()` `ican.c:679-691` | up to 40 000 iterations ≈ **3.3 ms**, then the frame is **dropped** (`ICAN_Send` `:703-721`) | every ack/NAK burns this when all 3 mailboxes are busy (stuck auto-retransmit) |
| `dir_load()` `store.c:302-320` | 2 page reads | boot only |
| `LAYOUT_Render` | ~490 ms (declared, `main.c:584`) | gated by `PROTO_QuietAll(1500)` / `PROTO_IsBusy()` (`main.c:586-616`) |
| `UART_Debug` beacon | 1.13 ms/line (declared, `main.c:646`) | gated by `PROTO_Quiet(150)` (`main.c:654`) |

---

## 5. Findings

**F1 — CONFIRMED, the defect: the erase burst runs inside a CAN frame handler.**
`proto.c:525` calls `STORE_Begin()`, which erases every block the object needs before
returning (`store.c:595-600`). Cost is `blocks × 1.7-3.5 ms` with **no** ring drain, and it
starts right after the BEGIN ack has already told the host to stream. The ring covers 6.9 ms;
a 1.2 MB object needs 26 ms. **Severity: high.**

**F2 — CONFIRMED: `alloc_run()` is safe and is not the problem.** RAM-only
(`store.c:497-533`), consults both directory generations (`store.c:79-105`), and returns
"no" instead of destroying anything. It must be kept exactly as it is.

**F3 — CONFIRMED: the progress ack already means FRAME_ACCEPTED, never COMMITTED.**
`STORE_Uploaded() = s_upWritten + s_upFill` (`store.c:798-801`) = bytes in NAND **or** in the
page buffer. The gap is that nothing tells the host how much it may safely send.

**F4 — CONFIRMED: the final ACK follows verification and commit.** `ack(0,0)` at
`proto.c:714` runs only after `STORE_End()` returned 0, which requires exact length
(`store.c:664-668`), CRC match (`:669-673`), the final page program (`:674-679`) and
`dir_commit()` with read-back (`:386-446`). No change needed — it must be *preserved*.

**F5 — CONFIRMED: abort/expiry cannot corrupt an in-progress NAND operation, because they
cannot run during one.** `STORE_Abort()` issues no NAND command (`store.c:743-750`) and the
R5 fix makes the tick the single owner of expiry (`proto.c:201-205`, `:255-281`). **This is
the main hazard of moving erases into a state machine and must be preserved explicitly.**

**F6 — CONFIRMED: `ican_tx()` can stall 3.3 ms and then drop the answer.**
`ican.c:679-691` spins 40 000 iterations for a free mailbox; `ICAN_Send()` then drops the
frame and counts it (`s_txNoMailbox`, `:703-721`). A dropped ACK is indistinguishable from a
lost frame at the host, and the spin itself costs 15 frames of ring budget.

**F7 — INFORMATIONAL: the existing counters are enough to prove the fix.** `lostData` /
`lostControl` / `overwrote` (`ican_ring.h:82-87`), `s_fifoOverruns`, `s_txNoMailbox`
(`ican.c:660-666`), `s_sesExpN` (`proto.c:108`). Missing: erase/program duration, ring
high-water mark, drain interval — added by the instrumentation task.

---

## 6. Static checks run over the current source

| check | result |
|---|---|
| blocking NAND call inside a CAN frame handler | **FOUND**: `NAND_EraseBlock` × N via `proto.c:525` → `store.c:596`; `NAND_WritePage` via `:634` (within budget); `STORE_End` via `:696` (host is idle then) |
| unbounded loop reachable from a handler | none found: `alloc_run` is bounded by the object area; the erase loop is bounded by `blocks`; `nand_wait` is bounded by its argument |
| unsafe NAND command overlap | none found: no NAND call is made while another is in flight — every call is synchronous and completes before returning |
| ACK before acceptance | **partial**: BEGIN is acked before storage exists (`proto.c:471`); DATA acks follow `STORE_Data` success (`:597-618`); END ack follows commit |
| ISR / main-loop shared state | `s_ring` head/tail single-producer/single-consumer (`ican_ring.h:48-51`); `msTimer` is the only other cross-context value |
| `msTimer` wraparound | all comparisons are `(uint16_t)(now - then)` diffs or `(int16_t)` deltas — verified in `session_alive`, `session_tick`, `PROTO_CanAge`, `PROTO_Quiet` |
| integer overflow in timing arithmetic | `blocks × NAND_PAGES_PER_BLK` on `uint32_t` with `blocks ≤ 510`: safe. `s_upWritten + s_upFill` on `uint32_t`: safe |
| transaction cleanup omissions | after R5: ownership/`pendOn`/`dataCount` cleared exactly once by tick, END, ABORT or a pre-empting TARGET |
| `IWDG` vs the longest step | **open item**: `IWDG->KR = 0xAAAA` once per pass (`main.c:505`); the reload period was not measured in this audit and the new state machine must keep every step below it |

---

## 7. Open items this audit cannot close

1. **Fitted NAND part** (K9F2G08U vs W29N01HVSINA) and its datasheet maxima for tPROG /
   tBERS / tR. The firmware does not identify the part (`nand.c:120`).
2. **Real loop-cycle cost** of `nand_wait()`, hence the real program/erase duration on this
   board. Derived range 1.7-3.5 ms per erase; measured value required.
3. **IWDG reload period** versus the longest permitted storage step.
4. **Actual host pacing** (burst size and inter-burst gap) at 500 kbit/s — needed to size the
   credit window. The tool's own defaults are in `tools/lcd-can-v36-upload.js`, which was not
   re-read in this pass.
5. Whether the board's 3-deep bxCAN FIFO is ever the binding constraint rather than the ring.



