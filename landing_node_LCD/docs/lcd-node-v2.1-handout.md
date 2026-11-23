# Handout — LCD landing node V2.1 (state after the render-path debug session)

Audience: whoever picks this board up next, or has to explain it. Everything below is measured on the
hardware or read out of the code; nothing is "should work".

---

## 1. What the node is

A landing display node: an iCAN frame names a **CREP code** (floor), the node looks up which design and
which text that code means, and paints an 854×480 IPS panel from data it keeps in its own NAND. Nothing
on the glass is a screenshot sent from the PC except the background picture and the arrow bitmaps; text is
rasterised from a font the node also stores.

Three pipes, all on one board:

| pipe | what it carries |
|---|---|
| 16-bit parallel bus + control lines | pixel data to the panel (ILI-something, ID `0x9806`) |
| NAND (via the store layer) | objects: `LYT1`, `FNT1`, `MAP1`, `SET1`, `BGD1`, `ARR1` |
| console (PROGRAM lead / Mini-USB CDC) | boot log, the `0xA5` frame protocol, pack upload, the `G`/`H` GRAM grab |

## 2. The pack (`PK01`) — what the PC sends

```
"PK01"  u8 count  then count x ( u8 id  u16 len  payload[len] )
```

| id | object | payload |
|---|---|---|
| 1 | `FNT1` | `"FNT1"` `u8 slot` `u8 cellW` `u8 cellH` `u8 bpp` `u16 count` `count x u8 code` `count x glyph` |
| 2 | `LYT1` | `"LYT1"` `u8 index` `u8 bg` `u8 nElem` `nElem x 16 B element` `strings…` |
| 3 | `MAP1` | `"MAP1"` `u8 rows` `rows x (u8 crep, u8 design, u8 len, chars)` |
| 4 | `SET1` | orientation, protocol, beep, floor, active layout, map rows |
| 6 | `BGD1` | `"BGD1"` `u8 index` `u16 w` `u16 h` `u8 fmt` payload — fmt 0 solid `u32` colour, fmt 1 line-wise RLE `(u16 run, u32 colour)*` |

Element record (16 bytes): `u8 type` `u16 x` `u16 y` `u16 w` `u16 h` `u8 font` `u8 align` `u8 valign`
`u8 fg` `u8 bg` `u8 size` `u8 arrow`.

* `type`: 1 text, 2 floor, 3 arrow, 4 call lamp, 5 rect, 6 line, 7 name, 8 bitmap.
* `fg`/`bg`: palette index 0 black, 1 white, 2 amber, 3 green, 4 red, 5 blue; **255 = transparent**.
* `font`: a *slot* 0..2 chosen by `slotForSize(size)` — 0 = 8×16, 1 = 48×64, 2 = 24×32.
* `size`: requested glyph height in px; `0` means "use the slot's own raster", i.e. **scale 1**.

The payload's byte 4 is what the store files the object under (font slot / design index), so an object
whose payload lacks that byte lands in the wrong slot. This bit us with `BGD1` (see §6).

## 3. The render path

```
boot → STORE_Init → FONT_Load(0,1,2) → LAYOUT_LoadAll → (idle) LAYOUT_Render
LAYOUT_Render:  LAYOUT_Background(index)        solid colour or BGD1 stream
                per element:  fit_element() -> draw_text / draw_arrow / FillArea
draw_text:      scale = size/ch (1..8), shrink until it fits the box AND the panel, then per glyph
                FONT_DrawChar -> one window per horizontal run of lit pixels (transparent bg)
```

Two safety nets that exist because of real failures: `LCD_Window`/`LCD_FillArea` clamp to the panel (an
oversized window makes the controller wrap and paint the tail at the top-left), and the watchdog is fed
inside `LCD_FillArea`, inside every RLE background line, and between elements.


## 5. The bug chain, in the order it was found

1. **`0x11` and `0x29` were swallowed as "delay" entries** in the init table, so the panel never got
   `sleep_out` / `display_on`. `power mode 0x9C`, `display_on=1` after the fix.
2. **`LYT1` header shape.** The designer's header is `"LYT1" index bg count` (count at byte 6, elements
   at 7); V2.1 read count at byte 8 and elements at 9, i.e. a byte of the first element's `x` became the
   count. Result: 0 elements, valid fonts, black screen, `content: ok`. Both shapes are accepted now.
3. **Windows ran off the panel.** An element wider than 854 px made the controller wrap, so the tail of
   the floor number appeared at the top-left. `LCD_Window` and `LCD_FillArea` now clamp.
4. **One window per lit pixel** in the transparent blitter: a 32×32 glyph at scale 8 cost 1024 window
   sequences, outlasted the watchdog, and reset the node mid-paint. Now one window per horizontal run.
5. **`BGD1` offsets.** The firmware read `w`/`h`/`fmt` one byte early because it ignored the design-index
   byte at [4]; every uploaded picture silently became a solid colour. The GUI did not emit `BGD1` at all.
6. **`FNT1` glyph base was `12 + count`** instead of `10 + count` (the header is exactly 10 bytes). Every
   glyph was read two bytes late: the matrix shifted two rows up and the last two rows were lost. Proof:
   the same pack rendered on the PC with `--dat=12` clips the "1", with `--dat=10` it is complete.
7. **An idle call lamp painted black over itself**: `bg = 255` is `PAL_NONE` and `PAL_Color(255)` returns
   BLACK, not "leave alone". Now the lamp is only filled when it has something to say.
8. **The floor box was empty because the CREP code is 0 at boot** and the pack's `MAP1` rows are 1, 2, 3,
   37. `MAP_FloorText(0)` returned `""` and `draw_text` returns on an empty string. It now falls back to
   the first mapped row, so the biggest box on the glass is never blank.
9. **Arrows could never draw**: `buildPack()` does not emit `ARR1`, and `draw_arrow` returned early
   without it. It now draws a filled triangle from the element's box when the bitmap is absent.

## 6. Tools

| tool | use |
|---|---|
| `firmware\app\build.ps1` | build; writes `out\lcdnode.bin`, log in `tools\out\build.txt` |
| `tools\out\rel.ps1` | merge boot + app into `firmware\out\lcdnode-full-v2.1.{bin,hex}` |
| vendor `Programmer20-8-1400.exe` | **the only working flash path** (`stm32flash` NACKs `0x43`/`0x44` on this chip) |
| `tools\lcd-grab.ps1` / `tools\grab-panel.cmd` | console `G` (213×120) / `H` (106×60), decode GRAM into `tools\out\panel.png`; sends `N` at the end unless `-KeepFrozen` |
| `tools\capture-boot.ps1` | capture the boot log from COM5 |
| `tools\lcd-pack-inspect.js` | parse and validate a `PK01` pack, print every object |
| **`tools\lcd-pack-render.js`** (new) | render a `PK01` pack to a PNG on the PC with the firmware's own arithmetic |

```powershell
# the picture the node is supposed to show, without touching the node
node landing_node_LCD\tools\lcd-pack-render.js tools\out\lcd-pack-134853.bin tools\out\pack.png --dat=10
# what the old font offset did to the same pack
node landing_node_LCD\tools\lcd-pack-render.js tools\out\lcd-pack-134853.bin tools\out\pack-bad.png --dat=12
```

Reference numbers for the current design: `fit = 248`, `ox = 13`, `oy = 0` (design extent 854×495);
floor "1" at `147,85`, scale 7, 168×224; text at `25,440`, scale 1 (element `size = 0`), 240×16.

## 7. Status

Working: panel init, `BGD1` solid + RLE, `LYT1` parse, palette, the text box, the floor box (with the
new fallback), the arrow fallback triangle, watchdog behaviour, console + protocol + upload.

Open:

* **The rect element does not appear on the glass** while the floor number and the text line do. It is a
  plain `LCD_FillArea(x, y, w, h, PAL_Color(fg))`, so the remaining suspects are the multi-row fill path
  or the colour path — not the layout.
* **The GRAM grab is not trustworthy yet.** The last two captures showed a white bar across the top and
  two small fragments (blue at `0,0`, amber at `~35,28`) and no "1" — while the "1" is visibly on the
  glass. Until that is explained the panel itself is the only evidence; do not "fix" the renderer to
  match a grab.
* `ARR1` and `BGD1` are not emitted by `buildPack()`; the arrow/bg work only through the firmware's own
  fallbacks.
* The bottom text element ships `size = 0` → scale 1. Set a size in the designer to make that line bigger.

## 4. Where each box gets its content — the table that explains "some boxes are empty"

| box in the current design | drawn by | content comes from | empty when |
|---|---|---|---|
| rect `13,0 827×9` | `LCD_FillArea(PAL_Color(fg))` | the `fg` byte | never — it has no data dependency |
| floor `27,82 393×281` | `draw_text(floorText)` | `MAP_FloorText(g_scene.code)` | the CREP code has no `MAP1` row |
| call `726,373 37×37` | `ET_LAMP` | `callUp/callDn` + `fg`/`bg` | idle and `bg = 255` (transparent) — by design |
| text `24,426 694×37` | `draw_text(&pool[strOff])` | the `LYT1` string pool | never — the string travels with the layout |
| arrow `573,184 87×106` | `draw_arrow` | `ARR1` in NAND | no `ARR1` object was ever uploaded |

**This is the key insight of the session**: the one box that rendered from the start was the one whose
string lives inside `LYT1`. Everything else depends on a lookup or an object that was missing, and the
panel cannot tell you which — an empty box looks the same whether the string is empty, the font is
missing, or the fill is black.
