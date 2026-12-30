# UID confirmation dispatch — where `UID_LO`/`UID_HI` can disappear

**Status: diagnostic only.** No protocol, session, generation, discovery, queue, NAND, graphics or bootloader
behaviour was changed. No hardware was flashed, reset or transmitted to. The instrumentation compiles out
unless `-Define DIAG_TRACE=1` is given, and the release images are **byte-for-byte identical** to the
unmodified tree (§8).

Bench evidence this report starts from: V3.2 on the board, 500 kbit/s dedicated bus, `TARGET` answered
(`2A1 8B 01`), and **no console line and no CAN answer for the two confirm frames**

```text
0C 92 B9 47 54 31 38 35      UID_LO: d1..d6 = uid[0..5],      d7 = session id 0x35
0D 35 01 41 32 34 33 35      UID_HI: d1..d6 = uid[6..11],     d7 = session id 0x35
```

---

## 1. The receive path, wire to queue (source-verified)

| stage | code | what it proves |
|---|---|---|
| filter | `ICAN_Init` (`ican.c`): bank 0, mask mode, `FR1 = FR2 = 0` | **accept-everything**: no CAN id is refused by hardware. `0x2A0` cannot be filtered out. |
| interrupt | `NVIC_EnableIRQ(USB_LP_CAN1_RX0_IRQn)`, `IER |= FMPIE0` | RX0 FIFO0 depth 3, one interrupt per arrival |
| ISR | `USB_LP_CAN1_RX0_IRQHandler`: `while (CAN1->RF0R & FMP0)` … `RF0R |= RFOM0` | drains the FIFO until empty, in order; id = `RIR>>21`, dlc = `RDTR&0x0F` clamped to 8, data from `RDLR`/`RDHR`. All eight bytes are extracted; `0x0C` as `data[0]` survives untouched. |
| ring | `s_q[32]`; `s_qHead` written only here, `s_qTail` only by `ICAN_Pop` | single producer / single consumer, no lock needed |

**The one silent loss in this path** (overflow branch):

```c
if (f.id != 0x2A0)                   /* upload DATA keeps the stream contiguous */
    s_q[s_qHead] = f;                /* ... and a 0x2A0 frame that cannot be queued is DROPPED */
```

When the ring is full, every other id **overwrites the oldest slot and survives**, while anything on `0x2A0`
is **discarded without trace**. `0x2A0` is `ID_UP`: `PING`, `BEGIN`, `BEGIN2`, `DATA`, `END`, `APPLY`,
`ABORT`, `ARM`, **`TARGET`, `UID_LO`, `UID_HI`**. So the receive path treats the confirm frames exactly as it
treats `TARGET` — and on overflow it is the *only* id that dies. This rule is left exactly as it is in this
task: the fix is a reviewed V3.3 change, not a bench hot-patch (§13).

## 2. The dispatch path (source-verified)

`PROTO_PollCan()` is the only consumer:

```c
while (ICAN_Pop(&id, d, &dlc))
    PROTO_OnFrame(id, d, dlc);
```

Every queued frame reaches the protocol layer, in order, none skipped. `PROTO_OnFrame` then:

1. counts the frame and timestamps it (`g_canFrames`, `s_canLastMs`, `s_canSeen`);
2. handles `0x7E0` discovery and **returns** — that branch owns `data[1]` (`DISC_REQ`/`DISC_ANS0`/`DISC_ANS1`);
3. `if (id == ID_UP) { s_srcCan = 1; handle_frame(data); s_srcCan = 0; }` — **no DLC check, no opcode filter**.

The opcode is therefore read from **`data[0]` only**, and never from the discovery request/answer byte: the
two branches are separated by CAN id, and the `0x7E0` byte never reaches `handle_frame`. The brief's "is the
opcode taken from the wrong byte" question is answered **no** — and it could not be otherwise.

`handle_frame` is a `switch (f[0])` with cases `0x01..0x0D`, `0x0C`/`0x0D` included, and
`default: ack(1, 1)` (NAK 1, bad opcode). A well-formed `0C …` frame that arrived must therefore produce
*either* the handler's output *or* a NAK 1.

## 3. Why the original evidence could not tell the outcomes apart

The UID handler's two guards return **without printing**:

```c
if (s_ses.state != SES_NONE || f[7] != s_ses.id) return;   /* wrong state, or wrong session id */
if ((int16_t)(msTimer - s_ses.deadline) > 0)     return;   /* the 5 s window has closed           */
```

and a `0x2A0` frame dropped by a full ring prints nothing either, and a frame that never arrived prints
nothing. All of them look identical on the console. That is the ambiguity this build removes — visibility
only, no behaviour.

## 4. The candidate outcomes and the exact line that separates them

| # | outcome (the brief's criteria) | evidence in the diagnostic build | code location |
|---|---|---|---|
| A | **frame never received by the STM32** | no `[RX] id=2A0 … d=0C …` record at all | the ISR is the only producer |
| B | **received, lost in the RX queue** | `[RX] … d=0C …` then `[Q] FULL - dropped id=2A0 b0=0C`, no `[DISP]` | `ican.c` overflow branch |
| C | **received, rejected by the dispatcher** | `[DISP] id=2A0 … op=0C`, then `[DISP] REJECTED_OPCODE op=0C` | `handle_frame` default |
| D | **dispatched, rejected by session validation** | `[UID_LO] handler entered …` then `REJECTED_STATE` / `REJECTED_SESSION` / `REJECTED_NETWORK` / `REJECTED_UID` | `proto.c` guards and outcomes |
| E | **accepted but not progressing to activation** | `[UID] ACCEPTED - DISPATCHED to PROTO_ServiceSession` and then no `target: session open` (plus `8B 06` / `target: confirm timed out before persist`) | `PROTO_ServiceSession` |

`REJECTED_DLC` and `REJECTED_GENERATION` exist on *other* frames: there is no DLC gate on `0x2A0` at all,
and the generation is checked in `TARGET` (`[TARGET] REJECTED_GENERATION gen=… last=…`). Every label printed
by this build corresponds to a real branch in the current source.

**C is not a realistic suspect.** A frame that gets past `ICAN_Pop` cannot vanish before the UID case (§2), so
C would require the opcode byte on the wire to be something other than `0x0C` — which the `[RX]` line shows
directly. The live candidates are A, B and D.

**B is the only structural asymmetry found in the receive path**: `0x2A0` is the one id the ring may discard,
and it is the id that carries `TARGET`, `UID_LO` and `UID_HI` alike. Nothing else can distinguish the confirm
frames from `TARGET`, which worked. That does not prove B — it only means B is the asymmetry worth testing, and
`qmax` (queue high-water mark) is the number that says how close the main loop came to losing frames.

## 5. Two different acknowledgements — and what that rules out

An earlier draft of this report suggested that a full software queue could cause a retransmission storm that
filled the ring. **That reasoning was wrong and is withdrawn.** The two layers must be kept apart:

| layer | who acts | when | depends on the firmware? |
|---|---|---|---|
| **link-layer ACK** | the CAN cell of every other node on the segment, in the ACK slot at the end of the frame itself | during that one frame | **no** — it is hardware, before any software decision |
| **application answer** | our main loop, as an `2A1 8B xx` frame | ms later | yes — handler, queue, mailbox |

Three consequences matter for the diagnosis:

1. **A full software ring cannot make a sender retransmit.** The STM32's CAN cell acknowledges a correctly
   received frame in hardware even when `PROTO_PollCan` is not running and the frame is subsequently dropped.
   Auto-retransmission (NART left off in `CAN1->MCR`) acts **only** when the *link* saw no ACK — nobody else on
   the segment, wrong bitrate, transceiver fault, or a genuine bus error. A software drop is invisible to the
   link layer, so it cannot feed back into retransmission. Cause and effect were inverted in the earlier draft.
2. **A duplicate `tag hit` means two *requests* were processed**, and there are exactly two ways that can
   happen, which this build separates:
   * **two physical frames** — two `[RX] id=2A0 … d=0B …` records;
   * **one frame dispatched twice** — one `[RX]` record but two `[DISP]`/handler runs. That needs a queue bug:
     `ICAN_Pop` advances the tail exactly once per call and only the ISR writes the head, so the realistic path
     is the overwrite branch — which `[Q] FULL` would expose.
3. **A duplicated *answer*** (`2A1 8B 01` twice for one request) is a different phenomenon and is the signature
   of link-layer retransmission. The bench console showed two `target: tag hit` lines, i.e. two requests were
   *processed*, so answer retransmission does **not** explain that particular observation.

What is still unattributed, and how this build settles it:

* **two host submissions** (two script runs, or a `--replay` sequence) — read `[TARGET] accepted gen=…`: the same
  generation twice is one frame seen twice, a different generation is two real transactions;
* **a dongle-side retry** — shows as two `[RX]` records for one host write, and needs its own counters
  (`twai_get_status_info`) to be named as the cause;
* **node-side retransmission of a request** — impossible in principle: the node never transmits the request.

Naming a cause therefore requires, in addition to this trace: TEC/REC/LEC and controller state at the time
(`ICAN_Counters()` already exposes them), the dongle's error counters, and a raw SLCAN capture with timestamps.
Until those exist, the duplicate `TARGET` stays **unexplained**, not explained by retransmission.

## 6. What `tools/lcd-can-ident.js` actually transmits (item 3)

The file is 385 lines; its entire transmit path is about twenty of them.

| element | lines | behaviour |
|---|---|---|
| `send(id, bytes)` | 101-108 | builds one SLCAN line, **one** `sock.write()`. No transmit queue, no timer, no tracking, nothing that could repeat a frame. |
| `targetSent()` | 198-207 | sends `0B …` **exactly once**, sleeps 400 ms, returns the *last* `0x2A1`/`0x8B` answer or `null`. **Silence does not trigger a resend.** |
| `uidConfirmSend()` | 212-219 | sends `0C …` **once**, sleeps 60 ms, sends `0D …` **once**. No resend; it does not even look at the replies. |
| the only "retry" | 317-319 | if no ACCEPT arrived within 900 ms it **waits another 900 ms** — a second listen over the same already-received buffer, never a second transmission. |
| `--replay` | 330, 335, 340 | deliberately sends **three more TARGET frames** with three different generations (same, older, newer). Only the newer one is accepted. |
| `discover()` | 138-146 | one `0x7E0` request per round, 12 rounds by default. |

**Answer to item 3:** `TARGET`, `UID_LO` and `UID_HI` are each submitted **exactly once**; there is no retry
path in the tool at all, and **no retry is triggered by the absence of an application response** — a missing
answer only extends the listening window. Whatever produced the second `tag hit` on the bench, it was not this
script re-sending a frame.

One caution about the tool's own bookkeeping: each step does `frames.length = 0` and then filters by timestamp
and takes the **last** match, so a duplicated answer *on the wire* would not be printed twice by the tool. Only
a raw SLCAN capture or this build's `[TX]`/`[DIAG]` lines show that.

## 7. The instrumentation (item 1)

**The receive interrupt does not print.** That is not a policy here, it is visible in the source: the ISR body
contains no `UART_Debug`, no formatting and no loop that waits. What it does instead is two operations that cost
microseconds:

| where | what | cost in the ISR |
|---|---|---|
| ISR, every frame | `s_rxFrames++` (all ids) | one 16-bit store |
| ISR, `0x2A0`/`0x7E0` frames | `diag_push(DIAG_REC_RX, …)`: a 12-byte record copy into a 16-slot ring | ~15 stores |
| ISR, `0x2A0` discarded on overflow | `s_qDrops++` + `diag_push(DIAG_REC_QFULL, …)` | as above |
| ISR, successful enqueue | update `s_qHigh` (queue high-water mark) | a subtraction and a compare |
| `ICAN_Send` (main loop) | `s_txOk++` / `s_txFail++` | counters only |

The ring is **bounded**: 16 records, 192 B of RAM. When it is full the record is **dropped and counted**
(`lost`), the ISR never waits for the console, and the count is reported so "the console was behind" can never
be mistaken for "the bus was empty".

Everything below is printed by `ICAN_DiagDump()`, which runs in the **main loop** (top of `PROTO_PollCan`):

| line | meaning |
|---|---|
| `[RX] id=2A0 dlc=8 d=0C 92 B9 47 54 31 38 35` | the interrupt took this frame out of FIFO0 — the record is captured before the queue decides anything |
| `[Q] FULL - dropped id=2A0 b0=0C` | the software queue discarded it (candidate B) |
| `[TX] queued id=2A1 b0=8B` / `[TX] DROP … mailbox0 busy` | an answer reached mailbox 0, or was refused |
| `[DIAG] rx=… qfull=… qmax=… txok=… txfail=… lost=…` | cumulative counters after every dump (16-bit, they wrap) |

`proto.c`, still main-loop and print-only, adds: `[DISP] id= dlc= op= st= sid= gen= have=` at the entry to
`PROTO_OnFrame`, `[DISP] REJECTED_OPCODE`, `[TARGET] ignored - tag 0x…… is not mine`,
`[TARGET] REJECTED_GENERATION gen=… last=…`, `[TARGET] accepted gen=… sid=… net=…`,
`[BEGIN] REJECTED_STATE (no live session)`, and in the UID handler: the entry line with
`sid/want_sid/st/have/ms_left/d=`, then `REJECTED_STATE`, `REJECTED_SESSION`, `REJECTED_NETWORK`,
`REJECTED_UID`, `ACCEPTED`, or `DISPATCHED (half stored, have=N)`.

Because the dump runs in the main loop, an `[RX]` line can appear **up to one main-loop pass after** the frame
arrived, and during a long paint it appears after the paint. That delay is the price of not touching the
interrupt, and it is why `lost` exists.

## 8. Builds — defines verified, release images proven byte-for-byte (items 4 and 5)

`build.ps1` writes the `defines:` line from the array it actually received, and every row below was checked
against it — necessary because `-Define A -Define B` silently keeps only the first.

| image | defines (verified in `out/build.txt`) | app FLASH | RAM | merged | SHA-256 |
|---|---|---|---|---|---|
| **DIAG bench 500k** | `CAN_RATE_KBPS=500 DIAG_TRACE=1` | 49 948 B (88.69 %) | 17 640 B (86.13 %) | 58 140 B | `7B55315BFF542C0186FBDD17C3353D643CF8500448819FE6C29D60C8A82E5FB8` |
| DIAG field | `DIAG_TRACE=1` | 49 724 B (88.29 %) | 17 640 B (86.13 %) | 57 916 B | `CFC370325CE91A2261B018C0B3FAAB95E18AFDB01C4D178B03C97B4A2070255C` |
| release bench 500k | `CAN_RATE_KBPS=500` | 47 656 B (84.62 %) | 17 432 B (85.12 %) | 55 848 B | `671202459E91BC4B25850C1D96238E81C56EDDEC07038EE99CBE0023E43835F0` |
| field (no defines) | *(none)* | 47 432 B (84.22 %) | 17 432 B (85.12 %) | 55 624 B | `867A3925ADAB61EA324B2AF09994D84D3F5B12FBA5254AB8A347A49A39237C21` |

The capture ring costs 208 B of RAM in the diagnostic build and nothing in a release one.

**Byte-for-byte proof, not an argument.** `git checkout --` restored the three touched app files to pristine
HEAD, the two release images were built and hashed, the diagnostic work was put back and verified
byte-identical to a backup of all three files, and the *same two builds* were repeated:

| image | pristine HEAD sources | with the diagnostic work | verdict |
|---|---|---|---|
| release bench 500k | `671202459E91…3E43835F0` | `671202459E91…3E43835F0` | **identical** |
| field, no defines | `867A3925ADAB…A39237C21` | `867A3925ADAB…A39237C21` | **identical** |

So a shipping image is unchanged in every byte, and the `0x2A0` overflow rule is untouched: this build
*observes* the queue, it does not modify it (item 4 — the V3.3 correction stays out of this task).

Warnings: the diagnostic build prints the same five pre-existing linker warnings as the untouched tree (newlib
`_close`/`_lseek`/`_read`/`_write` stubs, RWX LOAD segment). No compiler warning.

Flash command (not run — awaiting your authorization):

```powershell
D:\Projects\Autinor\landing_node_LCD\tools\lcd-flash-stm32flash.ps1 -Port COM5
```

`firmware_2\out\lcdnode-full-v3.2.bin` holds the **DIAG bench** image (copy: `C:/Temp/diag-bench-500k.bin`).
Verify `7B55315BFF542C0186FBDD17C3353D643CF8500448819FE6C29D60C8A82E5FB8` before flashing.

## 9. Manual test procedure (item 6 — for you to run; nothing has been sent)

**Preconditions.** Node flashed with the DIAG bench image; dongle at 500 kbit/s; console on COM5 at 921600.
Bench rules from this session, all still valid:

* Opening COM5 glitches DTR and **resets the board**; it needs ~14 s before it beacons. Open the port,
  wait ≥17 s, then read.
* **Do not type into the console.** Single keys are commands, and one stray byte on the wipe key removed the
  pack last time. Start the capture before sending anything and leave it alone.
* The first frame written after the SLCAN link opens can be lost. Send a `PING` first, or accept and repeat the
  first request — with this build a repeat is *visible* (`[RX]` twice, `[TARGET] accepted gen=` twice).
* `[DIAG]` counters are a snapshot taken when the dump ran, i.e. **before** the frames printed after it were
  answered. Read them as a running total, never as a per-request tally.

Raw SLCAN lines (`t` + id + dlc + data), usable from any terminal:

| what | line |
|---|---|
| PING | `t2A0801000000000000` |
| TARGET, tag `92B94754`, sid 0x35 + op bit, gen 1100 (0x044C) | `t2A080B92B94754B54C04` |
| UID_LO | `t2A080C92B94754313835` |
| UID_HI | `t2A080D35014132343335` |
| BEGIN (negative control) | `t2A0802010000000000` |

### 9.1 One TARGET frame

```text
[RX] id=2A0 dlc=8 d=0B 92 B9 47 54 B5 4C 04
[DIAG] rx=1 qfull=0 qmax=1 txok=0 txfail=0 lost=0
[DISP] id=2A0 dlc=8 op=0B st=0 sid=00 gen=0 have=0
[TX] queued id=2A1 b0=8B
target: tag hit, uid halves wanted
[TARGET] accepted gen=1100 sid=35 net=1
```

CAN: `2A1 8B 01`. Any other `[TARGET] …` line names the rejection (`ignored - tag 0x…… is not mine`,
`REJECTED_GENERATION gen=… last=…`).

### 9.2 One UID_LO frame (within 5 s of the TARGET)

```text
[RX] id=2A0 dlc=8 d=0C 92 B9 47 54 31 38 35
[DIAG] rx=2 qfull=0 qmax=1 txok=1 txfail=0 lost=0
[DISP] id=2A0 dlc=8 op=0C st=0 sid=35 gen=1100 have=0
[UID_LO] handler entered sid=35 want_sid=35 st=0 have=0 ms_left=4xxx d=92 B9 47 54 31 38
[UID_LO] DISPATCHED (half stored, have=1)
```

No CAN answer — the first half answers nothing by design. **If this block is absent, the frame never reached
`handle_frame`**, and the presence or absence of the `[RX]` record decides between candidate A and B.

### 9.3 One UID_HI frame (the second half)

```text
[RX] id=2A0 dlc=8 d=0D 35 01 41 32 34 33 35
[DIAG] rx=3 qfull=0 qmax=1 txok=1 txfail=0 lost=0
[DISP] id=2A0 dlc=8 op=0D st=0 sid=35 gen=1100 have=1
[UID_HI] handler entered sid=35 want_sid=35 st=0 have=1 ms_left=3xxx d=35 01 41 32 34 33
target: uid confirmed, waiting for the generation to persist
[UID] ACCEPTED - DISPATCHED to PROTO_ServiceSession (state=SES_PENDING)
[TX] queued id=2A1 b0=8B
target: session open (uid confirmed, generation persisted)
```

The `[TX]` line comes **after** the flash write: ACCEPT is `2A1 8B 00` on the wire. If `[UID] ACCEPTED` appears
but `target: session open` never does, the persist path refused — look for `8B 06` and
`target: generation NOT persisted - session refused`.

### 9.4 A complete confirmation sequence

`TARGET(1101) → UID_LO → UID_HI`: the three blocks above in order, ending in `target: session open`. The
generation must be bumped for each transaction — 1100 is now the persisted window, so a replay answers
`SES_STALE_GEN` (`2A1 8B 03`) with `[TARGET] REJECTED_GENERATION gen=1100 last=1100`.

### 9.5 An intentionally wrong UID

TARGET with a fresh generation, then UID_LO with one UID byte changed (`t2A080C92B94754313935`, uid[5] 38 → 39),
then UID_HI:

```text
[UID_LO] handler entered sid=35 want_sid=35 st=0 have=0 ms_left=4xxx d=92 B9 47 54 31 39
[UID_LO] DISPATCHED (half stored, have=1)
[UID_HI] handler entered … have=1 d=35 01 41 32 34 33
target: uid mismatch, session dropped
[UID] REJECTED_UID (96-bit mismatch)
[TX] queued id=2A1 b0=8B            (2A1 8B 02 = SES_UID_BAD)
```

Change a byte of `d1..d6`, **not** `d7` (the session id — and on this board `uid[6]` is also `0x35`, the same
value as the session id, which confuses reading raw frames).

### 9.6 Negative controls

| probe | expected |
|---|---|
| `UID_LO` with no `TARGET` before it | `[UID_LO] handler entered … want_sid=00` → `REJECTED_SESSION (sid mismatch)` |
| `UID_HI` more than 5 s after the `TARGET` | `REJECTED_STATE (deadline expired before this frame)`; `ms_left` prints a wrapped value once expired |
| `BEGIN` with no session | `[BEGIN] REJECTED_STATE (no live session)` + `[TX] queued … b0=01` (`2A1 01 0A`, NAK 10) |

### 9.7 Two probes specific to the open questions

* **Was the duplicate `TARGET` two frames or one?** Send one TARGET and read the sequence: two `[RX]` records
  = two physical frames; one `[RX]` record with two `[DISP]`/two `[TARGET] accepted` = one frame dispatched
  twice (which would point at the queue, and `[Q] FULL` would also appear).
* **Is the link healthy at that moment?** `qmax` tells how close the main loop came to dropping a frame, and
  `txfail` rising without `qfull` means an answer could not get out of mailbox 0 — the two numbers separate a
  software backlog from a link problem.

## 10. How to read the result

| what you see for `UID_LO` | conclusion |
|---|---|
| no `[RX]` record for it | **A** — the frame never reached the STM32 (link, dongle, or nothing was sent) |
| `[RX]` record, then `[Q] FULL - dropped id=2A0 b0=0C`, no `[DISP]` | **B** — received, discarded by the software ring |
| `[DISP] op=0C` then `REJECTED_OPCODE` | **C** — dispatcher fault (would contradict §2) |
| `[UID_LO] handler entered` then a `REJECTED_*` | **D** — session validation, reason printed |
| `[UID] ACCEPTED` but no `target: session open` | **E** — activation: the generation did not persist |

## 11. Fact classification

**Source-verified** (read from the code; no board involved): accept-all filter; the ring's single-producer
semantics and the `0x2A0`-only drop rule; `PROTO_PollCan` drains everything; no DLC/opcode gate on `0x2A0`;
opcode from `data[0]`; the two silent `return`s in the UID handler; `ack()` layout (`f[0]=status, f[1]=detail`,
so `8B 00` accept / `8B 02` bad UID / `8B 03` stale gen / `8B 04` wrong network / `8B 06` persist failure /
`01 0A` no session); NART off, i.e. link-level auto-retransmit enabled; `ICAN_Send` uses mailbox 0 only and
drops silently; **the ISR contains no console call**; **`lcd-can-ident.js` transmits each of TARGET/UID_LO/UID_HI
exactly once and has no response-triggered retransmission** (lines 101-108, 198-207, 212-219, 317-319).

**Build-verified**: the four images in §8 with the sizes, RAM figures and checksums quoted; the `defines:` line
of each build checked in `out/build.txt`; and the two release images **byte-for-byte identical** to a build of
pristine HEAD.

**Simulation**: none. No simulator result is claimed anywhere in this report. (The boot line
`gen: window 1..32767 ok, wrap ok, 0 and +32768 refused` is hardware output from V3.2, not a simulation.)

**Hardware-pending**: every expected console sequence in §9. Nothing else is blocked on the board — and if the
missing line turns out to be the `[RX]` record, the next step is link-level (dongle counters, TEC/LEC), not
firmware.

## 12. Files modified (item 6)

| file | change |
|---|---|
| `firmware_2/app/ican.c` | bounded capture ring + counters (`diag_push`, `s_rxFrames`, `s_qDrops`, `s_qHigh`, `s_txOk`, `s_txFail`, `s_dLost`) and `ICAN_DiagDump()`; the ISR now only counts and copies — no printing |
| `firmware_2/app/ican.h` | `ICAN_DiagDump()` prototype, inside `#ifdef DIAG_TRACE` |
| `firmware_2/app/proto.c` | `ICAN_DiagDump()` call in `PROTO_PollCan`; `[DISP]` entry trace; `[DISP] REJECTED_OPCODE`; `[TARGET] ignored`; `[TARGET] REJECTED_GENERATION`; `[TARGET] accepted gen= sid= net=`; `[BEGIN] REJECTED_STATE`; the six `[UID*]` lines |
| `firmware_2/docs/stage3-uid-confirm-diagnosis.md` | this report |

No change to: the six-byte DATA payload, any protocol layout, session or generation semantics, **the `0x2A0`
queue overflow rule**, discovery framing, `firmware/` (V2.56), 100 kbit/s field behaviour,
NAND/Flash/graphics/bootloader. Uncommitted, for review.

## 13. Deliberately not done (items 1, 4 and the standing constraints)

* **No console output from the CAN ISR** — verified in the source, not just asserted (§7).
* **No queue correction.** The `0x2A0`-only drop is a real defect and stays untouched: it belongs to a reviewed
  V3.3 change (drop-oldest for `0x2A0` too, or a per-id ring), not to a bench diagnostic build.
* **No retransmission or ACK story is asserted.** §5 withdraws the earlier one and lists what must be measured
  before a cause can be named.
* No flash, no reset, no bus traffic — the board was not touched.
* No graphics pack write or restore (the wipe stays outstanding).
* No discovery-framing fix (10 of 12 UID bytes) — V3.3.
* Stage 5/6 untouched.





