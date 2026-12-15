# V3.6 — clean development baseline

`APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 6`. **No wire change**: no id, opcode, status byte or payload moved.

## What this tree is

A **straight copy of `firmware_3/` (V3.5)**, taken with `robocopy /E` excluding `out/`, `obj/` and the
`vendor-cmsis` junction (which `app\build.ps1` re-creates through `link-cmsis.ps1`).
The copy was proven byte-identical before being touched: 73 files, 0 differences, 0 extra, 0 missing
(`work/v36/V36_BASELINE_REPORT.md` §2 records the manifest method and the hashes).

## What changed relative to V3.5

| # | file | change | why |
|---|---|---|---|
| 1 | `app/app.h` | `APP_VERSION_MINOR` 5 → 6, plus the V3.6 note above the kept V3.5 note | the tree must be tellable apart from V3.5 on the bus: **IDENT `d3 = 0x06`**, doctor `03 06`. This is the *only* firmware change |
| 2 | `app/build.ps1` | **define auditing**: every `-D` name must be a legal identifier *and* referenced in `app\*.c|*.h`, else the build stops before compiling; the full compiler `argv` is written to `out\build.txt` | removes the "silently ignored define" class of error (V3.5 once produced three identical images from one mis-quoted list), and makes `CAN_RATE_KBPS` verifiable from evidence |
| 3 | `VERSION.md` | this section | provenance |

Nothing else differs. Verified by manifest diff against `firmware_3/`: only `app/app.h`, `app/build.ps1`
and `VERSION.md` changed.

## What is deliberately preserved (V3.6 == V3.5 behaviour)

* the 500 kbit/s programming-link rule (`CAN_PROG_KBPS 500`, `session_net_ok()`), refused at any other rate;
* 96-bit UID authentication (`TARGET` → `SES_UID` → `UID_LO`/`UID_HI` → `SES_ACCEPT`) and the generation
  window/persistence (`gen.h`, `CFG_SetGen`);
* `SESSION_MS 5000`, the `session_alive()`/`session_touch()`/`session_drop()` state machine and every NAK code;
* **D1** (the pending session is serviced where the frames are drained), **D2** (the ring's overflow policy
  classifies control frames), **D3** (FOVR0 and the loss counters);
* every CAN id, frame layout, opcode, status byte and timing constant;
* no UART/hybrid session path and no firmware-update functionality were added.

## Builds

```
& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1')                        # 100 kbit/s diagnostic
& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')    # 500 kbit/s diagnostic
```

`build.ps1` must be called **directly with an array** (a `powershell -File … -Define A,B` call collapses the
list into one token). The build now refuses an unknown define instead of ignoring it.

## Not done in this step

Nothing was flashed. No CAN frame was transmitted. No NAND was written. `firmware/`, `firmware_2/` and
`firmware_3/` are untouched.

---

# V3.5 — self-healing CAN (bench build)

`APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 5`. **No wire change**: no id, opcode, status byte or payload moved.

## What changed

| # | file | change | why |
|---|---|---|---|
| 1 | `app/ican.c`, `app/ican.h` | new `ICAN_EnsureReady()`, called from `ICAN_Service()` every pass | a failed init transition was **permanent**: the cell stayed in init mode (neither ACK nor TX) until a power cycle. Now retried every `ICAN_RETRY_MS` (500 ms) and it recovers when the bus falls idle |
| 2 | `app/ican.c` | `CAN_ONE_SHOT_TX` (default 1) → `MCR.NART` | auto-retransmit lets one un-acknowledged frame hold a mailbox **and the bus** for ever, which kept a two-node bench mutually deaf. One-shot still retries after lost arbitration; only the error path changes |
| 3 | `app/proto.c` | `CAN_BENCH_BEACON` (DIAG builds only) → 0x0B0 once a second | the node said nothing spontaneously on the bus, so "not transmitting" and "not receiving" looked identical |

## Builds (all three verified by strings/symbols inside the produced binary)

| image | app | merged | note |
|---|---|---|---|
| `lcdnode-v3.5-release-100k-full.bin` | 50 160 B | 58 352 B | field build, no beacon |
| `lcdnode-v3.5-diag-beacon-100k-full.bin` | 53 240 B | 61 432 B | DIAG + 1 Hz 0x0B0 beacon |
| `lcdnode-v3.5-diag-beacon-500k-full.bin` | 53 540 B | 61 732 B | same at 500 kbit/s (`CAN_RATE_KBPS=500`) |

Build note: `build.ps1` must be called **directly** with an array —
`& build.ps1 -Define @('DIAG_TRACE=1','CAN_BENCH_BEACON=1')`. Calling it as
`powershell -File build.ps1 -Define A,B` hands the whole comma list over as ONE string, so only the first
name is defined; that mistake produced three identical images during this session.

Full details, evidence and the flash/verification procedure: `work/v35/V35_FIRMWARE_AUDIT.md`.

---

# V3.4 — version identity and source baseline


## What this tree is

A **development candidate**, created as a straight copy of `firmware_2/` (V3.3) and then modified to correct
exactly two defects. `firmware/` (V2.56) and `firmware_2/` (V3.3) are untouched and byte-identical to what
they were before this work started.

## Source baseline (what was copied)

| item | value |
|---|---|
| source tree | `landing_node_LCD/firmware_2/` |
| declared version in the baseline | `APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 3` (V3.3) |
| repo git HEAD at the time of the copy | `54daf2cc980cd88e3199c39e6a422f9ac7941874` |
| working-tree state of the baseline | **dirty** — 11 paths differ from HEAD (see below) |
| V3.3 build | FLASH 49 308 B / 55 KB (87.55 %), RAM 17 456 B / 20 KB (85.23 %) |

The baseline was **not** a clean commit. `git status --short` on `firmware_2/` at copy time reported:

```
 M firmware_2/app/app.h          M firmware_2/app/main.c        ?? firmware_2/app/ican_ring.c
 M firmware_2/app/build.ps1      M firmware_2/app/proto.c       ?? firmware_2/app/ican_ring.h
 M firmware_2/app/ican.c         M firmware_2/app/proto.h       ?? firmware_2/docs/stage3-uid-confirm-diagnosis.md
 M firmware_2/app/ican.h                                        ?? firmware_2/tests/
```

That matters for bench identity: **the V3.3 image on the bench cannot be reproduced from a commit alone.**
It has to be reproduced from this tree. SHA256 of the files V3.4 changes, as copied:

```
app/app.h         ca9eb9361bc32ded…   app/ican.c        31efcee1f04271fa…
app/ican_ring.c   5e98aaa1d1846c73…   app/ican_ring.h   6c0d440ad311b38a…
app/ican.h        b9489216c815c912…   app/main.c        1bc648fc401411f1…
app/proto.c       9d8fe1d199ff2a50…   app/proto.h       67b0d360e142d0d1…
tests/can_ring_test.c 1f7699bda1161da5…
```

(These are the V3.3 hashes. `V34_IMPLEMENTATION_REPORT.md` §2 lists the hashes after the change.)

## What V3.4 changes

| file | change |
|---|---|
| `app/app.h` | `APP_VERSION_MINOR` 3 → 4, and the version comment |
| `app/proto.c` | **D1**: `PROTO_ServiceSession()` is called at the end of `PROTO_PollCan()`; **D3**: eight session counters + a DIAG state-change line |
| `app/main.c` | **D1**: the call site at the old `main.c:593` is removed (one owner for one transition) |
| `app/ican_ring.c` | **D2**: the full-queue policy classifies the arriving frame (bulk DATA vs session control vs other) and counts each outcome separately |
| `app/ican_ring.h` | **D2**: the policy documentation, the classifier, three separate loss counters |
| `app/ican.c` | **D3**: FOVR0 overrun counter, TX-no-mailbox counter (both always compiled), `ICAN_RingStats()`, richer DIAG dump |
| `app/ican.h` | the `ICAN_RingStats()` declaration |
| `tests/can_ring_test.c` | cases 5–10 (the file had cases 1–4 and **no `main()`**: it had never been runnable) |
| `tests/proto_session_test.c` | new: the session-servicing model, nine scenarios |
| `tests/run-tests.ps1` | new: builds and runs both on a host compiler, and runs the JS mirrors |
| `tests/model/ring_model.js`, `tests/model/session_model.js` | new: executable mirrors of the same two policies |
| `docs/` `README.md` `milestone_*.md` | copied unchanged |

No protocol constant, CAN id, frame layout, payload length, opcode, status value or timing rule is changed.

## How the version appears on the wire

Both numbers come from `app/app.h` only (`MAP_InfoLine()` and the boot banner derive their text from them):

* **IDENT** (0x2A1 answer to `OP_PING`): `d3` carries the **minor** → `0x04`.
* **doctor** (0x7E0 `'N'` answer to FIND): `d2` = major, `d3` = minor → `03 04`.

So a V3.4 image is distinguishable from V3.3 (`03 03`) on the bus without a console.

## Builds

```
powershell -File firmware_3\app\build.ps1                    # release
powershell -File firmware_3\app\build.ps1 -Verbose2 `
           -Define DIAG_TRACE=1 DBG_UART=1                   # diagnostic
```

`build.ps1` finds the toolchain itself (`<repo>/tools/gcc-arm/…/bin/arm-none-eabi-gcc.exe`), re-creates the
`vendor-cmsis` junction when it is missing, and writes `firmware_3/out/build.txt`.

| build | FLASH | RAM | `lcdnode.bin` | full image |
|---|---|---|---|---|
| release | 49 616 B (88.10 %) | 17 480 B (85.35 %) | 49 616 B | `out/lcdnode-full-v3.4.bin` 57 808 B |
| DIAG | 52 556 B (93.32 %) | 17 688 B (86.37 %) | 52 556 B | — |

The DIAG build uses 2 940 B more flash and 208 B more RAM than the release build; that is the 16-entry
capture ring and the trace strings, and none of it is compiled into the release image.

## Tests

```
powershell -File firmware_3\tests\run-tests.ps1
```
