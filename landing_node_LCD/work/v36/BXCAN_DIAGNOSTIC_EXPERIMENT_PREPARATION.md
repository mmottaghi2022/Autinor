# V3.6 — bxCAN receive diagnostic experiment: preparation

**Date:** 2026-12-15
**Scope:** `landing_node_LCD/firmware_4` (V3.6), `landing_node_LCD/work/v36/images/B-500k-diag-full.bin`,
the `DIAG_TRACE` instrumentation in `ican.c` / `proto.c`, and a capture procedure for four PING frames on COM5.
**Follows:** `work/v36/STM32_BXCAN_FIFO0_DUPLICATE_DISPATCH_AUDIT.md` (the source audit; its §7 proposed this
experiment and its §6 left the 0/2 cause open).
**New files (2):** this report, and `work/v36/diag_ping_capture.ps1` (capture + correlation script, with an
offline `-SelfTest`).
**Restrictions honoured:** no source file modified; nothing flashed; no COM port opened, no socket connected,
no CAN frame transmitted, no hardware touched; the diagnostic image was not altered. The only builds
performed were provenance checks written to `C:\Temp\diagverify\` (allowed by the task: "No rebuild unless
required to verify image provenance").

---

## 0. The answers at a glance

| question | answer |
|---|---|
| exact SHA-256 and size | **61 604 B** — `C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905` |
| source revision / build configuration | built **2026-12-06 11:09** with `DIAG_TRACE=1 CAN_RATE_KBPS=500`, `-Os -g3 -std=gnu99 -DSTM32F10X_MD`, arm-none-eabi-gcc **13.2.1 (13.2.Rel1)**; full argv recorded in `images/build-B-500k-diag.txt:4`. The source snapshot it was built from is **not in git** (§1.4) |
| built from the current V3.6 source? | **No** — rebuilds from `cc758bd`, `e3ca2e7` and HEAD give 54 032 / 54 024 / 54 384 B, none 53 412 B; the image also lacks symbols that every git revision contains. **However**, the *receive path* it carries is instruction-identical to the current source (§1.4) |
| is `DIAG_TRACE` enabled? | **Yes** — symbols (`diag_push`, `diag_id`, `ICAN_DiagDump`) and all DIAG strings present in the ELF (§1.5) |
| 500 kbit/s? | **Yes** — the recorded define, plus the in-binary instruction `mov.w r0, #500; bl ICAN_SetRate.part.0` in `ICAN_Init` (§1.5) |
| does the instrumentation change receive timing or interrupt behaviour? | **the ISR handshake is unchanged** (no printing in the ISR; the `RFOM0` store → next `FMP0` read is byte-identical to the production build). The ISR grows by one `diag_push` (12-byte record copy, no calls) + one `ican_ring_count()` call + a few counter instructions per message — tens of cycles, well under 1 µs at 72 MHz. Printing happens only in the main loop (§2.3, §3) |
| reproducible from the recorded source and toolchain? | **Not byte-for-byte** — no recorded source state matches (§1.4). The toolchain and the flag list do reproduce a build, and image ↔ build log ↔ ELF ↔ hex agree exactly (§1.2, §1.3) |

**Bottom line for the experiment:** the recorded image is usable for the *receive-dispatch* question
(its `fifo_drain` / `ICAN_Service` / ISR / ring / `PROTO_OnFrame` code is the code the audit examined), but it
is **older than the audited V3.6 tree in the TX path and the store layer**, it has no build provenance in git,
and any report that calls it "the V3.6 diagnostic build" would be wrong. If the experiment must also reflect
the current source exactly, a fresh `DIAG_TRACE=1 CAN_RATE_KBPS=500` image has to be built from HEAD and
flashed — that is an authorised hardware step, not done here.

---

## 1. Image provenance

### 1.1 Files (all tracked in git; `git status` is clean for `work/v36/images`)

| file | bytes | SHA-256 |
|---|---|---|
| **`B-500k-diag-full.bin`** (the image under test) | 61 604 | `C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905` |
| `B-500k-diag-full.hex` | 155 097 | `F55B7C242E4DFB0CDF7EF019E7DBEFF7571E6E900798A486802A50BDE21D8AB1` |
| `B-500k-diag-lcdnode.bin` (app, 0x08002000) | 53 412 | `18E7A087EB034254A1FC5104E33A7E16B362B38683C477720EEAAC9D9D48C557` |
| `B-500k-diag-lcdnode.elf` | 632 104 | `FE60D9614C0BD14121812685B5AC7FB14736738D555BA8DB3540840FF244653E` |
| `B-500k-diag-lcdnode.hex` | 150 321 | `B3753BA959B28314CF82F30AA5A5AB1C186A1979025177B6F5C248F5491298B4` |
| `B-500k-diag-lcdnode.map` | 289 878 | `22AE90F7CEEC0C5FAA36E19DF270885E016F7A497B1BFA5574F8767B7CF656D0` |
| `build-B-500k-diag.txt` | 3 763 | `995A6EA2882423D25A256FFF8482DE562CB2416DC96935E33609EC21456FD273` |
| `merge-B-500k-diag.txt` | 682 | `3656209EF933B512FB183B5FA6B71A02AF3C0346A41F8F2E04B743602E56BD95` |
| (the A / 100 kbit/s pair, for comparison) `A-100k-diag-full.bin` | 61 304 | `598043E55DBB5BA514D6826D0C8FA94A730726F7F92F9847B1753CC1ECBB897E` |

File dates: app build 2026-12-06 11:09:21–28, merge 11:10:29. Both image families entered git in commit
`9263791` (2026-12-08 12:42) and have not changed since.

### 1.2 Composition — verified byte for byte

| check | result |
|---|---|
| `full[0x0000 .. 0x06B3]` vs `firmware_4/boot/out/boot.bin` (1 716 B, SHA-256 `B2DD1FEB…4017`) | **0 differing bytes** |
| bytes `0x06B4 .. 0x1FFF` | all `0xFF` (6 476 bytes — flash-erased fill in the bootloader/app gap) |
| `full[0x2000 .. 0x2000+53 412]` vs `B-500k-diag-lcdnode.bin` | **0 differing bytes** |
| `arm-none-eabi-objcopy -O binary B-500k-diag-lcdnode.elf` vs `B-500k-diag-lcdnode.bin` | **identical** (53 412 B, `18E7A087…C557`) |
| `merge-B-500k-diag.txt` | boot `0x08000000..0x080006B3` 1 716 B + app `0x08002000..0x0800F0A3` 53 412 B → merged `0x08000000..0x0800F0A3` 61 604 B — matches the file on disk |

So the "full" image is exactly bootloader + this DIAG app, and the app is exactly the tracked ELF.

### 1.3 The build record

`images/build-B-500k-diag.txt` is a normal `build.ps1` log: `=== build 11:09:21`, toolchain
`D:\Projects\Autinor\tools\gcc-arm\arm-gnu-toolchain-13.2.Rel1-mingw-w64-i686-arm-none-eabi\bin`,
`defines: DIAG_TRACE=1 CAN_RATE_KBPS=500`, the full compiler `argv` (line 4), all 22 app objects + the CMSIS
object + the startup file `ok`, the link result `FLASH: 53412 B / 55 KB 94.84 %`, `RAM: 17688 B / 20 KB
86.37 %`, `size: 53364 48 17648 71060 11594`, `built: hex 150321 B, bin 53412 B`, and
`no boot hex / merge tool … app image only` — the merge was a separate manual step recorded in
`merge-B-500k-diag.txt`. Sizes in the log equal the files on disk, so **log and image are the same build**.

### 1.4 Source revision — what the image is and what it is not

**The image cannot have been built from the committed V3.6 tree, and no recorded revision reproduces it.**

* Timeline: the image was built **2026-12-06 11:09**. `landing_node_LCD/firmware_4` enters git only on
  **2026-12-08** (`cc758bd` 12:53; the `images/` files were added 11 minutes earlier in `9263791` 12:42).
  On the day of the build the source was an uncommitted snapshot.
* Commits that touch `firmware_4/app` and post-date the build: `e3ca2e7` (12-08 13:55, R5 session
  predicate), `8c4f667` (12-08 15:21, R6: bounded CAN TX wait + NAND erase moved out of the DATA handler,
  `STORE_Tick`), `9c31513` (12-14 11:13, TX wait budget correction), `c0463b3` / `b3e7a5e` (12-15, artifacts,
  tests, docs).
* **Reproduction attempts** — the recorded compiler flags and the recorded toolchain, sources taken with
  `git archive <rev> landing_node_LCD/firmware_4` into `C:\Temp\diagverify\<rev>` (nothing written into the
  repo), same source order, same link line:

| source state | app `.bin` size | SHA-256 | equals `B-500k-diag-lcdnode.bin`? |
|---|---|---|---|
| the recorded image | 53 412 | `18E7A087EB034254A1FC5104E33A7E16B362B38683C477720EEAAC9D9D48C557` | — |
| `cc758bd` (first commit with `firmware_4`) | 54 032 | `75F5D4A5956DBFA390D5B1FE986BE8CC5BA245920FEDE36D447DE7484419519F` | no |
| `e3ca2e7` (R5) | 54 024 | `AC279CB0F90FE97C99EE9732547C66AC5F2363AA39CE085691F799BB69E48D62` | no |
| `b3e7a5e` (HEAD) | 54 384 | `B45D0FEBC12E146E2449FA20B38D36CF7C016CE7666D62AE0739F4E6BD665733` | no |

* **Symbol-level evidence of what the image is missing** (`nm -S`, recorded image vs the `cc758bd` rebuild): the
  image has *none* of `gen_add.part.0`, `gen_from_dir`, `dir_validate`, `dir_commit_failed`, `s_genA`,
  `s_genB`, `s_genLive`, `s_genOld`, `s_oldOk` — the `store.c` generation busy-set / directory-validation
  code (first introduced in git at `cc758bd`, i.e. present in every committed revision). Its `STORE_End`
  (324 vs 488 B), `STORE_Wipe` (64 vs 128 B) and `STORE_Begin` (444 vs 428 B) also differ.
* It also lacks the **R6** code: no `STORE_Tick` symbol (called from `PROTO_PollCan` in the current source,
  so it could not have been garbage-collected), no `s_txWaitMax` / `ICAN_TxWaitMax`; its `ican_tx` is the
  pre-R6 **40 000-iteration spin** (`movw r3, #40001`, 36 instructions) instead of the budget version
  (67 instructions), and its `PROTO_PollCan` is 177 instructions vs 178 in HEAD (the missing `bl STORE_Tick`).
* **What IS identical to the current source is the receive path.** Disassembly of the recorded image vs a
  `DIAG_TRACE=1 CAN_RATE_KBPS=500` build of HEAD, with absolute addresses/offsets normalised away and symbol
  names kept, is instruction-for-instruction **SAME** for: `fifo_drain` (102 instructions), `ICAN_Service`
  (25), `USB_LP_CAN1_RX0_IRQHandler` (9), `ican_ring_push` (69), `ican_ring_pop` (21), `ICAN_Pop` (19),
  `diag_push` (40), `ICAN_DiagDump` (151), `PROTO_OnFrame` (385), `ICAN_Send` (57), `ICAN_Init` (104).
  `ican_tx` and `PROTO_PollCan` differ for the reasons above only.

**Verdict:** the recorded image is a **pre-2026-12-08 diagnostic snapshot** whose receive/dispatch code is the
code the audit examined, but whose TX path (no TX budget) and store layer (no busy-set generation accounting)
predate the audited V3.6 tree. It is *not* reproducible from any committed source, and its provenance rests
on the build log + leaf/string/symbol evidence, not on a rebuild match.

### 1.5 In-binary checks performed on the recorded ELF

| check | evidence |
|---|---|
| `DIAG_TRACE` compiled in | strings: `[RX] id=`, `[DIAG] rx=`, `ldata=`, `lctl=`, `over=`, `fovr=`, `txnom=`, `[Q] FULL - dropped id=`, `[TX] queued id=`, `[TX] DROP id=`, `[DISP] id=`, `[DISP] REJECTED_OPCODE op=`, `[DIAG] capture lost`; symbols `diag_push`, `diag_id`, `ICAN_DiagDump` |
| counters present | symbols `s_rxFrames`, `s_qDrops`, `s_qHigh`, `s_txOk`, `s_txFail`, `s_drec`, `s_dHead`, `s_dTail`, `s_dLost`, `s_ring`, `s_fifoOverruns`, `s_txNoMailbox`, `s_irqCount`, `s_pollDrained`, `s_initFault`, `s_discPart/s_discAt/s_discSeen/s_discRound/s_discSeed` |
| 500 kbit/s | `ICAN_Init` at `0x08009472`: `mov.w r0, #500` → `bl ICAN_SetRate.part.0`; the A/100 kbit/s image has no such call (`ican.c:407` compiles it out for 100) |
| toolchain | `.comment` = `GCC: (Arm GNU Toolchain 13.2.rel1 (Build arm-13.7)) 13.2.1 20231009` — the toolchain directory named in the build log |
| the four dead getters | `ICAN_RxIrqSeen`, `ICAN_RxByPollSeen`, `ICAN_TxWaitMax`, `ICAN_InitFault` are **absent** from the image (no caller → `--gc-sections`), as is `ICAN_TxWaitMax`/`s_txWaitMax` from the source of this image anyway (§1.4) |

---

## 2. Trace semantics audit (`DIAG_TRACE` build)

### 2.1 Every bracketed record, where it is made, what it means

Literal text as the firmware prints it (`diag_id()` = two `UART_DebugHex()` calls, each prefixing `0x`, so id
`0x2A0` renders as `0x20xA0`; `UART_DebugNum()` prints decimal; `UART_DebugHex()` prints `0x…`):

| record | emitted at | context | counts / records |
|---|---|---|---|
| `[RX] id=… dlc=… d=0x… … ` | `fifo_drain()` ican.c:489–495 → `diag_push(DIAG_REC_RX, …)`; printed by `ICAN_DiagDump()` ican.c:121–131 | **record made in the ISR or in the masked drain** (no printing); printed later in the main loop | **one record per message copied out of FIFO0**, for id **0x2A0 or 0x7E0 only**. The record is pushed *after* reading RIR/RDTR/RDLR/RDHR and building the frame, *before* `ican_ring_push()` and *before* `RFOM0` |
| `[Q] FULL - dropped id=… b0=…` | `fifo_drain()` ican.c:510–518 (`res != ICAN_RING_OK`) → `diag_push(DIAG_REC_QFULL, …)`; printed ican.c:113–117 | record in the drain, print in the main loop | **one record per frame the software ring refused** (any id) — i.e. the ring insertion was *attempted* and failed |
| `[DIAG] rx=… qfull=… qmax=… txok=… txfail=… ldata=… lctl=… over=… fovr=… txnom=…` | `ICAN_DiagDump()` ican.c:145–176 | main loop | **cumulative 16-bit counters** (they wrap): `rx` = messages removed from FIFO0 (every id, not only 2A0/7E0); `qfull` = ring refusals; `qmax` = ring high-water 0..31; `txok`/`txfail` = `ICAN_Send()` mailbox load / refusal; `ldata`,`lctl`,`over` = ring losses (`ICAN_RingStats`); `fovr` = FOVR0 events; `txnom` = `s_txNoMailbox`. Printed **only after a pass that printed at least one record** (or a capture-lost line) |
| `[DIAG] capture lost N record(s) - console behind, the bus was not affected` | `ICAN_DiagDump()` ican.c:136–143 | main loop | the 16-slot **diagnostic ring** overflowed: `N` records were dropped by `diag_push` before they could be printed. Says the console was slow, never that the bus lost a frame |
| `[TX] queued id=… b0=…` | `ICAN_Send()` ican.c:811–819, right after `ican_tx()` returned 1 | **main loop** (called from `send_frame()` inside the pop loop) | one record per answer whose mailbox was **loaded and TXRQ set** (`ican.c:772`) — "queued", not "ACKed on the bus" |
| `[TX] DROP id=… b0=… all mailboxes busy` | `ICAN_Send()` ican.c:800–808, `ican_tx()` returned 0 | main loop | one record per answer that **could not be queued** (all 3 mailboxes busy until the wait budget ended; no retry). In the recorded image the wait is the pre-R6 40 000-iteration spin (§1.4) |
| `[TX] DROP button: all mailboxes busy` | `ICAN_SendButton()` ican.c:842–844 | main loop | the landing-call frame could not be queued (not used by PING) |
| `[DISP] id=… dlc=… op=… st=… sid=… gen=… have=…` | `PROTO_OnFrame()` proto.c:1206–1228, at **entry** | main loop, inside the `while (ICAN_Pop(…))` loop of `PROTO_PollCan` | **one record per frame popped from the ring and handed to the protocol dispatcher** — for id 0x2A0 or 0x7E0 with dlc ≥ 1. `op` = `data[0]` (0x1 = PING); `st/sid/gen/have` = session state at that moment |
| `[DISP] REJECTED_OPCODE op=… (nak 1)` | `handle_frame()` default case proto.c:1167–1171 | main loop | a dispatched 0x2A0 frame whose opcode has no handler (NAK 1 was already sent) |
| `[SES] state=… sid=… gen=… pending=… open=… expired=… rejnet=… rejgen=… rejuid=… rejid=… genfail=…` | `PROTO_PollCan()` proto.c:2074–2109 | main loop | printed **once whenever the session state changes** (includes one line after boot, state 0xFF → 0) |
| other handler prints (`[BEGIN] REJECTED_STATE`, `[TARGET] ignored / accepted / REJECTED_GENERATION`, `[UID] ACCEPTED / REJECTED_NETWORK / REJECTED_UID`, `[UID_LO] …` / `[UID_HI] …` lines) | proto.c:477, 939, 988, 1025, 1091, 1106, 1118, 1041–1069 | main loop | session/UID traffic only — absent in a PING-only run |

The raw `0xA5 <8 bytes>` records on the same stream come from `send_frame()` (proto.c:309–310) and are
**always** emitted, DIAG build or not.

### 2.2 One record ↔ one operation (the question the experiment turns on)

| operation | record | notes |
|---|---|---|
| a message copied out of FIFO0 | `[RX] id=…` (0x2A0/0x7E0) and the `rx=` counter (all ids) | the `[RX]` record is made **before** the ring sees the frame → a `[RX]` without a later `[DISP]` is a loss **after** the FIFO copy |
| ring insertion succeeds | **no record** (by design: nothing printed per frame) | success is only visible through the `[DISP]` that follows and through `qmax` |
| ring insertion fails | `[Q] FULL - dropped …` + `qfull=` | "attempted, not completed" |
| ring removal | **no record** (`ICAN_Pop` prints nothing) | the next observable is the `[DISP]` of the same frame |
| protocol dispatch | `[DISP] id=…` (one per `PROTO_OnFrame` call) | one per popped 0x2A0/0x7E0 frame |
| answer queued / refused | `[TX] queued …` / `[TX] DROP …` (one per `ICAN_Send`) | both are "attempted" records of the TX stage; the `A5` record follows the `ICAN_Send` call unconditionally |
| a raw `0xA5` record | `A5 <8 bytes>` | emitted by `send_frame()` after `ICAN_Send()`; the bench metric of the earlier sessions |

So a healthy PING is exactly: **1 `[RX] id=…2A0`**, **1 `[DISP] id=…2A0 op=0x1`**, **1 `[TX] queued id=…2A1`**,
**1 `A5 02 00 01 06 03 00 00 00`**, and `rx=`, `txok=` each +1.

### 2.3 Can the UART output affect receive timing?

**Inside the ISR: no printing at all, and it stays that way — verified in source and in the object code.**

* `ican.c:15–21` is the design rule ("the receive interrupt never prints… ~11 µs per character at 921600…
  a formatted line inside the ISR costs ~0.5 ms of interrupt latency"). `fifo_drain()` only calls
  `diag_push()` (a fixed 12-byte copy into a 16-slot ring, drop-and-count when full, `ican.c:68–85`).
* Disassembly of `diag_push` (recorded image): 40 instructions, **no `bl` at all** — no function call, no UART.
  `fifo_drain`'s only calls are `diag_push`, `ican_ring_push`, `ican_ring_count`.
* Static size: production `fifo_drain` = 59 instructions, DIAG `fifo_drain` = 102 instructions. The additions
  per message: saturating `s_rxFrames++`, id compare against 0x2A0/0x7E0, `diag_push` for those two ids,
  `ican_ring_count()` + high-water update, and the `qfull` branch (`s_qDrops++` + record). Order of
  magnitude: ~100 cycles ≈ **1.4 µs at 72 MHz** per 0x2A0 frame, against 250 µs per frame on a saturated
  500 kbit/s bus — it cannot change the receive handshake.
* The window that matters to the audit's candidate C6 (`RF0R |= RFOM0` store → next `FMP0` read) is
  **identical**: in both builds the store is followed by `b.n` to the loop head
  (`ldr r3, [r4, #12]; lsls r3, #30; bne`). The DIAG work sits *before* the release store, inside the loop
  body; it does not lengthen the release → re-read window.
* No interrupt is masked or unmasked differently: same `IER |= CAN_IER_FMPIE0` (`ican.c:613–614`), same
  `NVIC_EnableIRQ/priority` (`ican.c:384–385`), same PRIMASK section in `ICAN_Service()` (25 instructions,
  identical); `s_irqCount++` (`ican.c:566`) exists in every build.

**In the main loop: printing is synchronous and can stall the consumer, not the ISR.**

* `ICAN_DiagDump()` is the **first call** of `PROTO_PollCan()` (`proto.c:1989`), so what it prints belongs to
  records made **before** this pass: `[RX]`/`[Q]` records of the previous pass, `[DIAG]` counters.
* `UART_Debug*` are polled writes: `UART_SendByte` waits for TXE (`uart.c:55–59`); at 921600 baud a character
  takes ~10.9 µs. An `[RX]` line (~55–65 chars) ≈ 0.6–0.7 ms; a `[DIAG]` line (~95 chars) ≈ 1 ms; a full
  batch (16 records) ≈ 11–13 ms.
* During that time the RX0 interrupt is **not** masked and keeps draining FIFO0 into the 31-slot ring — only
  `PROTO_PollCan`'s pop loop is delayed. A ring of 31 slots covers ≈ 7.8 ms of a saturated 500 kbit/s stream;
  so a **sustained burst** of ≥ ~31 frames coinciding with a maximal dump could reach `qmax`/`qfull`. With
  one PING per 2 s it cannot.
* `UART_Debug` mirrors every line to the USB console (`USB_SendStr`, `uart.c:88`): `USB_Write` is a bounded
  ring with `if (!s_up) return;` (`usb.c:948–966`) — non-blocking.
* **Muting:** `UART_Debug*` return immediately while `PROTO_IsBusy()` (`STORE_Busy() || s_pendOn`,
  `proto.c`) — i.e. **during an upload nothing is printed** (`uart.c:85, 101, 124`). The experiment must run
  with **no session and no open transfer**, otherwise the console goes silent and the correlation reports
  `NO-EVIDENCE`.

### 2.4 The four unused diagnostic counters

All four are declared in `ican.h` (`:14`, `:36`, `:37`, `:46`) and defined in `ican.c`, and a grep over
`firmware_4/app/*.c|*.h` finds **no caller** — only the definitions, the declarations and two comments
(`ican.c:308–309`, `631–632`; `proto.c:1343`). `-ffunction-sections` + `-Wl,--gc-sections` therefore drop
them; `nm` shows them absent from the recorded DIAG image and from the tracked production ELF.

| getter | definition | state it reads — maintained in every build? | what it would tell |
|---|---|---|---|
| `ICAN_RxIrqSeen()` | ican.c:633–636 | `s_irqCount` (ican.c:558), incremented unconditionally in the ISR at ican.c:566 | has the RX0 interrupt run at least once since boot |
| `ICAN_RxByPollSeen()` | ican.c:640–643 | `s_pollDrained` (ican.c:559), incremented at ican.c:624 when the masked re-check found `FMP0` set | has the main-loop drain carried a frame (i.e. is the poll path the one doing the work) |
| `ICAN_TxWaitMax()` | ican.c:675–678 | `s_txWaitMax` (ican.c:48, updated at 756–764) — **added in R6; does not exist in the recorded image** | longest mailbox wait ever seen, in poll iterations |
| `ICAN_InitFault()` | ican.c:310–313 | `s_initFault` (written in the init transitions, e.g. ican.c:302, 316) | which init step failed last (0 = fine) |

**Can they be exposed without changing receive behaviour?** Yes — all three routes are main-loop reads of
counters that are (or would be) maintained anyway, and none touches `fifo_drain`, `ICAN_Service`, the ISR or
the ring:

1. print them in the existing console `'Q'` self-report (`proto.c:1640–1661`, the place the comments name) —
   a few `UART_Debug` lines from the main loop;
2. print them on the existing `[DIAG]` line of `ICAN_DiagDump()` (ican.c:145–176) in the DIAG build — the
   smallest change for this experiment;
3. or widen `ICAN_RingStats()` (ican.c:663–671) — but that changes a public signature (`ican.h:41–42`) the
   DIAG dump already calls.

Any of them needs a rebuild + flash (not done here; no source was modified): `s_irqCount`, `s_pollDrained`
and `s_initFault` are already maintained in the recorded image's source (`nm`: `s_irqCount` @ 0x20002734,
`s_pollDrained` @ 0x20002732, `s_initFault` @ 0x20002736 present), so route 1/2 would work on this image's
source too; `s_txWaitMax` exists only from R6.

---

## 3. Timing limitations of a COM5 console capture

| what | limitation |
|---|---|
| what a timestamp is | the capture script stamps a **serial read chunk** with a host `Stopwatch` (ms) when it takes the bytes off COM5. The node's `[RX]` record was made earlier — by the ISR or the masked drain, buffered in the 16-slot DIAG ring, printed by a later `PROTO_PollCan()` pass (`proto.c:1989`), serialised at 921600 (10.9 µs/char), carried by the USB-serial bridge and the OS driver (typically a few ms, bursty) |
| resolution | good to the **order of milliseconds**, and to ordering **within a window**. It is **not** a microsecond timestamp and cannot measure the FIFO release latency the audit's candidate C6 talks about (that needs a GPIO toggle on a scope — audit §7d-3) |
| pairing | the PING ↔ records pairing is **window-based**: window `i` = `[ping_i − 40 ms, ping_{i+1} − 40 ms)` (last window: `ping_4 − 40 ms … end`). With 2 s spacing a window is 1 960 ms wide and all records of one PING fall into a few-ms band at its start |
| order inside a pass | `[RX]` records are printed at the **top of the next pass**, `[DISP]`/`[TX]`/`A5` during the pop loop of that pass — so "`[RX]` before `[DISP]`" in the log reflects the pass structure, not a precise event time |
| node-side drops | if the console cannot keep up, the *diagnostic* ring drops records and says so (`[DIAG] capture lost N`) — this is a console symptom, never a bus loss. The script surfaces it as the flag `CAPTURE-LOST=N` |
| host-side drops | the script reads everything available every ~1–2 ms and copies every byte to `raw_com5.bin` first; at one PING per 2 s nothing can be missed. The raw file is the evidence of record |
| what the capture does not see | whether the answer was **ACKed on the bus** (that is the dongle's `Y`/`P`/`D` counters, recorded in `raw_dongle.txt`), and anything that happens while `PROTO_IsBusy()` mutes `UART_Debug*` (§2.3) |

---

## 4. Capture procedure

### 4.1 Preconditions

| item | required state |
|---|---|
| node firmware | the diagnostic image under test — recorded `B-500k-diag-full.bin` (§1) or a fresh `DIAG_TRACE=1 CAN_RATE_KBPS=500` build of HEAD; **record its SHA-256 in the run notes** |
| bus | 500 kbit/s (the image pins 500 — `mov.w r0, #500`, §1.5), dongle on the pair |
| node console | COM5 free (no terminal, no GUI server holding the port) |
| dongle | reachable: WiFi SLCAN `192.168.1.52:8090`, or USB SLCAN on COM4 @ 115200. The GUI server (port 8088) must be **stopped** — it holds the dongle handle |
| protocol state | **no session, no open upload** — `PROTO_IsBusy()` would mute every `UART_Debug*` line (§2.3) |
| traffic | nothing else on the bus during the run (no doctor poll, no second host) |

### 4.2 The script — `landing_node_LCD/work/v36/diag_ping_capture.ps1`

Written for this task; it is the "precise procedure" in executable form. It does **not** flash, does not touch
the firmware files, and sends nothing to the CAN bus except the four PING frames it is asked to send.

| option | default | meaning |
|---|---|---|
| `-ConsolePort` / `-ConsoleBaud` | `COM5` / `921600` | node console (same settings as the 2026-12-15 bench scripts) |
| `-Dongle` | `wifi` | `wifi` (TCP SLCAN) or `usb` (COM4 SLCAN) |
| `-DongleHost` / `-DonglePort` | `192.168.1.52` / `8090` | WiFi SLCAN endpoint |
| `-DongleCom` / `-DongleBaud` | `COM4` / `115200` | USB SLCAN endpoint |
| `-Pings` / `-GapMs` | `4` / `2000` | number of PING frames and their spacing |
| `-WarmupMs` / `-TailMs` | `1500` / `2500` | settle time before PING 1; listen time after the last PING |
| `-PreMarginMs` | `40` | window start = PING time − 40 ms |
| `-OutDir` | `work\v36\diag-<yyyyMMdd-HHmmss>` | where every artefact goes |
| `-SelfTest` | — | offline: synthetic byte stream + synthetic timeline, 17 assertions, **no port, no socket** |
| `-ReplayTimeline <csv>` | — | offline: re-run only the correlation over a saved `timeline.csv` |

What it does, in order:

1. creates `OutDir`; opens `raw_com5.bin` (created before the first byte is read) and `timeline.csv`;
2. opens COM5 @ 921600 8N1; opens the dongle channel;
3. sends the SLCAN open sequence used by the 2026-12-15 bench scripts — `V`, `C`, `S6`, `O`, `Y` — recording
   every reply in `raw_dongle.txt`;
4. one loop for the whole capture: at `t = 1500 / 3500 / 5500 / 7500 ms` it writes the single-frame line
   **`t2A080100000000000000`** (0x2A0, DLC 8, `01 00 00 00 00 00 00 00` — the PING frame of the earlier
   sessions) and logs a `PING_TX` event with its timestamp; continuously it reads COM5, copies the bytes to
   `raw_com5.bin` and parses them into events (raw `0xA5`+8 bytes → `A5REC`; CRLF-terminated text → `LINE`);
   it also reads the dongle replies (`DONGLE` events, `raw_dongle.txt`);
5. after `TailMs`: one more drain, sends the dongle counters `Y`, `P`, `D`, `C`, closes everything;
6. runs the correlation (`Analyze`) and writes `correlation.csv`, `correlation.txt`, `meta.txt`; prints the
   per-PING lines and the count of unattributed console events.

### 4.3 Command lines

```powershell
# offline checks (no hardware)
powershell -NoProfile -ExecutionPolicy Bypass -File landing_node_LCD\work\v36\diag_ping_capture.ps1 -SelfTest

# the experiment, WiFi dongle
powershell -NoProfile -ExecutionPolicy Bypass -File landing_node_LCD\work\v36\diag_ping_capture.ps1 `
    -Dongle wifi -DongleHost 192.168.1.52 -DonglePort 8090

# or USB dongle
powershell -NoProfile -ExecutionPolicy Bypass -File landing_node_LCD\work\v36\diag_ping_capture.ps1 -Dongle usb -DongleCom COM4
```

The run takes ≈ 12 s (`1 500 + 3×2 000 + 2 500 ms`) plus the channel open/close.

### 4.4 Files produced in `OutDir`

| file | content | kept as |
|---|---|---|
| `raw_com5.bin` | **every byte** received from COM5, verbatim, from before the first PING to after the last | the evidence of record — never edit it; its SHA-256 is written into `meta.txt` |
| `raw_dongle.txt` | the whole SLCAN dialogue: `-> V`, `<- V1015<CR>`, `-> t2A0…`, dongle replies, final `Y`/`P`/`D` | dongle-side cross-check (TX count, TCS/P counters) |
| `timeline.csv` | `t_ms,kind,text` per parsed event: `A5REC`, `LINE`, `PING_TX`, `DONGLE` | re-analysable with `-ReplayTimeline` |
| `correlation.csv` | one row per PING: all counts, the `[DIAG]` deltas, the class and the flags | the table of §6 |
| `correlation.txt` | the same table formatted, the unattributed-event list and the legend | human reading |
| `meta.txt` | run timestamp, parameters, size + SHA-256 of `raw_com5.bin`, per-PING class | provenance of the run |

### 4.5 Offline validation done in this task (no hardware touched)

| check | result |
|---|---|
| `diag_ping_capture.ps1 -SelfTest` | **17 checks, 0 failures** (parser split across read fragments, id normaliser for `0x20xA0` / `0x2A0`, 16-bit delta wrap, one row per PING, four synthetic shapes classified `OK-1-1` / `DISPATCH-MISSING` / `DUP-IN-FIFO-COPY` / `OK-1-1`, `RX!=DISP` flag, orphan counting, `correlation.csv` row count) |
| `diag_ping_capture.ps1 -ReplayTimeline` on a 10-event synthetic timeline | PING 1 → `OK-1-1`; PING 2 → `DISPATCH-MISSING  [RX!=DISP]`; 0 unattributed events |

### 4.6 If the script cannot be used

A manual capture is possible (any logger writing the COM5 bytes verbatim, plus four PING frames sent by the
usual tool with the wall clock noted). But the correlation table of §6 then has to be filled by hand from the
raw log — only the script parses the stream (`0xA5` records are binary and follow a text line with no
separator). Prefer the script.

---

## 5. Expected signatures — what each console shape means

Per PING window (`RX_2A0` = `[RX] id=…2A0` count, `DISP_2A0` = `[DISP] id=…2A0` count, `TXQ_2A1` =
`[TX] queued id=…2A1` count, `A5` = raw records, `D_rx`/`D_txok`/`D_txfail`/`D_fovr` = `[DIAG]` deltas):

| shape (one PING) | script class | what it would prove | where it would point |
|---|---|---|---|
| RX=1, DISP=1, TXQ=1, A5=1, `D_rx`=1 | `OK-1-1` | FIFO copy, ring, dispatch and answer were 1:1 on that frame | nothing wrong in that window |
| RX=1, DISP=0, A5=0 | `DISPATCH-MISSING` | the frame was copied out of FIFO0 and never reached `PROTO_OnFrame` | loss between the FIFO copy and the pop: ring push/pop (audit C2/C3); `QFULL` flag would name the ring-full path |
| RX=2, DISP=2, TXQ=2, A5=2, `D_rx`=2 | `DUP-IN-FIFO-COPY` | one physical frame became **two FIFO copies** | inside `fifo_drain()` — the audit's candidate C6 (stale `FMP0` after `RFOM0`) |
| RX=1, DISP=2, A5=2 | `DUP-AFTER-FIFO-COPY` | duplicated after the FIFO copy | ring or pop (contradicts the model's T5 → a ring bug) |
| RX=0, DISP=0, A5=0 (and `D_rx`=0) | `NO-EVIDENCE` | the frame left **no** trace on COM5 | either the node never received it (bus/rate/filter) or the console was muted (`PROTO_IsBusy`) / the window is wrong — check `meta.txt`, `raw_com5.bin` |
| RX=0, DISP>0 | `RX-MISSING-BUT-ANSWERED` | an answer appeared with no `[RX]` in the window | capture artefact (record landed in a neighbouring window) — do not trust the row |
| `QFULL>0` | flag `QFULL` | the 31-slot ring refused a frame in that window | ring-full path, audit C3 (`qfull` counter + `[Q] FULL` line) |
| `D_fovr>0` | (from the deltas) | FIFO0 overrun (FOVR0) — a frame was lost **in hardware** before a copy | background traffic/ISR latency problem, not a dispatch duplicate |
| flag `CAPTURE-LOST=n` | — | the node's 16-slot diagnostic ring lost records (console lag) | console problem, says nothing about the bus |
| flag `NO-DIAG-LINE` / `NO-DIAG-BEFORE` | — | no `[DIAG] rx=` snapshot in / before the window | the deltas are blank; the counts above still stand |
| `TXQ != DISP` or `A5 != DISP` | flags | the answer path and the dispatch disagree | e.g. `[TX] DROP id=…2A1` (mailbox busy) — `TX-DROP` flag |
| any shape not in the table | `UNCLASSIFIED` | — | read the columns; the script deliberately does not guess |

---

## 6. Interpretation table template

Copy the values from `correlation.csv` (same column order) and write the reading of §5 in the last column:

| PING | t (ms) | RX_2A0 | DISP_2A0 | TXQ_2A1 | A5 | QFULL | D_rx | D_txok | D_txfail | D_fovr | D_lctl | Class | Flags | Interpretation (§5) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | | | | | | | | | | | | | | |
| 2 | | | | | | | | | | | | | | |
| 3 | | | | | | | | | | | | | | |
| 4 | | | | | | | | | | | | | | |
| **sum** | | | | | | | | | | | | | | |

Cross-checks to write next to the table (all from the same run directory):

| check | how | expected |
|---|---|---|
| `sum(A5)` vs `sum(DISP_2A0)` | the two columns above | equal — the `0xA5` record is written once per `send_frame()` call, i.e. per dispatch |
| `sum(D_rx)` vs `sum(RX_2A0)` | the two columns above | `D_rx` ≥ `RX_2A0`; greater only if other ids were accepted (e.g. a 0x7E0 doctor frame) |
| answers on the wire vs `sum(A5)` | `raw_dongle.txt`: count of `t2A1` lines / the dongle's `Y` (TX) counter before–after | equals the number of answers actually put on the bus by the node — a node-side `t2A1` answer is not a SLCAN "TX" of the dongle; use the `t2A1` lines the dongle received if available, else compare `TXQ_2A1` to `A5` (must be equal) |
| `TX-DROP` flag anywhere | `D_txfail` column | 0 — otherwise an answer was refused for lack of a mailbox |
| `QFULL` flag / `qmax` | `D_lctl`/`QFULL` and the `qmax=` field in the `[DIAG]` lines | 0 — a non-zero value is the ring-full path |
| unattributed console lines | `correlation.txt` bottom | read them; do not fold them into a PING row silently |

---

## 7. What this experiment can and cannot decide

**It can decide** (for the image actually running):

* whether ONE received 0x2A0 frame becomes **one or two FIFO copies** (`RX_2A0` = 1 vs 2 per PING) — the direct
  test of the audit's candidate C6;
* whether a frame that was copied is **then dispatched once or twice** (DISP vs RX);
* whether the answer stage (`[TX] queued` / `A5`) matches the dispatch count, i.e. whether the observed 0/2
  answers were a 0/2 **dispatch** count (as the earlier sessions inferred) or something else;
* whether the ring-full path (`qmax`, `QFULL`, `lctl`) or the FIFO overrun (`fovr`) was involved at all.

**It cannot decide:**

* the microsecond timing inside `fifo_drain()` (release latency of `RFOM0`) — that needs the GPIO/scope method
  (audit §7d-3);
* whether the answer was acknowledged on the bus — dongle counters / scope;
* what the **production** image (which does not have `DIAG_TRACE`) would do if the diagnostic code itself
  changes the behaviour: the DIAG build lengthens `fifo_drain` by ~1.4 µs per frame and the main loop by the
  printing (§2.3), and the recorded DIAG image is older than the production tree in the TX path and the store
  layer (§1.4). A `OK-1-1`-everywhere result therefore says "this image does not reproduce the alternation"
  and must be read together with §1.4; a non-OK result points at the stage named by the class.

**A note on the recorded image and `ICAN_TxWaitMax`:** the image predates R6 and has no `s_txWaitMax`; if the
run is meant to also measure the TX-wait budget, a DIAG build of HEAD is required (§4.1).

---

## 8. Validation done in this task, files, Git status / preservation

### 8.1 What was executed (nothing on hardware)

| action | result |
|---|---|
| SHA-256 / size of every file in `work/v36/images` | §1.1 |
| `objcopy -O binary` on `B-500k-diag-lcdnode.elf` vs `B-500k-diag-lcdnode.bin` | identical (§1.2) |
| boot / gap / app byte comparison of `B-500k-diag-full.bin` | 0 differing bytes (§1.2) |
| `nm`, `strings`, `readelf -p .comment`, `objdump` on the recorded ELF | §1.4, §1.5 |
| rebuilds from `cc758bd`, `e3ca2e7`, `b3e7a5e` with the recorded flags → `C:\Temp\diagverify\<tag>\` | 54 032 / 54 024 / 54 384 B — none matches (§1.4) |
| normalised disassembly comparison recorded image ↔ DIAG build of HEAD | receive path instruction-identical (§1.4) |
| `diag_ping_capture.ps1 -SelfTest` | **17 checks, 0 failures**, exit 0 |
| `diag_ping_capture.ps1 -ReplayTimeline` over a synthetic timeline | `OK-1-1` / `DISPATCH-MISSING [RX!=DISP]` as designed |

No COM port was opened, no socket connected, no CAN frame sent, no board touched, nothing flashed. The
scratch of the provenance builds and the test outputs is in `C:\Temp\diagverify\`, `C:\Temp\dis_*.txt`,
`C:\Temp\selftest_out*.txt` — outside the repository.

### 8.2 Files created by this task (2, both untracked)

```
landing_node_LCD/work/v36/BXCAN_DIAGNOSTIC_EXPERIMENT_PREPARATION.md   (this report)
landing_node_LCD/work/v36/diag_ping_capture.ps1                        (capture + correlation script, -SelfTest)
```

### 8.3 Git status and preservation check

```
branch            fix/v36-nand-can-flow-control
HEAD              b3e7a5e  firmware: V3.7 gate closed - duplicate-PING cause unresolved, no release change
staged            nothing
modified tracked (4, pre-existing, untouched by this task):
  landing_node_LCD/work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md
  landing_node_LCD/work/v36/sim/harness.c
  landing_node_LCD/work/v36/sim/out/store_harness_qemu.elf
  landing_node_LCD/work/v36/sim/proposed/run-qemu.ps1
untracked before this task  59 entries  -> after  61 entries (+the two files above)
nothing else created, deleted or changed in the repository;
no source file modified; nothing built into the repository; nothing flashed;
no commit, no push.
```

`work/v36/images/**` is unchanged (git shows no modification there); the diagnostic image was not touched.








