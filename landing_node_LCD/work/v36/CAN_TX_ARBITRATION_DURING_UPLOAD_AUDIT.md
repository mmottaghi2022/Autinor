# CAN TX ARBITRATION DURING UPLOAD — STM32 bxCAN transmit path under a streaming host

| | |
|---|---|
| **Mode** | read-only investigation. No source change, no build, no flash, no bus/serial activity, no commit. |
| **Date** | 2026-12-15 |
| **Tree** | `D:\Projects\Autinor\landing_node_LCD` (`firmware_4\app` = V4.1 source, `tools\lcd-can-v36-upload.js` = host) |
| **Production ELF inspected** | `C:\Temp\ho41_prod.elf` (production rebuild of this session, byte-identical to release `88B56997…388969`) |
| **Dongle source consulted** | `D:\Projects\Autinor\firmware\can_dongle_v1015_rawtx\main\slcan.c` (the v1015 image on the bench) |
| **Requested artefact** | this file |

All source references are `firmware_4\app\<file>:<line>` unless another path is named. Disassembly addresses are
from the production ELF (Flash `0x0800xxxx`). Arithmetic is derived, not measured; nothing in this document was
executed on hardware.

> **Follow-up (2026-12-15):** the firmware-side items of this audit were implemented in **V4.2** — the progress
> ack every 64 frames (§7), the rate-limited refusal NAK (§Q6/§Q12) and the console key `I` (§11.3 R1). See
> `work/v36/V42_RELEASE_REPORT.md`. This document stays as the audit of the V4.1 state it describes.

---

## 0. Answer summary

| # | question | answer (short) | where |
|---|---|---|---|
| 1 | when does `ICAN_Send()` decide the bus is available? | **It never looks at the bus.** It asks the bxCAN controller for a **free transmit mailbox** (one bit of `CAN1->TSR`). Bus access is entirely the controller's job. | `ican.c:1197-1230` |
| 2 | does it inspect `TSR`, `MSR.INAK`, …? | **`CAN1->TSR` only** — `TME0` (bit 26), `TME1` (27), `TME2` (28). No `MSR`, no `ESR`, no timer. `MSR.INAK` is read only in the init helpers. | `ican.c:1205-1207`, `:385`, `:396` |
| 3 | bus idle or mailbox available? | **Mailbox available.** An empty mailbox means the previous frame *left* (sent and acknowledged, or abandoned under NART), not that the bus is quiet. | `ican.c:1144-1146`, `:1205-1207` |
| 4 | is `NART` enabled? | **Yes** — `MCR = INRQ \| ABOM \| NART` (`CAN_ONE_SHOT_TX` defaults to 1). No retry after a *bus error / missing ACK*; **arbitration loss is still retried by hardware**. | `ican.c:359-361`, `:496-500` |
| 5 | all three mailboxes occupied? | **Bounded spin → `return 0` → frame dropped.** No queue, no retry. `s_txNoMailbox++` (saturating), `[TX] DROP … all mailboxes busy` in DIAG builds. | `ican.c:1203-1217`, `:1234-1265` |
| 6 | can `ICAN_Send()` block the main loop? | **Yes, bounded: one worst-case CAN frame per call.** 500 kbit/s: **720 iterations = 16 560–18 720 CPU cycles = 0.23–0.26 ms** (plus pre-empting interrupts). No pressure: ~26 cycles + setup. | `ican.c:1179-1230`, ELF `0x08009528` |
| 7 | can a response be lost when no mailbox is obtained? | **Yes.** The frame is counted and discarded; nothing retries it. | `ican.c:1239-1265` |
| 8 | can the host send the next DATA frame before the STM32 response has been sent? | **Yes, normally.** CAN is full-duplex, the host never waits for an answer, and the node's answer sits in a mailbox until the bus gives it a turn. | `lcd-can-v36-upload.js:195-200`, `:457-476` |
| 9 | can FIFO0 keep filling while the main loop waits for TX? | **Yes.** Reception is interrupt-driven (`USB_LP_CAN1_RX0_IRQn`, priority 1) and pre-empts the spin; the ISR drains FIFO0 into the 31-slot ring. | `ican.c:517-518`, `:819-831`, `:1045-1085` |
| 10 | does `0x2A1` have an arbitration advantage over `0x2A0`? | **No — a disadvantage.** `0x2A0` is numerically lower than `0x2A1`; CAN arbitration is bit-wise dominant-0-wins, identifier MSB first: on a simultaneous start the host's DATA frame wins and the node's answer yields and retries. | `proto.h:12-13`, RM0008 arbitration |
| 11 | does the uploader pace on ACKs, TX completion, or a fixed delay? | **A fixed schedule**: `burst` = 12 frames, then `sleep(gap=6 ms)` and a NAK scan; before each burst `prime()` = PING + `sleep(25 ms)`. Never waits on application ACKs; never looks at the dongle's per-frame `\r`/BEL before writing the next frame. | `lcd-can-v36-upload.js:36-38`, `:195-205`, `:457-476` |
| 12 | can repeated PING/IDENT replies occupy mailboxes and delay other answers? | **Yes.** Each PING costs one mailbox (IDENT), each 16th DATA costs one (progress ack). They compete with each other for the same three mailboxes and the same bus; a response that cannot get a mailbox is dropped, not delayed. | `proto.c:311`, `:451-474`, `:655-660` |

---

## 1. Evidence base and limits

**Source read (current tree):**

| file | what was read |
|---|---|
| `firmware_4\app\ican.c` | `ICAN_Init()` `:447-568` (`MCR` `:496-500`, `BTR` `:501-504`, filter `:506-514`, `IER`/NVIC `:516-518`); `ICAN_EnsureReady()` `:1630-1694`; `ICAN_Service()` `:1045-1085`; `USB_LP_CAN1_RX0_IRQHandler` `:819-831`; `fifo_drain()` `:590-700`; `ican_tx_budget()` `:1182-1195`; `ican_tx()` `:1197-1230`; `ICAN_Send()` `:1232-1276`; `ICAN_SendButton()` `:1278-1302`; `ICAN_LoopbackTest()` `:1403-1470`; `ICAN_Rate()` `:1621`; `ICAN_RingStats()` `:1119`; `ICAN_TxWaitMax()` `:1131`; `ICAN_DiagDump()` `:151` |
| `firmware_4\app\ican.h` | `ICAN_Send` (returns `void`) `:28`; `ICAN_SendButton` `:48`; `ICAN_TxWaitMax` `:46`; `ICAN_DiagHoldOff` `:70` |
| `firmware_4\app\proto.c` | `send_frame()` `:291-325` (`ICAN_Send(ID_DOWN, f)` `:311`); `ack()` `:327-330`; `OP_DATA` periodic ack `:655-660`; `OP_BEGIN2` `:664-691`; `OP_PROGRESS` `:1140-1170`; `PROTO_OnFrame()` `:1204-1240`; 0x7E0 doctor answer `:1345-1359`; `discovery_tick()` `:1983-2010`; `PROTO_PollCan()` `:2012-2141`; `PROTO_Poll()` `:2151-2177`; `SESSION_MS` `:77` |
| `firmware_4\app\main.c` | main loop `:515-640` |
| `firmware_4\app\uart.c` / `uart.h` | `UART_SendByte` / `UART_Send` `:57-75`; `UART_BAUD` default 921 600 |
| `firmware_4\app\ican_ring.h` | capacity `ICAN_RING_QLEN 32` = 31 usable `:58`; overflow policy `:9-45` |
| `firmware_4\app\board.h` | `SYSCLK_HZ 72000000UL` `:22` |
| `tools\lcd-can-v36-upload.js` | defaults `:36-38`; socket reader `:161-193`; `send()` `:195-200`; `prime()` `:201-205`; DATA loop `:455-477`; END window `:479-505` |
| `firmware\can_dongle_v1015_rawtx\main\slcan.c` | `twai_tx_raw_sync()` `:297-379`; `transmit_from_command()` `:381-422` |

**Disassembly (production ELF `C:\Temp\ho41_prod.elf`, `arm-none-eabi-objdump -d`):**

- `send_frame` @ `0x080077fc` — builds the 8-byte frame, `movw r0,#0x2a1; bl 0x080095d4 <ICAN_Send>`, then `UART_SendByte(0xA5)` + `UART_Send(sp,8)`.
- `ICAN_Send` @ `0x080095d4` — `movs r1,#8; bl 0x08009528 <ican_tx>`; on 0 a saturating increment of `s_txNoMailbox` (`0x200027aa`).
- `ican_tx` @ `0x08009528` — see §2.3.
- `ICAN_SendButton` @ `0x080095fc` — `ican_tx(0x40 + (floor_base & 0x3F), 1, d)`.

**Not claimed:** no on-hardware timing was taken for this document; the 23–26 cycles/iteration of the mailbox
poll are the disassembly count recorded in `R6_C1_TX_BUDGET_CORRECTION.md` and reproduced in §2.4. Dongle
internal timing (FreeRTOS tick, serial latency) is read from source, not measured.

---

## 2. The transmit path

### 2.1 Call graph — every caller of `ICAN_Send()` and of `ican_tx()`

```
                        ┌─ send_frame(status, detail, payload)      proto.c:291   ICAN_Send(ID_DOWN=0x2A1, f) :311
                        │     called by ack() :327 and by the handlers:
                        │       OP_PING     → IDENT (status 2)       proto.c:451-474  (send_frame :472)
                        │       OP_BEGIN    → ack(0,0)
                        │       OP_BEGIN2   → ack(0,0)               :690
                        │       OP_DATA     → ack(0, s_seqExpect) every 16th accepted frame  :655-660
                        │                    ack(1,rc) / ack(1,7) / ack(1,9) / ack(1,6) on refusal
                        │       OP_END      → ack(0,0) or NAK        :693-...
                        │       OP_PROGRESS → send_frame(5, 0, n)    :1168
                        │       unknown opcode → ack(1,1)            :1173
ICAN_Send(id, data) ────┼─ ICAN_Send(0x7E0, r)                      proto.c:1358   doctor 0x7E0 answer (d0='N')
  ican.c:1232           ├─ ICAN_Send(0x7E0, r)                      proto.c:2009   discovery_tick ('I' answers)
                        └─ ican_tx(id, 8, data)                     ican.c:1234
ICAN_SendButton(mask) ──── ican_tx(0x40 + floor, 1, d)              ican.c:1296   callers proto.c:1737, uio.c:132
ICAN_LoopbackTest()  ────  writes mailbox 0 DIRECTLY (no ican_tx)   ican.c:1429-1435   console 'K' only
```

Only two application consumers exist: `ICAN_Send()` (used by `send_frame`, the two 0x7E0 answers) and
`ICAN_SendButton()`. `ICAN_LoopbackTest()` bypasses `ican_tx()` for the console self-test and also parks the
cell in init mode (`ican.c:1415-1427`); it is not part of an upload.

### 2.2 `ican_tx()` — source

```c
/* ican.c:1197-1230 */
static uint8_t ican_tx(uint16_t id, uint8_t dlc, const uint8_t data[8])
{
    uint32_t budget = ican_tx_budget();          /* 130 * 72000 / (kbps * 26)   ican.c:1182-1195 */
    uint32_t spent  = 0;
    uint8_t  mb;

    for (;;)
    {
        if (CAN1->TSR & CAN_TSR_TME0) { mb = 0; break; }
        if (CAN1->TSR & CAN_TSR_TME1) { mb = 1; break; }
        if (CAN1->TSR & CAN_TSR_TME2) { mb = 2; break; }
        if (spent >= budget)
        {
            if (s_txWaitMax < (uint16_t)(spent > 0xFFFFUL ? 0xFFFFUL : spent))
                s_txWaitMax = (uint16_t)(spent > 0xFFFFUL ? 0xFFFFUL : spent);
            return 0;                            /* no mailbox: the caller drops the frame */
        }
        spent++;
    }
    if (s_txWaitMax < (uint16_t)spent)
        s_txWaitMax = (uint16_t)spent;

    CAN1->sTxMailBox[mb].TIR  = ((uint32_t)id << 21);
    CAN1->sTxMailBox[mb].TDTR = (uint32_t)(dlc & 0x0FU);
    CAN1->sTxMailBox[mb].TDLR = data[0] | data[1]<<8 | data[2]<<16 | data[3]<<24;
    CAN1->sTxMailBox[mb].TDHR = data[4] | data[5]<<8 | data[6]<<16 | data[7]<<24;
    CAN1->sTxMailBox[mb].TIR |= CAN_TI0R_TXRQ;    /* request transmission */
    return 1;
}
```

And the caller that drops on failure:

```c
/* ican.c:1232-1276 (abridged) */
void ICAN_Send(uint16_t id, const uint8_t data[8])
{
    if (!ican_tx(id, 8, data))
    {
        if (s_txNoMailbox != 0xFFFFu) s_txNoMailbox++;
#ifdef DIAG_TRACE
        if (s_txFail != 0xFFFF) s_txFail++;
        UART_Debug("[TX] DROP id="); ... UART_Debug(" all mailboxes busy\r\n");
#endif
        return;                                   /* no retry, no queue */
    }
#ifdef DIAG_TRACE
    if (s_txOk != 0xFFFF) s_txOk++;
    UART_Debug("[TX] queued id="); ... UART_Debug("\r\n");
#endif
}
```

### 2.3 `ican_tx()` — disassembly (production ELF, `0x08009528`)

```
08009528 <ican_tx>:
 8009530  bl   8009510 <ICAN_Rate>            ; kbps -> r0
 8009536  mov.w r2, #26                       ; ICAN_TX_CYCLES_PER_ITER
 800953c  moveq r3, #100                      ; kbps == 0 guard
 800953e  muls  r3, r2
 8009540  ldr   r2, =0x008ED280               ; 130 * 72000 = 9 360 000
 8009544  udiv  r2, r2, r3                    ; budget -> r2
 8009548  movs  r3, #0                        ; spent = 0
 800954a  ldr   r0, [r1, #8]                  ; CAN1->TSR  (r1 = 0x40006400)
 800954c  lsls  r0, r0, #5                    ; TME0 (bit 26)
 800954e  bmi.n 8009580                       ;   -> mb = 0
 8009550  ldr   r0, [r1, #8]                  ; TSR again
 8009552  lsls  r4, r0, #4                    ; TME1 (bit 27)
 8009554  bmi.n 80095c0                       ;   -> mb = 1
 8009556  ldr   r0, [r1, #8]                  ; TSR again
 8009558  lsls  r0, r0, #3                    ; TME2 (bit 28)
 800955a  bmi.n 80095c4                       ;   -> mb = 2
 800955c  cmp   r3, r2                        ; spent vs budget
 800955e  bne.n 800957c
 800957c  adds  r3, #1                        ; spent++
 800957e  b.n   800954a                       ; loop
 800959c  str.w r7, [r4, #384]                ; TIR  = id << 21
 80095a0  str.w r6, [r4, #388]                ; TDTR = dlc
 80095a8  str.w r2, [r4, #392]                ; TDLR
 80095ae  str.w r2, [r4, #396]                ; TDHR
 80095b2  ldr.w r3, [r4, #384]                ; TIR
 80095b6  orr.w r3, r3, #1                    ; TXRQ
 80095ba  str.w r3, [r4, #384]
```

Three facts visible in the code:

1. The only peripheral state consulted before queueing is **`CAN1->TSR`** — three APB1 reads per iteration, bits
   26/27/28 (TME0/TME1/TME2). No `MSR`, no `ESR`, no free-running clock is read.
2. `MCR.TXFP` is left at 0 (`ican.c:496-500` writes `INRQ | ABOM | NART` only). In bxCAN, TXFP = 0 selects
   **transmit order among simultaneously pending mailboxes by identifier**, lowest identifier first
   (RM0008 CAN_MCR.TXFP). Our answers use `0x2A1` (`send_frame`) and `0x7E0` (doctor/discovery): a `0x7E0`
   answer queued next to a `0x2A1` answer is sent **after** it; a landing-call button frame (`0x040+floor`)
   is sent **before** a pending `0x2A1` answer.
3. The mailbox is chosen lowest-first (0, then 1, then 2) and queued by a **read-modify-write** of TIR
   (`ldr` / `orr #1` / `str`). The main loop is the only writer and there is no TX interrupt, so nothing can
   interleave there.

### 2.4 The mailbox-wait budget — numbers

```c
/* ican.c:1179-1195 */
#define ICAN_TX_FRAME_BITS        130UL   /* 111-bit 8-byte frame + 19 stuff bits, worst case */
#define ICAN_TX_CYCLES_PER_ITER    26UL   /* measured 23-26 on the compiled loop; take the top  */

static uint32_t ican_tx_budget(void)
{
    uint16_t kbps = ICAN_Rate();
    if (!kbps) kbps = 100;
    return (uint32_t)((ICAN_TX_FRAME_BITS * (SYSCLK_HZ / 1000UL)) /
                      ((uint32_t)kbps * ICAN_TX_CYCLES_PER_ITER));
}
```

`ican_tx_budget()` = 9 360 000 / (kbps × 26):

| rate | budget (iterations) | wait at 26 cycles/iter | wait at 23 cycles/iter |
|---|---:|---:|---:|
| 500 kbit/s (the only rate an upload may use) | **720** | 18 720 cycles = **260 µs** | 16 560 = 230 µs |
| 250 kbit/s | 1 440 | 0.52 ms | 0.46 ms |
| 100 kbit/s (boot default, field bus) | 3 600 | 1.30 ms | 1.15 ms |

Frame time at 500 kbit/s (from `CAN_NAND_TIMING_AND_SYNC_AUDIT.md` §3.1): 111 bits = 222 µs nominal,
130 bits = 260 µs worst case, +3 bits IFS (6 µs). So **at 500 kbit/s the budget equals exactly one worst-case
frame** — the longest a *healthy* bus can legitimately hold a mailbox.

### 2.5 `send_frame()` — what a response costs after the mailbox

```c
/* proto.c:291-325 (abridged) */
static void send_frame(uint8_t status, uint8_t detail, const uint8_t *payload)
{
    ... build f[8] ...
    ICAN_Send(ID_DOWN, f);                   /* the bus answer cannot wait for a console  :311 */
    UART_SendByte(UART_FRAME_SYNC);          /* 0xA5 + the 8-byte frame                   :313 */
    UART_Send(f, 8);                                                                    /* :314 */
#if ENABLE_MINI_USB
    USB_WriteAll(wire, 9, 50);                                                          /* :323 */
#endif
}
```

`UART_Send` is a blocking polled transmit (`uart.c:57-75`): 9 bytes at 921 600 baud ≈ **98 µs per answer** in
every build (production included). The Mini-USB write is compiled out (`ENABLE_MINI_USB=0` in the current
image). In DIAG builds `ICAN_Send` additionally prints `[TX] queued …` / `[TX] DROP …` *after* the send — one
more blocking UART line (~30–45 chars ≈ 0.3–0.5 ms) per response, which the production image does not pay.

---

## 3. The twelve questions, in full

### Q1 — When does `ICAN_Send()` decide that the bus is available?

It does not. `ICAN_Send()` (`ican.c:1232`) calls `ican_tx()` (`:1197`), and `ican_tx()` asks one question:
*is there a transmit mailbox whose TME bit is set?* (`:1205-1207`). Bus idle is never evaluated in software —
the bxCAN controller's own arbiter decides when a queued mailbox gets on the wire. There is no
`TSR.ABRQ`/`TSR.TXOK`/`ESR`/`MSR` read anywhere on the transmit path.

### Q2 — Does it inspect `TSR` mailbox status, `MSR.INAK`, or another register?

`CAN1->TSR` only, bits 26/27/28:

| bit | name | read as | source |
|---|---|---|---|
| 26 | `TME0` | `CAN_TSR_TME0` | `ican.c:1205` |
| 27 | `TME1` | `CAN_TSR_TME1` | `ican.c:1206` |
| 28 | `TME2` | `CAN_TSR_TME2` | `ican.c:1207` |

`MSR` is read only by the init helpers `ican_wait_inak()` / `ican_wait_noinak()` (`ican.c:382-402`, used by
`ican_enter_init()`/`ican_leave_init()` and by `ICAN_EnsureReady()`). `ICAN_Service()` calls
`ICAN_EnsureReady()` every pass (`:1052`), but the healthy path is `if (s_initFault == 0) return 1;`
(`:1641-1642`) — one comparison, no register access, no `INRQ` toggling while the cell is healthy. The upload
path therefore never touches `MSR`. `ESR` is read only for the 0x7E0 doctor answer (`proto.c:1343`) and the
console self-report — never for a transmit decision.

### Q3 — Does it wait for bus idle or merely wait for an available transmit mailbox?

**Mailbox availability only.** A TME bit is set by hardware when that mailbox's frame has been *transmitted and
acknowledged*, or abandoned after an error under NART, or aborted. It is **not** a statement about the bus: the
bus can be busy with the host's DATA frames while a mailbox is free (the answer then waits in the mailbox until
it wins arbitration), and the bus can be idle while all three mailboxes are busy (three answers queued, none yet
sent). The code comment states the same (`ican.c:1144-1146`).

### Q4 — Is `NART` enabled? What does that mean for automatic retransmission?

**Yes.** `CAN_ONE_SHOT_TX` defaults to 1 (`ican.c:359-361`) and `ICAN_Init()` writes

```c
CAN1->MCR = CAN_MCR_INRQ | CAN_MCR_ABOM
#if CAN_ONE_SHOT_TX
          | CAN_MCR_NART
#endif
          ;                                  /* ican.c:496-500 */
```

Consequences (comment `ican.c:344-358`, RM0008 CAN_MCR.NART):

| situation | with NART = 1 (this build) |
|---|---|
| frame loses **arbitration** (a higher-priority frame started at the same instant) | **still retried by hardware** until it wins — NART does not affect this (`:355-357`); the mailbox stays occupied meanwhile |
| frame is not acknowledged / bus error | sent **once**; the controller records the error (TEC += 8), does **not** retry; the mailbox is released and the frame is lost silently (there is no TX-done interrupt) |
| bus-off | `ABOM = 1` → the cell recovers by itself once the pair is idle (128 × 11 recessive bits) |

The NART choice is what keeps a dying peer from holding a mailbox (and the bus) for ever (`:344-358`).
Note this interacts with the DONGLE: the dongle's raw-sync path is also single-shot (`single_shot` bit 0x20,
`slcan.c:305`, `:340`), so **neither end retransmits an unacknowledged frame**; the recovery is the host's
"resend the frame/object" logic.

### Q5 — What happens when all three transmit mailboxes are occupied?

`ican_tx()` spins on `TSR` until `spent >= budget` (`ican.c:1203-1217`) and then returns 0. `ICAN_Send()`
increments `s_txNoMailbox` (saturating at 0xFFFF, `:1254-1255`) and **returns without the frame**. There is no
queue, no deferred answer, no retry — the reasoning is written out at `:1239-1253`. In DIAG builds it also
increments `s_txFail` and prints `[TX] DROP id=… b0=… all mailboxes busy` (`:1256-1264`).

### Q6 — Can `ICAN_Send()` block the main loop? Exact maximum wait.

**Yes, bounded by `ican_tx_budget()` per call.**

- **Worst case at 500 kbit/s**: budget = 9 360 000 / (500 × 26) = **720 iterations**. The compiled loop is
  13 instructions with three APB1 reads of `CAN1->TSR`, **23–26 cycles per iteration**
  (`R6_C1_TX_BUDGET_CORRECTION.md` §2; listing in §2.3) → **16 560–18 720 CPU cycles at 72 MHz =
  0.230–0.260 ms** per `ICAN_Send()` call that ends in a drop.
- **At 100 kbit/s** (boot default; not an upload rate): 3 600 iterations → **1.15–1.30 ms**.
- **No pressure** (a mailbox is free on the first read): one iteration ≈ 26 cycles plus setup
  (`push`, `bl ICAN_Rate`, `muls`, `udiv` 2–12 cycles) ≈ **~50–60 cycles ≈ 0.7–0.8 µs** of spin; the whole
  `send_frame()` is dominated by its console echo (≈ 98 µs of UART, §2.5), not by the CAN send.
- **Interrupts extend the wall time.** The spin runs with interrupts enabled. The RX0 ISR (priority 1) and the
  1 kHz TIM4 tick (priority 3) pre-empt it; each RX0 entry is short (`fifo_drain()` of 1–3 frames, a few µs plus
  12-cycle exception entry/exit). The bound is a bound on *iterations*, so a frame arriving mid-spin adds a few
  microseconds of wall time — it cannot make the loop exceed the budget.
- **Per pass, not per transaction**: `PROTO_PollCan()` (`proto.c:2035-2036`) drains every queued frame with
  `while (ICAN_Pop(...)) PROTO_OnFrame(...)`, and each answered frame calls `send_frame()` → `ICAN_Send()`. A
  pass that answers *k* frames can therefore pay up to **k × 0.26 ms** of spin plus *k* × 98 µs of console
  echo. In the healthy upload the node answers about 1 frame in 7.5 (§Q12), so k is small; in a NAK storm
  (session dead: one NAK per DATA frame, `proto.c:588-591`) k can be 12 per burst — and then it matters.

### Q7 — Can a response be lost if the mailbox cannot be obtained?

**Yes**, in this order:

1. `ican_tx()` expires its budget → returns 0 (`ican.c:1208-1215`).
2. `ICAN_Send()` increments `s_txNoMailbox` and returns (`:1254-1265`) — the frame never reaches the bus.
3. Nothing in the firmware knows: `ICAN_Send()` is `void` (`ican.h:28`); `send_frame()` does not look at any
   result; the protocol has no ack-of-ack. The host's only evidence is silence and its own retry.

The lost frame is a *whole answer*: an IDENT, a BEGIN/END `ack`, a progress ack, a NAK, a READ chunk, a `0x7E0`
answer or a call-button frame. On-target the only trace is `s_txNoMailbox` (printed as `txnom=` in the
`[DIAG] rx=… qfull=… qmax=… txok=… txfail=… ldata=… lctl=… over=… fovr=… txnom=… drni=… drnl=… fmpi=… fmpl=…
drmax=… drmulti=…` line, `ican.c:260-308`), plus the per-frame `[TX] DROP` records in DIAG builds.
(`ICAN_TxWaitMax()` / `s_txWaitMax`, `ican.c:1131`, is exported but **has no caller anywhere in the firmware** —
it is not printed by the console self-report either, so the bench cannot read it today.)

### Q8 — Can the host transmit the next DATA frame before the STM32 response has been sent?

**Yes — that is the normal case.** Three facts combine:

- **CAN is full-duplex and ACKed in hardware.** The node's cell acknowledges each host DATA frame in the ACK slot
  of that same frame, before software sees it (comment `ican.c:574-575`); the host's frame does not wait for
  any protocol answer.
- **The host never waits.** `send()` is `sock.write(line + '\r')` and nothing else (`lcd-can-v36-upload.js:195-200`).
  The DATA loop writes up to 12 frames back-to-back with no wait at all (`:457-462`), sleeps `gap` only every
  12th (`:463-464`), and only ever scans for NAKs (status 1) (`:465-467`). It does not wait for an ack, and it
  does not wait for the dongle's `\r`/BEL either — those arrive asynchronously on the same socket (`:161-193`).
- **A queued answer is not sent synchronously.** `ican_tx()` only writes the mailbox and sets `TXRQ`
  (`ican.c:1222-1228`); the frame leaves when the controller wins the bus. In the host's burst the node's
  `0x2A1` answer loses the arbitration that a simultaneous start would produce (§Q10), so it typically goes out
  in the gap between two host frames or after the burst.

So the sequence is: host DATA #n on the wire → node queues its answer in a mailbox → host DATA #n+1 already on
the wire → … → node's answer is transmitted when the bus gives it a turn.

### Q9 — Can the STM32 receive FIFO continue filling while the main loop waits for TX?

**Yes.** The receive path does not depend on the main loop:

- `ICAN_Init()` enables only `FMPIE0` and NVIC IRQ 20 at **priority 1** (`ican.c:516-518`); the main loop runs
  in thread mode, so the RX interrupt pre-empts the `ican_tx()` spin.
- `USB_LP_CAN1_RX0_IRQHandler` calls `fifo_drain()` (`ican.c:819-831`), which copies every pending FIFO0 frame
  into the software ring (`ican_ring_push`, `:680`). FIFO0 holds **3** frames; the ring holds **31**
  (`ican_ring.h:58`).
- `ICAN_Service()` (`ican.c:1045-1085`) is a second, polled drain inside the critical section, run once per pass
  from `PROTO_PollCan()` (`proto.c:2033`) — redundant by design (comment `proto.c:2027-2032`).

So during a 0.26 ms spin the wire can deliver **at most ~1.1 frames** (222–260 µs each); they are taken by the
ISR and land in the ring. The ring only fills if the **main loop** is blocked for ~6.9 ms nominal / 8.06 ms
worst back-to-back (`CAN_NAND_TIMING_AND_SYNC_AUDIT.md` §3.1), and only a stall longer than 666–780 µs (with
the interrupt masked) can overflow FIFO0 itself. Neither is produced by `ican_tx()`.

### Q10 — Does `0x2A1` have any arbitration advantage or disadvantage relative to host ID `0x2A0`?

**Disadvantage.** CAN arbitration compares identifiers bit by bit, MSB first, and a dominant (0) bit wins.
`ID_UP = 0x2A0` (host → node) and `ID_DOWN = 0x2A1` (node → host) (`proto.h:12-13`) differ only in the LSB:

```
0x2A0 = 010 1010 0000
0x2A1 = 010 1010 0001
                    ^--- the only bit that differs: host has 0, node has 1
```

- If the host's next DATA frame and the node's queued answer start in the same bit time, the node's `1` is
  recessive where the host drives `0`: the **node loses arbitration**, stops transmitting, receives the host's
  frame, and the hardware retries its mailbox afterwards (NART does not disable this retry, Q4).
- Consequence: the node's answer is *always* the loser in a tie; it gets the bus only when it starts before the
  host does (the controller starts as soon as the 3-bit intermission after the previous frame ends — a few µs
  ahead of a USB-fed dongle) or when the host is silent (the `gap = 6 ms` and `prime = 25 ms` pauses,
  `lcd-can-v36-upload.js:205`, `:464`).
- All other answers are equal or worse: `0x7E0` (doctor/discovery) is much larger → loses against `0x2A0` too.
  Only the button frames (`0x040+floor`), floor frames (`0x010`) and the iCan controller's own traffic have a
  higher priority than `0x2A0`.
- Among the three mailboxes, TXFP = 0 makes the lowest identifier go first (§2.3 item 2): a pending `0x2A1`
  answer is ordered before a pending `0x7E0` answer.

### Q11 — Does the current uploader pace DATA frames on application ACKs, CAN TX completion, or a fixed delay?

**A fixed schedule, per burst:**

```js
/* lcd-can-v36-upload.js:455-476 (abridged) */
for (let off = 0; off < len && !nak; off += 6) {
  if (sent % opt.burst === 0) await prime();          // PING + sleep 25 ms          :458, :205
  ...
  send(0x2A0, fr);                                    // sock.write, no wait         :461
  s = (s + 1) & 255; sent++;
  if (sent % opt.burst === 0) {
    await sleep(opt.gap);                             // default 6 ms                :464
    const a = frames.filter(f => f.seq > mark && f.id === 0x2A1 && f.bytes[0] === 1);
    if (a.length) nak = U.classifyAnswer(a[0].bytes).text;   // only status-1 NAKs   :465-467
  }
}
```

- Defaults: `burst: 12`, `gap: 6` (`:36-38`).
- The only feedback used is a **NAK (status 1)**; status 0 (ack) and status 2 (IDENT) are ignored during DATA.
  There is **no** wait for an application ACK, and **no** wait for a TX-completion indication of the dongle.
- The dongle handles each `t…` line synchronously in its own task: raw single-shot TX, waits for the frame to
  leave and be acknowledged (TCS) with a 20 ms deadline, and only then returns to the next line
  (`slcan.c:297-379`, `:415-417`). So the actual frame spacing on the wire is set by the dongle, not by the
  host's `sleep`; the host's 6 ms/25 ms guarantee **pause time** in which the node can answer.
- Budget consequence: at best one 12-frame burst (72 B) per cycle of `25 + 6 = 31 ms` (the dongle's transmit
  time overlaps the host's sleep, because the host has already written all 12 lines) → ≈ **2.3 KB/s** → the
  1 380 044 B pack ≈ **230 008 DATA frames** = 19 168 bursts ≈ **594 s (~10 min)**. That matches the "≈575 s"
  order quoted for the bench run.

### Q12 — Can repeated PING/IDENT replies occupy transmit mailboxes and delay other protocol responses?

**Yes.** The host primes every burst (`:458` → `prime()` sends `[0x01,0,…]`, `:205`), and the node answers every
PING with an IDENT (`proto.c:451-474` → `send_frame(2,0,ident)` → `ICAN_Send`). Over the 1.38 MB pack:

| node answer | trigger | count for 230 008 DATA frames | mailbox entries |
|---|---|---:|---:|
| IDENT (status 2) | every `prime()` (1 per 12 DATA) | 19 168 | 19 168 |
| progress ack `ack(0, s_seqExpect)` | every 16th accepted DATA (`proto.c:655-660`) | 14 375 | 14 375 |
| BEGIN/BEGIN2/END/APPLY acks, NAKs, PROGRESS | per object / per failure | tens | tens |
| **total** | | **≈ 33 543** | **≈ 33 543** |

- These answers are ≈ 13.5 % of all frames (33 543 answers vs 230 008 DATA + 19 168 PINGs), and each occupies a
  mailbox from queueing until it wins the bus.
- They are **serialised by the main loop**: `ICAN_Send` runs synchronously in the handler of the frame that
  triggered the answer. So repeated IDENTs do not sit ahead of a later answer in a queue (there is no queue);
  what they do is (a) consume mailboxes and (b) make the *next* `ICAN_Send()` more likely to find all three
  busy → spin → **drop**. That is a loss, not a delay: the frame is gone (`s_txNoMailbox++`).
- The extra load is small in the healthy case (~2 answers per 12-frame burst, host pauses 31 ms per burst). It
  becomes decisive when the answers themselves multiply (NAK storm when the session is dead: one NAK per DATA
  frame, `proto.c:588-591`) or the main loop slows (DIAG prints, NAND).

---

## 4. Timeline — host DATA reception, node processing, node response, next host DATA

Assumptions for the numbers: 500 kbit/s, standard 8-byte frames (222 µs nominal / 260 µs worst on the wire),
`burst = 12`, `gap = 6 ms`, `prime = PING + 25 ms`, no other bus traffic, dongle raw-sync TX (`slcan.c`), the
node's main loop pass takes ≪ 1 ms (no NAND page program, no paint — those are bounded separately in
`CAN_NAND_TIMING_AND_SYNC_AUDIT.md`).

### 4.1 Normal burst (mailboxes drain; answers go out in the pauses)

```
host (uploader)        dongle (raw sync)         node bxCAN / ISR            node main loop
─────────────────────  ────────────────────────  ──────────────────────────  ──────────────────────────────────────
t =   0.000  prime()   t 0x2A0 PING  ──────────▶ frame ends: ACK by node HW
                       waits TCS (≤20 ms)        RX0 IRQ (prio 1): fifo_drain → ring
                                     ◀────────── CR / \r to host (frame ACKed)
                                                                               next pass: ICAN_Service → ICAN_Pop →
                                                                                 PROTO_OnFrame → handle_frame(OP_PING)
                                                                                 → send_frame(2,0,ident) → ICAN_Send
                                                                                 → ican_tx: TME0 set → TIR/TDTR/TDLR/TDHR
                                                                                 → TXRQ                       (≈ 1–2 µs)
                                     ◀────────── IDENT 0x2A1 DLC 8              bus is idle (host sleeping 25 ms)
                                                  transmitted at once;          → hardware sets TME0 again
                                                  dongle ACKs it (TCS=1)
t =  25.000  PING done,  writes DATA#0..#11        each frame: ACK by node HW
             (12 × sock.write,  RX0 IRQ: fifo_drain → ring (one frame each)
              no wait)         transmits them      main loop: PROTO_OnFrame → OP_DATA → STORE_Data(6 B)
                               one by one           (6-byte copy into s_upBuf; a NAND page program only
                                                    every 341 frames)
                               frame #k on wire    ... after the 16th accepted DATA:
                               every ≈0.23–0.3 ms    s_dataCount>=16 → ack(0, s_seqExpect)  proto.c:655-660
                                                      → ican_tx: take a free mailbox (TME1)
                                                      → frame waits for the bus
                                                     if the next DATA starts in the same bit time:
                                                        0x2A1 loses arbitration → HW retries after it
                                                     the answer goes out in the inter-frame gap, or at
                                                     the latest in the 6 ms gap / 25 ms prime pause
t =  ~28–31  gap = 6 ms:  dongle idle when the 12   main loop free: PROTO_PollCan (ICAN_Service, ring
             sleep(6)      lines are done          drain, STORE_Tick, session_touch), no stall
             scan NAKs
t =  ~31.000  → next burst: prime() again (PING + 25 ms) …
```

Key point of the normal case: **the host's DATA stream never waits for the node's answer.** The node's answer is
a mailbox that the controller puts on the bus at the first opportunity it *wins*; every host frame that follows
the answer and starts first simply delays it by one frame time.

### 4.2 Pressure case (all 3 mailboxes occupied → spin → drop)

```
t       node main loop                                   mailboxes     TSR.TME0/1/2     result
─────────────────────────────────────────────────────────────────────────────────────────────
  0     answers A (IDENT)   ican_tx → mb0                [A . .]       TME0=0,1=1,2=1   queued
  1     answers B (ack)     ican_tx → mb1                [A B .]       0,0,1            queued
  2     answers C (NAK)     ican_tx → mb2                [A B C]       0,0,0            queued
        (bus keeps carrying host DATA; A/B/C all lost arbitration / waiting)
  3     answers D (NAK)     ican_tx: TSR reads ×3 fail → spin 720 iterations (0.23–0.26 ms)
                            → return 0 → s_txNoMailbox++ → frame D GONE  [A B C]  0,0,0
  4     … the next answered frame tries again; if a mailbox freed in the meantime it queues,
        otherwise it is dropped too.
```

The frame that is dropped is lost at *accounting* level only: `s_txNoMailbox` moves, nothing else. The host
learns nothing (the frame never existed for it), and the protocol relies on its own retry (a lost progress ack is
harmless; a lost BEGIN ack costs one `BEGIN unanswered` retry of `opt.tries`, 2.5 s apart
`lcd-can-v36-upload.js:443-444`; a lost END ack costs the END window).

---

## 5. Three different things: bus-idle, mailbox availability, arbitration

| concept | who decides | where it exists | what the firmware reads | what can go wrong |
|---|---|---|---|---|
| **bus idle** | CAN protocol: 11 consecutive recessive bits / 3-bit intermission between frames | on the wire only | **nothing** — never read on the TX path | the node cannot know; if the host streams back-to-back, the bus is "busy" for 222–260 µs out of every ~228–266 µs |
| **TX mailbox availability** | bxCAN hardware: `TME0/1/2` set when a mailbox is empty | `CAN1->TSR` bits 26/27/28 | `ican.c:1205-1207` (3 reads / 26 cycles) | all 3 busy for > 720 iterations @500 kbit/s → spin, `s_txNoMailbox++`, frame **dropped** |
| **arbitration** | CAN protocol: dominant bit wins, identifier compared MSB first; loser stops and retries | on the wire, inside the controller | nothing (hardware) | the node's `0x2A1` **loses** to the host's `0x2A0` whenever they start together → the answer is *retried*, its mailbox stays occupied longer, and that is what fills the three mailboxes in the first place |

So the chain that ends in a lost answer is:

> arbitration lost (0x2A1 < 0x2A0) → mailbox stays busy → a second and third answer fill mb1 and mb2 →
> a fourth answer spins 0.26 ms, finds nothing, is dropped (`s_txNoMailbox++`).

"Bus idle" is the one thing the firmware never sees; "mailbox free" is the only thing it tests; "arbitration" is
the hidden controller-level cause that keeps mailboxes busy.

---

## 6. Exact loss / blocking / retry conditions

### 6.1 Loss conditions

| id | condition | mechanism | observable | recovery |
|---|---|---|---|---|
| **L1** | all three `TME` bits clear for `ican_tx_budget()` iterations (720 @500 kbit/s) | `ican_tx` returns 0 → `ICAN_Send` drops | `s_txNoMailbox` (`txnom=`), `[TX] DROP … all mailboxes busy` (DIAG), `s_txFail` (DIAG) | none in firmware. Host retry: BEGIN window (`opt.tries`, 2.5 s), NAK-driven object resend, END window |
| **L2** | frame sent once and **not acknowledged** by any peer, or a bus error | NART = 1: hardware does not retry; `TEC += 8`; mailbox released | `ESR.TEC` (console), `LEC`, nothing per-frame | none in firmware; host retry as L1 |
| **L3** | arbitration lost | **not a loss** — hardware retries automatically; mailbox stays occupied | nothing per-frame; indirect: more L1 | hardware |
| **L4** | host receives a progress ack that is a *wrapped* value, or an END ack that never comes | not a TX-path loss — the uploader's END verdict is the *last* status 0/1 frame in a 1 s quiet window (`lcd-can-v36-upload.js:486-505`) | "END: status 0x0 detail N - retrying the object" | uploader resends the object |

### 6.2 Blocking conditions (main loop)

| condition | bound | notes |
|---|---|---|
| `ican_tx` finds a free mailbox on the first read | ~26 cycles + setup (~0.8 µs) | normal case |
| all 3 busy, a mailbox frees within the budget | ≤ 720 iterations @500 kbit/s = **0.23–0.26 ms** | then the frame is queued normally |
| all 3 busy for the whole budget | **0.23–0.26 ms**, then drop | per answered frame; *k* answers in one pass → *k* × 0.26 ms |
| `send_frame` console echo | ≈ **98 µs** per answer (9 bytes @921 600) | every build; not bounded by anything |
| DIAG `[TX] queued/DROP` line | ≈ 0.3–0.5 ms per answer (30–45 chars) | DIAG builds only; *not* inside the spin |
| DIAG `[DISP]` + `[RX]` per received frame | ≈ 1.2–1.4 ms per DATA frame at 921 600 ([RX] ≈ 0.6–0.7 ms + [DISP] ≈ 0.6–0.7 ms), plus the `[DIAG]` batch lines (~1 ms each) | DIAG builds only — the reason the diagA image cannot keep up with a 500 kbit/s burst (V4.1 diag bench evidence) |
| `ican_tx` during `ICAN_LoopbackTest` ('K') | n/a | console command; enters init mode, not part of upload |

### 6.3 Retry conditions

| layer | retries what | how |
|---|---|---|
| bxCAN hardware | an **arbitration-lost** frame, indefinitely (even with NART) | automatic; mailbox stays occupied |
| bxCAN hardware | an **unacknowledged / error** frame | **never** (NART = 1) |
| firmware `ICAN_Send` | nothing | documented at `ican.c:1239-1253` (stale-snapshot / duplicate-NAK / ordering arguments) |
| uploader | a DATA burst containing a NAK (status 1) | resends the **whole object** from offset 0 (`:477`) |
| uploader | BEGIN unanswered | up to `opt.tries` = 4 attempts, 2.5 s apart (`:443-444`) |
| uploader | END | 1 s quiet window, up to 16 × 500 ms polls, last status-0/1 frame wins (`:494-505`) |
| node store | a refused DATA (`STORE_Data` rc ≠ 0) | `STORE_Abort()`, `ack(1, rc)` → host retries the object |

---

## 7. Does reducing the application ACK frequency also reduce TX contention and main-loop blocking?

**Yes, proportionally — but only the frequency of the blocking, not its per-call size.** The numbers below are
derived for the 1 380 044 B pack (230 008 DATA frames).

| lever | now | reduced | answers removed |
|---|---|---|---:|
| firmware progress-ack interval `proto.c:656` | 1 per 16 accepted DATA → 14 375 acks | 1 per 64 → 3 594 | **−10 781** |
| host `prime()` PING (each → 1 IDENT) | 1 per 12 DATA → 19 168 | 1 per 48 → 4 792 | **−14 376** |
| both | 33 543 answers | 8 386 answers | **−25 157 (−75 %)** |

What changes on the node:

1. **Mailbox demand**: from ~2 answers per 12-frame burst to ~0.4. The three mailboxes are far less likely to be
   all occupied at one instant, so `ican_tx()` finds a free `TME` bit on the first read (≈ 0.8 µs) instead of
   spinning 0.23–0.26 ms and dropping. `s_txNoMailbox` falls toward 0.
2. **Main-loop blocking**: the *worst case* per answered frame stays 0.26 ms (it is structural: one frame time);
   what falls is the **number of times that bound is reached**, and with it *k* × 0.26 ms per pass.
3. **Bus load**: answers drop from ≈ 13.5 % of all frames to ≈ 3.3 %, so the host's own frames get the bus back
   and the inter-frame pauses are no longer partly consumed by retried `0x2A1` frames.
4. **The "wrapped progress ack looks like an END ack" hazard** is made *rarer* (fewer status-0 frames in the END
   window) but not removed: `detail = s_seqExpect = frames & 0xFF` still hits 0 every 256 accepted frames at any
   interval (`proto.c:659`, `:655-660`). What closes that race is the uploader's quiet-window END verdict, which
   is already in place (`lcd-can-v36-upload.js:486-505`).
5. **What it does not change**: the arbitration relation between `0x2A1` and `0x2A0` (a response still loses a
   tie), the NART one-shot behaviour, the 98 µs console echo per answer, and the fact that an answer lost for
   any reason is not retried by the firmware.

Also note the host-side lever: the *pause* itself matters more than the ack interval. The host leaves 31 ms of
pause per 12-frame burst (`25 + 6`); during that pause the node drains everything it queued. A larger `gap`
(spread over the same throughput, e.g. `burst 48` with `gap 6` keeps the same 12.5 % pause ratio) does not add
pause time; increasing the pause *ratio* (e.g. `burst 48`, `gap 12`, `prime` 25) is what gives the node more
room per burst, at the cost of a slower pack.

---

## 8. Additional risks created by full TX mailboxes and FIFO0 overflow

### 8.1 Full TX mailboxes

| risk | why | evidence |
|---|---|---|
| **silent answer loss** | drop + counter only; no retry, no `void` return to inspect | `ican.c:1234-1265` |
| **BEGIN/END ack lost → whole-object retry or "END: status 0x0 detail N"** | the uploader resends the object on any NAK / unanswered BEGIN | `lcd-can-v36-upload.js:443-444`, `:477`, `:494-505` |
| **mailbox held by a frame that cannot win arbitration** | `0x2A1` loses every tie to `0x2A0`; with the host streaming continuously the answer waits a whole host frame per retry | §Q10 |
| **main-loop stall amplification** | *k* answers in one pass → *k* × 0.26 ms; the ring covers only 6.9–8.06 ms of blocked main loop | `ican.c:1179-1230`, `CAN_NAND_TIMING_AND_SYNC_AUDIT.md` §3.1 |
| **ordering between answers is not guaranteed after a drop** | a dropped progress ack followed by a delivered END `ack(0,0)` is indistinguishable on the wire from "END answered" if the host's window is mis-timed | `proto.c:693-750`, uploader END window |
| **`0x7E0` answers starve behind `0x2A1`** | TXFP = 0, identifier priority; a doctor poll during an upload is queued behind any pending `0x2A1` | `ican.c:496-500`, RM0008 TXFP |
| **call-button press/release loss** | `ICAN_SendButton` uses the same `ican_tx`; a drop is only printed in DIAG (`[TX] DROP button…`) | `ican.c:1278-1302` |
| **TEC growth** | with NART each unacknowledged attempt adds 8 to TEC; error-passive at 128 → the node stops ACKing host frames and the whole upload collapses | RM0008, comment `ican.c:354-355` |
| **no TX-done visibility** | `TME` only tells "free"; the application never learns whether a frame was ACKed, so a TX failure is indistinguishable from "never sent" | `ican.c:516` — only `FMPIE0` is enabled |

### 8.2 FIFO0 overflow

| risk | why | evidence |
|---|---|---|
| **frame lost in hardware, invisible to the host** | `FOVR0` → the frame is gone; hardware ACKs it on the wire, the host sees no error | `ican.c:612-619` (`s_fifoOverruns`), `ican_ring.h:9-20` |
| **only on a masked or very long stall** | needs > 666–780 µs with the RX interrupt blocked, or a mask-held section such as `CFG_Save()` (page erase 20–40 ms) | `CAN_NAND_TIMING_AND_SYNC_AUDIT.md` §3.3 |
| **does not come from `ican_tx()`** | the spin leaves interrupts enabled; the ISR drains FIFO0 into the ring | `ican.c:819-831` |
| **cross-talk with the V4.1 hold-off** | `ICAN_DiagHoldOff` / `DIAG_TRACE` code paths exist only in DIAG builds | `ican.c:914-1035`, `ican.h:70` |

### 8.3 Interaction with the DIAG build (the bench situation)

The image with `DIAG_TRACE` prints `[DISP]` (`proto.c:1213-1234`) + `[RX]` (`ican.c:671`) + `[TX]` records on
the blocking 921 600 console; `UART_Debug` is not muted in DIAG (`uart.c:84-101`). That costs ≈ 1.2–1.4 ms per
received DATA frame in the main loop (one ~55–65-char line each), plus the `[DIAG]` batch line (~1 ms) — far more
than the 0.26 ms of `ican_tx()` — so the FIFO0/ring overflows on that image are dominated by **printing**, not by
the transmit spin. The transmit path adds only the `[TX]` line per answer (~0.3–0.5 ms).

---

## 9. What the bench can observe, and what stays open

### 9.1 Signals available on the production image

| signal | where | meaning |
|---|---|---|
| `txnom=` in the `[DIAG] …` line (`ICAN_DiagDump`, `ican.c:260-308`) | DIAG builds only, printed with the record batch | cumulative count of `ICAN_Send()` calls that found no mailbox — the *only* on-target evidence of L1 |
| `[TX] DROP id=… b0=… all mailboxes busy` | DIAG builds only (`ican.c:1259-1263`) | one per dropped answer, with the id (`2A1` / `7E0` / `040+floor`) and first data byte |
| `[TX] queued id=… b0=…` | DIAG builds only (`ican.c:1270-1274`) | one per queued answer |
| `txok=`, `txfail=` in the same `[DIAG]` line | DIAG builds only | attempts queued / attempts refused (DIAG counter `s_txFail`) |
| `ESR.TEC` / `REC` / `LEC` (console; also doctor answer bytes 6/7, `proto.c:1356-1357`) | every build | error counters: a rising TEC with NART means unacknowledged node frames |
| `s_txWaitMax` | **not readable today** — `ICAN_TxWaitMax()` (`ican.c:1131`) has no caller in `firmware_4\app` | would tell whether the 720-iteration budget is ever approached |

### 9.2 What would settle the remaining questions

| open question | measurement |
|---|---|
| Does the 3-mailbox fill actually happen during a healthy 1.38 MB upload? | the plain (non-DIAG) image cannot tell: `txnom` is printed only in DIAG builds, and the DIAG build's per-frame printing delays the main loop more than the transmit path does. A *quiet-DIAG* build (no per-frame `[DISP]`/`[RX]`, only `[TX]` + `[DIAG]` lines) is the smallest tool that could answer it honestly |
| Does `0x2A1` actually lose arbitration to a streaming `0x2A0` in this setup, and how often? | a bus analyser on the pair, or `TSR.ALST`/error counters — neither is recorded by the firmware today (`s_txWaitMax` only counts iterations) |
| Is the single-shot pairing (node NART + dongle raw single-shot) losing answers on this bench? | count `RX BEL` on the host (`lcd-can-v36-upload.js:183`) against `[TX] queued` on the node: a BEL matching a `[TX] queued` with no ACK is L2 |
| What does a dongle BEL mean in v1015 raw-sync mode? | `slcan.c:320-328` (`s_txTmo`, TBS not free within 20 ms) vs `:345-376` (`s_txFail`, TCS = 0 after a busy period → nobody acknowledged). The host's comment at `:179-181` describes the legacy `twai_transmit()` path (`Y0`), not the default `Y1` raw path |

### 9.3 Summary as a decision table

| if the question is … | the answer is … |
|---|---|
| "is the node stuck waiting for the bus?" | No. It never waits for the bus: it queues into one of three mailboxes, or spins ≤ 0.26 ms at 500 kbit/s and then drops. |
| "can a response be lost without a trace?" | Yes, two ways: no mailbox (counted in `txnom`, printed only in DIAG), or an unacknowledged frame under NART (TEC only). |
| "can the host outrun the node's answers?" | Yes — the host never waits for answers, and the node's identifier is lower-priority (`0x2A1` > `0x2A0`), so with a continuous stream the answers queue up and the surplus is dropped. |
| "does cutting the ACK rate help?" | Yes — it removes ≈ 75 % of all node answers if both the 16-frame ack and the per-burst PING are reduced; it does not change the per-call worst case (0.26 ms) or the arbitration relation. |
| "is the node's RX at risk while it transmits?" | No, as long as the main loop is not blocked by something else: the RX ISR pre-empts the spin and drains FIFO0 into the 31-slot ring. In DIAG builds the printing (not the TX) is what blocks the loop. |

---

## 10. Reference index

**Firmware (`firmware_4\app`)**

- `ican.c:344-361` — `CAN_ONE_SHOT_TX` / NART rationale
- `ican.c:382-402` — `ican_wait_inak` / `ican_wait_noinak` (the only `MSR` readers)
- `ican.c:447-568` — `ICAN_Init()`; `MCR` `:496-500`, `BTR` `:501-504`, filter `:506-514`, `IER`/NVIC `:516-518`
- `ican.c:590-700` — `fifo_drain()`; FOVR0 `:612-619`; snapshot drain `:639-700`
- `ican.c:819-831` — `USB_LP_CAN1_RX0_IRQHandler()`
- `ican.c:914-1035` — V4.1 `ICAN_DiagHoldOff()` (DIAG only)
- `ican.c:1045-1085` — `ICAN_Service()`
- `ican.c:1101-1114` — `ICAN_Pop()`
- `ican.c:1119-1127` — `ICAN_RingStats()`; `:1129-1134` — `ICAN_TxWaitMax()`
- `ican.c:1136-1145` — why three mailboxes and a bounded wait
- `ican.c:1179-1195` — `ican_tx_budget()`
- `ican.c:1197-1230` — `ican_tx()`
- `ican.c:1232-1276` — `ICAN_Send()` (drop+count, `[TX]` records)
- `ican.c:1278-1302` — `ICAN_SendButton()`
- `ican.c:1403-1470` — `ICAN_LoopbackTest()` (console 'K', not upload)
- `ican.c:1621` — `ICAN_Rate()`
- `ican.c:1630-1694` — `ICAN_EnsureReady()`
- `proto.c:77` — `SESSION_MS 5000`
- `proto.c:291-325` — `send_frame()`; `:311` `ICAN_Send(ID_DOWN, f)`; `:313-314` console echo
- `proto.c:327-330` — `ack()`
- `proto.c:451-474` — `OP_PING` → IDENT (`:472`)
- `proto.c:588-591` — `!STORE_Busy()` → `ack(1,7)` (NAK storm path)
- `proto.c:638-660` — `STORE_Data`, `s_seqExpect`, 16-frame progress ack (`:656-659`)
- `proto.c:693-...` — `OP_END`
- `proto.c:1140-1170` — `OP_PROGRESS` → `send_frame(5,0,p)` (`:1168`)
- `proto.c:1204-1240` — `PROTO_OnFrame()`; `[DISP]` record `:1213-1234`
- `proto.c:1345-1359` — 0x7E0 doctor answer (`ICAN_Send(0x7E0, r)` `:1358`)
- `proto.c:1983-2010` — `discovery_tick()` (`ICAN_Send(0x7E0, r)` `:2009`)
- `proto.c:2012-2141` — `PROTO_PollCan()` (drain `:2035-2036`, `STORE_Tick` `:2060`, `PROTO_ServiceSession` `:2097`)
- `proto.c:2151-2177` — `PROTO_Poll()`
- `proto.h:12-13` — `ID_UP 0x2A0`, `ID_DOWN 0x2A1`; `:61` `ID_DISC 0x7E0`
- `ican.h:28` `ICAN_Send`; `:46` `ICAN_TxWaitMax`; `:48` `ICAN_SendButton`; `:70` `ICAN_DiagHoldOff`
- `ican_ring.h:58` — `ICAN_RING_QLEN 32` (31 usable); `:9-45` overflow policy
- `board.h:22` — `SYSCLK_HZ 72000000UL`
- `uart.c:57-75` — `UART_SendByte` / `UART_Send`; `uart.c:84-101` — `UART_Debug` (not muted in DIAG)
- `main.c:515-640` — main loop (paint gate `:603-635`, reload gate `:620-626`)

**Host (`tools\lcd-can-v36-upload.js`)**

- `:36-38` — defaults `burst 12`, `gap 6`
- `:161-193` — socket reader; `:178-184` BEL counted and printed
- `:195-200` — `send()` (no wait)
- `:201-205` — `prime()` (PING + 25 ms)
- `:443-444` — BEGIN unanswered retry (2.5 s)
- `:455-477` — DATA loop (prime per burst, gap per burst, NAK scan, object resend)
- `:479-505` — END window (last status 0/1 frame, 1 s quiet)

**Dongle (`firmware\can_dongle_v1015_rawtx\main\slcan.c`)**

- `:297-379` — `twai_tx_raw_sync()` (single-shot, 20 ms deadlines, TCS verdict)
- `:381-422` — `transmit_from_command()` (default `s_txRaw`, `Y0` selects legacy `twai_transmit()`)

**Related reports in this tree**

- `work\v36\CAN_TX_BLOCKING_ANALYSIS.md` — the bounded wait replacing the 40 000-iteration spin
- `work\v36\R6_C1_TX_BUDGET_CORRECTION.md` — the 23–26 cycles/iteration disassembly count
- `work\v36\CAN_NAND_TIMING_AND_SYNC_AUDIT.md` — frame times, FIFO0/ring budgets, main-loop stall table
- `work\v36\DATA_ACK_SAMPLING_ANALYSIS.md` — earliest analysis attributing a lost answer to three mailboxes
- `work\v36\CAN_DATA_PATH_ROOT_CAUSE_DIAGNOSIS.md` — the receive-side loss taxonomy
- `work\v36\V41_HOLD_OFF_DIAGNOSTIC_IMPLEMENTATION_REPORT.md` — the V4.1 hold-off that lives in the same file

---

# 11. Addendum (2026-12-15, read-only follow-up): counter maintenance, safe exposure, dongle BEL classes

Scope of this addendum: trace how the existing counters are maintained, identify the safest way to expose
them without per-frame printing, and decide whether the dongle's BEL events can be told apart as
TBS-timeout vs TCS-failure from its logs. No source change, no build, no hardware activity in this turn.

## 11.1 Node counters — how they are maintained

### (a) Always-on counters (compiled into the production image, RAM allocated)

| counter | declaration | written at | saturation / clear | getter | release image |
|---|---|---|---|---|---|
| `s_fifoOverruns` | `ican.c:48` | `fifo_drain()` `ican.c:614-619` (one count per drain that *found* `RF0R.FOVR0` set, then clears it) | saturates `0xFFFF`; never cleared | `ICAN_RingStats()` (`ican.c:1119-1127`) | `.bss.s_fifoOverruns` @ `0x200027ac` (map 2201); getter `.text.ICAN_RingStats` at `0x00000000` → **dropped by `--gc-sections`** (map 492-493), no caller |
| `s_txNoMailbox` | `ican.c:49` | `ICAN_Send()` `ican.c:1254-1255` when `ican_tx()` returned 0 | saturates `0xFFFF`; never cleared | `ICAN_RingStats()` | `.bss.s_txNoMailbox` @ `0x200027aa` (map 2199); same getter, dropped |
| `s_txWaitMax` | `ican.c:53` | `ican_tx()` `ican.c:1212-1213` (expiry) and `1219-1220` (success) — max of `spent`, clamped to u16 | monotonic max; never cleared | `ICAN_TxWaitMax()` (`ican.c:1131-1134`) | `.bss.s_txWaitMax` @ `0x200027a8` (map 2197); `.text.ICAN_TxWaitMax` dropped (map 494-495); **no caller anywhere** |
| `s_irqCount` | `ican.c:809` | RX0 ISR `ican.c:821` | plain u16 **wrap** (no saturation guard) | `ICAN_RxIrqSeen()` `ican.c:1089` | `.bss.s_irqCount` @ `0x2000261c` (map 2191); getter dropped (map 488-489) |
| `s_pollDrained` | `ican.c:810` | `ICAN_Service()` `ican.c:1077` (masked re-check found FMP0) | plain u16 wrap | `ICAN_RxByPollSeen()` `ican.c:1096` | `.bss.s_pollDrained` @ `0x2000261a` (map 2189); getter dropped (map 490-491) |
| `s_initFault` | `ican.c:417` | set in `ican_enter_init/leave_init` (`:424`, `:435`), `ICAN_Init` (`:449` clear, `:479`, `:551`), `ICAN_EnsureReady` (`:1653`, `:1689`), `ICAN_LoopbackTest` (`:1424`, `:1462`, `:1468`) | cleared on success | kept internally by `ICAN_EnsureReady()`; `ICAN_InitFault()` (`ican.c:443`) has **no caller** → dropped (map 486-487) | — |
| `s_ring.lostData` / `lostControl` / `overwrote` | `ican_ring.h:83-86` | `ican_ring.c`: `bump()` `:6-10`, `lostData` `:50`, `lostControl` `:58`, `overwrote` `:66` (called from `fifo_drain()` `ican.c:680`, i.e. ISR **and** masked poll drain) | saturating; zeroed only by `ican_ring_init()` called once from `ICAN_Init()` (`ican.c:450`) | `ican_ring_lost_data/_control/_overwrote` (`ican_ring.c:92-94`), `ican_ring_lost` `:85-90`, `ican_ring_count` `:80-83` | `.bss.s_ring` @ `0x20002620` (map 2196); all accessors dropped (map 530-539) |

Notes that hold for all of the above:

- **Cumulative since reset.** No counter is cleared at runtime (only `s_dLost` of the DIAG record ring is reset
  after printing, `ican.c:256`, and that one exists only in DIAG builds). A per-run value is therefore
  `after − before`.
- **Read safety.** Each is a `volatile uint16_t`: a read is one `ldrh`, atomic on Cortex-M3. The `s_ring`
  counters are written only by the producer / the masked drain, so a main-loop read cannot tear. The *set*
  of counters is not a single simultaneous snapshot (ISR can advance them between two reads) — irrelevant for
  cumulative counts.
- **They are already maintained in the production image**; only the *readers* are missing (the map shows the
  getters at address 0 — GC'd — while the variables keep real `.bss` addresses because the writing code is
  kept). No new state would be needed to expose them.

### (b) DIAG-only counters (`#ifdef DIAG_TRACE`, absent from production)

Declared `ican.c:81-107`: `s_drec[]`, `s_dHead`, `s_dTail`, `s_dLost` (the 16-slot record ring, `:132`),
`s_rxFrames` / `s_qDrops` / `s_txOk` / `s_txFail` (`:83`), `s_qHigh` (`:84`), `s_drnIrq` / `s_drnLoop` /
`s_drnMax` / `s_drnMulti` (`:95`, updated at `:755-758`), `s_fmpIrq` / `s_fmpLoop` (`:96`), `s_diagCtx` (`:101`),
and DX-B-only `s_diagRfomTo` / `s_diagRelIx` (`:106-107`). Incremented in `fifo_drain()` (`:668-696`),
`ICAN_Send()` (`:1257-1258`, `:1268-1269`), the ISR (`:826-828`) and `ICAN_Service()` (`:1063-1064`). Printed by
`ICAN_DiagDump()` (`ican.c:151-310`) — the `[DIAG] …` line is emitted **only when** at least one record or a
capture-lost line was printed in that call (`if (printed)` `:260`), which is why the line is bound to the
per-event records.

### (c) Session counters (`proto.c`, always compiled, printed only in DIAG)

`s_sesPendingN`, `s_sesDoneN`, `s_sesExpN`, `s_sesRejNet`, `s_sesRejId`, `s_sesRejGen`, `s_sesRejUid`,
`s_sesGenFailN` (`proto.c:108-115`, plain `uint16_t`, counted "in every build", written at the session
transitions) — the only consumer is the DIAG `[SES] state=…` line (`proto.c:2105-2140`), printed when the state
changes. `g_canFrames` (`proto.c`) is incremented in `PROTO_OnFrame()` (`:1209`) and read by the console `B`
sweep (`:1702`, `:1713`).

## 11.2 What is visible where today

| path | production image | DIAG image | notes |
|---|---|---|---|
| `ICAN_RingStats()` / `ICAN_TxWaitMax()` | **not called** (GC'd) | not called either — `ICAN_DiagDump()` reads the counters it needs directly (`ican.c:276-289`) | a caller would be new code; the getters themselves already exist and compile |
| `ICAN_DiagDump()` `[DIAG] …` line | not compiled | printed only after a batch that printed records (`ican.c:260-308`) | tied to the per-event records; the per-frame cost is the known problem |
| console `Q` | clock, panel id, `STORE_DbgPrint()`, `NAND_DbgPrint()` (`proto.c:1649-1672`) | same (+ USB) | **no CAN counters**; all text goes through the muted `UART_Debug*` |
| console `K` | `ICAN_Counters()` → `rec/tec/lec/state` from `ESR` (`proto.c:1755-1764`), then **2 s** listen (blocking), loopback (SILM/LBKM + init cycle), real-pair ACK test (`ICAN_TestAck`), bit-rate re-programme (`:1783-1845`) | same | **not a snapshot key**: it stops listening normally for 2 s, re-programs BTR, and transmits a frame on the pair — do not press it during an upload |
| doctor `0x7E0` answer | flags byte + `TEC`/`REC` (`proto.c:1345-1358`) | same | bus-visible contract; carries no mailbox/ring counters |
| console during an upload | every answer still writes `0xA5 + 8 bytes` to the console (`proto.c:313-314`, unmuted) | plus `[RX]`/`[DISP]`/`[TX]`/`[DIAG]` | the console is already a mixed binary/text stream during an upload |
| muting rule | `UART_Debug`, `UART_DebugNum`, `UART_DebugHex` return immediately while `PROTO_IsBusy()` (`uart.c:88-89`, `112-115`, `139-142`); `PROTO_IsBusy()` = `STORE_Busy() \|\| s_pendOn` (`proto.c:2179-2181`) — true for the whole transfer | DIAG builds are **exempt** (`uart.c:90-93`) | `UART_SendStr`/`UART_Send`/`UART_SendByte` are **not** muted |

Consequence: in the production image a console key pressed **during** an upload prints nothing (by design);
pressed **before/after** it prints normally. The DIAG image prints at any time, but also prints per frame.

## 11.3 The safest way to expose the counters without per-frame printing

### R1 (recommended for the node) — one console key, one snapshot line, on demand

- **What**: a new branch in the console chain of `proto_byte()` (`proto.c:1522-1963`), printing one line:
  `txnom=… fovr=… ldata=… lctl=… over=… txwmax=… irq=… polldrn=…` — the five values from
  `ICAN_RingStats(&ld,&lc,&ow,&fo,&tn)`, the max wait from `ICAN_TxWaitMax()`, and the two "seen" booleans from
  `ICAN_RxIrqSeen()` / `ICAN_RxByPollSeen()` (optionally `initfault=`).
- **Key**: free console letters in the production image are **`D E I M P`** (taken: `U L T S N A F R Z Q B J K O
  C G H V`, plus `W X Y` in DIAG builds only — verify in the chain at `proto.c:1529-1961`). Avoid `D` and `P`
  (dongle `D` diagnostic / doctor `P`-style confusion); `I` or `M` are free.
- **Cost**: only when the key is pressed — one line of ~70 chars ≈ **0.76 ms** of blocking `UART_SendByte`
  (`uart.c:57-61`) inside the main loop, once per press. No ISR code, no bus traffic, no register read, **no new
  RAM**; flash grows by the getters that are currently GC'd (`.text.ICAN_RingStats` 0x54 + `ICAN_TxWaitMax` 0xC +
  `ican_ring_lost_data/control/overwrote` 3 × 0x6 = **0x78 B**, map 492-495 / 534-539) plus the few lines of
  the handler.
- **Print path**: `UART_Debug`-family, exactly like `Q`. In production that means: the snapshot is readable
  **when no upload is open** (press before and after; all counters are cumulative → `after − before` is the run's
  number). In a DIAG build the same key prints during an upload too (DIAG is exempt from the mute) — still one
  line per press, never per frame.
- If a mid-upload reading is ever required in a production build, the only two variants are: (i) print with
  `UART_SendStr` (bypasses the mute — deliberately breaks the "never talk over an upload" rule for this one
  user-requested line), or (ii) latch a "snapshot pending" flag and print it from the main loop when
  `PROTO_IsBusy()` is false again. Both are larger than (i) and both are later decisions, not this turn.
- **What it cannot show without new code**: `txok`/`txfail` (DIAG-only variables) and `[TX] DROP` per event.
  `txnom` + `txwmax` already answer "did it drop, and was the wait bound reached".

### R2 (for the BEL question, host-only, no firmware change) — read the dongle's own `Y` counters

`lcd-can-v36-upload.js:243` asks the dongle `['V', 'P', 'D', 'F']` at open (`:232`) and at close (`:651`, both
`--raw` only). The v1015 dongle already implements **`Y`** (bare `Y`, no argument):
`Y<raw 0|1>,<txOk>,<txFail>,<txTmo>,<cmdBefore>,<cmdAfter>` (`slcan.c:886-906`). Adding `'Y'` to that list is a
one-line host change: zero bus traffic, two lines per run, tolerated by `parseSlcan` (`uid-core.js:152-153`
returns `null` → the reader keeps it in `dongleLines`, `lcd-can-v36-upload.js:175`, printed by `dongleReport`
`:244`). `Y` has no `s_open` guard, so it answers even before `O`.

### R3 (if mid-upload node counters are really needed) — a "quiet DIAG" build variant

Keep the `DIAG_TRACE` counters and the R1 key, compile out the per-frame `[RX]`/`[DISP]`/`[TX]` records
(i.e. a build flag that suppresses `diag_push()`/`ICAN_DiagDump()` printing). Still a build change; the
audit's §9.2 already names it as the smallest honest tool for a full-size upload.

### Rejected

- **Counters on the bus** (IDENT spare bytes `ident[6]`/`ident[7]`, a new opcode, or the doctor `0x7E0`
  payload): changes a host-facing contract, 8 bytes cannot carry the counters, and every answer would carry
  them — per-answer cost for every uploader that parses IDENT.
- **Writing counters to NAND/CFG**: flash wear, no need (they are already in RAM).
- **Making the per-frame `[DIAG]` prints the normal route**: that is the measured problem (≈ 1.2–1.4 ms/frame
  plus `[DIAG]` batches).

## 11.4 Dongle BEL events — TBS timeout vs TCS failure

### What a BEL looks like on the wire

`out_bel()` writes `\r` + `\a` (`slcan.c:154`) and is used by every refusal path of the raw single-shot
transmitter (`twai_tx_raw_sync()` `slcan.c:297-379`, `transmit_from_command()` `slcan.c:415-417`):

| path | when | counter |
|---|---|---|
| `!s_open` | bus not opened (`C`/`O` not done) | none |
| pre-write wait | the transmit buffer was **not free** (TBS = 0) within 20 ms before the frame is written; `twai_clear_transmit_queue()` then BEL | `++s_txTmo` (`slcan.c:322-326`) |
| post-write wait | after `command_reg = 0x03` (TR + AT) the frame *started* (`TBS` went 0) and ended with **TCS = 0** (not acknowledged, single-shot), **or** it did not free within 20 ms | `++s_txFail` when `busy == true` (`slcan.c:373-376`) |
| post-write wait | the frame **never started** within 20 ms (`busy == false` at the deadline) | `++s_txTmo` (`slcan.c:374`) |

So **per event on the wire the two classes are indistinguishable**: the same `\r\a` bytes come out in every
case. The host sees one thing — `parseSlcan()` returns `{type:'bel'}` for a line that is only `\u0007`
(`uid-core.js:150`) and the uploader prints `RX BEL at <ms> - the dongle REFUSED a transmit (…)`
(`lcd-can-v36-upload.js:183`); the comment there (`:179-181`) still describes the legacy `twai_transmit()` path
(`Y0`), not the default raw path.

### What the dongle's own counters say (aggregate — yes, distinguishable)

Bare `Y` (no argument) is implemented in v1015 (`slcan.c:886-906`) and returns

```
Y<raw 0|1>,<s_txOk>,<s_txFail>,<s_txTmo>,<cmdBefore hex8>,<cmdAfter hex8>\r
```

- `s_txOk` (`slcan.c:105`, incremented `:377`) — the controller confirmed **TCS = transmitted and ACKed**.
- `s_txFail` (`:106`, incremented `:374`) — the frame **started** and was not confirmed: the **TCS-failure**
  class (this includes "started but the buffer did not free within 20 ms").
- `s_txTmo` (`:107`, incremented `:324` and `:374`) — the **TBS-timeout** class: the transmit buffer was not
  free before the write within 20 ms, or the request never started within 20 ms.
- `cmdBefore` / `cmdAfter` — snapshots of the command register around the raw transmit (used by the earlier
  V1015 investigation: `DONGLE_V1015_RAW_TX_RACE_FIX_REPORT.md:156-159` read `Y1,6,0,0,00,00`).

Every `false` return of `twai_tx_raw_sync()` produces **exactly one** BEL (`slcan.c:416-417`), so over any
interval:

```
BELs(read) = ΔtxFail + ΔtxTmo        (ΔtxOk = frames that left and were ACKed)
```

The run's `Y` delta therefore classifies the BELs of that interval into "TBS timeout / never started"
(`ΔtxTmo`) and "started, not acknowledged" (`ΔtxFail`).

### What the existing logs have

- The uploader **never sends `Y`**: `dongleReport()` asks `V`, `P`, `D`, `F` only (`lcd-can-v36-upload.js:243`),
  and only with `--raw` (open `:232`, close `:651`). So the last upload's log has BEL counts but no `Y` line —
  the classification was available in the dongle and was not read.
- The uploader counts BELs per attempt (`bel`, `:157`, `:182`), prints a per-BEGIN delta (`:432`) and a final
  total in the RESULT line (`:650`). None of those carry a class.
- `s_txOk` / `s_txFail` / `s_txTmo` are plain statics, **never reset** (only initialised, `slcan.c:105-107`), so
  they survive `C`/`O` — a delta between an open read and a close read is the run's value (the same pattern the
  `P`/`D` comment at `lcd-can-v36-upload.js:237-238` uses).

### Per-event classification — only by timing, and only fast/slow

| observed gap (BEL time − the `t…` line it answers) | what it proves |
|---|---|
| sub-ms to a few ms (one frame time is 0.23–0.26 ms at 500 kbit/s, plus USB/TCP jitter) | the frame **started** and ended without TCS ⇒ **TCS failure** (`s_txFail`) |
| ≈ 20 ms or more | one of the two 20 ms waits expired (`slcan.c:322-326` pre-write, `:354` post-write) ⇒ **`s_txTmo`, or `s_txFail` in its "started but never freed" form** — timing alone does not split these two; the `Y` delta does |

With `--raw` the host prints both the `TX <ms>` line (`:198`) and the `RX BEL at <ms>` line (`:183`), so the gap
is recoverable from a raw log. Caveat: the host writes a whole 12-frame burst ahead of the dongle, so a `TX`
timestamp is when the line was *written*, not when the dongle reached it; near a burst boundary the measured gap
can be shorter than the true wait. Use the `Y` delta as the authoritative split and the timing only as a hint
for which individual BEL was the slow one.

### About `P` (do not use it to classify raw-path frames)

`P` (`slcan.c:678-699`) returns link state, `TEC`, `REC` and the driver's `arb_lost`/`bus_err`/`tx_failed`/
`rx_missed`/`rx_overrun` counters. The error counters are the controller's; the others are the ESP-IDF TWAI
driver's software counters, maintained by the driver's interrupt handler. In raw mode the driver's transmit path
is bypassed and its RIE/TIE bits are masked around the raw transmit (`slcan.c:331-335`), so those driver
counters are not expected to witness raw-path frame failures — `Y` is the witness for that. (ESP-IDF sources
are not in this tree; the driver references used earlier are the ones quoted in
`DONGLE_V1015_RAW_TX_RACE_FIX_REPORT.md`.)

### Bottom line for the BEL question

- **Existing logs: no** — a BEL line does not say which class it was, and the one counter set that does (`Y`)
  was never queried by the uploader.
- **From the dongle's counters: yes, at run/interval level** — add `'Y'` to the host's self-report list (R2):
  `ΔtxTmo` = TBS-timeout / never-started BELs, `ΔtxFail` = started-but-not-ACKed BELs.
- **Per event: only fast-vs-slow from timestamps**; an exact per-event class would need the dongle to emit a
  different byte per path (a dongle change — out of scope here).

## 11.5 Addendum decision table

| question | answer |
|---|---|
| are the counters maintained in the production image? | yes — all "always-on" ones (RAM allocated, saturating or wrapping, cumulative); the getters are dropped by `--gc-sections` only because nothing calls them |
| is anything reset at runtime? | no (except the DIAG record-loss counter after printing); per-run values are `after − before` |
| can a console key print them with no per-frame cost? | yes — R1: one new branch in `proto_byte()`, one ~70-char line (~0.76 ms) per press, no new RAM, ~0x78 B of `.text` pulled back in |
| what is the catch? | in the production image `UART_Debug*` is muted while `PROTO_IsBusy()` — press before/after the upload (cumulative counters make that valid); DIAG builds are exempt |
| is any key already doing this? | no — `Q` has no CAN counters; `K` reads `ESR` only but blocks 2 s and re-programs the cell, so it is not a snapshot key |
| can BEL events be split TBS-timeout vs TCS-failure? | not per event from today's log; yes per interval via the dongle's `Y` counters (`ΔtxTmo` / `ΔtxFail`), which the host does not yet ask for (`['V','P','D','F']` → add `'Y'`) |
