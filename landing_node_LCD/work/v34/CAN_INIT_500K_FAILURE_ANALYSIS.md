# V3.4 CAN 500 kbit/s Initialisation Failure — Source Analysis

**Scope: source investigation only.** No firmware source was modified, nothing was rebuilt or flashed, no CAN
frame was transmitted, no bitrate was changed, no GUI/host tool touched. The single "new" artefact is this
report; the object-code inspection below reads the object that is *already on disk* from the flash that was
authorised earlier.

**Question:** why does the V3.4 DIAG 500 k build print
`can: FAILED to enter init mode after 20 ms` … `still in init mode after 200 ms - RX stuck dominant` …
`can: NOT READY (init step 2)`, while the same node answers 19/20 PINGs when the dongle is set to 100 kbit/s?

**Short answer:** the check that fails is **not an electrical measurement and not a GPIO read** — it is the
bxCAN handshake bit `MSR.INAK`, which the cell only clears after counting **11 consecutive recessive bits on
CAN_RX**. Nothing in the 500 k build changes that path (proved below from the object code); what differs is
whether the **pair is idle while `ICAN_Init()` runs**. A peer that is retransmitting unacknowledged frames
holds the pair dominant with recessive gaps shorter than 11 bit times, so the cell can never leave
initialisation — and the 500 k build is the one that *asks* for 500 k afterwards, which is why the pairing of
symptoms looks rate-specific when it is really bus-state-specific.

---

## 1. The complete `ICAN_Init()` call sequence

All references are `firmware_3/app/ican.c` unless stated.

| # | line | action | notes |
|---|---|---|---|
| 1 | 274-275 | `s_initFault = 0`, `ican_ring_init()` | pure software |
| 2 | 278 | `RCC->APB2ENR |= AFIOEN | IOPBEN` | GPIOB + AFIO clocks |
| 3 | 279 | `RCC->APB1ENR |= CAN1EN` | **CAN1 clock; no read-back, no delay** |
| 4 | 281-283 | `GPIOB->CRH`: PB8 = `0x8` (input, pull-up/pull-down), PB9 = `0xB` (AF push-pull 50 MHz) | nibbles 0 and 1 replaced, the rest preserved |
| 5 | 290 | `GPIOB->BSRR = 1<<8` → ODR8 = 1 | selects the **pull-UP** (0x8 alone is pull *up/down*) |
| 6 | 291 | `AFIO->MAPR = (MAPR & ~0x6000) | 0x4000` | CAN1 remap → PB8/PB9 |
| 7 | **294** | `if (!ican_enter_init())` → **first failure point** | sets `MCR.INRQ`, waits ≤ 20 ms for `MSR.INAK` |
| 8 | 301-304 | on failure: prints, `s_initFault = 1`, **no early return** (V3.3 "NO EARLY RETURN" note, 305-312) | |
| 9 | 320 | `CAN1->MCR = INRQ | ABOM` | second request for init mode |
| 10 | 321-324 | `CAN1->BTR = 0x00160023` — SJW 1 tq, TS2 2 tq, TS1 7 tq, `CAN_BAUD_PRESCALER-1` = 35 → **100 kbit/s** | always 100 k at this point, in *both* builds |
| 11 | 327-334 | filter 0: mask mode, 32-bit, mask 0 = accept all | |
| 12 | 336-338 | `IER |= FMPIE0`, `NVIC_EnableIRQ(USB_LP_CAN1_RX0_IRQn)`, priority 1 | |
| 13 | **340** | `if (!ican_leave_init())` → **second failure point** | clears `INRQ`, waits ≤ 200 ms for `INAK` to clear |
| 14 | 349-352 | on failure: `"… RX stuck dominant (pair shorted, transceiver unpowered or absent)"`, **`return 2`** | |
| 15 | 360-386 | `#if defined(CAN_RATE_KBPS) && (CAN_RATE_KBPS != 100)` … `ICAN_SetRate(CAN_RATE_KBPS)` at **369** | reached **only if step 13 succeeded** |

Call site: `main.c:379` `uint8_t can = ICAN_Init();` — after `LCD_Init()` (stage 4), NAND/store,
`DISK_Init()` and `PROTO_Init()`, i.e. **≈ 7.2 s after reset** (the boot log timestamps stage 4 at 4 447 ms
and the CAN line follows the disk lines).

### Sequence diagram

```
reset
  │  (PB8, PB9 in reset state = input floating, transceiver always enabled)
  ├─ LCD_Init()            masks PB8/PB9 out of its GPIOB->CRH write (lcd.c:117-118)
  ├─ NAND / STORE / DISK_Init()
  ├─ PROTO_Init()
  └─ ICAN_Init()                                             ... t ≈ 7.2 s
       ├─ RCC: AFIOEN|IOPBEN, then CAN1EN          (no read-back barrier)
       ├─ GPIOB->CRH: PB8 in-pull, PB9 AF-PP
       ├─ GPIOB->BSRR: ODR8=1  → pull-up
       ├─ AFIO->MAPR: CAN1 remap → PB8/PB9
       ├─ enter_init():  MCR.INRQ=1 ──wait ≤20 ms──► MSR.INAK=1 ?   [FAIL #1]
       │                  (on fail: log, fault=1, CARRY ON)
       ├─ MCR = INRQ|ABOM
       ├─ BTR = 100 kbit/s   (always, in both builds)
       ├─ filters, IER, NVIC
       ├─ leave_init(): MCR.INRQ=0 ──wait ≤200 ms──► MSR.INAK=0 ?
       │                  bxCAN clears INAK only after 11 consecutive RECESSIVE bits on RX
       │                  (on fail: "RX stuck dominant", RETURN 2)   [FAIL #2]
       └─ SetRate(500):  enter → BTR=500 k → leave        [only if FAIL #2 did not happen]
```

**On FAIL #2 the function returns 2, so `ICAN_SetRate()` is never reached and the cell stays at whatever
timing it had — the 100 kbit/s written at step 10.** That is exactly the state the bench shows: no 500 k

---

## 2. The RX-dominant test: what it actually reads

There is **no electrical measurement** and **no GPIO read** in the failing check. Two bounded polls decide it:

```c
static uint8_t ican_wait_inak(uint16_t ms)       /* ican.c:207 */
{
    uint32_t t0 = msTimer;
    while (!(CAN1->MSR & CAN_MSR_INAK))          /* line 210 */
        if ((uint16_t)(msTimer - t0) > ms) return 0;
    return 1;
}

static uint8_t ican_wait_noinak(uint16_t ms)     /* ican.c:218 */
{
    uint32_t t0 = msTimer;
    while (CAN1->MSR & CAN_MSR_INAK)             /* line 221 */
        if ((uint16_t)(msTimer - t0) > ms) return 0;
    return 1;
}
```

* **`enter_init()` (244-253)** sets `MCR.INRQ` and waits ≤ **`ICAN_INAK_MS` = 20 ms** (`ican.c:201`) for
  `MSR.INAK` to **set**.
* **`leave_init()` (255-264)** clears `MCR.INRQ` and waits ≤ **`ICAN_NOINAK_MS` = 200 ms** (`ican.c:204`) for
  `INAK` to **clear**.

The only signal involved is **`MSR.INAK`**. Everything the message claims about "RX stuck dominant" is an
*inference* the firmware draws from that bit — an inference encoded in the comment at `ican.c:229-241`:

> bxCAN enters initialisation only after counting 11 recessive bits, and leaves it only after 11 recessive
> bits again; with RX held dominant … INAK never changes.

Per RM0008 the *leaving* half of that is precise and is the important one: the cell leaves initialisation
mode only after **11 consecutive recessive bits** have been observed on CAN_RX. At 500 kbit/s a bit is 2 µs,
so the cell needs a **22 µs continuous idle window**; at 100 kbit/s it needs **110 µs**.

There *is* a real GPIO read of PB8 in the firmware, but it is a **separate console diagnostic**, not part of
init: `proto.c:1725` and `proto.c:1738` read `(GPIOB->IDR >> 8) & 1`, and `proto.c:1747-1751` print
`can rx : PB8=<0|1> edges in 2 s=<n> frames received=<n>`. That is the `K` command output. It is the right
instrument to separate electrical from software (see §9), and it is **not** what produced the boot message.

## 3. When PB8 is configured, and when the remap lands

| event | where | PB8 state | PB9 state |
|---|---|---|---|
| reset | hardware | input floating | input floating |
| `LCD_Init()` | `lcd.c:117-118` — `CRH = (CRH & ~0xFFFFFF00) | 0x33333300` | **untouched** (mask keeps nibbles 0,1) | **untouched** |
| after `LCD_Init()` … until `ICAN_Init()` | ≈ 7 s of boot | input floating | input floating |
| `ICAN_Init()` entry | `ican.c:278-279` | clocks on | clocks on |
| `ican.c:281-283` | `CRH` nibble 0 = `0x8` | input, pull **up/down** selected later | AF push-pull 50 MHz |
| `ican.c:290` | `BSRR` bit 8 | pull-**up** asserted (ODR8 = 1) | — |
| `ican.c:291` | `AFIO->MAPR` | — | **CAN1 remap applied here** |
| `ican.c:294` | `enter_init()` | first CAN1 register access | TX driven by CAN1 from here |

Two ordering facts matter and are confirmed in the disassembly (§8):

1. **PB9 is switched to AF push-pull *before* the CAN1 remap.** Between `0x30` (CRH) and `0x46` (MAPR) the
   pin is in alternate-function mode driven by the *default* (non-remapped) peripheral function, not by
   CAN1. That window is 6 instructions — a few hundred nanoseconds — and it is closed long before
   `enter_init()` at `0x48`.
2. **The CAN1 clock is enabled only 8 instructions before the first CAN1 register write**, with no read-back
   of `RCC->APB1ENR` in between (`0x1e` → `0x48`).

## 4. GPIO and transceiver configuration table

| signal | pin | register write | value | meaning |
|---|---|---|---|---|
| CAN_RX | PB8 | `GPIOB->CRH[3:0]` (`ican.c:282`) | `0x8` | input, pull-up **or** pull-down |
| CAN_RX pull sense | PB8 | `GPIOB->BSRR` (`ican.c:290`) | bit 8 set | ODR8 = 1 → **pull-UP** (~40 kΩ) |
| CAN_TX | PB9 | `GPIOB->CRH[7:4]` (`ican.c:283`) | `0xB` | AF push-pull, 50 MHz |
| CAN1 mapping | PB8/PB9 | `AFIO->MAPR` (`ican.c:291`) | bits 14:13 = `0b10` (0x4000) | CAN1 remap (not CAN2, no SWJ change) |
| CAN1 clock | — | `RCC->APB1ENR` (`ican.c:279`) | bit 25 | CAN1EN |
| AFIO/GPIOB clocks | — | `RCC->APB2ENR` (`ican.c:278`) | bits 0, 3 | AFIOEN, IOPBEN |
| **transceiver enable / standby / shutdown** | **none** | **no code exists** | — | see below |

## 5. Transceiver control pins — there are none

`board.h` defines only `CAN_BAUD_PRESCALER` for the CAN section (`board.h:121-122`); there is no
`CAN_STB`, `CAN_EN`, `CAN_S`, `CAN_RS` or `CAN_nRESET` macro anywhere in `firmware_3/app/*.h`, and no source
file in `firmware_3/app/*.c` references a transceiver control pin (`PCA82|82C251|STB|STBY|standby|U7` hits are
comments only: `ican.c:193, 232, 287-288, 350, 714`). The netlist identifies the part as **PCA82C251**
(`docs/hw/netlist-Display.txt:340`, `U7 SCHLib:PCA82C251`), a 2-wire high-speed transceiver with **no standby
or enable input** — it is active whenever powered.

Consequences:

* the firmware has **nothing to enable**, so the RX-dominant check necessarily runs with the transceiver
  already active — question 6 of the brief is answered: *after* (in the sense that it is never disabled);
* a "transceiver unpowered" fault is not something firmware can detect except through PB8/RXD being wrong,
  which is precisely why the pull-up at `ican.c:290` matters (comment 285-289: with U7 unpowered the pin
  "sat low and looked like a permanent dominant" before that write existed);
* the firmware cannot *reset* the transceiver either, so a latched dominant state on the pair outlives a
  firmware reboot and only a power cycle clears it — consistent with the node needing a power cycle on the
  bench today.

capability, but a working 100 k node.

---

## 6. Where the check sits relative to transceiver enable

The brief asks whether the RX-dominant check runs before or after transceiver enable. The answer is
**neither**: there is no enable to sequence against (§5). The transceiver is active from power-up, so
`ICAN_Init()`'s checks always run against a **live** transceiver whose RXD reflects the pair. The only
"enable" in the sequence is the *digital* one — `RCC->APB1ENR.CAN1EN` (`ican.c:279`) — and the check runs
8 instructions after it (§8).

## 7. The failure path, step by step

| aspect | state after FAIL #2 (`ican.c:340-352`, `return 2`) |
|---|---|
| **CAN1 peripheral** | `MSR.INAK` still **1** → the cell remains in **initialisation mode**. In init it neither acknowledges received frames nor drives the bus, so the node is electrically *silent* on the pair. |
| **BTR** | holds `0x00160023` = **100 kbit/s** (`ican.c:321-324`). `ICAN_SetRate(500)` is never executed. |
| **filters / IER / NVIC** | programmed (steps 11-12 ran *before* the leave attempt) and the RX interrupt is enabled — but nothing can arrive while the cell is in init. |
| **GPIO** | unchanged by the failure: PB8 = input pull-up with ODR8 = 1; PB9 = AF push-pull owned by CAN1. |
| **transceiver** | unchanged — active, no firmware control. |
| **`s_initFault`** | **2** (`ican.c:260`), reported by `ICAN_InitFault()` (268-271) and by the boot line "NOT READY (init step 2)" (`main.c:385`). |
| **retry at boot** | **none** — `ICAN_Init()` is called exactly once (`main.c:379`). |
| **what can reach `ICAN_SetRate()` later** | nothing. Its only live caller is the `CAN_RATE_KBPS` block (`ican.c:369`). The console `B` sweep calls `ICAN_SetBitrate()` per rate and **returns to 100 k** (`proto.c:1669`); `proto.c:1795` restores `CAN_BAUD_PRESCALER` (36); `ICAN_LoopbackTest()` (`ican.c:810`) cycles init but does not change the preload. |
| **so can 500 k ever be reached?** | only if **both** transitions succeed in the *same* boot. FAIL #1 alone is survivable (the code re-requests init at `ican.c:320` and may leave successfully), so the transition that actually blocks 500 k is **FAIL #2**. |

---

## 8. 100 kbit/s vs 500 kbit/s: preprocessor and object code

### 8.1 Source

The two builds differ in **one** place inside `ICAN_Init()` — the trailing block:

```c
#if defined(CAN_RATE_KBPS) && (CAN_RATE_KBPS != 100)     /* ican.c:360 */
    if (!ICAN_SetRate(CAN_RATE_KBPS))                     /* ican.c:369 */
    { s_initFault = 3; … CAN1->MCR &= ~CAN_MCR_INRQ; … return 3; }
    UART_Debug("can: pinned to "); …
#endif                                                    /* ican.c:386 */
```

Everything the failure messages come from — clock enables, GPIO/remap writes, `BTR`, filters, `enter_init()`,
`leave_init()` — is **identical in both builds**, and `BTR` is written for **100 kbit/s in both**
(`CAN_BAUD_PRESCALER` = 36, `board.h:122`). In a 100 k build the `#if` block is simply absent, so such a build
failing the same transitions reports FAIL #1/FAIL #2 and returns 2 in exactly the same way.

**Most important structural finding: no code path exists by which "compiled for 500 k" can make
`enter_init()` or `leave_init()` behave differently.** Both calls see the same registers, in the same order,
with the same timeouts, in both images.


### 8.2 Object code — the flashed 500 k build (`app/out/obj/ican.o`, 339 404 B)

Decoded from `arm-none-eabi-objdump -d`; addresses are function-relative.

| addr | instruction | meaning |
|---|---|---|
| `0x0e-0x1e` | `ldr r3,=0x40021000` … `orr #0x2000000; str [r3,#28]` | RCC: `APB2ENR \|= 9`, `APB1ENR \|= CAN1EN` |
| `0x20-0x30` | `ldr r2,=0x40010c00` … `bic #0xff; orr #0xb8; str [r2,#3076]` | `GPIOB->CRH` = PB8 `0x8`, PB9 `0xB` |
| `0x34-0x38` | `mov r3,#0x100; str [r2,#3088]` | `GPIOB->BSRR` bit 8 → pull-up |
| `0x3c-0x46` | `ldr [r2,#4]; bic #0x6000; orr #0x4000; str [r2,#4]` | `AFIO->MAPR` = CAN1 remap |
| **`0x48`** | `bl ican_enter_init` | **first CAN1 register access — 8 instructions (≈0.1 µs) after `CAN1EN`** |
| `0x4c-0x62` | `cbnz` + "FAILED to enter init…" + `s_initFault = 1` | FAIL #1 branch, **no return** |
| `0x64-0x6e` | `movs r3,#0x41; str [r4,#0]` | `MCR = INRQ\|ABOM` (`r4` = `0x40006400` = CAN1) |
| `0x70-0x72` | `str [r4,#0x1c]` with `0x00160023` | `BTR`: SJW 1 tq, TS2 2 tq, TS1 7 tq, **BRP 36 → 100 kbit/s** |
| `0x74-0xc0` | `FMR/FA1R/FS1R/FM1R/FR1/FR2` | accept-all filter |
| `0xc4-0xca` | `IER \|= 2` (`FMPIE0`) | RX interrupt unmasked |
| `0xcc-0xd2` | NVIC ISER `0x100000`; IP byte → priority 1 | IRQ 20 |
| **`0xd6`** | `bl ican_leave_init` | **FAIL #2 point** |
| `0xda-0xf0` | `cbnz` + `UART_DebugNum(#200)` + "RX stuck dominant" + **`movs r0,#2; pop`** | returns 2; `ICAN_SetRate` not reached |
| **`0xf2`** | `mov.w r0,#500; bl …` | `ICAN_SetRate(500)` — success path only |

Two facts the object code settles:

1. **The order is exactly as the source reads.** Volatile register writes cannot be reordered, and the dump
   confirms there is no hidden write between the clock enable and `enter_init`.
2. **`BTR` is the 100 k value even in the 500 k image**, so a 500 k build that fails the leave transition
   leaves a **100 k node** — exactly what the bench measured (19/20 PINGs when the dongle was set to S3).

The only remaining candidate for a build-dependent difference is therefore **timing/state at the instant of
the transition**, i.e. whether the pair is idle — not a preprocessor branch.

---

## 9. Can a 500 kbit/s dongle make the node's RX look dominant during init?

**Yes, and arithmetically so.** With auto-retransmit on (NART = 0 — `ican.c:318-319` says it is deliberately
left off, matching the vendor), a transmitter holding an unacknowledged frame retries indefinitely. Each
failed attempt is: frame → error frame (6 bits) → intermission (3 bits) → next attempt, so the **recessive
window between attempts is ≈ 9 bit times**.

bxCAN needs **11 consecutive recessive bits** to leave initialisation. 9 < 11, so while the peer keeps
retrying the cell **can never** leave init mode. The deadlock is self-sustaining:

* the node is in init → it does **not acknowledge**;
* the dongle gets no ACK → it keeps retransmitting;
* the pair never shows 11 idle bits → the node stays in init.

At 500 kbit/s the window is ≈18 µs against the 22 µs required; at 100 kbit/s ≈90 µs against 110 µs. **The
ratio is the same at both rates, so the mechanism is rate-independent** — it depends only on whether the peer
has a frame in flight when the node initialises. That explains the flakiness (boot-time dependent) rather than
a 500 k-only effect, and it explains why power-cycling the dongle (or `C` plus a TWAI reset) changes the
outcome while power-cycling the node does not clear the dongle's queued frame.

---

## 10. Historical V3.3 comparison

`firmware_2/app/ican.c` contains the **same** structure and the **same** checks:

| element | V3.3 (`firmware_2`) | V3.4 (`firmware_3`) |
|---|---|---|
| `ican_wait_inak` / `ican_wait_noinak` (`MSR & INAK`) | 180 / 191 | 207 / 218 |
| `ican_enter_init` / `ican_leave_init` | 217 / 228 | 244 / 255 |
| `ICAN_Init` | 245 | 272 |
| `enter_init()` check + "FAILED to enter init mode" | 267, 274-276 | 294, 301-303 |
| `BTR` written for 100 k | 293-297 | 320-324 |
| `leave_init()` check + "RX stuck dominant" | 313, 321-323 | 340, 349-350 |
| `CAN_RATE_KBPS` → `ICAN_SetRate` | 342 | 369 |

The V3.3 "NO EARLY RETURN" note already exists at `firmware_2/app/ican.c:278-285`, and the bodies are
otherwise identical apart from line shifts. **The RX-dominant check is not new in V3.4 and was not introduced
by D1/D2/D3** — D1 changed session servicing in `proto.c`, D2 the ring policy, D3 counters; none of them is on
this path.

A consequence worth recording: **if the V3.3 bench boots printed `RX stuck dominant` too, that node was also at
100 kbit/s**, and any session evidence attributed to a 500 k bus in earlier sessions must be re-checked against
that run's boot log. No such boot log was kept.

---

## 11. Evidence that distinguishes an electrical dominant level from a software/configuration error

| observation | what it proves | what it does **not** prove |
|---|---|---|
| `MSR.INAK` stuck at 1 for 200 ms (`ican.c:258`) | the cell saw **fewer than 11 consecutive recessive bits** during 200 ms | *why* — peer traffic, transceiver output or pin level are indistinguishable from this bit alone |
| `PB8 = 0` via `GPIOB->IDR` (`proto.c:1725/1738`) at the moment of failure | RXD is genuinely **low** → electrical/peer dominance | which of the three sources drives it |
| `PB8 = 1` while `INAK` is stuck | the pin is **recessive** yet the cell still refuses to leave init → the cell's own state, not the wire | whether an earlier transition left it in a bad state |
| `edges in 2 s = 0` (`proto.c:1749`) | nothing is transmitting on the pair | nothing about DC dominance — a *stuck* low line has no edges |
| 19/20 PINGs at 100 k, dongle `P` all zeros | **pair, transceiver, both controllers and the filter are electrically sound** | nothing about 500 k timing, nothing about the boot-time window |
| dongle reaches bus-off (`P` state 3) after 500 k bursts | the 500 k frames were **never acknowledged** | whether the node decoded them (it could not — different BTR) |
| node console silent after the bursts | the application stopped running | whether that is a wedge, a watchdog loop, or a reset into the loader |

**The decisive discriminator is not available from the boot message alone.** `INAK` reports a *time* property
(no 11-bit idle window), and three different physical situations produce it: a peer retransmitting, a stuck
transceiver output, or a pin tied low. Only a simultaneous read of `PB8` (and ideally `PB9`) at the failure
instant separates them.

## 12. Ranked hypotheses

| # | hypothesis | supports | contradicts | confidence |
|---|---|---|---|---|
| **H1** | **The peer (dongle) held the pair busy while the node initialised** — retransmissions of unacknowledged frames leave ≈9-bit recessive gaps, fewer than the 11 the cell needs, so `leave_init()` times out and the node stays at 100 k | the §9 arithmetic; the failure is boot-time dependent; the dongle was in an error/retry state after the earlier 500 k attempts; a boot with a clean dongle worked at 100 k | nothing yet — no measurement of the pair during a failing boot | **high** |
| **H2** | **TX-side dominance**: PB9 not yet driven recessive by CAN1 when the cell tries to leave init (wrong default AF in the `0x30`-`0x46` window, or `CAN1_TX` low), so the node itself holds the pair dominant | would also keep `INAK` set; explains the *first* transition timing out | the window is ~6 instructions and closes before `enter_init`; the 100 k build runs the identical sequence | **low** |
| **H3** | **Transceiver / pin electrical fault** — U7 unpowered, pair open, PB8 held low | `ican.c:285-289` records exactly this symptom historically; the pull-up at `ican.c:290` exists because of it | contradicted by 19/20 pings at 100 k with clean dongle counters — the transceiver **is** driving RXD correctly | **very low** |
| **H4** | **`CAN1EN` not settled** — the first `MCR` write is lost because the clock was enabled 8 instructions earlier with no read-back | explains FAIL #1 (enter timed out) precisely; the access-after-clock-enable requirement is real on STM32F1 | does not explain FAIL #2, which occurs 20 ms later when the clock is unquestionably up; rate-independent | **low-medium** |
| **H5** | **Build-dependent timing shift** from the +320 B of pinning code | a few hundred ns could flip a marginal race | no rate-dependent branch exists before the failure point (§8.1); the object-code order is identical | **very low** |

**Most likely combination:** H1 as the trigger, with H4 aggravating it to produce the *first* message. Both are
bench-state/robustness issues, **not defects introduced by V3.4**, and neither requires removing or weakening
the RX-dominant check.


---

## 13. Smallest safe experiments (none performed; each needs approval)

Ordered by cost — all without modifying firmware, rebuilding or flashing.

| # | experiment | discriminates | expected result if H1 is true |
|---|---|---|---|
| **E1** | Power the node with the **dongle's pair physically disconnected** (dongle unpowered, or CANH/CANL pulled from the node), boot, read the console | H1 vs H2/H3 | `can: pinned to 500 kbit/s` appears and no "RX stuck dominant" |
| **E2** | Keep the wiring, but **power-cycle the dongle** (empty TWAI queue) immediately before the node's boot, and transmit nothing | H1 | clean boot log, node pinned to 500 k |
| **E3** | Boot, then immediately ask the node `K` (read-only, already implemented at `proto.c:1747-1751`) and read `PB8=` / `edges in 2 s=` **for that same failed boot** | electrical vs cell-state | `PB8=0` (dominant) if a peer is retransmitting; `PB8=1` with `INAK` stuck points at the cell |
| **E4** | Same as E3 with a meter or scope on PB8 and PB9 through the 200 ms window | H2 (TX side) vs H1/H3 | PB9 recessive and PB8 toggling = peer traffic; PB9 low = TX-side dominance |
| **E5** | Read the dongle `P` **before** the node boots — is `txfail` non-zero / queue pending? | H1 | `txfail` non-zero before boot, zero after a dongle power cycle |

**E1 is the cheapest and the most decisive:** it removes the peer from the pair entirely. If the node still
reports "RX stuck dominant" with nothing else connected, H1 is dead and H2/H3 rise. If it pins to 500 k, H1 is
confirmed and what needs changing is the **bench procedure** — bring the peer up only after the node has
initialised, or keep the peer's queue empty until then — not the firmware.

None of these removes the RX-dominant check or bypasses initialisation, and none changes the protocol.

## 14. What remains unknown

1. **The state of the pair during the failing boots.** No capture or scope record exists; §9 is arithmetic, not
   measurement.
2. **Whether the dongle had frames in flight at those moments.** `P` was read only afterwards; a before-boot
   reading was never taken.
3. **Whether U7 is powered.** Never measured; inferred healthy from 100 k operation.
4. **The exact recessive window produced by the dongle's retry pattern at 500 k.** Needs a CAN analyser or
   logic analyser, neither available here.
5. **Whether the same failure occurred in the V3.3 bench session.** No boot log was preserved, so earlier
   "500 k" session evidence is unverified in this respect.
6. **Why the node's console went silent after the 500 k error bursts** — wedge, watchdog loop, or a reset into
   the ROM loader. A separate question; needs a power cycle plus a fresh capture.
7. **Whether FAIL #1 (the 20 ms enter timeout) has the same cause as FAIL #2.** They may share H1, or FAIL #1
   may be H4. Only E3/E4 at the failure instant separates them.

## 15. Status of this deliverable

Source investigation complete. **No source file was modified, nothing was rebuilt or flashed, no frame was
transmitted, no bitrate was changed.** The concrete next step needs approval for **E1** (a bench action:
disconnecting the dongle from the pair and reading a boot log).

Until E1 or E3 is run, H1 is the best-supported hypothesis rather than an established cause, and the finding
should be described as **a boot-time bus-state problem that the 500 k build makes visible**, not as a defect in
the 500 k code path. The RX-dominant check is doing exactly what it was written to do: it is the only thing in
the firmware that can tell an operator "the pair was not idle when I tried to start" — which is the question
that has to be answered before any session test can be trusted.


