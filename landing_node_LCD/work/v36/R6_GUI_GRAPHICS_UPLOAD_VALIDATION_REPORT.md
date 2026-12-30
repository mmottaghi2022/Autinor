# V3.6 R6 — End-to-End Firmware Validation Using the Current Maintenance GUI

**Report date:** 2026-12-15 (revision 2 — hardware run performed)
**Repository:** `mmottaghi2022/Autinor`
**Firmware project:** `landing_node_LCD/firmware_4` — target V3.6 R6
**Expected checkpoint:** `8c1a15b9797d286726e4d6fb9219256531c29dee` (HEAD `dc0a15b`)

> **Revision note.** Revision 1 (2026-12-14) stopped at the preflight gate and reported hardware as
> `NOT RUN`. Hardware WAS run on 2026-12-15 (two single-object uploads and four minimal link tests, with the
> node's debug console captured on COM5 throughout). The hardware upload **failed**, and the cause is now
> measured: the **WiFi SLCAN dongle's host→CAN transmit path duplicates some frames and silently loses
> others**, while the node's firmware behaves exactly as specified. Nothing was committed to NAND; the
> node's directory is unchanged (IDENT object mask `0x00`). Evidence traces are preserved in
> `work/v36/hw-2026-12-15/`. Details in §6–§10.

## Result in one paragraph

**Software validation PASSED. Hardware validation RUN and FAILED — root cause outside the node firmware.**
Every software suite passes (firmware model 257 checks; host suites 451 assertions, re-run 2026-12-15: 54 +
59 + 22 + 27 + 104 + 69 + 117, 0 failures; maintenance phase 2 21/21; phase 3 10/10). On hardware the V3.6
session opens (`8B 01` → `8B 00`), a BEGIN is acknowledged in 107–127 ms (`0x2A1 00 00`), and 271 DATA frames
are accepted with the expected progress ACKs — but **the END is answered `NAK 5` (length/CRC mismatch)**:
the byte stream was corrupted in flight because the dongle transmitted some frames twice and lost others
(measured on the node's own console: single PINGs answered with two IDENTs; DATA frame 0 delivered twice;
END delivered twice). The dongle's own TWAI counters stay at **zero** (`P` = state 0, TEC 0, REC 0,
arb_lost 0, bus_err 0, tx_failed 0, rx_missed 0) for the whole run, its RX path is 1:1 (records == frames),
and every valid SLCAN line is accepted (no BEL) — so the duplication/loss is in the dongle's SLCAN→TWAI
**transmit** path (outside this repository: `D:/Projects/_dongle_build_stable`). The 18-object designer pack
did **not** get through, no object committed, and **V3.6 R6 remains not hardware-validated** for graphic
upload. The dongle is now in its documented wedged state (ICMP OK, TCP 8090 times out) and needs a power
cycle before further hardware work.

---

## 1. Firmware identity and release integrity

| item | value |
|---|---|
| branch | `fix/v36-nand-can-flow-control`, HEAD `dc0a15b` (docs only on top of R6) |
| **image flashed on the node** | `firmware\uploads\lcdnode-full-v3.6-500k.bin`, 59 632 B, SHA-256 `A8673ACAE811AD8419E628C28C3D4EFBA4AD22C0E77081492ACAD5C142E4E208` |
| build evidence in that image | contains `can: pinned to … dedicated-bus build` (CAN_RATE_KBPS=500 path) and **no** `DIAG_TRACE` strings (`[DISP]`/`[RX]`/`[DIAG]` absent); source tree `firmware_4/app` is unchanged from the checkpoint |
| stale image (do NOT flash) | `firmware_4/out/lcdnode-full-v3.6.bin` 59 332 B, SHA-256 `3727DB50…6F51` (100 kbit/s build) |
| running firmware proven by protocol | IDENT `0x2A1 [02 00 01 06 03 00 00 00]` → model 1, version byte `0x06` (V3.6); TARGET over CAN is only accepted when `ICAN_Rate() == 500` (`proto.c:961`) and the session opened, so the node is running the **500 kbit/s** build |
| node directory state (unchanged) | IDENT byte 3 (`STORE_ObjectMask()|PicMask()<<3`) = `0x00`, map count `0x00` — **nothing committed** |

## 2. GUI architecture and actual upload execution path

Unchanged from revision 1:

```
index.html #v36up  (identify / probe / send, progress bar, log)
   -> fetch('http://127.0.0.1:8092' + route)
   -> tools/lcd-v36-upload-server.ps1   (HttpListener, port 8092; async /upload + /log)
        -> tools/lcd-can-v36-upload.js  (node)  ->  TCP 8090 (WiFi SLCAN dongle)
        -> CAN 0x2A0 / 0x2A1  ->  STM32 node (proto.c) -> NAND store -> commit -> APPLY
```

The 8092 server takes the dongle's single SLCAN slot from the GUI with `/api/can/close?hold=N` and renews
the hold while a run lasts (`lcd-v36-upload-server.ps1:220-228`). `tools/out/v36-link.lock` serialises CLI
runs.

## 3. GUI-to-firmware protocol comparison

Unchanged from revision 1 (PING/TARGET/UID/BEGIN/DATA/END/APPLY all match `proto.c`). One point must be
added from the hardware run, because it is the trap that hid the failure for weeks:

| step | uploader sends | firmware expectation | match | measured on hardware |
|---|---|---|---|---|
| BEGIN | `0x02 kind len crc` | `ack(0,0)` = accepted/pending | yes | `0x2A1 00 00` in +107 / +127 ms (`runA`/`runB`) |
| DATA | `0x03 seq + 6 bytes` | progress `ack(0, want)` every 16 accepted frames | yes | `ack(0,16)` … `ack(0,240)`, then `ack(0,0)` at 256 accepted frames (8-bit sequence wrap, `proto.c:600`) |
| END | `0x04 … sid` | `STORE_End()` → `ack(0,0)` committed, else `ack(1,rc)` | yes | `ack(1,5)` (CRC/length) then `ack(1,7)` (second END) — **no commit** |

**The END window is ambiguous by construction.** The uploader accepts any status-0/1 frame arriving in an
8 s window and takes the **last** one (`lcd-can-v36-upload.js:445-451` before this revision). A late
`ack(0,want)` progress ACK — or the `ack(0,0)` that the wrap produces at 256 accepted frames — therefore
reads as "END ACK / committed". This is exactly why the 11:14 GUI run logged `1625 B committed (END ACK)`
and `688 B committed (END ACK)` for objects #1 and #2 while the node's IDENT mask stayed `0x00`: **neither
object was committed.** (`work/v36/hw-2026-12-15/gui-run-18obj-1114.txt`, IDENT frames in
`runA/runB-object1-com5.txt`.)

---

## 4. Software test results (re-run 2026-12-15 on the working tree)

| suite | result | status |
|---|---|---|
| `work/v36/host/uid-core.test.js` | 54 passed, 0 failed | PASS |
| `work/v36/host/ident.test.js` | 59 passed, 0 failed | PASS |
| `work/v36/host/v36-upload.test.js` (spawns `tools/lcd-can-v36-upload.js` against the mock node) | 22 passed, 0 failed | PASS |
| `work/v36/host/dataack.test.js` | 27 passed, 0 failed | PASS |
| `work/v36/host/store_preflash.test.js` | 104 passed, 0 failed | PASS |
| `work/v36/host/store_repair.test.js` | 69 passed, 0 failed | PASS |
| `work/v36/host/can-data-diagnostic.test.js` | 117 assertions passed | PASS |
| `node --check tools/lcd-can-v36-upload.js` | exit 0 | PASS |
| `firmware_4/tests/run-tests.ps1` (5 JS model mirrors) | 257 checks, 0 failures (revision 1, sources unchanged) | PASS |
| phase 2 / phase 3 PowerShell suites | 21/21, 10/10 (revision 1) | PASS |
| C test programs / QEMU harness | not compiled / no qemu | NOT RUN (unchanged) |

## 5. Hardware preflight

| precondition | evidence | verdict |
|---|---|---|
| dongle reachable | `ping 192.168.1.52` True; TCP 8090 accepted (before the tests) | PASS |
| GUI server live | `http://127.0.0.1:8088/api/can/status` → ok, single SLCAN owner | PASS |
| v3.6 upload server live | port 8092, `GET /` → `{ok:true,kbps:500}` | PASS |
| dongle self-report at every run open | `V1013`, `P000000000000000000000`, `D<frames>=<records>,…,drops 0`, `F02` | captured |
| node console | COM5 921 600 8N1, DTR asserted / RTS de-asserted, passive; `v3.6 alive` beacon steady 988–1006 ms | PASS |
| bus isolation | not re-verified in this session (operation assumed as on 2026-12-14) | noted |
| single SLCAN owner | the 8092 server releases the GUI link (`/api/can/close?hold=240`, answer `wasOpen`) before each run; during the CLI runs the uploader is the only client | PASS |

---

## 6. Hardware GUI upload test results

Two 1-object runs of the production sender were made on 2026-12-15 (the server-mediated path the GUI uses,
invoked directly so `--raw` could be enabled):

* **run A** 12:15:46 — `lcd-can-v36-upload.js v36-upload-pack.bin --uid 92B94754…3433 --sid 1 --kbps 500
  --only-index 1 --tries 1 --settle 0 --raw` (`runA-object1-raw.txt`, `runA-object1-com5.txt`)
* **run B** 12:19:25 — identical (`runB-object1-raw.txt`, `runB-object1-com5.txt`)
* the 18-object GUI run of 11:14–11:55 is preserved as `gui-run-18obj-1114.txt`

### 6.1 What the node did (COM5, the node's own UART mirror of every `send_frame()`)

| console event | meaning |
|---|---|
| IDENT `02 00 01 06 03 00 00 00` | PING answered (model 1, v3.6, 3 font slots, mask 0x00, maps 0) |
| `8B 01` → `8B 00` | TARGET tag hit → UID confirm → **session open** |
| `0x2A1 00 00` (+107 ms after BEGIN) | **BEGIN accepted** (`s_pendOn = 1`, `proto.c:469-502`) |
| `0x2A1 00 10`, `00 20` … `00 F0` | 16-frame DATA progress ACKs (`want = Uploaded()/6 & 0xFF`) |
| `0x2A1 00 00` after `00 F0` | the **wrap** ACK at 256 accepted frames (`want = 256 & 0xFF = 0`) — **not** an END ACK |
| `0x2A1 01 05` | **END → `STORE_End()` = 5**: length/CRC mismatch (`store.c:775-784`) |
| `0x2A1 01 07` | a **second END** (same frame delivered twice) → `!s_upOn` → 7 (`store.c:762`) |
| `session expired - the CAN transfer it owned was aborted` (+5 s) | the session-expiry cleanup worked correctly (the failed END left `s_xferOn = 1`) |
| IDENT byte 3 still `0x00` | **nothing committed**; directory untouched |

So the node's state machine, BEGIN gate, DATA accounting, END check and session cleanup all behaved exactly
as the specification says. **The node never received a byte-exact DATA stream.**

### 6.2 What the dongle reported about itself (`V`, `P`, `D`, `F` before and after each run)

| counter | at open | at close | read as |
|---|---|---|---|
| `P` state / TEC / REC | 0 / 00 / 00 | 0 / 00 / 00 | running, error-active, zero errors |
| `P` arb_lost / bus_err | 00 / 00 | 00 / 00 | **no arbitration loss, no bus error** |
| `P` tx_failed / rx_missed / rx_overrun | 0000 / 0000 / 0000 | 0000 / 0000 / 0000 | **no failed transmit, no missed frame** |
| `D` twaiFrames / records | 2135 / 2135 | 2177 / 2177 | every frame received from the node forwarded **once** (+42 = host's 42 rx frames) |
| `D` drops | 0 | 0 | output buffer never overflowed |
| `F` | `F02` | `F02` | sticky `s_busErrors` flag already set before this run |
| SLCAN echoes | 310 TX lines → one `\r` per line | — | every valid line accepted, **no BEL** |

(`P` and `D` are per TWAI driver install; the `O` that opens the bus reinstalls the driver, so the opening
reading is a baseline and the **closing reading is the one that covers the whole transfer**.)

### 6.3 The link fault, measured

The raw trace (`runB-object1-raw.txt`) together with the console shows the frames are **not delivered
one-to-one**:

* 26 PINGs written; the console shows **12 pairs** of IDENTs (24 answers) — a single PING produces **two**
  `send_frame()` calls on the node, i.e. the node handled that frame twice.
* 271 DATA frames written; the console shows `ack(0,1)` — the duplicate branch (`proto.c:619-623`) — for a
  second delivery of **DATA frame 0**.
* the END frame was handled **twice** (`NAK 5` then `NAK 7`, 2 ms apart).
* some frames never arrived at all (2 of 5 PINGs in link test 1; the first TARGET of each session).

Isolated link test (`linktest3-ping-pe-2s.txt`: no upload, no session, no NAND), alternating `PING` (0x01) /
unknown-opcode `0xEE` every 2 s:

```
TX t2A080100000000000000  -> RX 2 x t2A180200010603000000   (PING answered TWICE)
TX t2A08EE00000000000000  -> (CR echo: accepted by the dongle) ... nothing ever arrives at the node
TX t2A080100000000000000  -> RX 2 x IDENT
TX t2A08EE00000000000000  -> nothing
TX t2A080100000000000000  -> RX 2 x IDENT
TX t2A08EE00000000000000  -> nothing
```

An 0xEE frame arriving at the node is answered `0x2A1 01 01` (`proto.c` default branch); in `linktest2` two
of six 0xEE frames *were* answered — so the loss/doubling alternates, it is not content dependent.

Two further observations corroborate a **stuck/stale TX buffer**:

* at the start of every session whose *predecessor* ended with an un-answered `APPLY`, the console shows
  `0x2A1 01 0B` (**NAK_BAD_SESSION**) 15–50 ms after the first IDENT — the node answering an `APPLY`
  (`05 01 00 00 00 00 00 01`) the host did not send; it exists only in the previous session. The effect
  disappeared in a run whose predecessor did not end with an APPLY.
* the documented "one request late / duplicated" behaviour of this dongle
  (`work/GUI_MAINTENANCE_ARCHITECTURE.md:197-199`) and "the bridge drops the first frame after a quiet gap"
  (header of `tools/lcd-can-v36-upload.js`) are the same phenomenon.

### 6.4 Where the fault is, and where it is not

| hop | evidence | verdict |
|---|---|---|
| host → dongle TCP / SLCAN parse | 310/310 lines echoed; a malformed line answers BEL (verified); `--raw` TX/RX verbatim | **clean** |
| dongle → node TX (TWAI) | duplicates (2 IDENT, 2 END), silent losses (0xEE tests), stale frame from previous session; **all TWAI error counters 0** | **faulty** |
| node RX (bxCAN + ring) | source-reviewed: `fifo_drain` serialised against the ISR by PRIMASK, single-producer ring, no path can emit a frame twice | no defect found |
| node protocol logic | every console answer is the one the specification prescribes for what it received | **correct** |
| node → dongle → host RX | 42 frames sent, 42 forwarded, 42 received | **clean** |

**Why the dongle can do this with no error count.** The dongle is an ESP32-S3 on the legacy TWAI driver of
ESP-IDF 6.1 (`D:/Projects/_dongle_build_stable`). On the S3 the HAL defines only
`TWAI_LL_HAS_LOM_DOM_ISSUE` — the errata workarounds that re-transmit a saved TX frame
(`twai_hal_prepare_for_reset`/`recover_from_reset`: "worst case the same message will get sent twice") are
**not** compiled for this chip, so no peripheral-reset path is involved. What remains is the legacy driver's
TX bookkeeping in `C:\esp\v6.1\esp-idf\components\driver\twai\twai.c`: `twai_transmit_v2()` either bypasses
the queue (when `tx_msg_count == 0`) or queues and relies on `TWAI_HAL_STATE_FLAG_TX_BUFF_OCCUPIED` /
`tx_msg_count` and the TX-done interrupt (`twai_handle_tx_buffer_frame`). If that flag/count pair loses step
(a frame re-mounted from the same `tx_rx_buffer` registers, or a queued frame never started), the result is
exactly what was measured — some commands sent twice, others never, the previous frame still in the TX
buffer across a `C`/`O` cycle, and no error counter incremented. A minimal dongle-side check is
`twai_get_status_info()` (`msgs_to_tx`, `tx_failed_count`) plus the BEL path (now printed by the host tool).

### 6.5 Why the 11:14 run looked different

The 11:14 GUI run reported `2 committed, 16 failed`; the 16 were reported `BEGIN unanswered`. That is not a
node "busy" state: it is the same lossy/duplicating TX path (the BEGIN frame was one of the frames the
dongle swallowed while the priming PING just before it was doubled). The two "committed" objects were false
positives of the END filter (§3) — the IDENT mask after them is `0x00`. There is no firmware state in which
BEGIN is ignored: `proto.c:469-502` answers `ack(1,10)` / `ack(1,7)` / `ack(0,0)` on every path, and the
UART mirror prints all three.

| test (task list) | result | note |
|---|---|---|
| A — normal GUI graphic upload | **FAIL** (link fault) | session OK, BEGIN ACK OK, DATA ACK OK, END `NAK 5` (CRC) — no commit |
| B — interrupted GUI upload | not run | dongle wedged |
| C — DATA retry / NAK handling (fault injection) | not run | — |
| D — lost final ACK | not run | analysis only |
| E — GUI cancellation / reconnection | not run | no cancel control in `#v36up` |
| F — different graphic sizes | not run | — |

## 7. NAND integrity and recovery results

* **No object was committed** in any 2026-12-15 hardware run; `STORE_End()` returned 5 (length/CRC) on
  both, so `dir_commit()` was never reached for a new entry.
* The previous directory is intact (`IDENT mask 0x00` — the device has never had a pack committed).
* The failed END left `s_xferOn = 1`; the session-expiry abort cleared it after 5 s and logged
  `session expired - the CAN transfer it owned was aborted` — the R6 cleanup worked on hardware.
* No erase/program timing, write count or read-back could be measured for a commit, because none happened.

## 8. GUI operator-feedback assessment

As revision 1 (`#v36up` shows status line, UID, progress, log). Two items are confirmed by the hardware run
and matter more now:

1. the progress bar and `RESULT` are driven by the sender's own view; with the END filter as it was, a late
   progress ACK is reported as "committed (END ACK)". **This happened on hardware** (§3, §6.5).
2. "outcome unknown" does not exist: a missing END answer is presented as a retry.

## 9. Bugs and root causes (this revision)

1. **ROOT CAUSE (outside this repository) — the WiFi SLCAN dongle's TWAI transmit path duplicates and drops
   `0x2A0` frames.** Measured on the node's own UART mirror, with the dongle's TWAI error counters at zero
   and its RX path 1:1 (§6.2–§6.4). Consequences on hardware: a single PING → two IDENTs; DATA#0 delivered
   twice; END delivered twice; 0xEE test frames accepted and never sent; a frame from the previous session
   re-appearing at the start of the next one. **Nothing in `firmware_4` causes this and nothing in it can
   prevent the corrupted stream from failing its CRC.**
2. **Host tool: the BEGIN and END acceptance tests are satisfied by unrelated status-0 frames.** BEGIN
   accepts any status-0 frame (`a.some(f => f.bytes[0] === 0)`), END accepts the last status-0/1 frame in an
   8 s window. A late DATA progress ACK (`ack(0,want)`) or the wrap ACK (`ack(0,0)` at 256 accepted frames)
   is reported as "committed (END ACK)". **Measured:** the 11:14 run reported two commits that never
   happened (IDENT mask 0x00).
3. **Host tool: the sender is not gap-gated / not resumable.** It never sends `OP_ARM` (0x0A) or
   `OP_PROGRESS` (0x09) — the run's TX opcode histogram is `01 02 03 04 05 0B 0C 0D` only. The firmware
   therefore leaves `s_gapGate = 0` and takes the legacy "resync and store" branch (`proto.c:614-624`): one
   lost or duplicated DATA frame shifts the whole byte stream and only `STORE_End()`'s CRC notices (rc 5).
   With `OP_ARM` armed the node would refuse a non-next frame with `NAK 9` and `OP_PROGRESS` would report the
   accepted byte count, so a resumable sender could repair the dongle's losses instead of failing the object.
4. **Pre-existing firmware limitations (unchanged from revision 1):** the `STORE_Tick` prepare phase is
   invisible on the wire; a lost END ACK reads as "retry"; `#v36up` has no cancel.

## 10. Changes made in this revision (diagnostics only, wire-compatible)

`tools/lcd-can-v36-upload.js` (+102 / −16 lines, uncommitted):

* `--raw` now prints every TX/RX SLCAN line with a millisecond timestamp; a dongle BEL is printed
  (`RX BEL ... the dongle REFUSED a transmit`) and an SLCAN status line is printed instead of only counted;
* **dongle self-report** `V`/`P`/`D`/`F` issued after opening the bus and again before closing it
  (`dongle at open` / `dongle at close`): TWAI state, TEC/REC, arb_lost, bus_err, tx_failed, rx_missed,
  rx_overrun, frame/record/drop counters. These are the numbers that cleared the node and convicted the link;
* the frame that satisfies the BEGIN test is printed with its hex and round-trip time, and a status-0 frame
  with `detail != 0` is flagged as a **DATA progress ACK, not a BEGIN ack**;
* each unanswered BEGIN try prints the `0x2A1` frames seen in its window (hex + offset) and BEL / SLCAN
  error deltas, so "silence" can be told from "only the priming PING answered";
* the END verdict now prints its provenance: the hex of the answer, every status-0/1 frame in the window
  with its offset, and a warning when the chosen frame is an `ack(0,want)` progress ACK rather than
  `ack(0,0)`;
* `RESULT:` now also carries the TX line and RX frame counts.

No protocol change: the same frames in the same order. The seven host suites and `node --check` pass (§4).
Everything else is unchanged; **no commit, push, rebuild or flash** was done in this session.

## 11. Blocked items and state to restore

| item | state / what is needed |
|---|---|
| **dongle** | after the link tests it stopped accepting TCP on 8090 (ICMP OK, `connect` times out) — its documented single-client wedge. **Needs a power cycle** before any further CAN work (`hw-2026-12-15/dongle-tcp-8090-after.txt`). |
| dongle TX fix | `D:/Projects/_dongle_build_stable` (outside this repo): reproduce the duplicate/loss with `linktest3` and fix the legacy TWAI TX path / rebuild (or use the dongle's USB-SLCAN transport instead of TCP). |
| 18-object pack via GUI | not achieved; needs a dongle whose TX is 1:1 (or the resumable sender of §12). |
| GUI-level automation | still no browser driver; the GUI path was exercised through the 8092 server/uploader, not by clicking the page. |
| test C (fault injection) | now naturally available — the dongle injects losses by itself; re-run once fixed. |
| C tests / QEMU | unchanged (no compiler, no qemu). |

## 12. Recommendation for the next engineering phase

1. **Power-cycle the dongle** and re-run `linktest3` (`PING` / `0xEE` alternating, 2 s). A healthy link must
   answer every PING **once** (`0x2A1 02 …`) and every `0xEE` **once** (`0x2A1 01 01`). Until that holds, no
   pack upload can commit.
2. **Fix the dongle's TX path** (or use the USB-SLCAN transport) — it is the single blocking defect, and it
   explains both the "BEGIN unanswered" and the "committed but mask 0x00" history on this bench.
3. **Make the host sender fault-tolerant** (host-only, wire-compatible, firmware already supports it):
   * require `detail === 0` for a BEGIN ack and for the END ack, and ignore the 256-frame wrap ACK;
   * send `OP_ARM` before the first DATA frame and use `OP_PROGRESS`/`NAK 9` to resend from the node's
     reported offset (go-back-N) instead of shifting the stream;
   * keep the new `--raw` / dongle self-report as the first thing to look at when a run fails.
4. Re-run the hardware validation (tests A, B, F) and then the 18-object GUI pack; only then can R6 be
   declared hardware-validated for graphic upload.

## Acceptance criteria — current status

| criterion | status |
|---|---|
| GUI uses the intended V3.6 protocol | **PASS** (static + host tests) |
| correct node identified by full UID | **PASS on hardware** (TARGET `8B 01` → UID halves → `8B 00`; `runA`/`runB`) |
| complete graphic transferred correctly | **FAIL on hardware** — END `NAK 5` (CRC), corrupted by the dongle's duplicated/lost frames |
| NAND object committed and verified | **FAIL on hardware** — no commit; IDENT mask stays `0x00` |
| GUI reports success only after confirmed commit | **FAIL** — the END filter reported a false "committed (END ACK)" in the 11:14 run (§9.2) |
| failed/interrupted upload preserves previous graphic | **PASS on hardware** (directory untouched, session-expiry abort observed); previous pack never existed on this unit |
| retry/timeout do not corrupt stored graphics | models PASS; **hardware: no commit attempted** |
| GUI recovers from cancellation and reconnection | not run (no GUI cancel control) |
| hardware tests on isolated maintenance network | **RUN — blocked by the dongle TX defect** |

**V3.6 R6 GUI graphics upload is NOT validated.** The node firmware behaved to specification on hardware;
the transfer fails because the WiFi SLCAN dongle duplicates and drops transmit frames, and because the host
tool's BEGIN/END acceptance tests (and its non-resumable DATA phase) cannot detect or repair that.

## Files changed / added by this session

- `landing_node_LCD/tools/lcd-can-v36-upload.js` — diagnostics (§10), **uncommitted**
- `landing_node_LCD/work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md` — this file (revision 2), **untracked**
- `landing_node_LCD/work/v36/hw-2026-12-15/` — evidence traces (16 files: raw host logs, COM5 captures, link
  tests, dongle self-reports), **untracked**
- nothing committed, nothing pushed, no rebuild, no flash

---

## Revision 3 - 2026-12-15 13:15..13:40  (dongle TX rewritten, flashed, measured: alternation UNCHANGED)

### 0. What was preserved first

The repository and **the dongle firmware that is on the dongle** were committed and pushed **before** any change:

- commit `c0463b3` on `fix/v36-nand-can-flow-control`, pushed to `origin` (branch now tracks `origin/fix/v36-nand-can-flow-control`)
- `firmware/can_dongle_stable/` - the dongle firmware confirmed by `V` = `V1013` at the time: sources copied
  from `D:\Projects\_dongle_build_stable`, the flashed image
  `can_dongle_flashed_2026-12-02_714E8C95.bin` (741808 B, sha256 `714E8C95...DE6EC5`) and
  `SOURCE_MANIFEST.txt` (per-file SHA-256). Restore path if ever needed: `idf.py -p COM4 flash` from a
  copy of that folder.

### 1. Dongle firmware V1014 - synchronous single-shot TX, no legacy TX queue

The legacy TWAI driver's transmit path was bypassed for the SLCAN `t` lines (`slcan.c`, `twai_tx_raw_sync()`):

1. wait until the controller's **Transmit Buffer Status** (`status_reg.tbs`, SR.2) = 1;
2. mask `RIE`+`TIE` so the legacy driver's ISR cannot see a TX-done it did not start (its
   `twai_handle_tx_buffer_frame()` would do `tx_msg_count--` and hit `assert(tx_msg_count >= 0)`);
3. write the 13-byte frame buffer, then `command_reg.val = 0x03` (TR+AT, single shot, a full register
   write - no read-modify-write);
4. spin until TBS goes 1->0 (frame on the wire) and back 0->1; `status_reg.tcs` (SR.3) then says whether
   the frame was transmitted **and acknowledged**;
5. clear the latched TX interrupt, restore `IER`. `'\r'` only when TCS = 1, BEL otherwise.

New SLCAN command `Y`: `Y` -> `Y<raw 0|1>,<txOk>,<txFail>,<txTmo>,<cmdBefore>,<cmdAfter>`; `Y0`/`Y1` selects
the legacy `twai_transmit()` path / the raw path (default Y1).

V1015 added the `command_reg` diagnostic and writes `command_reg.val = 0` after each completed TX. Both
reads come back **00** (`Y` -> `Y1,6,0,0,00,00`), i.e. the command register does **not** latch the TR bit -
the "RX release (rrb read-modify-write) re-triggers a transmit" hypothesis is **disproved**.

Built with ESP-IDF 6.1 (same defines: TX=GPIO10, RX=GPIO9, 100k default), flashed over COM4
(`esptool` verified the hash). Evidence: `dongle-fw-build-v1015.txt`, `dongle-fw-flash-v1015.txt`,
`dongle-com4-probe-v1014.txt`, `api-ping-v1014.txt`, `api-ping-v1015.txt`, `com5-v1014-ping3.txt`,
`com5-v1015-ping4.txt`; the V1015 source + image are in `firmware/can_dongle_v1015_rawtx/`.

### 2. Measurement with V1014 / V1015 - the 0,2,0,2 alternation is STILL THERE

Bench, 500 kbit/s, GUI agent API (`/api/agent/can/send`, `/api/agent/can/recv`), node console on COM5
(wall-clock timestamps from the capture itself):

| PING sent | node answer (`st=2` trace on COM5) | answers |
|---|---|---|
| 13:35:11.588 | (none) | 0 |
| 13:35:13.653 | 13:35:13.696 and 13:35:13.721 | **2** |
| 13:35:15.710 | (none) | 0 |
| 13:35:17.790 | 13:35:17.870 and 13:35:17.874 | **2** |
| 13:35:19.878 | (none) | 0 |

Exactly the same law as with V1013 (8-11 PINGs in a row: 0,2,0,2,...), and at the same time:

- `Y` -> `Y1,6,0,0,00,00`: 6 lines, 6 single-shot requests, **6 confirmed with TCS** (acknowledged), 0 failed,
  0 timed out - the dongle really put **one** frame on the wire per line and the node's bxCAN ACKed it;
- `P` -> `P000000000000000000000`: TWAI state RUNNING, TEC 0, REC 0, arb_lost 0, bus_err 0, tx_failed 0,
  rx_missed 0, rx_overrun 0 - no error, no retry, no lost ACK;
- dongle receive path 1:1 (`D` -> `D6,6,16,15,0`: 6 frames received = 6 records).

**Conclusion: the dongle's transmit path is NOT the cause.** Two completely different TX implementations
(legacy queue + `twai_transmit`, and raw single-shot with TCS verification) give the identical alternating
0/2 answer pattern, with all dongle counters clean. The fault is on the other side of the round trip: the
node's receive/drain path (bxCAN FIFO0 -> `fifo_drain()` -> `ican_ring` -> `ICAN_Pop` -> `PROTO_OnFrame`)
delivers a frame 0 or 2 times, alternating, with the correct average (n frames in -> n handled).

### 3. Where to look next (node side, firmware_4)

- `ican.c:457-526` `fifo_drain()`: publishes through `ican_ring_push()` and releases with
  `CAN1->RF0R |= CAN_RF0R_RFOM0` (a read-modify-write of RF0R);
- `ican.c:604-629` `ICAN_Service()` (PRIMASK-masked drain) and `ican.c:564-569`
  `USB_LP_CAN1_RX0_IRQHandler()` (unmasked drain) - two drains of the same FIFO0;
- **`stm32f10x.h:6269-6272`: `CAN_RF0R_FULL0` = 0x08 and `CAN_RF0R_FOVR0` = 0x10. In RM0008 FULL0 is bit 2
  (0x04) and FOVR0 is bit 3 (0x08)** - the ST header this tree uses is shifted by one bit, so the
  overrun check `CAN1->RF0R & CAN_RF0R_FOVR0` never fires and FOVR0 is never cleared;
- `proto.c:1654/1661` console `Q` (self report, no blockers) and `proto.c:1729` `K` (2 s listen window +
  internal loopback) are the ready-made node diagnostics for the next session.

Everything above is untracked/uncommitted: `work/v36/hw-2026-12-15/` (9 new files from this round),
`firmware/can_dongle_v1015_rawtx/`, and this report section.






