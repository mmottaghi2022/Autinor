# CAN-H data map - what the controller and the nodes exchange

Status: **the frame set and field layouts come from the recovered 4.23 image; the
per-installation answers (which board is which node, which class actually carries what) are
still to be measured on the rig.** Companion to `docs\ican-can-buses.md` (identifiers,
byte tables, evidence) and `tools\README.md` (§ Capturing CAN-H - the commands).

Tags as in the other notes: **[verified]** = read out of the image with an address,
*[inferred]* = the code supports it but it was not seen on a live bus, **[open]** = only a
capture can settle it.

---

## 1. The exchange the image defines [verified]

One controller, one horizontal pair, one node number per box. Per node: the controller sends
the status and auxiliary class every 100 ms, sends a command when something changes, and the
node answers in the same status class or in one of the node report classes:

| ID | DLC | Direction | Name | When |
|---|---|---|---|---|
| `0x300 + n - 1` (`0x300`..`0x30F`) | 7 | controller <-> node | `H_STATUS7` | every 100 ms |
| `0x310 + n - 1` (`0x310`..`0x31F`) | 5 | controller -> node | `H_CMD5` | on change, repeated 3x |
| `0x380 + n - 1` (`0x380`..`0x38F`) | 5 | controller -> node | `H_AUX5` | every 100 ms |
| `0x320`..`0x37F`, `0x390`, `0x3B0`, `0x3C0` | - | node -> controller | `H_RX32`..`H_RX3C` | node reports |
| `0x3A0 + n - 1` | 8 | both | `H_SERVICE` | service / broadcast |
| `0x170`..`0x19F` | 4 | node -> controller | `H_REG` | 3 x 16-node registration window |

`n` is **1-based**: `id = class_base - 1 + node`, so node 1 = `0x300`/`0x310`/`0x380`,
node 16 = `0x30F`/`0x31F`/`0x38F`.

Field layouts are in `docs\ican-can-buses.md` §4.3 (`H_STATUS7` flags + `MODE` + signed
`VALUE` + 16-bit `STATUS` + `ERCAN` + `ALIVE`; `H_CMD5` 16-level call bitmap; `H_AUX5`
status/approach/recall-level). `node tools\can\ican-can.js --ids` prints the whole table and
`--decode <id> <bytes...>` turns one captured frame into named fields.

What this means for a two-board rig, and it is the part that decides the whole capture:

* **The identifier carries the node number, so `0x300+n` is node `n`'s own status page.** §4.3
  lists `H_STATUS7` as *both directions*: it is the class 4.23 transmits (`0x19F0C`,
  `addw r0,r0,#0x2FF`, DLC 7) and also the page a node fills in, with its own `ERCAN` and an
  `ALIVE` that increments on every transmission. Which transmitter a captured frame belongs to
  is therefore decided by the byte roles, not by the identifier - and two controllers on the
  same pair must use **different node numbers**, overlapping ones are indistinguishable on the
  wire.
* **There is no peer-to-peer data in 4.23.** A node cannot read another node's position; if it
  is needed, the controller repeats it inside `H_CMD5` / `H_AUX5`. So "data between the two
  boards" is either controller-to-node traffic that both boards can hear, or a frame class
  the image does not contain (see §3).
* **Commands are per node, not broadcast** (`H_CMD5` carries a bitmap for one node at a time);
  the only broadcast is the `0x3A0` alias for `0x40..0x7F`.

---

## 2. Reading a capture back to this map

`tools\can\can-capture.js report <log>` already classifies every payload byte, which is
enough to identify direction without a second probe:

| what you see | what it means |
|---|---|
| last byte increments by 1 on every frame | the transmitter announces itself - this ID is a **beacon**, its node number is the sender |
| payload constant between events, 3 identical frames in a row | an **order** (`H_CMD5` repeats 3x) |
| payload seen once per event, no period | an **event / report** frame |
| ID absent from the table above | not in the recovered map - see §3 |

Checklist this closes, in the order the captures are taken (commands in `tools\README.md`):

- [ ] Which node numbers exist, and does each board own a distinct range? (report section *CAN-H node matrix*)
- [ ] Is `H_STATUS7` the 100 ms beacon, and do `STATUS` / `VALUE` follow the lift? (`can-h-travel`)
- [ ] Does a landing call change `H_CMD5`'s bitmap, one node at a time? (`can-h-landing`)
- [ ] Does the node answer in `0x32x`..`0x39x`, or is `H_AUX5` the only reply? (`diff` idle vs landing)
- [ ] Does `H_REG` (`0x170..0x19F`, DLC 4) appear at power-up, and which node claims it? (`can-h-powerup`)
- [ ] Is `ERCAN` in `H_STATUS7` non-zero while the bus is quiet? (compare with `ERCANV`/`ERCANH`, `iCan.vpc` `0x8D8`/`0x8D9`)

---

## 3. The two boards, and what would prove inter-controller traffic [open]

The image only contains the controller-to-node protocol, so a second controller on the same
pair is one of two things and the capture decides which:

1. **Both boards talk to the nodes** (two masters, or one master plus one spare that still
   polls). Both transmit the same classes; the node matrix shows two node numbers answering
   in `0x300+n`, and the remaining question is which board owns which number - answered by
   powering one board at a time (`can-h-powerup` with the other board unplugged).
2. **One board is configured as a node** (landing/car box role, `BOUPAL`/`BOUCAB` = `BUS 1B`).
   It then answers in `0x32x`..`0x39x` and never transmits `0x300`/`0x310`, which shows up in
   the capture as a class that only ever appears as a reply.

`PcCan2.par` filters `0x4xx`, `0x5xx` and `0xFxx` even though the 4.23 image only uses
`0x3xx` (`docs\ican-can-buses.md` §2.4 / §7.5). Anything captured in those ranges is the
inter-controller / group traffic missing from the sources - `can-capture.js` lists them as
**unclassified identifiers** with their byte roles, which is the starting point for a layout.

---

## 4. Where the node role is configured [verified]

A car or landing box only sees the traffic of the bus it is wired to, and the controller is
told which that is, in `iCan.vpc`:

| Param | Addr | Values |
|---|---|---|
| `BOUPAL` | `0x000E` | `000=BUS 1B`, `001=BUS 2B`, `002=FIL 1B`, `003=FIL 2B` |
| `BOUCAB` | `0x000F` | `000=BUS`, `001=FIL`, `002=UNPEND` |
| `ERCANV` / `ERCANH` | `0x08D8` / `0x08D9` | error counters per channel |

Before comparing captures, note the `BOUPAL`/`BOUCAB` values of the board being captured: a
landing box set to `FIL 1B` (discrete wire) sends nothing on CAN-H at all, which looks exactly
like a dead node.

---

## 5. Reproducing the map on the rig

```powershell
# 1. adapter on CAN-H: CANH/CANL/GND, 120 ohm at both ends, 100 kbit/s
powershell -ExecutionPolicy Bypass -File tools\can\cansniff.ps1 -Port COM3 -Seconds 30 -OutName can-h-idle.log
# 2. one landing call, 3. one car call, 4. doors, 5. one floor, 6. second board power-up
node tools\can\can-capture.js report tools\out\can-h-idle.log
node tools\can\can-capture.js diff  tools\out\can-h-idle.log tools\out\can-h-landing.log
```

Fill the results back into this file (per-installation facts) and into
`docs\ican-can-buses.md` §5 (per-protocol facts). Until then every entry marked **[open]**
stays open - nothing here is a measurement.

### 5.1 The adapter on this bench: the ESP32-S3 dongle

The USB-CAN dongle under test is a self-built ESP32-S3 board (`firmware\can_dongle`), not a
CANable: it runs an SLCAN firmware on the chip's own CAN controller (TWAI) and appears as a
CDC port, so `cansniff.ps1` drives it exactly like a commercial adapter. Two habits matter
with it:

* **Find the bit rate before trusting a blank capture.** `slcan-probe.ps1` opens the port,
  asks for the firmware version, then sweeps the SLCAN bit rates and prints the frame count
  and identifiers it saw at each one. A silent bus, a swapped `CANH`/`CANL` pair and a wrong
  bit rate are indistinguishable in a capture, and only one of them is fixed by `-Bitrate`.
* **DTR/RTS must stay deasserted.** On the ESP32-S3 those two CDC control lines are the reset
  and boot-strap inputs; a host that asserts both holds the dongle in reset, which looks like
  a dead adapter. `cansniff.ps1` no longer asserts them.

If the board's transceiver pins are unknown, the firmware's `A` command sweeps the safe
ESP32-S3 GPIOs in **listen-only** mode (it never transmits, so it cannot disturb a live bus)
and reports the ones that see traffic; `slcan-probe.ps1 -PinScan` prints that report.

### 5.2 The dongle's real pins, and the first capture (bench, 2026-11-03)

The dongle is a self-built ESP32-S3 board; its schematic/PCB (`Dongle_kicad.kicad_pcb`, Altium
import) puts the CAN transceiver on:

| Net | ESP32-S3-WROOM pad | GPIO | role |
|---|---|---|---|
| `CAN_TX` | 18 | **GPIO10** | TWAI TX -> transceiver TXD |
| `CAN_RX` | 17 | **GPIO9** | TWAI RX <- transceiver RXD |

(The serial pair is separate - that is what pads 36/37 `RXD0`/`TXD0` are for.) Driving
GPIO4/GPIO5 instead - the firmware's original default - produced a completely silent adapter:
no frames, no acknowledge, `ERCANV = 0` on the board.

With the right pins, 100 kbit/s, `cansniff.ps1 -Seconds 20`:

```
frames 87   identifiers 16   span 11.96 s   bus load ~0.9 %
TEC 0  REC 0  (our own 0x13 test frame was acknowledged)
```

| ID | DLC | rate | payload |
|---|---|---|---|
| `0x010` | 8 | 1 Hz | `00 32 00 06 82 A0 98 80` |
| `0x01F` | 2 | 0.25 Hz | `00 00` |
| `0x023` | 3 | 1 Hz | `40 26 0C` |
| `0x024`, `0x02C`, `0x02D`, `0x031`..`0x037`, `0x0B0` | 8 | 0.25 Hz | mostly constant, all-zero |
| `0x03D` | 8 | **32 Hz** | `0F 00 00 00 C5 50 00 30`, `FF FF FF FF 15 50 00 30`, `FF FF FF FF 25 50 00 30` |
| `0x0E0` | 8 | 1 Hz | `80 03 00 FD 01 00 00 00` |

**This is not the 4.23 identifier map.** The recovered image documents CAN-V as
`0x13`..`0x19` + `0x280`/`0x290` (§2.3), and CAN-H as `0x300`..`0x3CF` (§2.2); the board
actually on the bench (`ICAN-V4.29 191025`) emits `0x010`..`0x0E0`. 14 of the 16 identifiers
are therefore unclassified by `ican-can.js`, which is exactly the `[open]` case described in
§3 - the live firmware is newer than the image the map came from.

`0x010` and `0x01F` are *mis*classified as `V_FIXED` node 1 / node 16 only because
`ican-can.js` treats `0x10`..`0x1F` as fixed device slots; on this bus they are 1 Hz beacons.



