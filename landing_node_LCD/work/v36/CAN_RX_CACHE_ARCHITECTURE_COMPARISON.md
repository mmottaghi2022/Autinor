# V3.6 — CAN RX cache: architecture comparison

Companion to `CAN_RX_CACHE_RAM_FEASIBILITY.md` (RAM budget, reception path, NAND timing).
Labels: **[L]** linker · **[S]** source · **[C]** calculated · **[E]** estimate · **[U]** needs hardware.

---

## 1. Frame timing — recomputed, not assumed

Standard 11-bit-ID data frame, DLC 8 (the only frame this protocol uses on `0x2A0`):

```
SOF 1 + ID 11 + RTR 1 + IDE 1 + r0 1 + DLC 4 + data 64 + CRC 15 + CRCdel 1
    + ACK 1 + ACKdel 1 + EOF 7 + IFS 3                       = 111 bits
worst case: + 19 stuff bits                                  = 130 bits
```

| rate | nominal (111 bits) | worst case (130 bits) |
|---|---|---|
| **500 kbit/s** | **222 µs** | **260 µs** |
| **100 kbit/s** | **1.11 ms** | **1.30 ms** |

A *control* frame has a different length in bits only when DLC ≠ 8; every frame in this
protocol is DLC 8 (`proto.c send_frame`, `ican.c:693-699`), so one number covers all of them.
Inter-frame spacing of one IFS (3 bits) is already included above; a host that adds a bus-idle
gap only *increases* the budget, so the nominal figures are conservative for the receiver.

**The 222 µs figure applies at 500 kbit/s only.** At 100 kbit/s the same frame is 5× longer,
so a fixed number of *frames* occupies 5× the time — which is why every capacity number below
is given per rate.

---

## 2. How many frames must a cache absorb?

Frames arriving during a stall of duration *T* = ⌈T / frame-period⌉. Bytes = frames × 12
(one ring slot is `uint16 id + uint8 dlc + uint8 data[8]` = 11 B, padded to 12 —
`ican_ring.h:60-64`).

| stall scenario | duration | frames @500k (222 µs) | bytes @500k | frames @100k (1.11 ms) | bytes @100k |
|---|---|---:|---:|---:|---:|
| worst **page program** | 0.93 ms [C] | 5 | 60 | 1 | 12 |
| **one** block erase (best est.) | 2.63 ms [C] | 12 | 144 | 3 | 36 |
| **one** block erase (worst derived) | 3.50 ms [C] | 16 | 192 | 4 | 48 |
| **three** erases (best est.) | 7.89 ms [C] | 36 | 432 | 8 | 96 |
| **three** erases (worst) | 10.5 ms [C] | 48 | 576 | 10 | 120 |
| **ten** erases (best est.) | 26.3 ms [C] | 119 | 1 428 | 24 | 288 |
| **ten** erases (worst) | 35.0 ms [C] | 158 | 1 896 | 32 | 384 |
| **worst single pass, S1 + current TX spin** | ≈10.6 ms [C] | 48 | 576 | 10 | 120 |
| **worst single pass, S1 + bounded TX spin** | ≈4.4 ms [C] | 20 | 240 | 4 | 48 |
| **a repaint starting mid-transfer** | 490 ms [E, `main.c:584`] | 2 207 | 26 484 | 441 | 5 292 |
| **unbounded** (menu trap, flash erase) | **no bound** | — | — | — | — |

### 2.1 Where 10.6 ms comes from

One pass of `PROTO_PollCan()` after S1 contains, at worst:

| element | time | source |
|---|---|---|
| drain ≤31 frames, handler cost 10-50 µs each | 0.3-1.5 ms | [C] from `handle_frame` work |
| up to 2 periodic acks × `ican_tx` spin (40 000 iterations) | up to 6.6 ms | `ican.c:681-691` |
| one bounded erase step | ≤3.5 ms | `nand.c:335` |
| `USB_Poll` + `UIO_Poll` | ≈0.2 ms | [E] |
| **total** | **≈10.6 ms** | [C] |

The ack spin dominates — and it is a *pre-existing* defect, not a property of the erase. If
the spin is bounded to 2 000 iterations (≈0.17 ms, still far longer than a frame needs on a
connected bus) the pass drops to **≈4.4 ms**.

### 2.2 Non-DATA traffic in the same window

While a transfer is open the host is streaming DATA; TARGET/UID/BEGIN are behind it. A
*stray* control frame (an ABORT from the operator, a 0x010 floor frame from a live bus) can
arrive during the stall. The ring policy handles it without extra capacity: a control frame
displaces the newest **DATA** slot (`ican_ring.c:56-60`), costing exactly one DATA frame —
recoverable by go-back-N. It never needs a reserved slot of its own, but it does consume one
frame of margin.

### 2.3 Overflow threshold

Overflow occurs when `frames needed > 31` (the usable ring, `ican_ring.h:58`) — or `> 34`
counting the 3-deep FIFO0, which is not classified and therefore must not be relied on.

| architecture | threshold at 500 kbit/s |
|---|---|
| today (synchronous erase) | **2 blocks** (5.3 ms → 24 frames is fine; 3 blocks = 36 frames overflows) |
| A (incremental erase) | the *largest single step*, not the object: 16 frames worst → never reached |
| B (ring 128) | 127 frames → ten erases fit with 8 frames to spare |
| B (ring 256) | 255 frames → ten erases fit with 97 to spare; **does not fit in RAM** (§4) |

---

## 3. The four architectures

### A. Existing ring + incremental erase (S1 from the design document)

`STORE_Begin()` allocates and records a plan; `STORE_Tick()`, called once per loop pass after
the drain, erases **at most one block**.

| dimension | assessment |
|---|---|
| RAM | **+34 B** (`upState`, `upBlocks`, plus the counters the instrumentation adds separately) |
| worst-case blocking | one erase = **≤3.5 ms** (16 frames) instead of N erases |
| max sustainable DATA rate | unchanged — limited by the bus, not the store |
| frame-loss risk | needs 16 of 31 slots → **margin 15 frames (48 %)**; the 3-deep FIFO is untouched reserve |
| complexity | low: one loop call site, one new NAK, no protocol change |
| abort / expiry | **improves**: a queued ABORT is served after ≤3.5 ms instead of ≤26 ms; expiry still cleaned by `session_tick()` between steps |
| host compatibility | total — no wire change at all |
| power-loss recovery | unchanged (COW + two directory copies untouched; a partially erased unreferenced run is harmless) |
| testability | high: the store harness can drive `STORE_Tick()` one step at a time and assert `eraseN` after each |
| long-term reliability | **scales with the object**: the stall is independent of object size |

### B. Enlarged CAN ring, keep the synchronous erase

| dimension | assessment |
|---|---|
| RAM | QLEN 128 → **+1,140 B** (127 × 12 + 8); QLEN 256 → +2,668 B |
| worst-case blocking | **unchanged: 26.3 ms** for ten blocks |
| frame-loss risk | QLEN 128 absorbs ten erases with 8 frames to spare; QLEN 256 would absorb 255 frames but leaves only 100 B of margin → **unsafe** |
| abort / expiry | **degrades**: an ABORT or a session frame sits behind up to 127 DATA frames; the loop cannot see it for 26 ms |
| host compatibility | total (no protocol change) |
| complexity | trivial to implement, **but `ICAN_RING_QLEN` must stay a power of two** (`% ICAN_RING_QLEN`, `ican_ring.c`) |
| testability | easy (ring policy is unit-tested already) |
| long-term reliability | **does not scale**: 12 blocks (1.5 MB) needs 142 frames > 127 |

### C. Separate DATA staging cache

| dimension | assessment |
|---|---|
| RAM | 119 frames = **+1,428 B** for ten erases; same scaling defect as B |
| worst-case blocking | unchanged (26.3 ms) |
| complexity | **highest**: a second producer/consumer pair, a second place where sequence, duplicate, ownership and abort must be enforced (`proto.c:570-594` semantics duplicated) |
| abort / expiry | must flush the staging queue on abort *and* keep it ordered with the ring — two queues, two orders |
| testability | worse: the ordering invariant now spans two queues |
| verdict | **rejected** — it duplicates the 2 KB page buffer's job (feasibility doc §3) at higher complexity and lower certainty |

### D. Hybrid: incremental erase + a small cache

A, plus 8 frames (96 B) or 24 frames (288 B) to cover the *tail* of a pass that A does not
remove — in practice the `ican_tx` spin (§2.1).

| dimension | assessment |
|---|---|
| RAM | **+130 B** (8 frames) or +322 B (24 frames) on top of A |
| worst-case blocking | one erase + one ack spin ≈ 4.4-10.6 ms → 20-48 frames: 8 frames covers 6.9→8.7 ms, 24 frames covers up to 12.2 ms |
| frame-loss risk | closes the gap only if the measured tail stays below the chosen size — **it is a sizing race again**, just a smaller one |
| complexity | A + a second consumer path (small) |
| abort / expiry | same as A (the cache only holds DATA) |
| proves safety margin? | **only after a bench measurement of the tail** |

---

## 4. Does a cache solve the bottleneck, or only absorb bursts?

**It only absorbs bursts.** The defect is that a *single function call* runs for a duration
proportional to the object size while the consumer is stopped. A cache changes

```
frames lost = frames arriving during the stall
```
into
```
frames lost = max(0, frames arriving during the stall − cache capacity)
```

so it converts a *scheduling* problem into a *sizing* problem: every object one block larger
defeats it again. Objective 1 ("no lost CAN DATA frames") is met only if the stall is bounded
**and** the bound is smaller than the buffer — i.e. both halves are needed, and the cheaper
half is the bound.

Three costs of a big cache go beyond RAM and frame loss:

1. **Abort latency.** With the synchronous erase, a queued ABORT is not seen for 26.3 ms. A
   127-frame ring does not change that; it only guarantees the ABORT is not *lost* — it is
   still 26 ms late. Priority 4 ("correct abort behaviour") is better served by A alone.
2. **Session expiry during a transfer.** `session_tick()` runs once per pass
   (`proto.c:1957`). A 26 ms stall pushes the tick late; if a pause lands near the 5 s deadline
   the expiry and the transfer cleanup are delayed by the same 26 ms. Under A the delay is
   ≤3.5 ms.
3. **IWDG.** `IWDG->KR = 0xAAAA` once per pass (`main.c:505`) with a 1 s period
   (`main.c:171-173`). Neither A nor B threatens it at 26 ms, but the 490 ms repaint is
   already 49 % of the budget — an argument for keeping every *new* blocking path short.

**Therefore the recommendation ranks A first, and treats any cache as insurance against a
tail that must first be measured** (recommendation document).
