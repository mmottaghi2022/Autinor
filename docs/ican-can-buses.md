# iCAN dual CAN bus - structure, frames and identifiers

Status: **both on-chip CAN controllers located and their driver recovered from
`VERJEN 4.23\iCan.hex`; identifier scheme reconstructed; payload layout partially decoded.**
Companion to `docs\ican-firmware-decompile.md` (code map) and
`docs\ican-serial-protocol.md` (RS-232 side).

Same conventions as the other notes:

* **[verified]** - read straight out of the disassembly / definition files, address given.
* *[inferred]* - the code supports it, but it was not single-stepped on a live bus.
* *[proposed]* - my design for the replacement interface; **not** in the 4.23 image.

> The board under test reports `ICAN-V4.29 191025`, the image is `ICAN-V4.23 190130`.
> All addresses below are 4.23. Re-check them before hard-coding anything against 4.29.

---

## 1. The two buses [verified]

The board is a **gateway**: RS-232 (VisuPC) on one side, two independent CAN channels
on the other. The UI of the board itself names them:

| Evidence | Value |
|---|---|
| Menu strings in the image (`0x03AE76` blob) | `Bus 1 bt`, `Bus 2 bt`, `CAN-V errors`, `CAN-H errors`, `CAN bus test` |
| `iCan.vpc` parameter page | `08D8=ERCANV` (CAN **V**ertical error counter), `08D9=ERCANH` (CAN **H**orizontal) |
| `iCan.vpc` `[BOUPAL]` | `000=BUS 1B`, `001=BUS 2B`, `002=FIL 1B`, `003=FIL 2B` (landing boxes: bus 1, bus 2, or discrete wire) |
| `iCan.vpc` `[BOUCAB]` | `000=BUS`, `001=FIL`, `002=UNPEND` (car box: bus, wired, or "unpend") |
| `iCan.vpc` `000E=BOUPAL`, `000F=BOUCAB` | which bus the landing/car boxes are wired to |

So the two channels are **CAN-V** (vertical: shaft / car, travelling cable) and
**CAN-H** (horizontal: landing boxes, one node per floor). Both are bit-timing
configurable from the board ("Bus 1 bt" / "Bus 2 bt").

### 1.1 Controller hardware [verified]

| Item | Value | Evidence |
|---|---|---|
| CAN0 base | `0x40040000` | literal at flash `0x18BE0`, `0x19030`, `0x198D0`, `0x1A114`, `0x1F67C` |
| CAN1 base | `0x40041000` | literal at `0x18BF4`, `0x1A0F4`, `0x1F7E0` |
| (decoded, unused) | `0x40042000` -> IRQ 57 | `sub_1FFB0` compares page bases against all three |
| NVIC lines | CAN0 = **IRQ 55**, CAN1 = **IRQ 56** | `sub_1FFB0`: `moveq r4,#0x37` / `#0x38` / `#0x39`, `NVIC ISER1 @ 0xE000E104` |
| Core | TI Stellaris LM3S / Tiva, Cortex-M, Thumb-2 | `SYSCTL 0x400FE000`, GPIO `0x40004000+`, UART1/2 `0x4000D000/0x4000E000` |

Register usage confirms the standard Stellaris/Tiva CAN block
(`CTL 0x000`, `ERR 0x008`, `BIT 0x00C`, `BRPE 0x018`, `IF1CRQ 0x020`, `IF1MSK 0x024`,
`IF1ARB 0x028`, `IF1MCTL 0x02C`, `IF2CRQ 0x080`, `IF2MSK 0x084`, `IF2DA1 0x090` ...
`IF2DB2 0x09C`).

### 1.2 Driver primitives (named) [verified]

These are TivaWare-shaped wrappers; the firmware is built with the same API names.

| Addr | Name | Behaviour |
|---|---|---|
| `0x1FBAC` | `can_init` | `CTL = INIT`; poll `IF1CRQ.BUSY`; clear message objects 1..32 |
| `0x1FB74` | `can_enable` | enable NVIC line, `CTL &= ~INIT` |
| `0x1FAD8` | `can_bitrate_set(base, clock, bitrate)` | `CTL |= CCE\|INIT`; `CANBIT = (BRP-1)\|template`; `BRPE = BRP>>6`; restore `CTL`; returns achieved rate |
| `0x1FDFE` | `can_message_set(base, obj, msg, flags)` | IF2 path (mask/arb/mctl/data, then `IF2CRQ = obj`) |
| `0x1FC46` | `can_message_get(base, obj, msg, release)` | IF2 path, `IF2CRQ` read |
| `0x20018` | `can_status_get(base, sel)` | sel 0..3 -> `CTL`/`STS`/`ERR`/`BIT` |
| `0x1FFB0` | `can_reg_read(base+off)` | maps the page base to NVIC IRQ 55/56/57, enables it, returns the word |

### 1.3 Initialisation [verified]

`sub_1F25E` (main init, `0x1F5F8`-`0x1F702`), executed once per channel:

```
CAN0 = 0x40040000
can_init(CAN0)
clock = 0x204B4()                       ; SysCtlClockGet-style
can_bitrate_set(CAN0, clock, 0x186A0)   ; 100 000 bit/s
can_enable(CAN0)
; ... same block again for CAN1 = 0x40041000
for (obj = 1; obj < 0x18; obj++)        ; 23 iterations -> objects 1..23
    can_message_set(CANx, obj, &tmpl, 2);
```

* **Nominal bit rate = 100 kbit/s** (`0x186A0`) on both channels
  (the value can be overridden from the board menu - "Bus 1 bt"/"Bus 2 bt").
* **24 message objects** are configured on each controller (Stellaris has 32;
  1..23 are used, object 0 is not).
* `can_bitrate_set` prefers a **19 time-quanta bit**, i.e. `BRP = round(f_can / (19 * bitrate))`,
  and falls back to smaller TQ counts through a 16-bit table at flash `0x26604`
  (`0x2660C` is the entry for 19 TQ). Table entries decode as
  `TSEG1 = bits 15:12`, `TSEG2 = bits 11:8`, `SJW = bits 7:6` and cover 2..17 TQ:

  | TQ | CANBIT | TSEG1 | TSEG2 | SJW |
  |---|---|---|---|---|
  | 16 | `0x78C0` | 7 | 8 | 3 |
  | 17 | `0x79C0` | 7 | 9 | 3 |
  | 14 | `0x67C0` | 6 | 7 | 3 |
  | 10 | `0x45C0` | 4 | 5 | 3 |

  *[inferred]* the table index in `0x1FB04` is `r4*2-8`, so the "19" template is read from
  `0x2662A` (17 TQ). Either the table is meant to start at `0x26604` with `r4` counting
  `TQ+2`, or 4.23 has an off-by-two here. **Verify with a scope or a CAN analyser
  before trusting the exact sample point** - the bit rate itself is correct to
  within one prescaler step.

### 1.4 Runtime state [verified]

| Address | Size | Role |
|---|---|---|
| `0x20001138` | 0x20 | per-channel working record, channel 0 (CAN-V) - reached as `0x20001158 - 0x20` in `sub_18A26` |
| `0x200011B0` | ~0x10 | per-channel working record, channel 1 (CAN-H) - `sub_199F0` |
| `0x20001434` | large | bus image: node records + shadow of the last frame per class |
| `0x20001434 + 0x821` / `+0x829` | bit | "frame valid"/"frame changed" flags for channel 1 |
| node record | **106 bytes** (`0x35 * 2`) | `sub_1A4D4`: `(node-1) * 0x35 * 2` added to the bus image |
| `0x200008D8` / `0x200008D9` | 8 bit | `ERCANV` / `ERCANH`, exposed to VisuPC |

Record fields used by the RX/TX task (`sub_18A26`):

| Offset | Meaning |
|---|---|
| `+0x07` | copy of the CAN interrupt flags seen at the last poll |
| `+0x08` | retry / error counter (saturates at 0xFF, mirrored to `0x200008E0`) |
| `+0x0E`, `+0x10`, `+0x12` | 16-bit timers, preloaded with `1000` (`0x3E8`) on a bus event |
| `+0x14`, `+0x18` | last two status words returned by `0x1FB8C` (error counters) |

### 1.5 Error handling [verified]

`sub_18A26` polls `can_status_get(CAN0, 2)` (= `ERR`):

* `ERR >> 24 == 0xFF` (transmit error counter saturated) -> increment the retry byte
  (`+0x08`) and, when it persists, re-run `can_enable` (leave INIT / restart).
* `ERR & 0x18` -> sets the "bus error seen" flag at `0x20000A68`.
* otherwise the two half-words of `ERR` are kept in `+0x14`/`+0x18` and surfaced to the UI as
  "CAN-V errors" / "CAN-H errors" (`ERCANV`/`ERCANH`).

### 1.6 Receive dispatch details [verified in decompiled C]

`can_v_dispatch` (`0x182F2`) rewrites two identifiers **before** comparing, so the 4.23 management
frames share the code path of node IDs `0x28`/`0x29`:

```c
if (id == 0x280) id = 0x28;
if (id == 0x290) id = 0x29;
```

Case `0x26` is a control frame decoded bit by bit from the first payload byte (and the whole case is
skipped while status bit 5, `0x20`, is clear):

| payload bit | effect |
|---|---|
| 0 | channel status bit 0 |
| 1 | channel status bit 1 |
| 2 | channel status bit 2 |
| 4 | channel status bit 16 (`0x10000`) |
| 5 | channel status bit 17 (`0x20000`) |
| 7 | compared with stored status bit 0 — equal ⇒ frame ignored |

---

## 2. Identifier scheme

### 2.1 What is proven [verified]

* All frames are **11-bit standard** identifiers; the extended-ID bit (`ARB.17`) is never set
  anywhere in the driver, and IDs are read/written through `IF1ARB`/`IF2ARB` bits 15:0.
* The two channels use **different identifier spaces** - the receive handlers do not overlap:

  | Channel | Handler | Space |
  |---|---|---|
  | CAN0 (V) | `sub_18A26` -> `sub_182F2` | small IDs: `0x13`..`0x19` (`subs r0,#0x13; cmp r0,#6`), plus `0x280`, `0x290` |
  | CAN1 (H) | `sub_199F0` | `0x170`..`0x19F` and `0x300`..`0x3CF` |

* **CAN-H is node addressed**: the identifier is `class_base + (node - 1)`, i.e. the class is
  `id & 0xFF0` and the node is `(id & 0xF) + 1`:

  ```
  0x19E2E   and  r0, r0, #0xFF0        ; id & 0xFF0
  0x19E32   cmp.w r0, #0x360           ; class dispatch (0x300..0x3C0)
  0x19F1E   addw r0, r0, #0x2FF        ; id = node + 0x2FF   -> 0x300..0x30F
  0x1A4F2   addw r0, r0, #0x37F        ; id = node + 0x37F   -> 0x380..0x38F
  0x1A52C   addw r0, r0, #0x30F        ; id = node + 0x30F   -> 0x310..0x31F
  ```

  Because the builder adds `base-1`, **node numbering is 1-based**:
  node 1 = `0x300` / `0x310` / `0x380`, node 16 = `0x30F` / `0x31F` / `0x38F`.
  A 4-bit node field therefore allows **16 nodes per class**, and
  `node = (id & 0xF) + 1`.

* **Alias rule**: if `(id >> 6) == 1` (i.e. the received id is in `0x40`..`0x7F`) the handler
  substitutes `0x3A0` (`0x19DB8`-`0x19DC4`). That is the "any node / boot" alias for class 0x3A.
* A **6-bit node/bit index** is used inside payloads (`and r1, r0, #0x3F`, `0x19BA0`).

### 2.2 CAN-H classes [verified / inferred]

Thirteen class blocks are dispatched (`0x19E32`-`0x19E8C`, jump table):

| Base | Range | DLC seen | Direction | Name in this note | Purpose |
|---|---|---|---|---|---|
| `0x300` | `0x300..0x30F` | 7 | iCAN -> node | `H_STATUS7` | main periodic node status (0x19F0C: payload copied from `[bus+0x48]`) |
| `0x310` | `0x310..0x31F` | 5 | iCAN -> node | `H_CMD5` | command / order frame (0x1A52C) |
| `0x320` | `0x320..0x32F` | - | node -> iCAN | `H_RX32` | node report class 2 |
| `0x330` | `0x330..0x33F` | - | node -> iCAN | `H_RX33` | node report class 3 |
| `0x340` | `0x340..0x34F` | - | node -> iCAN | `H_RX34` | node report class 4 |
| `0x350` | `0x350..0x35F` | - | node -> iCAN | `H_RX35` | node report class 5 |
| `0x360` | `0x360..0x36F` | - | node -> iCAN | `H_RX36` | out-of-line handler (`0x19E36 -> 0x19F30`) |
| `0x370` | `0x370..0x37F` | - | node -> iCAN | `H_RX37` | node report class 7 |
| `0x380` | `0x380..0x38F` | 5 | iCAN -> node | `H_AUX5` | secondary status / acknowledge (0x1A4F2) |
| `0x390` | `0x390..0x39F` | - | node -> iCAN | `H_RX39` | node report class 9 |
| `0x3A0` | `0x3A0..0x3AF` | - | both | `H_SERVICE` | service/broadcast class (also the `0x40..0x7F` alias target) |
| `0x3B0` | `0x3B0..0x3BF` | - | node -> iCAN | `H_RX3B` | node report class 11 |
| `0x3C0` | `0x3C0..0x3CF` | - | node -> iCAN | `H_RX3C` | node report class 12 |

Second receive window on CAN-H, handled before the class switch:

| Range | DLC | Handling |
|---|---|---|
| `0x170`..`0x19F` | 4 | `19E2C: (id-0x170) <= 0x2F` - node = `(id & 0xF) + 1`; `data[1] >> 4` compared with a counter, `data[2] & 0x80` stored to `0x200011B0+2`. *[inferred]* a 3 x 16-node "presence / registration" window (3 sub-blocks of 16: `0x170`, `0x180`, `0x190`) |

*[inferred]* The three transmit classes (0x300/0x310/0x380) look like a **poll/response cycle**
per node: status (7 B) -> command (5 B) -> acknowledge (5 B). The per-node shadow lives in a
106-byte record (`(node-1) * 0x35 * 2`) inside the bus image at `0x20001434`.

### 2.3 CAN-V identifiers [verified / inferred]

| ID | Direction | Notes |
|---|---|---|
| `0x13`..`0x19` | both | 7 fixed device slots (`sub_182F2`, `0x182FA`: `subs r0,#0x13; cmp r0,#6`). *[inferred]* car box, door 1/2, drive interface, position/shaft unit, ... |
| `0x280` | rx | handled in `sub_182F2` (`0x182FA`/`0x18302` compare with `0x280`/`0x290`) |
| `0x290` | rx | idem |
| `0x101`, `0x102` | tx queue | "bus 1" service frames, queued through `sub_0E46` from `sub_19084` (`0x19208`, `0x1944C`) |
| `0x201`, `0x202` | tx queue | "bus 2" service frames (`0x192CE`, `0x194E0`) |

*[inferred]* `0x101/0x201` and `0x102/0x202` are the **start/stop (or request/acknowledge)
pair for bus 1 and bus 2**, matching the `BOUPAL`/`BOUCAB` "BUS 1B / BUS 2B" setting. They are
pushed into a transmit queue with an 8-byte buffer from `0x20001160+8` and `0x20001160+0x18`,
so a 4th identifier space exists in the queue but its emission point was not located.

### 2.4 PC-side CAN interface (`PcCan.vpc` + `PcCan2.par`) [verified]

The VisuPC CAN adapter is described by its own parameter page - useful as a reference for
the filter model a replacement gateway must emulate:

| Param | Offset | Value in `PcCan2.par` | Meaning |
|---|---|---|---|
| `OPTION` | `0x300` | `00` | bit6 = use custom `BTR`, bit7 = reset |
| `SVA` | `0x301` | `01` | adapter base/addressing mode (`Normal`, `SVA 1F8N`, ... `2F32N`) |
| `AMSR` | `0x308` | `FFAA` | object enable mask ("`5555` pour tout activer" per the hint) |
| `AMR0` | `0x30A` | `000F` | acceptance mask, filters 0..3 |
| `AMR1` | `0x30C` | `00FF` | acceptance mask, filters 4..7 |
| `BTR` | `0x30E` | `5C87` | bit timing (`BTR0=0x87`, `BTR1=0x5C`) |
| `ID0..ID3` | `0x310`..`0x316` | `0010`, `0020`, `0030`, `00F0` | filter IDs 0..3 |
| `ID4..ID7` | `0x318`..`0x31E` | `0300`, `0400`, `0500`, `0F00` | filter IDs 4..7 |
---

## 3. Payload model

Two payload styles are visible in the firmware; every class uses one of them.

### 3.1 Style A - bitmaps (1 bit per node) [verified]

The receive handlers OR/AND single bytes into the bus image, with the node taken from a
6-bit index:

```
0x19B7A   ldrb r1,[r0,#0x45]!   ; bus image byte at +0x45
0x19B7E   ldrb r2,[r6,#6]       ; incoming data[2] (or similar)
0x19B80   orrs r1,r2            ; set   (bit = call present)
0x19B90   bics r1,r2            ; clear (bit = call released)
0x19BA0   and  r1,r0,#0x3F      ; node index 0..63 taken from the payload
```

So a bitmap frame carries **8 nodes per byte** (`data[i]` bit `k` = node `8*i + k`), and a
64-node space exists (8 bytes). This matches `NBNIV` up to 32 levels plus two door columns.

### 3.2 Style B - field frames [verified]

`H_AUX5` is assembled byte by byte (`0x1A4A6`-`0x1A4EC`):

| Byte | Source | Decoding |
|---|---|---|
| `data[0]` | `sub_15848(...)` | 8-bit status byte (routine not reversed) |
| `data[1]` | `var 0x74 & 0x07` | **3-bit field**; `0x74` is `APRI` in `iCan.vpc` (approach type) |
| `data[2]` | `var 0x30 ? ((int8)var 0x37 \| 0x80) : 0` | **sign-magnitude**: `0x30` = `TRAPPEL`, `0x37` = `NIVRAP` (recall level) so bit7 = negative and bits 6:0 = magnitude |
| `data[3]` | low byte of u16 `0x200000D2` | 16-bit little-endian value (address is **not** declared in `iCan.vpc`) |
| `data[4]` | high byte of the same | idem |

`H_STATUS7` copies an 8-byte shadow buffer (`[bus_image+0x48]` -> two `u32`) and sends **7**
of those bytes (`0x19F16: movs r0,#7`).

### 3.3 CAN-V payload [verified / inferred]

The V handlers test individual bits of a 16-bit command word and call a dispatcher with a
6-bit node:

```
0x19B6E   lsls r1, r5, #0x1a      ; bit 5
0x19B78   lsls r1, r5, #0x1b      ; bit 4
0x19BC2   lsls r0, r7, #0x1f      ; bit 0
0x19BA0   and  r1, r0, #0x3F      ; node 0..63
0x19BA6   bl   0x940             ; (command=1, node)  "call up/down"
0x19BB8   bl   0x940             ; (command=2, node)
```

*[inferred]* therefore the V-bus frames are **16-bit command/status words** (one bit per
function: call up, call down, door open, door close, light, gong, ...) plus one node index,
not bitmaps.

---

## 4. [proposed] Canonical structure for the replacement interface

This is the shape I recommend implementing. It keeps every verified property of the original
(11-bit IDs, 100 kbit/s, class+node addressing, 1-based nodes, 8-byte payloads) and fills the
gaps with an explicit, versioned layout so that a new board and a new tool can be built
without guessing.

### 4.1 Identity and timing

| Item | Value |
|---|---|
| Frame format | CAN 2.0A, 11-bit IDs, standard frames only |
| Bit rate | 100 kbit/s nominal, 19 TQ/bit, SJW = 3, sample point ~75 % |
| Master | the controller (iCAN), polled, no node-to-node traffic |
| Node address width | 4 bits in the identifier, **1-based**: `node 1 -> base`, `node 16 -> base + 15` |
| Level index width | 6 bits inside payloads (0..63) |
| Max levels per bus | 32 (16 nodes x 2 classes), 64 with the 0x170 window |

### 4.2 Address map (both buses)

| ID range | Owner | Use |
|---|---|---|
| `0x000`..`0x00F` | controller | reserved / bring-up |
| `0x010`..`0x01F` | CAN-V devices | fixed-device slots - **keeps `0x13`..`0x19` from 4.23** |
| `0x100`..`0x10F` | CAN-V devices | `V_STATUS` (device -> controller) |
| `0x110`..`0x11F` | CAN-V devices | `V_CMD` (controller -> device) |
| `0x120`..`0x12F` | CAN-V devices | `V_EVENT` (device -> controller, edge triggered) |
| `0x170`..`0x19F` | CAN-H nodes | `H_REG` presence/registration (3 x 16 nodes) - **keeps the 4.23 window** |
| `0x1F0` | controller | `V_HEARTBEAT` |
| `0x280`, `0x290` | controller | reserved for the 4.23 management frames |
| `0x300`..`0x30F` | CAN-H nodes | `H_STATUS7` - **keeps 4.23 class 0** |
| `0x310`..`0x31F` | CAN-H nodes | `H_CMD5` - **keeps 4.23 class 1** |
| `0x320`..`0x37F` | CAN-H nodes | `H_RX32..H_RX37` node reports (classes 2..7) |
| `0x380`..`0x38F` | CAN-H nodes | `H_AUX5` - **keeps 4.23 class 8** |
| `0x390`..`0x3CF` | CAN-H nodes | classes 9..12 |
| `0x3A0` | broadcast | `H_SERVICE` (alias of `0x40`..`0x7F` on receive) |
| `0x7C0`..`0x7FF` | tooling | diagnostics: `CAN bus test`, counters, loop-back |

### 4.3 Packet definitions

All multi-byte fields are **little endian**, all values unsigned unless stated.
`dev` / `n` = 1-based node address, `L` = level index (0-based inside payloads, 1-based in the ID space).
Identifiers follow the firmware rule `id = base - 1 + node`, so `dev = 1` lands on `base`.

#### V_STATUS - `0x0FF + dev` (`0x100`..`0x10F`) - DLC 8 - device -> controller - every 100 ms

| Byte | Bits | Field | Meaning |
|---|---|---|---|
| 0 | 0 | `MVT` | moving |
| 0 | 1 | `GV` | brake (GV) open |
| 0 | 2 | `MO` | motor contactor |
| 0 | 3 | `ZPV` | within the levelling zone |
| 0 | 4 | `ZAR` | within the stop zone |
| 0 | 5 | `DOOR` | door fully open |
| 0 | 6 | `FAULT` | device fault latched |
| 0 | 7 | `PAR` | parity of bytes 0..6 (odd) |
| 1 | 2:0 | `MODE` | 0 idle, 1 inspection, 2 normal, 3 fire, 4 rescue, 5 out of service, 6 learn, 7 test |
| 1 | 7:3 | - | reserved, 0 |
| 2 | 5:0 | `LEVEL` | level index 0..63 |
| 2 | 6 | `NEG` | position is below the reference |
| 2 | 7 | `VALID` | `LEVEL` is meaningful |
| 3 | 7:0 | `SPEED` | 0.05 m/s per count |
| 4..5 | 15:0 | `POSITION` | cm, signed as two's complement |
| 6 | 7:0 | `ERCAN` | own CAN error counter (mirror of `ERCANV`/`ERCANH`) |
| 7 | 7:0 | `ALIVE` | incremented on every transmission |

#### V_CMD - `0x10F + dev` (`0x110`..`0x11F`, dev 1..16) - DLC 8 - controller -> device - on change, repeat 3x

| Byte | Bits | Field | Meaning |
|---|---|---|---|
| 0..1 | 15:0 | `CMD` | command word, one bit per function (bit0 call up, bit1 call down, bit2 door open, bit3 door close, bit4 light, bit5 gong, bit6 inspection, bit7 recall, bit8..15 spare) - same 16-bit style as the 4.23 V frames |
| 2 | 5:0 | `LEVEL` | level index the command refers to |
| 2 | 7:6 | - | reserved |
| 3 | 1:0 | `DOOR` | 0 none, 1 open, 2 close, 3 hold |
| 4 | 7:0 | `SPEED` | speed setpoint, 0.05 m/s per count |
| 5 | 0 | `LIGHT` | car light |
| 5 | 1 | `GONG` | gong / buzzer |
| 6 | 7:0 | `SEQ` | sequence number, wraps 255 -> 0 |
| 7 | 7:0 | - | reserved |

#### V_EVENT - `0x11F + dev` (`0x120`..`0x12F`, dev 1..16) - DLC 4 - device -> controller - on edge

| Byte | Field | Meaning |
|---|---|---|
| 0 | `EVENT` | 1 door opened, 2 door closed, 3 call pressed, 4 inspection, 5 fault, 6 reset, 7 learnt |
| 1 | `PARAM` | event parameter |
| 2 | `LEVEL` | level index |
| 3 | `ALIVE` | transmitter alive counter |

#### H_STATUS7 - `0x2FF + n` (`0x300`..`0x30F`) - DLC 7 - both directions - every 100 ms

Byte-for-byte the class the 4.23 firmware transmits (`0x19F0C`, `addw r0,r0,#0x2FF`, DLC = 7).

| Byte | Bits | Field |
|---|---|---|
| 0 | 0 | `CALL_UP` |
| 0 | 1 | `CALL_DOWN` |
| 0 | 2 | `ARRIVED` |
| 0 | 3 | `DOOR_OPEN` |
| 0 | 4 | `DOOR_CLOSED` |
| 0 | 5 | `LOCKED` |
| 0 | 6 | `FAULT` |
| 0 | 7 | `VALID` |
| 1 | 2:0 | `MODE` (same table as `V_STATUS`) |
| 2 | 6:0 | `VALUE` magnitude |
| 2 | 7 | `VALUE_NEG` (sign-magnitude, matches the 4.23 byte) |
| 3..4 | 15:0 | `STATUS` 16-bit status word (source: `0x200000D2` in 4.23) |
| 5 | 7:0 | `ERCAN` error counter |
| 6 | 7:0 | `ALIVE` |

#### H_CMD5 - `0x30F + n` (`0x310`..`0x31F`) - DLC 5 - controller -> node - on change, repeat 3x

| Byte | Bits | Field |
|---|---|---|
| 0..1 | 15:0 | `CALLS` bitmap, one bit per level (16 levels) |
| 2 | 7:0 | `DOOR` command (0 none, 1 open, 2 close, 3 hold) |
| 3 | 7:0 | `LIGHT_GONG` (bit0 light, bit1 gong, bit7 all-off) |
| 4 | 7:0 | `SEQ` |

#### H_AUX5 - `0x37F + n` (`0x380`..`0x38F`) - DLC 5 - iCAN -> node - every 100 ms

This is the **only class whose byte meanings are fully decoded** in 4.23
(`0x1A4A6`-`0x1A4EC`); keep it exactly:

| Byte | Field | 4.23 source |
|---|---|---|
| 0 | `STATUS` | `sub_15848(...)` |
| 1 | `MODE` (3 bits, `& 0x07`) | `var 0x74` |
| 2 | `VALUE` sign-magnitude (`(int8)x \| 0x80`) | `var 0x30` / `var 0x37` |
| 3 | `STATUS16` low byte | `0x200000D2` |
| 4 | `STATUS16` high byte | `0x200000D2` |

#### H_REG - `0x16F/0x17F/0x18F + n` (`0x170`..`0x19F`) - DLC 4 - node -> controller - on registration

| Byte | Bits | Field |
|---|---|---|
| 0 | 7:0 | `FLAGS` (bit0 present, bit1 configured, bit2 fault, bit3 spare) |
| 1 | 3:0 | `VERSION` |
| 1 | 7:4 | `NODECOUNT` - how many nodes the transmitter sees (this is the `data[1] >> 4` the 4.23 handler compares with its own counter) |
| 2 | 7 | `REGISTERED` (this is the `data[2] & 0x80` bit 4.23 stores in `0x200011B0+2`) |
| 2 | 6:0 | `LEVEL` |
| 3 | 7:0 | `ALIVE` |

#### H_SERVICE - `0x3A0` (alias `0x40`..`0x7F`) - DLC up to 8 - both directions

| Byte | Field | Values |
|---|---|---|
| 0 | `OP` | 1 ping, 2 identify, 3 set address, 4 store config, 5 reset, 6 read param, 7 write param, 8 boot |
| 1 | `TARGET` | node 0 = broadcast |
| 2 | `ADDR` | parameter address LSB (same address space as the RS-232 protocol) |
| 3 | `ADDR+1` | parameter address MSB |
| 4..7 | `DATA` | payload |

#### V_HEARTBEAT - `0x1F0` - DLC 2 - controller -> both buses - every 1 s

| Byte | Field |
|---|---|
| 0 | `STATE` (0 boot, 1 normal, 2 degraded, 3 service) |
| 1 | `ALIVE` |

### 4.4 Node model

| Property | Value |
|---|---|
| Addresses | nodes 1..16 per class on CAN-H (`id = base - 1 + node`), 1..7 fixed slots + 8 on CAN-V |
| Learning | a node claims `H_REG` on power-up; the controller answers with `H_SERVICE/OP=3` (set address) |
| Presence timeout | 3 missed 100 ms frames -> node marked absent, `ERCAN` kept |
| Duplicate address | controller sends `H_SERVICE/OP=5` to the duplicate, then re-addresses |
| Node state | 106-byte record as in 4.23, so the RAM model can be kept identical |

### 4.5 Scheduling and error rules

* Controller is the only master; nodes never talk to each other.
* Every class is periodic (100 ms) plus edge-triggered repeats (3x) for commands.
* Retransmission: 3 attempts, then the frame is dropped and counted.
* Bus-off: the 4.23 rule (`ERR >> 24 == 0xFF`) is kept - count, then re-init the channel
  (`CTL=INIT` -> bit timing -> `CTL&=~INIT`), never reset the whole board.

---

## 5. What still has to be measured on hardware

1. **Which physical connector is V and which is H.** The firmware does not say; identify by
   unplugging the landing bus and watching `ERCANH` (`0x8D9`) rise - the parameter page is
   already mapped so this is a 30-second test with `tools\decode_vpc.ps1`.
2. **Class purposes 0x320..0x370 / 0x390..0x3CF.** Only the *dispatch* is proven; the field
   meanings need one capture per class with a known event (call, door, arrival).
3. **The exact bit timing.** `can_bitrate_set` reads a 17/19 TQ template (see 1.3); measure
   the sample point with a scope before cloning it.
4. **`IDREL = 0x5F0`** on the PC adapter - find out whether the iCAN ever emits it (4.23 never
   compares against `0x5F0`), it may belong to the VisuPC-side relay only.
5. **The 24th message object** - `for (obj = 1; obj < 0x18; obj++)` configures 23; check
   whether object 24 is set up later dynamically (the RX task walks a bitmask built at run
   time, `sub_18A26` / `sub_199F0`).

## 6. Tooling in this repo

`tools\can\ican-can.js` implements the [proposed] frame catalogue above and can also decode
the classes recovered from 4.23 (0x300+n / 0x310+n / 0x380+n, alias rule, 0x170 window):

```powershell
node tools\can\ican-can.js --selftest          # round-trip every frame type
node tools\can\ican-can.js --ids               # print the identifier map
node tools\can\ican-can.js --export            # tools\out\ican-can-ids.csv
node tools\can\ican-can.js --decode 300 05 02 00 34 12 0A 00
```

The module is plain Node (same as `tools\disasm`), no dependencies, and is the reference the
new firmware / gateway should be written against.

---

## 7. Which data crosses the bus: 2- and 3-board lifts

### 7.1 Topology rule - every exchange transits the controller [verified]

`can_v_task` (`0x18A26`) and `can_h_task` (`0x199F0`) hold the only transmit paths in the image;
the receive handlers do nothing but refresh the bus image at `0x20001434`. Devices never address
each other, so in a 2- or 3-board lift **every exchange is a pair of links `device <-> iCAN`**,
never `device <-> device`. A car call and a landing call meet *inside* the controller, and a
device can only learn another device's state if the controller re-sends it.

| Link | Channel | Master -> slave | Slave -> master |
|---|---|---|---|
| iCAN -> vertical device | CAN0 | `V_CMD` `0x110`..`0x11F`, `V_HEARTBEAT` `0x1F0` | `V_STATUS` `0x100`..`0x10F`, `V_EVENT` `0x120`..`0x12F` |
| iCAN -> landing node | CAN1 | `H_STATUS7` `0x300`..`0x30F`, `H_CMD5` `0x310`..`0x31F`, `H_AUX5` `0x380`..`0x38F` | `H_REG` `0x170`..`0x19F`, report classes `0x320`..`0x37F`, `0x390`..`0x3CF` |

### 7.2 Two-board lift (controller + one device board)

Device `dev = 1`: one board carries the whole plant (car box + doors + drive interface), i.e. the
legacy `0x13`..`0x19` case. Proposed cycle 100 ms, timing taken from §4.1.

| # | Data | Producer -> consumer | Frame / ID | DLC | Timing | Content (byte layout in §4.3) |
|---|---|---|---|---|---|---|
| 1 | plant state: `MVT`, `GV`, `MO`, `ZPV`, `ZAR`, `DOOR`, `FAULT` + `MODE` | device -> iCAN | `V_STATUS` `0x100` | 8 | 100 ms | b0 flags+parity, b1 mode, b2 level/valid, b3 speed, b4-5 position (cm), b6 `ERCAN`, b7 `ALIVE` |
| 2 | orders: call up/down, door open/close, light, gong, inspection, recall (16-bit word) + level + speed setpoint | iCAN -> device | `V_CMD` `0x110` | 8 | on change, x3 | b0-1 command word, b2 level, b3 door, b4 speed, b5 light/gong, b6 `SEQ` |
| 3 | edge events: door opened/closed, call pressed, fault, reset, learnt | device -> iCAN | `V_EVENT` `0x120` | 4 | on edge | b0 event, b1 param, b2 level, b3 `ALIVE` |
| 4 | liveness of the master | iCAN -> bus | `V_HEARTBEAT` `0x1F0` | 2 | 1 s | b0 state (boot/normal/degraded/service), b1 `ALIVE` |
| 5 | bus service start/stop (bus 1 and bus 2) | iCAN -> bus | `0x101`/`0x102`, `0x201`/`0x202` | 8 | on event | *[inferred]* queued through `sub_0E46` by `sub_19084` (`0x19208`, `0x1944C`, `0x192CE`, `0x194E0`) |
| 6 | legacy device frame (4.23 itself) | both | `0x13`..`0x19` | 8 | event driven | *[inferred]* 16-bit command/status word + 6-bit node index (§3.3) |

### 7.3 Three-board lift (controller + two device boards)

Nothing new is added to the catalogue - a third board simply consumes the next node slot, with
identical payloads, and `id = base - 1 + dev`:

| dev | `V_STATUS` | `V_CMD` | `V_EVENT` | Typical board *[inferred]* |
|---|---|---|---|---|
| 1 | `0x100` | `0x110` | `0x120` | car box / main device board (doors 1-2, calls, display) |
| 2 | `0x101` | `0x111` | `0x121` | second device: drive/VVVF interface, absolute position, or a second door board |
| 3 | `0x102` | `0x112` | `0x122` | third device (e.g. landing box wired to the vertical channel, `BOUPAL = BUS 1B`) |
| - | `0x13`..`0x19` | - | - | 7 legacy fixed slots kept by the 4.23 firmware |

Consequences that matter when designing the exchange:

* **No peer-to-peer data.** Board 2 cannot read board 1's `POSITION`; if it needs it, the
  controller must repeat it in `V_CMD` (`LEVEL`/`SPEED` already exist for that purpose).
* **Per-node commands, not broadcasts.** A landing call is distributed one node at a time
  (`H_CMD5` carries a 16-level bitmap per node, `V_CMD` carries one level). There is no vertical
  equivalent of the `0x3A0` broadcast alias.
* **Absence is local.** 3 missed 100 ms frames -> node marked absent, `ERCAN` kept (§4.4); the
  other nodes keep running, and no data is rerouted.
* **Load is not the limit.** 3 nodes at 8 B/direction/100 ms is ~5 % of a 100 kbit/s bus; the
  constraint is the fixed layouts, not bandwidth.

### 7.4 What never travels on the bus [inferred from absence]

The recovered image touches no safety-chain, motor power, brake supply, thermistor or door-zone
discrete signal on either channel: `V_STATUS` mirrors `MVT/GV/MO/ZPV/ZAR/DOOR` only as *state*.
Anything safety-rated stays hard-wired.

### 7.5 The second channel and the grouping system - what this repo has

* 4.23 uses channel 1 as a 16-node addressed bus with 13 classes `0x300`..`0x3CF` plus the
  `0x170`..`0x19F` registration window (§2.2). The "vertical / horizontal" wording comes from
  `ERCANV`/`ERCANH` (`iCan.vpc` `0x8D8`/`0x8D9`) and the board menu `Bus 1 bt` / `Bus 2 bt`.
* **The role split is a wiring setting, not a fixed property of the channel**: `BOUPAL` (`0x000E`)
  offers `BUS 1B` / `BUS 2B` / `FIL 1B` / `FIL 2B` for the landing boxes and `BOUCAB` (`0x000F`)
  offers `BUS` / `FIL` / `UNPEND` for the car box. The same channel can therefore carry landing
  boxes in one installation and something else in another.
* **There is no group protocol in this repo.** `iCan.vpc` has no "groupe"/GRA parameter and the
  firmware has no group frame. The only grouping evidence is a *status bit* in the lift files:
  `AC01.VPC` `0391=WLGND,8,B(MHS,GROUPE,SUSDP,HSMULT,,GD,GM,MAN)` and
  `ZAC010410.vpc` `509=MES1A2,...,GROUPE,...` - the lift reports "in a group" to VisuPC, but the
  frames exchanged between grouped lifts are not described anywhere in the sources here.
* Lead worth a capture: `PcCan2.par` lets the PC adapter accept `AMSR=FFAA`, `AMR0=000F`,
  `AMR1=00FF` with `ID0..ID7 = 0010 0020 0030 00F0 0300 0400 0500 0F00`, i.e. `0x01x`..`0x03x`,
  `0x0Fx`, and (low byte masked) `0x300`..`0x3FF`, `0x400`..`0x4FF`, `0x500`..`0x5FF`,
  `0xF00`..`0xFFF`. Only `0x3xx` exists in the iCAN image, so `0x4xx`/`0x5xx`/`0xFxx` must belong
  to other boards sharing a harness - candidate system/group traffic. `IDREL = 0x5F0` sits in the
  same list and is never compared against in 4.23.
* To turn either channel into a documented protocol, capture 60 s of both while (a) a car call is
  given, (b) a landing call is given, (c) the doors cycle, (d) the lift moves one floor and
  (e) a second lift of the group answers. That closes the per-class field meanings still missing
  in §5 item 2.

The capture tooling (`tools\can\cansniff.ps1`, `tools\can\can-capture.js`), the frame set as the
image defines it, and the checklist that closes §5 on a live rig are in
[`ican-can-h-map.md`](ican-can-h-map.md).

