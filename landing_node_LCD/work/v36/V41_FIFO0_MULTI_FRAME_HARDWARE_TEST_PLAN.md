# V4.1 bxCAN FIFO0 multi-frame hardware test plan (preparation only; nothing executed)

**Purpose.** This is a plan for a future, separately authorised hardware experiment. It does **not** report a
test: no image was built, nothing was flashed, no port was opened, no CAN frame was sent, no node was reset.
It answers: *how can two or three distinguishable frames be placed in STM32F103 bxCAN FIFO0 before draining
begins, and how can we then prove whether each `RFOM0` release advances the output mailbox before the next
mailbox read?*

**Where the question stands** (`V41_BXCAN_RELEASE_SEMANTICS_INVESTIGATION.md`): `FMP0 = 1` is safe (documented
contract + measured on the identical snapshot loop as `diag6`, `drmax=1`, `drmulti=0`, `rx == drni` over
~205 000 frames). `FMP0 = 2` and `FMP0 = 3` are **UNPROVEN**: RM0008 Rev 21 documents the release only
causally ("the software has to release the output mailbox to access the next message", p.679) and gives no
latency; the only measurement (diag4) shows `FMP0` still stale ~3 instructions after the `RFOM0` write in
418/418 single-frame drains, and V4.1's second mailbox read happens ~2 instructions (~4-6 CPU cycles) after
the write.

**The hard part - stated up front.** The node's RX0 interrupt drains FIFO0 within a few microseconds of the
first frame. At 500 kbit/s a standard 11-bit data frame lasts ~222 µs (DLC 8) or ~94 µs (DLC 0) including the
3-bit intermission, so consecutive bus frames are two orders of magnitude further apart than the ISR needs.
Consequently **ordinary bus traffic cannot produce `FMP0 >= 2` at a drain entry** - the `diag6` capture shows
exactly that (`drmax = 1`, `drmulti = 0`, `fmpi = 1` over the whole ~205 000-frame upload). A deterministic test
therefore needs the drain to be held off while the frames accumulate. This plan specifies a **diagnostic-only
hold-off hook** (§3.5) - compiled out of every production build, no change to `fifo_drain()` - as the
recommended mechanism, and documents what the unmodified firmware can and cannot do without it (§3.4).

**What this task did:** read the repository, the diagnostic instrumentation, the existing images and capture
scripts, and wrote this document. Nothing else (§13).

---

## 1. Repository and firmware identity (recorded before writing this plan)

| item | value |
|---|---|
| repository root | `D:/Projects/Autinor` (`landing_node_LCD` is a subdirectory) |
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` |
| `git status --short` | 116 lines, saved to `C:\Temp\mp41_status_before.txt`; the 115 entries of the V4.1 task's state plus `?? work/v36/V41_BXCAN_RELEASE_SEMANTICS_INVESTIGATION.md` |
| firmware | `landing_node_LCD/firmware_4`, version V4.1 (`app.h`: `APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 1` -> IDENT `d3 = 0x01`) |
| target device | STM32F103R8T6 (medium-density STM32F103x8), CAN1 remapped to PB8 (RX) / PB9 (TX), transceiver via `U7` (docs/lcd-node-firmware.md:16, docs/lcd-node-flashing.md:32) |
| V4.1 source identity | `app/ican.c` 61 492 B SHA-256 `D57F750566C38CDFE370774FC6255F0EC44AF6CD822AE89DBDB3812C8A43EBB5`; `app/app.h` 94 454 B `127F1A2A3A074F990AAE1FDC7B09F4ECDF826EA004372E4280350DEC067DEA0A`; `tests/model/bxcan_fifo0_model.js` 31 274 B `6B00231B977CF3ACAD6E40B3AB08CABD63B5A39877B9C7B78732FF12A949E320` |
| V4.1 production binaries | `app/out/lcdnode.bin` 43 156 B `12FEAECC…601DC026`; `app/out/lcdnode.elf` 565 424 B `01D26C8F…65145C`; `out/lcdnode-full-v4.1.bin` 51 348 B `88B56997E9FC5B058688E70E653123321DAD70D105F33F75A1FA1B9851388969`; `out/lcdnode-full-v4.1.hex` 126 252 B `68700A08…D93605FE` |
| V4.1 production build defines | `out/build.txt`: `CAN_RATE_KBPS=500` and `ENABLE_MINI_USB=0` only (no `DIAG_TRACE`) |
| V4.1 `fifo_drain()` | `app/ican.c:484-591`; snapshot `:518`; loop `:520-579`; release `:578`; disassembly `0x08008fb8-0x0800902c` (production ELF) |

### 1.1 Existing diagnostic images (in the tree; **not** built from the current source)

| image | size | SHA-256 | build defines (recorded build logs) |
|---|---:|---|---|
| `firmware_4/out/lcdnode-full-v4.0-diag-500k.bin` | 62 572 | `CDEDF8EA427BB5814567EE3BBB5F47D13E88BBA5A164D71EBA1F06F87AB67023` | V4.0 tree, `DIAG_TRACE=1` |
| `firmware_4/out/lcdnode-full-v4.0-diag2-500k.bin` | 62 548 | `1D9C9DDED877DD3B39D9D72F79529AEECA5737B3E50B96B8B699C4DA1BD928E2` | V4.0 tree, `DIAG_TRACE=1` + counter set |
| `firmware_4/out/lcdnode-full-v4.0-diag3-500k.bin` | 54 252 | `D82E9036E36E1E9A59C2920A3199D46848896813D5FF4FF1792D463AF1783B4C` | V4.0 tree, `DIAG_TRACE=1 CAN_RATE_KBPS=500` |
| `firmware_4/out/lcdnode-full-v4.0-diag4-500k.bin` | 54 568 | `8777A5585EEC6E7E93C944CAD9366976991B6A9EF35F8E40BF14BC032F14A0A5` | V4.0 tree, `DIAG_TRACE=1 CAN_RATE_KBPS=500`; **old loop** (the 418-copy run) |
| `firmware_4/out/lcdnode-full-v4.0-diag5-500k.bin` | 54 528 | `F771E3B43B3F6AEC3F925BD87DFDF01FB936A33AE56A6C9888FBFB02E1845518` | V4.0 tree, `DIAG_TRACE=1 CAN_DIAG_IRQ_ONLY=1 CAN_RATE_KBPS=500` |
| `firmware_4/out/lcdnode-full-v4.0-diag6-500k.bin` | 54 576 | `3899173A635930DB53F3C33F2A84A6399B83E11928EEF630B5EDF89C2AC6382A` | V4.0 tree, `DIAG_TRACE=1 CAN_DRAIN_SNAPSHOT=1 CAN_RATE_KBPS=500`; **the snapshot loop** (same algorithm V4.1 ships) |
| `work/v36/images/B-500k-diag-full.bin` | 61 604 | `C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905` | **V3.6-era**, built 2026-12-06 from a source snapshot not in git (`BXCAN_DIAGNOSTIC_EXPERIMENT_PREPARATION.md` §1.4) - **must not be reused** |
| `work/v36/images/A-100k-diag-full.bin` | 61 304 | (V3.6-era family, 100 kbit/s) | not applicable |

All carry `ENABLE_MINI_USB=0`. **Every one of them predates V4.1** (`CAN_DRAIN_SNAPSHOT` no longer exists in
the tree - V4.1 promoted that code unconditionally). None can serve as the official V4.1 experiment image;
`diag6` can only serve as a reference for the `FMP0 = 1` repeat.

---

## 2. Existing diagnostic instrumentation - audit

All of it is inside `#ifdef DIAG_TRACE` and is absent from the production image (`firmware_4/out/build.txt` has
no `DIAG_TRACE`). The receive interrupt never prints: records are copied into a 16-entry ring (`DIAG_QLEN 16`,
`ican.c:53`; `DiagRec` = 12 B, `:57-62`) and printed by the main loop through `ICAN_DiagDump()`
(`ican.c:109-204`, called from `PROTO_PollCan()`, `proto.c:1989-2001`). When the record ring is full the record
is dropped and counted (`s_dLost`, printed as `[DIAG] capture lost N record(s)`, `ican.c:150-157`).

### 2.1 Records and counters that exist today (source-verified in the current tree)

| thing | where | what it carries |
|---|---|---|
| `[RX] id=... dlc=... d=...` | `ican.c:542-549` (push), `:133-146` (print) | **one record per mailbox copy** taken in `fifo_drain()`: id, DLC, up to 8 data bytes. Pushed **only for id 0x2A0 or 0x7E0** (`ican.c:547`) |
| `[Q] FULL - dropped id=... b0=...` | `ican.c:564-572`, `:125-132` | the software ring refused a frame (`ican_ring_push()` result != OK) |
| `[DIAG] rx=... qfull=... qmax=... txok=... txfail=... ldata=... lctl=... over=... fovr=... txnom=... drni=... drnl=... fmpi=... fmpl=... drmax=... drmulti=...` | `ican.c:159-203` | printed **only when something was dumped** (a record or a capture loss, `:159`): `rx` = mailbox copies (`s_rxFrames`, `:545-546`); `qfull` = ring drops (`s_qDrops`); `qmax` = ring high-water (`s_qHigh`); `ldata/lctl/over` from `ICAN_RingStats()` (ring loss by class / overwrite); `fovr` = FIFO0 overrun events counted at drain entry (`s_fifoOverruns`, `:493-498`); `txnom` = TX-no-mailbox; `drni`/`drnl` = `fifo_drain()` entries from the ISR (`:640`) / from `ICAN_Service()` (`:697`); `fmpi`/`fmpl` = **the single last** `FMP0` sample at ISR entry (`:641`) / polling entry (`:698`); `drmax` = most copies in one `fifo_drain()` call (`:587-588`); `drmulti` = drains that copied `>= 2` (`:585-586`) |
| `[DISP] id=... dlc=... op=... st=... sid=... gen=... have=...` | `proto.c:1213-1235` | protocol-layer entry for 0x2A0/0x7E0 frames (after `ICAN_Pop`) |
| `[DISP] REJECTED_OPCODE op=.. (nak 1)` | `proto.c:1174-1178` | unknown opcode on 0x2A0 -> NAK |
| `[TX] queued id=... b0=...` / `[TX] DROP ...` | `ican.c` (`ican_tx`, ~`:899-906`) | node transmissions |
| `A5 <8 bytes>` | `proto.c:301-320` (`UART_FRAME_SYNC` 0xA5 + 8) | the **display-state mirror frame** (same "A5 protocol" as on USB): what the application decided to show, not a CAN record |
| console lines `can 7E0: identity round ...`, `can 0x7E0 [8] ... (not for this node)`, `can 010: ...` | `proto.c` `PROTO_OnFrame` | per-frame console trace from the main loop |

### 2.2 Instrumentation switches that already exist in the source

* `DIAG_TRACE` - enables all of the above.
* `CAN_DIAG_IRQ_ONLY` (`ican.c:699-705`) - bench switch: `ICAN_Service()` counts `drnl/fmpl` and returns
  **without** draining; the RX interrupt alone drains FIFO0. Still defined in the tree, off by default. It
  makes the caller of every drain unambiguous (ISR only) at the price of disabling the polling drainer - a
  diagnostic configuration, not production-like.
* (`CAN_DRAIN_SNAPSHOT` was removed by V4.1: the snapshot loop is now the only code.)

### 2.3 Audit of the observations the experiment needs

| # | observation needed | exists today? | detail / what would be new |
|---|---|---|---|
| 1 | `FMP0` at drain entry | **partly** | `fmpi`/`fmpl` hold only the **last** sample (one byte overwritten at every entry), not a per-drain history; `drmax`/`drmulti` give the per-drain count distribution. **New:** a per-drain record `[DRN]` with the snapshot value `k`, the copy count `n`, the caller `I`/`P` |
| 2 | `FMP0` immediately before each `RFOM0` | **no** | the snapshot is read once (`ican.c:518`); the release is a read-modify-write (`ldr r3,[r5,#12]; orr #32; str`, `0x08009020-0x0800902a`) whose `RF0R` value is discarded. **New:** capture `FMP0` (and `RFOM0`) from that read into `[REL]` |
| 3 | `RFOM0` state before/after each release | **no** | `RFOM0` is never read back anywhere in the firmware. **New:** `[REL]` record, DX-B build only (an extra read between the store and the next mailbox load changes production timing) |
| 4 | identifier and DLC copied from each mailbox | **yes** | `[RX]` record (`ican.c:547-548`) - for ids 0x2A0/0x7E0 only (`:547`); test frames must use one of those two ids |
| 5 | first and subsequent mailbox payloads | **yes** | `[RX] d=` bytes (same id limitation) |
| 6 | number of mailbox reads | **yes** | `rx` total; per drain `drmax`/`drmulti`; cross-checked by counting `[RX]` records |
| 7 | number of `RFOM0` release requests | **indirect** | one release per loop iteration by construction (`:578` is inside the loop) = number of copies; not an independent counter. **New:** release index in `[REL]` makes it explicit |
| 8 | number of drain-loop iterations | **yes** | `rx` per iteration; `drmax`/`drmulti` per drain |
| 9 | `FOVR0` state | **partly** | `fovr` counts FOVR0 events seen at drain entry (`:493-498`); the per-drain value is not recorded. **New:** `fovr=` field in `[DRN]` (and an optional read-only `FULL0` field for the pending_3 check) |
| 10 | ring overflow / drop counters | **yes** | `qfull`, `qmax`, `ldata`, `lctl`, `over`; `[Q] FULL` records. The per-copy `ican_ring_push()` result is not printed - **optional new field** |
| 11 | ISR vs polling drain caller | **aggregate only** | `drni`/`drnl` totals; records do not say which caller produced them. Either use `CAN_DIAG_IRQ_ONLY=1` (ISR-only by construction) or **new:** `ctx=I\|P` field in `[DRN]` |
| 12 | maximum release wait (if a bounded wait is tried later) | **no** | no wait exists; no cycle counter is used anywhere. **New (DX-B):** `RF0R` polled until `RFOM0 == 0`, with `polls` and a DWT `CYCCNT` delta per release |

**Summary:** 4, 5, 6, 8, 10 are already covered; 1, 9, 11 partially; 2, 3, 7, 12 need new instrumentation. None of
the new items exists in the tree today and none is added by this task. **The existing diagnostic images are not
compatible with the current source** (all predate V4.1, §1.1) - a new diagnostic build from the V4.1 tree would
be required (not built here).

---

## 3. Exact test setup

### 3.1 Bench (future, authorised run only)

| item | requirement |
|---|---|
| node | the LCD node, STM32F103R8T6, **electrically isolated** from any lift controller and from any vehicle wiring; its CAN pair is a closed bench segment |
| CAN pair | CANH/CANL twisted pair between the node's transceiver and the bench SLCAN bridge only; 120 Ω termination at **both** ends (the dongle carries **no** 120 Ω resistor - `docs/lcd-node-identity-milestone.md:134`); common ground between node PSU, bridge and (if used) a second node |
| second ACK source | needed only if the node transmits (the NAK alternative frame of §3.3, or the `K` self-test). One SLCAN bridge in normal mode ACKs; the **silent** primary frame needs no ACK |
| bit rate | 500 kbit/s on both ends: the diagnostic image is built `CAN_RATE_KBPS=500` (see the autobaud table in `ican.c` ~`:1118-1130`: 500k = prescaler 6, 9+1+2 tq); the bridge initialises with `S6` |
| SLCAN bridge | the ESP32 bridge (`firmware/can_dongle`, `slcan.c`), WiFi `192.168.1.52:8090` or USB COM4; **single SLCAN client**: no GUI, no other script, no uploader; respect the existing 6 s reconnect cooldown (`tools/lcd-can-v36-upload.js:138-168`); record the dongle banner/version and its `P` diagnostic line (`P<state><TEC><REC><arb_lost><bus_err><tx_failed 4><rx_missed 4><rx_overrun 4>`, docs/lcd-node-identity-milestone.md:122) in the raw log |
| node console | COM5 921600 8N1, one reader only (`work/v36/diag_ping_capture.ps1` or a successor); its raw byte copy is the evidence of record |
| quiescence | no other CAN traffic, no other UART/TCP client, no session/upload running (no TARGET/UID sequence), menu closed |
| power / reset | known state before each test; record how the node was reset and the boot banner (a previous watchdog reset shows as a `IWDG` flag in the boot line, `main.c:440-448`) |

### 3.2 Test frame format (distinguishable, side-effect free)

**Primary test frame `F(marker, batch, pos, testid)`** - 11-bit standard data frame, **ID 0x7E0** (`ID_DISC`,
`proto.h:61`), **DLC 8**:

| byte | value | purpose |
|---|---|---|
| d0 | `0x55` | not `'I'` (0x49), not `'N'` (0x4E) - neither discovery request nor "NODE ALIVE" answer |
| d1 | `0xA1` / `0xB2` / `0xC3` | **frame marker** A / B / C |
| d2 | `0x02 * batch` (bit 0 = **0**) | batch number; bit 0 = 0 keeps `(data[2] & 0x01)` false |
| d3 | `0x00` | reserved |
| d4 | `0x10 + pos` (0x10 = A, 0x11 = B, 0x12 = C) | position inside the batch |
| d5 | test id | `0x01`..`0x05` for T1..T5 |
| d6 | `0x00` | reserved |
| d7 | XOR of d0..d6 | integrity check |

Why `0x7E0`: the DIAG `[RX]` record is pushed only for 0x2A0/0x7E0 (`ican.c:547`), and (see §3.3) this frame
provokes **no** node action at all.

### 3.3 What the firmware does with it (source-verified; no side effects)

`PROTO_OnFrame()` (`proto.c:1204-1484`), in order: `g_canFrames++`, `s_canLastMs`, `s_canSeen` (`:1209-1211`);
`[DISP]` trace (`:1213-1235`); `id == ID_DISC && dlc == 8 && data[0] == 'I'` -> **false**; `id == 0x7E0 &&
dlc == 8 && data[0] != 0x4E && (data[2] & 0x01)` -> **false**; `id == ID_UP` -> no; `id == 0x010` -> no;
`0x02C/0x02D`, `0x2A2` -> no; falls through to the "not for this node" console trace and returns 0.
So: **no TX, no NAK, no NAND, no session, no display change, no flash write**. It still gets a `[RX]` record
(mailbox copy) and a `[DISP]` line.

*Alternative (only if the maintenance id 0x2A0 must be exercised):* **0x2A0, DLC 8, d0 = 0xEE** (an opcode
outside the `handle_frame()` switch, `proto.c:445-1180`) -> `default:` -> `ack(1, 1)` (`proto.c:1172-1179`):
one **NAK TX** on 0x2A1 per frame plus `[DISP] REJECTED_OPCODE op=0xEE`; markers in d1..d7. No
NAND/session/display either, but it adds a TX per frame (needs the bus ACKed, uses TX mailbox 0, `[TX] queued`).
Keep it as a secondary variant.

### 3.4 How to get two or three frames queued before the drain runs

The bus alone cannot do it (§ "hard part"): the ISR drains each frame in a few µs while frames are >= 94 µs
apart. The candidates:

| method | deterministic? | firmware change? | `FMP0` at entry | verdict |
|---|---|---|---|---|
| **M0** frames back-to-back on the bus, no hold-off | no | none | 1 (measured: `diag6` `drmax=1` over ~205 000 frames) | only as the control run in T5 |
| **M1** diagnostic-only hold-off hook (§3.5): mask IRQs, wait for `FMP0 == k`, unmask -> the pending RX0 IRQ runs the production `fifo_drain()` with snapshot `k` | **yes** | **diagnostic build only** (compiled under `DIAG_TRACE`, absent from production) | k (2 or 3) | **recommended** |
| **M2** race an existing IRQ-off flash-programming window (`cfg_write_new`/`cfg_write_gen`, `config.c:237-252`, `:283-324`: two 16-bit flash programs with `__disable_irq()`) | no - the window is shorter than two frames and host alignment is ms-jittered | none | 2 (rare) | not recommended |
| **M3** race the `CFG_Save()` page-erase window (`config.c:363-372`; one 1 KB page = 256 slots, `CFG_WORDS`, erased when full; the audit's F3 gives 20-40 ms with IRQs off) | no - FIFO fills to 3 **and** `FOVR0` is set (RFLM=0: the latest messages are kept, RM0008 p.664) | none | 3 + FOVR0 = 1 | separate "overrun" variant only; cannot meet the clean T3 criteria |
| **M4** an external CAN generator / second node with precise spacing | does not change the node's own service latency | none | 1 | not a solution for T2/T3; useful only as a precise sender / ACK source |

**Existing firmware-side injection path:** there is **none** for FIFO0 multi-frame. The console `N`/`A`
commands call `PROTO_OnFrame(0x010, ...)` directly and bypass CAN and FIFO0 entirely (`proto.c:1557-1593`).
The console `K` self-test (`proto.c:1740-1830`, `ICAN_LoopbackTest` `ican.c:1034-1106`) puts the cell in
SILM+LBKM and loops **one** 0x010 frame to itself (and re-tunes the cell afterwards) - one frame, a different
CAN mode, not usable for a deterministic k-frame queue. So the unmodified production firmware cannot establish
`FMP0 >= 2` on demand; the deterministic path needs the hold-off hook (M1); the only hardware-side alternative
would be a trigger source able to stretch the node's service time, which does not exist.

*Lead worth noting (not evidence):* the derived diag4 extract contains one drain interval whose two copies had
different payloads (`C:\Temp\up2_rxhead.txt`, records at 40404 ms: `0xC…` then `0xB…`; counters `rx +2`,
`drmulti +1`). That is consistent with a natural `FMP0 = 2` drain (most plausibly during one of the existing
IRQ-off flash windows of a session open), but the raw capture is gone and the counters cannot prove it.

### 3.5 The hold-off hook (design only - **not implemented here; needs a separately authorised build**)

A diagnostic-only console command (letter to be chosen in the implementing task after checking the existing
console command letters in `proto.c` ~`:1520-1845`: `U L T S N A F R Z Q B J K ...`). Requirements:

1. **Compiled only under `DIAG_TRACE`** (optionally gated again by its own define, e.g. `CAN_DIAG_HOLD=1`).
   Nothing in the production build changes - the production image is built without `DIAG_TRACE`
   (`firmware_4/out/build.txt`).
2. **Does not touch `fifo_drain()`** and does not clear `FMPIE0`. It uses the existing PRIMASK helpers
   (`ican_irq_save()` / `ican_irq_restore()`, `ican.c:659-671`) so the masking is exactly the pattern the
   firmware already uses.
3. Sequence in the console handler (main-loop context):
   * print `[ARM] k=<k>` and let it leave the UART;
   * `primask = ican_irq_save();` (`mrs` + `cpsid i`);
   * spin reading `CAN1->RF0R & 3` until `>= k`, feeding `IWDG->KR = 0xAAAA` inside the loop;
   * **guard:** the spin must be bounded by a loop counter or a DWT cycle count, **not** by `msTimer` - SysTick
     is masked, so `msTimer` does not advance while PRIMASK = 1;
   * record the observed `FMP0` value and the guard count as a `[ARM]` record (in the DIAG ring, printed in
     order with the `[RX]`/`[DRN]` records);
   * `ican_irq_restore(primask);` - the pending RX0 interrupt fires here and runs the **unchanged production
     `fifo_drain()`** with `FMP0 = k` at its snapshot read.
4. On guard expiry: print `[ARM] timeout` and restore PRIMASK without having drained; the test attempt is
   inconclusive, not passed.
5. Interrupts are masked for the host's reaction time (the host sends k frames after seeing `[ARM] k=..`, a few
   ms over the serial/USB path + WiFi); the hook must therefore stay inside the 1 s IWDG period (it feeds the
   watchdog) and should have a hard guard of at most a few hundred ms of loop time. Every other main-loop job is
   delayed by that amount - acceptable for a diagnostic run, never for production.
6. Files touched by the implementing task: `app/ican.c` (a new `#ifdef DIAG_TRACE` function + record kind) and
   `app/proto.c` (one console letter). No other code; no change to `fifo_drain()`, the ISR, `ICAN_Service()`
   or the CAN configuration.

---

## 4. Test procedures T1-T5

### 4.0 Common procedure (every test)

1. **Preconditions:** §3.1 bench; node freshly reset; console capture running (`raw_com5.bin`); dongle link
   open, `S6`, `O`; record the dongle `P` line and node boot banner; nothing else on the bus or on COM5.
2. **Baseline snapshot:** read the `[DIAG]` counters before the test (send one harmless frame, e.g. one `PING`,
   or read the last `[DIAG]` line) and record `rx, drni, drnl, drmax, drmulti, fovr, qfull, qmax, ldata, lctl,
   over` as the baseline. The counters are 16-bit and wrap; the analysis uses deltas.
3. **Queue depth:** console command (hook) `[ARM] k=<k>` (k = 1, 2 or 3 as required) -> wait for the `[ARM]`
   line -> send the frames with the next step's pattern.
4. **Send:** host SLCAN lines of exactly 21 characters, `t7E08` + 16 hex digits (the format
   `tools/uid-core.js:102-109` `slcanLine()` builds and asserts; docs: a BEL means the dongle rejected the
   transmit and must be recorded, not ignored). The send order and gaps are per test.
5. **Settle:** >= 100 ms so the main loop dumps the records (`ICAN_DiagDump()` runs at the top of
   `PROTO_PollCan()`, `proto.c:1989-2001`).
6. **Stop capture, hash, archive** (§7). Never overwrite an earlier capture.
7. **Analyse** with the expected/actual table of the test. Record the result as PASS / FAIL / INCONCLUSIVE
   using the criteria of §10 only.

Expected console shape for one arm + k frames (all lines in the order printed; the `[RX]` and `[DRN]` records
appear at the next dump pass):

```
[ARM] k=2 ...
[RX] id=0x70xE0 dlc=8 d=0x55 0xA1 ...
[RX] id=0x70xE0 dlc=8 d=0x55 0xB2 ...
[DRN] k=2 n=2 ctx=I fovr=0 ...
[DISP] id=0x70xE0 dlc=8 op=0x55 ...      (twice, main loop)
can 0x7E0 [8] ... (not for this node)    (twice, main loop)
[DIAG] rx=.. drni=.. drmax=2 drmulti=..
```

### 4.1 T1 - single frame

| item | value |
|---|---|
| initial conditions | after reset; `FMP0 = 0`; baseline counters recorded |
| queue depth | arm k=1; send `F(0xA1, batch, 0, 0x01)` |
| how the frame is queued before the drain | the hook holds PRIMASK until `FMP0 == 1`, then restores -> the pending RX0 IRQ is taken with `FMP0 = 1` |
| expected `FMP0` transitions | 0 -> 1 (stored); snapshot read at drain entry = 1; after the release request the hardware decrements it -> 0 |
| expected mailbox ids / payloads | exactly one mailbox read: id 0x7E0, DLC 8, `55 A1 <batch*2> 00 10 01 00 <xor>` |
| expected release count | 1 |
| expected counters | `rx +1`, `drni +1` (one ISR entry), `drmax` unchanged at 1, `drmulti +0`, `fovr +0`, `qfull +0`, `qmax` unchanged, `ldata/lctl/over +0` |
| pass criteria | exactly one `[RX]` with the sent payload; release count = 1; no duplicate; no FOVR; no ring loss |
| fail | two `[RX]` records (duplicate) or none (lost) or a release without copy |
| evidence | `raw_com5.bin`, `timeline.csv`, `raw_dongle.txt` (the sent 21-char line), `meta.txt` |

### 4.2 T2 - two frames queued

| item | value |
|---|---|
| initial conditions | after reset; `FMP0 = 0` |
| queue depth | arm k=2; send `F(A1…)` then `F(B2…)` (order matters; gap not critical - the hook waits for `FMP0 == 2`) |
| how the frames are queued before the drain | PRIMASK held until `FMP0 == 2`; then the RX0 IRQ runs `fifo_drain()` with snapshot = 2 |
| expected `FMP0` transitions | 0 -> 1 -> 2 (while masked); snapshot = 2; release #1 -> decrement 2 -> 1; release #2 -> 1 -> 0 |
| expected mailbox ids / payloads | copy #1 = `55 A1 …`, copy #2 = `55 B2 …` - each exactly once, in this order |
| expected release count | 2 (one per copy) |
| expected counters | `rx +2`, `drni +1`, `drmax = 2` **and** `drmulti +1`, `fovr +0`, `qfull +0`, `qmax` unchanged, `ldata/lctl/over +0` |
| pass criteria | `[RX]` = [A, B] exactly; releases = 2; `drmax = 2`, `drmulti +1` (proves the loop ran twice in one drain); no FOVR; no ring loss |
| fail (duplicate) | `[RX]` = [A, A] -> the second mailbox read returned the first message |
| fail (lost) | `[RX]` = [A] with `drmax = 2`, or [A, A] and no B (`rx +2`, but B's release discarded it) |
| evidence | as T1 + the explicit `[DRN] k=2` record (new instrumentation) |

### 4.3 T3 - three frames queued

| item | value |
|---|---|
| initial conditions | after reset; `FMP0 = 0` |
| queue depth | arm k=3; send `F(A1…)`, `F(B2…)`, `F(C3…)` in order |
| how the frames are queued before the drain | PRIMASK held until `FMP0 == 3` (optionally cross-check `FULL0 = 1`: RM0008 p.679 "set by hardware when three messages are stored") |
| expected `FMP0` transitions | 0 -> 1 -> 2 -> 3; snapshot = 3; releases decrement 3 -> 2 -> 1 -> 0 |
| expected mailbox ids / payloads | copies #1..3 = A, B, C, each exactly once, in order |
| expected release count | 3 |
| expected counters | `rx +3`, `drni +1`, `drmax = 3`, `drmulti +1`, `fovr +0`, `qfull +0`, `ldata/lctl/over +0` |
| pass criteria | `[RX]` = [A, B, C] exactly; releases = 3; `drmax = 3`; `FOVR0` clear; no ring loss |
| fail | any duplicate (A,A,…), any missing marker, any out-of-order copy, a release that discards an uncopied frame |
| evidence | as T2 with `k=3` |

*Note on `FULL0`:* RM0008 p.679 says `FULL0` is "set by hardware when three messages are stored" and "cleared by
software". Reading it in the `[DRN]` record is a read-only observation; do not write it in the drain loop.

### 4.4 T4 - new arrival during the drain

**Honest limitation first:** the release window is microseconds wide (the V4.1 sequence `str RF0R` -> `b` ->
`cbnz` -> mailbox load is ~2 instructions, and a whole drain is a few µs). Neither the SLCAN/TCP path nor the
UART can time a frame to land inside it (host jitter is ms). A *timed* T4 therefore cannot be executed with
the present tooling - only a variant that tests the same property at the edges of the drain.

**T4a - a frame still on the wire when the snapshot drain runs (deterministic).**

| item | value |
|---|---|
| queue depth | arm k=2; send A, B, C **back-to-back** (SLCAN lines in one write, no deliberate gap) |
| what happens | the hook releases PRIMASK the instant `FMP0 == 2`, i.e. right after B was stored. C is still being received: after B's 3-bit intermission (~6 µs) C needs ~222 µs on the wire, while the drain (snapshot 2: copy A, release; copy B, release) takes a few µs. **C's arrival to the FIFO happens after the drain has finished** |
| expected `FMP0` transitions | 0 -> 1 -> 2 (snapshot 2) -> 0; then C arrives -> 1 -> new ISR entry -> 0 |
| expected mailbox ids / payloads | drain #1: A, B (in order, once each); drain #2: C alone |
| expected release count | 3 in total (2 in drain #1, 1 in drain #2) |
| expected counters | `rx +3`, `drni +2` (two ISR entries), `drmax = 2` (never 3), `drmulti +1` (only drain #1 is multi), `fovr +0`, `qfull +0` |
| pass criteria | the three records appear once each in order A,B,C; drain #1 copies exactly the snapshot count; C is *not* consumed by drain #1; no FOVR; no ring loss |
| what it does not prove | whether a frame stored *during* the release processing changes the mailbox/FMP0 seen by the immediately following read - that is what T2/T3 and §5 address |
| evidence | as T2, plus the two `[DRN]` records (`k=2 n=2` then `k=1 n=1`) and the dongle raw showing three transmitted lines |

**T4b - a frame arriving inside the release window (NOT executable as specified).** Needs a frame source that
starts a frame within ~1 µs of a hardware event: (i) a diagnostic-only GPIO strobe around the `RFOM0` write
(`#ifdef DIAG_TRACE`), and (ii) a second CAN node / generator that triggers on that edge. Neither exists today.
Without them the classification is **INCONCLUSIVE by construction** - record the limitation, do not report a pass.

### 4.5 T5 - repeated multi-frame traffic

| item | value |
|---|---|
| goal | the same behaviour across many batches, and the counters (FOVR0, ring) stay clean |
| procedure | 20 x (arm k=2 + send A,B, batch 0..19) and 20 x (arm k=3 + send A,B,C, batch 20..39), unique batch numbers and test-id fields; >= 50-100 ms between batches (the 16-entry record ring must be dumped each pass; watch `[DIAG] capture lost`) |
| expected | every batch: exactly k `[RX]` records in order with the right marker/batch/pos/xor; total releases = total frames = 20*2 + 20*3 = 100; `drmax = 3`; `drmulti +40`; `rx +100`; `drni +40` (one ISR entry per batch; more if the stale-request spurious entry appears - report the difference); `fovr = 0`; `qfull = 0`; `ldata = lctl = over = 0`; `[DIAG] capture lost` never printed |
| pass criteria | all of the above, and the host-side transmitted list equals the received (`[RX]`) list exactly, in order per batch |
| control run | the same host script with the hook **not** armed (M0): expect `drmax = 1`, `drmulti = 0`, `rx` = number of frames sent, one ISR entry per frame - reproduces the `diag6` result on the new image |
| fail | any duplicate, any missing/unordered frame, any FOVR increment, any ring loss, any `capture lost` that makes a batch unverifiable (that batch is then INCONCLUSIVE) |
| evidence | one raw capture per repetition set (or one continuous capture with a host-written marker per batch, §7), the transmitted list, the SHA-256 of each raw file |

---

## 5. The RFOM0 completion experiment (design only; **no wait implemented**)

Purpose: establish whether waiting for `RFOM0 == 0` after the release write is a usable completion indicator,
and how long the release takes. This is a **separate diagnostic build (DX-B)** and must not be confused with the
production-timing build (DX-A): any read between the `RFOM0` store and the next mailbox load changes the very
interval the V4.1 question is about.

### 5.1 Sequence per release (DX-B, inside the DIAG-only instrumentation)

1. **Before the release request:** `r0 = CAN1->RF0R` -> record `FMP0 = r0 & 3`, `RFOM0 = (r0 >> 5) & 1`,
   `FULL0`, `FOVR0`.
2. **The release request:** exactly the production RMW write of `RFOM0` (`ican.c:578`, `ldr; orr #0x20; str`).
3. **Immediately after:** `r1 = CAN1->RF0R` -> record `RFOM0` (bit 5) and `FMP0`. `RFOM0 == 0` here would mean
   the release completed within the ~2 instructions between the store and this load; `RFOM0 == 1` means it is
   in flight.
4. **Polling until hardware clear (bounded):**
   `do { r = CAN1->RF0R; n++; } while ((r & RFOM0) && n < GUARD);`
   one APB read of `RF0R` per iteration; record `n` and the final `r`.
5. **Measurement:** `t0 = DWT->CYCCNT` before step 2, `t1 = DWT->CYCCNT` after the poll ends; record
   `dt = t1 - t0` in CPU cycles plus `polls = n`. DWT needs `CoreDebug->DEMCR |= TRCENA; DWT->CYCCNT = 0;
   DWT->CTRL |= 1;` (Cortex-M3 DWT is present on STM32F103; diagnostic only). **Fallback if DWT is unavailable:**
   report only `polls`, with one iteration measured from disassembly (ldr + ands + branch, order of 5-8 cycles
   at 72 MHz - an estimate, not a claim). A GPIO toggle + scope is the independent alternative (needs a
   diagnostic `#ifdef` and test equipment; outside this plan).
6. **Gate for the next mailbox read:** the drain reads the mailbox again **only if** `RFOM0 == 0` was observed;
   otherwise it stops (it does not read the mailbox).
7. **Record:** one `[REL]` record per release (§7.3).

### 5.2 Required parameters and policies

| item | plan |
|---|---|
| polling strategy for observing hardware clear | the single-read loop of 5.1 step 4; no masking inside the drain; no software delay (`nop` loops are not a documented mechanism and are not proposed) |
| timestamp / cycle-count method | DWT `CYCCNT` delta (core clock, `g_core_hz`, 72 MHz); fallback `polls`; the COM5 console timestamp **cannot** be used (ms-resolution, host-side - `BXCAN_DIAGNOSTIC_EXPERIMENT_PREPARATION.md` §3) |
| maximum observed completion time | reported as max over all `[REL]` records of a run, in cycles and µs (`cycles / 72`), with min/median/max and the `polls` range |
| timeout policy to be evaluated later | **no value fixed here.** Derivation rule after the measurement: `GUARD = ceil(margin * max_observed_polls)` (or DWT cycles), margin chosen in the implementing task (suggest 4-10x); the number is a **proposed engineering parameter, not a hardware guarantee** - RM0008 specifies no bound |
| behaviour if `RFOM0` never clears | stop at the guard; **do not read the mailbox**; count `s_rfomTo++`; emit `[REL] … to=1` and a console line `[DIAG] rfomto=<n>`; the frame already copied is in the ring (not lost); the FIFO still reports `FMP0 != 0`, so the level request keeps firing and the ISR re-enters into the same state; the run is FAIL/INCONCLUSIVE and must not be silently retried. Hazard to state: a retry of the release with a still-stale mailbox would re-copy the same message - the flags must make that visible |
| how the next mailbox read is prevented until completion | the drain loop reads `RF0R` after the release and `if (RFOM0 != 0) break;` before the next mailbox read (DX-B only) |
| how a timeout is reported without silently losing a frame | counters + `[REL] to=1` + console line; the copied frame is already in the ring; the remaining message stays visible as `FMP0 != 0`; any test with `rfomto > 0` is INCONCLUSIVE at best |
| ISR latency of polling | one extra `RF0R` read: ~2-4 CPU cycles + APB (~0.1-0.2 µs); a bounded poll of `n` iterations ≈ `n` x ~0.15-0.2 µs at 72 MHz. Tens of iterations are negligible against the 222 µs frame time at 500 kbit/s. **An unbounded poll inside the ISR is unacceptable**: the main loop feeds the 1 s IWDG (`main.c:172-176`, `:521`), so a stuck ISR gives a watchdog reset |
| one mailbox per drain operation | assessed as the safer alternative: the next mailbox read is separated from the release by the interrupt exit + re-entry (~15-30 cycles) and is always preceded by an `FMP0` read; the next drain is reliably triggered because `FMP0 != 0` keeps the RX0 request asserted (RM0008 p.664/673/682) and `ICAN_Service()` drains one per pass. Caveat: still time-based (a re-entry could again read a stale `FMP0`) - not a documented guarantee either; needs no polling and shortens the ISR |

---

## 6. Required register and mailbox observations

| register / field | when | why | today | new |
|---|---|---|---|---|
| `CAN1->RF0R.FMP0[1:0]` | at drain entry (the snapshot), before every release, after every release (DX-B), in the `[ARM]` hook, in the `[DRN]` end-of-drain record | the pending count and its progression (0->1->2->3 and back) | snapshot read exists (`ican.c:518`), not recorded per drain; `fmpi`/`fmpl` are last-value only | `[DRN] k=…`, `[REL] fmp_pre=…`, `[REL] fmp_post=…` |
| `CAN1->RF0R.RFOM0` | before the release, immediately after the write, during the poll, before the next mailbox read (DX-B) | the documented completion flag (RM0008 p.679) | never read | `[REL] rfom_pre=… rfom_post=…` |
| `CAN1->RF0R.FULL0` | at drain entry (optional) | "set by hardware when three messages are stored" (p.679) - cross-check for `FMP0 = 3` | never read | optional field in `[DRN]` (read only - RM says it is cleared by software) |
| `CAN1->RF0R.FOVR0` | at drain entry (already checked and counted, `ican.c:493-498`) | no overrun allowed in a pass | counted in `fovr` | field in `[DRN]` |
| `sFIFOMailBox[0].RIR / RDTR / RDLR / RDHR` | every mailbox read | identity of the copied message: id = RIR[31:21], DLC = RDTR[3:0], data = RDLR/RDHR | recorded in `[RX]` (id/dlc/data) | (unchanged) |
| `RDTR.FMI` (bits 15:8), `RDTR.TIME` (bits 31:16) | optional | filter match index / timestamp. Note: ES096 Rev 15 §2.11.1 says time-triggered mode is not supported and **timestamp values are not available** - do not expect a usable TIME | not recorded | optional |
| `CAN1->ESR` (REC, TEC, LEC, BOFF/EPVF/EWGF) | before and after each test (the `K` line 1, `proto.c:1755-1763`) | a bus/CRC/ACK error would invalidate a run | console `K` | (unchanged) |
| `CAN1->TSR` | only for the `0x2A0/0xEE` variant (NAK TX) | TX mailbox availability/errors | `[TX] queued` / `[TX] DROP` | (unchanged) |
| ring counters `qfull, qmax, ldata, lctl, over` + `fovr, txnom` | every `[DIAG]` line | software overflow / hardware overrun | `ICAN_DiagDump()` | (unchanged) |
| `ican_ring_push()` result per copy | optional | OK / DROPPED / OVERWROTE per copy (today only aggregate + `[Q] FULL`) | not printed | optional field in the copy record |

Nothing above may be **written** by the diagnostics except the existing production behaviour (the RMW release of
`RFOM0`, the FOVR0 clear-and-count, the existing ring pushes).

---

## 7. Capture format and evidence rules

### 7.1 Node console (evidence of record)

* Raw bytes: `raw_com5.bin` (the full USART1 stream, as `work/v36/diag_ping_capture.ps1` writes it) - or the
  `com5_*.txt` text form written by `C:\Temp\com5_up.ps1` (lines prefixed `{ms} ms  TXT [...]`). Prefer the raw byte
  copy; keep both if both are taken.
* Console lines as they already print: `[RX]`, `[Q] FULL`, `[DISP]`, `[TX] queued`/`[TX] DROP`, `[DIAG] ...`,
  `[DIAG] capture lost N record(s)`, plain lines `can 0x7E0 [8] … (not for this node)`, `can 7E0: …`,
  `can: rec=… tec=… lec=…`; plus the new `[DRN]`, `[REL]`, `[ARM]` (§7.3).
* **Host timestamps are not node timestamps:** a line is stamped when the host reads it from COM5 (ms resolution,
  after UART buffering + USB-serial + OS); the event happened earlier, in the ISR/main loop. Line order within a
  dump pass reflects the dump order (`[RX]`/`[DRN]` dumped at the top of `PROTO_PollCan()`, `proto.c:1989-2001`;
  `[DISP]`/`[TX]` follow during the pop loop).

### 7.2 Host-side CAN log (separate file)

* The SLCAN conversation verbatim: `raw_dongle.txt` (what the bridge answered, including `\r` acknowledgements,
  `BEL` refusals, `P…` diagnostic lines, status lines) and `timeline.csv` (each transmitted line with a host
  timestamp, each received frame).
* The **transmitted frame list** (the 21-character SLCAN lines actually written) is the reference for "what was
  sent". A BEL is data (the dongle refused the transmit) and must be recorded, not ignored.
* Keep node console and host CAN log as **separate files**; never merge them.

### 7.3 New record lines (to be added by the separately authorised diagnostic build; formats proposed here)

```
[ARM] k=<1..3> fmp=<0..3> guard=<n> ok=<0|1>          console text, from the console handler
[DRN] k=<snapshot> n=<copies> ctx=<I|P> fovr=<0|1> full=<0|1> fmp_end=<0..3>
[REL] i=<release index in this drain> fmp_pre=<0..3> rfom_pre=<0|1> rfom_post=<0|1> polls=<n> dt=<cycles> to=<0|1>
```

* All three go through the existing 16-entry DIAG record ring (`DiagRec` is 12 bytes: `id`, `kind`, `dlc`,
  `data[8]`; two new `kind` values are enough) and are printed by `ICAN_DiagDump()` - **never from the ISR**.
* Placement rule: a `[DRN]`/`[REL]` record is pushed **before** the `RFOM0` store (as the existing `[RX]` record
  is, `ican.c:542-548`) so that in DX-A the `RFOM0` store -> next mailbox load distance is unchanged. In DX-B the
  timeline is deliberately different (the read-back sits between store and next load); label every DX-B capture.
* Field values are the **ISR-time** register values (a copy of what the code read), not re-reads.

### 7.4 The layers, never conflated

| layer | evidence | note |
|---|---|---|
| host transmitted frames | host SLCAN TX lines / `timeline.csv` | what the bridge was asked to send |
| physical CAN frames on the pair | dongle echo / `P` counters | on the node side the only evidence is the mailbox read itself |
| hardware mailbox reads | `[RX]` (one per copy) + `[DRN]`/`[REL]` | a copy is one mailbox read; a drain is one `[DRN]` |
| software ring pushes | push result (new) / `[Q] FULL` / `qfull`, `qmax`, `ldata`, `lctl`, `over` | after the copy, same loop iteration |
| protocol dispatch / application response | `[DISP]`, `[TX] queued`/`[TX] DROP`, `can …` lines | the main loop, after `ICAN_Pop()` |
| display mirror | `A5 <8 bytes>` | **not a CAN record** - the display-state mirror frame (`proto.c:301-320`), never used to count frames |

### 7.5 File naming, hashing, no overwrite

* Directory (future): `landing_node_LCD/work/v36/captures/`.
* Name: `<UTC yyyymmdd-HHMMSS>_<testid e.g. T2-k2>_<image sha256 first 8>.raw_com5.bin` and the matching
  `.raw_dongle.txt`, `.timeline.csv`, `.meta.txt`.
* `meta.txt` (written before the run): test id, full image SHA-256, source commit + working-tree identity, build
  defines, bench description, dongle identity, the exact host command line, the sent-frame list, start/end time,
  operator reset/power actions.
* **Never overwrite an earlier capture**; a re-run gets a new timestamped name.
* After each experiment: `Get-FileHash -Algorithm SHA256` of every raw file, appended to an append-only
  `SHA256SUMS` file in the same directory, and quoted in the result report.
* If a raw file is missing or was overwritten: record the limitation; **do not reconstruct** the missing data from
  memory or from a derived extract.

---

## 8. Diagnostic image provenance requirements (for the future build)

Before any image is flashed for this experiment it must have, recorded in a manifest beside the binary:

1. **Exact source identity:** HEAD commit (`b3e7a5e…` as of this plan, or the commit that carries the authorised
   hook/instrumentation) **and** a working-tree identity: the full `git status --porcelain` snapshot plus the
   SHA-256 of every file that differs from HEAD and of every new file. (The V4.1 tree itself is not clean - 116
   status entries - so "HEAD" alone is not an identity.)
2. **Build command and defines:** the exact `build.ps1 -Define …` invocation and the compiler argv line from
   `out/build.txt`. The expected define sets:
   * production V4.1 (reference only): `CAN_RATE_KBPS=500`, `ENABLE_MINI_USB=0`;
   * **DX-A** (production-timing snapshot trace): `DIAG_TRACE=1`, `CAN_RATE_KBPS=500`, (+ the hook define if a
     separate one is used); `ENABLE_MINI_USB=0`;
   * **DX-B** (release-latency experiment): as DX-A plus the read-back/`[REL]` instrumentation;
   * (optional) `CAN_DIAG_IRQ_ONLY=1` only if an ISR-only attribution build is wanted - recorded as such.
3. **Diagnostic feature definitions:** list every diagnostic-only construct compiled in (existing ones §2.1, plus
   the hook of §3.5 and the `[DRN]`/`[ARM]` records; `[REL]` in DX-B only).
4. **Identity of the FIFO0 implementation actually present:** the disassembly of `fifo_drain()` from the built ELF
   must show the V4.1 snapshot sequence: one `ldr RF0R` + `and #3` before the loop, the loop bound in a register
   with `subs`, the mailbox loads (`[r5,#432/#436/#440/#444]`), the RMW `RF0R` write (`orr #0x20`, `str
   [r5,#12]`), and **no** `RF0R` read in the loop test. Compare byte-for-byte with the V4.1 production ELF
   (`app/out/lcdnode.elf`, `01D26C8F…65145C`): the loop body must be instruction-identical; the only differences
   allowed are the `#ifdef DIAG_TRACE` record/counter instructions.
5. **Which production code paths differ in the diagnostic build** - a written list. Known for `DIAG_TRACE`:
   `ICAN_DiagDump()` at the top of `PROTO_PollCan()` (`proto.c:1989-2001`); record/counter code inside
   `fifo_drain()` (`ican.c:542-549`, `:581-590`); `s_drnIrq++`/`s_fmpIrq` in the ISR (`:639-641`);
   `s_drnLoop++`/`s_fmpLoop` in `ICAN_Service()` (`:696-698`); `[DISP]` in `PROTO_OnFrame` (`proto.c:1213-1235`);
   `[TX]` in `ican_tx`; `[DISP] REJECTED_OPCODE` in `handle_frame()` (`proto.c:1174-1178`); plus the new hook and
   `[DRN]`/`[ARM]`/`[REL]`. All of these lengthen the ISR/main loop; the `RFOM0` store -> next mailbox load
   distance is unchanged in DX-A only.
6. **Size and hash:** app `.bin`/`.elf`/`.hex` and merged full `.bin`/`.hex`, sizes and SHA-256; the merged image
   built with `tools/mk-flash-image.ps1` (boot + app).
7. **Version identifier:** the diagnostic build from the V4.1 tree still reports V4.1 on the wire (IDENT `d3 =
   0x01`) and on the console - it is indistinguishable from production V4.1 by version alone, so the image
   SHA-256 (and the console DIAG output) is the discriminator. Do **not** change `APP_VERSION_*` for a diagnostic
   build.
8. **Explicit rejection list:** `B-500k-diag-full.bin`, `A-100k-*`, `diag`, `diag2`, `diag3`, `diag4`, `diag5`,
   `diag6` (§1.1) are **not** valid images for this experiment (wrong source revision, removed defines, or
   pre-V4.1 code). `diag6` may be used only as a historical reference for the `FMP0 = 1` repeat.
9. **No image is built in this task** (§13).

---

## 9. Electrical isolation and safety checklist

* [ ] Node **electrically isolated** from the lift controller: no CAN connection to the installation, no shared
      power, no shared ground beyond the bench PSU/common reference described below.
* [ ] No live lift bus, no vehicle harness, nothing that can move a car. The experiment must not rely on the live
      elevator installation in any way.
* [ ] Bench CAN segment only: node CANH/CANL <-> bridge (and optional second node) with 120 Ω at both ends
      (the dongle has none); twisted pair; short leads; common reference ground between node, bridge, PSU.
* [ ] Known transceiver on the node's CAN side (the board's `U7` path, PB8/PB9 remapped); check the pair is not
      shorted and that the transceiver is powered before the first frame.
* [ ] Bus at **500 kbit/s** on both ends (node built `CAN_RATE_KBPS=500`; bridge `S6`, verified by the node's
      `B` sweep or a `PING`/IDENT answer).
* [ ] **One SLCAN owner**: no GUI server (`192.168.1.52:8090`), no other tool, no uploader; one COM5 reader.
      Respect the 6 s reconnect cooldown; a refused transmit (`BEL`) is recorded, not retried blindly.
* [ ] Record **dongle identity** (firmware banner/version, `P` line) and **node image identity** (SHA-256) before
      the first frame.
* [ ] Clear power/reset procedure: state how the node is reset; wait for the boot banner and `can: ...` lines;
      record a watchdog flag (`IWDG`) if the previous run ended in a reset.
* [ ] Abort procedure: stop the host script (no new frames), close the SLCAN socket, stop the console logger,
      **do not** power-cycle the node while a flash/NAND operation may be in progress (the IRQ-off config windows
      of §3.4 M3 can be up to 20-40 ms; a reset during a config write risks a half-written record - the firmware
      is designed for it, but avoid it), then power-cycle only after the console is quiet. Save the partial raw
      files with their hashes; mark the run aborted.
* [ ] No NAND-heavy work: no upload, no `R`/`Z` console commands, no `APPLY` during the measurement (they would
      introduce IRQ-off windows and extra traffic).
* [ ] No CAN traffic other than the test frames (no controller 0x010/0x02C/0x02D/0x2A2, no stray tools).

---

## 10. Pass / fail / inconclusive criteria

Per test result and per batch in T5. The decision is made from the **node console records** (`[RX]`, `[DRN]`,
`[REL]`, `[DIAG]`) checked against the host transmitted list - never from the `A5` display mirror.

### PASS - FIFO output advancement

For initial `FMP0 = 2` (T2) and `FMP0 = 3` (T3), all of:

1. every queued frame is copied **exactly once** (one `[RX]` with the expected id/DLC/8 payload bytes per frame);
2. frame order is preserved (A, then B, then C);
3. every copied mailbox is released **exactly once** (release count = copy count = k; in DX-B each release
   observes `RFOM0` going 1 -> 0);
4. no stale output mailbox is read (no repeated marker, no repeated payload);
5. no frame is silently discarded (no queued frame missing; no release without its copy);
6. `FOVR0` stays clear (`fovr` delta 0, `[DRN] fovr=0`);
7. no software ring overflow (`qfull` delta 0, `ldata/lctl/over` delta 0, no `[Q] FULL`);
8. plus: `drmax >= k`, `drmulti` incremented by 1 for the batch, `rx` delta = k, the snapshot recorded in `[DRN]`
   equals k, and no `[DIAG] capture lost` in the window.

### FAIL - duplicate output

The same mailbox payload (marker/batch/pos) is copied more than once for a single queued frame (e.g. `[RX]` =
[A, A] for T2, or A appearing twice among the three records for T3). Record as **FAIL: duplicate output** with
the exact record sequence and counters. Secondary evidence: `[REL] rfom_pre=1` or `polls > 1` means the release
was still in flight at the next read.

### FAIL - lost output

A queued frame is not copied (`[RX]` missing a marker the host sent and no dongle BEL prevented), or its mailbox
is released without its contents having been copied (e.g. `drmax = 2`, `rx +2`, records = [A, A], B absent; or a
`[REL]`/`[DRN]` sequence showing `n` copies with `n < k`). Record as **FAIL: lost output**.

### INCONCLUSIVE

Any of:

* queue depth could not be established (`[ARM]` timeout; `[DRN] k=<1` when k>1 was requested; the node
  booted/reset during the arm; `FMP0` at entry not confirmed);
* the diagnostic instrumentation cannot distinguish mailbox reads (missing `[RX]` because the id was not
  0x2A0/0x7E0; a build without the `[DRN]` record where the snapshot value is needed);
* raw capture missing/incomplete (overwritten, truncated, SHA-256 not recorded, `capture lost` made the window
  unverifiable);
* hardware state cannot be correlated with the log (host TX lines with BEL refusals, a reset/watchdog during the
  run, `CAN_ESR` shows errors);
* a timeout (`rfomto > 0`) occurred in a DX-B run.

**An inconclusive test is not a pass.** Re-run it; never upgrade it by reasoning.

---

## 11. Known limitations

* **Queue depth** - with the present firmware the only deterministic `FMP0 >= 2` needs the diagnostic-only hold-off
  hook (§3.5); that build does not exist yet. Without it the test cannot be executed (M0/M2/M3 do not give a
  clean k).
* **T4 as specified** (arrival inside the release window) is not schedulable from the host; T4a tests the snapshot
  bound at the edge instead. T4b needs a GPIO trigger + a second node (not available).
* **Timing resolution** - console timestamps are host-side ms; no microsecond timing can come from the console.
  The release latency needs a node-side cycle counter (DWT) or a scope, i.e. DX-B.
* **Instrumentation affects timing** - `DIAG_TRACE` lengthens the ISR (records, counters) and the main loop
  (dumping). The one interval that matters for the V4.1 question (`RFOM0` store -> next mailbox load, 2
  instructions: `str` -> `b` -> `cbnz` -> `ldr`) is unchanged in DX-A only, because the record is pushed before
  the store. DX-B changes it by design.
* **`[RX]` records only for 0x2A0/0x7E0** (`ican.c:547`) - frames with other ids are drained but not recorded.
* **`FMP0` samples are not a distribution** - `fmpi`/`fmpl` are the last values only; per-drain values need `[DRN]`.
* **16-bit counters wrap** - use deltas from a baseline; account for a wrap inside a run.
* **`FULL0`/`FOVR0` semantics** - both are "cleared by software" (RM0008 p.679); the firmware clears `FOVR0` at
  drain entry (`ican.c:493-498`), which is why `fovr` counts events. The observation itself must be read-only.
* **`CAN` timestamp field is not usable** (ES096 Rev 15 §2.11.1: TTCM not supported, no timestamps).
* **Dongle single-client / BEL** - one SLCAN client only; a refused transmit is a recorded event that makes the
  attempt inconclusive if it involves a test frame.
* **`FMP0 >= 2` may be unreachable in the field** - no bench evidence shows it ever happened (`diag6` `drmax=1`).
  The test is a *characterisation* of the corner case, not a reproduction of an observed field failure: a PASS
  does not prove the field needs the multi-frame path; a FAIL does not mean the field is losing frames at
  `FMP0 = 1`.
* **This plan is not a result** - everything above is preparation; no hardware state is known beyond the earlier
  documents (V4.1 report, diag4/diag6 derived extracts).

---

## 12. Exact future hardware actions that would require separate authorisation

None of the following was done here; each needs the operator's explicit go-ahead:

1. Modifying `app/ican.c` / `app/proto.c` (diagnostic-only hook, `[DRN]`/`[ARM]`/`[REL]` records, DWT use).
2. Building a diagnostic image (`build.ps1 -Define …`, `tools/mk-flash-image.ps1`).
3. Flashing the node (boot + app, any method), power-cycling or resetting it.
4. Opening COM5 (console capture), opening the dongle's SLCAN socket (`192.168.1.52:8090` or COM4), sending the
   console arm command, sending CAN frames, power-cycling the dongle.
5. Building/running the host-side test script (the successor of `diag_ping_capture.ps1` that sends the
   distinguishable `0x7E0` frames and the arm command).
6. Writing to `work/v36/captures/` and the `SHA256SUMS` file.
7. Any further step after a FAIL (fix proposal, new version) - a separate task.

---

## 13. Confirmation: nothing but this document was created or changed

* No firmware source, header, test, model, makefile, build script or binary was modified: `ican.c`, `app.h`,
  the model, `firmware_4/out/*`, `work/v36/images/*` are exactly the identities of §1 / §1.1.
* No build was started, no image generated, nothing flashed, no COM port or TCP socket opened, no CAN frame sent,
  no node or dongle reset, no NAND access, no live lift-controller connection.
* No staging, commit, push, reset, cleanup, stash or checkout was performed; the 116 `git status --short` entries
  recorded at the start are unchanged and the only addition is this file
  (`?? landing_node_LCD/work/v36/V41_FIFO0_MULTI_FRAME_HARDWARE_TEST_PLAN.md`).
* Scratch data used only for reading: `C:\Temp\mp41_status_before.txt` and `C:\Temp\mp41_*.txt` grep extracts of
  repository sources; no repository file was written for them.
* No hardware validation has occurred; nothing in this document is a measurement.

---

## 14. Test matrix (concise)

| test | snapshot `FMP0` | queue depth via | frames sent (id 0x7E0, DLC 8, d0=0x55) | expected mailbox copies (`[RX]` order) | expected releases | counters that decide | verdict rule |
|---|---|---|---|---|---|---|---|
| **T1** | 1 | hook `k=1` | A (`d1=0xA1`) | A | 1 | `rx +1`, `drni +1`, `drmulti +0`, `fovr 0`, `qfull 0` | PASS iff [A] once; FAIL if duplicated/lost |
| **T2** | 2 | hook `k=2` | A, B (`0xA1`, `0xB2`) | A, B | 2 | `rx +2`, `drni +1`, `drmax 2`, `drmulti +1`, `fovr 0`, `qfull 0` | PASS iff [A,B] once each; [A,A] = FAIL duplicate; missing B = FAIL lost |
| **T3** | 3 | hook `k=3` | A, B, C (`0xA1`, `0xB2`, `0xC3`) | A, B, C | 3 | `rx +3`, `drni +1`, `drmax 3`, `drmulti +1`, `fovr 0`, `qfull 0` | PASS iff [A,B,C] once each; any repeat/miss = FAIL |
| **T4a** | 2 then 1 | hook `k=2`; A,B,C back-to-back | A, B, C | A, B (drain 1) then C (drain 2) | 3 | `rx +3`, `drni +2`, `drmax 2`, `drmulti +1`, `fovr 0` | PASS iff C not consumed by drain 1 and taken by drain 2 |
| **T4b** | n/a | (needs GPIO trigger + 2nd node) | A, B + timed C | not executable today | - | - | **INCONCLUSIVE by construction** |
| **T5** | 2 and 3, x20 each | hook `k=2` / `k=3` per batch | 40 batches, unique batch numbers | per batch exactly k, in order | 100 total | `drmax 3`, `drmulti +40`, `rx +100`, `drni +40`, `fovr 0`, `qfull 0`, no capture lost | PASS iff every batch passes and totals match; any deviation = FAIL (or INCONCLUSIVE if unverifiable) |
| **T5-control** (M0) | 1 | no hook (bus back-to-back) | same frames | one per frame | = frames | `drmax 1`, `drmulti 0`, `rx` = frames sent | reproduces `diag6` on the new image |
| **R (RFOM0, DX-B)** | 1..3 | hook `k` | any k >= 1 | k copies; after each release: poll until `RFOM0 == 0` | k | `[REL] polls`, `dt`, `rfom_post`, `to=0` | measurement, not pass/fail: establishes the release latency and whether the `RFOM0 == 0` gate is usable; any `to=1` = INCONCLUSIVE |

**Two diagnostic builds, two questions:** DX-A (production-timing snapshot trace) answers T1-T5; DX-B (with the
`RFOM0` read-back) answers R. Never mix their captures; the production timing claim comes from DX-A only.
