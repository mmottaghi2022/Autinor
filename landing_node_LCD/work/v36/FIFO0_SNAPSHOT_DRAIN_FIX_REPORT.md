# FIFO0 snapshot-drain fix — V4.1 report

**Firmware tree:** `landing_node_LCD/firmware_4` (production configuration, `ENABLE_MINI_USB=0`, `CAN_RATE_KBPS=500`)
**Version after the change:** `APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 1` (V4.1)
**Audits this change answers:** `work/v36/CAN_NAND_TIMING_AND_SYNC_AUDIT.md` (finding F1/F2) and
`work/v36/STM32_BXCAN_FIFO0_DUPLICATE_DISPATCH_AUDIT.md` (§3, mechanism C6)
**Nature of this work:** source + host-model + build only. No hardware was opened, reset, flashed or
transmitted to; nothing was committed or pushed.

| conclusion | status |
|---|---|
| The production loop re-tests `FMP0` after `RFOM0` and can copy one pending mailbox twice | **CONFIRMED** (source + object code + model) |
| The corrected drain copies and releases each snapshotted mailbox once and never re-reads FMP0 | **TESTED IN MODEL** (156 checks, 0 failures) and **BUILD VERIFIED** (V4.1 image, disassembly) |
| The V4.1 image tests the loop on the captured snapshot (no RF0R re-read in the loop condition) | **BUILD VERIFIED** (object-code evidence §10) |
| The V4.1 image runs correctly on a node | **NOT VERIFIED ON HARDWARE** — not flashed, not run |
| The physical 0/2 PING behaviour is fixed by this change | **UNPROVEN** — needs the separately authorised bench session |
| Behaviour when 2-3 frames are pending at once (snapshot >= 2) | **UNPROVEN** on the silicon — see §15, model numbers in §7 S6 |

---

## 1. Starting repository state

Recorded 2026-12-16 before any edit (`git status --short` saved to `C:\Temp\v41_status_before.txt`,
per-file SHA-256 of every modified/untracked entry to `C:\Temp\v41_pre_hashes.txt`, 110 entries):

| item | value |
|---|---|
| repository root | `D:/Projects/Autinor` (`landing_node_LCD` is a subdirectory) |
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` |
| staged | nothing |
| pre-existing modified tracked files (26, untouched) | see the `git diff --stat` recorded in `C:\Temp\v41_diffstat_before.txt`: `firmware_4/VERSION.md`, `app/{app.h,board.h,build.ps1,ican.c,layout.c,lcd.c,main.c,proto.c,uart.c,usb.c}`, `app/out/lcdnode.{bin,elf,hex,map}`, `out/{build.txt,merge.txt}`, `out/lcdnode-full-v3.6.{bin,hex}` (deleted in the working tree before this task), `tools/lcd-can-v36-upload.js`, `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md`, `work/v36/host/{mock-node.js,v36-upload.test.js}`, `work/v36/sim/{harness.c,out/store_harness_qemu.elf,proposed/run-qemu.ps1}` |
| pre-existing untracked entries | 57+ (evidence captures, `out/` images incl. `lcdnode-full-v4.0-500k.bin`, `out/*diag*`, `work/v36/*.md`, `tests/model/bxcan_fifo0_model.js`, …) |
| production images before this task | `app/out/lcdnode.bin` 43 144 B, SHA-256 `C70F5B88…396B7C`; merged `out/lcdnode-full-v4.0.bin` 51 336 B, SHA-256 `28619F7C…F5A8E2` (identical to the `-nousb-500k` image of the earlier session) |

Before editing, `app/out/lcdnode.{bin,elf,hex}` and the whole `firmware_4/out/` directory were copied to
`C:\Temp\v41_before\` so the "before" ELF could be disassembled later (it was).

## 2. Exact production defect and source references

`firmware_4/app/ican.c` **before** the change (line numbers are the pre-edit ones):

```c
484 static void fifo_drain(void)
485 {
486 #ifdef DIAG_TRACE
487     uint8_t drn = 0;
488 #endif
489 #if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)        <-- bench-only guard
490     uint8_t fmpLeft;
491 #endif
...
512     while (
513 #if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)
514            fmpLeft != 0
515 #else
516            (CAN1->RF0R & CAN_RF0R_FMP0) != 0      <-- RE-READS FMP0 after every release
517 #endif
518           )
519     {
...
578         CAN1->RF0R |= CAN_RF0R_RFOM0;               /* release */
579     }
```

* `fifo_drain()` has two callers: `USB_LP_CAN1_RX0_IRQHandler()` (`ican.c:633-644`, the ISR) and
  `ICAN_Service()` (`ican.c:679-716`, main loop, inside a PRIMASK save/restore section).
* The register definitions used are the vendored ones and were **not** touched:
  `vendor-cmsis/.../stm32f10x.h` (`CAN_RF0R_FMP0 0x03`, `CAN_RF0R_FULL0 0x08`, `CAN_RF0R_FOVR0 0x10`,
  `CAN_RF0R_RFOM0 0x20`; `CAN_IER_FMPIE0 0x02`).
* Production build defines: `CAN_RATE_KBPS=500`, `ENABLE_MINI_USB=0` (`firmware_4/out/build.txt:3-4`, and the
  compiler argv on line 6). **Neither `DIAG_TRACE` nor `CAN_DRAIN_SNAPSHOT` is defined in production**, so the
  snapshot code was compiled out and the re-testing loop was what shipped.
* The defect: the loop's termination test reads `CAN1->RF0R` again a few CPU cycles after the `RFOM0` write.
  The bxCAN release is asynchronous (`RFOM0` is "cleared by hardware when the output mailbox has been
  released"), and on this bench that re-read returned the pre-release count about half of the time
  (`diag4`: `drni=835, drmulti=418, rx=836 = 2 x 418`, `fmpi=1`). When it does, the loop runs a second time and
  copies **the same output mailbox** into the ring again - one pending message, two ring records.

## 3. Reproduction of the old algorithm, before any firmware edit

The existing host model `firmware_4/tests/model/bxcan_fifo0_model.js` was extended **first**, with the firmware
still untouched (`fifoDrain` in the model was still the loop the firmware ships, i.e. the re-testing one):

* `makeFifo()` gained hardware-action counters (`copies`, `releasesRequested`, `releasesApplied`,
  `releasesIgnored`, `fmpReads`) and an `observe(kind)` callback, so a test can see - and act on - each mailbox
  copy, each release and each `arrive()`. Behaviour of the model was otherwise unchanged.
* `fifoDrainLegacy()` is the old loop (kept as the documented reference; T1-T4 and T7 now call it explicitly -
  their expectations are unchanged).
* New sections `R1` and `S1..S6` were added; they are written against the **required invariant** so they fail on
  the old loop and pass on the snapshot loop.

Run against the **unmodified** firmware algorithm (`BEFORE-THE-FIX` alias):

```
node firmware_4/tests/model/bxcan_fifo0_model.js      -> exit 1,  "156 checks, 33 failure(s)"
  FAIL: R1 INV-1: one pending mailbox copied once (was 2)
  FAIL: R1 INV-1: one pending mailbox pushed once (was 2)
  FAIL: R1 INV-2: one release for one copy (was 2 requests, 1 ignored)
  R1: boxes copied=2 pushed=2 releases requested=2 applied=1 ignored=1 (one pending frame)
  FAIL: S2 n=1 afterFirstRelease: this drain takes the 1 snapshotted frame(s) only (was 2)
  ... (S2 fails for n=1,2,3 x afterFirstRelease/duringLastCopy)
  FAIL: S5b: the protected drain takes the snapshotted frame only (was 2)
  FAIL: S6 n=1 releaseDelay=1..3: the snapshot loop copies / pushes / releases exactly once
```

What R1 demonstrates, in the terms of the task:

* the model is parameterised with the one hardware fact that could not be read from the manual:
  `releaseDelay` = number of `RF0R` reads after a `RFOM0` write during which the CPU still sees the pre-release
  view. `releaseDelay = 0` is the clean case; `releaseDelay >= 1` is the case the bench measured (diag4);
* with `releaseDelay = 1` and **one** pending message, the old loop performs **two mailbox copies and two ring
  pushes** for one frame, and **two release requests** (the second one hits an already empty FIFO and is
  ignored). The invariant it violates is **INV-1** ("a mailbox is copied at most once per drain operation")
  and, in consequence, **INV-2** (one release per copy): it issues a second release for a mailbox it had
  already released;
* the old loop also violates **INV-3/INV-5**: in S2 and S5b a frame that arrives *after* the drain has taken
  the frames it found is consumed by that same drain, because the re-read `FMP0` now sees the new frame
  (`... takes the 1 snapshotted frame(s) only (was 2)`).

The model is unchanged in its existing claims: T1-T7 still pass, including T4 (the old loop duplicates
constantly for `releaseDelay` 1-3) and T7 (no parameterisation produces the alternating 0/2 sequence).

One **model defect was found and fixed** while doing this: after the FIFO had drained to empty, `arrive()` did
not expose the new message on the modelled output mailbox (it kept returning the last drained one for ever, so a
frame arriving after an empty FIFO read back as the *previous* frame). `arrive()` now sets the output mailbox
when the FIFO was empty. No pending-count behaviour was touched and T1-T7 pass unchanged.

## 4. Minimal implementation change

`firmware_4/app/ican.c` - `fifo_drain()` only; nothing else in the file was edited. The four
`#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)` guards are gone, the snapshot is unconditional, the
`DIAG_TRACE` counters (`drn`, `s_rxFrames`, `diag_push`, `s_drnMulti`, `s_drnMax`) are untouched.

```diff
 static void fifo_drain(void)
 {
 #ifdef DIAG_TRACE
     uint8_t drn = 0;                    /* frames this call takes out of FIFO0 (V4.0 bench diag) */
 #endif
-#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)
-    uint8_t fmpLeft;                    /* diag6: the ONE FMP0 snapshot this call works from */
-#endif
+    uint8_t fmpLeft;                    /* V4.1: the ONE FMP0 snapshot this call works from */
 ...  (FOVR0 clear-and-count block unchanged)
-#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)
-    /* diag6 BENCH EXPERIMENT ... */
-    fmpLeft = (uint8_t)(CAN1->RF0R & CAN_RF0R_FMP0);
-#endif
-
-    while (
-#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)
-           fmpLeft != 0
-#else
-           (CAN1->RF0R & CAN_RF0R_FMP0) != 0
-#endif
-          )
-    {
-#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)
-        fmpLeft--;
-#endif
+    /* V4.1: ONE FMP0 SNAPSHOT, AND THE SNAPSHOT IS THE LOOP BOUND.  (long comment: see ican.c:500-517) */
+    fmpLeft = (uint8_t)(CAN1->RF0R & CAN_RF0R_FMP0);
+
+    while (fmpLeft)
+    {
+        fmpLeft--;
         CanFrame f;
         ...  (mailbox read, decode, ring push: unchanged)
         CAN1->RF0R |= CAN_RF0R_RFOM0;
     }
```

`firmware_4/app/app.h` - version bump only: `APP_VERSION_MINOR 0 -> 1` and the V4.1 comment above the V4.0
text (no other symbol, constant or wire format touched).

`CAN_DRAIN_SNAPSHOT` no longer exists anywhere in `firmware_4/app` (grep: 0 references), so no build define is
needed to obtain the corrected behaviour.

## 5. Snapshot semantics (what the corrected drain does, step by step)

```
fifo_drain():
  1. if (RF0R & FOVR0) { count overrun; RF0R |= FOVR0; }        (unchanged)
  2. fmpLeft = RF0R & FMP0                                       ONE read, the snapshot
  3. while (fmpLeft) {                                           fmpLeft is the loop bound
         fmpLeft--;                                              decrement the snapshot
         rir/rdtr/rdlr/rdhr = FIFO0 output mailbox               copy BEFORE release
         decode id/dlc/data, ican_ring_push(&s_ring,&f)          existing ring + overflow policy
         RF0R |= RFOM0                                           release THIS mailbox once
     }
```

* **Bound:** the loop runs at most `fmpLeft(snapshot)` times and never reads `FMP0` again. If the snapshot is 0
  the body does not run; if it is 1 (the bench's normal case) the body runs exactly once; 2 and 3 run twice and
  three times.
* **Order:** messages are taken from the output mailbox in FIFO order, one per iteration; the release makes the
  next message the output mailbox for the next iteration.
* **Copy before release, release once:** every iteration copies the mailbox (4 register reads) *before* the
  release write, then issues exactly one `RFOM0` for that mailbox. There is no path that releases without
  copying and no path that copies without releasing.
* **A frame arriving after the snapshot** is, by construction, not in `fmpLeft`: it leaves `FMP0 != 0`. Because
  `FMPIE0` is a level enable (interrupt while `FMP0 != 0`, `ican.c:410`), the RX0 interrupt stays asserted / is
  raised again and is taken by the next `fifo_drain()` entry (ISR, or the `ICAN_Service()` pass) - it is delayed
  by one drain, never dropped and never double-counted in the same drain.
* **What is unchanged:** the mailbox decode, `CanFrame` layout, `ican_ring_push()` and its control/data overflow
  policy, the `FOVR0` clear-and-count, the `DIAG_TRACE` counters, the ISR and the PRIMASK section of
  `ICAN_Service()`, the register bit definitions and the write `RF0R |= RFOM0` (read-modify-write as before).

## 6. ISR / polling concurrency safety

The ownership model of `ican.c:593-622` is untouched:

* **ISR caller** (`USB_LP_CAN1_RX0_IRQHandler`, `ican.c:633-644`): a given exception cannot pre-empt itself, and
  the main loop is not running while it executes, so there is only one drain inside the handler; no mask is
  added or removed there. With `ENABLE_MINI_USB=0` (production) the handler body is `s_irqCount++` and
  `fifo_drain()`;
* **polling caller** (`ICAN_Service`, `ican.c:679-716`): keeps its `ican_irq_save()` (`mrs primask; cpsid i`),
  the masked `FMP0` re-check and `ican_irq_restore()` around `fifo_drain()`. While PRIMASK=1 the RX0 interrupt
  cannot be entered, so the loop-side drain is not pre-empted;
* **a frame that arrives inside the PRIMASK-protected drain**: it is not part of the snapshot, so it is not
  taken there. It keeps `FMP0 != 0`; when `ican_irq_restore()` lowers PRIMASK the pending RX0 interrupt fires and
  its ISR drains the frame (`model S5b`: 1 push inside the protected drain, 1 push from the deferred ISR, 2
  copies / 2 releases in total, FIFO0 empty);
* **an interrupt that becomes pending between the unlocked peek (`ican.c:693`) and `cpsid i`**: it is deferred
  and runs after the restore; it then finds the FIFO empty (snapshot 0) and does nothing (`model S5`, boundary
  2; T2);
* **no second consumer** was added: still exactly one `fifo_drain()`, one `ican_ring_push` site and one
  `ICAN_Pop` site.

Residual hardware assumption (see §15): the loop's second iteration reads the output mailbox as its first access
after the previous release write. Whether the hardware has already advanced the mailbox by then is the same
undocumented `RFOM0` release latency that the old loop also depended on (with one extra `RF0R` read of margin).
The model quantifies it (`S6`, §7).

## 7. Test cases and exact results (`firmware_4/tests/model/bxcan_fifo0_model.js`)

Command: `node firmware_4/tests/model/bxcan_fifo0_model.js` (node v22.23.3). Full outputs:
`C:\Temp\v41_model_before_fix.txt` (old loop) and `C:\Temp\v41_model_after_fix.txt` (V4.1 loop).

| run | result |
|---|---|
| old loop (firmware unmodified) | **156 checks, 33 failure(s)**, exit 1 |
| V4.1 snapshot loop | **156 checks, 0 failure(s)**, exit 0 |

New sections (all use `fifoDrain()`, i.e. the shipped drain):

| section | task item | what it checks | V4.1 result |
|---|---|---|---|
| **R1** | reproduction | 1 pending mailbox, `releaseDelay=1`: copies==1, pushes==1, release requests==1. Old loop: copies=2, pushes=2, requests=2 (1 ignored). New: `boxes copied=1 pushed=1 releases requested=1` (the single release completes on the next `RF0R` read, `applied=0` at return) | pass |
| **S1** | A. initial counts 0,1,2,3 | pushes==n, copies==n, one release per copy (requested and applied), FIFO0 empty, ring holds exactly n frames in order, no extra entry | pass (n=0..3) |
| **S2** | B. arrivals during the drain | for n=1,2,3 x {none, afterFirstRelease, duringLastCopy, afterDrain}: this drain takes only the n snapshotted frames; a late frame stays pending (`pending==1`); the next drain takes it exactly once; ring = snapshotted frames in order, then the late frame once, nothing else | pass (12 scenarios) |
| **S3** | D. order / data / one push per copy | 3 pending frames (id 0x2A0 dlc 8 with 8 distinct bytes; id 0x123 dlc 3; id 0x7E0 dlc 8): 3 copies, 3 pushes, 3 releases, id/DLC/all bytes preserved, exactly 3 ring entries | pass |
| **S4** | E. ring behaviour | nearly full (CAP-1): two DATA arrive -> ring fills, second DATA `lostData`, **both mailboxes still copied and released**; full of DATA + control -> `overwrote`, lostControl 0; full of DATA + DATA -> `lostData`; full of CONTROL + control -> `lostControl`, no overwrite; each with 1 release and FIFO0 empty | pass |
| **S5** | F. ISR / polling | ISR at each allowed boundary (0..5) of one `ICAN_Service()` pass -> 1 push; ISR before the critical section -> `pollDrained==0`; ISR pending while PRIMASK=1 -> runs after restore, still 1 push, `pollDrained==1`; ISR after the restore -> 1 push | pass |
| **S5b** | F. arrival inside the protected drain | unlocked peek sees 1; PRIMASK set; masked re-check; `fifo_drain()` copies 1 / releases 1 and leaves the late frame pending; PRIMASK cleared; deferred ISR drains the late frame once; total 2 copies, 2 releases, FIFO0 empty, ring order correct, no duplicate | pass |
| **S6** | release-latency assumption | n=1 with `releaseDelay` 0..3: snapshot loop = 1 copy, 1 push, 1 release request for every value. n=2,3 printed for the record (below) | pass |

S6 print (model only - the silicon release latency is unmeasured; `releaseDelay` counts RF0R reads after the
`RFOM0` write that still see the pre-release view):

```
S6 n=2 delay=1: legacy pushes=3 copies=3 applied=2 | snapshot pushes=2 copies=2 applied=1 queued=1
S6 n=3 delay=1: legacy pushes=4 copies=4 applied=3 | snapshot pushes=3 copies=3 applied=2 queued=1
S6 n=2 delay=2: legacy pushes=3 copies=3 applied=2 | snapshot pushes=2 copies=2 applied=0 queued=2
S6 n=3 delay=2: legacy pushes=4 copies=4 applied=3 | snapshot pushes=3 copies=3 applied=1 queued=2
```

Reading of S6 (this is the residual risk, spelled out honestly): if the hardware's output mailbox is still
showing the *pre-release* message when the loop's next iteration copies it (the `releaseDelay >= 1` hypothesis,
which the diag4 FMP0 measurement supports), a snapshot of 2 or 3 would copy the stale message twice and the
next message would be left behind a release request that was issued without a copy. The **old** loop is not
safe in that case either (it loses messages for `releaseDelay >= 2`); it simply has one extra `RF0R` read
between the release and the next mailbox copy, which in the model's "N RF0R reads" parameterisation absorbs
exactly one unit of latency. This is why §15 requires a hardware check with two frames pending.

**What the model can and cannot cover:** it covers the software invariant, the ordering, the ring contract and
the ISR/polling hand-over as cooperating *steps*. It does **not** prove the hardware's release timing, the
actual NVIC/PRIMASK behaviour, or anything about the wire.

## 8. Existing regression suites (all re-run, nothing rewritten)

| suite | command | result |
|---|---|---|
| FIFO0 model (incl. T1-T7) | `node firmware_4/tests/model/bxcan_fifo0_model.js` | 156 checks, 0 failures (T1-T4/T7 exercise the legacy loop explicitly, expectations unchanged) |
| ring model | `node firmware_4/tests/model/ring_model.js` | **33 checks, 0 failures** |
| mirror suite | `powershell -File firmware_4/tests/run-tests.ps1` | exit 0, "RESULT: all pass" (5 JS mirrors: ring, session, expiry, prep, tx_budget); the 3 host-C tests are skipped because this machine has no x86 compiler (unchanged from before) |
| C tests on QEMU | `powershell -File firmware_4/tests/run-c-tests-qemu.ps1` | exit 0, "RESULT: all 4 test program(s) pass on mps2-an385": `can_ring_test` 56/0, `proto_session_test` 46/0, `session_expiry_test` 88/0, `proto_ping_test` **101 checks, 0 failures** (it prints `version under test: V4.1`, i.e. it compiled the V4.1 `proto.c`) |

`proto_ping_test` is protocol-layer only (it stubs ican.c's two receive calls, so it cannot see FIFO0); it
passes, which confirms the version bump and that nothing in the protocol/PING path was perturbed.

## 9. Production build

```
cd landing_node_LCD
powershell -NoProfile -ExecutionPolicy Bypass -File firmware_4\app\build.ps1 -Define CAN_RATE_KBPS=500
```

| item | value |
|---|---|
| defines actually passed (`firmware_4/out/build.txt:3-6`) | `CAN_RATE_KBPS=500`, `ENABLE_MINI_USB=0`; no `DIAG_TRACE`, no `CAN_DRAIN_SNAPSHOT` |
| sources linked | `main app lcd nand store font layout map proto ican ican_ring uart uio crep config menu crc32 uid ota_layout_guard` (usb/msc/disk excluded by `ENABLE_MINI_USB=0`) |
| result | exit 0; 0 errors; no new compiler warning from the changed files (the only warnings are the four pre-existing newlib stub warnings + the RWX LOAD-segment note from the linker) |
| USB/MSC/DISK guard | "mini-usb guard ok: no USB/MSC/DISK symbol in the image, USB_LP_CAN1_RX0_IRQHandler + fifo_drain present" |
| app image | `firmware_4/app/out/lcdnode.bin` **43 156 B** · SHA-256 `12FEAECCF2D765F8F5D2CD669C5CE03FD999A88FE2D85E7CBE44D47A601DC026` |
| app hex | `firmware_4/app/out/lcdnode.hex` 121 476 B · SHA-256 `5B0FD12F87CEAA8EEBA7D7E287EA9BCC8EBFC5D0C363E491BF27AD2295A94508` |
| merged image (boot + app) | `firmware_4/out/lcdnode-full-v4.1.bin` **51 348 B** · SHA-256 `88B56997E9FC5B058688E70E653123321DAD70D105F33F75A1FA1B9851388969` |
| merged hex | `firmware_4/out/lcdnode-full-v4.1.hex` 126 252 B · SHA-256 `68700A0862C968F4A8F7565A29521E387A9DCE62773A189590D66C42D93605FE` |
| before (V4.0 production) | `app/out/lcdnode.bin` 43 144 B SHA-256 `C70F5B88…396B7C`; merged `lcdnode-full-v4.0.bin` 51 336 B SHA-256 `28619F7C…F5A8E2` |
| map check | `.text.fifo_drain` and `.text.USB_LP_CAN1_RX0_IRQHandler` present; no `diag_push` / `ICAN_DiagDump` in the map (DIAG_TRACE off) |

Build note: on the **first** invocation the app image built normally but the child merge step reported
`--- merge v4.1 FAILED ---` (its stdout was truncated after the "input images" lines). A second identical
build invocation produced the merged image (`--- image v4.1: … 51 348 B ---`), and a manual run of
`tools/mk-flash-image.ps1` on the same `boot.hex` + `lcdnode.hex` produced a byte-identical
`lcdnode-full-v4.1.bin` (SHA-256 `88B56997…38969`). The merge step is a read-only host script and was not
changed; the first-run hiccup is recorded here for completeness and was not reproducible on the second run.

## 10. Object-code / disassembly evidence

`arm-none-eabi-objdump -d --disassemble=fifo_drain` on the **before** ELF (`C:\Temp\v41_before\lcdnode.elf`,
V4.0) and the **after** ELF (`firmware_4/app/out/lcdnode.elf`, V4.1); full dumps in
`C:\Temp\v41_dis_before_u8.txt` / `C:\Temp\v41_dis_after_u8.txt`.

**Before (V4.0) - RF0R is re-read at the top of every iteration:**

```
08008f88 <fifo_drain>:
 8008fb6: ldr  r3, [r4, #12]        ; RF0R
 8008fb8: lsls r3, r3, #30          ; FMP0 != 0 ?
 8008fba: bne.n 8008fc0             ;   -> body
 8008fbc: add  sp, #20 ; pop {r4,r5,pc}
 8008fc0: ... 4 mailbox reads, decode, bl ican_ring_push ...
 8009018: ldr  r3, [r4, #12]        ; RF0R (RMW for RFOM0)
 800901a: orr.w r3, r3, #32         ; RFOM0
 800901e: str  r3, [r4, #12]        ; release
 8009020: b.n  8008fb6              ; -> BACK TO THE RF0R RE-READ
```

**After (V4.1) - the snapshot in a register, the loop bound is that register, no RF0R read in the loop test:**

```
08008f90 <fifo_drain>:
 8008fbc: ldr  r4, [r5, #12]        ; RF0R  -- the ONE snapshot
 8008fbe: and.w r4, r4, #3          ; FMP0
 8008fc2: cbnz r4, 8008fc8          ; if snapshot != 0 -> body
 8008fc4: add  sp, #16 ; pop {r4,r5,r6,pc}
 8008fc8: ... 4 mailbox reads, decode, bl ican_ring_push ...
 8009020: ldr  r3, [r5, #12]        ; RF0R (RMW for RFOM0 only)
 8009022: subs r4, #1               ; fmpLeft--
 8009024: orr.w r3, r3, #32         ; RFOM0
 8009028: uxtb r4, r4               ; (uint8_t)fmpLeft
 800902a: str  r3, [r5, #12]        ; release
 800902c: b.n  8008fc2              ; -> BACK TO cbnz r4 (the snapshot), NOT to an RF0R read
```

The only `RF0R` read inside the V4.1 loop body is the read half of the `RF0R |= RFOM0` read-modify-write; the
loop decision is made from `r4`, which was loaded once before the loop and is decremented once per iteration.

## 11. RAM / flash comparison (`firmware_4/out/build.txt`, `arm-none-eabi-size`)

| region | V4.0 (before) | V4.1 (after) | delta |
|---|---:|---:|---:|
| FLASH (region used) | 43 144 B (76.61 %) | 43 156 B (76.63 %) | **+12 B** |
| RAM (region used) | 13 328 B (65.08 %) | 13 328 B (65.08 %) | **0 B** |
| `size` text | 43 092 | 43 104 | +12 |
| `size` data | 52 | 52 | 0 |
| `size` bss | 13 284 | 13 284 | 0 |
| `lcdnode.bin` | 43 144 B | 43 156 B | +12 B |
| `lcdnode-full-v4.0/v4.1.bin` | 51 336 B | 51 348 B | +12 B |

The +12 bytes are the `fifo_drain` prologue/epilogue change visible in §10 (`push {r4,r5,lr}` + `sub sp,#20`
became `push {r0..r6,lr}` + `sub sp,#16` and the count register); no other section changed size.

## 12. Complete list of modified / new files

**Edited for this task (2 source files + 1 test file):**

| file | what changed |
|---|---|
| `landing_node_LCD/firmware_4/app/ican.c` | `fifo_drain()`: FMP0 snapshot unconditional, loop bound = snapshot (4 `#if DIAG_TRACE && CAN_DRAIN_SNAPSHOT` guards removed), comment block at 500-517 |
| `landing_node_LCD/firmware_4/app/app.h` | `APP_VERSION_MINOR 0 -> 1` + V4.1 comment (version bump requested by the operator) |
| `landing_node_LCD/firmware_4/tests/model/bxcan_fifo0_model.js` | header note; `makeFifo()` counters + observer + empty-FIFO `arrive()` fix; `fifoDrainLegacy()` (old loop, for T1-T4/T7 and S6); `fifoDrain()` = snapshot loop; new sections R1 and S1..S6 |

**New files:**

| file | what |
|---|---|
| `landing_node_LCD/work/v36/FIFO0_SNAPSHOT_DRAIN_FIX_REPORT.md` | this report |
| `landing_node_LCD/firmware_4/out/lcdnode-full-v4.1.bin` / `.hex` | merged image produced by `build.ps1` (new version number) |

**Regenerated build / test artefacts (content changed, expected):**

`firmware_4/app/out/lcdnode.bin`, `.hex`, `.elf`, `.map`; `firmware_4/out/build.txt`, `merge.txt`;
`firmware_4/tests/out/proto_ping_test.elf`, `proto_ping_test.run.err.txt` (the QEMU runner rebuilt the test ELF,
which now embeds the V4.1 `proto.c`).

**Preservation check (before vs after, SHA-256 of every entry in `git status --porcelain`):**
`C:\Temp\v41_pre_hashes.txt` (110 entries) compared with `C:\Temp\v41_post_hashes.txt`. The only entries whose
hash changed are the ones listed above; every other pre-existing modified/untracked file is byte-identical
(including `firmware_4/VERSION.md`, `proto.c`, `store.c`, `nand.c`, `config.c`, `usb.c`, `uart.c`, `main.c`,
`build.ps1`, `tools/*`, `out/lcdnode-full-v4.0*.bin`, `out/*diag*.bin`, `work/v36/*.md` of the earlier
sessions). A line-by-line `git status --short` comparison before/after shows only the two new v4.1 images plus
the two regenerated `tests/out/proto_ping_test.*` files. No file was deleted, renamed or overwritten other than
the ones listed. No `git reset/checkout/restore/clean/stash/add/rebase` was used.

**Scope confirmation by diff inspection:**

* `proto.c` (PING handler, `send_frame`, `PROTO_OnFrame`, session, `s_gapGate`): not in the changed list;
* `ican.c` beyond `fifo_drain()`: not touched (statics, `ICAN_Init`, `ICAN_Send`, `ican_tx`, `ICAN_Service`,
  `USB_LP_CAN1_RX0_IRQHandler` all unchanged — the only hunk is inside `fifo_drain`);
* `ican_ring.c/.h`: untouched; `store.c`, `nand.c`, `config.c`: untouched; `usb.c`/`app.h` USB switch: untouched;
  `tools/*`, dongle firmware, host uploader: untouched; NVIC priorities/vector names: untouched; `RF0R` bit
  definitions: untouched.

## 13. Hardware confirmation

**No hardware was accessed.** No COM port was opened (COM4/COM5 were not touched), no TCP connection to
`192.168.1.52:8090`, no GUI server, no serial/USB/CAN device, no CAN frame sent, no dongle or STM32 reset or
power-cycle, no flash, no upload, no NAND access, no lift controller. The V4.1 image was **not flashed**.

## 14. Commit / push

**Nothing was committed or pushed.** HEAD is still `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` on
`fix/v36-nand-can-flow-control`, nothing is staged.

## 15. Remaining limitations and hardware validation still required

1. **The physical 0/2 PING behaviour is not claimed fixed.** This task removed a confirmed source defect and
   proved the software invariant; whether the bench's 0/2 PING answers disappear is a hardware question. The
   earlier duplicate-dispatch audit's open item (C8, an unidentified per-frame toggle) is untouched by this
   change.
2. **Snapshot >= 2 is unverified on the silicon and carries a model-level hazard** (§7 S6). On this bench
   `FMP0` at drain entry was always 0 or 1 (diag4 `fmpi=1`; diag6 `drmax=1` over ~200 000 frames), so the
   snapshot loop's multi-message path never ran on hardware. For 2-3 pending messages the second iteration
   copies the output mailbox immediately after the previous `RFOM0` write; whether the hardware has advanced the
   mailbox by then depends on the undocumented release latency. diag4 shows the release is *not* complete at the
   next `RF0R` read (the FMP0 re-read was stale in 418 of 835 drains), so the timing is borderline. If the
   mailbox is stale there, the model's `releaseDelay=1` case says: **one message duplicated, one discarded** -
   i.e. worse than the old loop, which in that parameterisation loses nothing but duplicates one message.
   Suggested hardware check (next authorised session):
   * send two frames back-to-back (or three) at 500 kbit/s so that `FMP0 >= 2` at entry, and watch the DIAG
     counters `drni/drmax/drulti/rx` plus the `[RX]` records: with the snapshot loop expect `drmax=2/3` and
     `rx == drni`;
   * or measure the release latency directly: after `RF0R |= RFOM0`, read `RF0R` (and the mailbox) in a tight
     loop and count how many reads still see `RFOM0 == 1` / the old `FMP0`;
   * if the mailbox is stale when `FMP0 == 2/3`, the follow-up (not done here, out of scope) is to wait for the
     documented `RFOM0 == 0` before the next mailbox copy, or to drain one message per operation.
3. **The main-loop/ISR interplay is modelled as steps, not executed on the core.** NVIC/TIM2/USB vector sharing
   and the real PRIMASK behaviour are unchanged by this edit but were not exercised on silicon in this session.
4. **No host/USB configuration change**: `ENABLE_MINI_USB=1` builds were not rebuilt or checked; the V4.1 code
   path is shared (`fifo_drain` is the same function in both), but only the production (USB-off) image was
   built here.
5. **`firmware_4/VERSION.md` was not updated** (kept out to hold the change set minimal); `IDENT d3` is now
   `0x01` and the doctor answer `04 01`, which tools printing the version byte will show.
6. **First-build merge hiccup** (§9): the merge tool ran fine on re-run and manually with identical output; the
   cause of the first failure was not investigated (not reproducible).
7. **Evidence documents were not edited**: `FIFO0_SNAPSHOT_DRAIN_FIX_REPORT.md` is new; the earlier
   `CAN_NAND_TIMING_AND_SYNC_AUDIT.md` was left as written.

### Evidence files (scratch, outside the repo)

`C:\Temp\v41_status_before.txt`, `v41_pre_hashes.txt`, `v41_post_hashes.txt`, `v41_diffstat_before.txt`,
`v41_before\` (pre-change `lcdnode.{bin,elf,hex}` + `out\` copy), `v41_model_step1.txt`,
`v41_model_before_fix.txt`, `v41_model_after_fix.txt`, `v41_ring_model.txt`, `v41_runtests.txt`, `v41_qemu.txt`,
`v41_dis_before.txt` / `_u8.txt`, `v41_dis_after.txt` / `_u8.txt`, `v41_build_stdout.txt`,
`v41_build_stdout2.txt`, `v41_merge_test.bin/.hex/.txt`.
