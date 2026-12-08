# V3.6 — NAND / CAN flow-control design

Input: `NAND_CAN_TIMING_AUDIT.md` (findings F1-F7). Status: **proposal — no source modified yet.**

## 0. What has to change, and what must not

| must change | must not change |
|---|---|
| the erase burst leaves the frame handler (F1) | the graphics object format and the directory format |
| the receiver bounds what the host may send (F3) | CAN identifiers `0x2A0` / `0x2A1` / `0x7E0` |
| erase/program duration becomes observable (F7) | the power-cut guarantees (COW, two directory copies, R1/R3) |
| `ican_tx()`'s 3.3 ms stall becomes visible/deferred (F6) | the existing host tools' behaviour when they do not opt in |
| | single ownership of the session/tick transition (R5) |

The design is deliberately **two stages**. Stage 1 needs no wire change and closes acceptance
criteria 1, 2, 4, 5, 6, 7, 8 on its own. Stage 2 adds criterion 3 (the host cannot exceed
receiver capacity) through a capability-negotiated extension that a legacy host never sees.

---

## 1. Stage 1 — bounded storage state machine (no protocol change)

### 1.1 Shape

`STORE_Begin()` is split into a **plan** (cheap, handler-safe) and a **step** (bounded, loop-only):

```c
/* store.c */
enum { UP_IDLE = 0, UP_PREP, UP_READY };

int  STORE_Begin(kind, index, len, crc);   /* handler-safe: validate + alloc_run, NO NAND      */
void STORE_Tick(void);                     /* loop only: erase AT MOST ONE block per call      */
```

* `STORE_Begin()` keeps everything it does today **except** the `for (b = 0; b < blocks; b++)
  NAND_EraseBlock(...)` loop (`store.c:595-600`). It records `s_upBlocks` and `s_upErased = 0`
  and enters `UP_PREP`. `alloc_run()` is untouched (F2).
* `STORE_Tick()` erases exactly one block of the run and increments `s_upErased`. When
  `s_upErased == s_upBlocks` the state becomes `UP_READY`.
* The transfer is **open** from the moment `STORE_Begin()` returns (so `pendOn`/`STORE_Busy()`
  semantics are unchanged), but `UP_PREP` means "no page may be programmed yet".

### 1.2 Why the first DATA payload is never lost

`STORE_Data()` already copies bytes into the 2 KB page buffer (`store.c:112`, `:622-642`) and
only programs when the buffer fills. The buffer holds 341 DATA frames; at 500 kbit/s that is
**76 ms** of host time. Ten erase steps cost ~26 ms of NAND plus a few loop passes, so the
plan finishes long before the first page boundary is reached. The first DATA frame is stored
in RAM exactly as today.

### 1.3 The stall path (safety net, not the normal path)

If the buffer *would* overflow while still in `UP_PREP` (possible only if the loop is starved),
`STORE_Data()` must **refuse without consuming**:

```c
if (s_upFill + len > NAND_PAGE_SIZE && s_upState == UP_PREP)
    return 8;                     /* NAK 8 = storage preparing: not accepted, send it again */
```

The check is placed **before** the copy, so no byte of a refused frame enters the buffer or
the CRC — the host's `want` does not advance and it resends exactly that frame. This is the
"never acknowledge a payload that has not been accepted" rule: today the ack follows
`STORE_Data()` success (`proto.c:597-618`), and a refusal returns before the ack path.

New NAK detail **8** ("storage preparing, transient"). Details 7/9/10/11 keep their meanings,
so a host that has never heard of 8 sees an unknown NAK on a frame it can simply resend.

### 1.4 Scheduling owner

One new call, one place:

```
PROTO_PollCan():                                   proto.c:1945
    ICAN_DiagDump()                                (DIAG only)
    discovery_tick()
    session_tick()          <- expiry + cleanup, single owner (R5)
    read_tick()
    ICAN_Service()
    while (ICAN_Pop()) PROTO_OnFrame()   <- handlers: BEGIN plans, DATA buffers/refuses
    STORE_Tick()            <- NEW: one bounded erase step, never blocks on R/B
    PROTO_ServiceSession()
```

Because every loop that can receive a frame calls `PROTO_PollCan()` (`main.c:508`,
`menu.c:239`, `menu.c:326`), the step runs in all three. **No frame handler ever calls a NAND
function again.**

Ordering rationale: after the drain, so the first DATA that created the plan is followed by a
step in the same pass; before `ServiceSession()`, which may program flash.

### 1.5 Ownership, abort, expiry

* `STORE_Abort()` gains `s_upState = UP_IDLE; s_upBlocks = s_upErased = 0;` — still **no NAND
  command** (F5 preserved).
* Abort during `UP_PREP` leaves an erased-but-unreferenced run. That is safe (nothing in
  either directory names it) and `alloc_run()` may hand the same run out again later; erasing
  an erased block is idempotent, only wasteful. It is **counted** (`eraseN`) so a repeated
  erase is visible rather than hidden. Remembering the run across an abort would cost RAM this
  build does not have (86 % used); the decision is recorded here, not left implicit.
* Session expiry calls `STORE_Abort()` from `session_tick()` (`proto.c:272`) exactly as today —
  now guaranteed to happen between two bounded steps, never inside one.
* A second `BEGIN` during `UP_PREP`: `STORE_Begin()` already begins with
  `if (s_upOn) STORE_Abort();` (`store.c:538`), so the plan is discarded and re-planned. The
  carrier-ownership guard (`proto.c:454`) still prevents the *other* carrier from doing it.
* A NAND failure at step *k* returns 9 and clears the plan; blocks 0..k-1 stay erased and
  unreferenced. Nothing is committed, so the previously stored object is untouched.

### 1.6 What Stage 1 does *not* fix

The host still streams blindly for the first 341 frames. If a future loop path blocks for
>76 ms, DATA is still lost (detected, counted, recoverable by go-back-N). That is why Stage 2
exists.

---

## 2. Stage 2 — credit-based receive window (capability-negotiated)

### 2.1 Capability advertisement (the only wire byte a legacy host sees)

`IDENT` (`proto.c:419-435`) already carries two reserved zero bytes:

```c
ident[6] = PROTO_CAPS;   /* was 0 (proto.c:433). bit0 = credit flow control           */
ident[7] = 0;
```

A legacy host reads the same 8-byte frame it always did and ignores both. A new host sees bit0
and switches to credit pacing. **No new frame, no new ID, no format change.**

### 2.2 Credit frame (node → host)

| field | value |
|---|---|
| ID | `0x2A1` (`ID_DOWN`, unchanged) |
| `f[0]` | `STS_CREDIT` = **6** (unused today: 0 ack, 1 nak, 2 ident, 3 read-data, 4 session, 5 progress) |
| `f[1]` | credit 0..31 — frames the host may send right now |
| `f[2..7]` | 0 (reserved) |

Sent (a) right after the BEGIN ack with credit **0** while `UP_PREP`, (b) with the full window
when `UP_READY`, (c) again whenever the recomputed credit falls below 8, (d) 0 at END and on
abort/expiry. `STS_CREDIT` carries **no sequence number** and is not a progress ack — that is
what makes a delayed progress ack impossible to mistake for credit.

### 2.3 Credit computation

```
credit = HIGH_WATER - ican_ring_count(),   clamped to [0, 31]
HIGH_WATER = 16
```

16 outstanding frames leaves 15 ring slots plus the 3-deep hardware FIFO for control frames
(TARGET/ABORT) and retransmissions, so a control frame can never be the one dropped
(`ican_ring.h:34-41`). `credit == 0` is then a statement about ring occupancy, not a guess.

### 2.4 Host rule

* Send DATA only while `credit > 0`; decrement per frame transmitted.
* **Refill only from `STS_CREDIT`.** A progress ack (`status 0`, detail = sequence) never
  restores credit — this defeats a delayed or duplicated progress ack.
* On `credit == 0`: stop, bounded by a stall timeout expressed in frames-worth of bus time.
  Report "stalled at credit 0, object N, byte X".
* NAK 8 (`storage preparing`) means "resend this frame": the sequence is not advanced, so no
  corruption is possible.

### 2.5 Compatibility and migration

| host | behaviour |
|---|---|
| legacy (never reads IDENT caps) | unchanged; protected by Stage 1 |
| new host, caps bit0 = 0 (older node) | falls back to legacy pacing |
| new host, caps bit0 = 1 | credit pacing |

Both firmware paths run the same Stage-1 state machine, so a mixed fleet cannot corrupt
anything. Firmware first or host first are both safe.

---

## 3. ACK semantics

| milestone | signalled today | change |
|---|---|---|
| **FRAME_ACCEPTED** — 6 bytes retained in RAM | periodic `ack(0, seq)` every 16 frames, `seq = (STORE_Uploaded()/6)&0xFF` (`proto.c:613-618`) | unchanged; documented as RAM-level, not durable |
| **PAGE_PROGRAMMED** — 2 KB in NAND | not signalled individually | counter only, no wire change |
| **OBJECT_VERIFIED** — length + CRC | silent precondition of the final ack | unchanged |
| **OBJECT_COMMITTED** — directory written and read back | `ack(0,0)` at `proto.c:714`, only after `STORE_End()` == 0 | unchanged, and explicitly **not** implied by a progress ack |

Host distinguishes them structurally: commit is `status 0, detail 0` **answering END**;
progress is `status 0, detail != 0` **during DATA**.

---

## 4. Instrumentation (print-free during a transfer)

Source: **DWT cycle counter** (Cortex-M3), enabled once at boot
(`CoreDebug->DEMCR |= TRCENA; DWT->CTRL |= CYCCNTENA`). Resolution 1 cycle = **13.9 ns** at
72 MHz; it wraps every 59.6 s, far longer than any single NAND operation. Cost: two
`DWT->CYCCNT` reads (~4 cycles) per measurement. Fallback if the trace unit is unavailable:
`msTimer` at 1 ms, and the report says so.

| counter | type | purpose |
|---|---|---|
| `eraseN`, `eraseMaxUs`, `eraseTotUs` | u16/u16/u32 | prove the burst is gone; bound each step |
| `progN`, `progMaxUs`, `progTotUs` | u16/u16/u32 | page-program envelope |
| `readMaxUs` | u16 | worst page read |
| `nandFailN`, `nandTimeoutN` | u16 | status failure vs loop exhaustion |
| `ringHighWater`, `drainMaxUs` | u8/u16 | stall detection |
| `creditStallN`, `dupFrameN`, `dataAcc`, `dataRej` | u16 | flow-control behaviour |
| `abortN`, `commitFailN` | u16 | cleanup and recovery |

≈46 B RAM, no I/O, no printing. Exposed only through the existing idle-gated diagnostics
(`STORE_DbgPrint`, `NAND_DbgPrint`, the DIAG `[SES]`/ring lines) — never from a frame handler,
never while `PROTO_IsBusy()`.

---

## 5. Test strategy

| required group | vehicle | proves |
|---|---|---|
| allocation, erase, multi-block, max object, erase failure/timeout, abort during prep, duplicate first DATA | **real `store.c` + `nand_stub.c` under QEMU** (extend `work/v36/sim`) | production logic |
| page program: one page, many, final partial, timeout, FAIL, duplicate, abort during program, power cut | same harness | production logic |
| ring overflow, high-water, duplicate, retransmit | `tests/can_ring_test.c` (real `ican_ring.c`), extended | production logic |
| credit: zero-credit stall, lost/delayed progress ack, max window | new `tests/credit_test.c` + host unit tests | model of the credit rule |
| commit: CRC, dir failure, read-back mismatch, recovery generation | `store.c` harness with fault injection | production logic |
| session × storage | `tests/session_expiry_test.c` + `tests/model/expiry_model.js`, extended | lifecycle ordering |

The QEMU harness already runs the **production** `store.c` against a RAM-backed NAND with
erase/program fault injection (`work/v36/sim/`), which is what criterion 9 asks for. A JS
model is used only for the pure state machines, and is labelled as such.

**Environment caveat:** this machine's QEMU cannot start (`STATUS_DLL_NOT_FOUND`;
`libcrypto-3-x64.dll` / `libssl-3-x64.dll` missing from `C:\Program Files\qemu`, which needs
elevation to repair). C tests will be **built and reported NOT RUN** here unless that changes;
the JS mirrors run normally.

---

## 6. Staged plan and acceptance mapping

| stage | content | closes |
|---|---|---|
| **S1** | `STORE_Begin` split + `STORE_Tick` + NAK 8 + `STORE_Abort` state + loop hook | 1, 2, 4, 5, 6, 7, 8 |
| **S2** | IDENT caps + `STS_CREDIT` + credit computation + host pacing | 3 |
| **S3** | counters (DWT) + diagnostics printing | evidence for 1, 2 and the bench plan |
| **S4** | tests, build matrix, report, bench procedure | 9, 10 |

Each stage is separately committable and separately reviewable. **S1 alone makes a
multi-block erase incapable of starving CAN servicing**, because no single call erases more
than one block and every other call in the path is bounded by ≤0.93 ms.

## 7. Risks of this design

1. **The `UP_PREP` refusal changes a behaviour a legacy host has never seen** (NAK 8). It is
   only reachable if the loop is starved for >76 ms while a transfer is open, which today
   means a repaint or the menu — both already gated. It must be tested explicitly.
2. **More passes, slightly slower small uploads**: one extra loop pass per erase. A 1-block
   object pays one pass (~1 ms). Acceptable.
3. **DWT may be disabled** by an earlier boot stage; the fallback is `msTimer`, with coarser
   numbers.
4. **`ican_tx()`'s 3.3 ms stall** is *not* fixed by this design, only made visible. Deferring
   the answer would change protocol timing semantics; that is a separate decision.
5. **Ordering hazard**: `STORE_Tick()` must never be called from two places. That is enforced
   by construction (one call site) and asserted in the report.


