# CAN-V on a live lift - what the wire actually carries

Status: **first capture from a real, working installation** (2026-11-07, `ICAN-V4.28 190712`).
The recovered 4.23 image in `docs\ican-can-buses.md` describes a *different* identifier space
(`0x13`..`0x19`, `0x300`..`0x3CF`); the board on site speaks `0x010`..`0x0E0`, so this file is a
behavioural map, not a decompilation: every claim below comes from correlating frame changes with
an action somebody performed on the lift.

Companion files: `docs\ican-can-buses.md` (identifiers from the image), `docs\ican-can-h-map.md`
(what is still unmeasured), `docs\ican-serial-protocol.md` (the RS-232 side).

---

## 1. How the bus is reached

The dongle (`firmware\can_dongle`, ESP32-S3 + TWAI) serves its WiFi address on two ports:

| Port | What | Used by |
|---|---|---|
| 8089 | the iCAN RS-232 byte stream, STX..ETX framing | parameters / variables / live / menu tabs |
| 8090 | **SLCAN** (`C`, `S3`, `O`, then `t<id><dlc><data>` lines) = the CAN bus | CAN tabs, `cansniff.ps1 -NetHost` |

Each listener accepts **one client**, so a sniffer and the web GUI cannot both read the bus.
Two ways out, both in this repo:

```powershell
# a) exclusive capture, GUI stopped, full candump-quality log
powershell -File tools\stop-gui.ps1
powershell -File tools\can\cansniff.ps1 -NetHost auto -Seconds 600 -OutName lift-can.log
node tools\can\can-capture.js report tools\out\lift-can.log

# b) follow the bus *through* the running GUI (no restart, no cable)
powershell -File tools\can\can-trace.ps1 -Minutes 5 -OutName lift-trace.log
```

(b) works because the GUI keeps every **payload change** in memory (`/api/cantrace`) and shows the
decoded snapshot (`/api/monitor`), so polling the GUI is enough.

---

## 2. The frame set [verified on the live bus]

19 identifiers, 100 kbit/s, ~0.4 % bus load at rest (1837 frames in 600 s).

| ID | DLC | rate | role |
|---|---|---|---|
| `0x010` | 8 | 1 Hz, faster on events | **car status**: b0/b1 = current floor, b2/b3/b4 = door+motion flags, b5 = alive counter, b7 = flag |
| `0x01F` | 2 | 0.1 Hz | b0 = the same floor, reported by a second box |
| `0x023` | 3 | 1 Hz | car flags: b0 low nibble tracks the step, b1 bit0 toggles, b2 bit0 = idle, bits 4/5 move with travel and doors |
| `0x02C` | 8 | 1 Hz | **car calls**: b0 bit *n* = floor *n* |
| `0x034` | 8 | 0.2 Hz | **landing calls**: b0 bit *n* = floor *n* |
| `0x036` | 8 | 0.3 Hz | b0 repeats `0x02C` at the same instant (echo or second controller) |
| `0x03D` | 8 | 0.3 Hz, bursts | handshake: `FF FF FF FF 15` <-> `0F 00 00 00 C5` <-> `FF FF FF FF 25` (node mask + command code) |
| `0x0E0` | 8 | 1 Hz | constant `80 03 00 FD 01 00 00 00` - beacon of another box |
| `0x020` `0x021` `0x024` `0x02D` `0x031` `0x032` `0x033` `0x035` `0x037` `0x0B0` | 8 | 0.2 Hz | constant all-zero: idle landing nodes, "no call" |
| `0x01D` | 1 | 0.2 Hz | constant `03` |

### 2.1 Proof for the floor byte [verified]

Two independent frames carry it, and it steps exactly when the car arrives:

| t (s from capture start) | `0x010` | `0x01F` | action reported by the operator |
|---|---|---|---|
| 0.0 | `00 00 08 06 …` | `00 00` | car at floor 0, doors closed |
| 10.784 | `01 01 12 06 …` | `01 00` | **arrived at floor 1** |
| 33.308 | `02 02 12 06 …` | (0x01F follows) | **arrived at floor 2** |
| 65.918 | `00 00 14 06 …` | `00 00` | back at floor 0 |
| 91.138 | `01 01 12 06 …` | `01 00` | at floor 1 (where it stayed) |

`b0` and `b1` of `0x010` held the same value in every capture (≈8 000 frames), so the floor is
read from `b0`; `b1` is kept as a cross-check, and `0x01F` b0 as a third opinion.

### 2.2 Proof for call registration [verified]

`0x02C` b0 is a 4-bit map, bit *n* = floor *n*:

```
t+3.937    02C  b0 = 0x02     one call: F1
t+16.468   02C  b0 = 0x00     cleared - the car took it at the arrival above
t+26.774   02C  b0 = 0x0C     two calls: F2 + F3
t+29.260   02C  b0 = 0x07     F0 + F1 + F2
t+107.923  02C  b0 = 0x00     all served
```

`0x034` follows the same encoding ~1 s later (landing side), `0x036` repeats `0x02C` exactly.

### 2.3 Still open - and the answer that arrived afterwards

**The landing-node source (`docs\ican-canio-node.md`) settled most of this**: `0x010` D4 bits 4/5
are a *transmitted* up/down pair, `0x02C`/`0x02D` are landing **LED maps** (a lit button = the
registered call), `0x031`/`0x024` are car-panel LED maps, and `0x023` is the **door command**
(`0x01`/`0x02`/`0x08`/`0x10` = close/open east, close/open west). Read the two files together; the
paragraphs below are what was unknown before that source was available.

* Which bit of `0x023` b2 is "door open" and which is "moving". The values seen are
  `0x0E`/`0x0F`/`0x1E`/`0x2E`; bit 0 clears while a call is being served and bits 4/5 alternate,
  but a labelled step-by-step run is needed to name them.
* Why `0x02C` b0 sometimes alternated `0x07` <-> `0x0F` every ~0.9 s. Two transmitters on one
  identifier is the likely cause (a duplicate node number looks exactly like this; see
  `docs\ican-can-h-map.md` §1).
* Whether `0x03D` b4 (`0x15`/`0x25`/`0xC5`) selects a direction or a frame class.

The way to close them is one action at a time with the change trace running
(`tools\can\can-trace.ps1` or `tools\out\can-step.ps1`): each press then appears as a dated line.

---

## 3. The serial line is poll-only [verified]

Two passive listens on the WiFi bridge (TCP 8089), 7 minutes each, with the lift being operated
around them, received **0 bytes**. The controller never speaks on its own: it answers a master and
nothing else, exactly as `docs\ican-serial-protocol.md` §1 states. Consequences:

* a "serial sniffer" must also be the master (or sit physically on the pair, `tools\ican-tap.ps1`);
* any GUI value only changes because the GUI asked for it, which is why the page refreshes on a
  timer instead of waiting for an event.

---

## 4. What the GUI does with this

| Piece | Endpoint | Behaviour |
|---|---|---|
| lift display | `/api/monitor` | floor + direction (derived), car/landing call chips, the raw `0x010`/`0x023` payloads and the age of the last change |
| change log | `/api/cantrace?since=N` | every payload change with wall-clock time and a monotonic `n` |
| live refresh | `Live` button | parameters every 20 s, variables every 60 s, LCD menu every 3 s |

The 20 s step for parameters is not arbitrary: the parameter page is 64 blocks of 16 bytes over a
9600 baud half-duplex line, ~5 s per read, so a shorter period would starve the other tabs. The
LCD menu is free because its structure comes from the firmware image and its values from the
buffers already in memory.
