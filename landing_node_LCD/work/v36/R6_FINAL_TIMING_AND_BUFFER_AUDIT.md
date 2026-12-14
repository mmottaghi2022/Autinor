# R6 — final timing and buffer audit

> **AMENDMENT (C1).** The TX term used throughout this document (§2 "1.50-1.70 ms" per two answers,
> and the 5.3-6.8 ms worst passes) reflects the code **as audited**, whose budget was 2 340/11 700
> iterations at an assumed 8 cycles. C1 corrected the constant to the measured 26 cycles, giving
> 720/3 600 iterations and **0.46-0.52 ms** for two answers at 500 kbit/s. The recomputed worst pass is
> **5.1-5.6 ms** against the same 6.89 ms window — a **19-26 % margin** instead of ~1 %.
> The erase cost (§1), the ring capacity (§3), the arrival maths and every other finding stand.
> See `R6_C1_TX_BUDGET_CORRECTION.md`.


Read-only. All values are **[D]** disassembly-derived, **[S]** source, **[C]** calculated,
**[E]** estimate, **[U]** needs the bench. No measurement exists in this environment.

## 1. The erase loop, in machine code (this is what dominates a pass)

`nand_wait(30000)` at `0x08003888`, loop body:

```
8003894  ldr  r2, [r3, #8]     ; GPIO IDR 0x40010c08  (r3 = 0x40010c00)
8003896  lsls r2, r2, #26      ; test bit 6 (R/B)
8003898  bmi.n 800389e         ; R/B high -> exit
800389a  subs r0, #1
800389c  bcs.n 8003894         ; loop while t != 0
```

5 instructions; cycles = `ldr` (APB2, 2-3) + `lsls` 1 + `bmi` not taken 1 + `subs` 1 + `bcs`
taken 3 = **8-9 cycles** [D]. So the earlier "8 cycles" assumption was right *for this loop*:

| operation | iterations | cycles | wall clock [C] |
|---|---|---|---|
| block erase (`nand.c:335`) | 30 000 | 240 000-270 000 | **3.33-3.75 ms** |
| page program (`nand.c:316`) | 8 000 | 64 000-72 000 | **0.89-1.00 ms** |
| page read settle (`nand.c:102`) | 800 | 6 400-7 200 | **0.09-0.10 ms** |
| reset (`nand.c:117`, boot only) | 40 000 | 320 000-360 000 | 4.4-5.0 ms |

The R6 report's erase range (1.67-3.50 ms) had a too-optimistic low end; the compiled code says
**3.33-3.75 ms**, which is also what the source comment "tBERS ~3.5 ms" claims.

`NAND_EraseBlock` itself (`0x08003cd4`) is straight-line: one `bl nand_wait` with `movw r0,#30000`
(`0x8003d08`). `STORE_Tick` (`0x08004320`) contains **exactly one** `bl NAND_EraseBlock`
(`0x8004346`) on a straight-line path with no loop [D] — the "at most one block per call" claim is
confirmed in machine code, not just in source.

## 2. Complete service interval (drain → next drain)

| component | at 500 kbit/s | at 100 kbit/s | basis |
|---|---|---|---|
| ring drain, ≤31 frames, handler 3-10 µs each | 0.10-0.31 ms | same (CPU-bound) | [C] |
| ≤2 answers × `ican_tx` budget | **1.50-1.70 ms** | 7.5-8.5 ms | [D] §3 of the disassembly audit |
| one `STORE_Tick` erase | **3.33-3.75 ms** | same | [D] §1 |
| `session_tick`, `discovery_tick`, ring bookkeeping | <0.05 ms | same | [S] |
| `read_tick`, only if a READ was armed *before* the upload | ≤0.60 ms | same | [C] |
| `USB_Poll` + `UIO_Poll` | ≈0.20 ms | same | [E] |
| RX ISR steals (≈16 frames × 10 µs) | ≈0.16 ms | same | [E] |
| **worst pass, no read armed** | **5.3-6.2 ms** | 12.0-13.0 ms | [C] |
| **worst pass, read armed earlier** | **5.9-6.8 ms** | 12.6-13.6 ms | [C] |
| lean pass (one erase, no TX stall) | 3.5-4.1 ms | 4.2-4.8 ms | [C] |

`PROTO_Poll()` → `PROTO_PollCan()` runs `session_tick`, `discovery_tick`, `read_tick`,
`ICAN_Service`, the drain, **then** `STORE_Tick` (`proto.c:2029`), then `PROTO_ServiceSession`.
So in **every** path the erase is after the drain — verified in `main.c:508`, and also through
`MENU_Run()`/`MENU_Demo()` because both call `PROTO_PollCan()`.

**Why the erase and the TX stall rarely occur at full cost together:** a mailbox only stays busy
for the whole budget when the bus is not draining it, and the same bus state is what stops the
host's frames from being acknowledged. The pessimistic column is a *bound*, not a prediction.

## 3. Ring capacity (verified, not double-counted)

| property | value | source |
|---|---|---|
| hardware FIFO0 depth | 3 | bxCAN, `ican.c:467-498` drains one mailbox at a time |
| software ring slots | 32 allocated, **31 usable** (one reserved so `head == tail` means empty) | `ican_ring.h:58`, `ican_ring.c:34` |
| producer / consumer | single producer (RX ISR) / single consumer (`ICAN_Pop`) | `ican_ring.h:48-51` |
| FIFO entries counted in the 31? | **no — they are additional**, and unclassified | — |
| FIFO overrun | detected separately, `s_fifoOverruns` (FOVR0) | `ican.c:43`, `:455-461` |
| software overflow: dropped frame | bulk DATA dropped (newest arrival); new count `lostData` | `ican_ring.c:48-52` |
| software overflow: control frame | dropped rather than displacing a queued control frame; `lostControl` | `ican_ring.c:56-60` |
| other frames | replace the newest queued frame; `overwrote` | `ican_ring.c:65-67` |

**Capacity used in the timing maths is the 31 slots only.** The 3 FIFO entries are reserve and are
*not* added.

## 4. Arrival maths

| | 500 kbit/s | 100 kbit/s |
|---|---|---|
| frame, nominal (111 bits) | 222 µs | 1.11 ms |
| frame, worst (130 bits) | 260 µs | 1.30 ms |
| ring window, nominal | **6.89 ms** | 34.4 ms |
| ring window, worst frame | **8.06 ms** | 40.3 ms |
| frames arriving during the worst pass (6.8 ms) | **30.6** | 6.1 |
| frames arriving during a lean pass (4.1 ms) | 18.5 | 3.7 |
| remaining frame margin, worst | **0.4 of 31 (~1 %)** | 24.9 |
| remaining frame margin, lean | 12.5 (40 %) | 27.3 |
| remaining time margin, worst | 0.09 ms | 27.6 ms |
| safety factor (window / worst pass), nominal | **1.01-1.30** | 2.5-5.4 |

**Conclusion:** at 500 kbit/s the bound is *not* comfortably met in the fully pessimistic
combination — 6.8 ms against 6.89 ms is a 1 % margin. It is met with 30-40 % margin in the case
that actually occurs (one erase, no TX stall, no read armed). The R6 report's "23 % margin,
5.3 ms" corresponds to the *middle* of the range, not its worst end.

**Bench measurement required to settle it:** `eraseMaxUs`, `drainMaxUs`, `ringHighWater` and
`ICAN_TxWaitMax()` during a 1.2 MB upload (§ of the hardware procedure). Until those exist, the
bound is a calculation with a documented worst case of ~1 % margin, not a proven safe envelope.

## 5. Audit D — preparation states and the page buffer

| question | answer | reference |
|---|---|---|
| max blocks for the largest object | 32 768 − 128 = 32 640 pages = **510 blocks** (66.8 MB) | `store.c:24,34`, `disk.h:53` |
| allocation complete before the first DATA is buffered | **yes** — `STORE_Begin` (`proto.c:525`) precedes `STORE_Data` (`:597`) | [S] |
| ≤1 block per `STORE_Tick` | **confirmed in machine code**: one `bl NAND_EraseBlock`, straight line | `0x8004346` [D] |
| `UP_PREP` interruptible safely | **yes** — the tick runs only from the loop | `proto.c:2029` |
| `UP_READY` reached exactly once | **yes** — the first check returns 0 unless `state == 1` | `store.c:659-666`, `0x8004336` [D] |
| erase failure stops safely | yes → 9, clears `s_upOn`/state/fill/plan | `store.c:668-681` |
| can preparation get stuck? | not permanently: if DATA stops, the 5 s deadline expires the session and its tick aborts the store | `proto.c:255-281` |
| session expiry during preparation | covered by the executed model + R5's single owner | tests |
| new transaction before the old is cleaned up | `STORE_Begin` starts with `if (s_upOn) STORE_Abort();` | `store.c:538-539` |

### First DATA payload

| question | answer |
|---|---|
| copied exactly once | yes — one copy loop at `store.c:622-642`, once per accepted frame |
| buffer init cannot erase it | `s_upFill = 0` in `STORE_Begin` (`:549`), **before** the copy |
| sequence advances only on acceptance | `want` derives from `STORE_Uploaded() = s_upWritten + s_upFill` (`:798-801`) |
| a refused frame does not advance | the guard (`:719-720`) returns **before** the copy |
| duplicates cannot be copied twice | refused in `proto.c:589-593` |
| out-of-order rejected | gap gate NAK 9 (`proto.c:574-582`) or the legacy resync |
| DATA during prep cannot overwrite accepted bytes | the copy appends at `s_upFill`; the guard refuses the only way past the end |
| program cannot start before the block is erased | a program needs `s_upFill == 2048` (`:631`), allowed only in `UP_READY` |
| PREP→READY preserves data | the transition writes only `s_upState` (`strb` to `0x20000f90`) |

### Capacity, recalculated

`2048 / 6 = 341` frames per buffer. For the largest real object (1.2 MB = 10 blocks):

| quantity | value |
|---|---|
| passes needed | 10 |
| 10 passes at 500 kbit/s (erase 3.5 + drain ≈ 0.4 ms) | ≈39 ms → **176 frames = 1 056 B** |
| worst case, ring full at every pass (31 frames = 186 B) | 10 × 186 = **1 860 B of 2 048 (91 %)** |
| margin in that case | 188 B ≈ **31 frames** |

**Guard reachable?** Only if >2 048 B (341 frames) are accepted before the plan completes, i.e.
more than 11 passes for a 10-block object. **Not reachable** for any object up to 11 blocks
(1.44 MB), which includes the 1.2 MB background.

## 6. Host compatibility (`tools/lcd-can-v36-upload.js`)

| situation | host behaviour | reference |
|---|---|---|
| progress ack lost | **no effect** — it filters `f.bytes[0] === 1`, never reads status 0 during DATA | `:409-411` |
| final ack lost | 10 × 400 ms, then "END: no reply - retrying the object" | `:422-431` |
| NAK 6 (the guard) | any NAK → `continue` → **whole-object retry** | `:411-414` |
| DATA timeout | no per-frame timeout; `sleep(opt.gap)` then a NAK scan | `:407-412` |
| duplicate DATA | never sent (monotonic `s`) | `:403-406` |

Independently confirmed: **any NAK triggers a whole-object retry** — safe (COW), only wasteful —
and NAK 6 is unreachable for supported objects (§5).

## 7. Audit E — RAM and stack (final ELF)

| item | value |
|---|---|
| `.data` | **48 B** |
| `.bss` | **15 624 B** |
| `._user_heap_stack` (heap 0 + 2 048 stack reserve) | **2 048 B** |
| image RAM used | **17 720 B** of 20 480 (86.52 %) |
| remaining margin to `_estack` | **2 760 B** |
| largest RAM objects (unchanged by R6) | `s_upBuf` 2 048 · `buf.1` 1 024 · `s_rx` 1 024 · `row.2` 768 · `s_map` 704 |
| new buffers introduced | **none** (R6 added 9 B of state + 2 B counter) |
| static worst-case thread stack | **1 180 B** |
| static worst-case ISR stack | **196 B** |
| combined static estimate | **1 376 B** of the 2 048 B reserve |

No unexpected buffer or large stack allocation. Stack **high-water cannot be measured without
hardware**; the 2 760 B margin is not free space for new statics.

## 8. Audit F — test evidence

| suite | compiled | executed | result |
|---|---|---|---|
| `tests/model/ring_model.js` | n/a (JS) | **yes** | **PASS** — 33 checks |
| `tests/model/session_model.js` | n/a | **yes** | **PASS** — 40 checks |
| `tests/model/expiry_model.js` | n/a | **yes** | **PASS** — 86 checks |
| `tests/model/prep_model.js` | n/a | **yes** | **PASS** — 58 checks |
| `tests/can_ring_test.c` | no host compiler | **no** | **NOT RUN** |
| `tests/proto_session_test.c` | no host compiler | **no** | **NOT RUN** |
| `tests/session_expiry_test.c` | no host compiler | **no** | **NOT RUN** |
| production `store.c` + `nand_stub.c` under QEMU | built earlier | **no** — `qemu-system-arm` exits `0xC0000135` (`STATUS_DLL_NOT_FOUND`) | **NOT RUN** |
| firmware build (app + bootloader) | **yes** | n/a | **PASS** |
| hardware | — | **no** | **NOT RUN** |

The four passing suites are **JavaScript transcriptions**, not the compiled firmware: they prove
decision tables, not NAND, not timing, not the emitted code. **No production C logic has been
executed in this environment.**

## 9. Verdict

**READY WITH CONDITIONS** — see the completion report for the condition list. The two blocking
conditions are that the TX budget's *documented* execution time is 3× optimistic (F-B1) and that
the fully pessimistic receive-service case leaves ~1 % margin, so the bench must measure
`eraseMaxUs`, `drainMaxUs` and `ICAN_TxWaitMax()` before any large upload is attempted.
