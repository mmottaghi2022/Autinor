# V3.6 — Host-side CAN DATA diagnostic upgrade (offline only)

| field | value |
|---|---|
| document | `work/v36/HOST_CAN_DATA_DIAGNOSTIC_REPORT.md` |
| implementation | `work/v36/host/can-data-diagnostic.js` (new, independent of the production uploader) |
| tests | `work/v36/host/can-data-diagnostic.test.js` (new) |
| hardware used | **none** — no COM port, no TCP, no CAN/UART frame, no flash, no NAND |
| production uploader | **byte-identical** (see §1) |
| result | **82 of 82 offline assertions pass**, exit 0, 0.12 s; six neighbouring suites still pass |

---

## 1. Hashes

| file | SHA-256 | before | after |
|---|---|---|---|
| `tools/lcd-can-v36-upload.js` (production, untouched) | `F1C2B02C5355FF803944D9E830A231D9F99F5513232689DD126E3999CD361407` | same | same |
| `work/v36/host/lcd-can-v36-upload-firstdata.diff` (original patch, preserved) | `C8BC386A110F2A1D5DA9FDD7FCD46654CB7A4BD1814C76893CE18F3D3D3D0813` | same | same |
| `work/v36/host/lcd-can-v36-upload.firstdata.js` (patched copy, preserved) | `B543413585A20D6E5BFCC2314EDF3DB6B0CF7AF45F71EEBE5D30E11401B804C9` | same | same |
| **`work/v36/host/can-data-diagnostic.js`** (new) | **`DD3E289C3BD9C077FAEE047AE552884673D00401D2DA20A8EFBAAC6762B72FDF`** | — | 32,811 B |
| **`work/v36/host/can-data-diagnostic.test.js`** (new) | **`CAD38B45FAA564CA782C752B12710E52C1B1DCE2ED8B88DA67C52187372CC177`** | — | 22,928 B |
| `tools/uid-core.js` (reused, untouched) | `EDCA92E48D317C398332469FCB6A64935A5623A7A7567450CF59CF852A1A7DAC` | unchanged | unchanged |
| `work/v36/host/dataack.test.js` (untouched) | `1E5AB0D3064C55739C5B80AAD13F67BFAB74066413EDC581193C1BA470BB3BE4` | unchanged | unchanged |
| `firmware_4/app/store.c` / `proto.c` / `ican.c` | `6F9B5BE4…CC41F8` / `370E255E…0E361` / `6C9CFC2C…94D55` | unchanged | unchanged |

No production file, firmware file, existing test or existing report was modified.

---

## 2. What was built, and how it differs from the production uploader

`can-data-diagnostic.js` is a **pure synchronous state machine**. It has no transport: it calls only the
caller-supplied `bus.send/now/sleep/frames`, and `createDiagnostic()` throws if no bus is given.

| | production `lcd-can-v36-upload.js` | `can-data-diagnostic.js` |
|---|---|---|
| BEGIN window | 700 / 1400 / 2100 … ms per try (`:366-370`) | one **400 ms** window per try, 4 tries |
| BEGIN ack test | **any** status-0 frame after the watermark (`:371-372`) | EXPECTED_ACK only for a status-0 inside the window |
| DATA observation | first burst, then only every 12th frame (`:400-413`) | **frame 0 alone**, then **every** 12-frame burst, then **the final partial burst** |
| last frames of an object | **never sampled** (271 mod 12 = 7 → frames 265-271) | covered by an explicit TAIL boundary |
| response window | 4 ms gap between bursts (`:408`) | **400 ms** per boundary (`windowMs`, configurable) |
| NAK selection | `a[0]` — first NAK in the window, no record of which frame | every frame classified and listed with timestamp and watermark |
| raw data kept | only `classifyAnswer(...).text` | id, DLC, all 8 bytes, rx seq, boundary id, frame no, data seq |
| status-0 with nothing due | ack (BEGIN) or ignored (DATA) | **AMBIGUOUS_RESPONSE** — never success |
| after a NAK | retries the whole object up to 3 times (`:414`) | **stops**, no END, no retry, no session reopen |
| END | takes the **last** status 0/1 in 4 s (`:423-428`) | 2 × 400 ms windows; ACK **and** NAK ⇒ `END_AMBIGUOUS` |
| APPLY / PING for DATA | APPLY is sent by `main()` | **never** emitted by this engine |
| timing source | `Date.now()` | injected monotonic clock (`bus.now()`) |

Timing cost of complete observation: 271 × 400 ms = **108 s** per object if every DATA frame had its own
window. The engine uses **24 windows** (frame 0, 22 full bursts, the 6-frame tail) ≈ **9.6 s**, and §4
proves every frame belongs to exactly one window, so nothing is unobserved.

---

## 3. Response-classification rules

Evaluated in this order, first match wins:

| # | condition | class |
|---|---|---|
| 1 | DLC ≠ 8, or not 8 bytes | `UNRELATED_FRAME` (reason `malformed`) |
| 2 | CAN id ≠ 0x2A1 | `UNRELATED_FRAME` |
| 3 | rx seq ≤ watermark, arrived before the previous window closed | `STALE_RESPONSE` |
| 4 | rx seq ≤ watermark, arrived **after** the previous window closed | `DELAYED_RESPONSE` |
| 5 | timestamp earlier than this window's start | `DELAYED_RESPONSE` |
| 6 | status 2 (IDENT), 3 (READ), 5 (PROGRESS), 0x8B (session) | `UNRELATED_FRAME` |
| 7 | status 1, timestamp after the window | `DELAYED_RESPONSE` |
| 8 | status 1, inside a burst whose predecessor was silent, arriving before that burst could have been transmitted | `AMBIGUOUS_RESPONSE` — preserved, never credited to this boundary |
| 9 | status 1 inside the window | `EXPECTED_NAK` |
| 10 | status 0 at END | `EXPECTED_ACK` |
| 11 | status 0 at BEGIN | `EXPECTED_ACK` |
| 12 | status 0 in a DATA boundary where a 16-frame progress ack is due | `EXPECTED_ACK` |
| 13 | status 0 in a DATA boundary with nothing due | `AMBIGUOUS_RESPONSE` (may be the previous object's END ack) |
| 14 | any other status | `AMBIGUOUS_RESPONSE` |
| 15 | the window produced no frame at all | `NO_RESPONSE` |

Rule 8 covers a real case: a NAK arriving 1 ms into the next burst, when the previous window was silent,
is most likely the answer owed to that silent window. It is **kept and labelled ambiguous**, not credited
to the burst and not used to declare that burst successful. The burst duration used is 0.3 ms per frame
(a safe upper bound for an 8-byte standard frame at 500 kbit/s).

**A frame is never used twice.** Each received frame enters a `reported` set the first time it is
classified, so one answer can never acknowledge two boundaries.

---

## 4. Timing and watermark design

```
open boundary:   mark    = last received seq      (BEFORE the request is transmitted)
                 startMs = clock.now()            (monotonic)
   ... transmit 1..12 DATA frames ...
close boundary:  sleep(windowMs)  ->  endMs = startMs + windowMs
                 classify every frame with seq > mark that has not been reported yet
                 remember prevEndMs and prevSilent for the next boundary
```

* **Watermark before transmission** — a frame already on the bus cannot be mistaken for an answer
  (this is what makes test 3 deterministic).
* **Monotonic clock only** — `bus.now()`; no wall-clock date enters any elapsed-time measurement.
* **Nothing is dropped** — a frame that misses its window is reported at the next boundary as
  `DELAYED_RESPONSE` (rule 4) or as `NO_RESPONSE` in its own window, and every frame is reported once.
* **No overlapping windows** — a boundary is opened, used and closed before the next exists.
* **Coverage is asserted**, not assumed: test 25 walks the boundaries and proves
  `0..270` are covered contiguously with no gap and no overlap.

---

## 5. First-failure reporting

`report.analysis`:

| field | meaning |
|---|---|
| `verdict` | `FIRST_FAILURE_IDENTIFIED` · `ABORT_SYMPTOM_ONLY` · `FIRST_FAILURE_AMBIGUOUS` · `END_REFUSED` · `END_AMBIGUOUS` · `COMMITTED` · `INCONCLUSIVE_NO_END_ANSWER` · `BEGIN_REFUSED` · `BEGIN_UNANSWERED` |
| `firstDataObservation` | what was seen on frame 0 — including `NO_RESPONSE … [INCONCLUSIVE]` |
| `earliestKnownFailure` | earliest **observed** event (NAK or silent boundary), with `directlyObserved` |
| `earliestPossibleFailure` | earliest boundary that could have failed even if its answer was lost |
| `firstNak` / `laterNak7` | the first NAK, and any later `NAK 7` explicitly labelled a consequence |
| `path` | the firmware path named **only** when the bytes make it unique, with `identifiable: true/false` |
| `candidates` | five candidate causes, each `OBSERVED_AND_IDENTIFIABLE`, `POSSIBLE_ANSWER_LOST`, `NOT_DISTINGUISHABLE`… |

Path attribution (conservative):

| where the NAK arrives | detail | attribution |
|---|---|---|
| first DATA (DATA0) | 9 | `STORE_Begin() rc 9` — identifiable (store.c:583-600) |
| first DATA | 2 | `STORE_Begin() rc 2` — identifiable (store.c:540-541) |
| first DATA | anything else | **not** a `STORE_Begin` code → ambiguous |
| later DATA | 6 | `STORE_Data() rc 6` — identifiable (store.c:634-638) |
| later DATA | 7 | abort symptom (`!STORE_Busy`, proto.c:551-555) — **never** the first cause |
| END | 5 / 6 / 8 | `STORE_End()` rc 5 / 6 / 8 — identifiable |
| END | 7 | `STORE_End() rc 7` **or** a late DATA `NAK 7` — `identifiable: false` |

A `NAK 7` is never reported as the cause of anything.

---

## 6. Offline test results

```
node work/v36/host/can-data-diagnostic.test.js      ->  all 82 assertions passed      exit 0   0.12 s
```

Coverage of the 25 required areas (numbers match the test source comments):

| # | requirement | covered by |
|---|---|---|
| 1 | normal BEGIN ack | 1 |
| 2 | delayed BEGIN ack | 2 (at +350 ms, inside the window) |
| 3 | stale ACK before the request watermark | 3 (injected before the run) |
| 4 | first DATA NAK | 4 (detail 9 ⇒ `STORE_Begin` path) |
| 5 | first DATA with no response | 5 (`NO_RESPONSE … [INCONCLUSIVE]`) |
| 6 | later DATA NAK | 6 (detail 6 ⇒ `STORE_Data`) |
| 7 | DATA abort followed by repeated NAK 7 | 7 (`ABORT_SYMPTOM_ONLY`) |
| 8 | delayed DATA response inside the END window | 8 (`END_REFUSED`, cause not claimed) |
| 9 | multiple responses in one window | 9 (both recorded, distinct seqs, one abort) |
| 10 | response just after the 400 ms boundary | 10 (0 / 399 / 400 / 401 ms) |
| 11 | unrelated 0x2A1 response | 11 (IDENT) |
| 12 | unrelated CAN identifier | 12 (0x7E0) |
| 13 | malformed DLC | 13 (dlc 4 with 8 bytes) |
| 14 | malformed response bytes | 14 (status 0x77) |
| 15 | duplicate response | 15 (recorded twice, never re-used) |
| 16 | missing response at the final boundary | 16 (TAIL `NO_RESPONSE`) |
| 17 | END response after delayed DATA responses | 17 (`END_AMBIGUOUS`) |
| 18 | ambiguous response that cannot be attributed | 18 (status 0, nothing due) |
| 19 | stop after the first confident storage NAK | 19 (1 frame; 25 frames mid-stream) |
| 20 | no END after a known abort | 20 (+ no second BEGIN, no session reopen) |
| 21 | no APPLY under any diagnostic path | 21 (and no invented PING) |
| 22 | no automatic DATA retransmission | 22 (all 271 payloads in order, once each) |
| 23 | correct handling of 271 DATA frames | 23 (24 boundaries, all frames sent) |
| 24 | correct preservation of frames 265-271 | 24 (TAIL = 265..270, seq 14) |
| 25 | 271 mod 12 = 7 | 25 (+ every frame covered contiguously) |

Regression check — the neighbouring suites, all exit 0:

```
uid-core.test.js                 54 passed, 0 failed
ident.test.js                    59 passed, 0 failed
dataack.test.js                  all checks passed
store_repair.test.js             all checks passed
store_preflash.test.js           all checks passed
can-data-diagnostic.test.js      all 82 assertions passed
```

### 6.1 Defects the tests found in the new code (all fixed)

1. **The final DATA frame was transmitted with DLC 7** — the frame template had 7 elements, so when an
   object ended mid-frame the padding byte was missing. Caught by test 22, fixed to an explicit 8 bytes.
2. `Array.isArray(Buffer)` is false — the object guard rejected a `Buffer` payload.
3. An edit had consumed the `module.exports` line, so `classifyFrame` was undefined at run time.
4. `BEGIN` boundaries were not treated as "an ack is due", so a normal BEGIN ack classified as
   `AMBIGUOUS_RESPONSE`.
5. The hardware trap originally replaced `net.Socket`, which node uses for piped stdio — narrowed to
   `net.connect` / `net.createConnection` / `Socket#connect`.

---

## 7. Hardware-access exclusion — evidence

Three independent mechanisms, all asserted by the suite:

1. **No transport in the module.** `can-data-diagnostic.js` has no `require()` of `net`, `tls`, `dgram`,
   `http`, `https`, `child_process`, `serialport`, `fs` or `path` (asserted by regex over the source), no
   `.connect(`, no `.listen(`, no socket construction. Its only dependencies are
   `../../../tools/uid-core.js` and the caller-supplied `bus`.
2. **The harness booby-traps the hardware entry points before loading the module**: `net.connect`,
   `net.createConnection`, `net.Socket.prototype.connect`, `child_process.exec/spawn/execSync/spawnSync`
   all throw a sentinel. The suite asserts `hardwareTripped === null` at the end, so any attempt to reach
   hardware would fail the run loudly instead of passing silently.
3. **No default transport exists.** `createDiagnostic({})` and `createDiagnostic({bus:{send(){}}})` both
   throw `…caller-supplied bus is required…`. No flag, environment variable or fallback creates one.

The suite reads no file except its own module source (for the scan in 1) and runs on a virtual clock:
0.12 s wall clock for a simulated 9.6 s transfer.

---

## 8. Known protocol limitations (not fixable on the host)

1. **No answer carries a sequence number or an object index** (`proto.c:259-268`): a NAK cannot be tied to
   the frame that caused it. Everything here is watermark + timing + protocol-state inference, and
   anything that cannot be inferred is reported `AMBIGUOUS_RESPONSE`.
2. **Two firmware paths produce byte-identical `NAK 7`** (`proto.c:553` for a DATA frame with no open
   store, `proto.c:699` for `STORE_End()` rc 7). No host can separate them from the frame alone.
3. **No transmit-completion evidence.** `txok` counts "queued into a mailbox"; nothing counts "left the
   wire". A response lost between the node's mailbox and the host is invisible from the host side.
4. **A dropped first answer is unrecoverable information.** If the node's `STORE_Begin()` verdict never
   arrives, the run can only be reported `INCONCLUSIVE` / `POSSIBLE_ANSWER_LOST`, never as a cause.
5. **Status 0 is overloaded** (BEGIN ack, 16-frame progress ack, END ack). Where none is due it is
   ambiguous, by design.
6. **`SES_NET` requires 500 kbit/s** (`proto.c:173-176`) while the node boots at 100 kbit/s — a session
   that never opens looks like silence, not like a DATA problem.

---

## 9. Exact commands for future offline validation

```powershell
cd D:\Projects\Autinor\landing_node_LCD

node --check work\v36\host\can-data-diagnostic.js
node --check work\v36\host\can-data-diagnostic.test.js

node work\v36\host\can-data-diagnostic.test.js      # expect: all 82 assertions passed, exit 0

node work\v36\host\uid-core.test.js
node work\v36\host\ident.test.js
node work\v36\host\dataack.test.js
node work\v36\host\store_repair.test.js
node work\v36\host\store_preflash.test.js
```

None of these commands opens a port, a socket or a device. The production uploader is **not** invoked.

---

## 10. Proposed single-object hardware test — **NOT EXECUTED**

Nothing in this section has been run. It requires the authorisations listed in
`CAN_DATA_PATH_ROOT_CAUSE_DIAGNOSIS.md` §9.4 (A1 COM5 capture, A2 the transfer, A3 `Q`, A4 dongle reset,
A5 firmware change) — each granted separately.

**Preconditions** — unchanged from the diagnosis document: controller disconnected (P1), topology and
termination verified (P2, P3), 500 kbit/s confirmed (P4), no second SLCAN owner (P5), GUI lease clear
(P6), COM5 = PROGRAM lead with DTR/RTS established before opening (C1-C4), 921 600 8N1 (C5), passive
only (C6).

1. Open the COM5 capture first (A1), so a port toggle cannot invalidate the run.
2. Provide a **bus adapter**: a thin object mapping `now()` to a monotonic host clock, `sleep(ms)` to a
   real wait, `send(id, bytes)` to the dongle's SLCAN write, and `frames()` to the receive queue the
   reader already fills. The adapter is the only place that may touch hardware and is **not** part of
   this deliverable.
3. Run **one** object: `FNT1` index 1, 1 625 B, `windowMs: 400`, `burst: 12`, `beginTries: 4`,
   `endWindows: 2`. No retry, no APPLY, no wipe.
4. Record from the console: the `[DIAG]` line printed during the session phase (**baseline B0**), the
   first console line after the transfer closes, and the `[DIAG]` line then (**B1**).
5. Compute `Δrx`, `Δtxnom`, `Δtxok`, `Δqfull`, `Δldata`, `Δlctl`, `Δfovr` and apply the decision table in
   `CAN_DATA_PATH_ROOT_CAUSE_DIAGNOSIS.md` §8.4.
6. Read the directory with `Q` (A3) and compare `count` / `nextPage` / `cm` with the pre-run values.
7. Stop at the first failure. Do not retry, do not change the bitrate, do not continue into the pack.

Expected discriminating outcomes: a console line `store: no free run …` or a first-DATA `NAK 9/2` ⇒
storage refused the object; `Δtxnom ≥ 9` with `Δrx ≈ 271` ⇒ answers were dropped inside the node;
`Δtxnom = 0` with `Δtxok ≈ Δrx` and nothing at the host ⇒ downstream loss (needs a dongle trace).

---

## 11. Acceptance criteria

| criterion | status |
|---|---|
| original production uploader byte-identical | **yes** — `F1C2B02C…61407` before and after |
| original unapplied patch preserved | **yes** — `C8BC386A…D0813`, copy `B5434135…04C9` |
| new implementation is independent | **yes** — separate file, own state machine, production file never required |
| all tests pass | **yes** — 82/82, exit 0; five neighbouring suites also pass |
| no real hardware transport opened | **yes** — no transport in the module, entry points trapped, no default bus |
| no COM port opened | **yes** |
| no TCP connection to the dongle | **yes** |
| no CAN or UART frame transmitted | **yes** |
| no firmware file changed | **yes** — `store.c` / `proto.c` / `ican.c` hashes unchanged |
| no NAND operation | **yes** |
| ambiguous cases reported honestly | **yes** — `AMBIGUOUS_RESPONSE` / `POSSIBLE_ANSWER_LOST` / `NOT_DISTINGUISHABLE` |
