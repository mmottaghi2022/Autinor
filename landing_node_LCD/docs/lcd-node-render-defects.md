# LCD node — why the glass did not match the designer

Each symptom below was traced to a specific line of code, not to the panel. This is the record of the
"the floor number is pixelated, the curve is incomplete, the text size is wrong, not all texts are shown,
the background colour is wrong" round (V2.2, 2026-11-15).

## 0. THE root cause: NAND was never erased before programming

`store.c: STORE_Begin()` wrote objects at `s_dir.nextPage` and never erased anything. NAND can only
program bits 1 → 0, so any page that already held data (every page after the first upload, and every page
after an aborted upload, because the committed directory still points at the old `nextPage`) came out as
**AND-ed garbage**. That single omission explains almost every "the node is lying" symptom:

* the host's bytes arrive intact, the CRC at END matches, the object is **"ACK (committed)"** — and the
  object then reads back as rubbish;
* `LAYOUT_Load()` sees a bad magic → no `lyt1:` lines, `count=0`, no text, no elements;
* `map_load()` sees a bad magic → `map=0 rows`, so `s_ready=0` → `content: none` → the node paints its
  **fallback screen**, not the design. That is the "wrong background colour, missing texts" the operator
  sees. The design was never the problem; the node was not reading the pack at all.

Proof after the fix: `STORE dir ... map=4 ready=1`, `content: ok`, `lyt1: 2 len=98 ... count=5`.

Fix: allocation is block-aligned (`NAND_PAGES_PER_BLK`) and every block an object needs is erased in
`STORE_Begin()` before the first byte is written, so an object never shares a block with a live one.

## 1. Some texts are never drawn — the font does not carry their letters

`Lcd_node_gui/index.html`, `charset(slot)`: slots 1 and 2 were built from **the digits plus the MAP
labels only**. An element's font slot is chosen by its own `size` (`slotForSize`), so a `name` or `text`
box with `size >= 19` landed in slot 1/2 — and `FONT_DrawChar()` (`firmware/app/font.c`) returns
immediately when `font_index()` finds no glyph. "LANDING", "CABIN A", any letter of any literal string was
simply absent from the font object: **the layout was right, the text had no glyphs**.

Fix: `charset()` now walks **every element of every design** whose size puts it in that slot and adds its
literal text, plus every MAP label in both its typed and upper-case form (the floor text travels through
MAP1 unchanged). `FONT_CODES_MAX` (128) still bounds it.

## 2. A design could lose elements — and sometimes all of them

`firmware/app/app.h`: `ELEMENT_MAX 6`, `DESIGN_BUF 256`.

* `LAYOUT_Load()` accepts a count only if `count <= ELEMENT_MAX`; **7+ elements meant count = 0**, i.e. the
  whole design parsed to nothing and the glass showed only the background.
* 7 B header + 6 × 16 B elements = 103 B, so a 256 B object left ~150 B for the string pool — the last
  string of a design fell off the end of the object.

Fix: `ELEMENT_MAX 8`, `DESIGN_BUF 384` (RAM cost +656 B, paid for by the two changes below).
`checkDesigns()` in the designer now enforces the same two numbers.

## 3. The floor number is pixelated and its size is wrong

The node can only multiply a glyph by a **whole number** (`scale_for()` → `size / cellH`, capped 8) with
nearest-neighbour replicas, and the rasters were fixed at 8×16 / 24×32 / 48×64. A floor element asking for
`size = 200` therefore drew a 48×64 raster at ×4: blocky, and 192 px tall instead of 200.

Fix (`index.html`, new `syncFontCells()`): each slot's cell is rasterised **at the height the design asks
for** (≤ 128 px), and the element's `size` is written back as exactly that cell height, so the node draws
at scale 1 — what the canvas shows is what the glass shows.

Firmware side: `font.c`'s glyph buffer was `bits[512]` (a 64×64 cell). A 96×128 cell needs 12 × 128 =
1536 B, and `FONT_DrawChar()` was silently refusing anything larger. It is now `bits[1536]`; the RAM came
from `layout.c` (`ObjReader` 1 KB → 512 B) and `store.c` (`map_load()` buffer removed entirely — see 5).

## 4. Incomplete curve / wrong background colour

Two separate causes, both in the picture path:

* **Colour**: the colour pipeline is `0x00BBGGRR` everywhere — `NODE_COLOR` in the designer,
  `LCD_Pixel()`/`LCD_FillArea()` put **B, G, R** on the wire, MADCTL = 0x68 has the BGR bit set, and
  `bgRaw24Object()` writes B, G, R. That is consistent, so a 24-bit (format 3) picture reproduces the
  designer's colours exactly. Format 2 (4 bpp, 16 colours) does **not**: 16 colours cannot carry a soft
  curve or a gradient, which is why a picture sent without "full colour 24-bit" looks both mis-coloured
  and incomplete. Send format 3 for anything photographic.
* **Truncation**: `NAND_StreamToLCD()` dropped the 1–2 bytes left over at each 2 KB page boundary, so
  every pixel after the first page was shifted and the picture scrambled from the third row down. Fixed
  (carry buffer, `nand.c`).

## 5. `map=0 rows` — the floor text goes blank

`store.c: map_load()` used a 1 KB static buffer for MAP1. Cutting it to 256 B to free RAM for the glyph
buffer made a real map (5 B + rows × (3 + text)) fail to load: `STORE_MapCount()` returned 0, `IDENT`
reported `map=0 rows`, and every floor box rendered empty. It is now parsed **row by row with three small
reads**, so it cannot overflow and costs no buffer at all.

## 6. Upload speed was never the baud rate

`proto.c` acked every **4** data frames. Four frames carry 24 B, and one ack costs a round trip over the
FTDI virtual COM port (16 ms latency timer + host polling) ≈ 80 ms → **300 B/s at both 115 200 and
921 600**. A 1.2 MB picture would have taken an hour, which is what "the GUI is stuck" looked like.

Fix: ack every **32** frames (288 B per round trip) in `proto.c` and in `tools/lcd-upload-uart.ps1`
(`$sent % 32`). Both sides must agree on that number.

## Round 2 (the 12:05 pack): restart loop, half-drawn floor number, 215 s upload

* **The node reset in the middle of the floor number.** `font.c: FONT_DrawChar()`'s *opaque* path had no
  watchdog feed at all — it wrote a whole glyph cell before returning. With the new 96×128 rasters one
  glyph is 12 288 pixels, i.e. longer than the 1 s IWDG period on the bit-banged bus, so the node reset
  part-way through the text; because it repainted from scratch on every boot it looked like a continuous
  restart. One `IWDG->KR` write per glyph row fixes it, and `LCD_FillArea()` now feeds every 1024 pixels
  instead of 8192 (46 µs/px measured ⇒ 8192 px was 0.38 s between two feeds).
* **A 33 KB pack took 215 s.** `OP_END` sets `g_scene.dirty` and the painter only required 200 ms of line
  silence — but the host has ~1.2 s gaps between objects, so the node started a **full 19 s repaint in the
  middle of the pack**: every following object timed out and PING was answered with console text instead
  of a frame ("the node is talking but sent no IDENT frame"). `proto.c` now stamps `g_lastCommitMs` and
  `main.c` refuses to repaint for 3 s after a commit. Measured after the fix: same 32 856 B pack,
  **215 s → 22.1 s**, 15/15 committed, `IDENT … map=4 rows mode=3`.
* **Design 0's background is not in the pack.** Decoding `lcd-pack-120730.bin`: `BGD1` objects exist only
  for designs 1, 2 and 3 (14 B each, `w=0 h=0 fmt=0` → solid) and **none for design 0**, because "picture
  already on the node" was ticked and `bgObject()` returns null for it. The node therefore keeps the
  design‑0 picture stored *before* the erase fix — corrupt pixels, wrong colours. Untick it once (or clear
  the picture) so a real BGD1 travels; after that, skipping is safe.

## Round 3: "the background picture does not have true colours" — is RGB decoded correctly?

Checked offline, with numbers, before touching anything. Result: **the decode is correct**; the packs that
look wrong are the ones whose background is not full colour.

### 1. The bytes in the pack are B, G, R and they are the source picture's bytes

`lcd-pack-131456.bin` (1 262 631 B, `PK02`, 16 objects) carries `BGD1 design 0: 854x480 format 3, payload
1 229 760 B`. Comparing that payload with `bgImage` from `packs\lcd-node-project.json` (1672x941 PNG,
fitted the way `bgObject()` does it — keep aspect, centre, letterbox):

```
mean |error| over 12 pixels:  bytes as BGR = 3.6    as RGB = 50.0    as GRB = 49.8
```

Reading the payload as `B,G,R` reproduces the source; reading it as `R,G,B` is off by 50 levels. So the
designer's `bgRaw24Object()` (`index.html:999-1008`, `w.u8(px[i+2]); w.u8(px[i+1]); w.u8(px[i])`) is right.

Decoding the whole pack through `tools\lcd-pack-render.js` (which **did not handle format 3 at all** until
now — it silently drew no background, so a full-colour pack could never be checked on the PC) and comparing
the 854x480 result with the source at 7 920 sample points:

```
mean |dR|+|dG|+|dB| = 11.9 / 765   (channel swap would be ~150-250)
artefacts: tools\out\pack-bg-raw24.png   (true colour)   tools\out\pack-bg-16col.png  (16 colours)
```

### 2. The firmware and the panel agree with that order

* `LCD_Pixel()` sends `colour>>16` first, i.e. **B, G, R** for a `0x00BBGGRR` word (`lcd.c:427-435`);
* `LCD_FillArea()` does the same (`b`, `g`, `r` from `>>16`, `>>8`, `0`);
* init sets `0x3A = 0x77` = **18-bit, 3 B/px** (`lcd.c:60`), and `LCD_Orientation()` writes MADCTL
  `0x08 / 0x68 / 0xC8 / 0xA8` — **bit 3 (BGR) set in all four orientations** (`lcd.c:177-201`).
  **V2.21 correction:** the fourth value used to be `0x28`, which is `0x68` with MX cleared — a *mirror* of
  the landscape frame, not its 180° rotation (that is why ROTATE on a landscape design came out mirrored).
  A 180° turn is the mode `^ 0xC0` (both mirrors): `0x08 ^ 0xC0 = 0xC8`, `0x68 ^ 0xC0 = 0xA8` — the same rule
  the common driver tables follow (`MX`/`MY` = their rotation 0/2, `MV`/`MX|MY|MV` = their rotation 1/3);
* the vendor's own driver does exactly the same: `LCD_MADCTL_BGR | MX | MY` (`lcd_mem.c:290-304`),
  `LCD_WriteColor()` sends `>>16` then `>>8` then `>>0` (`lcd_mem.c:258-271`), and a 24-bit BMP is
  B,G,R by definition — which is why their pictures are right.

### 3. So why does the glass look wrong? Because of *which* background it is drawing

Every recent pack, by design range:

| pack | BGD1 for design 0 |
|---|---|
| `lcd-pack-131456.bin` (1 262 631 B, 13:14) | **854x480 format 3 (RAW24)** — true colour |
| `lcd-pack-104945.bin` / `lcd-node-pack (12).bin` (1 243 971 B) | **854x480 format 3 (RAW24)** — true colour |
| `lcd-pack-161349.bin`, `lcd-node-pack (10)/(11).bin` (425 152 B) | 854x480 format **2 = 16 colours** (205 504 B) |
| `lcd-pack-120730.bin`, `lcd-pack-124047.bin` (32 856 B) | **no BGD1 for design 0 at all** |

* a format-2 background is 16 colours by construction — a photograph looks posterised, which reads as "not
  true colours" but is the encoder the operator chose (the designer picks format 3 only when
  **full colour 24-bit** is ticked);
* a pack with **no** BGD1 for design 0 leaves whatever was on the node before — and before the erase fix
  (`§0`) that object was corrupted, so it shows garbage colours.

### 4. New: the panel side can now be measured on the bench (`C`)

`lcd.c: LCD_ColourTest()` (console **`C`**) answers the half that cannot be checked from here:

1. reads back `COLMOD (0x0C)` and `MADCTL (0x0B)` and prints them — `COLMOD` must be `0x77`, and the BGR bit
   must be set, or "red and blue are swapped" is printed instead of a guess;
2. paints six bars (blue, green, red, white, amber, grey) **each in two halves**: left through
   `LCD_Pixel()` (the path elements and format-2 backgrounds use), right through `LCD_FillArea()` (the
   padded-strobe path). Equal halves mean the strobe is innocent; a seam means it is;
3. prints the first 16 bytes of the stored design-0 background — `"BGD1"`, index, w, h, format and then
   pixel 0 as `B G R` — so the NAND contents can be compared with the pack and with the designer.

That is the one measurement still missing: it needs the board, and the board is not reachable from this
session (`ftdi-flash.ps1`: "the chip did not answer 0x7F - it is not in the ROM loader", and COM5 is silent).

## Still open

* Format 3 paint time with the 2 KB NAND page buffer (expected ~17 s for 854×480×3).
* Whether a 96×128 Arial-Black raster is good enough on the glass at ~200 px, or whether the floor slot
  should be allowed a 128×192 cell (needs ~2.5 KB of glyph buffer, i.e. another RAM trade).
* `lcd-read-obj.ps1` returns garbage for every kind (layout 0 as well as the map), so it cannot be used to
  audit the store until it is fixed: the node's own console (`STORE dir`, `lyt1:`) is the reliable source.

## Round 4 — closed: the panel was right, the node was drawing the wrong picture

A photo of the glass (`IMG_0756.jpeg`) showed the sunset-over-a-lake design as an **all-blue** scene.
Measured against the picture that was in the project (`|R-B| > 20`, which is immune to a phone's white
balance), over 102 480 / 43 253 samples:

```
sent picture : warm 28.1 %   blue 58.7 %    warmest pixel RGB 254,105,11 (R-B = 243)
glass (photo): warm  2.1 %   blue 86.1 %    warmest points = 164,154,67 ("CABIN A" text) and 127,79,41
bluest on the glass 0,86,241   where the source has 0,31,84  ->  the blues are simply x2.9 exposure
```

So the picture's red-orange was **absent**, while the amber **text** on the same photo was warm. Three
independent artefacts settled it:

| artefact | what it proves |
|---|---|
| `tools\out\json-bgImage.png` (the project's `bgImage`) | the design really is a sunset: blue sky, orange band, orange water |
| `tools\out\pack-bg-raw24.png` (the 13:14 pack decoded by `lcd-pack-render.js`) | the **pack carries the orange correctly** |
| `IMG_0756.jpeg` | the glass does not show that pack's background |

If the encoder, `LCD_Pixel`, the panel's BGR bit or MADCTL were wrong, the element text would be wrong
too — it is not. The only consistent explanation is the one in §3: the node was painting a background
that was either **format 2 (16 colours)** or **missing altogether for design 0**, so it kept the stale,
corrupted object from before the erase fix (§0).

**Resolution: no firmware change.** Uploading a pack with **full colour 24-bit** ticked (format 3) — and
unticking "picture already on the node" once for the design whose `BGD1` was absent — made the glass
match the designer. Confirmed by the operator: *"the picture is good now"*.

The `C` diagnostic (`LCD_ColourTest()`) stays in the firmware as a bench check: it separates the painter
(`LCD_Pixel` vs `LCD_FillArea`), the panel format (`COLMOD`/`MADCTL` read-back) and the stored object
(`BGD1` header + first pixel as `B G R`) so this class of doubt never needs a photo again.

Lesson worth keeping: **a missing or reduced-colour background looks exactly like a colour bug.** Check
`bg:`/the pack's `BGD1` format first, then the painter.

## Round 5 — closed: one font per panel, and a number that shrank to fit its box

Two complaints from the same screen, both of them the **designer**, not the glass:

1. *"when I change the font the font of all elements change"* — true by construction. The page kept three
   rasters and a single family dropdown whose handler was literally `FONTS.forEach(x => x.family = v)`,
   and every element read its family back through that same list (`fontOf()` →
   `FONTS[slotForSize(e.size, e.font)]`). There was no per-element font to edit.
2. *"the floor number text height is smaller than it should be … it seems the GUI scales the font to fit
   the box"* — also true. `syncFontCells()` sized each slot's cell to the largest `size` in that slot,
   **capped it at 128 px** (the biggest glyph `font.c` can hold) and then wrote that height back into every
   element: `e.size = FONTS[slot].cellH`. The operator's design 0 asks for a **300 px** number and the file
   carried 128 px, on the canvas and on the glass. On top of that `layout.c draw_text()` shrank the run
   until it fitted the element's own `w`/`h`, so a 3-digit number at scale 2 fell back to scale 1 because
   570 px is wider than its 420 px box.

| where | before | now |
|---|---|---|
| project JSON | 3 shared rasters + `font: <slot>` + `size` | `fontFamily` / `fontBold` / `fontPx` **on each element**, `sysFont` for the menu |
| designer | one family dropdown rewrote all three rasters | the Element card has family / bold / height per element; the Fonts card only *shows* what the elements asked for |
| raster | cell = largest size in the slot, capped at 128, written back | cell = `height / scale` (`rasterFor`), so the node draws `round(size/cellH)` = the height you typed |
| firmware | `FONT_SLOTS 3`, slot chosen by size bucket, `scale_for()` floors | `FONT_SLOTS 9` (slot 0 = menu font, 1-8 = element fonts, i.e. one per element since `ELEMENT_MAX` is 8), `scale_for()` **rounds** |
| layout | glyphs shrunk until the run fitted the element box | the box is an anchor; only the panel edge moves the run, nothing shrinks it |
| RAM | 3 × 140 B font headers, each with a 128-byte code table | 8 × 12 B headers + ONE 128-byte table loaded on demand (`FONT_Prepare`): 18 384 → **18 192 B** |

Measured on the operator's real project (`packs\lcd-node-project.json`, 11 text elements, 3 designs):

```
migrated 11 element font(s), heights capped: 300 px, 500 px
slot 1: bold Bauhaus 255 px -> raster 95x127 x2 = 254 px   (the floor of design 0)
slot 2: Bauhaus 16 px       -> raster 12x16  x1 = 16 px
slot 3: bold Bauhaus 160 px -> raster 60x80  x2 = 160 px
slot 4: Bauhaus 46 px       -> raster 35x46  x1 = 46 px
```

So the floor number is back at 254 px on the glass (it was 128) and it is the only element in its font.
`tools\gui-font-test.js` runs the page headlessly (DOM stub, no browser) and asserts exactly that:

* `fontTable()` and `checkDesigns()` never change an element's font or height (the write-back bug);
* editing one element's family gives it its own slot and leaves the other ten untouched;
* the pack carries one `FNT1` per font (6 for that project: menu + 5) and every text `LYT1` record points
  at its own slot with the height it asked for;
* the Element card renders family/bold/height and states the slot, raster and drawn height.

The 255 px ceiling is the wire: `size` is one byte. The glyph cell is 96×128 px, so 255 px is drawn as a
127 px raster ×2. A literal 300 px would need a 16-bit size field or a 2 400-byte glyph buffer; neither is
worth it on a 480 px tall panel.

### The blue rectangle that came with it

The first pack built with the new designer had **8 distinct fonts while the node held 7** (the message says
so). The 8th font could not be sent, so the element that asked for it pointed at another slot - and, worse,
`draw_text()` paints the element's own `bg` box *before* it draws any glyph:

```
el 3  text  box 13,455 740x40  fg=1 bg=5      "Atlas tec by:COGNIKA .tech"
      -> drawn 0/28 glyphs found
```

so the glass got a **filled blue rectangle with no text in it** at the bottom of the panel. Two fixes:

* `FONT_SLOTS` is now **9** = slot 0 (menu) + 8 element fonts, so `ELEMENT_MAX` elements can each have their
  own font and no pack of this design can be short of slots (9 headers cost 108 B because the code tables
  are no longer cached per slot);
* `draw_text()` asks `FONT_HasGlyph()` first and returns **without painting the box** when the font carries
  none of the characters, logging `text: slot N has none of these glyphs - box left alone`. A missing font
  now looks like missing text, never like a coloured block.

The designer also shows that `bg` now: `drawEl()` fills the element box on the canvas (it used to ignore
`bg`, which is why the block was invisible until it hit the glass) and the Element card has a **fill**
dropdown (`none` = transparent) next to the colour.

### Verified on the node

Flashed (`40 412 B`, 158 blocks, verified back) and read off COM5 after a reset:

```
LCD node V2.3 alive
render: design=0 count=5 bg=0 fit=256 extent=780x456 fonts=0x7 cells=0:12x16/95 1:96x128/13 2:26x34/25
  el 0 start type=7 box=40,30 500x50 font=2 size=0   fg/bg=2/255
  el 1 start type=2 box=41,93 360x280 font=1 size=128 fg/bg=1/255
  el 2 start type=4 box=512,396 40x40 font=0 size=0   fg/bg=2/255
  el 3 start type=1 box=40,420 740x36 font=0 size=0   fg/bg=1/255
  el 4 start type=3 box=603,139 90x110 font=1 size=255 fg/bg=3/255
loop: paint ok
v2.3 alive  (once a second)
```

`fonts=0x7` is the new bitmask (slots 0, 1 and 2 hold the pack that was already on the node, 3-7 are absent
and simply not loaded), `cells=` now carries the code count per slot, and every element prints the slot it
draws in - that is the per-element font visible from the node side. `size=128` on `el 1` is the *old* pack
(already stored on the node); the designer now sends 255 for that element, which the node draws at
95×127×2 = 254 px.

Also visible: `bg: 20236 ms`. That 20 s is the stored background's format (RLE/4 bpp read back out of NAND),
not the painter - a format-3 (raw 24-bit) background streams at ~0.5 s, which is why the designer's
"full colour 24-bit" tick exists.

Lesson worth keeping: **anything the designer writes back into the project is a lie about what was asked
for.** Derive the node's resources from the elements, never the other way round.

---

## Round 6 — the CAN input: the one measurement that was never taken

Everything about the CAN path had been checked against the vendor and matched: pin remap (`CAN_REMAP` 10 =
PB8/PB9), pin modes (IPU / AF-PP), `PPRE1 = /2` so the cell runs off **36 MHz**, prescaler 36 with 7+2 tq
(= 100 kbit/s), accept-all 32-bit filter on FIFO0, `FMP0` interrupt, and the frame decode
`(d[1] & 0x3F) | ((d[4] & 0x30) << 2)` — line for line what
`5inch display ips\Display5inch-Firmware 1398-11-08\ican.c` does. The three input formats (CREP1, CREP2, CAN)
turned out not to be the answer either: `protocol` only gates the two-wire CREP decoder, while
`PROTO_Poll()` pops CAN unconditionally, so no input-mode setting can suppress a CAN frame.

So the missing link was a **measurement of the bus's actual bit rate**, not of the code:
`"the vendor says 100 kbit/s"` says nothing about the segment in front of the panel. Two things were done:

* `K`'s state word was **wrong**: it read `MSR` bits 2..3, which are `ERRI`/`WKUI`. Every earlier log that
  said `BUS-OFF` was reporting a wake-up flag. `BOFF`/`EPV`/`EWGF` live in `ESR` bits 2/1/0, and
  `ICAN_Counters()` now reads them there — so `rec=255 tec=0 lec=2` is *error-passive with a form error*,
  not bus-off.
* console **`B`** sweeps the node's own prescaler over 100/125/200/250/500 kbit/s and counts the frames that
  decode in each 1.2 s window, `tools\out\bsweep.ps1` floods `0x010` meanwhile. This is the experiment that
  separates "wrong bit rate" (one rate answers → set `CAN_BAUD_PRESCALER`) from "not a CAN waveform at all"
  (no rate answers → transceiver, pair or level), and it is done by the node on the real bus instead of by
  the dongle on its own socket.

Under a 4 150-frame flood the node had reported `PB8=1 edges in 20 ms=733 / 627 / 634 / 649 / 635`, no
`can 010:` line, `rec=255`, `lec=2` — a receiver seeing a live bus it cannot frame. That signature is what
`B` was built to explain.

### What it actually was (measured, 2026-11-17)

Not the bus, not the decoder, not the bit rate:

```
can rx pin: PB8=1  edges in 20 ms=700     the transceiver IS delivering a live signal
can loopback: TX+RX ok                    CAN1, accept-all filter, RX0 IRQ and queue are fine
can 010: 0x0 0x32 0x0 0x6 0x82 0xA0 0x98 0x80 -> code=50 arrows=0  -> OUT OF SERVICE (50)
can 100k: 6 frame(s)   125k: 0   200k: 0   250k: 0   500k: 0
```

The frames had been arriving all along — the node was simply **not running the application**. COM5 is the
PROGRAM lead, and on that lead **DTR is `BOOT0`** (`ftdi-boot.ps1`, decompiled from the vendor's programmer:
`SetDTR(true)` drives the pin LOW = application, released = pin HIGH = ROM loader). A port opened with DTR
released leaves the pin HIGH, so the reset that opening the port causes boots **ST's ROM loader** — where
`ICAN_Init()` never runs, `CAN1` stays in reset and nothing reads PB8. That is the whole "the CAN signal does
not reach the processor" story, and it also explains the `rec=255 / lec=2` measured earlier: the peripheral
had never been configured in that boot, so its error counters were meaningless.

The fix is in the PC side only: assert DTR before opening the port (`DtrEnable = $true`, now in
`alive.ps1`, `kask.ps1`, `floodtest.ps1`, `bsweep*.ps1`) or run `landing_node_LCD\tools\ftdi-boot.ps1`
once. First read after the fix: 677 B, `v2.3 alive`, `fonts=0xFF`, `render: design=0 count=6`, and **code 50
painted OUT OF SERVICE on the panel** (confirmed at the panel). Two things had to exist for that: the sweep
firmware (`ICAN_SetBitrate()` / console `B`) to prove 100 kbit/s, and the fixed `ESR` state decode so the
counters stopped lying.




