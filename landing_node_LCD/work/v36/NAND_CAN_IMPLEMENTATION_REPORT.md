# V3.6 R6 — implementation report

## 1. Identity

| | |
|---|---|
| branch | `fix/v36-nand-can-flow-control` |
| base | `main` = `cc758bd`, plus the R5 fix (`539c936`) and the R6 design documents (`992d9b1`) |
| commit | the commit that introduced **this file** — `git log -1 --format=%H -- landing_node_LCD/work/v36/NAND_CAN_IMPLEMENTATION_REPORT.md` |
| pushed / merged | **no** (prohibited) |
| hardware touched | **none**: no flash, no COM5, no CAN frame, no NAND operation, no upload |

## 2. Files changed and why

| file | change | reason |
|---|---|---|
| `app/ican.c` | `ican_tx_budget()`; `ican_tx()` waits that budget instead of 40 000 iterations; `s_txWaitMax`; `ICAN_TxWaitMax()`; no-retry rationale in `ICAN_Send` | a TX stall of up to 8.8 ms per pass could starve the RX ring on its own (criterion 8) |
| `app/ican.h` | `ICAN_TxWaitMax()` declaration | expose the diagnostic |
| `app/store.c` | `UP_IDLE/UP_PREP/UP_READY`; `STORE_Begin()` no longer erases; new `STORE_Tick()` (one block per call); guards in `STORE_Data()`/`STORE_End()`; `STORE_Abort()` clears the plan; `STORE_MapSave()` drives its own preparation | a ten-block erase inside a CAN DATA handler blocked reception for 26.3 ms against a 6.9 ms ring (criteria 1-3) |
| `app/store.h` | `STORE_Tick()` declaration | the public contract of the single scheduling owner |
| `app/proto.c` | one call, `(void)STORE_Tick();` at `:2029` after the drain, before `PROTO_ServiceSession()` | single owner, inherited by all three loops |
| `tests/model/prep_model.js` | **new**, 58 checks | executed evidence for the state machine |
| `tests/run-tests.ps1` | mirror list gains `prep_model.js` | keep the suite complete |
| `work/v36/CAN_TX_BLOCKING_ANALYSIS.md`, `NAND_INCREMENTAL_ERASE_IMPLEMENTATION.md`, `NAND_CAN_COMBINED_TIMING.md`, this file | **new** | required deliverables |

Not touched: `firmware_2`, `firmware_3`, GUI, host tools, the graphics object and directory
format, generation/recovery, `alloc_run()`, `dir_commit()`, the R5 fix.

## 3. Before / after

```
BEFORE  first DATA -> STORE_Begin -> alloc_run -> N x NAND_EraseBlock()  (26.3 ms, inside the handler)
        answer path -> ican_tx -> spin 40 000 iterations (4.4 ms) or drop

AFTER   first DATA -> STORE_Begin -> alloc_run -> record the plan (NO NAND)
        PROTO_PollCan (after drain) -> STORE_Tick -> ONE erase (1.7-3.5 ms)
        answer path -> ican_tx -> wait one frame time (0.26 ms @500k) or drop
```

## 4. Evidence

### 4.1 Builds — **PASS**

| | result |
|---|---|
| application | **rc 0** — 22 sources + CMSIS + startup all compiled |
| bootloader | **rc 0** |
| FLASH | **51,136 B / 55 KB = 90.80 %** (was 50,780 B / 90.16 %) |
| RAM | **17,720 B / 20 KB = 86.52 %** (was 17,712 B) |
| stack reserve | 2,048 B untouched (static worst case 1,376 B) |
| remaining RAM margin | **2,760 B** |
| new state | 9 B (`s_upState`, `s_upBlocks`, `s_upErased`) + 2 B `s_txWaitMax` |
| compiler warnings | **none from the changed files** |
| linker warnings | only the pre-existing `nosys` stubs and `LOAD segment with RWX permissions` |
| image hashes | `lcdnode.hex` 143,910 B `938D46B36CD8D074…` · `lcdnode.bin` 51,136 B `37BE7E063562A47A…` · `lcdnode.elf` 627,988 B `67504242B6836357…` · `boot.bin` 1,716 B `B2DD1FEB4737AA1F…` |

### 4.2 Tests — per suite

| suite | kind | result |
|---|---|---|
| `tests/model/ring_model.js` | executed | **PASS** — 33 checks |
| `tests/model/session_model.js` | executed | **PASS** — 40 checks |
| `tests/model/expiry_model.js` | executed | **PASS** — 86 checks |
| `tests/model/prep_model.js` | executed | **PASS** — 58 checks (R6) |
| `tests/can_ring_test.c` | C | **NOT RUN** — no x86 compiler here |
| `tests/proto_session_test.c` | C | **NOT RUN** — same |
| `tests/session_expiry_test.c` | C | **NOT RUN** — same |
| store/NAND harness (`work/v36/sim`) | C on QEMU | **NOT RUN** — `qemu-system-arm.exe` exits `0xC0000135` (`STATUS_DLL_NOT_FOUND`); `libcrypto-3-x64.dll` / `libssl-3-x64.dll` are missing from `C:\Program Files\qemu`, and repairing that needs elevation, which the brief forbids me to request |

`run-tests.ps1`: `RESULT: all 4 JavaScript mirror program(s) pass; the 3 C program(s) were NOT run
(no host compiler)`, exit 0.

**A real defect was caught by the executed tests:** the first `t_end_before_ready()` used a 100-byte
object (1 block), so one tick completed the plan and the state was READY, not PREP. The test was
wrong, not the code; it now uses a 2-block object and asserts `UP_PREP` after 1 of 2 erases.

### 4.3 What the executed tests do and do not prove

`prep_model.js` is a **transcription** of `store.c`, not the compiled code. It proves the state
machine's invariants (begin erases nothing, exactly one block per tick, first payload kept once,
abort leaves no further erase, END impossible before READY, guard unreachable for ≤11 blocks,
erase failure abandons without committing). It proves **nothing** about NAND hardware, timing, or
the emitted code. The TX bound has no executed test at all: `ican_tx()` reads `CAN1->TSR`.

## 5. Remaining risks

1. **No hardware validation.** "A 1.2 MB object now uploads without frame loss" is arithmetic.
2. **Erase duration is a blind delay** (`nand.c:57-59`) and the fitted part is unidentified
   (`nand.c:120`). A part slower than 30 000 iterations fails the status read and abandons the
   object — existing behaviour, now one block at a time.
3. **The 1.44 MB preparation limit** is documented, not enforced by a protocol code; above it the
   guard returns existing code 6 and the host retries the object. No such object exists.
4. **TX drops remain possible** on a bus that is not draining mailboxes: counted, bounded at
   0.26 ms per answer at 500 kbit/s.
5. **The margin assumes the traffic envelope** (one upload, no second DATA source).
6. The 23 % worst-pass margin rests on **estimated** `USB_Poll` / `UIO_Poll` / ISR costs.

## 6. Hardware tests NOT performed

| step | action | pass criterion |
|---|---|---|
| 0 | record image SHA-256 and NAND ID (console `n`) | part identified |
| 1 | 500 kbit/s, 120 Ω pair, node + listener | no error frames |
| 2 | read `eraseMaxUs`, `drainMaxUs`, `ringHighWater`, `lostData`, `txNoMailbox`, `ICAN_TxWaitMax()` | baseline |
| 3 | upload 1,625 B | 1 erase, `lostData == 0` |
| 4 | upload ≈400 KB (3 blocks) | 3 erases, `lostData == 0`, `eraseMaxUs ≤ 3 500` |
| 5 | upload the 1.2 MB raw-24-bit background | 10 erases, `ringHighWater ≤ 16`, `lostData == 0`, painted |
| 6 | abort mid-object | abort acked, nothing committed, previous object still painted |
| 7 | power-cycle during upload, twice | boots, previous generation selected |
| 8 | repeat step 5 three times | identical, no counter growth |
| 9 | diff counters against step 2 | the measurements this report lacks |

## 7. Verdict

| dimension | status |
|---|---|
| **source-level correctness** | **believe**: the erase left the frame handler, one block per call, one owner, first payload preserved, commit impossible before READY, abort issues no NAND command; `alloc_run`, `dir_commit`, COW and R5 untouched |
| **executed test evidence** | **partial**: 217 mirror checks pass (33 + 40 + 86 + 58); the four C suites and the QEMU harness were **NOT RUN** |
| **build evidence** | **complete**: both images build clean, RAM +8 B, flash +356 B, no new warnings |
| **timing estimates** | **calculated only**: worst pass ≈5.3 ms against a 6.89 ms nominal window (23 % margin) |
| **hardware validation** | **outstanding**: every item in §6 |

