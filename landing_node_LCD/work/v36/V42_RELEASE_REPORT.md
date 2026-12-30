# V4.2 — firmware release report: fewer answers per upload, and the CAN health counter key

| | |
|---|---|
| **Date** | 2026-12-15 |
| **Version** | `APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 2` (was 4.1) — IDENT `d3 = 0x02`, doctor `04 02`, banner `LCD node V4.2 alive` |
| **Basis** | `work/v36/CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md` — §7 (what reducing the reply rate buys), §Q6/§Q12 (the NAK storm), §11.3 R1 (the safest way to expose the counters) |
| **Source tree** | `firmware_4/app` (`proto.c`, `app.h`), `firmware_4/tests/session_data_model.js`, `firmware_4/VERSION.md`, `docs/lcd-node-protocol.md` |
| **Built** | `firmware_4/out/lcdnode-full-v4.2.bin` — 51 824 B, SHA-256 `19F2212AC0D87ACF4FF88F170B24E135E1322398D45ACFB985AF51DE9B93B860` (production, `ENABLE_MINI_USB=0`, `CAN_RATE_KBPS=500`) |
| **Not done** | nothing was flashed; no CAN/UART traffic; no host-tool change; no commit |

The audit of the transmit path left the firmware-side levers in the tree (§7, §Q6/§Q12 and §11.3 R1). This
release applies exactly those, and nothing else: the wire protocol (ids, opcodes, status bytes, payloads, rates,
NAND format) is untouched.

---

## 1. What the two reports said, and what was taken

| report finding | V4.2 action |
|---|---|
| §7: the periodic DATA progress ack (1 per 16 accepted frames) is 14 375 of the node's ~33 500 answers for the 1 380 044 B pack; reducing it to 1 per 64 removes 10 781 answers; the CAN uploader never waited on a progress ack | `proto.c`: `DATA_ACK_EVERY 64u` — the ack is sent every 64 accepted frames again |
| §Q6/§Q12: "a NAK storm (session dead: one NAK per DATA frame) — k can be 12 per burst, and then it matters" | `proto.c`: `DATA_NAK_EVERY 64u` + `data_nak_due()` — a permanently-refused DATA stream is answered once, then at most once per 64 refused frames (CAN only); the immediate failures stay immediate |
| §11.3 R1: the always-on counters (`s_txNoMailbox`, `s_fifoOverruns`, ring losses, `s_txWaitMax`) are maintained in every build but printed only in DIAG builds; the recommended exposure is one console key that prints one line | `proto.c`: console key `I` → one line, on demand, from `ICAN_RingStats()` + `ICAN_TxWaitMax()` + `ICAN_RxIrqSeen()`/`ICAN_RxByPollSeen()` |
| §11.3 R2/R3 (host-only `Y` poll; quiet-DIAG build) | not done here — host side, independent of this image; R3 is also no longer needed for the counters (the `I` key replaces it) |

---

## 2. The three changes in detail

### 2.1 `DATA_ACK_EVERY 64u` — progress ack every 64 accepted frames (`proto.c:271`, used at `:711`)

It was `if (s_dataCount >= 16)` (the constant was a literal). Now:

```c
/* proto.c:271 */
#define DATA_ACK_EVERY   64u

/* proto.c:708-715 (after STORE_Data succeeded) */
        s_seqExpect = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);
        s_dataNak   = 0;                    /* the stream is healthy - the next refusal is prompt */
        s_dataCount++;
        if (s_dataCount >= DATA_ACK_EVERY)
        {
            s_dataCount = 0;
            ack(0, s_seqExpect);
        }
```

Why 64 is the safe value, not an arbitrary one:

- **`tools/lcd-upload-uart.ps1` is written for 64**: it lays the object out in 576-byte blocks = 64 frames
  (`:300` "64 frames = 576 B per block, matching proto.c's ack every 64 data frames. WAITING FOR THAT ACK IS
  THE FLOW CONTROL") and calls `Receive-Ack` after every block (`:304-315`). With 64 the firmware emits exactly
  one ack per block again; with 16 it emitted four per block (harmless, but 4× the answers on the wire).
- **`tools/lcd-upload.js` is written for 64**: `:254` "the old loop waited for an ack every 4 frames; the
  firmware now acks every 64". It paces DATA by burst and never waits on a progress ack (`:247-272`).
- **`tools/lcd-can-v36-upload.js` (the V3.6 CAN uploader) never waits on a progress ack at all**: during DATA
  it only looks for status 1 (`NAK`) at burst boundaries (`:463-467`) and its `prime()` PING only waits for an
  IDENT. The progress ack carries `detail = (STORE_Uploaded()/6) & 0xFF` — a snapshot, not a flow-control
  token, for this host.
- The `detail == 0` wrap (detail 0 is also `ack(0,0)` of BEGIN/END) still happens every 256 accepted frames at
  any interval; the uploader's END verdict is the last status 0/1 frame after a 1 s quiet window
  (`lcd-can-v36-upload.js:486-505`), so the wrap is not a hazard for it.
- Boot/UART values: `s_dataCount` is reset everywhere the transfer state is reset (BEGIN, BEGIN2, END, ABORT,
  TARGET pre-emption, session expiry, STORE_Begin refusal) — unchanged.

Effect for the 1.38 MB pack: 14 375 progress acks → 3 593 (floor(230 008 / 64); the audit's §7 table rounded
that to 3 594).

### 2.2 `DATA_NAK_EVERY 64u` + `data_nak_due()` — one NAK per refused stream (`proto.c:272`, `:283-289`)

```c
/* proto.c:282-289 */
static uint8_t data_nak_due(void)
{
    uint8_t due = (uint8_t)(s_dataNak == 0u);

    if (++s_dataNak >= (uint8_t)DATA_NAK_EVERY)
        s_dataNak = 0u;
    return due;
}
```

The three **persistent** DATA refusals now ask it (CAN only — a serial frame keeps the old per-frame answer
because `!s_srcCan` short-circuits before the call):

| gate | where | before | now |
|---|---|---|---|
| `s_srcCan && !session_alive()` | `proto.c:571-579` | `ack(1, NAK_NO_SESSION)` per DATA frame | only when `data_nak_due()` — frame 1, 65, 129 … |
| `!xfer_owner_ok()` | `proto.c:585-592` | `ack(1, 7)` per DATA frame | `if (!s_srcCan \|\| data_nak_due()) ack(1, 7)` |
| `!STORE_Busy()` | `proto.c:638-646` | `ack(1, 7)` per DATA frame | `if (!s_srcCan \|\| data_nak_due()) ack(1, 7)` |

What is **not** rate-limited, deliberately:

- `STORE_Begin()` refusal (`ack(1, rc)`, `proto.c:634-635`) and `STORE_Data()` failure (`ack(1, rc)`,
  `proto.c:699-702`) — these are the frames that *cause* the condition; the host must get the reason at once;
- the gap NAK `ack(1, 9)` (`proto.c:671-672`) — the resumable sender needs it at once;
- the duplicate ack `ack(0, want)` (`proto.c:682`);
- every opcode other than DATA (BEGIN/BEGIN2 answer NAK 10/7 per frame as before — one frame each);
- the UART/Mini-USB carriers, in every one of the three gates.

The refusal count is reset where the transfer state is reset (`s_dataNak = 0` beside every `s_dataCount = 0`):
session expiry `:319`, BEGIN `:547`, STORE_Begin refusal `:631`, BEGIN2 `:744`, END `:813`, ABORT `:953`,
TARGET pre-emption `:1074`, and on every accepted DATA frame `:709`. So the **first** refused frame of any new
object or new failure is always answered immediately; a 12-frame burst against a dead session produces 1 NAK
instead of 12 (and frame 65 would be answered if the host were still streaming).

Host compatibility: `lcd-can-v36-upload.js` aborts an object on the **first** status-1 frame it sees at a burst
boundary (`:465-467`), so the first NAK is all it needs; `lcd-upload-uart.ps1` keeps its per-frame answers.

### 2.3 Console key `I` — the CAN health counters, one line on demand (`proto.c:1732-1773`)

A new branch in `proto_byte()`'s console chain, between `Q` and `B`. The free letters in this tree were
`D E I M P` (taken: `U L T S N A F R Z Q B J K O C G H V`; `W X Y` only in DIAG builds); `I` was chosen.
The key prints **one line** and nothing per frame:

```
can: txnom=0 fovr=0 ldata=0 lctl=0 over=0 txwmax=37 irq=1 polldrn=0
```

| token | source | meaning |
|---|---|---|
| `txnom` | `ICAN_RingStats()` → `s_txNoMailbox` | answers `ICAN_Send()` could not queue (all 3 bxCAN mailboxes busy) — the audit's L1 loss |
| `fovr` | `ICAN_RingStats()` → `s_fifoOverruns` | FIFO0 overrun events seen (a frame lost in hardware) |
| `ldata` | `ICAN_RingStats()` → `lostData` | bulk DATA frames the 31-slot ring refused |
| `lctl` | `ICAN_RingStats()` → `lostControl` | session-control frames the ring refused (must stay 0) |
| `over` | `ICAN_RingStats()` → `overwrote` | frames replaced in a full ring (control/other policy) |
| `txwmax` | `ICAN_TxWaitMax()` → `s_txWaitMax` | longest mailbox wait ever seen, in poll iterations (720 = one worst-case frame at 500 kbit/s = 0.23–0.26 ms) — this getter had **no caller at all** in V4.1 |
| `irq`, `polldrn` | `ICAN_RxIrqSeen()`, `ICAN_RxByPollSeen()` | 1 = the RX0 interrupt / the main-loop drain has carried at least one frame since boot (both had no caller either) |

Properties (the audit's §11.3 R1 criteria):

- **no per-frame printing, no ISR work, no bus traffic, no new RAM** — the five counters are the always-on ones
  of `ican.c:48-53` and `ican_ring.h:83-86` (already maintained in every build); the key only *reads* them.
- **Flash cost**: the getters that `--gc-sections` used to drop come back (`.text.ICAN_RingStats` 0x54,
  `ICAN_TxWaitMax` 0xC, `ICAN_RxIrqSeen` 0x14, `ICAN_RxByPollSeen` 0x14, `ican_ring_lost_data/control/overwrote`
  3 × 0x6), plus the `I` branch and its eight short strings. Total binary delta vs V4.1: **+476 B of FLASH,
  +0 B of RAM** (see §4).
- **Print path = `UART_Debug*`, exactly like `Q`**: in a production build the console is muted while an upload is
  open (`uart.c:88-89`, `PROTO_IsBusy()`), so press `I` **before and after** a run; the counters are cumulative
  since reset, so the difference is the run's number. In a DIAG build the console is not muted and `I` answers
  at any time (still one line per press).
- One press costs one ~70-character line ≈ **0.76 ms** of polled UART inside the main loop — the same order as
  `Q`, and nothing like the per-frame `[RX]`/`[DISP]` records (≈ 1.2–1.4 ms *per received DATA frame*) that
  make a DIAG build unusable for a full-size upload.

---

## 3. What V4.2 does not change

- **No wire change**: no CAN id, opcode, status byte, payload layout, rate or NAND format moved. IDENT stays
  `[1, minor, 3, masks, maps, mode, 0, 0]` with `minor = 2`; the doctor's `0x7E0` answer is untouched; all NAK
  codes and their meanings are unchanged.
- **The DATA sequence rules** (want-based gap gate, duplicate test, resync for legacy senders), the session
  state machine and `SESSION_MS 5000`, the STORE/NAND flow (`STORE_Tick`, incremental erase) are untouched.
- **`ican.c` is not edited in this release**: the transmit path, FIFO0 snapshot drain (V4.1), `ICAN_DiagHoldOff`
  (DIAG-only) and the ring policy are exactly V4.1.
- **The host tools are not edited** (the audit's R2 — reading the dongle's `Y` counters — and the server's
  `--burst/--gap` forwarding are host work, still open).
- Nothing was flashed; no CAN or UART frame was sent; no commit.

---

## 4. Builds and artefacts

```
& firmware_4\app\build.ps1 -Define @('CAN_RATE_KBPS=500')     # production, bench rate (this release)
& firmware_4\app\build.ps1                                   # 100 kbit/s variant, not built here
```

| artefact | bytes | SHA-256 |
|---|---:|---|
| `firmware_4\out\lcdnode-full-v4.2.bin` (merged, boot + app, 500 kbit/s) | 51 824 | `19F2212AC0D87ACF4FF88F170B24E135E1322398D45ACFB985AF51DE9B93B860` |
| `firmware_4\out\lcdnode-full-v4.2.hex` | 127 581 | `4AA73B4C23200E15659B7791C529C8C7EC2DC928C6095EBBB3703C11A1B2EA7B` |
| `firmware_4\app\out\lcdnode.bin` (app only) | 43 632 | `17A4577D4C8315A98BC40B20190F9D638BC31C86A4A4DE5E9F2402F3271B9CB3` |
| `firmware_4\app\out\lcdnode.elf` | 566 956 | `8B91846F8EC276D1EB891A1F39739C272FC1AE15E4A3E9385119ECBF5461FD25` |
| `firmware_4\app\out\lcdnode.hex` | 122 805 | `DAA4201ADC95116CE2D26FACDE00679A60532963CB788AA460A56BAE51BC71A4` |

Build log saved as `firmware_4\out\build-v42-prod.txt` (copy of `build.txt`). From it:

```
defines: CAN_RATE_KBPS=500
defines: ENABLE_MINI_USB=0 (production default - Mini-USB off)
Memory region         Used Size  Region Size  %age Used
           FLASH:       43632 B        55 KB     77.47%
             RAM:       13328 B        20 KB     65.08%
--- mini-usb guard ok: no USB/MSC/DISK symbol in the image, USB_LP_CAN1_RX0_IRQHandler + fifo_drain present ---
--- built: hex 122805 B, bin 43632 B ---
--- image v4.2: ...\firmware_4\out\lcdnode-full-v4.2.bin  51824 B ---
```

- **Rebuilt a second time: byte-identical** (`lcdnode.elf`, `lcdnode.bin`, `lcdnode-full-v4.2.bin` same SHA-256).
- Delta vs V4.1 (`lcdnode-full-v4.1.bin` 51 348 B, `88B56997…388969`, FLASH 43 156 B, RAM 13 328 B):
  **FLASH +476 B, RAM +0 B**. `lcdnode-full-v4.1.bin/.hex` stay where they were.
- `lcdnode-full-v4.2-diag*` was not built: the `I` key makes a DIAG image unnecessary for the counters.

---

## 5. Verification evidence

**Build-time guards** (from the build log): no compile error; the Mini-USB guard passed (no USB/MSC/DISK symbol
in the map, `USB_LP_CAN1_RX0_IRQHandler` and `fifo_drain` present).

**Image content** (app bin, ASCII): strings `can: txnom=`, ` fovr=`, ` ldata=`, ` lctl=`, ` over=`, ` txwmax=`,
` polldrn=` are all present; the version is built from the macros at runtime, so it was checked in the
disassembly instead:

- banner (`main`): `movs r0,#4; bl UART_DebugNum` then `movs r0,#2; bl UART_DebugNum` → "LCD node V4.2 alive";
- OP_PING (`handle_frame` @ `0x080079b0` + `0x2e`): `movw r3,#0x0201; strh r3,[sp]` → IDENT `d0=0x01`,
  `d1=0x02` (model, minor 2);
- the CAN DATA session gate compiles to `bl session_alive; cbnz ok; bl data_nak_due; cmp r0,#0; bne` → the
  rate-limited `ack(1,10)` path; `data_nak_due()` itself @ `0x080077fc`: `ldrb; adds #1; uxtb; cmp #64;
  it cs; movcs #0; ... clz/lsrs #5` (= old value was 0 → due; then increment and wrap at 64).

**Map** (`firmware_4/app/out/lcdnode.map`): the four getters now have real addresses where V4.1 had them at
`0x00000000` (GC'd): `ICAN_RingStats` `0x08009430`, `ICAN_TxWaitMax` `0x08009484`, `ICAN_RxIrqSeen`
`0x080093d4`, `ICAN_RxByPollSeen` `0x080093e8`, `ican_ring_lost_data` `0x080099b8`,
`ican_ring_lost_control` `0x080099be`, `ican_ring_overwrote` `0x080099c4`; `data_nak_due` present; the
counters keep their `.bss` slots (`s_dataNak`, `s_txNoMailbox`, `s_fifoOverruns`, `s_txWaitMax`, `s_irqCount`,
`s_pollDrained`, `s_ring` @ `0x20002620`).

**Tests**

| run | result |
|---|---|
| `firmware_4\tests\run-tests.ps1` | the 3 C tests **not run** (no host C compiler on this machine, reported as SKIP); all 6 JavaScript mirrors pass: ring 33, session 40, expiry 86, prep 58, tx_budget 40, holdoff 110 checks — **0 failures** |
| `node firmware_4\tests\session_data_model.js` | **150 checks, 0 failures** — includes the replaced 63/64/128-frame progress-ack test and 4 new blocks: dead session → 1 NAK 10 per 64 refused frames (65th answered again); closed store → 1 NAK 7 per stream after the immediate NAK 5; BEGIN resets the count; UART keeps 10 answers in 10 refused frames |

**Not verified** (needs the bench, and that is the operator's step): the runtime line printed by `I` on a
board, the absence of the 12-NAK storm on a dead session, and the slower progress-ack cadence against
`lcd-can-v36-upload.js` (the model covers the logic, not the wire).

---

## 6. Using the new key on the bench

The node console (USART1, 921 600 8N1; `tools\lcd-serial-bridge.ps1` or any terminal with DTR asserted):

```
before the run:   I     ->  can: txnom=0 fovr=0 ldata=0 lctl=0 over=0 txwmax=37 irq=1 polldrn=0
... upload ...
after the run:    I     ->  can: txnom=0 fovr=0 ldata=0 lctl=0 over=0 txwmax=402 irq=1 polldrn=0
```

`after − before` is the run's number. Reading it:

| observation | meaning |
|---|---|
| `txnom` stays 0 and `txwmax` < 720 | no answer of this run was refused a transmit mailbox; the mailbox wait never reached one worst-case frame |
| `txnom` > 0 | answers were dropped for lack of a mailbox (audit L1) — the host will have seen silence, not a NAK |
| `txwmax` ≈ 720 (or higher) | the wait bound *was* reached, i.e. `ican_tx()` spun for the full budget — answers were delayed and dropped |
| `fovr` > 0 | a frame was lost in hardware (FIFO0 overrun) — `ldata`/`lctl` will usually be 0 then |
| `ldata` > 0 | the 31-slot ring refused bulk DATA (main loop too slow at that moment) |
| `lctl` > 0 | a session-control frame was refused — a fault in its own right |
| `irq` = 0 after traffic, `polldrn` = 1 | the RX interrupt is not running, the polled drain is carrying the traffic (worth reporting) |

Two cautions:

- In a **production** build the console is muted while `PROTO_IsBusy()` (`STORE_Busy() || s_pendOn`) — an
  `I` typed *during* an upload prints nothing. Press it before and after (the counters are cumulative).
- The counters are 16-bit and saturate at 0xFFFF (`ldata/lctl/over`, `txnom`, `fovr`), `txwmax` is clamped to
  0xFFFF; `s_irqCount`/`s_pollDrained` are booleans through their getters, so they do not matter.

`K` is **not** a substitute: it reads `ESR` only, then blocks 2 s, cycles SILM/LBKM and transmits a frame on the
pair. Keep `K` for "is the transceiver alive", use `I` for "what happened to the answers".

---

## 7. Expected effect on the next 1.38 MB upload (1 380 044 B, 230 008 DATA frames)

| quantity | V4.1 | V4.2 |
|---|---:|---:|
| progress acks (1 per N accepted DATA) | 14 375 (1/16) | **3 593 (1/64)** |
| IDENT answers (host `prime()` every 12 frames, unchanged) | 19 168 | 19 168 |
| NAKs on a dead session (per 12-frame burst) | 12 | **1** (then 1 per 64 refused frames) |
| total node answers, healthy run | 33 543 | **22 761 (−32 %)** |
| answers inside a 12-frame burst, healthy | ≈ 0.75 progress + 1 IDENT | ≈ 0.19 progress + 1 IDENT |
| answer frames as a share of the bus | ≈ 13.5 % | ≈ 9 % |

Not changed by V4.2: the `0x2A1`/`0x2A0` arbitration relation, NART one-shot transmit, the 98 µs console echo
per answer, the host's 12-frame burst / 31 ms cycle (≈ 594 s for the pack), and the fact that a lost answer is
not retried by the firmware. The 19 168 IDENT answers are the largest remaining source and are the *host's*
half of the audit (prime PING every 12 frames → §7 row 2: `prime` every 48 would cut them to 4 792).

---

## 8. Open items (not this release)

1. **Host side**: forward `--burst`/`--gap` from the server; raise the `prime()` interval (12 → 48) as in the
   audit §7; add `Y` to `dongleReport()` (`['V','P','D','F','Y']`) so the dongle's `txOk/txFail/txTmo` split a
   BEL into TBS-timeout vs TCS-failure (addendum §11.4). All host-only.
2. **Bench**: flash `lcdnode-full-v4.2.bin` (500 kbit/s image) and run `0 · detect` → `2 · send the pack`;
   read `I` before and after; confirm the run completes and record the deltas.
3. **Not covered by any test here**: the three C test programs (no host compiler); QEMU was not attempted.
4. **VERSION.md**: V4.1 has no section of its own (the V4.1 note is in `app.h`; its report is
   `work/v36/FIFO0_SNAPSHOT_DRAIN_FIX_REPORT.md`). V4.2's section says so rather than inventing one.
5. **GUI compatibility**: checked separately — `work/v36/V42_GUI_COMPATIBILITY_CHECK.md` (verdict: compatible,
   no host change needed; four cosmetic stale texts listed there).




