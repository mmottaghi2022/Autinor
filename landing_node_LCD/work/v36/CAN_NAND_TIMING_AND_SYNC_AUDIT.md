# V3.6 CAN upload/download — timing, NAND synchronisation and recovery audit

**Repository:** `mmottaghi2022/Autinor` · **Branch:** `fix/v36-nand-can-flow-control`
**Firmware audited:** `landing_node_LCD/firmware_4` (working tree, as-is) · **Host audited:** `landing_node_LCD/tools/lcd-can-v36-upload.js`, `tools/lcd-read-obj.ps1`, `tools/lcd-upload-uart.ps1`
**Reference algorithm checked against source:** `landing_node_LCD/work/v36/CAN_V36_UPLOADER_ALGORITHM.md` (dated 2026-12-16)
**Nature of this work:** read-only audit. No source file was changed, no firmware built or flashed, no COM/TCP/CAN device opened, no NAND operation executed. All findings are derived from the source text in this tree plus arithmetic on documented device timing.

Legend used throughout:

| tag | meaning |
|---|---|
| **[DEFECT]** | proven from the source (and, where stated, measured) |
| **[SAFE]** | proven safe from the source |
| **[RISK]** | code path proven, consequence arithmetic/probabilistic — not observed |
| **[UNPROVEN]** | plausible but the source in this repo does not decide it |
| **[MISSING]** | evidence does not exist in this repository |

---

## 0. Executive conclusion

1. **The single most important receive-path fact is a confirmed defect, not a timing problem.** `fifo_drain()` (`ican.c:484-591`) re-tests `CAN1->RF0R & CAN_RF0R_FMP0` as the loop condition *immediately after* writing `RFOM0` (`ican.c:512-518`, `:578`). On this silicon that read still returns the pre-release count, so one pending message is copied into the ring **twice** (measured `diag4`: `drni=835, drmax=2, drmulti=418, rx=836 = 2×418, fmpi=1`). Nothing in the production image corrects it: the one-snapshot variant bench-verified as `diag6` is compiled only under `#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)` (`ican.c:489-491, 502-522`). **The current production build does not copy and release every FIFO0 frame exactly once.** [DEFECT]

2. **NAND work does not block CAN reception at the interrupt level.** `nand.c` and `store.c` contain no critical section (`nand.c:63-108`, `store.c:573-867`); every NAND spin and every page program runs with interrupts enabled, so `USB_LP_CAN1_RX0_IRQHandler` (`ican.c:633`) keeps draining FIFO0 into the 31-slot ring throughout a block erase (≈2.5-3.3 ms derived) or a page program (≈0.7-1.2 ms derived). What a NAND operation costs is **ring headroom**, and the ring is large enough for every NAND operation reachable during an upload: 31 slots = 6.9 ms nominal / 8.1 ms worst back-to-back at 500 kbit/s. The longest single main-loop stall in the upload path is `STORE_End()` (final page program + directory commit ≈ 5.3 ms derived) — inside the 31-slot window. [SAFE]

3. **One place disables interrupts for longer than the FIFO0 window, and it is not in the NAND path.** `config.c` wraps flash page-erase and half-word programming in `__disable_irq()` (`config.c:239-250`, `288-322`, `363-381`). The append path (`cfg_write_gen`, reached from `PROTO_ServiceSession()→CFG_SetGen()`) costs ~80-140 µs interrupt-disabled (datasheet half-word program 40-70 µs × 2); when the 256-record settings page is full (`CFG_WORDS = 256`, `config.c:10-11`) the same path calls `CFG_Save()` → `cfg_erase_page()` with interrupts disabled for a **page erase, 20-40 ms (STM32F1 datasheet, not measured here)** — 25-50× the 0.67-0.78 ms FIFO0 fill time. FIFO0 overruns; the CAN ISR cannot run. Reachable at (a) a session open that lands on a full settings page (≈once per 250 sessions), (b) panel keys K1/K2 (`main.c:564-575` → `CFG_Save()`), (c) the first / 30-minute scene record when the page is full (`proto.c:1424` → `config.c:425-443` → `:407-419`). Never exercised on the bench. [RISK]

4. **The upload path's ordering guarantees hold** (Task 3): a page program can only happen with the plan in `UP_READY` (guard before the copy loop, `store.c:719-720`); `STORE_End()` refuses unless every planned block is erased (`store.c:764-774`), verifies length and CRC before the final page flush (`store.c:775-790`), and commits the directory only after every page is programmed; `dir_commit()` writes the *other* copy, erases/programs/reads it back and only then flips the pointer (`store.c:423-470`), so a failed commit leaves the previous generation live on media and the rollback restores RAM (`store.c:819-839`); `alloc_run()` never returns a range named by either valid directory generation (`store.c:529-570`). [SAFE]

5. **The DATA sequence handler has a state leak and a recovery gap.** (a) `s_gapGate` is set by `OP_ARM` (`proto.c:918`) and `OP_PROGRESS` (`:1154`) but cleared **only** by `OP_BEGIN` (`:506`) and by the `STORE_Begin` refusal path (`:582`) — not by `OP_BEGIN2`, `OP_ABORT`, TARGET pre-emption or session expiry. [DEFECT, latent] (b) The V3.6 uploader never sends `OP_PROGRESS`/`OP_ARM`, so the gate stays 0 and a lost DATA frame is silently *resynced and stored* (`:621-630`): the byte stream shifts, and the object fails only at `END` (`store.c:775-779` returns `rc=5`), costing a whole-object re-send. [DEFECT, by design gap]

6. **The host cannot correlate answers causally.** No answer frame carries an opcode echo, sequence number or transaction id (`send_frame()`, `proto.c:291-325`): an answer is `[status, detail, payload6]`. Every wait in `lcd-can-v36-upload.js` is `frames.filter(f => f.seq > c && ...)` — chronological filtering only. The reference document's claim that "an answer that arrives late is never mistaken for the answer to the next question" (`CAN_V36_UPLOADER_ALGORITHM.md:23-24`) is **false**: a *lost* answer can be replaced by a byte-identical stale one (END answer, BEGIN answer and a wrapped DATA progress ack are all `ack(0,0)`). [DEFECT, structural]

7. **The PING primer does put the first frame after idle on the PING.** From the code: `prime()` sends PING then `await sleep(25)` (`lcd-can-v36-upload.js:205`), so DATA#0 leaves 25 ms after the PING; within a burst the PING follows the previous DATA by `sleep(opt.gap)` = 6 ms (`:462-463` → `:457`). Whether the dongle's "drops the first frame after a quiet gap" rule exists at all is **not established in this tree** — the diag evidence attributes the observed loss to the node's FIFO0 double read, and the dongle firmware is not in this repository. [SAFE for the ordering; UNPROVEN for the premise]

8. **Two host-side defects in the same area.** (a) `APPLY` is the only command **not** primed (`:623-625`): it is sent ~425 ms after the last PING of the settle loop — exactly "first frame after a quiet gap". (b) "a PING every second keeps the session alive" (`:504-505`) is wrong: `OP_PING` (`proto.c:451-474`) does not call `session_touch()`. The session survives the default 3.5 s settle only because `END` touched it 3.5 s earlier against `SESSION_MS = 5000` (`proto.c:77`, `:730`); with `--settle > 5000` it expires and BEGIN returns NAK 10. [DEFECT]

9. **READ is not a channel a host can trust, and no host uses it over CAN.** Reply frames carry no offset, no sequence and no CRC (`proto.c:349-391`); the host acknowledges nothing; `ICAN_Send` silently drops a status-3 frame after a bounded wait (`ican.c:828-896`) — a missing READ frame is undetectable. The only host implementations are UART-only (`tools/lcd-read-obj.ps1`, `tools/lcd-upload-uart.ps1:395`); **there is no SLCAN/CAN READ client**. [DEFECT]

10. **Worst-case blocking picture (derived):** a 12-frame host burst ≈ 2.7-3.1 ms of bus time; FIFO0 (3 deep) fills in 0.67-0.78 ms; FIFO0+ring (34 frames) absorbs 7.6-8.8 ms of back-to-back traffic; with the real cadence (≈62 ms per 12-frame burst: 25 ms PING + burst + 6 ms gap) the ring absorbs ~3 burst periods ≈ 150-190 ms of main-loop stall before a DATA frame is dropped. Every NAND operation in the upload path is ≤ ~5.3 ms; the paint (≈490 ms, `main.c:602`) and the post-commit reload (hundreds of ms to ~1-3 s, `main.c:614-626`) exceed that and are gated (`main.c:620-634`) — with one hole: the gate opens after 1.5 s of silence, which the uploader itself produces during its BEGIN retry wait (`lcd-can-v36-upload.js:444`, `sleep(2500)`), so a repaint can start inside an upload. [RISK]

---

## 1. Verification of the reference algorithm (2026-12-16) against the source

| # | statement in `CAN_V36_UPLOADER_ALGORITHM.md` | verified against | verdict |
|---|---|---|---|
| 1 | `:15` link open = `C`, `S6`, `O` 200 ms apart then 400 ms | `lcd-can-v36-upload.js:230-231` | confirmed |
| 2 | `:19` defaults `--burst 12 --gap 6 --tries 4 --settle 3500` | `:36-38` | confirmed |
| 3 | `:23-24` "cursor … an answer that arrives late is never mistaken for the answer to the next question" | `:206, 280, 409, 464, 489` | **refuted** (chronological only, §8) |
| 4 | `:33-35` UID halves `LO,LO,HI,HI`, 45 ms apart, each twice, 15×200 ms for ACCEPT | `:340-360` | confirmed |
| 5 | `:50-51` BEGIN verdict = last status-0/1 frame in window; success needs detail 0 | `:417-427` | confirmed |
| 6 | `:56-58` PING every 12 frames first (`prime()`, 25 ms); then `sleep(gap)`; status-1 → NAK | `:205, 456-468` | confirmed |
| 7 | `:62-64` END verdict = last status-0/1 frame, only after 1 s quiet; success = 0/0 | `:486-501` | confirmed |
| 8 | `:65` "settle with a PING each second (session keep-alive)" | `proto.c:451-474` (no `session_touch`) | **refuted** (PING is not a keep-alive) |
| 9 | `:70` APPLY ACK iff last status-1/0-0 frame is status 0 | `:628-632` | confirmed; but APPLY is unprimed (`:623-625`) |
| 10 | `:90` bxCAN FIFO0 depth 3, `FMPIE0` | `ican.c:410`; `RF0R.FMP0` 2-bit field | confirmed |
| 11 | `:93-94` `fifo_drain(): while (RF0R & FMP0) { … RF0R |= RFOM0 }` | `ican.c:512-518, 578` | confirmed — and this *is* the defect (§2) |
| 12 | `:95-96` ring 32 slots / 31 usable; DATA dropped when full; control replaces newest | `ican_ring.h:58`, `ican_ring.c:32-68` | confirmed |
| 13 | `:136` BEGIN clears `s_dataCount`, `s_gapGate`, `s_seqExpect` | `proto.c:504-506` | confirmed |
| 14 | `:138` BEGIN2 "same gates, 32-bit length, CRC deferred to END" | `proto.c:664-691` | **partly wrong**: BEGIN2 does not clear `s_gapGate` (§6) |
| 15 | `:146` "`s_gapGate` (host asked OP_PROGRESS **in this transfer**)" | `proto.c:918, 1154`, never cleared in 4 paths | **refuted** (§6) |
| 16 | `:147-148` `seq == want-1` duplicate → `ack(0, want)`, no store | `proto.c:626-630` | confirmed (with the `STORE_Uploaded() != 0` guard) |
| 17 | `:150` `s_dataCount++`, every 16 accepted frames `ack(0, uploaded/6 & 0xFF)` | `proto.c:654-660` | confirmed |
| 18 | `:152-155` END: sid/session gate → NAK 11; `f[5]==1` → CRC; `STORE_End` rc → NAK; success → `reloadPending`, `g_lastCommitMs`, `ack(0,0)` | `proto.c:700-758` | confirmed |
| 19 | `:161-162` PROGRESS arms `s_gapGate`; ARM 0x0A; ABORT; READ | `proto.c:1140-1170, 899-921, 863-897, 785-861` | confirmed |
| 20 | `:167` "`STORE_Begin` validates kind/index/length/CRC" | `store.c:573-645` | **partly wrong**: it validates kind and length; CRC is only *recorded* and checked at `STORE_End` (`store.c:780`) |
| 21 | `:76-78` the 0/2 loss/doubling is inside the node's `fifo_drain` | `ican.c:512-518` | confirmed statically (§2) |

---

## 2. Task 1 — CAN receive latency

### 2.1 Configuration (confirmed from source)

| item | value | source |
|---|---|---|
| cell | bxCAN `CAN1` on APB1 | `ican.c:390-408` |
| mode | `INRQ` cleared in `ican_leave_init()`; `ABOM` on; `NART` on when `CAN_ONE_SHOT_TX` (no automatic retransmit) | `ican.c:390-394` |
| filter | bank 0, 32-bit scale, mask mode, `FR1=FR2=0` = **accept every id**, assigned to FIFO0 | `ican.c:400-408` |
| FIFO0 depth | **3 message mailboxes** (hardware; `FMP0` is a 2-bit field 0..3) | `CAN_RF0R_FMP0` |
| interrupt enable | `CAN1->IER |= CAN_IER_FMPIE0` only — **no** `FOVIE0`, no `FMPIE1` | `ican.c:410` |
| NVIC | `USB_LP_CAN1_RX0_IRQn`, **priority 1**, enabled | `ican.c:411-412` |
| other IRQs | `TIM2` = 1 (`crep.c:33-34`), `USART1` = 2 (`uart.c:35-36`), `TIM4` = 3 (`main.c:157-158`); no SysTick, no priority 0 anywhere | grep `NVIC_SetPriority` |
| hardware overrun | `FOVR0` is **not** interrupt-driven; cleared and counted inside `fifo_drain()` | `ican.c:495-500` |

### 2.2 Exact order of operations in `USB_LP_CAN1_RX0_IRQHandler` (`ican.c:633-644`)

```
s_irqCount++                                        (635)
#if ENABLE_MINI_USB                                  (636)
    USB_IrqHandler()                                 (637)   <-- BEFORE fifo_drain
#endif
#ifdef DIAG_TRACE
    s_drnIrq++; s_fmpIrq = RF0R & FMP0               (640-641)
#endif
fifo_drain()                                         (643)
    if (RF0R & FOVR0) { count; RF0R |= FOVR0 }        (495-500)
    [DIAG_TRACE && CAN_DRAIN_SNAPSHOT: fmpLeft = FMP0](502-510)
    while (FMP0 != 0)   [or fmpLeft != 0 with the snapshot]   (512-518)
        rir/rdtr/rdlr/rdhr = sFIFOMailBox[0]          (524-527)
        CanFrame f = decode(id, dlc, 8 bytes)         (529-540)
        [DIAG_TRACE: drn++, s_rxFrames++, diag_push]  (542-549)
        ican_ring_push(&s_ring, &f)                   (556)
        CAN1->RF0R |= CAN_RF0R_RFOM0                  (578)
    [DIAG_TRACE: drmax/drmulti]                       (581-590)
```

**Does USB run before `fifo_drain()`?** Yes, **iff** `ENABLE_MINI_USB` is 1 (`ican.c:636-638`). The V4.0 default is `#define ENABLE_MINI_USB 0` (`app.h:27-28`) and `build.ps1` passes `-DENABLE_MINI_USB=0`; in production the handler is the counter plus `fifo_drain()` only. Under `ENABLE_MINI_USB=1` the shared vector (IRQ 20) runs `USB_IrqHandler()` first: it returns in a few instructions when USB is down (`usb.c:769-779`), but does endpoint work when the cable is live and that delay is not bounded by the source (only the `s_irq_count > 20000` runaway guard). [RISK, USB-enabled build only]

**Can a higher-priority or shared interrupt delay FIFO draining?** No pre-empting interrupt exists: highest priority in the build is 1 (`TIM2`, `CAN RX0`); equal priority cannot pre-empt (tail-chain) and lower ones cannot either. An in-flight `TIM2` (crep edge capture, `crep.c:39-90`) delays CAN ISR entry by a few microseconds — far below one frame time (222-260 µs). **The two things that do delay FIFO draining are not interrupts:** (1) `PRIMASK = 1` critical sections (§2.4), (2) a flash program/erase, which stalls the CPU flash fetch along the same code path.

### 2.3 Every location where interrupts are disabled

| file:line | context | what is inside | re-enabled how |
|---|---|---|---|
| `ican.c:708-715` | `ICAN_Service()` | `fifo_drain()` only | `msr primask` restore (save/restore, `ican.c:659-671`) |
| `config.c:239-250` | `cfg_write_new()` (settings/scene record) | `cfg_program()` = **2 half-word flash programs** + read-back | `__enable_irq()` |
| `config.c:288-322` | `cfg_write_gen()` (generation record) | **2 half-word flash programs** + read-back + optional poison write | `__enable_irq()` |
| `config.c:363-381` | `CFG_Save()` | optional `cfg_erase_page()` (**page erase**) + 2 half-word programs | `__enable_irq()` |

No `cpsid`/`__disable_irq` exists in `nand.c`, `store.c`, `proto.c`, `uart.c` or `usb.c`; `ican.c` has only the one in `ican_irq_save()`.

### 2.4 Maximum statically calculable interrupt-disabled duration

| critical section | bound | arithmetic | vs FIFO0 window (0.67-0.78 ms) |
|---|---|---|---|
| `ICAN_Service` (`ican.c:708-715`) | ≤ 3 frames read (+1 stale re-read, §2.7) | ~40-60 instructions/frame incl. `ican_ring_push`; ≈1-3 µs/frame at 72 MHz ⇒ **≤ ~10 µs** (comment `ican.c:620`: "a few microseconds") | 1/70th — safe |
| `cfg_write_new` | 2 half-word programs | STM32F1 datasheet t_PROG 40 µs typ / 70 µs max ⇒ **~80-140 µs** + µs of register work | ~1/6 — safe |
| `cfg_write_gen` | 2 half-word programs (+1 on poison) | same ⇒ **~80-140 µs** (≤ ~210 µs with poison) | ~1/4 — safe |
| `CFG_Save()` on a full page | **page erase** + 2 half-word programs | STM32F1 datasheet t_ERASE **20-40 ms** ⇒ ~20-40 ms | **25-50×** — overrun guaranteed while frames stream |

The first three are bounded and harmless. The fourth is the only place in the firmware where interrupts are disabled for longer than FIFO0 can absorb; it is reachable from the CAN path via `PROTO_ServiceSession() → CFG_SetGen() → [page full] → CFG_Save()` (`proto.c:2226`, `config.c:465-494`), from the panel keys (`main.c:566-567`, `:572-573`) and from every scene record (`proto.c:1424` → `config.c:425-443`). It has not been exercised on the bench because the 256-record page (`config.c:11`) was never full during the upload runs. [RISK]

`config.c` re-enables with `__enable_irq()` (unconditional `cpsie i`) rather than a PRIMASK save/restore, unlike `ican.c:659-671`. No caller currently holds PRIMASK when entering `config.c` (all callers are in the main loop), so it is benign today. [SAFE today]

### 2.5 Main-loop fallback vs the ISR — can they race?

`ICAN_Service()` (`ican.c:679-716`) uses the documented single-drainer model:

* the ISR cannot pre-empt itself (same exception), so the ISR path needs no mask;
* the loop path saves PRIMASK, sets `cpsid i`, re-checks `FMP0` (`:710`), calls `fifo_drain()` (`:713`), then restores the saved PRIMASK (`:715`);
* an interrupt that became pending between the unmasked test (`:693`) and `cpsid i` simply stays pending and fires after the restore — the ISR then finds `FMP0 == 0` and does nothing;
* `ican_ring_push`/`ican_ring_pop` are a single-producer (ISR) / single-consumer (main loop) ring with head written last (`ican_ring.c:32-42, 70-78`); `ICAN_Pop()` runs only in the main loop and never inside the critical section.

With interrupts enabled everywhere else, there is **no window in which two drainers are inside the read-then-release handshake**. [SAFE] The only flaw in the handshake is *inside* `fifo_drain()` itself — the loop's termination test — which is independent of who calls it (§2.7).

### 2.6 Can the ring overflow during a 12-frame host burst?

No. The ring holds 31 usable frames (`ican_ring.h:58`); the host burst is `--burst 12` frames (`lcd-can-v36-upload.js:37, 457-461`). Even if the main loop popped nothing at all during a burst, occupancy would reach 12. Overflow requires a backlog of ≥ 3 bursts with no drain at all: the uploader emits 12 frames per ≈62 ms (25 ms PING + ~3 ms burst + 6 ms gap + JS scheduling), so the ring fills only after ~150-190 ms of uninterrupted main-loop blocking — or after 34 back-to-back frames (7.6-8.8 ms) if the host were driven with `--burst`/`--gap` that remove the pacing. Observed on the bench (`diag6`): `qfull/ldata/over/fovr = 0` over 68 633 frames. [SAFE for the current uploader; RISK if the burst/gap options are widened]

### 2.7 Is every FIFO0 frame copied exactly once and released exactly once?

**No, in the current production code.** The loop condition is `(CAN1->RF0R & CAN_RF0R_FMP0) != 0` (`ican.c:512-518`), evaluated again immediately after `CAN1->RF0R |= CAN_RF0R_RFOM0` (`:578`). On this silicon the re-read still returns the pre-release value, so the body executes once more on the *same* mailbox: one queued frame is copied into the ring **twice** (and released once). That is the measured 0/2 pattern (`diag4`: one pending message, `drmax=2`, `drulti=418`, `rx=836 = 2 × 418`). The second copy also breaks the sequence stream the host depends on (a duplicate DATA frame is acked as duplicate by the `seq == want-1` test and never stored, so the observed effect is "one frame lost, one duplicated"). [DEFECT]

The one-snapshot form present in the tree (`fmpLeft = RF0R & FMP0` once at entry, `ican.c:502-510`, loop on `fmpLeft`, `:513-522`) is compiled **only** under `#if defined(DIAG_TRACE) && defined(CAN_DRAIN_SNAPSHOT)`; the bench-verified image (`diag6`) contains it and shows `rx == drni`, `drmax=1`, `drulti=0`. In the production configuration the loop is still the re-testing form. [DEFECT confirmed in the shipped configuration]

---

## 3. FIFO0 overrun budget at 500 kbit/s

### 3.1 Frame time

A standard CAN data frame with 8 data bytes is **111 bits** without stuffing and at most **130 bits** with the worst-case 19 stuff bits — the firmware itself uses 130 as the worst case (`ican.c:810`: `ICAN_TX_FRAME_BITS 130UL /* 111-bit 8-byte frame + 19 stuff bits, worst case */`).

| quantity | nominal (111 bits) | worst (130 bits) |
|---|---:|---:|
| one 8-byte standard frame at 500 kbit/s | **222 µs** | **260 µs** |
| time for 3 frames (FIFO0 full, no drain at all) | **666 µs** | **780 µs** |
| 31 ring slots filled back-to-back | **6.88 ms** | **8.06 ms** |
| FIFO0 (3) + ring (31) = 34 frames | **7.55 ms** | **8.84 ms** |
| 12-frame host burst (bus time) | **2.66 ms** | **3.12 ms** |

The code's own comment (`store.c:127`, `:655-656`) quotes "31 slots covers 6.9 ms nominal / 8.1 ms worst" and "one erase (1.7-3.5 ms derived) … with 15 frames to spare" — consistent with the arithmetic above.

### 3.2 What actually limits the budget

The receive path is two-stage, and each stage has its own failure mode:

| stage | capacity | who advances it | what happens when it is full | counter |
|---|---|---|---|---|
| bxCAN FIFO0 | 3 frames | CAN ISR (or the masked loop fallback) — every pass of the main loop is **not** needed | next accepted frame sets `FOVR0`; the frame is **lost in hardware**; the cell does not retry (NART) | `s_fifoOverruns` (`ican.c:497-499`), shown as `fovr` |
| software ring | 31 frames | main loop `ICAN_Pop()` inside `PROTO_PollCan()` (`proto.c:2015-2016`) | arriving DATA is dropped (`lostData`), control frames replace the newest (`lostControl`/`overwrote`) | `ican_ring_lost_*` (`ican_ring.c:47-67`) |

So the *hard* overrun threshold is **666-780 µs without interrupt service**, and the *soft* loss threshold is **7.55-8.84 ms of continuous back-to-back traffic without a main-loop pass** (or ~150-190 ms at the uploader's real 12-frame/62 ms cadence).

### 3.3 Which operations can exceed either threshold

| operation | duration (derived) | interrupts | frames it can catch | verdict |
|---|---:|---|---|---|
| `fifo_drain()` in ISR, 1 frame | ~1-3 µs + 12-cycle exception entry/exit | enabled | — | safe |
| `ICAN_Service` critical section | ≤ ~10 µs | **disabled** | 0 (one frame = 222 µs) | safe |
| NAND `tR` spin (`NAND_ReadPage`) | ~44 µs (`nand.c:102`: 800 × 4 cycles @ 72 MHz) + byte loop | enabled | ISR keeps draining | safe |
| NAND page program (`NAND_WritePage`, 2048 B) | ~0.7-1.2 ms (byte-in loop + `nand_wait(8000)`) | enabled | ISR drains to ring (~4 frames); main loop stalled | safe (≤ 31 slots) |
| NAND block erase (`NAND_EraseBlock`) | ~2.5-3.3 ms (`nand_wait(30000)`) | enabled | ISR drains to ring (~12 frames back-to-back) | safe (≤ 31 slots) |
| `STORE_End()` total (partial page + `dir_commit` erase/program/read-back) | ~5.3 ms | enabled | ISR drains (~20 frames back-to-back) | safe, but the longest upload-path stall |
| `cfg_write_new` / `cfg_write_gen` | ~80-140 µs | **disabled** | 0 | safe |
| `CFG_Save()` page erase | **20-40 ms** | **disabled** | up to ~150 frames | **FIFO0 overrun → DATA loss** [RISK] |
| `LAYOUT_Render()` | ~490 ms (`main.c:602` comment) | enabled | ring overflows after ~8 ms | gated by `PROTO_QuietAll(1500)` (`main.c:628`) |
| post-commit reload (`FONT_Load`×3 + `LAYOUT_LoadAll`) | hundreds of ms … ~1-3 s (`main.c:614-618`) | enabled | ring overflows after ~8 ms | gated by `!uploading` (`main.c:620`); `uploading` includes `g_lastCommitMs ≤ 3000 ms` (`main.c:604-605`) |
| `UART_Debug()` line in DIAG builds | ~0.6 ms per ~50-char line at 921 600 baud | enabled | in the main loop, not ISR | production build suppresses it while `PROTO_IsBusy()` (`uart.c:86-90`) |
| `send_frame()` console echo (always, production too) | 9 bytes ≈ 98 µs per answer | enabled | — | per ack (every 16 DATA frames) — harmless |

**Conclusion of the budget:** with the FIFO0 defect fixed, no NAND operation in the upload path can starve CAN reception beyond the hardware FIFO0 window — the ISR runs throughout — and the ring (31) absorbs the longest of them (~5.3 ms) even under back-to-back traffic. The only operation that provably breaks the budget is the flash page erase in `config.c` (§2.4), plus the two ungated-in-principle paint/reload operations whose gates are the only protection.

---

## 4. Task 2 — NAND timing and interrupt interaction

### 4.1 Actual call graphs (read from the source, not from function names)

```
main()                                        main.c:515
 └─ PROTO_Poll()                              proto.c:2131
     ├─ UART / (USB) byte parser              proto.c:2144-2152
     └─ PROTO_PollCan()                       proto.c:1992
         ├─ ICAN_DiagDump()                   proto.c:2000   (DIAG only)
         ├─ discovery_tick()                  proto.c:2003   → ICAN_Send
         ├─ session_tick()                    proto.c:2004   → STORE_Abort()   NO NAND
         ├─ read_tick()                       proto.c:2005   → STORE_ObjRead → NAND_ReadPage
         ├─ ICAN_Service()                    proto.c:2013   → fifo_drain (PRIMASK, §2)
         ├─ while (ICAN_Pop()) PROTO_OnFrame() proto.c:2015-2016
         │    └─ handle_frame()               proto.c:445
         │        ├─ OP_BEGIN  → STORE_Abort()                        store.c:855  NO NAND
         │        ├─ OP_DATA(first) → STORE_Begin()  store.c:573 → alloc_run store.c:540-570  RAM only
         │        ├─ OP_DATA        → STORE_Data()                    store.c:689
         │        │       └─ [s_upFill==2048] NAND_WritePage()        nand.c:299
         │        │              ├─ byte-in loop (2048 × WE)          nand.c:312-313
         │        │              └─ nand_wait(8000)                   nand.c:316 → :63-82
         │        ├─ OP_END         → STORE_End()                     store.c:754
         │        │       ├─ [s_upFill] NAND_WritePage() (tail page)  store.c:786
         │        │       └─ dir_put → dir_commit()                   store.c:816, :423
         │        │              ├─ NAND_EraseBlock()  (dir block)    store.c:436
         │        │              ├─ NAND_WritePage()   (dir page)     store.c:438
         │        │              └─ NAND_ReadPage()    (read-back)    store.c:445
         │        ├─ OP_ABORT       → STORE_Abort()                   store.c:855  NO NAND
         │        ├─ OP_READ        → read_tick() → STORE_ObjRead     proto.c:858, store.c:958
         │        └─ OP_TARGET      → STORE_Abort() (pre-empt only)   proto.c:1010
         ├─ STORE_Tick()                      proto.c:2040
         │    └─ NAND_EraseBlock()            store.c:668   (at most ONE block per pass)
         └─ PROTO_ServiceSession()            proto.c:2077
              └─ CFG_SetGen()                 config.c:465
                   ├─ cfg_write_gen()         config.c:283   PRIMASK=1, 2 flash half-words
                   └─ [page full] CFG_Save() → cfg_erase_page()  config.c:209  PRIMASK=1, 20-40 ms
boot:  STORE_Init() → dir_load() → 2 × NAND_ReadPage          store.c:339-398
console/menu: STORE_Wipe(), FONT_Load, LAYOUT_LoadAll, LAYOUT_Render → STORE_ObjRead / ObjToLCD / StreamToLCD
```

`NAND_EraseBlock` has one upload call site (`STORE_Tick`, `store.c:668`) and one commit call site (`dir_commit`, `store.c:436`); `NAND_WritePage` has three (`STORE_Data`, `STORE_End` tail page, `dir_commit`). No NAND call exists inside `STORE_Begin` or `STORE_Abort`, so from the DATA handler's point of view `STORE_Begin()` is RAM-only. [SAFE]

### 4.2 NAND primitive timing (`nand.c`)

| primitive | worst-case duration (cycle-derived) | how the wait works | source |
|---|---:|---|---|
| `NAND_ReadPage(buf, page, off, len)` | ~44 µs + ~0.1 µs/byte (6 B call ≈ 45 µs; 512 B ≈ 0.1-0.15 ms; 2048 B ≈ 0.25-0.3 ms) | `nand_wait_ready()` = **fixed 800-iteration spin**, 800 × 4 cycles = 3 200 cycles = 44 µs at 72 MHz; **no R/B poll, no status read** | `nand.c:89-108`, `:276-297` |
| `NAND_WritePage(buf, page, 0, len)` | ~0.15-0.25 ms data-in (2048 B) + `nand_wait(8000)` (8 000 × ~6-8 cycles ≈ 0.67-0.9 ms) ⇒ **≈ 0.9-1.2 ms** | data-in loop → `CMD_WRITE_TRUE` → `nand_wait(8000)`: spin on `NAND_RB` until high or budget out, then `CMD_STATUS` and status byte check (`ST_ERROR`, `ST_READY`) | `nand.c:299-320`, `:63-82` |
| `NAND_EraseBlock(block)` | `nand_wait(30000)`: 30 000 × ~6-8 cycles ≈ 180-240 k cycles ⇒ **≈ 2.5-3.3 ms** (store.c quotes 1.7-3.5 ms "derived") | same `nand_wait`, 30 000 budget | `nand.c:322-339`, `:63-82` |
| `NAND_Init()` reset | `nand_wait(40000)` ⇒ ≈ 3.3-4.4 ms (comment: tRST ~5 ms) | same | `nand.c:110-121` |
| `NAND_ReadID()`, `NAND_ReadStatus()` | a few µs | no wait | `nand.c:123-138`, `:264-274` |

These figures are **derived from the loop budgets in the source and the code's own comments** (`nand.c:59-62`, `:91-102`, `:316`, `:335`); they were not re-measured here (no hardware access).

**R/B pin and error handling.** The driver does poll `NAND_RB`, but the source documents that on this board the pin does not read back and only drifts high after ~33 ms (`nand.c:55-62`, `:89-97`). So for program/erase the spin runs its whole budget and the **status byte is the authority** (`nand.c:71-80`); not-ready → `NAND_FAIL`, which propagates as: `STORE_Data` sets `s_needWrap`, returns 6 (`store.c:734-738`); `STORE_Tick` abandons the upload and returns 9 (`store.c:668-681`); `STORE_End` returns 6 (`store.c:785-790`); `dir_commit` → `dir_commit_failed(code)` (`store.c:436-454`). Timeouts are **loop counts, not time**; there is no wall-clock timeout and no restart. For reads there is **no status check at all** — `nand_wait_ready()` always returns `NAND_OK` (`nand.c:89-108`), so a read is trusted on the 44 µs delay alone. [SAFE for a normal tR; RISK if a read ever starts while the chip is genuinely busy]

### 4.3 Per-operation table requested by the task

| Operation | Worst-case duration | Interrupts enabled? | Main loop blocked? | CAN ISR can execute? |
|---|---:|---|---|---|
| `STORE_Begin()` (`store.c:573`) | µs (alloc_run scan ≤ ENT_MAX entries) | yes | briefly | yes |
| `STORE_Data()` without a page boundary (`store.c:689-743`) | tens of µs (CRC loop over 6 bytes) | yes | briefly | yes |
| `STORE_Data()` at a page boundary → `NAND_WritePage` | **≈ 0.9-1.2 ms** | **yes** — no `cpsid` in `nand.c`/`store.c` | yes | **yes** (drains to ring; ~4 frames back-to-back) |
| `STORE_Tick()` → `NAND_EraseBlock` | **≈ 2.5-3.3 ms** | **yes** | yes | **yes** (~12 frames back-to-back into 31 slots) |
| `STORE_End()` tail page | ≈ 0.9-1.2 ms | yes | yes | yes |
| `STORE_End()` `dir_commit` (erase + program + read-back) | ≈ 3.5-4.6 ms | yes | yes | yes |
| `STORE_End()` total | **≈ 4.5-5.8 ms** | yes | yes | yes (ring absorbs ~20 frames) |
| `STORE_Abort()` (`store.c:855`) | < 1 µs, no NAND | yes | no | yes |
| `NAND_ReadPage` via `STORE_ObjRead` (READ, fonts) | ~45 µs for 6 B; ~0.1-0.3 ms for 512-2048 B | yes | yes | yes |
| `NAND_StreamToLCD` | per 2 KB chunk: ~44 µs + 2048 × 2 BSRR writes ≈ 0.3-0.5 ms plus LCD strobes | yes | yes | yes |
| `CFG_SetGen` → `cfg_write_gen` | ~80-140 µs | **NO** (`__disable_irq`) | yes | **NO** |
| `CFG_Save` on a full page | **20-40 ms** (datasheet) | **NO** | yes | **NO** — FIFO0 overruns |

**Direct answer:** a block erase or page program **cannot** prevent CAN RX from executing beyond the FIFO0 capacity window — they never disable interrupts and the ISR keeps copying into the ring; the longest of them (≈ 5.8 ms for the whole of `STORE_End`) is inside the 6.88-8.06 ms the 31-slot ring covers, and far inside the ~150-190 ms it covers at the uploader's real cadence. The only operation that blocks CAN RX beyond the window is the **flash** page erase in `config.c`, not NAND. [SAFE for NAND; RISK for flash]

---

## 5. Task 3 — NAND erase / program / commit ordering (proof from source)

State machine: `s_upState ∈ {UP_IDLE(0), UP_PREP(1), UP_READY(2)}` (`store.c:149-155`), `s_upBlocks` planned blocks, `s_upErased` done (`store.c:639-641`), `s_upBuf[2048]` / `s_upFill` (`store.c:112-113`, `board.h:103`).

| # | Claim | Proof | Verdict |
|---|---|---|---|
| 1 | No page is programmed before its destination block is erased. | The only upload page-program sites are `STORE_Data` (`store.c:731-741`) and `STORE_End` (`store.c:785-790`). `STORE_Begin` sets `UP_PREP` (`:641`); only `STORE_Tick` advances `s_upErased` and only sets `UP_READY` when `s_upErased >= s_upBlocks` (`:683-686`). In `STORE_Data` the guard `if ((uint32_t)(s_upFill + len) > NAND_PAGE_SIZE && s_upState != UP_READY) return 6;` (`:719-720`) runs **before** the copy loop. **Hole found:** the comparison is strict `>` while the program trigger is `>=` (`:731`). A frame that fills the buffer *exactly* (`s_upFill + len == 2048`) is therefore not refused, and this is reachable: 2048 = 6×341 + 2, so the **last (clamped) frame of any object whose length is a multiple of 2048** carries `len = 2` and lands on `s_upFill = 2046 → 2048`, programming a page. It is safe only because the plan finishes long before frame 341 (see row 2) and because `STORE_End` refuses unless `UP_READY` (`:764-774`). Formally: **proven only under the timing argument, not by the guard itself.** | **proven with a guard off-by-one** [DEFECT, defence-in-depth] |
| 2 | `STORE_Data()` cannot write into a block whose erase is pending. | While `UP_PREP`, frames that *cross* the page boundary are refused (`return 6` → handler `STORE_Abort` + `ack(1,6)`, `proto.c:638-648`); frames that fit in RAM are only buffered. `STORE_Tick` is the sole erase caller and runs once per main-loop pass **between** frame drains (`proto.c:2040`), never from the frame handler, so an erase can never interleave with a `STORE_Data` page program. `s_upState` never returns to `UP_PREP` within a transfer (`STORE_Begin` is the only writer and aborts any previous upload first, `store.c:575-576`). The plan completes in `blocks` passes (≤ 10 for the 1.2 MB background, ≤ 11 before the buffer can fill, `store.c:136-142`), so `UP_PREP` cannot still hold at frame 341 unless the main loop is stalled ~1.7 s — in which case the ring has already dropped frames. The residue is the exact-fill case in row 1: **the condition `s_upState != UP_READY` is not re-tested at the `NAND_WritePage` call site (`store.c:731-738`).** | **proven inside the reachable envelope; guard incomplete** |
| 3 | `STORE_End()` waits for every pending erase and page-program operation. | There is no asynchronous NAND operation: every erase/program/read is a synchronous, blocking call (`nand.c:299-339`). "Pending erase" is exactly the un-finished plan, and `STORE_End` refuses unless `UP_READY` (`store.c:764-774`), zeroing the upload state and returning 6. | **proven** |
| 4 | The final partial page is flushed before commit. | `if (s_upFill && NAND_WritePage(s_upBuf, s_upStart + (s_upWritten / NAND_PAGE_SIZE), 0, s_upFill) != NAND_OK) { s_upOn = 0; return 6; }` (`store.c:785-790`) precedes entry construction (`:792-799`), `dir_put` (`:816`) and `dir_commit` (`:819`). A failure here returns without committing. | **proven** |
| 5 | CRC is checked against the complete object. | Running CRC-32 over every byte accepted into the buffer (`store.c:726-728`); length check `s_upWritten + s_upFill != s_upLen → 5` (`:775-779`); value check `(s_upCrcRun ^ 0xFFFFFFFF) != s_upCrc → 5` (`:780-784`). Both are **before** the tail-page program and before any directory write. The expected CRC comes from `OP_BEGIN f[4..7]` (`proto.c:502-503`) or, for `BEGIN2`, from `OP_END f[1..4]` via `STORE_SetExpectedCrc` (`proto.c:734-738`, `store.c:748-752`). | **proven** (note: the CRC is over the bytes in RAM/NAND at that moment; the tail page is programmed *after* the CRC check, and `dir_commit` reads the directory back, but the object pages themselves are **not** read back and compared. A silently mis-programmed full page that still reports `ST_READY` would be undetected. [RISK, very low: status-bit checking only]) |
| 6 | The directory entry is committed only after all object data are safely programmed. | `dir_put(&e)` → `dir_commit()` (`store.c:816-819`) happens after the tail page. `dir_commit` writes the **other** copy: `NAND_EraseBlock(other block)` → `NAND_WritePage(other page)` → `NAND_ReadPage` byte-for-byte compare (`store.c:423-454`); it flips `s_slot` and the busy-set roles only after the compare passes (`:456-469`). | **proven** |
| 7 | A failed operation preserves the previous committed object. | (a) The new run comes from `alloc_run()`, which refuses any block-aligned range overlapping a page range named by **either** valid directory generation (`store.c:540-570`, `:191-208`, `s_genLive`/`s_genOld` bookkeeping `store.c:79-105`, `:381-394`). So the old object's pages are never erased or programmed by a new upload, independent of how the new upload ends. (b) A failed `dir_commit` leaves the previously-live copy untouched (the other copy is the one erased/re-written); on failure `dir_commit_failed()` merges the new ranges into `s_genOld` so nothing is re-used, and `STORE_End` restores the RAM directory entry/count/`nextPage` from the snapshot taken before `dir_put` (`store.c:807-838`). (c) `STORE_Abort()` issues no NAND command; a partly-erased run is unreferenced and idempotently re-erasable (`store.c:859-866`). | **proven** |

**Any guarantee that could NOT be proven?** Only the weaker point in (5): object pages are verified by the controller's status byte at program time (`nand.c:71-80`) and by the CRC of the bytes the node *received*, not by reading the pages back from NAND before the commit (unlike the directory page, which is read back at `store.c:444-454`). This is a deliberate design choice (a read-back of 1.2 MB would cost seconds); it is recorded here as a residual risk, not as an ordering violation.

---

## 6. Task 4 — DATA sequence and recovery

### 6.1 The code being exercised (`proto.c:511-662`)

```
if (s_srcCan && !session_alive())        ack(1, NAK_NO_SESSION=10); return;      (529-533)
if (!xfer_owner_ok())                    ack(1, 7); return;                      (539-543)
if (s_pendOn) { objIdx = payload[4]; rc = STORE_Begin(...); s_pendOn = 0;
                if (rc) { clear transfer; ack(1, rc); return; } }                (547-587)
if (!STORE_Busy())                       ack(1, 7); return;                      (588-592)
want = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);                               (607)
if (seq != want) {                                                               (609)
    if (s_gapGate) { ack(1, 9); return; }                                        (611-619)
    if (STORE_Uploaded() != 0 && seq == (uint8_t)(want - 1u)) { ack(0, want); return; }  (626-630)
    /* otherwise fall through: resync and store */                                (631)
}
if (session_alive()) session_touch();                                            (637)
rc = STORE_Data(payload, 6);  if (rc) { STORE_Abort(); ack(1, rc); return; }     (638-648)
s_seqExpect = (STORE_Uploaded() / 6u) & 0xFF; s_dataCount++;                     (654-655)
if (s_dataCount >= 16) { s_dataCount = 0; ack(0, s_seqExpect); }                 (656-660)
```

`want` is derived from the store's accepted byte count, not from a protocol counter (`proto.c:593-607`), so it is always exactly "the next frame index the node can accept contiguously".

### 6.2 Fault matrix

"Gate" = `s_gapGate`. Recall: the V3.6 uploader never sends `OP_PROGRESS`/`OP_ARM` (`grep` over `lcd-can-v36-upload.js` finds no `0x09`/`0x0A`), and `OP_BEGIN` clears the gate (`:506`), so for this host the gate is **0**; `BEGIN2` does **not** clear it (§6.4), so a node previously exercised by a UART host could have it set.

| case | gate = 0 (the V3.6 uploader's world) | gate = 1 |
|---|---|---|
| expected `seq == want` arrives | stored; **no per-frame ACK** — a status-0 frame only every 16 accepted frames with `detail = uploaded/6 & 0xFF`; otherwise silence | identical |
| previous `seq == want-1` repeated (duplicate), `uploaded != 0` | **ACK `ack(0, want)`, NOT stored** (`:626-630`). Confirmed safe against double-append. Note `detail` is 0 when `want == 0` (i.e. at every 256-frame wrap) so it is byte-identical to `ack(0,0)` | **NAK 9** (`:617`); frame not stored |
| duplicate at offset 0 (`uploaded == 0`) | treated as a resync and **stored** (the guard `STORE_Uploaded() != 0` deliberately allows a legacy sender whose first frame is `seq 255`) | **NAK 9** |
| future `seq` (one or more frames lost before it) | **silently stored** as the next contiguous frame (resync). The stream shifts by 6 bytes per lost frame; no NAK is emitted. At `END` the length check fails first (`s_upWritten + s_upFill != s_upLen`, `store.c:775-779`) → `ack(1,5)` → host re-sends the **whole object** | **NAK 9** immediately (`:617`), the accepted prefix stays contiguous |
| one DATA frame lost | = future case above: silent shift, detected only at `END` (NAK 5) → whole-object retry | NAK 9 on the next frame after the gap |
| two DATA frames lost | same as one, twice the shift, same `END` outcome | two NAK 9s (one per mismatch) until the host resends |
| duplicate arrives after a progress ACK | same as "previous repeated": `ack(0, want)`, not stored — regardless of whether the last ack was 16 frames ago | NAK 9 |
| sequence wraps 255 → 0 | `want`, `want-1`, `s_seqExpect` are all `uint8_t` arithmetic (`:607, :626, :654`); a 1.2 MB object = 204 962 frames wraps ~800 times and the comparison is correct across the wrap. The host increments `s = (s + 1) & 255` (`lcd-can-v36-upload.js:461`) | identical |
| DATA with no transfer open | `ack(1,7)` | `ack(1,7)` |
| DATA after session expiry (CAN) | `ack(1, 10)` (NAK_NO_SESSION) (`:529-533`) | same |

### 6.3 Can the host detect a future-sequence drop during the burst?

**No — only at `END`.** Between the burst and the verdict the host only looks at `status == 1` frames (`lcd-can-v36-upload.js:462-467`); `detail` of the periodic `ack(0, …)` is never inspected. Because the gate is 0, a lost DATA frame produces no NAK at all; the first observable failure is `ack(1,5)` at `END` (or, for an object whose byte length is not reached, the same length check). The only way the node would localise the loss is the V2.55/V2.56 mechanism the uploader does not use: `OP_PROGRESS` (`proto.c:1140-1170`) to learn `STORE_Uploaded()` and resume from there. So today **one lost DATA frame costs the whole object** — 204 962 frames for the 1.2 MB background. [DEFECT, recovery capability unused]

### 6.4 The `s_gapGate` state leak [DEFECT]

| path | clears `s_gapGate`? | source |
|---|---|---|
| `OP_BEGIN` | **yes** (`s_gapGate = 0`) | `proto.c:506` |
| `OP_BEGIN2` | **no** — absent from the block | `proto.c:664-691` |
| `STORE_Begin` refusal inside `OP_DATA` | yes | `proto.c:582` |
| `OP_ABORT` | **no** | `proto.c:891-896` |
| `OP_TARGET` pre-emption of an open transfer | **no** | `proto.c:1008-1017` |
| `session_tick()` expiry | **no** | `proto.c:272-280` |

Set sites: `OP_ARM` (`:918`) and `OP_PROGRESS` when a transfer is open (`:1153-1154`). Consequence: once a host has sent `OP_PROGRESS` or `OP_ARM` in some transfer, the node behaves as a "resumable" node for a later `BEGIN2` object (or after an abort/pre-empt/expiry) and answers NAK 9 to the first non-next frame instead of resyncing — which is the *better* behaviour, but it is not what the reference document states ("armed only after a sender has asked OP_PROGRESS in THIS transfer", `CAN_V36_UPLOADER_ALGORITHM.md:146`), and it is a state leak across sessions. Latent for the tools in this repository: no host inspected sends `0x09` or `0x0A` (`tools/lcd-can-v36-upload.js`, `tools/lcd-upload.js`, `tools/lcd-upload-uart.ps1` — grep found none).

---

## 7. Task 5 — PING primer timing (`tools/lcd-can-v36-upload.js`)

### 7.1 The code

```js
195 function send(id, bytes) { sock.write(U.slcanLine(id, bytes) + '\r'); ... }   // no await, no pacing
205 async function prime() { send(0x2A0, [0x01,0,0,0,0,0,0,0]); await sleep(25); }
...
455 let s = 0, sent = 0, nak = null, mark = cursor();
456 for (let off = 0; off < len && !nak; off += 6) {
457   if (sent % opt.burst === 0) await prime();     // burst = 12 (default)
458-460   build 6-byte frame, send(0x2A0, fr)
461   s = (s + 1) & 255; sent++;
462   if (sent % opt.burst === 0) {
463     await sleep(opt.gap);                        // gap = 6 ms (default)
464-466   scan frames since 'mark' for status 1
467   }
468 }
471 await sleep(opt.gap);
472 c = cursor();
474 await prime();                                   // before END
475-477 send END
```

`prime()` is called: before each `BEGIN` (`:406`), at the **top** of every 12-frame burst (`:457`), before `END` (`:474`) and once per second in the settle loop (`:511`).

### 7.2 Timing diagram (one steady-state burst; times from the JS's own sleeps, not measured on the wire)

```
 bus      t (ms, relative)
 ---      -------------------------------------------------------------
 DATA#11  t0-6            last DATA of the previous burst (sent t0-6 .. t0-3)
  sleep(opt.gap=6)  →     t0
 PING     t0              prime(): send(PING)                       (457/205)
  sleep(25)          →    t0+25
 DATA#0   t0+25 (+ Δ1)    first DATA of the new burst               (460)
 DATA#1   +222..260 µs    (frames go out back-to-back: no await between sends)
 ...
 DATA#11  t0+25+ 11×222..260 µs ≈ t0+27.4 .. t0+27.9
  sleep(6)           →    t0+33.4 .. t0+33.9
 PING                     (next burst)
 DATA#0   +25 ms          ...
```

Δ1 = JS event-loop/socket dispatch (sub-millisecond to a few ms; not measured here). The two gaps that matter:

| interval | value | determined by |
|---|---:|---|
| preceding DATA → PING | **≥ 6 ms** | `sleep(opt.gap)` at `:463` followed by the loop top's `prime()` at `:457` |
| PING → first DATA after it | **25 ms + Δ1** | `await sleep(25)` at `:205` inside `prime()` |
| last DATA of the object → END's PING | 6 ms | `:471` |
| END's PING → END | 25 ms + Δ1 | `:474-475` |
| last PING of settle → APPLY | **~425 ms** (the settle loop's final `sleep` remainder, no prime) | `:506-513`, `:623-625` |

### 7.3 Does the primer protect the first DATA frame?

**Yes, by construction:** the first DATA frame of every burst is transmitted 25 ms after a PING, so it is never the first frame after the ≥25 ms quiet interval — the PING is. The PING itself follows the previous DATA by ≥ 6 ms (not a long silence), except for the very first PING of an object, which follows the BEGIN answer/`sleep(1000×(t+1))` (≥1 s) and is intentionally the sacrificial frame.

Two caveats, both about the **premise**, not about the ordering:

1. The premise "the bridge drops the first frame after a quiet gap" (`:201-204`) has no source in this repository — the dongle firmware is a separate project, and the frame-integrity diagnostics of 2026-12-16 (`diag3`/`diag4`/`diag6`) attribute the observed loss/doubling to the node's `fifo_drain()` (`CAN_V36_UPLOADER_ALGORITHM.md:76-78`). Whether the bridge drops frames at all, and what quiet time triggers it, is **[MISSING]** evidence.
2. If the bridge's rule were a timer on *received* frames rather than a one-shot after idle, a 6 ms gap would not be long enough to arm it, or — conversely — a dropped PING would make the DATA at +25 ms "first after a gap" again. The bench runs show single bursts arriving after the primer, which is consistent with the primer working; they do not prove the mechanism.

**Cost of the primer:** 25 ms of dead time per 12 frames. 12 frames occupy ≈ 2.7-3.1 ms of bus time, so the JavaScript-side cycle is `sleep(6) + prime(25) + burst(3.1)` ≈ **34 ms per 12 frames** ≈ ≤ 350 frames/s ceiling from the sleeps alone (the ~193 frames/s measured on the bench, i.e. ≈ 62 ms per burst, spends the remaining ≈ 28 ms outside the JS sleeps — dongle TX queueing / SLCAN buffering, which is [MISSING] in this repository). Versus ≈ 1 900-2 000 frames/s the bus could carry back-to-back, the primer is the dominant cost of an upload; the 1.2 MB object at ≈ 193 frames/s takes ≈ 204 962 / 193 ≈ 1 060 s ≈ 17.7 minutes, against ≈ 1.8 minutes of pure bus time. If the `fifo_drain` fix removes the real loss mechanism, whether the 25 ms sleep can be shortened is a bench question, not a source question. [UNPROVEN]

---

## 8. Task 6 — ACK correlation

### 8.1 What an answer frame contains

`send_frame(status, detail, payload[6])` (`proto.c:291-325`) and `ack(status, detail)` (`:327-330`) build exactly `[status, detail, payload0..5]` on 0x2A1. **There is no opcode echo, no sequence number, no session id, no transaction id** in any answer:

| answer | status | detail | payload | where |
|---|---:|---|---|---|
| PING → IDENT | 2 | 0 | model, ver-minor, 3, objmask, mapcount, mode | `proto.c:464-472` |
| BEGIN / BEGIN2 accepted, END committed, APPLY done, ABORT done, ARM armed, duplicate DATA | **0** | **0** (duplicate DATA: `want`, which is 0 at every 256-frame boundary) | zeros | `:508, 690, 757, 782, 896, 920, 628` |
| DATA progress | 0 | `uploaded/6 & 0xFF` | zeros | `:656-660` |
| any NAK | 1 | error code (1, 5, 6, 7, 8, 9, 10, 11, …) | zeros | `ack(1, rc)` throughout |
| READ data | 3 | 0 | 6 object bytes (**no offset**) | `:372` |
| READ end | 0 | 0 | zeros | `:389` |
| PROGRESS | 5 | 0 | bytes LE32, open, 0,0,0 | `:1148-1168` |
| session answers | 0x8B | `SES_*` | zeros | `ack(STS_SESSION, …)` |

No answer can therefore be tied to a request except by **arrival order and the time window**.

### 8.2 How the host matches replies

Every wait is chronological: `cursor()` returns the monotonically increasing `seq` assigned at parse time (`lcd-can-v36-upload.js:157, 189, 206`), and each wait filters `frames.filter(f => f.seq > c && ...)` (`:280, 409, 464, 489, 547, 628`). The predicates are only *shape* predicates (`b[0] === 2`, `b[0] === 0x8B || b[0] === 1`, `status 0/1`). `frames[].at` is the time the TCP line was parsed, not when the node transmitted it.

So the cursor and quiet logic give **chronological filtering, not causal correlation**. One TCP connection delivers the node's answers in transmission order (a newer answer can never overtake an older one), so the "last status-0/1 frame in the window" really is the newest answer received — the failure mode is not re-ordering, it is **loss of the real answer combined with an older, same-shape answer inside the window**.

### 8.3 Concrete miscorrelation timelines

**(A) A stale `ack(0,0)` accepted as the BEGIN / END answer.**

```
t=0        node emits the 16th-frame DATA progress ack of a wrapped block:
           detail = uploaded/6 & 0xFF = 0            -> bytes 00 00 ...  (identical to ack(0,0))
t=+6 ms    uploader sleeps gap, primes (PING, 25 ms), sends BEGIN (or END)
           the request frame is lost on the wire -> node never answers
t=+25 ms   the window opens (c = cursor()); the stale 00 00 ... is parsed inside it
t=+1.0 s   no further status-0/1 frame arrives:
             BEGIN window -> "BEGIN answered ... ack(0,0)"      **false accept**
               -> DATA stream hits a node with no transfer: ack(1,7) each frame
               -> uploader: "DATA: NAK 7 - retrying the object"  (recovers; cost: one burst)
             END window   -> quiet x2 -> end = 00 00 -> "committed (END ACK)"   **false success**
               -> host moves on; node still has the transfer OPEN (s_upOn = 1) until the next BEGIN aborts it
```

The uploader documents this hazard for END (`:478-485`) and defends by taking the **last** frame and requiring 1 s of quiet — that protects against taking a wrapped ack that arrives *before* the real END ack, but not against the END ack **never arriving**.

**(B) A delayed BEGIN answer accepted as another BEGIN's answer.** The node can answer a BEGIN seconds late (it is inside the 3 s post-commit reload, `main.c:614-626`): the answer of the attempt sent at t lands in the next attempt's window (BEGIN retries are 1/2/3… s apart, `:408`). Benign here — the answer really is a BEGIN accept — but it shows the window cannot tell the two apart.

**(C) A stale NAK inside the DATA window.** `mark = cursor()` is taken at `:455` *before* the first burst, so any `status == 1` frame still in flight from the *previous* attempt aborts the new attempt immediately (`:464-466`). Cost: one extra full retry; no corruption.

**(D) APPLY.** `ap` collects any status-1 or status-0/detail-0 frame in the 900 ms window after APPLY and takes the last (`:628-632`): an END ack or a duplicate-ack `ack(0,0)` that arrives after `c` is byte-identical to APPLY's answer → APPLY reported ACK although APPLY was lost. The converse defect (unprimed APPLY, §0 item 8) makes a lost APPLY more likely in the first place.

**Summary.** The protocol carries no request/response correlation at all; the cursor + quiet-window heuristics are the only defence, and they fail in the "answer lost, older same-shape frame inside the window" case. The failure is self-limiting for BEGIN/DATA/APPLY (the next NAK or the next command exposes it) but can produce a **silent false "committed"** for END, because nothing after END re-reads the node's state (APPLY only re-establishes the session and does not report committed objects). [DEFECT]

---

## 9. Task 7 — READ / download

### 9.1 Node state machine (`proto.c:785-861`, `:343-391`, `:2005`)

| aspect | behaviour | source |
|---|---|---|
| request | `0x2A0 [0x06, kind, index, off_hi, off_mid, off_lo, len_lo, len_hi]`; `off` 24-bit, `len` 16-bit | `proto.c:840-843` |
| gates | on CAN: `session_alive()` else NAK 10; refused if `s_xferOn || s_rdOn` (NAK 7); range validated against `STORE_ObjLen()` — missing/empty object, `off > len`, `off == len && len != 0`, `off + len > objLen` → NAK 7, **no clamping** | `:805-814`, `:846-851` |
| arming | stores `s_rdKind/Idx/Off/Left`, `s_rdOn = 1`, calls `read_tick()` once in the same pass | `:853-858` |
| frames per pass | **at most `READ_CHUNKS = 6`** status-3 frames (36 payload bytes), each a separate `STORE_ObjRead` (one `NAND_ReadPage`) + `send_frame` | `:343, 349-384` |
| per-pass cost | 6 × (~45 µs NAND read + `send_frame` ≈ 98 µs UART echo + up to ~260 µs `ican_tx` wait) ⇒ **typically < 0.5 ms, worst ≈ 2.4 ms** | `store.c:958-984`, `nand.c:276-297`, `ican.c:828-861`, `proto.c:311-314` |
| completion | last chunk followed by `ack(0,0)` in the same `read_tick()` call | `:386-390` |
| failure | `STORE_ObjRead != 0` → `s_rdOn = 0; ack(1,6)` (used to answer `ack(0,0)` — fixed) | `:365-370` |
| pacing / flow control | **none**. No host ACK, no window, no pacing on request; the node simply calls `read_tick()` once per main-loop pass (`PROTO_PollCan`) and lets `ican_tx` throttle by waiting for a free mailbox | `:2005`, `ican.c:834-848` |
| sequence / CRC in replies | **none**: a status-3 frame is `[3, 0, 6 bytes]` — no offset, no index, no CRC | `:372` |
| slow host / full mailboxes | `ican_tx` spins up to `budget = 130·(72e6/1000)/(kbps·26)` = **720 iterations ≈ 260 µs at 500 kbit/s**, then returns 0 and `ICAN_Send` **drops the frame** (`s_txNoMailbox++`, no retry, `ican.c:839-846, 863-896`) | `ican.c:810-826, 843-848` |
| overlap | refused while `s_rdOn` or `s_xferOn` (`:810-813`); `s_rdOn` cleared in `PROTO_Init()` (`:1515`) | ✓ |
| session expiry mid-read | **not re-checked**: `read_tick()` has no `session_alive()` test, so a READ armed under a live session keeps emitting status-3 frames after the 5 s session expires (up to 65 535 B / 6 per pass ≈ 1 821 passes) | `:349-391` [DEFECT, low] |
| boot/other callers | `STORE_ObjRead` is also used by `FONT_Load`, `LAYOUT_LoadAll`, `STORE_MapLoad` etc. — those are main-loop, not CAN-driven | grep `STORE_ObjRead` |

**Max frames per main-loop pass:** 6 (plus, in the same pass, the `ack(0,0)` when the read ends — 7 sends). For a 65 535-byte request that is 10 923 frames over ≈ 1 821 passes.

**Behaviour when the host misses / drops a frame:** the node never knows. It has already sent it and moved on (`s_rdOff += 6`), the frames carry no offset, and there is no retransmission. The host receives a stream that is **missing one 6-byte chunk** and cannot tell where; everything after it is misplaced by 6 bytes. There is no CRC over the download. The only detectable symptom is a chunk count/length mismatch at the end.

### 9.2 Host side

* **CAN/SLCAN READ: does not exist in this repository.** `tools/lcd-can-v36-upload.js` implements PING/TARGET/UID/BEGIN/BEGIN2/DATA/END/APPLY only — there is no `0x06` frame builder anywhere in `tools/*.js` (verified by grep) and no READ path in `Lcd_node_gui/*`.
* **UART host implementations (both exist, both use the serial carrier only):**
  * `tools/lcd-read-obj.ps1` — opens the COM port at 921 600, writes `A5 06 kind idx off(3) len(2)`, then for up to 4 s collects every byte that follows an `0xA5` with status 3 (`$buf[$i+3 .. $i+8]`), stops on the **first** status-0 frame, prints `NAK n` on status 1. **No sequence check, no CRC, no pacing.** `len` max 65 535, `off` 24-bit (lines 33-77).
  * `tools/lcd-upload-uart.ps1:395-416` `Read-Object` — same idea, used to inspect a BGD1 header after an upload.
* Neither of them sends anything while the node is streaming (no acknowledgement), and both stop at the first status-0 frame — which over UART is the READ's own `ack(0,0)` (the `PROTO_PollCan` session/other acks are not generated on a serial-only host), so the "first status 0" is safe there; on CAN it would not be.

### 9.3 Verdict

READ over CAN is **not usable as a verified download channel** today: bounded per pass and safe for reception up to the mailbox budget, but with no per-frame sequence, no CRC, no retransmission and silent drops from `ICAN_Send`; and the only host code that uses OP_READ is UART-only. [DEFECT for integrity; SAFE for node reactivity — 6 chunks ≈ ≤ 2.4 ms per pass is well inside the receive budget]

---

## 10. Findings ranked by severity

| id | finding | class | location | effect | evidence |
|---|---|---|---|---|---|
| **F1** | `fifo_drain()` re-tests `FMP0` after `RFOM0`; the stale read makes the loop copy the same mailbox twice | **[DEFECT]** | `ican.c:512-518`, `:578` | one frame lost + one duplicated per event → the 0/2 pattern; corrupts the DATA sequence stream; also applies to control frames | source + measured (`diag4`: `drmax=2`, `drulti=418`, `rx=836=2×418`); the snapshot variant (`diag6`) fixes it but is compiled only under `DIAG_TRACE && CAN_DRAIN_SNAPSHOT` (`ican.c:489-491, 502-522`) |
| **F2** | Production build does not contain the verified FIFO0 fix | **[DEFECT]** | `ican.c:489-522` | the fix exists in the tree but not in `firmware_4/out/*.bin` production | source guard |
| **F3** | `CFG_Save()` performs a **flash page erase with interrupts disabled** | **[RISK]** | `config.c:363-381` → `209-217` | 20-40 ms with PRIMASK=1: FIFO0 overruns, CAN ISR cannot run; a stream in flight loses ~80-150 frames | source path proven; duration from STM32F1 datasheet; never observed (page not full on the bench) |
| **F4** | Answer frames carry no request/response correlation; the host matches by cursor + window only | **[DEFECT]** | `proto.c:291-325`; `lcd-can-v36-upload.js:206, 280, 409, 464, 489, 628` | a lost END answer can be replaced by a byte-identical wrapped progress `ack(0,0)` → silent false "committed"; BEGIN/DATA/APPLY misreads are self-recovering | source (timeline in §8.3) |
| **F5** | A lost DATA frame is silently resynced (gate = 0) → object fails only at END, whole-object re-send | **[DEFECT]** | `proto.c:609-631`; uploader never sends `OP_PROGRESS` | one lost frame on a 1.2 MB object costs ~17 min of re-send | source |
| **F6** | `s_gapGate` is not cleared by `OP_BEGIN2`, `OP_ABORT`, TARGET pre-emption or session expiry | **[DEFECT, latent]** | `proto.c:664-691, 891-896, 1008-1017, 272-280` | a node once used by a resume-capable host gates later large objects; contradicts the reference doc | source; no host in repo sends 0x09/0x0A |
| **F7** | The `STORE_Data` page-boundary guard uses `>` against a `>=` trigger; the exact-fill frame (last frame of a length ≡ 0 mod 2048 object) is not refused | **[DEFECT, defence-in-depth]** | `store.c:719-720` vs `:731` | formally a page could be programmed while `UP_PREP`; unreachable in practice (plan finishes in ≤ 11 passes) | source + arithmetic (§5 row 1-2) |
| **F8** | Uploader does not prime `APPLY` (the first frame after ~425 ms of quiet) | **[DEFECT]** | `lcd-can-v36-upload.js:506-513, 623-625` | if the bridge really drops the first frame after a gap, APPLY is the one command exposed: no apply, exit 1 after a complete upload | source |
| **F9** | Uploader comment "a PING every second keeps the session alive" is false; `OP_PING` never touches the session | **[DEFECT, docs + logic]** | `lcd-can-v36-upload.js:504-505`; `proto.c:451-474`, `:77` | harmless at default `--settle 3500` (END touched 3.5 s earlier, 5 s window); `--settle > 5000` → BEGIN NAK 10 → reopen | source |
| **F10** | READ replies have no offset/sequence/CRC and `ICAN_Send` drops silently | **[DEFECT]** | `proto.c:349-391`; `ican.c:863-896` | a download cannot be verified; a lost frame silently shifts the rest; no CAN host exists anyway | source |
| **F11** | READ is not re-authorised after arming; a read outlives its session | **[DEFECT, low]** | `proto.c:349-391` | up to 1 821 passes of status-3 frames after the session died | source |
| **F12** | A repaint can start inside an upload during the uploader's own retry silences (gate opens after 1.5 s quiet; `sleep(2500)` in the BEGIN retry) | **[RISK]** | `main.c:628`, `proto.c:2311-2320`; `lcd-can-v36-upload.js:444` | ~490 ms of paint blocks the main loop; frames arriving during it overflow FIFO0+ring | source arithmetic; not reproduced |
| **F13** | `config.c` re-enables interrupts unconditionally (`__enable_irq`) instead of restoring PRIMASK | **[SAFE today]** | `config.c:246, 250, 322, 376, 381` | would break composability if ever called from a masked section; not the case today | source |
| **F14** | NAND reads rely on a fixed 44 µs delay with no status check | **[RISK, theoretical]** | `nand.c:89-108` | a read issued before tR elapsed would return wrong bytes undetected (S34ML tR ≤ 25 µs, so 44 µs is adequate) | source |
| **F15** | Uploaded object pages are never read back and compared before commit (only the status byte + the CRC of bytes received) | **[RISK, low]** | `store.c:731-741, 785-790` (contrast directory read-back `:444-454`) | a page that reports ready but holds wrong bits would be committed | source |
| **F16** | "Bridge drops the first frame after a quiet gap" is unproven in this tree; the priming sleeps cost ~17 min per 1.2 MB object | **[UNPROVEN]** | `lcd-can-v36-upload.js:201-205, 457` | slow uploads; possibly unnecessary once F1 is fixed | dongle source absent |
| **F17** | `PROTO_ServiceSession()` flash write happens in the same pass as the frame drain, ahead of the ACCEPT | **[SAFE]** | `proto.c:2077`, `2226` | ~80-140 µs with interrupts off — under one frame time, cannot lose a frame | source |
| **F18** | NAND erase/program/commit ordering | **[SAFE]** | §5 | all seven guarantees hold (with the F7 guard caveat) | source |

---

## 11. Reference index (file → line)

### `firmware_4/app/ican.c`
- `390-408` `MCR`/`BTR`/filter setup (filter 0 mask 0 = accept all → FIFO0) · `410` `IER = FMPIE0` only · `411-412` NVIC IRQ 20 priority 1
- `484-591` `fifo_drain()`: `495-500` FOVR0 · `502-510` snapshot (diag6 only) · `512-518` loop condition · `524-527` mailbox read · `529-540` decode · `542-549` DIAG counters (`diag_push`) · `556` `ican_ring_push` · `578` `RFOM0` · `581-590` DIAG stats
- `593-622` FIFO-ownership note (single drainer, PRIMASK save/restore, cost estimate) · `633-644` `USB_LP_CAN1_RX0_IRQHandler` (`636-638` USB first iff `ENABLE_MINI_USB`) · `659-671` `ican_irq_save/restore` · `679-716` `ICAN_Service` (`686` EnsureReady, `688-689` FMPIE0 re-arm, `693-694` unmasked early-out, `708-715` critical section) · `732-745` `ICAN_Pop`
- `810-826` `ICAN_TX_FRAME_BITS 130`, `ICAN_TX_CYCLES_PER_ITER 26`, budget formula · `828-861` `ican_tx` (mailbox scan, bounded spin, returns 0) · `863-907` `ICAN_Send` (drop + counter, no retry) · `1217-1250` `ICAN_SetRate` · `1261-1325` `ICAN_EnsureReady`

### `firmware_4/app/ican_ring.[ch]`
- `ican_ring.h:58` `ICAN_RING_QLEN 32` (31 usable) · `ican_ring.c:32-68` `push` policy (DATA dropped / control replaces newest / else overwrite) · `:70-78` `pop` · `:85-94` counters

### `firmware_4/app/proto.c`
- `59-64` transfer statics (`s_gapGate` at 64) · `77` `SESSION_MS 5000` · `203-224` `session_alive/touch/drop` · `257-283` `session_tick` (expiry; abort only for CAN-owned transfer)
- `291-325` `send_frame` (wire format; CAN first, then UART echo) · `327-330` `ack` · `343-391` `READ_CHUNKS 6` + `read_tick`
- `445` `handle_frame` · `451-474` `OP_PING` (no `session_touch`) · `476-509` `OP_BEGIN` (`504-506` clears `s_seqExpect`, `s_dataCount`, `s_gapGate`) · `511-662` `OP_DATA` (`529-533` session gate, `547-587` `STORE_Begin` on first frame, `588-592` `STORE_Busy`, `606-632` sequence gate, `626-630` duplicate ack, `637` touch, `638-648` `STORE_Data`, `654-660` 16-frame ack) · `664-691` `OP_BEGIN2` (no `s_gapGate = 0`) · `693-759` `OP_END` · `761-783` `OP_APPLY` · `785-861` `OP_READ` · `863-897` `OP_ABORT` (no `s_gapGate = 0`) · `899-921` `OP_ARM` (`918` gate = 1) · `923-1041` `OP_TARGET` (`1008-1017` pre-empt, no `s_gapGate = 0`) · `1043-1138` UID halves · `1140-1170` `OP_PROGRESS` (`1153-1154` gate = 1)
- `1204-1484` `PROTO_OnFrame` (`1209-1211` every frame counts, `1363-1372` 0x2A0 → `handle_frame` with `s_srcCan`, `1373-1426` 0x010 → `CFG_SetScene` at 1424)
- `1963-1990` `discovery_tick` · `1992-2121` `PROTO_PollCan` (`2000` DiagDump, `2003` discovery, `2004` session_tick, `2005` read_tick, `2013` ICAN_Service, `2015-2016` pop loop, `2040` STORE_Tick, `2077` ServiceSession) · `2131-2157` `PROTO_Poll` · `2196-2241` `PROTO_ServiceSession` (`2226` `CFG_SetGen`) · `2292-2320` `PROTO_Quiet` / `PROTO_QuietAll`

### `firmware_4/app/store.c` / `nand.c` / `nand.h` / `board.h`
- `board.h:103` `NAND_PAGE_SIZE 2048`, `:105` `NAND_PAGES_PER_BLK 64`, `:42, 73` `NAND_RB`
- `store.c:79-105` `s_genLive/s_genOld` busy-set bookkeeping; `:149-155` `UP_IDLE/UP_PREP/UP_READY`, `s_upBlocks`, `s_upErased`; `:191-208` `dir_img_overlaps`; `:339-398` `dir_load`; `:400-421` `dir_commit_failed`; `:423-470` `dir_commit`; `:540-570` `alloc_run`; `:573-645` `STORE_Begin`; `:657-687` `STORE_Tick` (`668` erase); `:689-744` `STORE_Data` (`719-720` guard, `731-741` page program); `:748-752` `STORE_SetExpectedCrc`; `:754-853` `STORE_End` (`764-774` UP_READY gate, `775-784` length/CRC, `785-790` tail page, `807-839` rollback); `:855-867` `STORE_Abort`; `:918-926` `STORE_Uploaded/UploadOpen`; `:946-949` `STORE_Busy`; `:958-984` `STORE_ObjRead`; `:986-993` `STORE_ObjToLCD`
- `nand.c:22` `NAND_TIMEOUT`; `:24-53` bus primitives; `:55-82` `nand_wait(loops)` (spin + status byte); `:89-108` `nand_wait_ready` (fixed 800-spin, always OK); `:110-121` `NAND_Init` (40000); `:276-297` `NAND_ReadPage`; `:299-320` `NAND_WritePage` (8000); `:322-339` `NAND_EraseBlock` (30000); `:370-420` `NAND_StreamToLCD`

### `firmware_4/app/config.c`, `main.c`, `uart.c`, `crep.c`, `usb.c`, `app.h`
- `config.c:10-11` `CFG_BASE 0x0800FC00`, `CFG_WORDS 256`; `:198-207` `cfg_program`; `:209-217` `cfg_erase_page`; `:237-252` `cfg_write_new`; `:283-324` `cfg_write_gen`; `:326-336` `scene_write_next` / `gen_write_next`; `:338-383` `CFG_Save`; `:407-419` `scene_append`; `:425-443` `CFG_SetScene`; `:465-494` `CFG_SetGen`
- `main.c:150-159` TIM4 init (1 ms, priority 3); `:161-168` TIM4 ISR (`msTimer++`); `:515-681` main loop (`524` PROTO_Poll, `564-575` K1/K2 → `CFG_Save()`, `604-605` `uploading`, `620-626` post-commit reload, `628-634` paint gate, `672-680` console beacon)
- `uart.c:18-37` USART1 init (921 600, RX interrupt, priority 2); `:39-55` RX ISR; `:84-127` `UART_Debug*` (suppressed while `PROTO_IsBusy()` unless `DIAG_TRACE`)
- `crep.c:33-34` TIM2 priority 1; `:39-90` TIM2 ISR
- `usb.c:769-…` `USB_IrqHandler` (`!s_up → return`, runaway guard); `:902-903` NVIC for the shared vector
- `app.h:13-28` `ENABLE_MINI_USB` default 0

### `tools/lcd-can-v36-upload.js`, `tools/lcd-read-obj.ps1`, `tools/lcd-upload-uart.ps1`
- `36-38` defaults (`burst 12`, `gap 6`, `tries 4`, `settle 3500`); `157-193` parser / `frames[]` / `seq` / BEL; `194-205` `send` / `prime`; `206-214` `cursor` / `dumpSince`; `273-286` `ask`; `288-391` `openSession`; `394-520` `putObject` (`402-434` BEGIN loop, `455-469` DATA bursts, `471-516` END wait, `506-513` settle); `623-639` APPLY + RESULT
- `lcd-read-obj.ps1:33-77` UART OP_READ client; `lcd-upload-uart.ps1:395-416` `Read-Object`

---

## 12. Recommended fixes (NOT implemented here)

Ordered by severity; each is stated as a change, not applied.

1. **(F1/F2) Promote the FIFO0 snapshot to unconditional code.** In `fifo_drain()` (`ican.c:484-591`), take `uint8_t fmpLeft = (uint8_t)(CAN1->RF0R & CAN_RF0R_FMP0);` once at entry and loop `while (fmpLeft)` decrementing — drop the `CAN_DRAIN_SNAPSHOT` guard (keep the `DIAG_TRACE` counters optional). With a snapshot, a frame arriving during the drain leaves `FMP0 != 0`, which re-raises the interrupt (FMPIE0) or is taken by the next `ICAN_Service()` pass; the re-test can only ever re-read the same mailbox. The snapshot form is the simplest and is the one bench-verified as `diag6`.
2. **(F3) Never hold interrupts off across a flash page erase.** Options: run `CFG_Save()`'s erase only when the bus is quiet (defer to the main loop under `PROTO_QuietAll(1500)`, like the post-commit reload), or drop `__disable_irq()` around `cfg_erase_page()` (on F1 the flash controller stalls the CPU fetch anyway, so the mask adds nothing) and move the erase away from the session-open path (boot / idle). At minimum, document the 20-40 ms deafness.
3. **(F4) Add a correlation field or a state re-read.** Cheapest wire-compatible change: make the node answer END with a non-zero `detail` on success (unused there today) and/or keep the progress ack's `detail` away from 0 (e.g. `(uploaded/6 & 0x7F) | 0x80`), which removes the byte-identical `ack(0,0)` ambiguity. A stronger fix is an explicit echo (e.g. the request opcode in `payload[5]`, free on every ack) with `ask()`/END/APPLY matching on it. Add a post-END verification query (or have APPLY report the last committed object) so a false "committed" is caught.
4. **(F5) Use the existing resume machinery from the uploader.** Send `OP_PROGRESS` (`0x09`) at the start of each object (or on the first NAK/timeout) and resume from `STORE_Uploaded()` instead of re-sending the object; at minimum react to a progress `detail` that stops advancing during long objects. The firmware side already implements the gate + `NAK 9` protocol (`proto.c:609-619`, `1140-1170`).
5. **(F6) Clear `s_gapGate` wherever a transfer starts or dies**: add `s_gapGate = 0` to `OP_BEGIN2` (`proto.c:687-689`), `OP_ABORT` (`:891-896`), the TARGET pre-emption block (`:1008-1017`) and `session_tick()` (`:272-280`).
6. **(F7) Close the guard off-by-one**: change `store.c:719-720` to `>=` (`(uint32_t)(s_upFill + len) >= NAND_PAGE_SIZE && s_upState != UP_READY`), or re-test `s_upState != UP_READY` immediately before the `NAND_WritePage` call at `:734` and return 6 there.
7. **(F8/F9) Uploader hygiene**: call `await prime()` before APPLY (or make APPLY the settle loop's final frame), correct the settle comment, and treat `--settle` > 4500 ms as requiring an explicit re-open or session refresh (PING does not refresh the session).
8. **(F10/F11) READ integrity**: carry the 24-bit offset (or a chunk counter) in the status-3 payload and a trailing CRC/length in the closing ack; re-check `session_alive()` inside `read_tick()` for CAN-armed reads; have the node re-send or at least report a frame `ICAN_Send` could not queue.
9. **(F12) Make the paint gate aware of an upload in progress**: while `PROTO_IsBusy()` is true, require a quiet time larger than the uploader's own retry silence (3 s > 2.5 s), or shorten the uploader's retry wait below the gate.
10. **(F13) Use a PRIMASK save/restore in `config.c`** (the same inline-asm pair as `ican.c:659-671`) instead of `__enable_irq()`.
11. **(F14/F15) Optional hardening**: decide explicitly whether an object page read-back is worth its cost at commit (probably not, given the CRC + status byte, but record the decision), and keep the NAND read timing margin documented.
12. **(F16) Re-measure the priming need after F1 ships**: run with a shorter prime sleep (or none) and watch the node's DIAG counters (`drni / drmax / drulti / rx / qfull / ldata`) to see whether the bridge loses anything at all; only then decide whether the 25 ms sleep can be reduced.

---

### Classification summary (as requested)

| class | items |
|---|---|
| **confirmed defect** | F1, F2, F4, F5, F6, F7 (guard off-by-one), F8, F9, F10, F11 |
| **confirmed safe** | §2.5 single-drainer model · §2.6 ring vs 12-frame burst · §4.3 NAND ops do not block the CAN ISR · §5 ordering guarantees 1-7 · F13 (today) · F17 · §7.3 primer ordering |
| **unproven risk** | F3 (flash erase duration from datasheet, not measured) · F12 (paint during the retry silence) · F14, F15 (fixed tR; no object read-back) · §2.2 USB-before-drain when `ENABLE_MINI_USB=1` |
| **missing evidence** | dongle/SLCAN bridge source (the "first frame after a gap" rule and the ~28 ms extra per burst) · measured (not derived) NAND and flash timings on this board · any host READ-over-CAN implementation (none exists) · a bench run that reaches a full settings page (F3) |
