# V3.7 — release report

## RESULT: **ROOT CAUSE UNRESOLVED — NO RELEASE FIX**

No V3.7 firmware was built, versioned or flashed. The duplicate-PING investigation did **not**
establish a cause: the production protocol layer, exercised with the real `proto.c` and the real
`ican_ring.c`, is 1:1 (101 checks), and the hardware behaviour that produces 0 or 2 IDENTs per PING
cannot be reproduced in the QEMU model (mps2-an385 has no bxCAN peripheral). Per the task's rule, no
speculative fix was introduced and no new version was created.

The production baseline is unchanged: **V3.6**, source `firmware_4` at `c0463b3`
(tree `430924dbde2dc31fccb753d359c5847337d95a56`), image
`firmware/uploads/lcdnode-full-v3.6-500k.bin` — 59 632 B,
SHA-256 `A8673ACAE811AD8419E628C28C3D4EFBA4AD22C0E77081492ACAD5C142E4E208`.

---

## 1. Starting Git HEAD

| item | value |
|---|---|
| branch | `fix/v36-nand-can-flow-control` (tracking `origin/fix/v36-nand-can-flow-control`) |
| HEAD | `c0463b3987a22fdbb427dfe4b1cc14e6b1d429af` (`c0463b3`) |
| staged | nothing |
| modified tracked (4) | `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md`, `work/v36/sim/harness.c`, `work/v36/sim/out/store_harness_qemu.elf`, `work/v36/sim/proposed/run-qemu.ps1` — all from the previous session, preserved untouched |
| untracked | 55 entries (evidence, `firmware/can_dongle_v1015_rawtx/`, `.vscode/launch.json|tasks.json`, object files, vendor dirs) — preserved untouched |
| destructive git operations | none (`reset` / `checkout` / `clean` / `stash` were not used; no branch change) |

## 2. Current firmware version and exact source provenance

See `V37_BASELINE_AND_PROVENANCE.md` (same folder) for the full record. In one paragraph:

* the node runs **V3.6 at 500 kbit/s**: `firmware/uploads/lcdnode-full-v3.6-500k.bin`, 59 632 B,
  SHA-256 `A8673ACA…E4E208`; its IDENT byte 3 is `0x06` and it contains the 500 kbit/s pinning
  string; no DIAG strings;
* the source is `firmware_4` at `c0463b3` (tree `430924db…`, identical to `9c31513`);
* **rebuilding that source in an isolated sandbox with `-Define @('CAN_RATE_KBPS=500')` reproduces
  the flashed image byte for byte** (and the default build reproduces the tracked 100 kbit/s image
  `3727DB50…`); the build does not depend on the source path;
* the diagnostic image `work/v36/images/B-500k-diag-full.bin` (`C347E08A…`, `DIAG_TRACE=1`) was
  checked and is **not** the production image.

Recorded gaps: the flashed image is not tracked in git (`landing_node_LCD/firmware/` is ignored), no
build log exists for the 500 kbit/s compile, `build.ps1` gives both rate variants the same file name
(`lcdnode-full-v3.6.bin`), and `VERSION.md` has no R6 entry.

## 3. Duplicate-PING investigation — ROOT CAUSE NOT ESTABLISHED

### 3.1 The reported symptom, as measured (2026-12-15, from `work/v36/hw-2026-12-15/`)

| run | what was sent | node answers seen (COM5 `0xA5` records + dongle ring) |
|---|---|---|
| `api-ping` (V1013 dongle firmware) | 13 PINGs `0x2A0 [01 00 …]` | **7 PINGs answered with TWO IDENTs, 6 PINGs answered not at all** |
| `api-ping-v1014` / `-v1015` (dongle TX rewritten, raw single-shot) | 5-6 PINGs, 2 s apart | **0, 2, 0, 2, 0 …** — the same alternation |
| `com5-v1015-ping4` (COM5 with wall-clock timestamps) | PINGs at 11.588 / 13.653 / 15.710 / 17.790 / 19.878 | answers after #2 (13.696, 13.721) and #4 (17.870, 17.874) only |

At the same time the dongle reported `Y1,6,0,0,00,00` (6 lines → 6 single-shot requests, 6 confirmed
with TCS = acknowledged, 0 failed, 0 timed out), `P` all-zero error counters, and `D` 6 rx = 6 records.
So the frame was put on the wire once and acknowledged, and the node still ran `send_frame(2, 0, …)`
either twice or zero times.

### 3.2 The production path inspected (all of it, in the flashed source)

| # | stage | where | what it does |
|---|---|---|---|
| 1 | bxCAN FIFO0 receive | `ican.c:457-526` `fifo_drain()` | `if (RF0R & FOVR0) { s_fifoOverruns++; RF0R |= FOVR0; }` then `while (RF0R & FMP0) { read RIR/RDTR/RDLR/RDHR; ican_ring_push(); RF0R |= RFOM0; }` |
| 2 | FIFO release | same, line 524 | `CAN1->RF0R |= CAN_RF0R_RFOM0` (read-modify-write, same shape as ST's own `CAN_Receive()` in the vendor SPL) |
| 3 | `ican.c` receive handling | `ican.c:564-569` `USB_LP_CAN1_RX0_IRQHandler()` → `USB_IrqHandler(); fifo_drain();`; `ican.c:604-629` `ICAN_Service()` → `ican_irq_save()` (`mrs`+`cpsid i`), re-check FMP0, `fifo_drain()`, `ican_irq_restore()` (`msr PRIMASK`) | two drains serialised by PRIMASK |
| 4 | ring push | `ican_ring.c:28-53` `ican_ring_push()` (`next=(head+1)%32`; `f[head]=*f; head=next;`, overflow policy V3.4) | SPSC, head written last |
| 5 | `ICAN_Pop()` | `ican.c:645-658` → `ican_ring_pop(&s_ring, &f)` (`f=tail`; `tail=(tail+1)&31`) | SPSC consumer |
| 6 | `PROTO_PollCan()` | `proto.c:1981-2110` | `discovery_tick(); session_tick(); read_tick(); ICAN_Service(); while (ICAN_Pop(...)) PROTO_OnFrame(...); STORE_Tick(); PROTO_ServiceSession();` |
| 7 | `PROTO_OnFrame()` | `proto.c:1197-…` | `g_canFrames++`; `if (id == ID_UP) { s_srcCan=1; handle_frame(data); s_srcCan=0; return 1; }` |
| 8 | PING dispatch | `proto.c:438-467` `handle_frame()` → `case OP_PING` (opcode **0x01**, `proto.h:16`): `ident[0]=1; ident[1]=APP_VERSION_MINOR; ident[2]=3; ident[3]=ObjectMask()|PicMask()<<3; ident[4]=MapCount(); ident[5]=CFG_Mode(); ident[6]=0; ident[7]=0;` | one `send_frame` per dispatch |
| 9 | `send_frame()` | `proto.c:289-318` | `ICAN_Send(ID_DOWN, f); UART_SendByte(0xA5); UART_Send(f, 8); USB_WriteAll(wire, 9, 50);` |
| 10 | `ICAN_Send()` → `ican_tx()` | `ican.c:741-820` | pick a free mailbox of 3 (`TSR & TME0/1/2`), bounded wait `ican_tx_budget()`, write TIR/TDTR/TDLR/TDHR, `TIR |= TXRQ`; **no retry, no second mailbox**; on timeout counts `s_txNoMailbox` and drops |

Disassembly of the V3.6 ELF (`firmware_4/app/out/lcdnode.elf`, `arm-none-eabi-objdump -d`) was checked
against the source: `ICAN_Service` is `mrs r4,PRIMASK; cpsid i; …; bl fifo_drain; msr PRIMASK,r4`;
`fifo_drain` loops `ldr RF0R / lsls #30 / bne` and writes `RF0R |= 0x20` after `bl ican_ring_push`;
`ican_ring_push`/`ican_ring_pop` compile the head/tail modulo-32 logic exactly as written; the ISR is
`s_irqCount++; bl USB_IrqHandler; b fifo_drain`. No compiler-introduced double call or missing
release was found.

### 3.3 The focused test: `tests/proto_ping_test.c` (new, 101 checks, all pass)

Built and run by `tests/run-c-tests-qemu.ps1` (test `proto_ping_test`) on QEMU mps2-an385, linking the
**real** `app/proto.c` and the **real** `app/ican_ring.c`; stubs exist only for the hardware-facing
modules (UART, USB, STORE, CFG, UID, MAP, FONT, LAYOUT, LCD, MENU, NAND, the ICAN TX/diagnostic calls)
and for the two `ican.c` receive entry points, because ican.c itself reads the bxCAN registers at
0x40006400 and QEMU's mps2-an385 has no CAN model:

    ican_ring_push()  ->  ICAN_Pop()  ->  PROTO_PollCan()  ->  PROTO_OnFrame()
        ->  handle_frame()  ->  OP_PING  ->  send_frame()  ->  ICAN_Send()

Independent counters kept by the test: frames pushed (`n_rx_frames`), ring pushes OK / dropped
(`n_ring_push_ok`, `n_ring_push_other`), ring pops (`n_ring_pop`), `ICAN_Service()` calls, `ICAN_Send()`
calls, `ICAN_Send()` on 0x2A1, `send_frame()` 0xA5 records, `PROTO_OnFrame()` entries (`g_canFrames`,
the firmware's own counter), and a histogram of the answer status byte.

| test | what it does | result |
|---|---|---|
| 1 | one PING → `PROTO_PollCan()` | pop 1, `ICAN_Send` 1, on 0x2A1 1, 0xA5 records 1, `g_canFrames` +1, status = 2 (IDENT), detail 0, model 1, version = `APP_VERSION_MINOR` |
| 2 | two PINGs queued, one poll | 2 pops, 2 IDENTs |
| 3 | 25 PINGs, one at a time (push, poll) | running count: exactly one answer per PING, 25 / 25 |
| 4 | ring wraparound: 96 pushes/polls (3 × QLEN) | 96 pops, 96 IDENTs, no ring loss |
| 5 | ring full: 31 PINGs fill the queue, 32nd is DROPPED (V3.4 control-frame policy) | 31 pops, 31 IDENTs, `lostControl` = 1, second poll empty |
| 6 | 20 polls with no new frame after one PING | no extra answer, no extra pop, no extra 0xA5 record |
| 7 | producer/consumer interleaving (2 push + poll, 1 + poll, 3 + poll) + an unknown opcode | 6 IDENTs, then one NAK (status 1) and no IDENT for the unknown opcode |
| 8 | the bench pattern: 13 PINGs with 2 empty polls between each | 13 PINGs → 13 IDENTs, 13 pops, 13 answers — **no 0/2 alternation** |

Run output: `firmware_4/tests/out/proto_ping_test.run.err.txt` (the semihosting console is written to
stderr by this QEMU build) — `proto_ping_test … version under test: V3.6 / 101 checks, 0 failure(s) /
RESULT: all pass`.

### 3.4 Proven vs. hypothesis

**Proven (software, this task).** With the production protocol and ring code compiled and executed:

* every frame that reaches the queue is dispatched exactly once (`g_canFrames` and the pop counter
  move together); a PING dispatches once and produces exactly one `send_frame()` → one `ICAN_Send()`;
* 13 PINGs, 25 PINGs, 96 PINGs and a full ring all give one IDENT per PING; empty polls produce
  nothing; interleaved push/poll keeps 1:1;
* `ican_tx()` has no retry path, and `handle_frame(OP_PING)` contains a single `send_frame()` call.

So **no software path in the protocol layer can produce a duplicated IDENT or a silent PING**.

**Not proven / cannot be exercised here.** The bxCAN FIFO0 hardware handshake itself (`fifo_drain()`
reading the mailbox and releasing it with `RFOM0`) and the bus. QEMU's mps2-an385 has no CAN
controller: `ican.c` cannot be linked into a QEMU test and a register access at 0x40006400 faults.
The dongle side is outside this repository.

**Hypotheses, explicitly NOT established (no fix attempted):**

* the 0/2 alternation arises in the hardware interaction (bxCAN FIFO0 / mailbox-release timing, or the
  dongle's TWAI path even after its V1015 rewrite) — the software model cannot see it;
* the possible constant mismatch `CAN_RF0R_FOVR0`/`CAN_RF0R_FULL0` (vendor header 0x10 / 0x08) was
  **not** verified against the reference manual and is **not** claimed as a defect;
* the one-pass-per-loop assumption (`ICAN_Service()` + `while (ICAN_Pop)` in `PROTO_PollCan()`), the
  shared USB/CAN vector (`USB_IrqHandler()` before `fifo_drain()`), and `send_frame()`'s 50 ms
  `USB_WriteAll()` block were reviewed and found consistent with a 1:1 dispatch, but their real-time
  behaviour is not modelled.

**Decision.** No cause was established ⇒ per the task's rule no speculative firmware change and no
V3.7. The recommended next step is a bench measurement with an independent CAN observer (a third
node / analyzer on the pair) to see whether one or two `0x2A0` frames are physically on the wire per
PING; that separates "duplicate on the wire" from "duplicate inside the node".

## 4. Evidence supporting the diagnosis

| evidence | where |
|---|---|
| bench traces: 13-PING run, V1014/V1015 runs, COM5 wall-clock captures, dongle probes | `work/v36/hw-2026-12-15/` (`api-ping*.txt`, `com5-v1014-ping3.txt`, `com5-v1015-ping4.txt`, `dongle-com4-probe-v1014.txt`, …) |
| the reported hardware session (R6) | `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md` (§1 identity, §6–§10 hardware run) |
| the new focused test and its run output | `firmware_4/tests/proto_ping_test.c`, `firmware_4/tests/out/proto_ping_test.{build.txt,run.txt,run.err.txt,elf}` |
| the full QEMU C-test run (all four programs) | `firmware_4/work/v37/v37_tests_qemu_c.txt` |
| storage harness + JS models run | `firmware_4/work/v37/v37_tests_store_and_models.txt` |
| ELF disassembly of the receive path | `arm-none-eabi-objdump -d firmware_4/app/out/lcdnode.elf` (`ICAN_Service 0x08009718`, `fifo_drain 0x08009088`, `ICAN_Pop 0x08009310`, ISR `0x080092f4`, `PROTO_PollCan 0x08008e5c`) |
| image bytes vs. strings | §10 below, and `V37_BASELINE_AND_PROVENANCE.md` §4 |
| rebuild hash comparison (reproducibility) | `V37_BASELINE_AND_PROVENANCE.md` §2 |

## 5. Files changed and why

| file | change | why |
|---|---|---|
| `firmware_4/tests/proto_ping_test.c` | **new** | the focused PING→IDENT test on the real `proto.c` + `ican_ring.c` (§3.3) |
| `firmware_4/tests/run-c-tests-qemu.ps1` | modified | (1) new `proto_ping_test` entry with per-test compile flags (defines/includes) — the test needs `-DSTM32F10X_MD` and the vendor CMSIS include paths; (2) the user-local QEMU install is tried first (the `Program Files` copy fails to load on this machine, `0xC0000135`); (3) the child's exit code is now read through `ProcessStartInfo` — with `Start-Process -RedirectStandardOutput` PowerShell 5.1 reported an **empty** ExitCode and the runner called a passing test a failure; (4) stdout *and* stderr are scanned, because this QEMU build writes the semihosting console to stderr |
| `firmware_4/tests/out/can_ring_test.*`, `proto_session_test.*`, `session_expiry_test.*` | regenerated | the runner now records the real console output (`.run.err.txt` is no longer 0 bytes) and the fresh exit codes |
| `firmware_4/tests/out/proto_ping_test.*` | **new** | build log, ELF, run output of the new test |
| `firmware_4/work/v37/V37_BASELINE_AND_PROVENANCE.md` | **new** | Phase 1 |
| `firmware_4/work/v37/V37_RELEASE_REPORT.md` | **new** | this report |
| `firmware_4/work/v37/v37_tests_qemu_c.txt`, `v37_tests_store_and_models.txt` | **new** | the test-run logs quoted here |
| `landing_node_LCD/versions/v3.6/` (59 files) + `versions/README.md` | **new** | owner request: the uncompiled source snapshot of the current version, taken **before** any new version work, with `MANIFEST.txt` (git HEAD, tree object, per-file SHA-256) |
| **not changed** | `firmware_4/app/*`, `firmware_4/boot/*`, `firmware_4/shared/*`, `firmware_4/VERSION.md`, `firmware_4/out/*`, the flashed `firmware/uploads/lcdnode-full-v3.6-500k.bin` | no justified release change ⇒ the production source and the known-good image are untouched |

No unrelated work was staged or modified: the four pre-existing modified tracked files and the
untracked evidence of the previous session were left exactly as they were.

## 6. Tests executed and exact results

| suite | command | result |
|---|---|---|
| QEMU C tests (all four) | `powershell -File firmware_4\tests\run-c-tests-qemu.ps1` | `can_ring_test` 56 checks, 0 fail · `proto_session_test` 46 checks, 0 fail · `session_expiry_test` 88 checks, 0 fail · **`proto_ping_test` 101 checks, 0 fail** → "RESULT: all 4 test program(s) pass on mps2-an385", exit 0 |
| storage harness (QEMU + gdb) | `powershell -File work\v36\sim\proposed\run-qemu.ps1` | PASS, exit 0, run `qemu-run-20261215-142203` (19/19 assertions, 21/21 pairs — unchanged from the previous session) |
| JS model mirrors | `node firmware_4/tests/model/<x>.js` | `expiry_model` 86 · `prep_model` 58 · `ring_model` 33 · `session_model` 40 · `tx_budget_model` 40 — all 0 failures |

## 7. Production build configuration

Unchanged (no V3.7 build was justified). The configuration that produces the image on the node:

```
powershell -File landing_node_LCD\firmware_4\app\build.ps1 -Define @('CAN_RATE_KBPS=500')
```

Flags (`app/build.ps1`): `-mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD` + `-DCAN_RATE_KBPS=500`
(define name checked by the V3.6 define audit), `-ffunction-sections -fdata-sections -fno-common`,
`-Wall -Wextra` only with `-Verbose2`, `-T app/linker.ld` (FLASH 0x08002000 55 KB, RAM 0x20000000 20 KB),
`-specs=nosys.specs -specs=nano.specs -Wl,--gc-sections`. Toolchain arm-none-eabi-gcc 13.2.1.
The build script merges boot + app through `tools/mk-flash-image.ps1` and names the merged image from
`APP_VERSION_MAJOR/MINOR` alone (see the naming collision in the baseline report §5.3).
An explicit production-build wrapper (e.g. a `release.ps1` that fixes the define set and the output
name) is **recommended** for the next change window; it was not created here because it would change a
production build input without a release to attach it to.

## 8. Version and CAN rate verification

| check | value | verdict |
|---|---|---|
| version embedded in the flashed image | `APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 6`; IDENT byte 3 = `0x06`; doctor `03 06` | matches "V3.6" |
| CAN rate | `CAN_RATE_KBPS=500` build: `can: pinned to 500 kbit/s (dedicated-bus build)` present once in the image; session gate `ICAN_Rate()==500` satisfied (the node answered TARGET/IDENT) | 500 kbit/s ✔ |
| bootloader/app merge | boot 0x08000000 (1 716 B) + app 0x08002000 (51 440 B) → 59 632 B | ✔ (reproduced) |
| version constants consistent across app.h / IDENT / doctor / map line | yes, all derive from the two macros | ✔ |
| doc drift | `VERSION.md` lacks the R6 entries | recorded (baseline §5.4) |

## 9. Binary size and SHA-256

| artefact | size | SHA-256 |
|---|---|---|
| **the node's production image** `firmware/uploads/lcdnode-full-v3.6-500k.bin` (unchanged, not overwritten) | 59 632 B | `A8673ACAE811AD8419E628C28C3D4EFBA4AD22C0E77081492ACAD5C142E4E208` |
| tracked 100 kbit/s build `firmware_4/out/lcdnode-full-v3.6.bin` (unchanged) | 59 332 B | `3727DB50C3FC0F3484B8CD8AB64A5EB4C487D479079A4D1A0D7EE926E8E46F51` |
| **V3.7 image** | — | **none built** |

The sandbox rebuild reproduced both hashes from the HEAD source (baseline report §2). No release
binary was flashed, created in `firmware_4/out/`, or written over an existing one.

## 10. Diagnostic-code exclusion checks

On the flashed production image (byte scan, counts): `[DISP]` 0, `[RX] id=` 0, `[DIAG] rx=` 0,
`[TX] queued` 0, `[TX] DROP` 0, `[Q] FULL` 0, `[SES] state=` 0, `fovr=` 0, `qfull=` 0, `DIAG_TRACE` 0 —
while the diagnostic image `B-500k-diag-full.bin` contains them (2/1/1/1/…), so the check discriminates.
No `SAFE_CLOCK`, `STAGE1_NAND_SELFTEST` or `CAN_BENCH_BEACON` build was used: the build log of the
default build shows no `defines:` line at all and the 500 kbit/s build only `CAN_RATE_KBPS=500`.
Test code is not linked into the firmware: `firmware_4/tests/**` is outside the `$srcs` list of
`build.ps1`; the new `proto_ping_test.c` lives in `tests/` and is built only by the test runner.

## 11. Known limitations

* QEMU mps2-an385 has no bxCAN model; `ican.c`'s FIFO0 drain could not be executed — only reviewed
  (source + disassembly). The passing `proto_ping_test` says nothing about the physical CAN path.
* The bench evidence quoted in §3.1 is the previous session's; this task did not touch CAN hardware
  (not allowed) and did not re-measure.
* The 500 kbit/s image has no build log in the repo — its provenance was established by a
  byte-identical rebuild, not by a recorded command.
* The `firmware/` tree (that holds the flashed image) is not under version control.
* `tests/run-c-tests-qemu.ps1` was fixed (exit code, stderr, QEMU path) so that its PASS/FAIL is now
  trustworthy on this machine; the three older test programs therefore show their real output for the
  first time (`.run.err.txt` went from 0 bytes to the console text).

## 12. Is hardware validation still required?

**Yes.** Nothing here validates the node on the bus, and the duplicate-PING behaviour is still
unexplained. The release gate is closed at "root cause unresolved": next steps are (a) observe one
PING with a third CAN observer to see whether 0x2A0 appears once or twice on the wire, (b) if once,
instrument the bxCAN FIFO0 read/release sequence on the node (a diagnostic build or a debug session),
(c) only then a fix + regression test + a new version (V3.7) with the release checklist of this task.

## Version archive (owner request)

`landing_node_LCD/versions/v3.6/` holds the **uncompiled** sources of the version that is on the node
(59 files: `app/*.c|*.h|*.ps1|linker.ld|Makefile|*.uvprojx|README.md`, `boot/*`, `shared/ota_map.h`,
`link-cmsis.ps1`, `VERSION.md`) plus `MANIFEST.txt` (git HEAD `c0463b3`, tree object `430924db…`,
per-file SHA-256) and `versions/README.md` describing the rule: **before any new version is created,
snapshot the previous version's uncompiled sources into `versions/<version>/` first**. `versions/v3.7/`
does not exist — V3.7 was not created.




