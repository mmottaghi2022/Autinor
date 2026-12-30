# STM32F103 bxCAN FIFO0 — duplicate-dispatch audit (hardware-register level)

**Date:** 2026-12-15
**Scope:** `landing_node_LCD/firmware_4` — production node firmware V3.6 (`APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 6`).
**Task:** explain why ONE physical CAN frame produces 0 or 2 `0xA5` `send_frame` records (`2A1` answers) on the
node, alternating per frame — the bench matrix measured on the ESP32 dongle over both WiFi and USB SLCAN.

**Restrictions honoured:** no source file was modified; nothing was built, flashed, transmitted or committed;
the ESP32 dongle firmware was not touched; the only new files are this report and one host-side model test
(`firmware_4/tests/model/bxcan_fifo0_model.js`). All other new files under `C:\Temp` are scratch.

---

## 0. Bench facts this audit starts from (previous session, 2026-12-15)

| # | what was sent | one SLCAN line → dongle | dongle counters | answers on the wire | node COM5 `0xA5` records |
|---|---|---|---|---|---|
| WiFi SLCAN (8090), 4 single frames `t2A080100000000000000` | 1 line per frame | `Y1,5,0,0,00,00` after (5 TX ok incl. 1 earlier; 0 fail, 0 tmo), `P000000000000000000000`, `D4,4,1,23,0` (4 RX = 4 records) | **2, 0, 2, 0** | **2, 0, 2, 0** |
| USB SLCAN (COM4), 3 single frames (after the dongle reset by opening COM4) | 1 line per frame | `Y1,3,0,0,00,00`, `P…0`, `D4,4,12,0,0` | **2, 0, 2** | **2, 0, 2** |

Concatenated in time (F0 = the frame of the aborted run, then F1..F7): **0, 2, 0, 2, 0, 2, 0, 2** — alternation
with period 2, continuing **across the dongle reset** (the `Y` counters went from `Y1,5` to `Y1,0` when COM4 was
opened, so the dongle restarted; the node did not). No `0x2A0` echo was ever seen on COM5 (0 records) or on
the SLCAN socket; each line got exactly one `\r` accept-ack. `send_frame()` (proto.c:289–318) writes the
`0xA5` record on UART *after* `ICAN_Send()` in every case, so **0 records means 0 dispatches**, not a failed
transmit; 2 records means 2 dispatches of the PING handler.

Earlier sessions (same law): `work/v36/hw-2026-12-15/api-ping-v1014.txt` (0,2,0,2), `api-ping-v1015.txt`
(0,2,0,2,0,2), `com5-v1015-ping4.txt` (0,2,0,2,0), `C:\Temp\v37_ee_vs_ping.txt` (E→0, P→2, E→0, P→2 …),
and the 14:48/15:01/15:11 runs read back from the GUI's `/api/canlab` ring (one `1` for the very first frame
of the 14:48 run, then strict 0/2).

---

## 1. Baseline

| item | value |
|---|---|
| repository | `D:\Projects\Autinor` (git root; `landing_node_LCD` is a subdirectory) |
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `b3e7a5e` (`firmware: V3.7 gate closed - duplicate-PING cause unresolved, no release change`) |
| staged | nothing |
| modified tracked (pre-existing, untouched) | `landing_node_LCD/work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md`, `landing_node_LCD/work/v36/sim/harness.c`, `landing_node_LCD/work/v36/sim/out/store_harness_qemu.elf`, `landing_node_LCD/work/v36/sim/proposed/run-qemu.ps1` |

Files read for this audit (paths relative to `landing_node_LCD/`):

| file | region | what |
|---|---|---|
| `firmware_4/app/ican.c` | 1–1247 (full) | `ICAN_Init` 314–435, `fifo_drain` 457–526, ownership note 528–557, ISR 564–569, PRIMASK helpers 584–596, `ICAN_Service` 604–629, `ICAN_Pop` 645–658, ring stats 663–671, `ican_tx`/`ICAN_Send` 741–820, `ICAN_LoopbackTest` 947–1019, `ICAN_AutoBaud` 1061–1125, `ICAN_EnsureReady` 1174–1238 |
| `firmware_4/app/ican_ring.c`, `.h` | full | ring policy + SPSC structure |
| `firmware_4/app/ican.h` | full | interface + the diagnostics that are declared but unused |
| `firmware_4/app/proto.c` | 280–330, 438–480, 1190–1420, 1630–1800, 1935–2160 | `send_frame`, `OP_PING`, `PROTO_OnFrame`, console 'B'/'K' drains, `PROTO_PollCan`, `PROTO_Poll` |
| `firmware_4/app/usb.c` | 726–843, 940–1010 | `USB_IrqHandler` (shared vector), `USB_WriteAll` |
| `firmware_4/app/uart.c` | 13–154 | USART1 ISR, `UART_SendByte/Send` |
| `firmware_4/app/main.c` | 499–620 | the main loop (`PROTO_Poll()` at 508) |
| `firmware_4/app/menu.c` | 236–239, 326 | the only other `PROTO_PollCan()` callers |
| `firmware_4/vendor-cmsis/CM3/DeviceSupport/ST/STM32F10x/stm32f10x.h` | 6269–6272, 6282 | `CAN_RF0R_*`, `CAN_IER_FMPIE0` |
| `firmware/app/ican.c` (V2.56) | 146–238 | the original ISR-only FIFO0 drain, for comparison |
| `firmware_4/app/out/obj/ican.o`, `ican_ring.o` | disassembly | GCC 13.2.1 code actually generated for `fifo_drain`, `ICAN_Service`, ISR, `ICAN_Pop`, `ican_ring_push/pop` |
| external | — | ST CMSIS/SVD-derived STM32F103 register data (bit offsets), ST community RFOM wording, DuckDuckGo searches for errata |

Toolchain of the object files: arm-none-eabi-gcc 13.2.1 (`D:\Projects\Autinor\tools\gcc-arm\arm-gnu-toolchain-13.2.Rel1-mingw-w64-i686-arm-none-eabi\bin\arm-none-eabi-objdump.exe`).

---

## 2. Register definitions — `CAN_RF0R` (ST offset 0x0C)

### 2.1 Layout, verified against ST data (not just macro names)

Local header `firmware_4/vendor-cmsis/CM3/DeviceSupport/ST/STM32F10x/stm32f10x.h:6269–6272`:

```
#define  CAN_RF0R_FMP0   ((uint8_t)0x03)   /*!< FIFO 0 Message Pending */
#define  CAN_RF0R_FULL0  ((uint8_t)0x08)   /*!< FIFO 0 Full */
#define  CAN_RF0R_FOVR0  ((uint8_t)0x10)   /*!< FIFO 0 Overrun */
#define  CAN_RF0R_RFOM0  ((uint8_t)0x20)   /*!< Release FIFO 0 Output Mailbox */
```

Independent confirmation (the ST SVD for STM32F103, rendered by the `stm32f103xx` Rust PAC docs —
`nraynaud.github.io/help-rust/stm32f103xx/can/can_rf0r/struct.R.html`):

```
fmp0   Bits 0:1
full0  Bit 3
fovr0  Bit 4
rfom0  Bit 5
```

| field | bits | mask | direction / behaviour |
|---|---|---|---|
| `FMP0[1:0]` | 0–1 | 0x03 | read-only; number of messages pending in FIFO0 (0..3) |
| *(reserved)* | 2 | 0x04 | — |
| `FULL0` | 3 | 0x08 | status, set by hardware when 3 messages are stored in FIFO0 |
| `FOVR0` | 4 | 0x10 | overrun flag, set by hardware when a new message arrives while FIFO0 is full; cleared by software writing **1** (the V3.4 comment at `ican.c:465` says exactly that: `CAN1->RF0R |= CAN_RF0R_FOVR0; /* write 1 to clear */`) |
| `RFOM0` | 5 | 0x20 | release request: **set by software, cleared by hardware when the output mailbox has been released** (RM wording quoted verbatim in the ST community thread of 2024-05-09, "Atomicity/Data Consistency in reading output mailbox of bxCAN", thread 132888) |

**Correction to the previous report.** `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md:419–421` claimed
that "in RM0008 FULL0 is bit 2 (0x04) and FOVR0 is bit 3 (0x08) — the ST header is shifted by one bit".
The ST SVD-derived field map (0:1 / 3 / 4 / 5, bit 2 reserved) agrees with the vendor header, so **the header
is right and the "shifted bit" claim is withdrawn**. (The RM0008 PDF itself could not be fetched here; the
SVD/header agreement plus the fact that ST's own SPL `CAN_Receive()` releases with `CAN_RF0R_RFOM0 = 0x20`
is the evidence available. If someone wants the sentence from RM0008, it is §24.9.4 "CAN receive FIFO 0
register (CAN_RF0R)".)

Consequence for the code: the overrun check `CAN1->RF0R & CAN_RF0R_FOVR0` at `ican.c:461` and the release
`CAN1->RF0R |= CAN_RF0R_RFOM0` at `ican.c:524` use the **correct** bits on this device.

### 2.2 Write semantics of `CAN_RF0R` — what `CAN1->RF0R |= CAN_RF0R_RFOM0;` really is

`X |= M` is a full read-modify-write. The generated code (object `ican.o`, `.text.fifo_drain`):

```
2e: 68e3      ldr  r3, [r4, #12]      ; read RF0R (FMP0|FULL0|FOVR0|RFOM0)
30: 079b      lsls r3, r3, #30        ; test FMP0[1:0] != 0
32: d101      bne  0x38               ; loop body
...
90: 68e3      ldr  r3, [r4, #12]      ; RMW read of RF0R
92: f043 0320 orr.w r3, r3, #32       ; RFOM0
96: 60e3      str  r3, [r4, #12]      ; write back
98: e7c9      b.n  0x2e               ; **immediately re-read RF0R**
```

and the overrun block at 0x06–0x28 (`lsls #27` tests bit 4; re-read; `orr #16`; store).

What the write-back of the *read* values can do, field by field:

* `FMP0` (0:1) is read-only: the stale count written back is ignored by hardware. No hazard from a count that
  changed between the `ldr` and the `str` (a message arriving in that window).
* `FULL0` (bit 3) is a hardware status flag; writing the value read has no documented effect.
* `FOVR0` (bit 4) is rc_w1: a RMW that read 0 and wrote 0 cannot clear an overrun that became set in between
  (it stays set — benign, it is only a diagnostic here, see §5 C-ring); the dedicated block at 0x22–0x28 reads
  FOVR0 again and writes 1 deliberately.
* `RFOM0` (bit 5): the only command bit. Writing 1 requests the release **of the current output mailbox**,
  regardless of the stale FMP0 bits in the same word.

So the RMW is not, in itself, a duplicate generator. Is a direct write better? The manual only defines the
command bit in the write direction; `CAN1->RF0R = CAN_RF0R_RFOM0;` would be the clean form (ST's SPL
`CAN_Receive()` also uses the `|=` form, and today's tree matches it statement for statement). **This is
recorded as a possible clean-up, not as the cause** (see §6: nothing in the register map or in the code
makes the RMW toggle between "0" and "2").

---

## 3. FIFO release vs. the `while (FMP0)` loop

`fifo_drain()` — `firmware_4/app/ican.c:457–526` (text + object code agree):

```
457      static void fifo_drain(void)
461-466  if (RF0R & FOVR0) { count; RF0R |= FOVR0; }
468      while (CAN1->RF0R & CAN_RF0R_FMP0) {        <-- re-reads RF0R at the top of EVERY pass
471-474      rir/rdtr/rdlr/rdhr = sFIFOMailBox[0].*  (4 reads of the output mailbox)
476-487      build CanFrame (id = rir >> 21, dlc = rdtr & 0x0F clamped to 8, data from RDLR/RDHR)
502          ican_ring_push(&s_ring, &f);
524          CAN1->RF0R |= CAN_RF0R_RFOM0;           <-- release, then loop straight back to 468
525      }
```

The reference manual's wording for the release (quoted in the ST community thread 132888):

> "If at least two messages are pending in the FIFO, the software has to release the output mailbox to access
> the next message." … "Cleared by hardware when the output mailbox has been released."

Two facts follow and matter here:

1. **`RFOM0` is cleared by hardware** — the bit stays 1 (at least) until the hardware has performed the
   release. The manual does **not** state how long that takes or whether a read of `RF0R` taken a few CPU
   cycles after the store already returns the decremented `FMP0` and the next message in the output
   mailbox. The ST community question 132888 asks exactly that ("Is the data consistency guaranteed when
   RFOM1 remains 1? … Should I read back RFOM1 and wait until it becomes 0 before reading the next
   message?"); ST escalated it and no public answer exists.
2. **The code re-tests `FMP0` immediately after the release store** (disassembly: `str` at 0x96 → `b 0x2e`
   → `ldr [r4,#12]` at 0x2e). Nothing in the loop waits for `RFOM0` to read back 0, nothing re-reads later.

So if the hardware has not yet updated `FMP0`/the output mailbox by that next read, the loop's test is still
true, the body runs again, the **same** message is copied a second time and pushed a second time, and a
second `RFOM0` is written while the FIFO is (or is about to be) empty. The host model quantifies this (§6,
T4: `releaseDelay` 1–2 → **2 pushes on every frame**, `releaseDelay` 3 → 3 pushes on every frame).

For reference:

* The **original V2.56 firmware** (`firmware/app/ican.c:146–206`) used the *same* loop and the *same* RMW
  (`:154` / `:204`), but only inside the RX0 ISR (no polling drain). An ISR-only drain is a different
  instruction stream from a PRIMASK-masked thread drain, which is a cheap A/B experiment to propose (§7d-2).
* ST's SPL `CAN_Receive()` releases the same way but reads/releases **one message per call** — it never
  re-tests `FMP0` right after the release; the next message is handled by the next call.

No path in `fifo_drain()` releases without having read the mailbox first, and no path reads the mailbox
without going through the loop's release. So "released twice for one read" / "read twice for one release"
can only occur by the stale-`FMP0` re-read above or by two overlapping drains (§4).

---

## 4. ISR vs. polling ownership

### 4.1 Configuration and entry points

| item | where |
|---|---|
| `CAN1->IER |= CAN_IER_FMPIE0` (mask 0x02, `stm32f10x.h:6282`) inside `ICAN_Init` | `ican.c:383` |
| `NVIC_EnableIRQ(USB_LP_CAN1_RX0_IRQn); NVIC_SetPriority(USB_LP_CAN1_RX0_IRQn, 1);` | `ican.c:384–385` |
| IRQn 20 shared with USB low-priority events (STM32F1) | comment `ican.c:561–563`; `usb.c:761–763` |
| `USB_LP_CAN1_RX0_IRQHandler`: `s_irqCount++`, `USB_IrqHandler()`, `fifo_drain()` | `ican.c:564–569` (object: `ldmia.w sp!,{r3,lr}` + tail `b.w fifo_drain`) |
| polling drain: `PROTO_PollCan()` → `ICAN_Service()` | `proto.c:1981`, `proto.c:2002`, `ican.c:604–629` |
| `PROTO_PollCan()` callers | `proto.c:2142` (from `PROTO_Poll`, main loop `main.c:508`), `menu.c:239` (`MENU_Run`), `menu.c:326` (`MENU_Demo`) |
| `ICAN_Service()` other callers | none (only `proto.c:2002`) |
| PRIMASK helpers (`mrs primask` / `cpsid i` / `msr primask`) | `ican.c:584–596` |

Generated `ICAN_Service` (object `ican.o`, call relocations unresolved):

```
 0: push {r4,lr}
 2: bl   ICAN_EnsureReady                     ; ican.c:611 (returns at once when s_initFault==0)
 6: ldr  r3, =0x40006400
 8: ldr  r2, [r3,#20] ; lsls #30 ; ittt pl    ; (CAN1->IER & FMPIE0)==0 -> set it (ican.c:613-614)
16: ldr  r2, [r3,#12] ; lsls r2,r2,#30
1a: beq  0x3a                                 ; FMP0==0 -> return           (ican.c:618-619)
1c: mrs  r4, PRIMASK
20: cpsid i                                   ; ican_irq_save()            (ican.c:621)
22: ldr  r3, [r3,#12] ; lsls #30 ; beq 0x32  ; re-check FMP0 -> s_pollDrained++ (ican.c:623-624)
32: bl   fifo_drain                           ; ican.c:626
36: msr  PRIMASK, r4                          ; ican_irq_restore()         (ican.c:628)
3a: pop  {r4,pc}
```

### 4.2 Intended model (and the one the code implements)

`ican.c:528–557` states the rule: *one drain at a time.* The ISR side needs no mask (an exception cannot
pre-empt itself, and the loop is not running while the ISR runs). The loop side saves PRIMASK, sets it,
drains, restores it — so the RX0 interrupt cannot be entered inside the drain. `ICAN_Pop()` (consumer) is
lock-free: it only advances `tail`; the producer only advances `head`.

### 4.3 Can the ISR and `ICAN_Service()` both drain FIFO0? — step-by-step verdict

* **Both may be entered**, but never **inside the same handshake**:
  * the ISR can pre-empt the loop at any instruction with `PRIMASK == 0`. The windows with `PRIMASK == 0`
    in `ICAN_Service` are: before `mrs` (line 621) and after `msr` (line 628). In the first window the ISR
    may drain first; the loop's masked re-check (0x22) then reads `FMP0 == 0` (does not count
    `s_pollDrained`) and calls `fifo_drain()` anyway — where the `while (RF0R & FMP0)` re-reads the register
    itself and finds 0 → no push. After `msr` the same happens. **One push in every case.**
  * inside the PRIMASK section the interrupt stays pending until `msr`; the restore makes it fire
    immediately, at which point the FIFO is already empty.
  * what if the interrupt fires **between the unlocked FMP0 peek (0x16) and `cpsid i` (0x20)**? The ISR
    drains and pushes the frame; `cpsid i` runs; the re-check reads `FMP0 == 0`; `fifo_drain` finds
    `FMP0 == 0`; nothing is pushed a second time (modelled: T2 boundary 1 → 1 push).
* **Stale pending count**: the unlocked peek at 0x16 can be stale in either direction. Stale "empty"
  (FMP0 read 0 just before a message landed) → the level interrupt (FMP0 ≠ 0 and FMPIE0 set) fires anyway,
  the ISR drains. Stale "full" → one wasted `fifo_drain()` that finds 0. Neither loses nor duplicates a frame.
* **Twice-released / skipped release**: one release per loop iteration; the iteration count equals the
  mailbox copies; there is no release without a copy. A release that "did not take" (§3) leaves FMP0 ≠ 0,
  so the next loop pass or the next interrupt/pass retries — it cannot vanish silently.
* **Exception**: none found. `USB_IrqHandler()` in front of `fifo_drain()` (shared vector) only lengthens
  the handler entry; it cannot touch FIFO0.
* **Caveat that is not a code defect**: the argument assumes `PRIMASK=1` really masks IRQ 20.
  `NVIC_SetPriority(..., 1)` programs a configurable priority and Cortex-M3 `cpsid i` masks every
  configurable-priority exception → holds. (Object code confirms `cpsid i`/`msr`.)

Host model T2/T3 confirms this: with the mask → 1 push at every pre-emption boundary; with the mask removed
→ the same overlap pushes 2 (the case the comment at `ican.c:528–557` describes).

---

## 5. Message-copy and dispatch sequence (one received frame)

```
   bxCAN FIFO0 (3-deep)                                   software
   ┌──────────────────────┐
   │ RX: id=0x2A0 dlc=8   │──FMP0 0x03≠0──► NVIC IRQ20 (level, FMPIE0)   NVIC_EnableIRQ/prio1 ican.c:384-385
   │   D = 01 00 00 00    │                        │
   └──────────────────────┘                        ├─► ISR ican.c:564-569: s_irqCount++ ; USB_IrqHandler() (usb.c:764)
                                                   │       └─► fifo_drain() ican.c:457
   main loop (main.c:508 PROTO_Poll)               │             ├ FOVR0 block            ican.c:461-466
   └► PROTO_PollCan()  proto.c:1981                │             ├ while (RF0R & FMP0)    ican.c:468
        ├ ICAN_DiagDump()  (DIAG build only)       │             │    ├ read RIR/RDTR/RDLR/RDHR  471-474
        ├ discovery_tick / session_tick / read_tick│             │    ├ build CanFrame          476-487
        ├ ICAN_Service()  ican.c:604 ──┐           │             │    ├ ican_ring_push()        502
        │   └ (PRIMASK) fifo_drain() ──┴───────────┴─────────────┤    └ RF0R |= RFOM0           524
        ├ while (ICAN_Pop(&id,data,&dlc))  proto.c:2004          │
        │      ICAN_Pop ican.c:645 → ican_ring_pop ican_ring.c:70-78
        │   └► PROTO_OnFrame(id,data,dlc)  proto.c:1197
        │        ├ g_canFrames++ ; s_canLastMs/s_canSeen       proto.c:1202-1204
        │        ├ 0x7E0 / discovery branches                 proto.c:1236-1354
        │        └ id == ID_UP (0x2A0): s_srcCan=1; handle_frame(data); s_srcCan=0   proto.c:1356-1365
        │              └ OP_PING (proto.c:444-467): send_frame(2, 0, ident)
        │                    ├ ICAN_Send(0x2A1, f)  proto.c:307 → ican.c:776-820 → ican_tx 741-774
        │                    ├ UART_SendByte(0xA5); UART_Send(f,8)  proto.c:309-310  ==> the COM5 0xA5 record
        │                    └ USB_WriteAll(0xA5+f, 9, 50)           proto.c:314-317
        └ STORE_Tick(); PROTO_ServiceSession()                 proto.c:2029, 2066
```

Notes that matter for "how many records per frame":

1. **The `0xA5` console record is emitted for every dispatch**, *after* `ICAN_Send()`. If `ican_tx()` refused
   the frame (all 3 TX mailboxes busy — `ican.c:741–774`, counted `s_txNoMailbox`, no retry —
   `ican.c:776–820`), the `0xA5` record still appears. So **#A5 records == #dispatches**; the bench's
   zero-record windows are zero dispatches, not a transmit drop.
2. **Every path to `handle_frame()`**: (a) the CAN path above (`proto.c:1362`), and (b) the UART/USB console
   parser `proto_byte()` (`proto.c:1935–1940`: 8 bytes after an `0xA5` sync → `handle_frame(s_buf)`), fed
   from `UART_Available()` / `USB_Available()` in `PROTO_Poll()` (`proto.c:2133–2138`). (b) is not driven by
   CAN traffic (a noise frame would have to compose `0xA5` + 7 bytes).
3. **Other `ICAN_Pop()` consumers** (all diagnostics, none running in the bench test): `ICAN_LoopbackTest`
   (`ican.c:956`, `:986`, `:1015`), `ICAN_AutoBaud` (`ican.c:1082`, `:1088`), console 'B' rate sweep
   (`proto.c:1696`) and console 'K' window (`proto.c:1776`); the last two also call `PROTO_OnFrame`.
4. **The ring has one push site (`ican.c:502`) and one pop site (`ican.c:650`)**; `ican_ring_push/pop`
   (object `ican_ring.o`) compile to the textbook SPSC pair: copy `f[head]` then store `head`
   (`0x16..0x28`), copy `f[tail]` then store `tail = (tail+1)&31` (`0x0e..0x26`). `head`/`tail` have one
   writer each; `ican_ring_init` zeroes head/tail and the three counters (`ican.c:317` only, from `ICAN_Init`).

---

## 6. Can any source-level execution sequence produce "0 or 2, alternating"?

Candidate list — what the code, the object dump and the host model (`firmware_4/tests/model/bxcan_fifo0_model.js`) say:

| # | mechanism | prediction | verdict |
|---|---|---|---|
| C1 | two drains overlap on one message (ISR + `ICAN_Service`) | 2 pushes | **prevented** — PRIMASK section + re-checks; model T2 = 1 push at every boundary; model T3 shows it takes the mask *off* to get 2 |
| C2 | ring pushes one frame twice / pops one twice | 2 or 0 | **no path**: one push site, one pop site, SPSC correct (object dump), model T5 (2 000 frames, random pre-emption) = same count/order |
| C3 | ring drops the frame | 0 pushes | only when the ring is **full** AND the frame is session-control (`ican_ring.c:56–60`); model T6: needs 31 queued control frames; impossible at 1 frame per 3 s with a drained ring; and a drop path does not *alternate* |
| C4 | `handle_frame()` twice per pop | 2 | no — single call at `proto.c:1362`; console path separate |
| C5 | CAN answer refused in `ican_tx()` | still 1 `0xA5` | contradicted by the observed 0-record windows (§5 note 1) |
| C6 | **stale-`FMP0` re-read inside `while (FMP0)`** (release latency after `RFOM0`) | **2 pushes on EVERY frame** (model T4: delay 1–2 → `2,2,2…`; delay 3 → `3,3,3…`) | **possible duplicate generator, but it cannot produce the "0" half nor an alternation** |
| C7 | dongle TX doubles the frame, or FIFO hardware duplicates on its own | 2 on the wire | contradicted by the bench matrix: one SLCAN line → one TX (TCS ok), `D` rx = records 1:1, no `0x2A0` echo |
| C8 | something inside the node toggles once per received frame | 0,2,0,2,… | **not found**; no toggling state in the inspected sources; no matching STM32F103 errata item found; the parity survives a dongle reset (so it is node-resident), but the source has no per-frame toggle |

**Answer to task question 5:** no source-level execution sequence in `firmware_4` produces the alternating
0/2 pattern. The one code-level mechanism that can double a single FIFO message is C6 (the loop re-testing
`FMP0` one loop pass after the `RFOM0` store, before the hardware release is visible); it predicts a *constant*
duplicate, not a toggle, and it cannot lose a frame. C8 (an unidentified toggling state in the node or in the
F103's bxCAN — e.g. a silicon behaviour not in the sheets we could consult) is the only shape that fits the
bench data, and it is *not* derived here — it is an open question.

What is ruled out with evidence: the ring, the consumer, the dispatcher, the answer path and the
PRIMASK/ownership hand-over (C1–C5); the dongle and the wire (C7, previous session). What remains: C6
(partial: duplicates only) and C8 (unknown).

---

## 7. Minimum diagnostic instrumentation (proposed; nothing built, flashed or run)

### (a) The DIAG_TRACE build already in the tree answers the first question

`-Define DIAG_TRACE=1` compiles in, with **no other change**:

* `[RX] id=2A0 dlc=8 d=…` — one record **per message copied out of FIFO0** (`ican.c:489–495`, `diag_push`),
  printed later from the main loop by `ICAN_DiagDump()` (`ican.c:95–177`, called at `proto.c:1989`).
* `[DIAG] rx=… qfull=… qmax=… txok=… txfail=… ldata=… lctl=… over=… fovr=… txnom=…` — `rx` = frames
  **removed from FIFO0** (every id, counted at `ican.c:491–492`), `fovr` = overruns seen, `lctl` = control
  frames dropped by a full ring, `over` = overwrites.
* `[DISP] id=2A0 dlc=8 op=01 st=… sid=… gen=… have=…` — entry to `PROTO_OnFrame` for 0x2A0/0x7E0
  (`proto.c:1206–1228`).
* `[Q] FULL - dropped …` — a frame a full ring refused (`ican.c:510–518`).

A pre-built 500 kbit/s DIAG image from this same V3.6 source exists: `work/v36/images/B-500k-diag-full.bin`
(build log `work/v36/images/build-B-500k-diag.txt`; it is **not** the image on the node — see
`firmware_4/work/v37/V37_RELEASE_REPORT.md` §10). Four PING submissions with COM5 captured would discriminate directly:

| what the DIAG console shows for ONE submission | conclusion |
|---|---|
| one `[RX]` + one `[DISP]` | FIFO copy, ring and dispatch are 1:1 on that frame → the "0/2" seen on the wire would have to come from somewhere else (contradicts C1–C6; re-read the bench capture) |
| **two `[RX]` copies of one 0x2A0** | the double copy is inside `fifo_drain()` — C6 (release-latency re-read) or a hardware re-read; `[DIAG] rx` will read 2 for 1 too |
| one `[RX]` + two `[DISP]` | the duplicate is after the ring (`ican_ring`/pop) — contradicts model T5 → a ring bug |
| one `[RX]` + zero `[DISP]` | pushed but not popped (consumer side) |
| `[Q] FULL` / `lctl>0` or `fovr>0` | the drop is the ring-full / overrun path (C3) — contradicting the bench expectation, so check the counters first |

Because `[RX]` records are emitted **inside** `fifo_drain` (bounded 12-byte copies, never printing) and
`[DISP]` is printed from the main loop, these lines do not perturb the ISR timing that is under test.

### (b) If the DIAG image is not enough — the extra counters that pin C6

Add (do not print in the ISR; print via a console key like 'Q', as the rule at `ican.c:14–21` requires):

1. per `fifo_drain()` call: `FMP0` read before the loop, after the loop, and the **number of loop
   iterations**; a flag/counter when two successive iterations returned the **same identifier** (the
   same-message re-read signature);
2. a counter of `RF0R` read-backs taken right after the release store with `RFOM0` still reading 1
   (measures the hardware release latency directly; tells whether the timing hazard of §3 exists at all);
3. `s_irqCount` (exists, `ican.c:558`, incremented at `:566`) and `s_pollDrained` (exists, `:559`,
   `:624`) — exposed (see (c));
4. `s_fifoOverruns` and `s_txNoMailbox` are already readable via `ICAN_RingStats()` (`ican.c:663–671`).

### (c) Existing diagnostic hooks that are dead code today

`ICAN_RxIrqSeen()` (`ican.c:633`), `ICAN_RxByPollSeen()` (`ican.c:640`), `ICAN_TxWaitMax()`
(`ican.c:675`) and `ICAN_InitFault()` (`ican.c:310`) are declared in `ican.h` (14, 36–37, 46) and defined,
but **no caller exists anywhere in `firmware_4/app`** (grep). The comment at `proto.c:1343` says "go to the
console only", yet nothing prints them. Wiring `ICAN_RxIrqSeen()/ICAN_RxByPollSeen()` into the console
self-report would immediately say which of the two drain paths is carrying the traffic — a one-line,
zero-risk first measurement.

### (d) Hardware experiments worth doing once hardware work is allowed (separate from the build above)

1. the DIAG image of (a), four PINGs, COM5 captured;
2. **A/B the drainer**: a build with the polling drain disabled (ISR only — the V2.56 shape) and one with
   the RX0 NVIC IRQ disabled (poll only: `ICAN_Service` is the only drainer; note the level IRQ would
   then be pending but masked in NVIC). Same eight PINGs. This separates C1-shaped effects and gives the
   ISR-only timing of C6;
3. **measure the release latency on the scope**: toggle a debug GPIO right after the `RF0R |= RFOM0`
   store and again after the next `RF0R` read that shows `FMP0 == 0`; or read back `RF0R` in a spin loop
   right after the store and count iterations to `RFOM0 == 0`;
4. chip identity: read `DBGMCU_IDCODE` (confirms a genuine ST STM32F103R8T6, as the board documentation
   states, and not a clone with a different bxCAN);
5. optional clean-up to test *afterwards* (not a claimed fix): direct command write
   `CAN1->RF0R = CAN_RF0R_RFOM0;` instead of the RMW, and/or re-reading `FMP0` only after `RFOM0` reads 0
   (with a bounded wait), as a controlled A/B.

Do not flash or run anything from this audit; the steps above are for the next authorised hardware session.

---

## 8. What is proven and what is not

### Proven (source + object code + host model)

1. **`CAN_RF0R` layout**: `FMP0[1:0]` = bits 0–1 (0x03), `FULL0` = bit 3 (0x08), `FOVR0` = bit 4 (0x10),
   `RFOM0` = bit 5 (0x20); bit 2 reserved. The vendored `stm32f10x.h` and the ST SVD agree. The "header
   shifted by one bit" note in the R6 report is withdrawn. `CAN_IER_FMPIE0` = bit 1 (0x02).
2. **The `RF0R |= RFOM0` read-modify-write is harmless per the register map** (FMP0 read-only, FULL0
   status, FOVR0 rc_w1, RFOM0 the only command bit); a direct write would be cleaner but the RMW is not a
   duplicate/loss mechanism by itself.
3. **One push site, one pop site, one `handle_frame()` call per pop** for CAN frames; ring SPSC logic
   correct in source and in the GCC 13.2.1 object code; 2 000-frame interleaved model run shows no
   duplicate and no loss.
4. **Concurrent ISR + polling drain cannot double-copy a message in this code**: PRIMASK section +
   re-checks + the `while` test inside `fifo_drain()` make every pre-emption boundary yield exactly one
   push (model T2). Without the mask it would be two (model T3) — which is what the comment at
   `ican.c:528–557` exists to prevent.
5. **#`0xA5` records == #dispatches** (the mirror is written after `ICAN_Send()` unconditionally), so the
   bench's 0-record windows are 0 dispatches.
6. **No source-level execution sequence produces the alternating 0/2.** The only code-level duplicate
   generator is the stale-`FMP0` re-read after `RFOM0` (C6) and it yields a constant duplicate (model T4).

### Not established / uncertain

1. **The hardware release latency of `RFOM0`** — whether `FMP0`/the output mailbox are updated by the
   first `RF0R` read after the store. Not stated in the manual; the ST community question about exactly
   this is unanswered. So C6 is *plausible but unproven* — and the identical loop in V2.56 worked in the
   field, which argues against a gross systematic violation.
2. **What toggles once per received frame** (the 0/2 alternation, C8). No toggling state exists in the
   inspected sources; no matching STM32F103 errata item was found; the parity continues across a dongle
   reset (node-resident) and includes one "1" on the first frame of the 14:48 session. This remains the
   central open question.
3. **The die**: board docs say STM32F103R8T6 (`docs/hw/pinout-hardware-vs-firmware.md:36`); no clone
   evidence — but not verified by `DBGMCU_IDCODE` in this session.
4. Anything about the ESP32 dongle's TWAI beyond what the previous session measured (one TX per SLCAN line,
   TCS confirmed, `D` rx = records 1:1, no `0x2A0` echo) — out of scope here.
5. Whether the DIAG image `B-500k-diag-full.bin` prints as expected on this bench — it was built in the R6
   session but never run on the bus with PING traffic recorded (no `[RX]`/`[DIAG]` captures exist anywhere
   under `work/v36` — grep found none).

---

## 9. Host-side tests created / run

| file | state | what | result |
|---|---|---|---|
| `firmware_4/tests/model/bxcan_fifo0_model.js` | **new** (untracked) | host model of `fifo_drain()` (ican.c:457–526), `ICAN_Service()` + ISR hand-over (604–629 / 564–569), `ican_ring_push/pop` (ican_ring.c:32–78), and a parameterised bxCAN FIFO0 register block (`releaseDelay`) — T1..T7 as described in its header | `node firmware_4/tests/model/bxcan_fifo0_model.js` → **14 checks, 0 failure(s)** (T4 prints: delay 1 → `2,2,2,2,2,2`; delay 2 → same; delay 3 → `3,3,3,3,3,3`) |
| `firmware_4/tests/model/ring_model.js` | existing | re-run to confirm the ring logic is still green | **33 checks, 0 failure(s)** |
| `firmware_4/tests/proto_ping_test.c` (QEMU, real `proto.c` + `ican_ring.c`, 101 checks) | existing (V3.7) | protocol layer 1:1 (cannot bind bxCAN; the two `ican.c` receive calls are stubbed) | quoted from `firmware_4/work/v37/V37_RELEASE_REPORT.md` §3.3 — all pass |

Software tests vs hardware behaviour: QEMU cannot emulate the STM32F103 bxCAN FIFO, so `proto_ping_test.c`
says nothing about the register handshake; the new model makes the handshake an explicit parameter and
shows what each assumption predicts (duplicate: yes; 0: no; alternation: no).

---

## 10. Git status and preservation check

```
branch                      fix/v36-nand-can-flow-control
HEAD                        b3e7a5e  firmware: V3.7 gate closed - duplicate-PING cause unresolved, no release change
staged                      nothing
modified tracked (4, pre-existing, untouched by this audit):
  landing_node_LCD/work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md
  landing_node_LCD/work/v36/sim/harness.c
  landing_node_LCD/work/v36/sim/out/store_harness_qemu.elf
  landing_node_LCD/work/v36/sim/proposed/run-qemu.ps1
untracked before this audit 57 entries (evidence, obj dirs, dongle fw backups, ...) — preserved
new in this audit (2):
  landing_node_LCD/work/v36/STM32_BXCAN_FIFO0_DUPLICATE_DISPATCH_AUDIT.md   (this file)
  landing_node_LCD/firmware_4/tests/model/bxcan_fifo0_model.js              (host model, §9)
no source file changed; nothing built, flashed, transmitted, committed or pushed;
no hardware was accessed in this audit.
```

Scratch files (not part of the repository): `C:\Temp\ican_disasm.txt`, `C:\Temp\ring_disasm.txt`, plus the
earlier session temp logs — nothing under the repository tree except the two files listed above.

---

## 11. The two-packet UID reply (0x7E0 identity answer) — checked, it is not the discrepancy

Prompted by: "the node replies its UID, and since the UID is long we use two CAN packets for it — make sure
this does not create the discrepancy."

### 11.1 What the two-frame reply is

| direction | id | d0 | d1 | payload | where |
|---|---|---|---|---|---|
| host → node | 0x7E0 | `'I'` 0x49 | 0x00 = `DISC_REQ` | d2..d3 seed, d4 round, d5 mask lo, d6 flags, d7 mask hi | proto.h:54–60, proto.c:1236–1307 |
| node → host | 0x7E0 | `'I'` | **0x81 = `DISC_ANS0`** | uid[0..5] (6 bytes) | `discovery_tick()` proto.c:1962–1968 |
| node → host | 0x7E0 | `'I'` | **0x82 = `DISC_ANS1`** | uid[6..9], floor, flags | proto.c:1972–1977 |

One accepted request → a *scheduled* pair, not a back-to-back double send: the node computes its slot
`disc_slot(UID, seed, round)` in 0..15 (proto.c:142–152), arms `s_discPart = 0; s_discAt = msTimer +
slot*40` (proto.c:1301–1302), and `discovery_tick()` — the first call in `PROTO_PollCan()`
(proto.c:1992) — sends half 0, then sets `s_discPart = 1; s_discAt = msTimer + 3` (proto.c:1968–1969) so
half 1 goes 3 ms later, and finally `s_discPart = 0xFF` (proto.c:1976). Two frames per request is
**by design**; they are two *different* frames (d1 0x81 vs 0x82), and the host pairs them by d1 rather
than by count: `tools/lcd-can-v36-upload.js:537–541` takes `ans.find(b => b[1] === 0x81)` and
`ans.find(b => b[1] === 0x82)`.

### 11.2 Why it cannot be the 0/2 seen on PING

1. **Different transmit primitive.** The halves leave through `ICAN_Send(0x7E0, r)` (proto.c:1978), not
   `send_frame()`. The `0xA5` record on COM5/USB is written only inside `send_frame()` (proto.c:309–317).
   The bench metric ("node A5 records" = 0 or 2) is therefore blind to the UID reply: it can neither add
   a record nor remove one.
2. **State is request-latched and idle otherwise.** `s_discPart` is 0xFF from `PROTO_Init` (proto.c:120,
   1506; `s_discSeen = 0` at 1507). The only writers of `s_discPart ∈ {0,1}` are inside the `id ==
   ID_DISC` request branch (proto.c:1236–1307), and line 1257 rejects any frame whose d1 is not
   `DISC_REQ` — so the two answer halves cannot re-arm the node (that was the V3.0 bug, fixed in V3.1).
   In the PING bench the wire carried only `t2A0 01 00 …` (api-ping-v1015.txt:9–30; cycle_test2.txt; the
   dongle `Y` counters show exactly one TX per sent line), so no identity request ever reached the node
   and `discovery_tick()` returned at its first line (proto.c:1957) on every pass.
3. **No shared state with the PING path.** `s_discPart/s_discAt/s_discRound/s_discSeed/s_discSeen` are
   referenced only in the 0x7E0 request branch and in `discovery_tick()` (grep of proto.c: 120–124,
   1278–1302, 1506–1507, 1957–1976). `handle_frame()` / `case OP_PING` (proto.c:444–467) and
   `send_frame()` never read or write them. The only shared resource is the three bxCAN TX mailboxes, used
   transiently by `ican_tx()` (ican.c:741–774) with nothing retained between frames — and in the bench
   no discovery frame was ever queued.
4. **A duplicate half cannot inflate an answer count.** If a half were ever sent twice, the host's
   `ans.find(...)` takes the first of each d1 — still one pair, same UID bytes.

### 11.3 What the two-frame reply *can* do wrong (its own 0/2 risks — none of them is the PING alternation)

| # | mechanism | shape | where |
|---|---|---|---|
| D1 | state advanced **before** the send is known to have succeeded: `s_discPart` / `s_discAt` are updated first, `ICAN_Send()` runs last, and `ican_tx()` drops on a full 3-mailbox timeout with no retry — so a lost half is never re-sent and the node has already moved on | host sees 1 of 2 → the tool needs both halves and reports "no identity answer" | proto.c:1968–1978, ican.c:741–820, tools/lcd-can-v36-upload.js:537–540 |
| D2 | duplicate-request guard: an identical repeat (same seed/round, without `DISC_FRESH`) is answered with **nothing** | 2 then 0, 0, 0 … for the same request frame | proto.c:1281–1282 |
| D3 | a second valid request inside the 3 ms gap between the halves re-arms half 0 | ANS0, ANS0, ANS1 (a genuine duplicate 0x81) | proto.c:1301 + 1968–1969 |
| D4 | slot mask: `if ((mask & (1 << slot)) == 0)` stays silent, and the slot changes with the round (`disc_slot` mixes seed and round) | a host that masks a slot range legitimately gets 0 in some rounds | proto.c:1292–1299, 142–152 |

The production identify tool is immune to D2 (it sets d6 = 0x01 `DISC_FRESH` and a new seed on each of its
three attempts — tools/lcd-can-v36-upload.js:531–536) and to D4 (mask 0 is read as `DISC_MASK_ALL`,
proto.c:1270–1271). D1 is possible only under TX-mailbox pressure (e.g. inside an upload burst); D3 needs
two requests within 3 ms of each other.

### 11.4 Coverage

The discovery path has **no test** in `firmware_4/tests`: a grep for `DISC|discovery|7E0` over
`tests/*.c`, `tests/*.js` and `tests/model/*.js` matches only a comment in `can_ring_test.c:10`.
`proto_ping_test.c` stubs the CAN receive side and does not exercise the `ID_DISC` branch or
`discovery_tick()`, so the state machine of 11.1 (dedupe, mask, slot, the 3 ms half gap) is untested by the
suite. A small host model of `discovery_tick()` would close that gap; it is not written here.

### 11.5 Verdict

The two-packet UID reply is **not** the source of the 0/2: it is a different id (0x7E0), a different
transmit primitive (no `send_frame`, no `0xA5` record), it is armed only by an identity request that the
bench never sent, and it shares no state with `handle_frame()` / OP_PING. Its own failure modes (D1–D4)
are request-driven and can only give one missing half or a re-armed half under specific conditions — never
a per-0x2A0-frame 0/2, 0/2 alternation. The open item of §6 (C8, the unknown per-frame toggle) is unchanged
by this check.






