# LCD node — CAN-V protocol (runtime + upload)

Two things travel on CAN-V for this node: the **runtime** frames it already understands (floor,
arrows, call LEDs — unchanged, so an old controller keeps working) and a **new upload channel** used
to change fonts, layouts and labels from the PC.

Everything is 11-bit standard frames at **100 kbit/s**, DLC 8, and only the *description* travels:
no pixels are ever sent. See §5 for the numbers.

---

## 1. Identifier choice

| ID | Direction | Use |
|---|---|---|
| `0x010` | controller → node | floor + arrows (**unchanged**, `docs\ican-canio-node.md` §1.1) |
| `0x02C` / `0x02D` | controller → node | landing call LED bitmaps (**unchanged**) |
| `0x040 + n` | node → controller | landing call button (**unchanged**) |
| **`0x2A0`** | **PC → node** | upload command + payload |
| **`0x2A1`** | **node → PC** | upload ack / status / ident |
| **`0x2A2`** | **controller → node** | **V2.0: the next lift's assigned stops** — 8 bytes, bit *n* = floor *n* is an assigned stop (`DLC 1, D0=0` clears). Same idiom as `0x02C`/`0x02D`, see `docs\lcd-node-v2-milestone.md` §5.3 |

`0x2A0`/`0x2A1` were picked by elimination: the controller firmware decodes only `0x13`-`0x19`,
`0x26`, `0x280`, `0x290` on CAN-V and `0x300`-`0x3CF` on CAN-H, while the measured bus carries
`0x010 0x01D 0x01F 0x020 0x021 0x023 0x024 0x02C 0x02D 0x031-0x037 0x03D 0x0B0 0x0E0`. `0x2A0`/`0x2A1`
are outside all of them, so the iCAN ignores the traffic; the node's filter accepts everything
(mask 0), so it needs no change either.

## 2. Frame layout

**PC → node, `0x2A0`, always 8 bytes**

```
D0      opcode
D1      argument 0   (object id, format index, command)
D2..D7  payload      (6 bytes)
```

| opcode | name | D1 | D2..D7 |
|---|---|---|---|
| `0x01` | `PING` | 0 | — → node answers `IDENT` |
| `0x02` | `BEGIN` | object | `D2D3` = total length (u16 LE), `D4..D7` = CRC-32 (LE) of the whole object |
| `0x03` | `DATA` | sequence (u8) | 6 payload bytes |
| `0x04` | `END` | 0 | — → node verifies length + CRC, writes the inactive slot |
| `0x05` | `APPLY` | command | `D2` = argument |
| `0x06` | `READ` | object | `D2` = offset hi, `D3..D7` = offset lo/len → node streams the object back |
| `0x07` | `ABORT` | 0 | — drops the partial transfer |

`APPLY` commands: `1` = activate layout index in `D2`, `2` = commit settings, `3` = soft reset,
`4` = factory defaults (vendor picture mode), `5` = set node floor address in `D2`.

**node → PC, `0x2A1`, always 8 bytes**

```
D0      status   0 = ACK, 1 = NAK/error, 2 = IDENT, 3 = DATA (READ reply)
D1      detail   ACK: next expected sequence | NAK: error code
D2..D7  payload  IDENT: D2 = model, D3 = fw major.minor, D4 = slots used,
                 D5..D7 = bitmask of the objects present (bit0 font, bit1 layout, bit2 labels)
```

Error codes: `1` bad opcode, `2` bad object, `3` sequence mismatch, `4` out of sequence BEGIN,
`5` length/CRC mismatch, `6` flash write failed, `7` transfer not open, `8` slot busy.

## 3. Transfer rules

* `BEGIN` opens a transfer for **one** object; a second `BEGIN` before `END` restarts it (that is the
  recovery path after a timeout).
* `DATA` carries a wrapping 8-bit sequence, starting at 0. The node ACKs with **the next sequence it
  wants**, so a lost frame is retransmitted simply by resending from that number.
* The PC sends at most **4 data frames between acks**, which keeps a 6-byte stream from overrunning
  the node's 3-deep RX FIFO while staying fast.
* `END` is only sent after the last byte; the node answers `ACK 0` once the object is committed to
  the **inactive** slot, `NAK 5` on a CRC/length mismatch, `NAK 6` if the flash write failed.
* Nothing changes on screen until `APPLY 1 <format>`, so a half-finished upload can never show.

## 4. Objects

| id | object | contents |
|---|---|---|
| 1 | `FONT` ×8 | `"FNT1"`, slot 0-7, cell width/height in px, bpp, code table, then glyph bitmaps. **Slot 0 is the node's own menu font** and must carry the full printable ASCII at 8×16; slots 1-7 belong to the design (one per distinct family/weight/height, so every text element can have its own font) |
| 2 | `LAYOUT` **×4** | `"LYT1"`, design index 0-3, background colour, element count (≤6 text boxes), then the element array (§4.1) |
| 3 | **`MAP1`** | `"MAP1"`, row count, then per row: `u8 crep code (0-63)`, `u8 design index`, `u8 len`, `len` printable chars — **the iCAN CREP code decides what is shown**: the label goes into the floor box *and* the design index selects the layout that is painted (`map.c MAP_Design()`). A code with no row falls back to the first row's label and to the configured mode, so an unmapped code never leaves the box empty |
| 4 | `SETTINGS` | `"SET1"`, orientation, protocol (CREP/CAN), beep, node floor, active mode, map rows, **`mode_owner[4]`** (cabin/landing) |
| 5 | **`ARR1` ×3** | `"ARR1"`, arrow index 0-2 (up/down/both), `u16 w`, `u16 h`, bpp, transparent colour, RLE payload — the PNG arrows, V2.0 |
| 6 | **`BGD1` ×≤4** | `"BGD1"`, design index, `u16 w`, `u16 h`, format (0 = solid colour, 1 = RLE), payload — the background picture, V2.0 |

### 4.0 How an object's index is carried

`BEGIN` has no spare byte, so an object's index travels in **byte 4 of its first `DATA` frame**. That
works because for the kinds that *have* an index, byte 4 already is it: `FNT1` → font slot,
`LYT1`/`BGD1` → design index, `ARR1` → arrow index. `MAP1` and `SET1` carry no index at all (byte 4 is
the row count and the orientation) and exist once each, so the node always files them as **index 0**. A
pack needs no extra field for this - it only has to follow the layouts above.

There is **no vendor label table involved**: whatever the controller sends as a CREP code, the node looks it
up in `MAP1` and draws that row's text in the floor box on that row's layout (§4.5). A code with no row keeps
the first row's label and the configured design, so the panel never goes blank.

**50 and 52 are the exception** and have no row on purpose: they are the two out-of-service codes, handled in
firmware as `ET_OOS` / `ET_OOSF` elements. Code 50 paints the design that carries the "out of service" box,
code 52 the one with "out of service - F", each with the text typed into that element, and the floor box is
left empty. Nothing in the map, nothing in the menu.

### 4.1 Element (16 bytes, or 18 in LYT2)

One element record, little-endian, as written by the designer:

| off | size | field |
|---|---|---|
| 0 | 1 | type (`1` text, `2` floor, `3` arrow, `4` lamp, `5` rect, `6` line, `9` next stops, `10`/`11` OOS) |
| 1 | 2 | x |
| 3 | 2 | y |
| 5 | 2 | w |
| 7 | 2 | h |
| 9 | 1 | font slot (0 = the node's own 8×16 menu font) |
| 10 | 1 | align (0 left, 1 centre, 2 right) — see the text note below |
| 11 | 1 | valign (0 top, 1 middle, 2 bottom) |
| 12 | 1 | fg palette index (255 = transparent) |
| 13 | 1 | bg palette index (255 = transparent, else the box is filled) |
| 14 | 1 | glyph height in px, **low byte** |
| 15 | 1 | arrow set (0 up, 1 down, 2 both) |
| — | — | *LYT1 ends here (16 bytes)* |
| 16 | 1 | **LYT2:** letter spacing, signed px added to the glyph advance (`cellW + spacing`) |
| 17 | 1 | **LYT2:** glyph height **high byte** — the 255 px ceiling is gone |

`LYT2` uses the same header (`"LYT2" u8 index u8 bg u8 count`) and 18-byte records; the string pool follows the
element array exactly as before. The node accepts both: an `LYT1` pack keeps its 16-byte stride, zero spacing
and 8-bit height, so old packs keep working. Letter spacing is what removes the phantom gap a narrow `I` leaves
in a fixed-cell font (`cellW` 8 with a 2-px glyph), and the 16-bit height lets a floor number be as tall as the
panel (the node draws at `round(height / rasterCell)` up to ×8).

**`align` on a TEXT element (V2.22).** A text element carries no box (`w = h = 0`, V2.13), so there is nothing to
align *inside* — but the byte is still meaningful, and it is the anchor of the run itself:

| `align` | meaning for `w = 0` |
|---|---|
| `0` | `x` is the **left edge** of the run (every pack before V2.22) |
| `1` | `x` is the **middle of the ink**: the node starts the run at `x - text_w/2` |
| `2` | reserved (right edge; the designer does not emit it for text) |

The designer writes `1` for the **floor** element and centres its own preview the same way, because that label
changes length at runtime (`1`, `12`, `GF`): every length is then centred on the same point, on the canvas and on
the glass. Other text elements keep `0`, so an existing pack draws exactly as it did. A run that would leave the
panel is clamped flush to the edge here as everywhere, which is why a centre-anchored element should sit at least
half of its widest label away from the left and right edges (the designer clamps `x` to `w/2 .. LCD_W - w/2`).


```
u8  type      1 = static text, 2 = floor label, 3 = arrow, 4 = call indicator,
              5 = rectangle, 6 = line, 7 = building name, 8 = bitmap ref,
              9 = assigned stops, 10 = "out of service" box, 11 = "out of service - F" box
u16 x, u16 y           top-left
u16 w, u16 h           box (0 = auto for text)
u8  font       0-7: 0 = the node's own menu font, 1-7 = an element font (see §4.3)
u8  align      0 = left, 1 = centre, 2 = right
u8  valign     0 = top, 1 = middle, 2 = bottom
u8  fg         palette index (§4.2)
u8  bg         0xFF = transparent
u8  size       the text height in px (0 = the slot's raster height). The designer rasterises a font at
               height/scale, so the node's scale = round(size/cellH) and it draws the element at the
               height that was asked for. One byte, so 255 px is the tallest an element can ask for;
               the cell itself tops out at 96x128 px (font.c holds one glyph in 1536 B).
u8  arrow      arrow glyph set index (only for type 3)
```

**"Out of service" (element types 10 and 11).** iCAN sends CREP **50** = *out of service* and **52** =
*out of service - F*. Neither is a floor, so the node does **not** overwrite the floor box: it keeps the
last real floor and draws type 10 (while 50 is being received) or type 11 (while 52 is) in its own box,
and clears it again on the next real floor code. Both types take their text from the layout's string pool
exactly like type 1, so the wording is data (`"Out of Service"`, `"Out of Service - F"`), not code. The
designer has `+ out of service` / `+ oos - F` buttons and previews each box only when the previewed CREP
is the one that drives it. Background repainting happens on every render, so an inactive box leaves
nothing behind.

### 4.5 What a CREP code switches (and what it does not)

The map row decides two things at paint time:

* **the label** — `MAP_FloorText(code)` (falls back to the first row when the code has no row);
* **the layout** — `MAP_Design()` returns the *row's* design index (if that design's `LYT1` was uploaded),
  so a landing code paints the landing design and a cabin code the cabin one. `CFG_Mode()` (SET1 / the
  K1-K2 menu) is only the fallback for codes without a row.

The **background is per design**, but a design that has no `BGD1` of its own inherits **design 0's** picture
(`layout.c LAYOUT_Background()`, also for a `BG<n>.BIN` file on the USB volume). So the operator's model
holds: the picture stays, the elements follow the code.

### 4.4 Diagnosing the CAN input (console key `K`)

The renderer only paints what `PROTO_OnFrame()` receives, so "the floor never changes" is answered on the
node, not from the panel:

* **every frame is traced.** `0x010` prints its eight bytes decoded (`can 010: 00 02 … -> code=2 arrows=0`),
  a call-lamp change prints once (`can 02C: call lamp UP on`), and anything else prints
  `can <id> [dlc] <data>  (not for this node)`. No line at all therefore means **nothing reaches CAN1** —
  it is not the filter and not the decoder.
* **`K` prints the peripheral's own view**: `can: rec=N tec=N lec=N ok|warning|error-passive|BUS-OFF`
  straight out of `CAN1->ESR`/`MSR`, then the **RX pin over 2 seconds with a frame count**
  (`can rx  : PB8=1  edges in 2 s=284  frames received=12`), then an internal **loopback** (SILM+LBKM) of the
  frame `0x010 code 2` and a **real ACK test** (see below). The 2 s window replaced a 20 ms one that was a
  trap: one frame at 100 kbit/s lasts ~130 µs, so a controller sending a frame per second lands inside 20 ms
  only ~1 % of the time — it reported "0 edges" on a perfectly live bus. `frames received` is the honest
  number. `K` finishes with `can: receiver re-armed` because the SILM/LBKM loopback plus a mailbox load could
  leave the cell deaf; it now rewrites `BTR`/`INRQ` and re-arms `FMPIE0` before returning.
  * loopback ok + `PB8=1`, 0 edges → **nothing arrives at all**: the transceiver is not delivering
    (pair not on this segment, U7 unpowered, RXD not on PB8). A leftover `BUS-OFF`/`rec=255` from boot
    means nothing here — check `lec`/`edges` on a second `K`;
  * loopback ok + edges > 0 → it hears activity it cannot decode (bit rate, or CANH/CANL swapped);
  * `tec` climbing → it transmits and nobody acknowledges (no second node on the pair, no 120 Ω).
* **`K` also transmits one real frame** (`ICAN_TestAck`, id `0x2A1`, normal mode) and reports whether anything
  ACKed it. This is the discriminator the pin-edge count cannot make, because the loopback runs in *silent*
  mode:
  * `can ack  : ACKed by another node` → the pair is alive, so a deaf receiver is an **RX-path** fault
    (transceiver RXD / PB8);
  * `can ack  : NO ACK - nobody else answering on this pair (tec 0->8) tsr=0x…` → **no other node on this
    segment** (controller unplugged, unpowered, asleep, or no termination). Nothing to receive, so a blank
    floor is the correct behaviour.
* `tools\can-floor.ps1 -Code 2` puts the frame on the bus from the PC through the dongle's SLCAN link
  (TCP 8090 or a serial port). It needs the dongle in **SLCAN** mode: when the dongle sits in its iCAN
  bridge mode, 8089 is open and 8090 is closed, and only its own serial port (ESC `b`) takes it back.
* **the serial lead is also the BOOT0 lever, and that is the usual reason CAN "dies" on the bench.** The
  PROGRAM header carries `BOOT0` (pin 4) and `RESET` (pin 5); on the FTDI lead `DTR` *is* `BOOT0` and `RTS`
  *is* `RESET`. A port opened with DTR released leaves the pin HIGH, so the reset that opening the port
  causes starts **ST's ROM loader**, where `ICAN_Init()` never runs and nothing reads the bus — the
  transceiver still drives PB8, but there is no CAN peripheral behind it. Open the port with
  `DtrEnable = $true` (all helpers in `tools\out` do now) or run
  `landing_node_LCD\tools\ftdi-boot.ps1` once; see `docs\lcd-node-usb-and-boot-trace.md` §3.1 for the
  schematic evidence (PB8 = `CAN_RX`, PB9 = `CAN_TX`, and no net shared with the lead).
  **Confirmed 2026-11-17**: with DTR asserted the same node that had "no CAN" reports
  `can rx pin: PB8=1 edges in 20 ms=700`, `can loopback: TX+RX ok`,
  `can 010: … 0x32 … -> code=50 arrows=0 -> OUT OF SERVICE (50)`, `can 100k: 6 frame(s)` and 0 at
  125/200/250/500 kbit/s — and the panel shows OUT OF SERVICE. Nothing in the CAN configuration changed.
* **ask it after the node has booted**: the application only starts reading the console once its own
  init has finished — the banner ends with `blink start t=<ms>`, about 9 s after reset on this build.
  A `K` sent before that is simply lost, which reads exactly like "the key does nothing".
* **`N` injects the next real floor code** (2 → 3 → 4 → 5 → 2 …) through the same entry point, so the
  render path can be timed without a bus and without a controller that happens to send a different floor:
  a code with no map row keeps the design, which makes it a pure *number* change. Each press prints
  `inject 0x010 floor=N` followed by `render: partial` (only the box was repainted) or `render: full`
  (background + everything) and then `render: <ms> ms`. Measured: **2 ms** for a number change; a design
  switch is still the full path — see `docs\lcd-node-update-speed.md`.
* **`O` injects one synthetic `0x010` frame** through the same entry point a real frame uses
  (`PROTO_OnFrame`), cycling 50 → 52 → a real floor (2), and prints the scene that results plus whether
  the active layout carries the two "out of service" boxes:

  ```
  inject 0x010 code=50
  can 010: 00 32 00 00 00 00 00 00 -> code=50 arrows=0  -> OUT OF SERVICE (50)
  scene: floor=0 arrows=0 oos=1
  layout boxes: ET_OOS MISSING, ET_OOSF MISSING   (MISSING = add it in the designer and re-send the pack)
  ```

  Nothing is transmitted on the bus, so it is safe next to a live controller, and it is the way to prove
  the display path while the node's own RX is still unwired.

The same two tests exist as a web page, which is what to use while somebody stands at the panel:
**`http://127.0.0.1:8088/canlab`** (live frame list with the DLC-1 call frames and the `0x2A1` answers
highlighted, plus a `PING node` button). Endpoints: `/api/canlab` and `/api/canlab/ping`; details in
`..\..\tools\README.md`.

**Measured 2026-11-16** (first run after the move, COM3, `lcdnode-full-v2.3.bin` 41 728 B, `flash exit 0`):

```
can: rec=255 tec=0 lec=2 BUS-OFF
can loopback: TX+RX ok, id=0x0010 code=2
can: the MCU side receives; if the bus shows nothing the fault is CANH/CANL, the transceiver supply or termination
```

Reading: the loopback line proves CAN1, the accept-all filter, the RX0 interrupt and the queue — so the
decoder is not the fault. `rec=255` with `tec=0` is the "hears a bus it cannot decode" case, and `lec=2`
is a **form error**; on a bench where the node's pair is not on a terminated segment (transceiver input
floating) that is the expected signature. The next measurement is the same `K` with the pair on the live
bus: it should read `rec=0 … ok`, and `0x010` traffic should then print
`can 010: 00 02 … -> code=2 arrows=0` (or `tools\can-floor.ps1 -Code 2` can make that frame appear).

**The bus itself, measured the same day** through the WiFi dongle (no firmware work, socket released
afterwards — `tools\can\cansniff.ps1 -NetHost auto`, which finds the dongle by itself):

```
connected 192.168.1.52:8090 at 100000 bit/s (S3)
  010 [8] 00 32 00 06 82 A0 98 80      the floor frame, on the wire
  023 [3] 40 26 0C    02C/02D/036 [8] 00 …     031..037 [8] 00/07/FE …
  03D [8] FF FF FF FF 15 50 00 30     0E0 [8] 80 0A 00 FD 01 00 00 00
frames: 24 in 20 s
```

So the segment is healthy at 100 kbit/s and **carries the very frame this node renders**. With the
loopback passing and `rec=255` on the node, the fault is therefore between the node's transceiver and
that segment — CANH/CANL not on this pair, swapped, no 3.3 V to the transceiver, or no 120 Ω — not the
node's firmware and not the bus.

Two SLCAN details this dongle has: `V` answers `V1013`, and **`L` (open listen-only) is refused with a
BEL** — only `O` opens the channel, which also acknowledges frames. Every tool here uses `C`/`S3`/`O`,
so nothing depended on `L`; a passive capture is therefore not available on this adapter.

**Vendor comparison** (`5inch display ips\Display5inch-Firmware 1398-11-08\ican.c`, checked 2026-11-16).
The vendor's CAN setup matches ours point for point — this is the source to consult, and it does not
contain a transceiver-enable pin or any extra magic:

| item | vendor | ours (`firmware\app\ican.c`) |
|---|---|---|
| pin map | `GPIO_PinRemapConfig(GPIO_Remap1_CAN1, ENABLE)` = CAN_REMAP **10** = **PB8 RX / PB9 TX** | `AFIO->MAPR ... | 0x4000` = same field value |
| pins | PB8 `GPIO_Mode_IPU`, PB9 `AF_PP` 50 MHz | PB8 `0x8` input pull-up, PB9 `0xB` AF-PP |
| bit timing | SJW 1 tq, BS1 7 tq, BS2 2 tq, prescaler 36 → 100 kbit/s | `SJW=0, TS2=1, TS1=6, PSC-1=35` → identical |
| mode | Normal, TTCM/AWUM/RFLM/TXFP off | same |
| filter | 1 × 32-bit, id 0, mask 0 (accept all), FIFO0, `FMP0` IRQ | same |
| frame decode | `0x010` → `(d[1]&0x3F) \| ((d[4]&0x30)<<2)`; `0x02C`/`0x02D` → LED masks by `ican_floor` | same |
| **NART / ABOM** | both **off** (auto-retransmit, no automatic bus-off recovery) | both **on** (deliberate, see `ican.c`) |
| diagnostics | none | `K`: ESR/MSR, RX-pin level + edges, internal loopback; `B`: bit-rate sweep |

So the pins, the timing and the decode are not in question.

**Measured 2026-11-16, under a flood** (`tools\out\floodtest.ps1`, 4 150 × `0x010` code 50):

```
can rx pin: PB8=1 edges in 20 ms=733   (627, 634, 649, 635 on the following K's)
can loopback: TX+RX ok, id=0x0010 code=2
can: rec=255 tec=0 lec=2 <state>
0x010 traces: 0
```

PB8 **is** moving — tens of thousands of edges per second — so the transceiver *is* delivering something;
the earlier "electrically silent" reading was taken on an idle bus. `rec=255` + `lec=2` (form error) with a
live waveform is exactly what a receiver at the **wrong bit rate** looks like, and it also fits CANH/CANL
being crossed or only one line arriving. Since "the vendor programs 100 kbit/s" is documentation and not a
measurement of *this* bus, the node now measures it:

* **console `B` — bit-rate sweep.** The node reprograms its own `CAN1->BTR` over
  **100 / 125 / 200 / 250 / 500 kbit/s** (prescaler 36 / 29 / 18 / 14 / 7, same 1+7+2 tq) and listens
  1.2 s at each, feeding the watchdog, printing `can 125k: 7 frame(s)` per rate. `tools\out\bsweep.ps1`
  floods `0x010` while it runs so every window has traffic. One rate answering means the bus is at that
  rate — change `CAN_BAUD_PRESCALER` in `board.h`; **no** rate answering means the waveform is not CAN
  (transceiver, pair, level) and no register setting can help.
* **the `K` state word was wrong and is fixed.** It used to read `MSR` bits 2..3, which are `ERRI`/`WKUI`
  — so the "BUS-OFF" printed in every earlier log was a wake-up flag, not bus-off. `BOFF`/`EPV`/`EWGF`
  are `ESR` bits 2/1/0 and are now read from there (`ICAN_Counters()`).

This matters because the node has three different inputs and only one of them is CAN (§1: CREP1, CREP2,
CAN). `protocol` (SET1 / the K1-K2 menu) selects only which *two-wire* CREP decoder runs (`main.c`
`CREP_Poll()`); CAN is read unconditionally by `PROTO_Poll()` → `while (ICAN_Pop(...))`, so no input-mode
setting can hide a CAN frame. A frame that reaches `PROTO_OnFrame()` always prints `can <id>: …`.

### 4.6 Scene persistence — what the node shows after a restart (V2.4)

The controller sends `0x010` **only when the landing state changes** (edge-triggered). A node that restarts has
therefore received nothing, and it used to paint its default screen and stay there until somebody pressed a
button — "it was on the glass before the restart and gone after it".

`config.c` now keeps a **second record type in the same flash page** (its own `valid` byte, `0x5B`, so the
settings record and its format are untouched — an update must not force the operator to re-enter the setup):

```
word:  valid:8 = 0x5B | code:6 | arrows:2 | oos:2   (14 bits unused)
```

* `PROTO_OnFrame` calls `CFG_SetScene(code, arrows, oos)` for every `0x010`;
* `main.c` calls `CFG_GetScene()` **before the first paint**, so the restored floor / out-of-service is what
  the boot paint draws;
* wear: the OOS state is written only when it **changes** (rare); the floor number at most **once per 30
  minutes**. The page holds 256 one-word records and is erased when full, and `scene_append()` calls
  `CFG_Save()` first so a scene write can never cost the settings. At a frame per second, persisting every
  frame would exhaust the 10 000-cycle endurance in days.

Measured proof (2026-11-17): inject 50 → `scene: floor=0 arrows=0 oos=1`, `el 4 … render: 126 ms, 1 el`;
reset → `scene: restored code=0 arrows=0 oos=1` on the boot line, glass shows OUT OF SERVICE with **no frame
on the bus**.

### 4.7 Is the CAN input traced all the time?

Yes, and the polling has no mode gate:

* `PROTO_Poll()` drains the RX queue unconditionally in the main loop (`while (ICAN_Pop(...))`), so `AUTO`,
  `CREP1`, `CREP2` or `CAN` in SET1 cannot stop a frame from being handled;
* every frame is printed: `can 010: … -> code=N arrows=N`, `can 02C/02D: call lamp … on|off` (on change), and
  `can 0x<id> [dlc] …  (not for this node)` for everything else. A 12 s capture of the live bus lists
  `0x010`, `0x023`, `0x024`, `0x031`-`0x037`, `0x03D`, `0x0B0`, `0x0E0`;
* latency from frame to glass: **126 ms** measured for the OOS box (inject → painted), i.e. the node is far
  faster than the controller's own cadence (~0.6–1 frame/s). During a full repaint frames wait in the CAN RX0
  interrupt queue and are applied immediately afterwards.


### 4.8 CAN health counters (console key `I`, V4.2)

`I` prints **one line** on demand and nothing per frame:

```
can: txnom=0 fovr=0 ldata=0 lctl=0 over=0 txwmax=37 irq=1 polldrn=0
```

| token | meaning |
|---|---|
| `txnom` | answers `ICAN_Send()` could not queue because all three bxCAN transmit mailboxes were busy (a dropped answer) |
| `fovr` | FIFO0 overrun events seen — a frame lost in hardware (nothing else can reveal it) |
| `ldata` / `lctl` / `over` | receive-ring losses: bulk DATA dropped, session-control frames dropped (**must stay 0**), frames replaced in a full ring |
| `txwmax` | longest transmit-mailbox wait ever seen, in poll iterations: 720 = one worst-case 8-byte frame at 500 kbit/s = 0.23–0.26 ms |
| `irq` / `polldrn` | 1 = the RX0 interrupt / the main-loop drain has carried at least one frame since boot |

All values are **cumulative since reset**: press `I` before and after a run and subtract. The counters exist in
every build; `I` is the only thing that prints them outside a `DIAG_TRACE` build (which prints per frame and is
not usable for a full-size upload). In a production build `I` answers only when no upload is open — the console
is muted while `PROTO_IsBusy()` (`uart.c`); a DIAG build answers at any time.


A font on the node is **one glyph raster**: one family, one weight, one cell height. `FONT_SLOTS` is 9;
slot 0 is reserved because `menu.c` draws the whole on-glass menu with `FONT_DrawChar(0, ...)` — it must
hold the full printable ASCII at 8×16. Slots 1-8 hold whatever the design uses (`ELEMENT_MAX` is 8, so every
element of a design can have a font of its own), and an element's `font` byte says which. The designer
derives those slots from the elements themselves (one slot per distinct family/weight/height), which is what
lets every text element have its own font: editing one element's font can no longer change another element,
because there is no shared "panel font" left.

The node keeps only the 12-byte header of each slot in RAM and reads a slot's 128-byte code table from
NAND when a text in that slot is first drawn (`FONT_Prepare` in `font.c`) — one page read per text per
repaint, in exchange for 9 slots costing less RAM than the 3 fully-cached slots of V2.3.

The text of a `static text` / `building name` element follows in the layout's string pool; a
`floor label` element shows whatever `LABELS` maps the current floor to. A background picture is
**not** part of a layout over CAN: a full-panel bitmap is a flash asset of its own (the designer
previews it so the framing is right before that asset is generated).

### 4.2 Palette

Six fixed colours, so a layout never needs RGB data: `0` black, `1` white, `2` amber (call),
`3` green (up / free), `4` red (down / busy), `5` blue (idle). The designer previews the same six.

## 5. Budget — why this fits

| item | bytes | frames | time at 100 kbit/s |
|---|---|---|---|
| font 8×16 ASCII (96 glyphs) | 1 536 | 256 | ≈ 0.6 s |
| font 40×64 digits + letters (36 glyphs) | 11 520 | 1 920 | ≈ 4.5 s |
| three layouts + labels + settings | ≈ 900 | 150 | ≈ 0.4 s |

6 payload bytes per frame, bursts of 4 with one ack, and the bus is at **0.4 %** load
(`docs\ican-can-live.md`), so a complete re-skin of a node is a few seconds and a wording change is a
handful of frames.

A full 854×480 frame would be **819 840 bytes** — that is exactly why the node renders locally and
only the description travels over CAN.

## 6. Safety

* Flash is written **slot by slot**: the inactive copy is written and CRC-checked first, then a
  16-byte header swap makes it active. A power cut leaves the previous layout live.
* The vendor picture mode stays reachable (`APPLY 4`), so a bad upload is always recoverable.
* Upload traffic never uses an ID the controller decodes, and runtime frames keep working during a
  transfer (the node keeps servicing `0x010` between chunks).

---

## 7. UART transport — same frames, no dongle

The **PROGRAM** header (XH-6: GND / VUSB / RX / TX / BOOT0 / RESET) is already on every board for
flashing, so on a bench with no CAN dongle the *same* upload protocol runs over it. This is not a
second protocol: the payload is the **identical 8-byte frame** of §2, only the carrier changes, so
the node has one parser (`PROTO_OnFrame`) with two readers.

```
UART: 2 000 000 baud, 8N1, no flow control   (the vendor firmware's UART_SPEED, so a board in the
                                              vendor picture mode still sees sane bytes)

PC → node   0xA5  then the 8 bytes of a 0x2A0 frame      (9 bytes on the wire)
node → PC   0xA5  then the 8 bytes of a 0x2A1 frame
```

`0xA5` exists only to resynchronise: UART is point-to-point and framing errors are rare, but a
half-written frame during a reset must never be mistaken for an opcode.

Rules:

* Everything in §3 applies unchanged — `BEGIN`/`DATA`/`END`/`APPLY`, 4 data frames per ack, sequence
  numbering, CRC-32.
* **Faster by three orders of magnitude**: 9 bytes per frame at 2 Mbaud is 45 µs, so a 4.7 KB pack
  is ~640 frames ≈ **30 ms on the wire** (versus seconds on a 100 kbit/s bus). The acks, not the
  wire, dominate: expect a few hundred ms end to end.
* **Who listens**: the *application* firmware, while it is running normally. Flashing the firmware
  itself stays with the bootloader (`firmware/boot/boot.c`, §`docs\lcd-node-uart-flash.md`): the
  bootloader answers a firmware image, the application answers a pack. Both are the same lead, and
  the node simply ignores `0xA5` frames until it is booted.
* The node must be **out of the vendor picture mode** to answer: the vendor firmware prints its boot
  banner at 2 Mbaud but knows nothing about `PK01`, so an upload to it looks like "sent, no ack".
  That is the expected result before the renderer is flashed, and the tools say so instead of
  hanging.

Host tools:

| tool | transport |
|---|---|
| `tools\lcd-upload-uart.ps1` | serial: `-File pack.bin -Port COM5` (2 Mbaud) |
| `tools\lcd-upload.js` | CAN: dongle SLCAN TCP 8090, host discovered (`--host` overrides, `ICAN_DONGLE_IP` or `tools\out\ican-wifi.txt` is the cache) |
| `POST /panel/lcd?via=uart&port=COM5` | the designer's **send over serial** button |
| `POST /panel/lcd?via=can` | the designer's **send over CAN-V** button |

Both host tools print per-object `ACK`/`NAK` and refuse to `APPLY` when an object failed, so a
half-uploaded pack never reaches the screen (`APPLY 1` is the last thing sent, as in §3).

---

## 8. The data path, end to end

One bundle, two carriers, one store, one renderer. Nothing in the node's display code knows whether
the bytes arrived over CAN or over UART.

```
 designer (browser)                     host                                node
 ─────────────────                      ───────────────────────────         ─────────────────────────────
 canvas + fonts + map                   pack  PK01                         proto.c   BEGIN/DATA/END/APPLY
   │  build node pack                    │                                  │  sequence acks, CRC-32
   ▼                                     ▼                                  ▼
 PK01 bundle  ── send ──▶  converter:  pack → 8-byte frames  ──0x2A0──▶  store.c   ── A/B slots in NAND
                           • CAN  : tools\lcd-upload.js                            (the ONE data source)
                           • UART : tools\lcd-upload-uart.ps1                        │
                           • GUI  : POST /panel/lcd?via=can|uart                     │ APPLY swaps the slot
                                     │                                              ▼
                                     └───────0x2A1 (acks, IDENT, READ reply)──  layout.c / font.c / map.c
                                                                                   render into the panel
```

### 8.1 The two frame types

| id | direction | job |
|---|---|---|
| **`0x2A0`** | host → node | **write**: `PING`, `BEGIN`, `DATA`, `END`, `APPLY`, `ABORT` (§2) |
| **`0x2A1`** | node → host | **read**: `ACK`/`NAK` with the next expected sequence, `IDENT` (fw version, objects present), and the `READ` reply stream (§2) |

`READ` (`0x06`) is the reverse direction: the host asks for object *n* at offset *o*, the node streams
it back on `0x2A1`. That is what lets the GUI **verify** a node — read the objects out and diff them
against the canvas — instead of trusting the log of a previous upload. A third id, `0x2A2`, is defined
for runtime data (the assigned-stops bitmask, §1) so that "what to show" and "the design" never share
a frame type.

All three are 11-bit standard frames on CAN-V at 100 kbit/s and all three sit outside every id the
iCAN controller decodes, so an upload is invisible to the lift.

### 8.2 Who reads what (the "modules update the data source" rule)

| module | owns | reads from |
|---|---|---|
| `store.c` | the **only** place data lives: A/B slots + CRC in NAND, config in flash | NAND |
| `font.c` | glyph bitmaps, 3 slots | `store` (`FNT1`) |
| `layout.c` | elements: type, **x, y, w, h**, font, align, fg/bg, text size; arrows; background strips | `store` (`LYT1`, `ARR1`, `BGD1`) |
| `map.c` | code → (text, design) | `store` (`MAP1`) |
| `proto.c` | the state machine | nothing — it writes through `store` |
| `menu.c` | edits a few fields (mode, floor, map rows) | `store` + `config` |

An upload therefore touches **one** module's data; the renderer just re-reads it. That is the whole
"firmware creates the display output from the data source" idea, and it is why a wording change is
a few hundred bytes rather than a new picture.

### 8.3 Timing over the dongle

4.7 KB pack ≈ 800 frames ≈ **2 s** at 100 kbit/s with the 4-frames-per-ack rule; the GUI's
`send over CAN-V` button returns when the last object is acked. The SLCAN socket takes **one** client,
so `POST /panel/lcd?via=can` closes the GUI's own socket and hands it to the sender, then reopens it
on the next poll — otherwise the CAN tabs and the upload would fight for port 8090 (§7).


