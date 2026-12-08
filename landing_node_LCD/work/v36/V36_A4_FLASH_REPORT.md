# A4 — V3.6 500 kbit/s DIAG Flash Report

## RESULT: **PASS (operator-performed) — flashed, booted, lead removed.**
## Wire-level confirmation (IDENT over CAN) is pending: the dongle is currently not answering on 8090.

| item | value |
|---|---|
| image | `work\v36\images\B-500k-diag-full.bin` |
| size / SHA256 | **61 604 B** / **`C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905`** |
| flashed by | **the operator** (A4 handed over after the preflight found physical checks that could not be attested from this workstation) |
| operator's report | *"the firmware is flashed, the node on heartbeat and the lead is removed"* — the node runs the new image; the PROGRAM lead is off again |
| boot/CAN evidence | **not captured yet**: the dongle was unreachable on 8090 when checked (see §4.1), so IDENT `d3 = 0x06` has not been read from the wire |
| flash performed by the agent | **no** — nothing was written from this station |

The five software preflight checks in §1 stand as recorded (image identity, size, full SHA256, provenance
`CAN_RATE_KBPS=500` + `DIAG_TRACE=1`, V3.6 identity, not the 100 k build, host tool and restore copy verified).
§2 (physical checks) and §3 (flash operation) are now closed **by the operator's attestation**, not by my own
observation; §4 (post-flash verification) moves to A5 because it needs the dongle.

---

### 4.1 Why the post-flash wire checks have not run

Two independent probes, minutes apart, both report the dongle absent:

```
GUI  /api/can/status -> {"kbps":100,"slcan":"S3","slcanAlive":false,"connected":false,
                         "link":"none","error":"the dongle did not answer on 192.168.1.52:8090"}
my   GET :8092/      -> {"dongle":"NOT reachable on 8090","host":"192.168.1.52"}
```

The GUI is healthy (its API answers); the **dongle** is not. That is a power/WiFi/socket condition, not a
software one, and it is the documented failure mode of this dongle after a session is closed abruptly: it keeps
the old client and stops answering until it is power-cycled.

Two more things to set once it is back, before any handshake:

1. the GUI is at **100 kbit/s** (`"kbps":100,"slcan":"S3"`) and the node now runs a **500 kbit/s** image — they
   must match: `/api/canrate?kbps=500` (or the CAN doctor's rate selector);
2. the node will look **dead at 100 k** on the new image. That is correct, not a fault.

---

## RESULT (original, superseded by the operator's flash): **NOT DEMONSTRATED — STOPPED AT PREFLIGHT**


Every **software** preflight check passed (image identity, hash, provenance, host-tool state). The flash was **not
attempted**, because three of the mandated physical checks **cannot be established from this workstation** and one
of them is contradicted by evidence in the tree. Per the authorisation's own stop conditions, A4 stops here and
asks.

| | |
|---|---|
| image selected | `work/v36/images/B-500k-diag-full.bin` |
| size | **61 604 B** ✔ matches the required size |
| SHA256 | **`C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905`** ✔ matches the baseline report |
| flash attempted | **no** |
| COM5 opened | **no** (enumeration only — no open, no DTR/RTS driven) |
| COM4 / SLCAN | **no** |
| CAN frames transmitted | **no** |
| node state changed | **no** |
| recovery/downgrade attempted | **no** |

---

## 1. Mandatory preflight — software checks (7 of 7 PASS)

### 1.1 The image

| item | value | verdict |
|---|---|---|
| filename | `work\v36\images\B-500k-diag-full.bin` (merged boot + app) | ✔ |
| size | **61 604 B** | ✔ equals the required 61 604 |
| SHA256 | **`C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905`** | ✔ equals the baseline report `C347E08A…F395905` |
| app half | `B-500k-diag-lcdnode.bin`, 53 412 B, `18E7A087EB034254A1FC5104E33A7E16B362B38683C477720EEAAC9D9D48C557` | ✔ |
| the "other" image, for comparison | `A-100k-diag-full.bin`, 61 304 B, `598043E55DBB5BA514D6826D0C8FA94A730726F7F92F9847B1753CC1ECBB897E` | different size, different hash |

### 1.2 Build provenance (from the build's own log, `build-B-500k-diag.txt`)

```
defines: DIAG_TRACE=1 CAN_RATE_KBPS=500
argv: … arm-none-eabi-gcc.exe -mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD
      -I…\firmware_4\app -I…\firmware_4\shared -I…\vendor-cmsis\CM3\CoreSupport -I…\STM32F10x
      -ffunction-sections -fdata-sections -fno-common -DDIAG_TRACE=1 -DCAN_RATE_KBPS=500
FLASH: 53412 B / 55 KB = 94.84%
RAM:   17688 B / 20 KB = 86.37%
```

* **`CAN_RATE_KBPS=500` present in the actual compiler argv** ✔ (not merely intended)
* **V3.6 identity**: the ELF's IDENT payload immediate is `movw r3, #1537 @ 0x601` (model 1, minor **6**),
  compared with the V3.5 reference which is `movw r3, #1281 @ 0x501` ✔
* **DIAG configuration**: `[SES] state=` present ✔, `fovr=` present ✔
* **merged image**: boot (`4D2294A1…`, 4 913 B, bit-identical to the V3.5 boot loader) + this app, produced by
  `tools\mk-flash-image.ps1` ✔

### 1.3 It is not the 100 kbit/s build

| discriminator | B 500k | A 100k |
|---|---|---|
| `-DCAN_RATE_KBPS=500` in argv | **present** | absent |
| the 500 k-only string `can: pinned to ` in the binary (`ican.c:426-428`, inside `#if CAN_RATE_KBPS != 100`) | **present** | **absent** |
| size / SHA256 | 61 604 / `C347E08A…` | 61 304 / `598043E5…` |

### 1.4 Host tool and restore copy

| item | SHA256 | expected (report) | match |
|---|---|---|---|
| `tools/lcd-can-ident.js` (A1-integrated) | `99FF7C8B0F96F7AC89B4D90DD5C9C0735537DA6B1C71BB3C18D939E419B3568A` | `99FF7C8B…E419B3568A` | **✔** |
| `work/v36/host/lcd-can-ident.pre-a1.js` (restore) | `49F51B4810DE297363FA8B07C0542721B47FCE5DCE83A3B5DA708A6511AB4526` | `49F51B48…11AB4526` | **✔** |

### 1.5 Programming path, inventoried without opening anything

```
port: Communications Port (COM1)   status=OK
port: USB Serial Port (COM5)       status=OK      <- the FTDI lead
GetPortNames(): COM1, COM5                        (enumeration only, no open)
tools\lcd-flash-stm32flash.ps1  12225 B
tools\ftdi-arm.ps1               9662 B
tools\ftdi-flash.ps1            50980 B
stm32flash.exe  present (536 571 B) in tools\ and work\v34\images\
GUI server      2 processes running (they hold the dongle, not COM5)
```

---

## 2. Mandatory preflight — physical checks (**NOT ESTABLISHED** → stop)

| # | check required by A4 | status | why it cannot be established here |
|---|---|---|---|
| P1 | lift controller physically disconnected from the CAN pair | **NOT ESTABLISHED** | a cable state; no camera, no operator, no software observation can prove it. The V3.4 bench report reached the same conclusion: *"physical isolation of the production network… only attestable by a person standing at the bench"* (`work/v34/V34_DIAG_BENCH_REPORT.md:14`) |
| P2 | the maintenance pair holds only the intended node and the dongle | **NOT ESTABLISHED** | same class: bus membership is physical. Earlier today two nodes were on the pair (V3.5 + an older 2.44); whether the second is off now is an operator fact |
| P3 | programming connection identified and wiring verified | **NOT ESTABLISHED, with contrary evidence** | §2.1 |
| P4 | DTR/RTS behaviour known, not guessed | **NOT ESTABLISHED** | §2.2 — two incompatible statements in the tree, plus a script that exists to *brute-force* the answer |
| P5 | avoid unnecessary COM5 opens (an open can reset the STM32) | **RESPECTED** | COM5 was only *enumerated*; never opened in A4 |
| P6 | correct programming procedure for this board and image | **partly known** | `lcd-flash-stm32flash.ps1` documents it (§2.3), but it depends on P3/P4 to be safe |

### 2.1 Evidence that the COM5 lead is not reaching this node

Measured earlier today, before this authorisation, while probing the node console (four rates):

```
COM5 @ 921600 : PING (A5 01 00…)  -> (nothing)
COM5 @ 115200 : PING              -> (nothing)
COM5 @  57600 : PING              -> (nothing)
COM5 @ 500000 : PING              -> (nothing)
idle 1.5 s then CR                -> (no banner, no prompt, not one byte)
```

If the FTDI TX/RX were wired to the node's USART1, a `0xA5`-framed PING would have produced an IDENT answer, and a
reset (which a port open can cause) would have produced the boot banner. **Nothing came back at any rate.** Either
the lead is not attached to this board, or its TX/RX are not the node's UART. Flashing through it would put
DTR/RTS transitions onto a line whose far end is unknown — exactly what A4 §2.5 forbids me to guess about.

I did **not** open COM5 again to narrow this down: opening the FTDI programming port can itself reset the STM32
(A4 §2.6), and the answer would not change the decision — the wiring must be confirmed by a human.

### 2.2 DTR/RTS: three statements in the tree, and a tool that brute-forces it

| source | claim |
|---|---|
| `tools/lcd-flash-stm32flash.ps1:6` | *"our hand-written ROM-loader client arms the chip correctly (**BOOT0 = RTS low, RESET = DTR pulse**)"* |
| `work/v34/V34_DIAG_BENCH_REPORT.md:238-243` | *that is **wrong**; the map the working tools use is **DTR = BOOT0** (low = application, high = ROM loader) and **RTS = RESET** (pulse low)* — and it names which scripts are right and which are wrong |
| `tools/ftdi-arm.ps1:1-16` (called by the flasher to arm the chip) | *"find out which FT232 pin the vendor programmer uses for BOOT0 and for RESET… the vendor tool drives those lines as GPIO through the **D2XX CBUS bit-bang**, which is why nothing of it ever appears on COM5 and **why the COM-port DTR/RTS attempts had no effect**. This script… **brute-forces the wiring**: for every candidate it pulses the reset line and then sends 0x7F; an answer of 0x79 (ACK) or 0x1F (NAK) proves the chip fell into the ROM loader"* |

The flasher arms the chip through D2XX **only if** `ftdi-arm.ps1` succeeds; if it is missing it *"assumes BOOT0 is
already high"* (`:83`) — i.e. it will program with no proof the chip is in the loader. Given the three statements
above, "DTR/RTS behaviour is known" is **false**, and A4 §2.5 says: do not guess.

### 2.3 The procedure that *would* run (documented, not executed)

```
1. arm the chip over D2XX (CBUS bit-bang or DTR/RTS - the pair chosen by probing for 0x79/0x1F)
2. close the D2XX handle (COM and D2XX cannot be open at once on this FT232R)
3. stm32flash -w <image> -v -g 0x08000000 -b 115200 COM5
4. verify, then boot the app and read its 921600 console
```

Address: `-g 0x08000000` starts the **merged** image (boot loader at 0x08000000, app at 0x08002000), which is the
right artefact for this command; `-w` without a mass erase leaves the **bootloader intact**.

---

## 3. Flash operation — **NOT PERFORMED**

| step | status |
|---|---|
| 3.1 record current state before programming | done to the limit allowed (§3.1) |
| 3.2 flash the verified image | **not attempted** (stopped at §2) |
| 3.3–3.6 bootloader / NAND / APPLY / other trees untouched | nothing was touched at all |
| 3.7 programmer output, address range, verification result | **none exists** — nothing was run |

### 3.1 Recorded state of the board (previously authorised observations, **not** re-read in A4)

| item | value | source |
|---|---|---|
| firmware | **V3.5**, IDENT `02 00 01 05 …` (d3 = 5) | CAN capture earlier today (100 kbit/s, dongle) |
| UID | `92 B9 47 54 31 38` + `35 01 41 32` → **`92B947543138350141323433`** | identity request over CAN earlier today |
| floor / flags | floor **1**, flags **0x00** (no OOS, no pictures, rate = 100 k) | same |
| CAN speed | **100 kbit/s** (100 k image: answered at S3, silent at S6) | same |
| pack | not committed (flags bit0 clear) | same |

A fresh reading is **not** possible under A4: it needs the SLCAN dongle (A5) or COM5 (forbidden here).

---

## 4. Post-flash verification — **NOT APPLICABLE**

No flash occurred, so there is no boot log, no version read-back, no UID re-read and no CAN-initialisation
evidence. Deliberately **not** filled with expectations: on this image the expected lines would be
`can: pinned to 500 kbit/s (dedicated-bus build)` and IDENT `d3 = 0x06`, but an expectation is not evidence.


---

## 5. Result and what is needed to proceed

**RESULT: NOT DEMONSTRATED.** The image, its provenance and the host tool are verified; A4's **physical**
preconditions are not met, and one of them (DTR/RTS) is contradicted inside the tree itself.

To finish A4 I need four attestations and one decision. After that the flash is a single command.

| # | needed | from |
|---|---|---|
| 1 | **The lift controller lead is physically removed from the bench pair.** | operator, at the bench |
| 2 | **Exactly one landing node + the dongle are on the maintenance pair**, and nothing else is using the dongle. | operator |
| 3 | **The FTDI PROGRAM lead is attached to the node's PROGRAM header** (TX/RX/GND + BOOT0/RESET) and the node is powered. If the answer is "the lead is not attached / not sure", say so — that alone explains the silent COM5 and I stop again. | operator |
| 4 | **Which DTR/RTS↔BOOT0/RESET mapping is physically true on this lead** — or explicit consent to let `ftdi-arm.ps1` probe for it (it pulses RESET and listens for 0x79/0x1F; it does not program). | operator / consent |
| 5 | **Decision:** run with `ftdi-arm.ps1` arming the chip (it may reset the node once or twice), no retry loop, and `-Baud 115200` only. | you |

For A5 planning, note: **this image is a 500 kbit/s build**, so after a successful flash the node will no longer
answer at 100 kbit/s (FIND flag bit 3 will read "not 100 k"). That is the intent, not a fault — but the GUI bus
selector and the dongle must both move to S6 (500 k) before the node is visible again.

---

## 5.1 Side-effect found before programming: the config page would be wiped

The node's flash map (`firmware_4/boot/flashmap.h:6-36`, STM32F103R8T6 = 64 KB, 1 KB pages):

```
0x08000000  bootloader   8 KB  pages 0..7
0x08002000  application 55 KB  pages 8..62
0x0800FC00  CONFIG PAGE  1 KB  page 63   <- floor, name, vendor packet, generation, layout, map rows
```

The verified merged image is **61 604 B**, i.e. `0x08000000 .. 0x0800F0A3` (pages 0…60). Its vector table is
correct for that base (`SP = 0x20005000`, reset vector `0x08000559` → inside the boot region), and it contains
**boot + app**, so the bootloader is rewritten from verified bytes — but **page 63 is not part of the image**.

`stm32flash` performs a **mass erase** unless `-e <pages>` is given, and `tools/lcd-flash-stm32flash.ps1` issues
**no `-e`** (its command is `-w <image> -v -g 0x08000000 -b 115200 COM5`). Therefore the vetted tool, as it stands,
would:

| consequence | detail |
|---|---|
| node boots V3.6 500 k | yes, as intended |
| **floor 1 → 0** | the config page is erased. A floor-0 node **still answers a broadcast FIND** (`if (want == 0 \|\| want == fl)`, `proto.c:1297`) **and always answers the identity request** (`proto.c:1200` — that branch has no floor test at all). It only stops answering a *targeted* floor-N query (N≠0), which is why the doctor's default per-floor scan (`--from 1`) would not list it — `--all` (one broadcast) still finds it. |
| **sessions/uploads are unaffected** | TARGET selects the board by **UID tag** and the session is **UID-authenticated**; the floor plays no part in it. Losing the floor therefore does **not** block A5/A6 in any way |
| **node name lost** | same page (display/menu only) |
| **vendor ee_packet lost** | `CFG_W_VENDOR` lives at word 0 of the same page |
| generation back to 0 | harmless for the session test (a fresh generation is valid) |
| UID `92B947543138350141323433` | **unaffected** — silicon ROM, not flash |

> **Correction to an earlier line in this report.** The first version of this section said a floor-0 node "stays
> silent in FIND, so A5 would see nothing at floor 1". That was wrong, and the operator was right to challenge it:
> source says `want == 0` (broadcast) is answered by every node, and the identity request is not floor-gated at
> all. What may still be lost by a mass erase is the *commissioning* data (floor, name, vendor packet) — not
> reachability and not the session.

### Handover: the operator flashes it (decision taken)

| item | value |
|---|---|
| **image to flash** | `D:\Projects\Autinor\landing_node_LCD\work\v36\images\B-500k-diag-full.bin` |
| size | **61 604 B** |
| SHA256 | **`C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905`** |
| command (vetted tool, mass erase) | `powershell -File tools\lcd-flash-stm32flash.ps1 -Image work\v36\images\B-500k-diag-full.bin -Port COM5` |
| command (same image, keep page 63) | `powershell -File tools\ftdi-arm.ps1 -LeaveArmed` then `tools\stm32flash.exe -e 61 -w work\v36\images\B-500k-diag-full.bin -v -g 0x08000000 -b 115200 COM5` |

**Either erase policy is acceptable for the diagnostic.** The session is UID-authenticated and TARGET selects by
UID tag, so the commissioning data on page 63 is a convenience, not a prerequisite. Mass erase is the
better-trodden path; `-e 61` keeps floor/name if it is worth the less-travelled command.

What to expect afterwards — and what to report back:

1. IDENT answers **`02 00 01 06 …`** → `v3.6`, and only at **500 kbit/s** (the dongle must be at S6; at 100 k the
   node will look dead, which is correct for this image).
2. A **broadcast** FIND still answers, with floor `0` if page 63 was erased (`--all` in the doctor; the per-floor
   scan `--from 1` will not list it).
3. The **identity request** returns the same UID: `92B947543138350141323433` — it is silicon ROM.
4. Boot console (921600) should contain `can: pinned to 500 kbit/s (dedicated-bus build)`. If it contains
   `can: FAILED to pin 500 kbit/s` or `can: NOT READY`, stop: the bus was not idle at the 7.2 s boot moment and the
   run would be meaningless until a clean re-boot.

**No flash has been performed by me. A4 remains open until the operator's result is recorded here.**


---

## 6. Boundary — respected

| not authorised under A4 | status |
|---|---|
| A5 — COM4 / SLCAN ownership | not taken: the dongle was never opened, the GUI was left running |
| A6 — PING / TARGET / UID_LO / UID_HI / session matrix | not transmitted |
| graphic upload, BEGIN / DATA / END / APPLY | not performed |
| firmware downgrade | not attempted |
| firmware source or GUI changes | none |
| controller wiring / normal iCAN behaviour | untouched |
| **flashing** | **not performed** — stopped at preflight |

---

## 7. Evidence files

| artefact | where |
|---|---|
| preflight transcript (7/7 software checks, hashes, ports, processes) | `C:\Temp\a4_preflight.txt` |
| build log of the image being flashed | `work\v36\images\build-B-500k-diag.txt` |
| merge log | `work\v36\images\merge-B-500k-diag.txt` |
| the image itself | `work\v36\images\B-500k-diag-full.bin` |
| DTR/RTS contradiction, in-tree | `tools\lcd-flash-stm32flash.ps1:6`, `work\v34\V34_DIAG_BENCH_REPORT.md:238-243`, `tools\ftdi-arm.ps1:1-16` |
| COM5 silence measurement | `C:\Temp\ping5.txt` (`921600/115200/57600/500000 → (nothing)`) |

