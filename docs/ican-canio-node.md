# CAN-IO landing node - the protocol, from its own source

The vendor shipped the **complete C source** of the landing-node board
(`can IO landing node\Firmware-1403-12-09 (V2.3)`, Keil/STM32F10x). That turns the
`0x010`..`0x0E0` traffic measured on the live lift (`docs\ican-can-live.md`) from guesswork into
a specification: every statement below cites the function that implements it.

| Item | Value | Source |
|---|---|---|
| MCU | STM32F103, CAN1 on PA11/PA12 | `ican.c` `ICAN_Init` |
| Bit rate | **100 kbit/s** (SJW 1, BS1 7, BS2 2, prescaler 36); 125k is commented out | `ican.c:49-60` |
| Filter | mask 0, 32-bit → **accepts everything**, decisions are made in software | `ican.c:63-72` |
| Only `DLC == 8` or `DLC == 3` frames are acted on | `ican.c:106`, `ican.c:125` |
| Pin functions | 14 types (door in/out, mux, hall, seg, crew display, landing/car buttons…) | `config.h:95-108` |

Note: this is **not** the scheme in `docs\ican-can-buses.md` (that one comes from `VERJEN 4.23`,
`0x13`..`0x19` / `0x300`..`0x3CF`). It is the older, simpler protocol that `ICAN-V4.28 190712`
speaks on the lift we measured.

---

## 1. Controller -> node (what the node receives)

### 1.1 `0x010` - floor, arrows and hall lantern (DLC 8)

```c
if (RxMessage.StdId == 0x010) {
    UIO_Crep((Data[1]&0x3F) | ((Data[4]&0x30)<<2));   // what the display shows
    UIO_Gang(Data[0]&0x3F, Data[4]&0x40);             // which landing lantern / gong
}
```

`UIO_Crep` (`uio.c:731`) splits its argument as `floor = crep & 0x3F`, `0x40 = FM (up)`,
`0x80 = FD (down)`; `((Data[4]&0x30)<<2)` moves `Data[4]` bit 4 to `0x40` and bit 5 to `0x80`.
`ICAN_SendFloor` (`ican.c:214`) builds the same frame from the other side, with
`Data[4] = arrow << 4` and `arrow` 0/1/2 = stopped/up/down.

| Byte | Meaning |
|---|---|
| `D0` bits 0-5 | floor used for the **hall lantern / gong** (`UIO_Gang`) |
| `D1` bits 0-5 | floor shown on the **CREP display** (7-segment, `SegTable`) |
| `D2`, `D3`, `D4` bits 0-3, `D5`, `D6`, `D7` | not used by this node |
| `D4` bit 4 | **arrow up** |
| `D4` bit 5 | **arrow down** |
| `D4` bit 6 | **gong / lantern enabled** for the floor in `D0` |

So the direction is *transmitted*, not inferred: on the measured lift `D4` took `0x00`
(stopped), `0x10` (up), `0x20` (down) and `0x50` (up + gong).

### 1.2 `0x02C` / `0x02D` - landing call LEDs (`UIO_LEDE`, `uio.c:697`)

`(id & 0xFFE) == 0x02C`, so the pair is `0x02C` (`dir` = 0) and `0x02D` (`dir` = 1) - one per
door face. Payload = **8 bytes = 64 bits, bit *n* = floor *n***:

```c
uint8_t idx  = param1 & 0x3F;               // the floor this pin belongs to
uint8_t mask = 1 << (idx % 8);
UIO_Gate_set(i, data[idx/8] & mask, 0);     // LED on = that landing button is lit
```

A lit button means a registered landing call, which is why the measured `0x02C` b0 walked
`0x02 → 0x00 → 0x0C → 0x07 → 0x0F` as calls were made and served.

### 1.3 `0x031` / `0x024` - car panel LEDs (`UIO_LEDI`, `uio.c:712`)

`id == 0x031` ("ican") or `0x024` ("legend"), 8 bytes = 64 bits; `idx = param1`, plus **+0x20 for
the west face**, so bits 0-31 = east panel, bits 32-63 = west panel.

### 1.4 `0x023` - door command (DLC 3, `UIO_Door`, `uio.c:809`)

Only `D0` is used:

| Bit | Output (east face) | Bit | Output (west face) |
|---|---|---|---|
| 0 (`0x01`) | **FE** - close | 3 (`0x08`) | FE - close |
| 1 (`0x02`) | **OU** - open | 4 (`0x10`) | OU - open |

Measured on the lift: `0x023` D0 = `0x40` at rest, `0x41` on close, `0x42`/`0x50`/`0xC2` on open -
exactly the door cycles that were performed.

### 1.5 extended `0x000007FF` - multiplexed / analogue output (DLC 4)

`UIO_MUXO` (`uio.c:835`): `D0D1` = 16-bit **value**, `D2D3` = 16-bit **mask**; a pin configured as
`PIN_TYPE_O_MUX` follows `value` only where its bit is set in `mask`. This is the generic/analogue
I/O path of the board.

---

## 2. Node -> controller (what the node transmits)

| Function | ID | DLC | Payload |
|---|---|---|---|
| `ICAN_SendButtonE` | **`0x40 \| floor`** | 1 | `1` = up, `2` = down, `3` = both - a **landing call** |
| `ICAN_SendButtonI` | **`0x20 + face`** | 8 | 64-bit **car button** bitmap (face 0/1) |
| `ICAN_SendDoor` | **`0x1D + face`** | 1 | door input state: CS, COI, FF, FCOU, FCFE (`config.h:54-58`) |
| `ICAN_SendFloor` | `0x010` | 8 | a node may also *send* the floor/arrow frame (car display) |
| `ICAN_SendMuxInput` | ext `0x7FF` | 4 | value + mask of the mux inputs |

`0x40..0x7F` is the same range that `docs\ican-can-buses.md` §2.1 calls the "any node / boot
alias" for class `0x3A0` - here it is simply `0x40 + floor`.

---

## 3. What this settles about the live capture

`docs\ican-can-live.md` listed three open questions; the node source answers all three, and
corrects two readings:

| Was | Now |
|---|---|
| floor "read from `0x010` b0/b1" | `D1` is the **display** floor, `D0` the **lantern** floor; they matched because the car was standing. Direction is `D4` bits 4/5, so no derived arrow is needed |
| `0x02C`/`0x034`/`0x036` = "call bitmaps" | they are **LED maps** (bit *n* = floor *n*): `0x02C`/`0x02D` = landing buttons, `0x031`/`0x024` = car buttons. A lit button *is* a registered call, so the display logic stays correct, but the names were wrong |
| `0x023` = "car flags, bits 4/5 move with travel/door" | `0x023` is the **door command**: `0x01` close east, `0x02` open east, `0x08` close west, `0x10` open west |
| `0x03D` = "handshake, unknown code" | still unclassified: this node ignores it, so it belongs to another box on the bus |

Identifiers this firmware explains: `0x010`, `0x01D`, `0x023`, `0x024`, `0x02C`, `0x02D`, `0x031`,
`0x040`+ (node -> controller), ext `0x7FF`.
Still unexplained: `0x01F`, `0x020`, `0x021`, `0x034`, `0x035`, `0x036`, `0x037`, `0x03D`, `0x0B0`,
`0x0E0`.

## 4. The button panel page

`tools\icangui-web.ps1` now serves a second page on its **own port**, from the same process and the
same thread as the main GUI, so both pages share the board link, the CAN socket and the transmit
guard instead of competing for them:

```powershell
powershell -File tools\start-gui.ps1                     # both pages, both opened in the browser
powershell -File tools\start-gui.ps1 -NoOpen             # start only (service-style)
powershell -File tools\icangui-web.ps1 -Dongle COM4 -BoardVia dongle     # panel on :8087
powershell -File tools\icangui-web.ps1 -PanelPort 9000                   # another port
powershell -File tools\icangui-web.ps1 -NoPanel                          # read-only GUI only
```

| Route | What it does |
|---|---|
| `/panel` | the schematic + car panel + landing panel |
| `/panel/state` | the `/api/monitor` snapshot plus `armed` and `panelPort` |
| `/panel/arm?on=1` | **enable transmitting** (default off) |
| `/panel/car?floor=N` | `0x020`, DLC 8, bit *N* set (car call) |
| `/panel/hall?floor=N&dir=up\|down` | `0x40+N`, DLC 1, data `01`/`02` (`03` = both) |
| `/panel/door?cmd=open\|close` | `0x023` DLC 3, `02 00 00` / `01 00 00`, sent 3x 60 ms apart |

**Two-digit entry**: the 0-9 keys accumulate, the frame goes out 1.5 s after the last key (or on
Enter), so `2` `3` is floor 23. The landing panel needs a direction first: `UP` then `2` is the up
call at floor 2, `DOWN` then `2` `3` is the down call at floor 23.

**Shaft colours** (legend on the page): green = door open (`0x023` open bits), red = moving
(`0x010` D4 arrow bits, also shown as ▲/▼/■ inside the box), yellow = doors closing (`0x023` close
bits), blue = stopped. Each landing row carries its own call buttons **left of the floor number** -
the highest landing only ▼, the lowest only ▲ - and a button lights up when that hall call is
registered in `0x02C` / `0x02D`, so the arrow is both the command and the indicator.

**Safety**: the SEND button is off at startup and every transmit route answers
`{"ok":false,"error":"transmit not armed"}` until it is pressed. Only the WiFi SLCAN link (TCP
8090) is used; on the USB port in bridge mode the same bytes would be iCAN serial protocol, so the
panel refuses instead of guessing. A car-call frame carries the whole 64-bit map, so pressing 3
tells the controller "3 and nothing else" - exactly what a real panel sends when one button is
pressed.

## 5. Reproducing a node

`CanIO.uvprojx` builds with Keil (ARM/Keil MDK, STM32F10x StdPeriph); `Bin\CanIO.hex` is the
V2.3 image. The pin function table is in `config.c` (`PinParams[]`) and the per-pin assignment is
stored in flash as `pin_config_t` (`config.h:9-18`): `type:5`, `param1:6` (floor/signal),
`param2:1` (face), `param3:1` (level), `param4:3`. `CONFIG_Load()` falls back to a default map per
board variant (`DEV_CANIO_32`, `DEV_CANIO_8_4`, `DEV_CANIO_8_2`), so a blank board already works as
"31 car buttons + CREP" or as an 8-in/4-out door node, depending on the model.

---

## 6. Landing / car display labels - `CREP_0 .. CREP_31`

What the displays show per floor is a **parameter table**, not a frame the PC invents:

| Item | Value |
|---|---|
| names | `CREP_0` … `CREP_31` in `iCan.vpc`, page `[Parametres]` |
| address | `0x00100 + 4·n` (CREP_0 = 0x00100, CREP_1 = 0x00104, … CREP_9 = 0x00124) |
| width | 8 bits for floors 0-9, 6 bits for 10-31 |
| meaning | the **character code** the landing / car display shows while the car is at floor *n* |

The value reaches the node inside `0x010`: `UIO_Crep(Data[1] & 0x3F)` (plus `Data[4]` bits 4-5), and
the node renders it through `SegTable[2][64]` (`SegTable.c`). Decoded, the code space is:

| code | shows | code | shows | code | shows |
|---|---|---|---|---|---|
| `0x00`-`0x09` | `0`-`9` | `0x0A`-`0x13` | `10`-`19` | `0x14`-`0x1D` | `20`-`29` |
| `0x20` | `P` | `0x21`-`0x23` | `P1`-`P3` | `0x24` | `B` |
| **`0x25`** | **`G`** | `0x26`-`0x29` | `N1`-`N4` | `0x2B`-`0x2D` | `B1`-`B3` |
| `0x2E` | `L` | `0x31` | `C` | `0x34` | flashing `N` (error) |

Each entry packs two 7-segment glyphs: bits 0-6 = right digit, bits 12-18 = left digit, bits 7-11
light the separate `1`/`2`/`P`/`B`/`N` segments (`ParamOutSegValues` in `config.c`). `0x1E`, `0x1F`,
`0x2A`, `0x30`, `0x32`, `0x33` and `0x35`-`0x3F` are blank in both fonts.

A real installation dump (`board_param\ICAN\seydani parameter par\1door\seydani 1door.par`) shows
the table in use - six served floors, then the defaults:

```
0100 CREP_0 = 25   0104 CREP_1 = 25   0108 CREP_2 = 24
010C CREP_3 = 23   0110 CREP_4 = 22   0114 CREP_5 = 21
0118 CREP_6 = 00   011C CREP_7 = 01   …   017C CREP_31 = 25
```

**What this means for "show GF on floor 0"**: one letter is available (`0x25` = `G`) and every
combination the font defines (P1, N2, B3, 10-29…) is available, but there is **no free text** in this
table - the byte indexes a fixed glyph set, so an arbitrary two-letter label like `GF` cannot be
produced *on the 7-segment CREP display*.

### 6.1 There is no text table in the iCAN image [measured]

If the controller held the labels as text, `GF` would be in the image. It is not:

| scan | result |
|---|---|
| raw ASCII `GF` anywhere | 1 hit, `0x187F1` - and it is **Thumb code**, not data (`47 46` = `mov r15,r8`, surrounded by the same repeated instruction pattern) |
| `GF` packed as a 16-bit word (`0x4746` / `0x4647`, both endiannesses) | 0 hits |
| 7-segment glyph table (`0x3F,0x06,0x5B,0x4F,…`), byte- or 32-bit packed | 0 hits |
| NUL-terminated 1-3 character strings in the rodata area `0x38000..0x40000` | only the low bytes of **32-bit pointer tables** (`0x000030xx` reads as `B0`, `F0`, `L0`…) |
| the pointer table at `0x3855C` | its targets (`0x2F5E`, `0x3042`, …) are RAM variable addresses `0x200002xx`/`0x200008xx`, i.e. the **parameter list**, not labels |

Scans: `tools\disasm\label_survey.js`, `tools\disasm\label_scan2.js`, `tools\disasm\dump_ctx.js`.
So the chain really is: parameter byte → `0x010` D1 → node `SegTable` → segments. The wording of the
controller's own LCD menu lives in the image as strings, but the *floor labels* are not among them
because the floor label is displayed by the nodes.

### 6.2 How to actually get "GF" - extend the node font

The font is in **our** source (`SegTable.c`), and the node only uses 6 bits of the value
(`UIO_Crep`: `floor = crep & 0x3F` → 64 slots), so there are free codes: `0x1E 0x1F 0x2A 0x30 0x32
0x33 0x35…0x3F` (15 slots, `GLYPH_NULL` today). A two-letter label is just two glyphs packed the way
the existing `P1`/`N1`/`B1` entries do it:

```c
#define GLYPH_NUM_G   0x03D
#define GLYPH_NUM_F   0x071
...
/* 38 */ GLYPH_NUM_F | (GLYPH_NUM_G << 12),      /* "GF" - G on the left, F on the right */
```

then `CREP_0 = 0x38` shows **GF** on that landing/car display. That requires reflashing the landing
nodes (the boards are STM32F103 built with Keil, so SWD/ST-Link - it is not something the PC can do
over the bus), which is why the GUI encoder still refuses `GF` today: it only offers codes the
*installed* font can render. Say the word and I will prepare the patch (and the matching entries in
the GUI's label map) for whichever codes you want - e.g. `GF`, `GG`, `PF`, `1G`.

### Writing them from the GUI

The lift panel (`:8087/panel`) has a **Floor labels (CREP)** box: one row per floor with the current
label, an input and `set`. The server encodes the label, the write goes through the normal
parameter path:

```
GET /panel/crep?floor=0&text=G   -> {"ok":true,"name":"CREP_0","code":37,"value":"0x25","label":"G"}
GET /api/write?name=CREP_0&value=0x25
```

`/panel/state` also returns the whole table (`crep:[{floor,name,addr,code,label},…]`), so the
current labels are visible without opening the parameter page.
