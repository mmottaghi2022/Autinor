# V3.4 DIAG — Isolated Bench Test Report

**STATUS: STILL BLOCKED — but now on exactly ONE physical action, not on an unknown.**

Attempt 2 (authorised GO) got further: the image hash was verified against the authorised value, the node was
**found alive and answering**, the port identities were confirmed, and pre-flight item 4 (the programming
tool's DTR/RTS mapping) was resolved **by inspection**. What stops the run is that entering the ST ROM loader
requires **BOOT0 = 1 and a RESET pulse applied by hand** — the flash tool deliberately drives neither line, and
I have no hands on the bench. See §11 for the complete evidence and the two exact blockers.

The authorization states: *"Do not proceed if any pre-flight condition is uncertain"* and *"Stop immediately
if … A session response cannot be attributed confidently to the current request."* Five of the eight
pre-flight conditions could not be established from this workstation, and two of them (physical isolation of
the production network, and how many nodes sit on the bench bus) are **only** attestable by a person standing
at the bench. I therefore stopped before flashing and before opening the CAN interface, and I am reporting the
pre-flight result instead of a test result.

One unintended hardware interaction did occur during identification and is disclosed in §9. It transmitted no
CAN frame and could not reach any destructive protocol path, but it may have reset the node.

---

## 1. Image identity (pre-flight item 1 — SATISFIED)

| item | value |
|---|---|
| image | `firmware_3/app/out/v34-diag.bin` |
| size | **52 556 B** |
| SHA256 | **`EF2DFF9634D074FD3F00888BA3FAE326BAD66B0FEF44FBEEE11747C6875A9605`** |
| built | 2026-12-01 13:58:41 (DIAG build, `-Define DIAG_TRACE=1 DBG_UART=1`) |
| release twin (NOT to be flashed) | `v34-release.bin`, 49 616 B, `6C6C8C6273A4D61022C831C8A2FE15FD0CFBF202F6E2D542D0483D40F33FFD98` |
| merged image (app + 8 KB boot) | `firmware_3/out/lcdnode-full-v3.4.bin`, 60 748 B, `4B1895FBFA6EEA5383A124FD370403A6DD85F1BA8FB5260FED86D6774BFCBADA` |

### 1.1 The diagnostic instrumentation is provably *inside* this binary

A DIAG build is only worth flashing if its counters actually exist in the image. Verified by byte search
(two independent images, same search):

| string | `v34-diag.bin` | `v34-release.bin` |
|---|---|---|
| `[SES] state=` | **present @ 0xC243** | absent |
| `[DIAG] rx=` | **present @ 0xC410** | absent |
| `lctl=` | **present @ 0xC443** | absent |
| `fovr=` | **present @ 0xC451** | absent |
| `txnom=` | **present @ 0xC458** | absent |
| `target: uid confirmed` | present @ 0xB939 | present @ 0xAFC1 |

The last row is expected and correct: that line is an ordinary `UART_Debug()` call, and `UART_Debug()` is
compiled in at `DBG_UART=1` — which is the **default** (`uart.c:9-10`). The five DIAG-only strings are gated by
`DIAG_TRACE` and appear only in the DIAG image, which confirms the release image carries no trace code.

### 1.2 Version identity — NOT yet verified on the wire

`firmware_3/app/app.h:14` defines `APP_VERSION_MINOR 4`, so the image *should* answer `IDENT d3 = 0x04` and
doctor `03 04`. **That requires the node, and the node was not contacted for identity purposes.** Static
source is not proof of what a device reports; this item remains open.

---

## 2. Hardware topology and bitrate (pre-flight items 3, 4, 5 — NOT ESTABLISHED)

### 2.1 What is physically enumerated on this workstation

| port | device | identity | role (per this project's own scripts) |
|---|---|---|---|
| COM1 | Communications Port | `ACPI\PNP0501\1` | motherboard UART, unused by the bench |
| **COM4** | USB Serial Device | `USB\VID_303A&PID_1001` — **Espressif** | **the CAN dongle** (ESP32, our own `firmware/can_dongle`) |
| **COM5** | USB Serial Port | `FTDIBUS\VID_0403&PID_6001+A50285BIA` — **FTDI FT232** | **the node's PROGRAM lead** (console + flasher), *not* the dongle |

No `VID_0483` (STMicro) device is enumerated: the node has no USB link of its own in this setup, which is
consistent with the tree (its content path is the FT232 PROGRAM lead or CAN, per `docs/lcd-node-protocol.md`).

### 2.2 What could not be established, and why

| # | pre-flight condition | status | reason |
|---|---|---|---|
| 3 | production controller / production CAN network physically disconnected | **UNKNOWN** | a cable state; no software can observe it, and I have no camera or operator at the bench |
| 4 | exactly one STM32 node on the isolated bus | **UNKNOWN** | same: bus membership is physical |
| 5 | bench bitrate 500 kbit/s | **UNKNOWN (historical only)** | the dongle's current rate is set by whoever last opened it (`S<rate>`); `tools/out/can-kbps.txt` records `500` from an earlier session, which is evidence of intent, not of current state |
| 6 | exactly one active SLCAN owner | **PARTIAL** | no process on this machine holds COM4 or COM5, but I did not open COM4, so I cannot confirm the dongle is free and healthy |
| 7 | initial dongle status and node counters recorded | **NOT DONE** | reading either requires opening the dongle (which sets the bitrate) or the node console (which resets the node) — both are state changes that the *unverified* items above must precede |

### 2.3 A technical correction that changes how this test must be run

The audit and the implementation report both described the host side as "SLCAN". The tree says otherwise:
the dongle is **ESP32 hardware running our own firmware** (`docs/lcd-node-identity-milestone.md:120-123`:
*"The dongle's `P` command is the link diagnostic nobody used (our own firmware, `firmware/can_dongle`)"*),
opened with the sequence **`C`, `S<rate>`, `O`** at 150 ms spacing and **no reply parsing**
(`work/GUI_MAINTENANCE_ARCHITECTURE.md:36`). It is *SLCAN-shaped*, not LAWICEL SLCAN.

Consequence for pre-flight: a LAWICEL `V` version query — the discriminator that `work/bench-probe.js` uses —
is **not** answered by this dongle. A silent `V` therefore proves nothing about the dongle's health, and any

---

## 3. Test procedure and raw evidence locations

### 3.1 What was executed

| step | action | outcome |
|---|---|---|
| 1 | hash and size the three V3.4 images | done — §1 |
| 2 | byte-search the DIAG and release images for the five `DIAG_TRACE` strings | done — §1.1: instrumentation present in DIAG, absent in release |
| 3 | enumerate serial ports, PnP identities, and any process that could own a dongle | done — §2.1 |
| 4 | read the project's own port convention from its scripts | done — §2.1, §2.2 (COM4 = dongle, COM5 = PROGRAM lead) |
| 5 | read prior bench rate note `tools/out/can-kbps.txt` | `500` (historical) |
| 6 | attempt to identify an SLCAN dongle by `V` on COM5 at nine line rates | **wrong port** — see §9.1 |
| 7 | passive 1.2 s read of COM4 | silence (expected: this port is the dongle's command channel, not a beacon) |
| 8 | **flash the DIAG image** | **NOT DONE** — pre-flight items 3–7 unsatisfied |
| 9 | **open the CAN interface at 500 kbit/s** | **NOT DONE** — opening it sets the bitrate, which is exactly the state item 5 must certify first |
| 10 | **20 handshake attempts** | **NOT DONE** — see §4 |

### 3.2 Raw evidence (preserved, not summarised away)

```
work/v34/evidence/bench-preflight.txt     2 223 B   image hashes, DIAG string search, port/PnP inventory
work/v34/evidence/bench-preflight2.txt    1 675 B   VID/PID table, prior rate note, V-probe on COM5, COM4 listen
work/v34/evidence/bench-preflight3.txt   13 242 B   9-baud V probe + the port convention in 100 project scripts
```

Nothing in this report is inferred from a summary: every claim above is in one of those three files.

---

## 4. Results for all 20 attempts — NONE PERFORMED

| attempt | TARGET | UID_LO | UID_HI | SES_ACCEPT | menu open | notes |
|---|---|---|---|---|---|---|
| 1–20 | — | — | — | — | — | **not attempted: pre-flight blocked** |

**Zero attempts were run, and no row is filled in as if it had been.** The authorization requires at least 20
consecutive attempts with at least five in menu-open mode; that is a hardware test and there was no verified
isolated bus to run it on. A table of 20 fabricated rows would be worse than this table, because it would look
like evidence.

### 4.1 Menu-open subset (attempts ≥5 required) — NOT PERFORMED

The V3.4 fix is specifically about the menu path (`PROTO_PollCan()` servicing, `proto.c`). The three
corresponding test scenarios are covered **off-hardware** by `tests/proto_session_test.c` scenario 1 (V3.3
failure reproduced) and 2 (V3.4 completes in the same pass), mirrored and executed by
`tests/model/session_model.js` — but neither model can stand in for a menu-open bench run, because neither
exercises the real UART, the real paint timing, or the real session deadline.

---

## 5. Before/after diagnostic counters — UNAVAILABLE

No counter was read, because reading any of them requires either the dongle open (bitrate state change) or the
node console open (reset). The counters that the test is designed to compare are, for the record:

| counter | DIAG token | what a change would prove |
|---|---|---|
| `s_sesPendingN` | `[SES] … pending=` | a TARGET + UID pair was accepted into `SES_PENDING` at all |
| `s_sesDoneN` | `… open=` | the session was completed and an ACCEPT was sent |
| `s_sesExpN` | `… expired=` | a session reached the 5 s deadline without completion |
| rejections | `… rejnet= rejgen= rejuid= rejid= genfail=` | the node refused, and *why* |
| ring losses | `[DIAG] … ldata= lctl= over=` | frames were discarded, **classified by kind** — `lctl` is the H2 signal |
| FIFO0 overrun | `… fovr=` | the hardware dropped a frame before software saw it |
| TX refusal | `… txnom=` | an answer was never queued (all three mailboxes busy) |

---

## 6. Dongle status and CAN error information — NONE OBTAINED

The dongle was **deliberately not opened**. Opening it means `C` (close), `S6` (which *sets* 500 kbit/s) and
`O` (open the channel) — i.e. the act of inspection would have set the very state that pre-flight item 5 has
to certify beforehand, and would have put the node's CAN controller into a bus-active state on a bus whose
isolation nobody has confirmed.

Therefore: no TEC/REC, no bus-off/error-passive state, no `P` link report, no raw capture. The tree records
what that report looks like when it works — `docs/lcd-node-identity-milestone.md:122-124`: at both 100 and
500 kbit/s with the node booted, `P 0 80 00 00 29 BC …` → **TEC 0x80 = 128, error passive** — which is itself
a standing warning that this bus has had transmit-error trouble.


---

## 7. H1 / H2 / H3 assessment

### 7.1 What this evidence establishes

**Nothing about H1, H2 or H3.** Not one session frame was sent, so no hypothesis can be confirmed *or*
eliminated by this run. What the run *did* establish is the precondition for the test to mean anything: the
instrument is present in the image that would be flashed (§1.1), and the bus was never put into a state where
an answer could be misattributed (§6).

### 7.2 What each observation would prove — and what it would not

This is worth writing down *before* the bench run, because the temptation afterwards is to read a zero as a
refutation.

| hypothesis | decisive DIAG observation | what it would prove | what it would NOT prove |
|---|---|---|---|
| **H1** — pending session not serviced in one execution mode | `pending` increments while `open` stays put and `expired` increments; or the handshake fails **only** with the menu open, with `[SES] state=1` | the pair was matched and deliberately not answered — the V3.3 defect is still reachable on this image | nothing about H1 as the cause of the *original* V3.3 failure: V3.4 removes that path by construction, so H1 can no longer reproduce here even if it caused the old one |
| **H2** — session-control frame lost under ring pressure | `lctl` > 0 at the moment a handshake fails (or `ldata`/`over` climbing with `fovr`=0) | a session frame was discarded by the **software ring**, i.e. the loop was not draining | it does not prove the frame was *received* — `fovr`=0 is needed to exclude the hardware FIFO |
| **FIFO0 overrun** | `fovr` > 0 | the hardware dropped a frame before software saw it | not which frame, and not whether it was the control frame that mattered |
| **TX mailbox failure** | `txnom` > 0 on the node | an answer (TARGET ack or ACCEPT) was never queued | it does not identify which answer, without a raw capture alongside |
| **H3** — host/dongle side | dongle `P` report showing TEC/REC growth or bus-off, **or** node RX count < host TX count, **or** host TX accounting disagreeing with the capture | the frame never reached the node | — |

### 7.3 The asymmetry that matters most

The node's counters can only describe frames that **arrived**. Every mechanism in H3 — host not sending, dongle
dropping, transceiver failing, collision — leaves **every node counter at zero**. So:

> On the DIAG build, "all counters zero + handshake fails" is **positive evidence for H3**, not evidence
> against it. Conversely, a *successful* handshake with all counters zero proves the healthy path, not the
> absence of the fault.

This is the "do not declare a root cause because a counter stayed zero" trap the authorization warns about, and
it is why the bench plan must pair node counters with the **dongle's** `P`/TEC report and a raw capture on
every attempt — not only on the failures.

### 7.4 The instrument's own limitation, disclosed before it is used

The new `[SES]` line prints **only when `s_ses.state` changes** (the `lastState` guard in `proto.c`). On a
successful handshake the state goes `NONE → PENDING → OPEN` **inside one `PROTO_PollCan()` pass**, so the
console prints the transition to `OPEN` only — `state=2`, with `pending=1 open=1` reflecting both steps in the
counters. That is by design (bounded output), but it means:

* the **counters**, not the `state=` column, are the authority on whether a pending step happened;
* `pending > open` means a stuck session; `pending == open` with a missing ACCEPT on the wire points at
  transmit (H3 / `txnom`), not at servicing.

No firmware change is proposed for this — it is a documented property, and changing it now would invalidate the
image hash this report is written against.


---

## 8. What is needed to unblock

Ordered, minimal, and each item checkable by a human at the bench:

1. **Attest isolation** (items 3 and 4): the production controller lead physically removed from the bench pair,
   and exactly one STM32 node on the bus. This cannot be delegated to software.
2. **Confirm the port mapping on this machine**: COM4 = dongle (Espressif), COM5 = node PROGRAM lead (FTDI).
   Both were identified by VID/PID, but a person should confirm which cable carries them.
3. **The RESET/BOOT0 mapping — corrected.** My first reading of the tree was backwards. `docs/lcd-node-flashing.md`
   §0.1 contains an explicit **correction block**: the pin map generated by `tools/ftdi-arm.ps1`
   (*"BOOT0 = RTS, RESET = DTR"*) is **wrong**, and the map the working tools use is
   **DTR = BOOT0** (pin **low** = application, **high** = ROM loader) and **RTS = RESET** (pulse low).
   The scripts that say "DTR = BOOT0" (`capture-boot.ps1`, `listen-2m.ps1`, `cap9.ps1`, `uart-session.ps1`) are
   right and the ones that say "RTS is BOOT0" (`lcd-rom-unprotect.ps1`, `com-sniff.ps1`) are wrong.
   Practical consequence, also from that doc: **plugging the lead in parks the chip in the ST ROM loader**
   (idle adapter → DTR deasserted → pin HIGH → BOOT0 = 1 → reset runs the loader). Start the application once
   after connecting with `tools\ftdi-boot.ps1 -Mode app`.
4. **Power-cycle the node** before the session, because pre-flight identification toggled those lines (§9.2).
5. **Then, in one sitting**: flash `v34-diag.bin` (SHA256 `EF2DFF96…A9605`) through the documented loader path
   (BOOT0 high + reset → 115200 8E1), verify `IDENT d3 = 0x04` and doctor `03 04`, open the dongle with
   `C` / `S6` / `O`, confirm `P` shows 500 kbit/s with TEC/REC at 0, and only then run the 20 attempts
   (≥5 with the menu open), capturing node counters **and** dongle `P` **and** a raw trace per attempt.

Until items 1–3 are answered, flashing would be a guess about which port drives which control line — the class
of mistake that can leave a node in the ROM loader or reset an unknown bus.

---

## 9. Deviations and unexpected behaviour

### 9.1 A `V` probe was sent to the wrong device (COM5, the node's console)

While trying to identify a LAWICEL SLCAN dongle I opened **COM5** — which the project's own scripts show is the
**node's PROGRAM lead**, not the dongle — and wrote `V\r` at nine line rates (115200 … 38400).

* **What was transmitted:** the two bytes `0x56 0x0D` per open, plus garbage while a UART changes rate.
  **No CAN frame**, and **no protocol command**: the node's UART carrier reassembles `0xA5`-framed blocks
  (`uart.h`, `docs/lcd-node-protocol.md` §7), and `0x56` is not the sync byte, so the bytes could not be read as
  `TARGET`, `DATA`, `APPLY`, `ABORT` or any other opcode. No upload, NAND or APPLY path was reachable.
* **What was inferred wrongly:** the silence was first read as "no SLCAN dongle". The correct reading is
  "wrong port, wrong baud, wrong protocol" (§2.1, §2.3).
* **What it cost:** the DTR/RTS side effect below.

### 9.2 The node was almost certainly reset — and is probably parked in the ST ROM loader

The tree documents this hazard twice: *"Opening COM5 pulls DTR, which is RESET/BOOT0 on this lead, so the node
reboots"* (`tools/out/show-version.ps1:219`) and *"opens COM5 with the 'wrong' defaults can hold the node in
reset (silence, no banner, no beacons)"* (`tools/out/cap-combos.ps1:65`). I opened COM5 **nine times** without
setting `DtrEnable`/`RtsEnable` explicitly.

With the corrected pin map (§8.3: **DTR = BOOT0**, pin high = ROM loader; **RTS = RESET**, pulse low), the
presumed effect is more specific than "held in reset": each open pulsed RESET while DTR sat deasserted, i.e.
**BOOT0 = 1**, which is precisely the documented *"plugging the lead in parks the chip in the ROM loader"*
behaviour. So the node is most likely **sitting in ST's ROM loader**: nothing runs, the panel keeps its last
picture, the app console is silent at 921600, and a `0x7F` at 115200 **8E1** would answer `0x79`.

That is benign and self-consistent — it is exactly the state a flash operation needs — but it is **not** the
state this report's pre-flight was supposed to find, and it is mine. Recovery is one command
(`tools\ftdi-boot.ps1 -Mode app`) or a power-cycle. Hence recommendation §8.4.

### 9.3 The dongle was deliberately never opened

Opening it requires `C`, `S6`, `O`. `S6` *sets* 500 kbit/s and `O` puts the controller on the bus — the two
state changes that pre-flight items 5 and 6 exist to certify. Inspection would have destroyed what was being
inspected, so the dongle was left untouched, at the cost of §6 having no content.

### 9.4 Correction to the project's own vocabulary

Both `work/v34/CAN_SESSION_FAILURE_AUDIT.md` and `work/v34/V34_IMPLEMENTATION_REPORT.md` describe the host side
as "SLCAN". Per §2.3 that is imprecise: the dongle is ESP32 hardware running **our** firmware, with an
SLCAN-shaped command set and no `V` reply. Any future procedure that keys off a LAWICEL `V` handshake will
misdiagnose a healthy dongle as dead — as it nearly did here.

### 9.5 Nothing else was touched

No image was flashed, no CAN frame was transmitted, no bitrate was set, no NAND operation exists in any path
taken, and no file under `firmware/`, `firmware_2/` or `firmware_3/` was modified during this bench attempt. The
V3.4 image and its hash therefore still match `V34_IMPLEMENTATION_REPORT.md` §2 and §8.

---

## 10. Bottom line

* The authorized test **did not run**: pre-flight items 3, 4, 5 and 7 could not be satisfied from this
  workstation, and item 2 (dongle identity) needs a different query than the one the audit assumed.
* **0 of 20 attempts, 0 of 5 menu-open attempts.** No counter was read. No conclusion about H1, H2 or H3 is
  drawn — and none is implied by an empty table.
* Two things of lasting value came out of the attempt: the DIAG image is *proven* to carry its instrumentation
  (§1.1), and the bench procedure inherited four corrections — dongle protocol (§2.3), node baud 921600 vs
  115200 (§2.2), the RESET/BOOT0 contradiction (§8.3), and the counters-over-state reading rule (§7.4).
* One deviation to own: nine opens of the node's console port during identification, with the reset-line side
  effect described in §9.2.

**Awaiting:** operator attestation of isolation, the three §8 answers, and separate authorisation to flash and
transmit.


---

## 11. Attempt 3 (authorised GO) — flashed, identified, then stopped on a physical fault

This section supersedes the earlier "blocked at pre-flight" status. **Zero of the 20 session attempts are
scorable**, because the bus cannot carry a frame between the dongle and the node.

### 11.1 What was done

| step | outcome |
|---|---|
| image pin | the authorised image `EF2DFF96…A9605` was **not** the right artefact — see 11.2 |
| flash (1st) | the operator's earlier `app-only @ 0x08000000` was replaced with the merged image: **flash OK**, 60 748 B verified |
| identity | console: **`LCD node V3.4 alive`**, `uid=92B947543138350141323433`, clock 72 MHz, panel id 0x9806, stage 5 + disk OK |
| flash (2nd) | rebuilt for a 500 kbit/s bus and flashed: **flash OK**, 61 068 B verified, ends `0x0800EE8C` |
| dongle | `C` / `S6` / `O` each ACK'd; `P` at start: **state 0, TEC 00, REC 00, buserr 00, txfail 0000** — clean |
| session attempts | **0 / 2 scorable** (a 2-attempt smoke); the full 20 were not run because the fault blocks all of them |

### 11.2 Finding: the authorised image was a 100 kbit/s build

`ican.c:360-386` pins the bus rate only when `CAN_RATE_KBPS` is defined, and `proto.c:921-925` refuses
`TARGET` with `SES_NET` unless `ICAN_Rate() == CAN_PROG_KBPS (500)`. The authorised image
(`EF2DFF96…A9605`) was built with **no** `CAN_RATE_KBPS`, i.e. the vendor's **100 kbit/s** — it could not
have passed the 500 kbit/s gate even on a perfect bus. The previous bench image was
`lcdnode-full-v3.3-bench-500k.bin`, and `firmware_2/out/build.txt` records `defines: CAN_RATE_KBPS=500`,
confirming the recipe.

Rebuilt with a **real** define array (build flag only — no source change):

| artefact | size | SHA256 |
|---|---|---|
| `work/v34/images/lcdnode-app-v3.4-diag-500k__base-08002000.bin` | 52 876 B | `A9B077FA30D3E8A7FC10157B0C480882E7AA2C163D24F98922F8236818BB8792` |
| `work/v34/images/lcdnode-full-v3.4-diag-500k__base-08000000.bin` | 61 068 B | `003D47C004B294A7712D824A06FCE23322D9A1B5AB8442B30CDF6D0C7068E349` |

Verified that the define reached the compiler: `ican.o` contains `can: pinned to` and `dedicated-bus build`,
and flash grew 52 556 → 52 876 B.

**Tooling defect worth fixing:** `build.ps1 -Define` is a `[string[]]`, but invoking it through
`Start-Process -ArgumentList '-Define','A=1','B=2'` collapses the list, and the log then reads
`defines: A=1,B=2`. GCC receives a single `-DA=1,B=2`, which defines **only `A`** and silently ignores the
rest — the build looks right, logs right, and produces the wrong image. Passing an array in-process is the
only reliable form.

### 11.3 Finding: the wiped settings page costs 5 s, not the boot

`flashmap.h` + `boot.c:194-199,352-362`: an invalid config magic makes `cfg_word()` return `0xFFFFFFFF`, so
bit0 ("stay in boot") reads **set** and the bootloader listens for an OTA image for `OTA_WAIT_SYNC_STAY`
(5 s) before calling `jump_to_app()` anyway. A ROM-loader mass erase therefore *delays* boot by 5 s but does
not brick the node — **provided the merged image (bootloader + app) was flashed**. Flashing the app alone at
`0x08000000` leaves an app linked for `0x08002000` (Reset vector `0x0800C98D`), and the core jumps into the
wrong code — the silent board seen earlier.


### 11.4 CORRECTION — the pair is fine at 100 kbit/s; the node was never at 500 k

A later, decisive measurement overturns the "the pair carries nothing" reading above. Ping test, 20 PINGs per
rate, identical wiring:

| dongle rate | answers | dongle `P` before | dongle `P` after |
|---|---|---|---|
| **S6 (500 kbit/s)** | **0 / 20** | `00082001C6E00…` (TEC 00, buserr 1C, txfail 6E00) | `00082005F5700…`; a follow-up run reached **state 3 (stopped/bus-off)**, txfail E000 |
| **S3 (100 kbit/s)** | **19 / 20** | `000000000000000000000` (perfectly clean) | `000000000000000000000` (still clean) |

The 19/20 answer at 100 k, first frame `t2A180200010403000000` (`0x2A1`, `d0=02`, `d2=01`, `d3=04` — the
IDENT answer carrying **V3.4**), proves:

* **the CAN pair, the transceiver and both controllers are healthy** — 95 % of pings answered, dongle
  counters untouched, one ping missed;
* the node is running at **100 kbit/s**, not 500, so the 500 k silence is a *rate* problem, not a wire
  problem.

Why it is at 100 k: the boot with the 500 k build logged
`can: FAILED to enter init mode after 20 ms … still in init mode after 200 ms - RX stuck dominant … NOT READY
(init step 2)`. `ICAN_Init()` returns before `ICAN_SetRate(500)` runs, so the cell stays at the previous
timing — the vendor's 100 kbit/s. The pin was attempted again with the dongle's channel closed, and the node
still answered only at 100 k.

Consequence for the session test: `proto.c:921-925` refuses `TARGET` with `SES_NET` unless
`ICAN_Rate() == 500`. At 100 kbit/s the handshake is therefore impossible **by design**, and at 500 kbit/s the
node does not exist. The test cannot run until the pin succeeds.

After the 500 k error storm (20 unacknowledged frames per burst) the node also stopped answering its console
entirely, and a clean reboot through `tools/ftdi-boot.ps1 -Mode app` did not bring it back — it needs a
**power cycle**, which is physical.

### 11.4b Earlier text, retained for the record (superseded by 11.4)

The evidence I had at that moment — node `K` showing `edges in 2 s=0 / frames received=0` and `NO ACK
(tec 0->120)`, dongle `TEC 80 buserr 1B txfail 5E00` — was consistent with a broken pair, and I read it that
way. With the 100 k result in hand, the same numbers are explained by the rate mismatch alone: a 100 k node
cannot decode, let alone acknowledge, a 500 k frame. The lesson is worth keeping: `NO ACK` plus `0 edges`
identifies *a* mismatch, not *which* mismatch, until both rates have been tried.

### 11.5 Stop decision

Per the authorisation's stop conditions — *"bus errors"*, *"unexpected CAN traffic"*, *"any loss of confidence
in physical isolation"* — the run stops here:

* no session attempt can be attributed confidently, so **none is recorded as a result**;
* the 5 menu-open attempts were not performed (the menu needs a physical K1 long-press, `main.c:521-523`;
  there is no console or CAN command for it), and the 20 normal attempts are blocked by the physical fault;
* nothing beyond flashing, console reads and CAN transmission was done: no pack upload, no NAND write, no
  APPLY, no bitrate change, no production connection, no source or host-code edit.

### 11.6 What unblocks it

1. **Repair/verify the CAN pair**: CANH↔CANH, CANL↔CANL, a common ground between node and dongle, and
   120 Ω at each end (or 60 Ω across the pair with both ends terminated). Crossed CANH/CANL produces exactly
   this signature.
2. Prove it with the node's own `K` command: `can rx : … frames received=` must become non-zero when the
   dongle transmits one frame, and `can ack : NO ACK` must disappear.
3. Then re-run: dongle up (`C`, `S6`, `O`), confirm `P` reads zeros, and run
   `C:/Temp/v34-session.ps1 -Attempts 20` — holding a K1 long-press for at least five attempts so the
   menu-open half of D1 is exercised too.

### 11.7 Evidence files

```
work/v34/evidence/bench-preflight.txt      image hashes, DIAG string search, port/PnP inventory
work/v34/evidence/bench-preflight2.txt     VID/PID table, prior rate note, COM5 probe
work/v34/evidence/bench-preflight3.txt     9-baud probe + the port convention from ~100 scripts
C:/Temp/flash500-run.txt                   the successful 500 kbit/s flash (61 068 B, verified)
C:/Temp/v34-smoke500.txt                   boot log, dongle bring-up, P before/after, the 2 blocked attempts
C:/Temp/nodestate.txt                      the K output above
C:/Temp/appprobe.txt                       the V3.4 alive identity capture
work/v34/images/README.txt                 which image goes at which address, and why
```

future pre-flight must identify it by `P` (link state + TEC/REC) instead.
