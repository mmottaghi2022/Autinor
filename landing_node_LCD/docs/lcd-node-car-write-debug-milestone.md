# Milestone — car write debug (BTN jack, landing calls, arrow input)

Status: 2026-11-22. Firmware **V2.41**. This file exists so the trace of the *write* side of the node — the
landing call buttons, their lamps and the arrow input — does not get lost again behind the display work.

---

## 1. What the node writes on CAN (the contract)

From `docs/lcd-node-protocol.md` §2 and the vendor firmware (`ican.c: ICAN_SendButtonE`):

| frame | direction | meaning |
|---|---|---|
| **`0x040 + n`** | node → controller | **landing call button**, DLC 1, data `1` = up, `2` = down, `3` = both. `n` is the node's floor ("node address" in the menu, `config.h: floor_base`, 0..63) |
| `0x02C` | controller → node | **landing call lamp — UP**, DLC 8, bit `n` = floor `n` (byte `n/8`, bit `n%8`) |
| `0x02D` | controller → node | **landing call lamp — DOWN**, same bitmap |
| `0x2A2` | controller → node | assigned-stops bitmask (the NEXT box) |
| `0x010` | controller → node | the floor/CREP frame the display paints |
| `0x7E0` / `0x7E1` | doctor → node / node → doctor | V2.40 CAN doctor request/answer (floor, version, flags, TEC/REC) |

The echo is what lights the button: `proto.c` sets `g_scene.callUp` / `callDn` from `0x02C` / `0x02D`, and
`main.c` drives the lamp outputs from those two flags.

## 2. The hardware (docs\hw\pinout-hardware-vs-firmware.md)

`BTN` = 4-pin terminal (`TERM 4R`):

| pin | net | function |
|---|---|---|
| 1 | `BTN1` | UP call wire — read through opto `U9` (PC817), lamp sunk by `Q1` |
| 2 | `BTN2` | DOWN call wire — read through opto `U10`, lamp sunk by `Q3` |
| 3 | `VHH` | raw 24 V (bridge output, not regulated) |
| 4 | `0` | supply reference of the button/lamp circuit |

| MCU | net | note |
|---|---|---|
| PA6 | `BTN1I` | UP read (idle **high**, pulled by `R9` 4.7 K; low while the contact is closed) |
| PA3 | `BTN2I` | DOWN read (same, `R17`) |
| PA5 | `BTN1O` | UP **lamp drive** → `R11` 2.2 K → `Q1` base |
| PA2 | `BTN2O` | DOWN **lamp drive** → `R18` 2.2 K → `Q3` base |
| PA0 | `CREPI` | CREP input from the PROGRAM jack (`U8`, `R6` 47 K↑), TIM2_CH1 capture |

`Earth` is **not** `GND` (isolated CREP return). Bridging a call wire to `0` closes the loop through the
opto's LED, which is why "U with 0" reads low on PA6.

## 3. The bug that made it dead (fixed in V2.41)

`ican.c: ICAN_SendButton()` built the identifier as `TIR = floor_base << 21`, i.e. **StdId = the bare floor**
(`0x003` for floor 3), while the controller listens on **`0x040 + n`**. Consequences, all of them observed
from the outside as "the BTN jack does not work":

* the call frame left the node on an identifier nobody reads → **no call registered**;
* therefore **no echo** (`0x02C`/`0x02D`) → `g_scene.callUp/callDn` never set → **the button lamp never lit**;
* nothing in the log said so, because the frame really was transmitted (TXOK set).

Fixed:

```c
CAN1->sTxMailBox[0].TIR = ((uint32_t)(0x40U + (floor_base & 0x3FU)) << 21);
```

Two further traps, documented rather than "fixed":

* `ICAN_SendButton()` returns early when `floor_base == 0`: a node whose **node address was never set in the
  menu sends nothing at all**. The CAN doctor (V2.40) now reports that floor as `0`, so an unconfigured node
  is visible from the bus instead of silent.
* **The dedicated-bus build must never be installed where iCAN lives.** `-Define CAN_RATE_KBPS=500` pins CAN1
  to 500 kbit/s for bench uploads; the call feature needs the controller, which runs the bus at 100 kbit/s.
  The field image is the plain build (no define); the bench build prints `can: pinned to 500 kbit/s` on the
  console so the two cannot be confused.

## 4. How to test it

* **Without a button**: console key **`J`** (V2.41) sends the call by hand —
  `call: floor 3 -> id 0x43 mask 3` — and the frame can be watched on the pair with the dongle
  (`tools\lcd-can-doctor.js` or any trace). With `floor_base = 0` the same key says so and sends nothing.
* **With the real jack**: bridge `BTN1`↔`0` → up call; `BTN2`↔`0` → down call. Debounce is
  `CALL_DEBOUNCE_MS` in `uio.c` (a level must hold; V2.23 replaced a 6-poll counter that fired on a bouncy
  contact inside the menu's tight loop). One frame per *change* of the mask, so holding the button does not
  flood the bus.
* **With the controller connected**: after the call registers, iCAN echoes `0x02C`/`0x02D`; the node prints
  `can 02C: call lamp UP on` and PA5/PA2 drive `Q1`/`Q3`. If the call registers but the lamp stays dark, the
  echo parse (byte `n/8`, bit `n%8`) or the lamp drive is the suspect, not the button.
* **Shaft-wide**: `node tools\lcd-can-doctor.js --floors 16` lists every node with its floor, version,
  content flags, uptime and TEC/REC, and names the floors that stayed silent — so a dead node or a broken
  segment is distinguishable from a node that simply has no floor set.

## 5. Open items (kept on purpose, so the trace is not lost)

1. **Arrow input.** Two of the BTN-jack wires double as an **analogue arrow input when the CREP signal is
   present on the PROGRAM jack** (U = up arrow, D = down arrow, 24 V reference). The firmware has the CREP
   hook (`PA0` = TIM2_CH1 capture) but the analogue path needs the ADC channel that those pins feed on the
   second jack variant. Not implemented here: the ADC channel mapping per variant must be confirmed against
   the schematic first — writing it from assumption would break the 24 V isolation.
2. **Vendor comparison.** `ICAN_SendButtonE` in the vendor decompile should be compared line by line with
   `ican.c: ICAN_SendButton()`: identifier, DLC, whether it re-sends while the contact is held, and whether
   it sends a *release* frame with data 0. Ours sends only on change; if the controller expects a release
   frame the call may latch.
3. **Lamp polarity measured, not yet proven on a board with a lamp**: `UIO_Led()` drives the pin high to sink
   the lamp through `Q1`/`Q3` (per the schematic).
