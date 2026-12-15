# V3.4 — Implementation Report

Status: **source, tests and builds complete. No hardware was touched.** This report is the deliverable of
the "GO — V3.4 CAN Session Reliability" authorisation; bench work awaits separate approval.

Scope actually executed: create `firmware_3/`, implement D1 (session servicing), D2 (receive-queue
classification), D3 (diagnostics), extend the tests, build release and DIAG images, re-run the host suites.
Not executed, by instruction: flashing, CAN transmission, connection to the controller or elevator network,
NAND access, bitrate changes, edits to V3.3/V2.56, edits to the GUI or the Phase 2/3 host code.

---

## 1. The V3.3 defects that are corrected

### D1 — a pending session could never be completed while the panel menu was open

The evidence chain, all from the copied V3.3 sources:

| step | source | what it does |
|---|---|---|
| frames are drained | `proto.c` `PROTO_PollCan()` | `while (ICAN_Pop(...)) PROTO_OnFrame(...)` |
| the pair creates the pending state | `proto.c:1044` | `s_ses.state = SES_PENDING;` and **sends nothing** |
| completion lives elsewhere | `proto.c` `PROTO_ServiceSession()` | persists the generation, then sends `SES_ACCEPT` |
| the only caller was the main loop | `main.c:593` | `PROTO_ServiceSession();` |
| the menu loop drains too | `menu.c:239` | `PROTO_PollCan();` — and nothing else |
| the demo loop drains too | `menu.c:326` | `PROTO_PollCan();` inside `MENU_Demo()`'s own `while (1)` |
| nothing expires it either | `proto.c:217-219` | `session_tick()` returns early **unless `state == SES_OPEN`** |

So with the menu open a matched UID pair set `SES_PENDING` and **no code path could ever complete or expire
it**. The consequences, in order: no `ACCEPT` is ever sent; the host waits its full timeout and reports
"state unknown"; every later UID half is silently rejected by the `state != SES_NONE` guard at
`proto.c:1002`; `BEGIN` is refused because pending is not alive; and only a fresh `TARGET` clears the state
(`OP_TARGET` resets it). Nothing appears on the bus at any point, which is exactly why this could not be
diagnosed from a capture.

**Correction to my own Stage-1 audit.** The audit (and the earlier V3.2-era note) described this as a
session that "expires silently after 5 s". That is wrong: `session_tick()` does not touch a pending session,
so it *lingers* indefinitely. The defect is therefore worse than described — a stuck node, not a 5 s delay —
and it is the corrected behaviour that the new test asserts (`V3.3/menu: the session LINGERS`).

### D2 — the receive queue applied the bulk-DATA overflow rule to session frames

`ican_ring_push()` in V3.3 branched on the CAN **id** only:

```c
if (f->id == 0x2A0u) { /* full: drop the arriving frame */ }
```

One id carries two unrelated traffic classes. `0x2A0` with `OP_DATA 0x03` is bulk upload bytes, where
dropping the arriving frame is correct (the host recovers by go-back-N). `0x2A0` with `TARGET 0x0B`,
`UID_LO 0x0C`, `UID_HI 0x0D` (and `BEGIN`, `BEGIN2`, `END`, `APPLY`, `ABORT`, `READ`, `ARM`, `PING`) is
session control, which carries **no sequence number on the wire**, so a lost one is undetectable by the host
and unrecoverable — it can only time out. A full queue therefore discarded session frames silently.

The V3.3 ring had already fixed the *write* to the empty slot; the classification the write is reached
from was still wrong. D2 fixes the classification.

### Also corrected in the tree (not a firmware defect)

`tests/can_ring_test.c` claimed eight cases in its header and implemented four, and had **no `main()`** — it
had never been runnable. It is now complete and runnable, and `tests/run-tests.ps1` (referenced by the
file's own header but absent from the tree) now exists.

---

## 2. Source files changed

Baseline `firmware_2/` (V3.3) → candidate `firmware_3/` (V3.4). Nothing else in the copy was modified.

| file | change | SHA256 (16) after change |
|---|---|---|
| `app/app.h` | `APP_VERSION_MINOR` 3 → 4; version comment | `16c77b7fbbde5d57` |
| `app/proto.c` | D1 call site + D3 counters and `[SES]` DIAG line | `ef20bd2006d471d6` |
| `app/main.c` | D1: old call site removed | `f0a11ad9b2cd0438` |
| `app/ican_ring.c` | D2: three-way classification, separated counters | `93f2cf214a3dfa6a` |
| `app/ican_ring.h` | D2: policy documentation, classifier, accessors | `90ead95b36c26a89` |
| `app/ican.c` | D3: FOVR0 + TX-no-mailbox counters, `ICAN_RingStats()`, DIAG dump | `a0c8b27c53b66a8d` |
| `app/ican.h` | `ICAN_RingStats()` declaration | `5e3880eb9cc0b065` |
| `tests/can_ring_test.c` | cases 5–10, `main()`, V3.4 expectations | `d81c6142e8bd2f68` |
| `tests/proto_session_test.c` | new — session servicing model | `35fbd58bc3340ee8` |
| `tests/run-tests.ps1` | new — builds and runs both tests | `9bd7483fca551386` |
| `tests/model/ring_model.js` | new — executable mirror | `5bc19cea79739f51` |
| `tests/model/session_model.js` | new — executable mirror | `067161a0ad8c658a` |
| `VERSION.md` | new — baseline and version identity | `2a7b678e806c146b` |

`app/proto.h` is byte-identical to V3.3 (`67b0d360e142d0d1`): the change needs no new public declaration,
because the DIAG print lives inside `proto.c` and the ring counters are reached through `ICAN_RingStats()`.

**Version identity.** `APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 4`, defined only in `app/app.h`. On the wire:
`IDENT` (0x2A1 answer to `OP_PING`) carries the minor in `d3` → **`0x04`**; the doctor answer (0x7E0 `'N'`)
carries `d2`=major, `d3`=minor → **`03 04`** (V3.3 answered `03 03`).

---

## 3. D1 — session servicing design

### The call sequence, in all three modes

```
PROTO_PollCan()                                    proto.c   (one function, one order)
  ├─ #ifdef DIAG_TRACE  ICAN_DiagDump()
  ├─ discovery_tick()
  ├─ session_tick()          expires ONLY state == SES_OPEN            (unchanged from V3.3)
  ├─ read_tick()             bounded OP_READ work
  ├─ ICAN_Service()          FIFO0 drain with the PRIMASK save/restore  (unchanged)
  ├─ while (ICAN_Pop(...)) PROTO_OnFrame(...)
  │      └─ OP_TARGET / OP_UID_LO / OP_UID_HI  →  s_ses.state = SES_PENDING   (no answer)
  └─ PROTO_ServiceSession()   persist → read back → open → SES_ACCEPT   ← V3.4, single call site
```

* **main loop:** `PROTO_Poll()` → `PROTO_PollCan()` once per pass. `main.c` no longer calls
  `PROTO_ServiceSession()`; the block that used to call it is replaced by a comment naming the new site.
* **menu loop:** `MENU_Run()` → `PROTO_PollCan()` (`menu.c:239`) → the same completion, in the same pass.
* **demo loop:** `MENU_Demo()` → `PROTO_PollCan()` (`menu.c:326`) → the same completion. This is a third
  execution mode — its own infinite paint loop — which in V3.3 was equally unable to answer a session.

### Why completion cannot be missed in either mode

The only code that can create `SES_PENDING` is `PROTO_OnFrame()`, and the only way a frame reaches it is the
`ICAN_Pop()` loop inside `PROTO_PollCan()`. The completion call is on the same path, after that loop, before
the function returns. Whoever drains the frames therefore finishes the session those frames created — not
"eventually, when the main loop resumes". The window between draining the second UID half and persisting the
generation is one pass of the running loop (microseconds to a few milliseconds), and because the pair is
completed in the same pass it is also answered in the same pass.

The caller set was verified by search rather than assumed: `PROTO_PollCan()` is referenced **four** times in
the tree — its definition (`proto.c:1945`), `PROTO_Poll()` (`proto.c:2074`), `MENU_Run()` (`menu.c:239`) and
`MENU_Demo()` (`menu.c:326`). V3.3 had three execution modes that drain frames and only one that could
complete a session; V3.4 has the completion on the drain itself, so all three do.

### The properties the brief required

| requirement | how it is met |
|---|---|
| matched pair must not stay pending because the main loop is bypassed | completion is inside the function that both loops call |
| preserve the 5 s deadline | `SESSION_MS 5000` untouched; `session_touch()` unchanged; the deadline still starts at the UID pair |
| do not expire a pending session silently | `s_sesExpN` counter in every build + `[SES] … expired=` line in the DIAG build. No bus answer is added: an unsolicited frame on expiry would be a protocol change, which §6 forbids |
| single ownership of state transitions | `PROTO_ServiceSession()` remains the only writer of `SES_OPEN` and the only sender of `SES_ACCEPT`; one call site |
| no re-entrant or duplicate completion | the function's first statement is `if (s_ses.state != SES_PENDING) return;` and it sets `SES_OPEN` before returning, so any second call is a no-op. `CFG_SetGen()` runs once, one `ACCEPT` is sent (tests 6 and 8) |
| generation persistence and its failure handling preserved | the V3.2 order is untouched: `CFG_SetGen()` → read-back verify → `SES_OPEN` → `SES_ACCEPT`; a failed write still drops the session with `SES_GEN_FAIL` (test 7) |
| no blocking delays introduced | the flash write stays outside the frame handler, exactly as in V3.3; nothing waits on the bus or the UART |

### One consequence worth stating

While the menu is open the session is now completed from menu context. That was already true of every other
protocol action available in the menu (the menu drains, answers `TARGET`, answers `PING`, serves the doctor) —
D1 makes session completion consistent with them rather than exceptional.

---

## 4. D2 — receive-queue classification design

`ican_ring_push()` now classifies the **arriving frame** and, when the queue is full, the **newest queued
frame**:

| arriving frame | queue full — action | return | counter |
|---|---|---|---|
| bulk DATA (`0x2A0` + `OP_DATA 0x03`) | drop the arriving frame | `DROPPED` | `lostData++` |
| session control (`0x2A0`, any other opcode) **and** newest queued is DATA | replace the newest queued frame | `OVERWROTE` | `overwrote++` |
| session control **and** newest queued is control | drop the arriving frame | `DROPPED` | `lostControl++` |
| anything else (`0x010`, `0x7E0`, `0x2A1`, `0x02C`, …) | replace the newest queued frame (V3.3 behaviour) | `OVERWROTE` | `overwrote++` |

* **Bulk DATA policy unchanged.** An arriving DATA frame is still dropped when the queue is full, so the byte
  stream stays contiguous and go-back-N still resends from exactly that point (V2.53 behaviour, untouched).
  The only new cost is that a session frame may displace *one* queued DATA frame — the loss the upload is
  designed to recover from.
* **TARGET / UID_LO / UID_HI can no longer be discarded by the DATA rule.** They take the control branch.
* **No unread control frame is overwritten.** The control branch only displaces DATA. If the newest slot
  already holds a control frame, the arriving control frame is dropped **and counted**, never written over it.
* **The failure case is defined, not hidden.** A queue full of control frames means the loop stalled long
  enough to accumulate 31 session frames — a fault in its own right. The frame is dropped, `lostControl`
  counts it, and the DIAG build prints it. A conforming host never triggers it, because it waits for the
  `TARGET` answer before sending the UID halves; a burst with no consumer can preserve only the first control
  frame, which is documented in the header and asserted in test 9.
* **Nothing about the protocol changed.** The classifier reads `id`, `dlc` and `data[0]` against two constants
  (`ICAN_RING_ID_UP 0x2A0`, `ICAN_RING_OP_DATA 0x03`) duplicated from `proto.h` on purpose, so the module
  stays host-compilable — the reason `ican_ring.c` exists at all.

---

## 5. D3 — diagnostic counters and behaviour

### Always compiled (release and DIAG) — two instructions each, saturating, no I/O

| counter | site | meaning |
|---|---|---|
| `s_fifoOverruns` | `ican.c` `fifo_drain()` | an `FOVR0` event was seen and cleared. The frame is **gone** and the cell does not retry — nothing else in the tree could ever reveal it (V3.3 read the flag nowhere) |
| `s_txNoMailbox` | `ican.c` `ICAN_Send()` | all three TX mailboxes were busy for the whole bounded spin, so the frame was never queued. A refused answer is invisible on the bus |
| `lostData`, `lostControl`, `overwrote` | `ican_ring.c` | the three loss classes of §4 |
| `s_sesPendingN`, `s_sesDoneN`, `s_sesExpN`, `s_sesRejNet`, `s_sesRejId`, `s_sesRejGen`, `s_sesRejUid`, `s_sesGenFailN` | `proto.c` | session created / completed / expired, and every rejection with its reason |

`ICAN_RingStats(&lostData, &lostControl, &overwrote, &fifoOverruns, &txNoMailbox)` reads all five CAN-side
counters through one call; any pointer may be NULL. It is available in the release build (the counters exist
there); nothing calls it unless DIAG code does, and `--gc-sections` removes it from the release image.

### Compiled only with `DIAG_TRACE`

* `ICAN_DiagDump()` — the existing capture ring, now also printing
  `ldata= lctl= over= fovr= txnom=` on its `[DIAG]` line.
* A new `[SES] state= sid= gen= pending= open= expired= rejnet= rejgen= rejuid= rejid= genfail=` line in
  `PROTO_PollCan()`, printed **only when the state changes**, so it is bounded and cannot flood a console or
  compete with a transfer. `UART_Debug()` additionally returns immediately while `PROTO_IsBusy()`, so a
  session trace can never talk over an upload.

### Separation from release behaviour

Every print is behind `#ifdef DIAG_TRACE`; every counter is a plain `uint16_t` increment that exists in both
builds. Measured cost of the DIAG instrumentation (from the two builds below): **+2 940 B flash and +208 B
RAM**, none of it in the release image. No new blocking, no new polling, no ISR-side formatting — the ISR
only increments and copies into a bounded ring, as before.

---

## 6. Protocol compatibility audit

| item | status | evidence |
|---|---|---|
| `TARGET` / `UID_LO` / `UID_HI` request formats | unchanged | no edit to `OP_*`, `ID_*`, frame layout or `dlc` handling; `proto.h` byte-identical (`67b0d360…`) |
| all response formats | unchanged | `ack(STS_SESSION, …)` sites untouched apart from a counter increment beside them |
| the seven `SES_*` status meanings | unchanged | `proto.h` untouched; the host predicates in `work/phase2/can-com.ps1:193-194` still match all seven |
| session id semantics | unchanged | `sid == 0` still `SES_BAD_ID`, same reset points |
| generation rules | unchanged | `GEN_Usable` / `GEN_Newer` / `CFG_SetGen` untouched; persist-before-answer order preserved |
| 5 s session deadline | unchanged | `SESSION_MS 5000u`; test asserts the value |
| `BEGIN`/`BEGIN2`/`DATA`/`END`/`APPLY`/`ABORT` | unchanged | no edit in those handlers |
| six-byte DATA payload + ACK window | unchanged | `OP_DATA` handling untouched; the ring still treats it as the contiguous stream |
| CAN bitrate behaviour | unchanged | `CAN_PROG_KBPS` gate and `ICAN_Rate()` policy untouched |
| iCAN ids, arbitration, scheduling | unchanged | no edit to `ican.c` transmit path except a counter |
| returned frame formats / version bytes | **changed as intended** | `IDENT` `d3` = `0x04`; doctor `d2 d3` = `03 04` — the version bump was required to tell the images apart |
| master polling / token ownership / iCAN architecture | untouched | no such change made |
| firmware update | untouched | `ota_layout_guard.c`, `boot/`, NAND paths unchanged |

The only *behavioural* difference on the wire is the intended one: a node whose menu is open now answers
`TARGET → UID_LO → UID_HI` with `SES_ACCEPT` instead of staying silent.



---

## 7. Test results

### 7.1 Environment limitation — read this before the numbers

This machine has **no host C compiler**: `gcc`, `clang`, `tcc`, `cc` and `cl` are all absent (probed on PATH
and in the usual install locations). It does have the **ARM** toolchain
(`tools/gcc-arm/arm-gnu-toolchain-13.2.Rel1-…/bin/arm-none-eabi-gcc.exe`), which builds the firmware but
cannot produce a Windows binary.

Consequence: the two C test programs were **compiled and linked, but not executed**. To still have executed
evidence, the same two policies are mirrored in JavaScript (`tests/model/*.js`) and run under the Node
runtime that is present. The C is the authority; the mirrors are labelled as mirrors in their headers.

### 7.2 New ring tests — `tests/can_ring_test.c` (10 test functions)

Cases 1–4 (empty, one frame, capacity, wraparound) preserved from V3.3; the file also gained the `main()` it
never had. New in V3.4: 5 full+DATA, 6 full+TARGET, 7 full+UID_LO and full+UID_HI, 8 queue full of control
frames, 9 several control frames over DATA, 10 counter independence + classifier.

| step | result |
|---|---|
| `arm-none-eabi-gcc -std=gnu99 -Wall -Wextra -c can_ring_test.c` | **exit 0, no diagnostics** |
| link with the **real** `app/ican_ring.c` object | **exit 0** (only the inherent newlib `nosys` stubs) |
| executable mirror `tests/model/ring_model.js` | **33 checks, 0 failures** |
| executed as a host binary | **not executed** — no host compiler |

### 7.3 New session tests — `tests/proto_session_test.c` (9 scenarios)

The file models the servicing order rather than linking `proto.c`, because `proto.c` includes `app.h` and the
CMSIS headers and cannot be compiled on a host. Scenarios: (1) the original menu failure reproduced,
(2) completion with the menu open, (3) normal main-loop completion (and V3.3-on-main, which was never
broken), (4) timeout, (5) duplicate UID responses, (6) no duplicate generation persistence, (7) generation
persistence failure + retry, (8) no re-entrant completion, (9) a new `TARGET` clearing a lingering session.

| step | result |
|---|---|
| compile `-Wall -Wextra` | **exit 0, no diagnostics** |
| link (self-contained) | **exit 0** |
| executable mirror `tests/model/session_model.js` | **40 checks, 0 failures** |
| executed as a host binary | **not executed** — no host compiler |

**Both mirrors failed on their first run and both were fixed** — that is the value of running them: they
caught (a) a wrong expectation in my own C test (a second control frame arriving while the newest queued frame
is a control frame must be *dropped*, not overwrite it — see §4), and (b) a sign-extension bug in the JS port
of `(int16_t)(now - deadline) > 0`. The C test was corrected to assert the true behaviour.

### 7.4 Existing suites (host, unchanged by this work)

| suite | command | result |
|---|---|---|
| Phase 2 | `work/phase2/tests/run-tests.ps1` | **21 passed, 0 failed** (exit 0) |
| Phase 3 transport | `work/phase3/tests/run-phase3.ps1` | **10 passed, 0 failed** (exit 0) |
| Phase 3 smoke | `work/phase3/tests/smoke.ps1` | **`RESULT: smoke passed`** (exit 0), 18 `PASS` lines printed |

The smoke suite printed 18 checks rather than the 17 recorded earlier; it exits 0 and no Phase 2/3 file was
modified by this work, so this is a bookkeeping difference in the expectation, not a change in behaviour.

`firmware_3/tests/run-tests.ps1` is the new entry point:

```
powershell -File firmware_3\tests\run-tests.ps1             # 0 pass, 1 fail, 2 no host compiler
powershell -File firmware_3\tests\run-tests.ps1 -CC <gcc>   # explicit compiler
```


---

## 8. Builds and memory usage

Both builds use the tree's own `app/build.ps1` (same flags as `app/Makefile` and the Keil project:
`-mcpu=cortex-m3 -mthumb -Os -std=gnu99`, `-ffunction-sections -fdata-sections`, `-Wl,--gc-sections`), with
the vendor CMSIS tree reached through the `vendor-cmsis` junction the tree expects.

| build | flash | RAM | text / data / bss | app bin | merged image (app + 8 KB boot) |
|---|---|---|---|---|---|
| V3.3 baseline (the copy, before edits) | 49 308 B / 55 KB — 87.55 % | 17 456 B / 20 KB — 85.23 % | — | 49 308 B | 57 500 B |
| **V3.4 release** | **49 616 B** — 88.10 % | **17 480 B** — 85.35 % | 49 568 / 48 / 17 440 | 49 616 B | 57 808 B |
| **V3.4 DIAG** (`DIAG_TRACE=1 DBG_UART=1`) | **52 556 B** — 93.32 % | **17 688 B** — 86.37 % | 52 508 / 48 / 17 648 | 52 556 B | 60 748 B |

* V3.4 release vs V3.3: **+308 B flash (+0.55 pp), +24 B RAM** — the classifier, the three classified
  counters, two CAN counters, eight session counters and the branches they sit in.
* DIAG vs release: **+2 940 B flash, +208 B RAM** — the 16-entry capture ring and the trace strings. None of
  it is compiled into the release image.
* Both images keep headroom inside the linker script's regions (~5.4 KB flash, ~2.4 KB RAM free on release).
* Artifacts kept side by side: `firmware_3/app/out/v34-release.bin`, `firmware_3/app/out/v34-diag.bin`,
  `firmware_3/out/lcdnode-full-v3.4.bin`; the last build log is `firmware_3/out/build.txt`.

### Compiler warnings

**No new warnings.** The warning set is identical to the V3.3 baseline build (same six code warnings, same
four newlib `nosys` link warnings, same RWX-segment note):

| warning | where | age |
|---|---|---|
| `-Wsign-compare` | `lcd.c:666` | pre-existing |
| `-Wunused-function` `lcd_data_slow`, `lcd_readReg` | `lcd.c:243`, `lcd.c:228` | pre-existing |
| `-Wsign-compare` | `store.c:588` | pre-existing |
| `-Wcomment` (`/*` inside a comment) | `ican.c:717` (was `:664`) | pre-existing |
| `-Wunused-function` `txt_num` | `menu.c:48` | pre-existing |
| `_close/_lseek/_read/_write` not implemented | newlib `nosys` | inherent to the retarget |
| LOAD segment with RWX permissions | `linker.ld` | pre-existing |

### Interrupt and timing behaviour

No change to any ISR, priority or critical section. The added work in interrupt context is one read of `RF0R`
per drain (FOVR0 clear-and-count: one register write) and one `uint16` increment per refused transmit.
`s_sesExpN++` sits in the tick/service path, not in an ISR. Nothing new blocks, polls, formats or waits. The
5 s deadline, the ACK window, the quiet gate and the paint budget are untouched.

### What the build does and does not prove

The builds prove the tree compiles and links with no new diagnostics and fits its memory map. **They prove
nothing about behaviour on silicon.** The UID handshake, the queue under real bus load, FOVR0 and the TX
mailbox counters remain unverified until the bench run that is authorised separately.

It always runs the JS mirrors when `node` exists, and reports `SKIP: no host C compiler found` with exit code

---

## 9. Remaining risks and unresolved questions

**R1 — The cause of the observed bench failure is still not identified.** D1 and D2 are real defects and both
can produce the symptom (no `ACCEPT` ever), but so can a third: the V3.3 ring drop was silent, the dongle BEL
on a refused transmit was invisible to the host's parser, and an `FOVR0` overrun left no trace at all. V3.4
makes all of them *observable*; it does not prove which one occurred. The DIAG build plus one bench session is
the discriminator, and it has not been run.

**R2 — Correction to my Stage-1 audit's ranking.** `uart.c:9-10` shows `DBG_UART` **defaults to 1** (console
output is compiled in unless a build passes `DBG_UART=0`), and `UART_Debug()` returns early only while
`PROTO_IsBusy()` — an open transfer, not a session handshake. So *if* a console capture existed during the
failed session and the build was not `DBG_UART=0`, the absence of `target: uid confirmed, waiting for the
generation to persist` would be real evidence against the menu-servicing hypothesis (H1) for that run. My
earlier audit treated that exclusion as invalid; it is **not** invalid, only conditional on facts nobody
recorded (whether a console was captured, and the image's `DBG_UART`). Unresolved — and precisely what the
DIAG build removes from doubt, since it prints the state transition unconditionally.

**R3 — Correction to the failure description.** V3.3 did not expire a pending session after 5 s;
`session_tick()` ignores anything that is not `SES_OPEN`, so the node *lingered* in `SES_PENDING`
indefinitely and rejected every later UID half. That is a stuck-node failure mode — a bench that retried
"a few times" may have been testing one stuck node rather than several attempts.

**R4 — Only one control frame can be preserved while the queue is full.** Documented in `ican_ring.h` and
asserted in test 9. Unreachable for a conforming host (it waits for the `TARGET` answer), but a rogue or
duplicating sender could lose the *second and later* session frames. They are counted, not silent.

**R5 — `proto_session_test.c` tests a transcription, not the compiled `proto.c`.** The model is faithful to the
control flow I could read, but it cannot catch a defect inside `PROTO_OnFrame()`'s UID parsing, `CFG_SetGen()`
or `session_touch()`. Only the bench — or a future refactor that makes the session core host-compilable, the
way `ican_ring.c` was extracted — can close that gap.

**R6 — No C test has ever been executed.** The mirrors give confidence in the policies, not in the C. The first
machine with a host compiler should run `tests/run-tests.ps1` before the bench.

**R7 — Baseline identity is weak (pre-existing).** `firmware_2/` is dirty in git: 11 paths differ from HEAD
`54daf2cc…`, including all the files V3.3's own hardening touched, so the V3.3 image on the bench cannot be
reproduced from a commit alone. `VERSION.md` records the per-file SHA256 of the copy this candidate was made
from — the best available anchor. Separately, `firmware/` (V2.56) has 3 files modified vs HEAD (`disk.c`,
`ican.c`, `main.c`, mtimes 2026-11-23/25 — **not touched by this session**); that dirt predates this work and
should be reviewed before anyone rebuilds V2.56 for a comparison.

**R8 — Diagnostics are compiled, not validated on silicon.** An `FOVR0` clear that is never reached, or a
counter never printed because the state never changes, would look exactly like a healthy node. The bench plan
must include one run in which a loss is *deliberately* provoked, so that `lctl` / `ldata` / `fovr` are seen to
move before they are trusted.

### Not done, and deliberately so

No flashing, no CAN transmission, no connection to the controller or the elevator network, no NAND access, no
bitrate change, no edit to `firmware/` or `firmware_2/`, no change to the GUI or to the Phase 2 / Phase 3 host
code. Hardware testing requires the separate authorisation the brief describes.

---

## Appendix — how to reproduce everything above

```
# 1. the tree
#    firmware_3/ is a copy of firmware_2/ minus out/, uploads/ and vendor-cmsis (a junction)
powershell -File firmware_3\link-cmsis.ps1          # only if vendor-cmsis is empty

# 2. builds
powershell -File firmware_3\app\build.ps1                              # release
powershell -File firmware_3\app\build.ps1 -Verbose2 -Define DIAG_TRACE=1 DBG_UART=1

# 3. firmware tests
powershell -File firmware_3\tests\run-tests.ps1     # exit 2 on a machine with no host compiler
node firmware_3\tests\model\ring_model.js           # 33 checks
node firmware_3\tests\model\session_model.js        # 40 checks

# 4. host regressions
powershell -File work\phase2\tests\run-tests.ps1    # 21
powershell -File work\phase3\tests\run-phase3.ps1   # 10
powershell -File work\phase3\tests\smoke.ps1        # RESULT: smoke passed
```

2 when it cannot compile — the honest outcome on this machine.
