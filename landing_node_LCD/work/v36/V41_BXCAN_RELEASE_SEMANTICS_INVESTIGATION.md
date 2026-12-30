# V4.1 bxCAN FIFO0 release-semantics investigation (read-only)

**Question settled here:** after `RFOM0` is written, is the next bxCAN FIFO0 output mailbox guaranteed to be
ready for immediate reading, even when two or three frames are pending?

**Short answer:** **RM0008 does not say that.** It documents a causal sequence ("the software has to release
the output mailbox to access the next message") and a hardware completion indicator (`RFOM0` "cleared by
hardware when the output mailbox has been released"), but it gives no latency and no statement that the *next*
read sees the next message. The only hardware measurement on this bench (`diag4`) shows that the release is
**not yet complete ~3 instructions after the write** (`FMP0` still reads the pre-release value in every one of
418 multi-copy drains). So for `FMP0 = 1` V4.1 is safe by construction; for `FMP0 = 2` and `3` V4.1 is
**UNPROVEN and probably unsafe**, because its second mailbox read happens ~4-6 CPU cycles after the `RFOM0`
write - i.e. inside the window in which the hardware demonstrably has not finished the release yet.

---

## 1. Repository and source identity

| item | value |
|---|---|
| repository root | `D:/Projects/Autinor` (`landing_node_LCD` is a subdirectory) |
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` |
| `git status --short` | 115 lines, identical to the state left by the V4.1 fix task (`C:\Temp\inv41_status.txt`); this investigation changed nothing |
| firmware | `landing_node_LCD/firmware_4`, version V4.1 (`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 1`) |
| target device (per board docs) | STM32F103R8T6 - medium-density STM32F103x8 |

Documents read for this investigation (all in the repository, unmodified):
`work/v36/FIFO0_SNAPSHOT_DRAIN_FIX_REPORT.md`, `work/v36/STM32_BXCAN_FIFO0_DUPLICATE_DISPATCH_AUDIT.md`,
`work/v36/CAN_NAND_TIMING_AND_SYNC_AUDIT.md`, `firmware_4/app/ican.c`, `firmware_4/app/ican_ring.c/.h`,
`firmware_4/tests/model/bxcan_fifo0_model.js`, `firmware_4/vendor-cmsis/.../stm32f10x.h` (CAN_RF0R bits),
`firmware_4/out/build.txt` (V4.1 production defines).

## 2. V4.1 source and binary SHA-256 (as found; unchanged by this task)

| file | size | SHA-256 |
|---|---:|---|
| `firmware_4/app/ican.c` | 61 492 | `D57F750566C38CDFE370774FC6255F0EC44AF6CD822AE89DBDB3812C8A43EBB5` |
| `firmware_4/app/app.h` | 94 454 | `127F1A2A3A074F990AAE1FDC7B09F4ECDF826EA004372E4280350DEC067DEA0A` |
| `firmware_4/tests/model/bxcan_fifo0_model.js` | 31 274 | `6B00231B977CF3ACAD6E40B3AB08CABD63B5A39877B9C7B78732FF12A949E320` |
| `firmware_4/app/out/lcdnode.bin` | 43 156 | `12FEAECCF2D765F8F5D2CD669C5CE03FD999A88FE2D85E7CBE44D47A601DC026` |
| `firmware_4/app/out/lcdnode.elf` | 565 424 | `01D26C8F7C10FB4AA00B7C0B5A80E541804BC8DF7E181D09AB8A2561CD65145C` |
| `firmware_4/app/out/lcdnode.hex` | 121 476 | `5B0FD12F87CEAA8EEBA7D7E287EA9BCC8EBFC5D0C363E491BF27AD2295A94508` |
| `firmware_4/out/lcdnode-full-v4.1.bin` | 51 348 | `88B56997E9FC5B058688E70E653123321DAD70D105F33F75A1FA1B9851388969` |
| `firmware_4/out/lcdnode-full-v4.1.hex` | 126 252 | `68700A0862C968F4A8F7565A29521E387A9DCE62773A189590D66C42D93605FE` |

Related diagnostic images used as evidence below (already in `firmware_4/out/`, not rebuilt):
`lcdnode-full-v4.0-diag4-500k.bin` 54 568 B `8777A5585EEC6E7E93C944CAD9366976991B6A9EF35F8E40BF14BC032F14A0A5`
(old loop + DIAG counters), `lcdnode-full-v4.0-diag6-500k.bin` 54 576 B
`3899173A635930DB53F3C33F2A84A6399B83E11928EEF630B5EDF89C2AC6382A` (snapshot loop + counters; the
algorithm V4.1 now ships).

V4.1 `fifo_drain()` source: `ican.c:484-591`; snapshot at `:518`; loop `:520-579`; release `:578`.
V4.0 (pre-fix) loop, from the preserved before-image `C:\Temp\v41_before\lcdnode.elf`: condition re-read at
`0x08008fb6`, release store at `0x0800901e`, branch back at `0x08009020`.

## 3. Exact hardware and reference-manual identity

| document | revision / date | used for |
|---|---|---|
| ST **RM0008** - "STM32F101xx, STM32F102xx, STM32F103xx, STM32F105xx and STM32F107xx advanced Arm-based 32-bit MCUs", Reference manual, 1136 pages (downloaded from st.com; `C:\Temp\rm0008.pdf`, text extracted with pypdf) | **Rev 21, February 2021** | bxCAN receive FIFO / CAN_RF0R / CAN_IER wording |
| ST **ES096** - "STM32F101x8/B, STM32F102x8/B and STM32F103x8/B medium-density device limitations", Errata sheet, 31 pages | **Rev 15, March 2022** | applicable errata for STM32F103x8 |
| ST **PM0056** - "STM32F10xxx/20xxx/21xxx/L1xxxx Cortex-M3 programming manual", 156 pages | **Rev 7, December 2024** | Cortex-M3 memory ordering / barriers |
| ST HAL driver `stm32f1xx_hal_can.c` (STMicroelectronics/stm32f1xx-hal-driver, `master`) | fetched 2026-12-16 | ST reference software sequence for receiving a frame |
| CMSIS-SVD `STM32F103xx.svd` v1.3 (cmsis-svd-data) | — | register/field bit positions only (no descriptive text in the SVD for CAN) |
| `firmware_4/vendor-cmsis/CM3/DeviceSupport/ST/STM32F10x/stm32f10x.h:6269-6282` | vendored | `CAN_RF0R_FMP0=0x03`, `FULL0=0x08`, `FOVR0=0x10`, `RFOM0=0x20`, `CAN_IER_FMPIE0=0x02` (matches RM0008 p.679-680) |

**Errata check (ES096 Rev 15):** the only bxCAN item is §2.11.1, page 23: *"bxCAN time-triggered
communication mode not supported ... The TTCM bit of the CAN_MCR register must be kept cleared."* The only
other CAN mention is §2.3.1 "USART1_RTS and CAN_TX" (pin). **There is no erratum about FIFO0 release, RFOM,
FMP or receive-mailbox access.**

**Limitation:** the ARMv7-M Architecture Reference Manual was not fetched (not needed: PM0056 covers the
ordering question with the same rules and is the ST document for this core). RM0008 section numbers quoted
below are the section titles and PDF page numbers as printed in Rev 21.

---

## 4. RFOM0 semantics (RM0008 Rev 21 quotes and what they do / do not say)

### 4.1 The register text (p. 679, §24.9.2 CAN control and status registers, "CAN receive FIFO 0 register (CAN_RF0R)")

> **Bit 5 RFOM0: Release FIFO 0 output mailbox**
> Set by software to release the output mailbox of the FIFO. The output mailbox can only be released when at
> least one message is pending in the FIFO. Setting this bit when the FIFO is empty has no effect. If at least
> two messages are pending in the FIFO, the software has to release the output mailbox to access the next
> message.
> Cleared by hardware when the output mailbox has been released.

Access type printed in the register diagram: `rs` (read/set). (The RFOM1 wording on p.680 of the same manual is
identical.)

### 4.2 The FIFO state machine text (p. 663, §24.7.3 Reception handling, "FIFO management", Figure 229)

> Starting from the empty state, the first valid message received is stored in the FIFO which becomes
> pending_1. The hardware signals the event setting the FMP[1:0] bits in the CAN_RFR register to the value 01b.
> The message is available in the FIFO output mailbox. The software reads out the mailbox content and releases
> it by setting the RFOM bit in the CAN_RFR register. The FIFO becomes empty again. If a new valid message has
> been received in the meantime, the FIFO stays in pending_1 state and the new message is available in the
> output mailbox.
>
> If the application does not release the mailbox, the next valid message will be stored in the FIFO which
> enters pending_2 state (FMP[1:0] = 10b). The storage process is repeated for the next valid message putting
> the FIFO into pending_3 state (FMP[1:0] = 11b). At this point, the software must release the output mailbox
> by setting the RFOM bit, so that a mailbox is free to store the next valid message. Otherwise the next valid
> message received will cause a loss of message.

(Figure 229 is drawn as a state diagram in which every transition labelled "Release Mailbox / RFOM=1" is a
single state change EMPTY -> PENDING_1 -> PENDING_2 -> PENDING_3 -> ...; the figure encodes one release per state
transition, not a queued batch.)

### 4.3 The receive-mailbox paragraph (p. 668, §24.7.5 Message storage, "Receive mailbox")

> When a message has been received, it is available to the software in the FIFO output mailbox. Once the
> software has handled the message (e.g. read it) the software must release the FIFO output mailbox by means
> of the RFOM bit in the CAN_RFR register to make the next incoming message available.

### 4.4 The general FIFO description (p. 662, §24.7.3 Reception handling)

> For the reception of CAN messages, three mailboxes organized as a FIFO are provided. In order to save CPU
> load, simplify the software and guarantee data consistency, the FIFO is managed completely by hardware. The
> application accesses the messages stored in the FIFO through the FIFO output mailbox.

### 4.5 Answers to the questions of §2.A

| # | question | answer | class |
|---|---|---|---|
| 1 | What happens when software writes RFOM0? | Software **requests** the release of the FIFO output mailbox; the hardware performs it and clears RFOM0 when done ("Set by software ... Cleared by hardware when the output mailbox has been released", p.679). Writing it on an empty FIFO has no effect (p.679). | DOCUMENTED GUARANTEE |
| 2 | Does the write immediately release the mailbox? | Not stated. The bit being set by software and **cleared by hardware** implies the release is performed after the write; the manual gives no time. | DOCUMENTED (asynchronous), latency UNSPECIFIED |
| 3 | Does bxCAN immediately advance the mailbox to the next pending frame? | Not stated. The manual says the release is what makes the next message accessible ("the software has to release the output mailbox to access the next message", p.679), without saying when. | causal part DOCUMENTED, timing UNSPECIFIED |
| 4 | Is the next mailbox guaranteed readable by the next peripheral read instruction? | **No such guarantee is written anywhere in RM0008.** Nothing in §24.7.3, §24.7.5, §24.9.2 ties the next read to the completion of the release, and the only completion signal the manual provides is RFOM0 reading 0. | NOT DOCUMENTED -> UNPROVEN |
| 5 | Does the manual specify a delay, read-back, synchronisation or polling after RFOM0? | **No.** No delay, no read-back requirement, no "wait until RFOM0 is cleared" sentence anywhere in the FIFO management (§24.7.3), message storage (§24.7.5) or register (§24.9.2) text. Equally, the manual does not say a read-back is *unnecessary*. | NOT DOCUMENTED (neither required nor excluded) |
| 6 | Is RFOM0 self-clearing? | Yes, by hardware: "Cleared by hardware when the output mailbox has been released" (p.679). It is set by software and cleared by hardware, so it is the hardware-visible "release in progress / done" flag. | DOCUMENTED GUARANTEE |
| 7 | What happens to FMP0 after a successful release? | "FMP is decreased each time the software releases the output mailbox by setting the RFOM0 bit" (p.680). | DOCUMENTED GUARANTEE (causality only, no timing) |
| 8 | Can FMP0 temporarily report a stale value after RFOM0? | The manual does not address it. Since the release is asynchronous (RFOM0 cleared by hardware *when performed*), a read taken before the hardware has performed it would naturally see the pre-release count. **Measured on this silicon:** yes - 418/418 drains (§8). | NOT DOCUMENTED; MEASURED ON HARDWARE |

**Precision note:** "the hardware performs the release" is documented; "the release has a duration" follows from
RFOM0 being a hardware-cleared flag; "the duration is N cycles and the mailbox is already updated before FMP0
changes" is **not** documented anywhere.

---

## 5. FMP0 update semantics

RM0008 Rev 21, p. 680 (inside the CAN_RF0R description):

> **Bits 1:0 FMP0[1:0]: FIFO 0 message pending**
> These bits indicate how many messages are pending in the receive FIFO.
> FMP is increased each time the hardware stores a new message in to the FIFO. FMP is decreased each time the
> software releases the output mailbox by setting the RFOM0 bit.

p. 664 (§24.7.3, "Reception related interrupts"):

> Once a message has been stored in the FIFO, the FMP[1:0] bits are updated and an interrupt request is
> generated if the FMPIE bit in the CAN_IER register is set.

p. 673 (§24.8 bxCAN interrupts):

> The FIFO 0 interrupt can be generated by the following events:
> - Reception of a new message, FMP0 bits in the CAN_RF0R register are not '00'.

p. 682 (CAN_IER):

> **Bit 1 FMPIE0: FIFO message pending interrupt enable**
> 0: No interrupt generated when state of FMP[1:0] bits are not 00b.
> 1: Interrupt generated when state of FMP[1:0] bits are not 00b.

What this does and does not give V4.1:

* `FMP0` is a counter with documented increment (store) and decrement (release) events, and `FMP0 != 0` is the
  documented interrupt condition. A frame arriving after the snapshot therefore keeps the RX0 interrupt asserted
  until drained - the V4.1 "a late frame is taken by the next interrupt / poll" argument rests on the documented
  interrupt condition (p.664, p.673, p.682), not on an assumption. **DOCUMENTED GUARANTEE.**
* RM0008 gives **no atomicity or ordering promise between the FMP0 update and the output-mailbox register
  update**. It does not say the mailbox becomes readable at the same instant FMP0 decrements, nor the opposite.
  Treating "FMP0 is decremented" and "the output mailbox presents the next message" as one instant is an
  assumption. (The only single event the manual names for both is "the release": p.680 ties FMP0's decrement to
  the release; p.679 ties clearing RFOM0 to the release having been performed; neither gives a time order.)

---

## 6. Cortex-M3 / APB ordering analysis

### 6.1 The memory attribute of CAN1

PM0056 Rev 7, Table 12 "Memory access behavior" (p. 26): the range `0x40000000-0x5FFFFFFF` is the **Peripheral**
region, memory type **Device**, XN. `CAN1` is at `0x40006400`, `CAN1->RF0R` at `0x4000640C`,
`CAN1->sFIFOMailBox[0]` at `0x400064B0..0x400064BC` - all in that region.

### 6.2 What the core guarantees (PM0056 Rev 7, §2.2.1/§2.2.2, p. 25)

> **Device**: The processor preserves transaction order relative to other transactions to Device or
> Strongly-ordered memory.
>
> ... For two memory access instructions A1 and A2, if A1 occurs before A2 in program order, the ordering of the
> memory accesses caused by two instructions is: [Table 11]

Table 11 (p. 25): A1 = *Device access, non-shareable*, A2 = *Device access, non-shareable* -> **`<`**, with the
footnote *"`<` means that accesses are observed in program order, that is, A1 is always observed before A2."*
And from §2.2.1: *"The different ordering requirements for Device and Strongly-ordered memory mean that the
memory system can buffer a write to Device memory, but must not buffer a write to Strongly-ordered memory."*

So, on this core, the sequence generated by V4.1 (and by V4.0) - `str [CAN1->RF0R]` then `ldr [CAN1->sFIFOMailBox[0]]`
- **is ordered at the bus level**: the AHB/APB write to `RF0R` is completed (or at least ordered ahead of) the
  next read. Verified in the production disassembly: the `str` to `[r5,#12]` (RF0R) is followed, after the loop
  test, by `ldr.w r0,[r5,#432]` (RIR) with no compiler reordering (`C:\Temp\v41_dis_after_u8.txt`, addresses
  `0x800902a`, `0x800902c`, `0x8008fc2`, `0x8008fc8`).

### 6.3 Does a DMB/DSB or a read-back help?

PM0056 Rev 7, §2.2.4 (p. 26-27):

> **DMB**: The Data Memory Barrier (DMB) instruction ensures that outstanding memory transactions complete
> before subsequent memory transactions.
> **DSB**: The Data Synchronization Barrier (DSB) instruction ensures that outstanding memory transactions
> complete before subsequent instructions execute.
> **ISB**: The Instruction Synchronization Barrier (ISB) ensures that the effect of all completed memory
> transactions is recognizable by subsequent instructions.
> ... Memory accesses to Strongly-ordered memory, such as the system control block, do not require the use of DMB
> instructions.

Applied to this problem:

* **DMB**: only orders outstanding memory *transactions*. The RF0R store and the mailbox load are already
  ordered (Table 11). A DMB cannot make the bxCAN peripheral finish its internal release. **No value.**
* **DSB**: waits for outstanding bus transactions to complete before continuing. The write has to complete
  anyway before the ordered mailbox read may proceed (Device ordering). What the DSB cannot do is wait for the
  *peripheral* to update its registers after the write - that is inside the bxCAN, visible only through its
  registers (RFOM0/FMP0). **No value for the release latency.**
* **A read-back of `RF0R` reading `RFOM0 == 0`** *is* the documented completion indication (p.679) and is the
  only architectural thing that tracks the release; it is not a barrier but a status check. V4.1 does not do it.
  RM0008 does not require it, and ST's HAL does not do it either (§6.4) - but ST's HAL also never reads the
  mailbox twice in one function call.
* **Compiler `volatile`**: `CAN1` and its registers are `__IO` (`volatile`) in the vendored header; that is
  sufficient to keep the C compiler from reordering/eliding the accesses. It conveys nothing about hardware
  timing.

### 6.4 ST reference software (what ST's own driver does)

ST HAL driver `stm32f1xx_hal_can.c` (STMicroelectronics/stm32f1xx-hal-driver, master, fetched 2026-12-16):

* file header polling-mode recipe: *"Monitor reception of message using HAL_CAN_GetRxFifoFillLevel() until at
  least one message is received. Then get the message using HAL_CAN_GetRxMessage()."*
* `HAL_CAN_GetRxMessage()`: reads `RF0R & FMP0` first and returns `HAL_ERROR` if 0; reads
  `RIR/RDTR/RDLR/RDHR`; then `SET_BIT(hcan->Instance->RF0R, CAN_RF0R_RFOM0);` and returns. **No wait for RFOM0
  to clear.**
* `HAL_CAN_GetRxFifoFillLevel()` reads `RF0R & CAN_RF0R_FMP0`.

So ST treats "read mailbox, then set RFOM0" as a complete transaction and lets the *next* call look at FMP0
again: in ST's reference flow there is always an `FMP0` read between two mailbox reads, never a second mailbox
read straight after the `RFOM0` write. ST's driver therefore neither demonstrates nor assumes what V4.1 does
when `FMP0 >= 2`.

---

## 7. Detailed 1-, 2- and 3-frame execution analysis

V4.1 code under analysis (`firmware_4/app/ican.c:484-591`; production ELF disassembly
`firmware_4/app/out/lcdnode.elf`, function `0x08008f90`):

```
8008fb8: ldr  r5,[pc,#116]      ; CAN1 base
8008fba: ldr  r6,[pc,#124]      ; &s_ring
8008fbc: ldr  r4,[r5,#12]       ; read RF0R
8008fbe: and.w r4,r4,#3         ; FMP0  <- ONE snapshot            (ican.c:518)
8008fc2: cbnz r4, 8008fc8       ; loop bound = snapshot            (ican.c:520)
8008fc4: add sp,#16 ; pop {r4,r5,r6,pc}
8008fc8: ldr.w r0,[r5,#432]     ; RIR
8008fcc: ldr.w r1,[r5,#436]     ; RDTR
8008fd0: ldr.w r2,[r5,#440]     ; RDLR
8008fde: ldr.w r3,[r5,#444]     ; RDHR
...      decode, strb to CanFrame on the stack, bl ican_ring_push
8009020: ldr  r3,[r5,#12]       ; RF0R (RMW read for RFOM0)
8009022: subs r4,#1             ; fmpLeft--
8009024: orr.w r3,r3,#32        ; RFOM0
8009028: uxtb r4,r4
800902a: str  r3,[r5,#12]       ; write RF0R  <- RELEASE           (ican.c:578)
800902c: b.n  8008fc2           ; -> cbnz r4 (NOT an RF0R read)
```

Between the release write (`0x800902a`) and the next mailbox read (`0x8008fc8`, reached via `0x800902c` ->
`0x8008fc2` -> `0x8008fc8`) there are **two instructions** (branch, `cbnz`) plus the four register loads. At
72 MHz that is about 4-6 CPU cycles (55-85 ns) plus the APB transaction times (APB1 = 36 MHz, ~28 ns per APB
cycle). For comparison the V4.0 stale `FMP0` read came after `str` (`0x800901e`) -> `b.n` (`0x8009020`) ->
`ldr` (`0x8008fb6`): one branch, about 3-5 cycles - and that read was measured to still see the pre-release
count (§8).

### 7.1 Case 1 - snapshot FMP0 = 1 (message A)

| step | instruction sequence | hardware | guaranteed / unspecified |
|---|---|---|---|
| 1 | `ldr r4,[r5,#12]` -> `and #3` | FMP0 = 1 (A pending) | **documented**: "FMP0[1:0] indicate how many messages are pending" (p.680); A is "available in the FIFO output mailbox" (p.662-663) |
| 2 | 4 mailbox loads | returns A | **documented** (p.663) |
| 3 | `ldr r3,[r5,#12]; orr #32; str` | RFOM0 written; hardware performs the release | **documented**: set by software, cleared by hardware when performed (p.679). **Unspecified**: how long |
| 4 | `subs r4,#1` -> `uxtb` -> `b` -> `cbnz r4` (zero) -> return | no second mailbox read | purely software: the loop bound is the decremented snapshot |
| 5 | next interrupt / poll | reads FMP0 again | **documented**: after the release has been performed FMP0 is decremented (p.680); a frame stored later sets FMP0 != 0 and requests an interrupt (p.664) |

**V4.1 for FMP0 = 1 never reads the output mailbox a second time in the same drain, so it does not depend on the
release latency at all.** A later drain is separated from this release by the interrupt return / next poll (tens
of cycles at least), and it starts by reading FMP0 itself, so it sees the released count. **Safe - documented
contract + measured** (diag6: `drmax=1`, `drmulti=0`, `rx == drni` over ~200 000 frames, §8.4).

### 7.2 Case 2 - snapshot FMP0 = 2 (A then B)

| step | instruction sequence | hardware | guaranteed / unspecified |
|---|---|---|---|
| 1 | snapshot read | FMP0 = 2 | documented (p.680) |
| 2 | mailbox loads | A | documented (p.663: pending_2 means the output mailbox still holds the first message; "the software has to release the output mailbox to access the next message", p.679) |
| 3 | release write | RFOM0 set; A released | documented as a request the hardware completes (p.679); **unspecified duration** |
| 4 | `subs r4,#1` -> `cbnz` -> **mailbox loads again, ~4-6 cycles after step 3** | returns **B if the release has been performed; the manual does not guarantee it** | **UNSPECIFIED**. If not yet performed, the registers still present the pre-release view (the same state that makes FMP0 read stale in §8), i.e. **A again** |
| 5 | release write #2 | releases whatever is the output mailbox **now**: B if step 4 saw B; if step 4 returned stale A, this second release releases **B without it having been copied** | **UNSPECIFIED**; in the stale case: A copied twice, B lost |
| 6 | loop ends (snapshot exhausted) | FIFO holds nothing (or the next arrival) | - |

**Can the second mailbox read return the first mailbox again?** Not excluded by RM0008, and the hardware
evidence (§8: FMP0 still stale ~3 instructions after the write) says the release is not complete at that time;
the V4.1 second read is only ~2 instructions later. **UNPROVEN, leaning unsafe.**
**Can the second RFOM0 write discard a frame that was not copied?** Only in the stale-mailbox case: after a
stale second read the code has copied A twice and still issues the second release, which - once the first
release has completed - releases B. In the non-stale case the second release is the correct release of B.
Same classification: **UNPROVEN, leaning unsafe.**

### 7.3 Case 3 - snapshot FMP0 = 3 (A, B, C)

Same as case 2 with one extra iteration: three mailbox reads each followed by a release, with the second and
third mailbox reads each ~4-6 cycles after their preceding release write. Each subsequent read is UNSPECIFIED
by the manual (§4.5 row 4) and the release-completion evidence applies to each. If either read is stale, the
release that follows it discards an uncopied frame. Extra hazard specific to pending_3 (documented, p.663-664):
while the FIFO is full a newly received message would be lost unless a mailbox is released - V4.1 does release,
so that documented hazard is handled; the read-after-release visibility hazard of §7.2 is not.

### 7.4 Case 4 - a new frame D arrives while the drain is running

* **The captured count prevents D from being consumed in the same drain** - source-verified: the loop bound is
  the decremented snapshot register `r4`, computed before the loop; FMP0 is never read again (V4.1 disassembly
  above; `ican.c:518-522`). **SOURCE VERIFIED** and covered by the model (S2/S5b pass).
* **Can D alter which mailbox is presented?** By the hardware-managed FIFO order (p.662) D is stored after
  A/B/C, so it cannot overtake them; a stale read after a release shows the pre-release content (A or B), never
  D. **DOCUMENTED (ordering) + inference for the stale case.**
* **Can a combination of pending frames and new arrivals produce a duplicate or a loss?** With FMP0 = 1: no
  (nothing is read after the release; D is taken later by the interrupt because FMP0 stays != 0 - documented
  p.664/673/682). With FMP0 >= 2: the only duplicate/loss mechanism is the stale second mailbox read of §7.2,
  which exists with or without a new arrival; a new arrival neither adds to it nor removes it.
* **Side observation (measured, diag4):** the stale FMP0 in the *old* loop also produced one extra zero-copy
  ISR entry per frame (the level request stays asserted briefly, §8.3). V4.1 never re-reads FMP0, so that
  spurious re-entry is not expected; the diag6 snapshot capture shows `drni == rx` (§8.4).

---

## 8. Interpretation of the 418/835 diagnostic result

### 8.1 Where the numbers come from

* **Image:** `diag4` = `lcdnode-full-v4.0-diag4-500k.bin` (54 568 B, `8777A558…F14A0A5`), built 2026-12-16
  13:24:51 with `-Define DIAG_TRACE=1 CAN_RATE_KBPS=500` and `ENABLE_MINI_USB=0` (build log `C:\Temp\diag4_log.txt`;
  the `CAN_DRAIN_SNAPSHOT` define did not exist yet - it was added for `diag6` at 13:56,
  `C:\Temp\build_diag6.ps1`). `diag4` therefore contains the **old loop** (`while (RF0R & FMP0)`) plus the
  counters.
* **Counters (current source, same definitions as diag4; `ican.c:69-79`, `:190-202`, `:543-549`, `:581-590`,
  `:639-641`, `:696-698`):**
  * `rx` (`s_rxFrames`) - loop iterations = messages **copied** out of FIFO0 (`:545-546`);
  * `drni` (`s_drnIrq`) - entries into the RX0 interrupt handler (`:640`, before `fifo_drain`);
  * `drnl` (`s_drnLoop`) - `ICAN_Service()` passes whose unlocked `FMP0` peek was non-zero (`:697`);
  * `fmpi` / `fmpl` - **the single last value** of `FMP0` sampled at the most recent ISR entry (`:641`) /
    polling entry (`:698`) - *not* a distribution;
  * `drmax` - largest number of copies in one `fifo_drain()` call (`:587-588`);
  * `drmulti` - number of `fifo_drain()` calls that copied 2 or more messages (`:585-586`).
  (The earlier reports wrote `drulti` in places; the firmware field prints `drmulti`.)
* **Capture:** COM5 log `C:\Temp\com5_up.txt` at that time (derived parse header: *"lines: 2396 bytes: 204727
  last: === com5 log end 13:32:31.835 ==="*). **The raw capture no longer exists**: the same file was re-created
  by the later logger run at 14:17:47 and now holds the 55.9 MB `diag6` upload log. Surviving extracts:
  `C:\Temp\up2_stats.txt`, `up2_parse.txt`, `up2_data.txt`, `up2_rxhead.txt` (13:32-13:34).
* **Derived numbers (verbatim from `C:\Temp\up2_stats.txt`):**
  * first `[DIAG]` line: `rx=2 qfull=0 qmax=2 txok=0 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0 drni=1 drnl=0 fmpi=1 fmpl=0 drmax=2 drmulti=1`
  * last `[DIAG]` line: `rx=836 qfull=0 qmax=4 txok=162 txfail=0 ldata=0 lctl=0 over=0 fovr=0 txnom=0 drni=835 drnl=5 fmpi=1 fmpl=0 drmax=2 drmulti=418`
  * the series obeys `rx = 2 x drmulti` and `drni = 2 x drmulti - 1` at every printed sample (e.g. rx=820,
    drni=819, drmulti=410; rx=836, drni=835, drmulti=418).
* **Record-level evidence (`C:\Temp\up2_rxhead.txt`):** the first three single PING submissions appear as **two
  identical `[RX] id=0x2A0 d=0x01 00…` records each** (16 725 ms, 23 694 ms, 37 635 ms) - one physical frame,
  two copies, from one drain.

### 8.2 What the 418/835 figure is a measurement of

* It is **not a time measurement and not a latency distribution.** It is a count of loop iterations in one run
  of single-frame traffic: in **all 418** drains that had a pending frame (`drmulti = 418`, `drmax = 2`), the
  loop's re-read of `FMP0` after the `RFOM0` write returned non-zero, so the body ran a second time (836 copies
  = 2 x 418). Every one of those second iterations produced a duplicate of the same frame (the FIFO was then
  empty, so the output mailbox still showed the frame just released - RM p.679: *"Setting this bit when the FIFO
  is empty has no effect"*).
* The **time between the write and that re-read** is fixed by the code: `str [RF0R]` -> `b.n` -> `ldr [RF0R]`
  (V4.0 disassembly `0x0800901e` -> `0x08009020` -> `0x08008fb6`), about 3-5 CPU cycles at 72 MHz (~40-70 ns)
  plus APB completion/read time. Measured statement: **"the FMP0 decrement is not yet visible to a read issued
  ~1 branch after the RF0R store"** - the release takes longer than that.
* It is **not** a measurement of "time until FMP0 changes" (no delay sweep was recorded), and **not** a
  measurement of "time until the next mailbox becomes visible" (diag4 never samples mailbox-vs-FMP0 ordering;
  and in every observed drain the FIFO was empty at the second read, so that read cannot distinguish "stale"
  from "last message retained on an empty FIFO").
* **Stale FMP0 is not evidence that the mailbox output is stale at that instant - nor the converse.** The
  figure establishes only that the hardware release is not complete a few cycles after the write; V4.1's second
  mailbox read sits 2 instructions later.
* **Instrumentation effect:** in the ISR the DIAG build performs one extra `RF0R` read at entry (`s_fmpIrq`,
  `ican.c:641`) before the drain; inside the loop the DIAG counters/records are emitted **between the mailbox
  copy and the `RFOM0` store** (`ican.c:542-548`), not after the store. The code between the store and the next
  `RF0R` read is unchanged (`str` -> `b` -> `ldr`), so the diagnostic did not change the measured interval; it
  lengthens the whole drain (records + counters), which is not what 418/835 is about. `qfull=0`, `ldata=0`,
  `over=0`, `fovr=0` in the capture: no ring loss, no hardware overrun.
* **Extra zero-copy ISR entries (`drni = 2 x drmulti - 1`):** for N frames there were 2N-1 ISR entries; the 418
  two-copy drains account for all 836 copies, so the other 417 entries copied nothing. Consistent with the level
  interrupt request staying asserted briefly after the stale `FMP0` was seen inside the handler (the NVIC
  latches a momentarily asserted request as pending, so the handler is entered again and finds FMP0 = 0). The
  totals cannot show whether the empty entry came before or after the two-copy one. **MODEL-LEVEL explanation
  of the arithmetic**, not a documented hardware behaviour.

### 8.3 Classification of the observation

* "FMP0 can still read the pre-release value a few cycles after the RFOM0 write" - **MEASURED ON HARDWARE**
  (diag4, 418/418 single-frame drains).
* "This is a documented bxCAN characteristic" - **no**: RM0008 documents only that RFOM0 is cleared by hardware
  when the release is performed (so a latency exists), not its size nor FMP0's visibility during it.
* "Silicon implementation detail" - the most likely reading; **UNPROVEN** (no datasheet/errata figure).
* "Software measurement artefact" - **NO** for the stale read itself (a real read of a real field; the capture
  shows the duplicate records). The specific number 418/835 is run-specific (single-frame traffic only).

### 8.4 The contrast case: the snapshot loop on the same bench (`diag6`)

The file now in `C:\Temp\com5_up.txt` is the `diag6` upload run (image `lcdnode-full-v4.0-diag6-500k.bin`,
`3899173A…`, `-Define DIAG_TRACE=1 CAN_DRAIN_SNAPSHOT=1 CAN_RATE_KBPS=500` - it contains the **same snapshot
loop V4.1 ships**). Sample lines:

```
rx=59763 ... drni=59763 drnl=362 fmpi=1 fmpl=0 drmax=1 drmulti=0
rx=24012 ... drni=24012 drnl=145 fmpi=1 fmpl=0 drmax=1 drmulti=0     (C:\Temp\up3_end_ctx.txt)
rx=65535 ... drni=47479 drnl=671 fmpi=1 fmpl=0 drmax=1 drmulti=0     (bel1/now2/now4; counter wrap)
```

`rx == drni`, `drmax = 1`, `drmulti = 0` throughout the captured window of that run (the 1 229 770 B
single-object upload = about 205 000 six-byte DATA frames plus session frames; the 16-bit counters wrap, e.g.
`rx=65535` with `drni=47479`): the snapshot loop copies each frame once, never re-reads a mailbox, and the
stale-FMP0 duplicate and the extra zero-copy ISR entries of diag4 are both gone. **MEASURED ON HARDWARE** -
for the case the bench produced (`FMP0 = 1` at drain entry; `fmpi` sampled 1). It says nothing about
`FMP0 >= 2` because the bench never presented two pending frames at a drain entry.

---

## 9. Model correctness assessment (`firmware_4/tests/model/bxcan_fifo0_model.js`)

The register block is `makeFifo()` at lines 75-127; `fifoDrainLegacy()` (131-139) is the pre-V4.1 loop,
`fifoDrain()` (145-...) the shipped V4.1 loop. The FIFO state is:

* `q[]` - the real queued messages; `out` - what the mailbox registers return; `pending` - the number of
  `RF0R` reads during which the CPU still sees the pre-release view; `staleFmp`, `staleOut` - the values shown
  in that window.
* `writeRf0r()` (118-125): on `RFOM0`, if `releaseDelay == 0` it applies the release immediately; otherwise it
  sets `staleFmp = q.length; staleOut = out; pending = releaseDelay`.
* `readRf0r()` (108-117): while `pending > 0` returns the stale FMP/FULL/RFOM0 view and decrements `pending`,
  applying the release when it reaches 0.
* `readMailbox()` (107): returns `staleOut` while `pending > 0`, else `out`.

Assessment against the documents of §3-§6:

| model behaviour | status |
|---|---|
| FIFO of 3, `FMP0` = number of pending messages, incremented on arrival | **documented** (RM p.680, p.663) |
| `FMP0`/view goes stale after `RFOM0` for a while | consistent with the **measured** diag4 behaviour and with RFOM0 being hardware-cleared (p.679); the **unit** (`releaseDelay` = number of RF0R reads) is arbitrary - the manual gives no unit and no figure |
| while stale, `readMailbox()` returns `staleOut` (the old output mailbox) | **ASSUMPTION.** Not in RM0008 and **not measured**: no diag4/diag6 observation samples the mailbox in the stale window with a second message pending. This is the assumption the whole "S6 / FMP0>=2 duplicates and loses" scenario rests on |
| FMP0 decrement and mailbox advance happen on the same event (`pending == 0`) | **ASSUMPTION** (see §5: RM0008 gives no atomicity/ordering between the two) |
| release on an empty FIFO has no effect | **documented** (p.679) |
| release while another release is "in flight" is ignored (`writeRf0r` line 121) | **ASSUMPTION** (the manual says nothing about back-to-back release requests) |
| output mailbox after the FIFO is empty keeps the last message (`keepOut: true`) | **ASSUMPTION**, consistent with diag4's duplicate records; RM0008 does not state the mailbox content when empty |
| `arrive()` sets `out` when the FIFO was empty | model fix made in the V4.1 task (a real bug: it used to return the previous frame); not a hardware claim |
| a frame arriving during the stale window | **ASSUMPTION** (queued; does not shorten the window) |

Consequences:

* With `releaseDelay = 0` the model says the snapshot drain is exactly correct for 1, 2 and 3 pending frames
  (S1..S5 pass).
* With `releaseDelay = 1` (S6/R1) the model says a snapshot of 2 copies A twice and leaves the second frame
  behind (one duplicate + one lost) - **but that outcome is produced by the model's own `staleOut`/`pending`
  design, which is an assumption, not a hardware fact.** The model can therefore bracket the question, not
  answer it.
* The model's `releaseDelay` is a count of RF0R reads, not time; it cannot be compared with the 4-6 CPU cycles
  measured for V4.1's second mailbox read.
* The model's own documentation is honest about this (file header lines 13-16: *"The bxCAN register block itself
  is a PARAMETER, not a claim: the reference manual does not say in which clock RF0R.RFOM0 … completes, so
  `releaseDelay` = number of RF0R reads during which the CPU still sees the OLD FMP0 and the OLD output mailbox
  after a RFOM0 write. releaseDelay = 0 is the clean model."*). The gap to be aware of is that the sentence
  groups "the OLD FMP0" and "the OLD output mailbox" — only the first half is measured.

---

## 10. V4.1 safety assessment

| case | verdict | evidence class |
|---|---|---|
| snapshot FMP0 = 1 | **SAFE.** One mailbox read, one release, no re-read of the mailbox in the same call; the release may take as long as it likes. | DOCUMENTED GUARANTEE (RM p.679/680) + MEASURED ON HARDWARE on the identical algorithm (diag6: `drmax=1`, `drmulti=0`, `rx==drni`) |
| snapshot FMP0 = 2 | **NOT ESTABLISHED - leans unsafe.** The second mailbox read is issued 2 instructions (~4-6 CPU cycles) after the `RFOM0` store. RM0008 does not promise the next message is visible then; the only measurement of the release's progress (FMP0 still stale ~3 instructions after the store, 418/418) says the release is not complete at that point. | UNPROVEN (RM) + MEASURED ON HARDWARE for the release not being complete at ~3 instr |
| snapshot FMP0 = 3 | **NOT ESTABLISHED - leans unsafe.** Same, two more times; a stale read followed by a release loses the frame that release discards. | UNPROVEN |
| does a stale FMP0 read alone prove the next mailbox read is stale? | **No.** FMP0 is one field, the mailbox registers are others; RM0008 does not tie their update to one instant and nothing on this bench sampled the mailbox inside the stale window. The reason to distrust the second read is the *release-not-complete* evidence, not the stale FMP0 by itself. | UNPROVEN (the FMP0 -> mailbox link is not measured) |
| does STM32F103 require synchronisation after RFOM0? | **No barrier and no delay is required or specified**; CPU/bus ordering is guaranteed for Device memory (PM0056 Table 11). The manual defines exactly one completion indication: RFOM0 reading 0. Using it before a *second* mailbox read is the only documented-completion-based way to be sure. | DOCUMENTED GUARANTEE (ordering) / NOT DOCUMENTED (any mandatory synchronisation) |
| is `FMP0 >= 2` reachable in production? | Yes in principle: at 500 kbit/s a frame takes ~230 us; any ISR latency or a bridge burst can leave 2-3 pending. On this bench `fmpi` sampled 1 and `drmax=1` in diag6, so it was **not reached in ~205 000 frames** of the upload run. | MEASURED ON HARDWARE (not reached on this bench); reachable by construction |

**What this means for the "V4.1 is safe" claim:** V4.1 removes the *proven* duplicate-generating defect of V4.0
in the case observed on this bench (`FMP0 = 1`) and is measured 1:1 there. It **replaces it with an unverified
assumption for `FMP0 >= 2 / 3`**: that the release completes before the next mailbox read, only 2 instructions
after the `RFOM0` write. That is the same assumption the pre-V4.1 loop made when it trusted its `FMP0` re-read,
and the diag4 measurement says the hardware did not honour it for FMP0. V4.1 should therefore **not** be
described as "the FIFO0 copy/release path is now correct for any pending count" until a hardware probe of
`FMP0 >= 2` says so.

---

## 11. Comparison of possible safe approaches (none implemented here)

Common ground: a drainer must never read the output mailbox twice without an intervening check that the release
has succeeded (either the documented `RFOM0 == 0`, or at minimum a pass through the ISR/main loop, which is
separated from the release by the exception-return path). All options below keep the existing ownership model
(ISR + `ICAN_Service()` polling under the PRIMASK section, `ican.c:593-716`); none disables interrupts around
the FIFO drain.

### 11.1 Approach 1 - current V4.1 (snapshot count, immediate sequential read/release)

* **Correctness:** guaranteed for N = 1. For N >= 2 relies on an undocumented latency assertion.
* **Risk:** duplicate + loss (as the model's S6 shows) if the second/third mailbox read precedes the hardware
  release - the same shape as the V4.0 defect, only starting at N >= 2.
* **Latency / throughput:** best possible - one pass, no waiting, no re-reads. For the common case (N = 1) it is
  V4.0 minus the re-read: 1 copy, 1 release.
* **Starving:** none. **New frame during drain:** handled by the snapshot bound. **Ownership:** unchanged.

### 11.2 Approach 2 - snapshot count, with a read-back of `RF0R` after each release before the next copy

* **Correctness:** if the read-back is used as a *gate* (`RFOM0 == 0` before the next mailbox read), the next
  read is issued only after the hardware says the release has been performed; the snapshot stays as the bound.
  If `RFOM0` is still 1 the drainer must stop and leave the rest for the next interrupt/poll (the level request
  is still asserted because FMP0 stays non-zero until the release completes - self-restarting). A read-back
  that is merely *ignored* adds cycles with no guarantee.
* **Risk:** relies on the documented *flag*. If the hardware cleared `RFOM0` before updating the mailbox, the
  guarantee would again be an assumption - but that clearing is the manual's own definition of "the output
  mailbox has been released" (p.679), so this is the best-documented option.
* **Latency:** each extra message in one drain costs the release time; worst case the drainer gives up and the
  next interrupt completes the work (one ISR latency per message in a burst).
* **Throughput:** slightly lower for bursts only; unchanged for N = 1.
* **Starving:** bounded (a gate, not a spin). **New frame during drain:** bounded by the snapshot.
  **Ownership:** unchanged.

### 11.3 Approach 3 - snapshot count + bounded polling on FMP0 (or RFOM0) clearance between releases

* **Correctness:** as approach 2 with a spin; polling `RFOM0 == 0` is the direct documented completion check.
  Polling only `FMP0` is a proxy: the manual does not say FMP0's decrement and the mailbox update are
  simultaneous, so a timeout-bounded `FMP0` poll is weaker than `RFOM0 == 0`.
* **Risk:** a bounded spin needs a bound that cannot come from the manual (there is none) but from a
  measurement; if it is too short you fall back to approach 2 (leave the rest).
* **Latency:** microseconds at most (the release was not done within 3 instructions; a spin of, say, 10-50
  iterations would cover most plausible implementations - a guess until measured).
* **Throughput:** fine; the spin cost is tiny next to the ~230 us frame time at 500 kbit/s.
* **Starving:** a bounded spin inside the ISR (tens of cycles) is negligible; an unbounded spin is not
  acceptable (dead-cell risk; the codebase already bounds its `INAK` waits for that reason, `ican.c:223-235`).
* **New frame during drain:** as approach 2. **Ownership:** unchanged.

### 11.4 Approach 4 - one mailbox per drain call

* **Correctness:** removes the *immediate* second read; the remaining message is taken by the next ISR entry
  (the request stays asserted: FMP0 != 0, documented p.664/673/682) or the next `ICAN_Service()` pass. The next
  entry is separated from the release by exception return + entry (~15-25 cycles) - **more** margin than 2
  instructions but still not a documented completion guarantee; a stale `FMP0` in the next entry's snapshot
  read could repeat the problem one level up.
* **Risk:** relies on time again, just more of it. Not "documented-safe".
* **Latency:** one extra interrupt per pending message in a burst; the RX ring absorbs it.
* **Throughput:** fine at 500 kbit/s (230 us per frame). **Starving:** none (the ISR gets shorter).
* **New frame during drain:** trivially fine. **Ownership model:** unchanged; `ICAN_Service()`'s loop-drain
  path also becomes one-per-pass. No new state needed - the smallest change of 2-5.

### 11.5 Approach 5 - release handshake on the documented completion flag (deferred continuation)

Write `RFOM0`, then before the next mailbox read require `RFOM0 == 0` (one `RF0R` read; if still 1, stop the
drain and let the still-asserted interrupt / the next `ICAN_Service()` pass continue). Approach 2's gate,
framed as the state machine the manual describes (one release per state change, Figure 229, p.663), with the
snapshot used only as an upper bound so a new arrival cannot extend the drain.

* **Correctness:** the only variant whose "is it safe to read the next message yet?" question is answered by
  the manual's own definition of "the output mailbox has been released" (RFOM0 cleared, p.679).
* **Risk:** the residual assumption is the manual's wording itself (flag cleared only when the mailbox really
  is ready). No spin: if the flag never clears the drainer simply stops after releasing and the level request
  keeps retrying - same behaviour as a stuck FMP0 today.
* **Latency / throughput:** for N = 1 nothing to wait for; the extra `RF0R` read is only needed when messages
  remain after a release.
* **Starving:** none. **New frame during drain:** bounded by the snapshot; if it stops early the next interrupt
  continues. **Ownership model:** unchanged.

### 11.6 Summary

| approach | safe by the manual? | risk if the mailbox updates late | cost |
|---|---|---|---|
| 1 V4.1 as shipped | only for N = 1 | duplicate + lost frame for N >= 2 | none |
| 2 snapshot + RFOM0 gate (stop if not clear) | for N >= 2, as far as the manual's own words go | residual: the manual's definition of "released" | one RF0R read per extra message in a drain; same-case N=1 unchanged |
| 3 snapshot + bounded poll | as 2; bound is a guess | as 2 | bounded spin, tens of cycles per extra message |
| 4 one message per drain | no - still time-based, larger margin | possible, one ISR entry later | one ISR entry per pending message |
| 5 RFOM0-gated continuation (= 2 with explicit stated machine) | best documented | residual: the manual's definition | as 2 |

**Not considered (by the task's rules):** an arbitrary fixed delay (invented number, no document); disabling
interrupts around the drain (changes the ownership model verified in V3.3 and adds interrupt latency).

---

## 12. Recommended next engineering step

1. **Do not claim "V4.1 fixes FIFO0 for all pending counts" yet.** The justified claim is: the V4.0 duplicate
   (one pending frame copied twice) is fixed and measured 1:1 (`diag6`); `FMP0 >= 2` is unverified.
2. **First: a hardware probe of `FMP0 >= 2`, with no code change.** Flash the existing `diag6` image (the V4.1
   algorithm plus the counters, already built: `lcdnode-full-v4.0-diag6-500k.bin`, `3899173A…`), send 2 and 3
   frames back-to-back at 500 kbit/s (e.g. two DATA frames with a ~50-100 us gap, or a 12-frame burst with no
   inter-frame wait) and read `drmax`, `drmulti`, `rx`, `drni`, `fmpi` plus the `[RX]` records:
   * `drmax = 2/3`, `drmulti > 0`, `rx == drni`, and the `[RX]` records show the frames **in order, each
     once** -> the mailbox did advance within 2 instructions -> V4.1 is safe for that timing (a measured fact,
     still not a documented guarantee).
   * `drmax = 2/3`, `drmulti > 0`, but records show a duplicate + a gap -> the stale-mailbox case of §7.2 is
     real -> V4.1 must be changed before release.
   * `drmax = 1`, `drmulti = 0`, `rx` = number of frames sent -> two frames never coexisted at a drain entry
     in that pattern; the probe is inconclusive and must be repeated with a pattern that forces `FMP0 = 2`
     (e.g. a long critical section first, or two frames sent while the node is inside its NAND-write window).
   This is the single measurement that converts §7.2/§10 from UNPROVEN to MEASURED either way. **It needs the
   hardware authorisation that this investigation does not have.**
3. If (2) shows the stale-mailbox case, or if a documented guarantee is required without waiting for (2):
   choose **approach 5** (release, then require `RFOM0 == 0` before the next mailbox read; stop and let the
   still-asserted interrupt continue otherwise) - the only option whose gate is the manual's own completion
   flag; approach 4 is the fallback if no extra code paths are wanted. Both are small changes to `fifo_drain()`
   and keep the snapshot bound and the ISR/polling ownership model; neither needs a delay or an interrupt mask.
4. Optionally, measure the release latency directly (diagnostic-only loop: write `RFOM0`, read `RF0R` back
   until `RFOM0 == 0`, record the iteration count) - turns "a few cycles" into a measured bound.
5. Separately from this question, the audit findings F3, F5-F9 and the uploader END-wait / `--burst` work stay
   open as listed in `CAN_NAND_TIMING_AND_SYNC_AUDIT.md`.

---

## 13. Remaining unknowns and evidence needed

| unknown | why it matters | evidence needed |
|---|---|---|
| Does a mailbox read issued ~4-6 CPU cycles after the `RFOM0` store return the next message? | decides V4.1 for `FMP0 = 2/3` | the `FMP0 >= 2` probe of §12.2 (records in order, once each) |
| What is the release duration in CPU cycles / APB cycles? | a bound for any polling approach (3); a comparable number | a `RFOM0`-poll iteration-count diagnostic |
| Are the FMP0 decrement and the output-mailbox update one hardware event? | if not, `RFOM0 == 0` might lead/lag the mailbox change | the same probe, plus a first-byte sample right after release |
| Is the mailbox content after an empty release defined (last message retained)? | explains diag4's duplicates without invoking mailbox staleness | vendor statement or a targeted read-after-empty-release experiment (diag4 records suggest "retained") |
| Can bxCAN accept a second `RFOM0` request while the first is in flight? | V4.1 issues the next release only after its next mailbox read | vendor statement; not blocking |
| Was `FMP0 >= 2` ever presented at a drain entry on this bench? | diag6 shows `drmax=1`, so likely never; "V4.1 handles bursts" is untested | the §12.2 probe |
| The diag4 raw capture | forensic detail of the 418/835 run (record order vs drains) | lost - `C:\Temp\com5_up.txt` was overwritten at 14:17 by the diag6 logger; only derived extracts remain |

---

## 14. Confirmation: nothing but this report was created or changed

* No firmware source, header, test, model, makefile or build script was modified: `ican.c`, `app.h`,
  `bxcan_fifo0_model.js`, everything under `firmware_4/` and `tools/` is byte-identical to §2 (SHA-256 above).
* No build was started, no image generated, nothing flashed, no COM port opened, no WiFi dongle / GUI server /
  CAN / NAND / lift-controller access.
* No staging, commit, push, reset, cleanup, stash or checkout was performed; the 115 `git status --short`
  entries recorded at the start are unchanged, and the only addition is this report
  (`?? landing_node_LCD/work/v36/V41_BXCAN_RELEASE_SEMANTICS_INVESTIGATION.md`, status now 116 lines).
* Scratch work was done outside the repository only: `C:\Temp\rm0008.pdf`, `es096.pdf`, `pm0056.pdf`,
  `STM32F103xx.svd`, `hal_can.c`, a `pypdf` copy in `C:\Temp\pylibs` (for PDF text extraction),
  `C:\Temp\inv41_*` scripts/extracts, `C:\Temp\inv41_hashes.txt`, `C:\Temp\inv41_status.txt`.
* No test was modified or needed to be run for this investigation (the previously recorded model result -
  156 checks / 0 failures - belongs to the V4.1 fix task and was not re-run here).

---

## 15. Conclusion table

| Question | Conclusion | Evidence class |
|---|---|---|
| FMP0=1 safe? | **Yes.** One mailbox read, one release, no re-read; independent of release latency. | DOCUMENTED GUARANTEE (RM0008 p.679/680) + MEASURED ON HARDWARE (diag6 snapshot: `drmax=1`, `drmulti=0`, `rx==drni`, ~205 000 frames) |
| FMP0=2 safe? | **Not established; leans unsafe.** Assumes the output mailbox advances within 2 instructions (~4-6 CPU cycles) of the `RFOM0` write - not promised by RM0008, and the only measurement (FMP0 still stale ~3 instructions after the write, 418/418) shows the release was not complete there. | UNPROVEN (RM) + MEASURED ON HARDWARE (release incomplete at ~3 instructions) |
| FMP0=3 safe? | **Not established; leans unsafe.** Same hazard twice; a stale read followed by a release loses a frame. | UNPROVEN |
| RFOM0 requires delay? | **No delay is required or specified.** RM0008 defines one completion indication (RFOM0 cleared by hardware "when the output mailbox has been released") and no waiting rule. | DOCUMENTED GUARANTEE (no delay specified or required) |
| Read-back required? | Not required for a single message; for a second message in the same drain it is the only documented-completion-based check, and V4.1 does not do it. | DOCUMENTED (flag exists) / UNPROVEN (whether a read-back gate is sufficient) |
| DMB/DSB required? | **No.** CAN1 is Device memory; Device-to-Device ordering is guaranteed in program order (PM0056 Table 11); barriers order bus transactions, they cannot wait for the peripheral's internal release. | DOCUMENTED GUARANTEE (PM0056 §2.2.2/§2.2.4) |
| V4.1 ready for hardware test? | **Yes - as a controlled test.** Expected correct for the `FMP0=1` case (the one this bench produces; same algorithm measured 1:1 as diag6). Must not be relied on for `FMP0 >= 2` until the §12.2 probe. | MEASURED ON HARDWARE (FMP0=1, diag6); UNPROVEN (FMP0>=2) |
