# How firmware 4.6 renders the glyphs of a graphic pack — report

Scope: `firmware_4/app` (node firmware V4.6) + `Lcd_node_gui/index.html` (designer that builds the
pack).  Everything below is read from the code, with `file:line` for each claim.

---

## 1. The objects a pack carries

### 1.1 Fonts — `FNT1` / `FNT2` (`font.c`, `app.h:1112`)

```
FNT1: "FNT1" u8 slot u8  cw u8  ch u8  bpp u16 count      (10-byte header)
FNT2: "FNT2" u8 slot u16 cw u16 ch u8  bpp u16 count      (12-byte header)
then : count × u8 code        (sorted, sparse: only the glyphs the design needs)
then : count × glyph bitmap   rowBytes = ceil(cw/8), MSB first, 1 = lit, ch rows
```

* `font.c:56-83` parses both (`hdr[3] == '2'` → FNT2). The designer emits **FNT1 only when
  `cw ≤ 96 && ch ≤ 128`**, otherwise FNT2 (`index.html:1605-1609`).
* **A slot has ONE `cw` and ONE `ch`** (`FontMeta`, `app.h:1112-1122`) — the font is
  **monospaced by construction**: there is no per-glyph width, bearing or advance in the format.
* Glyph bitmaps stay in NAND and are streamed while drawing (`font.c:155-260`, 512-byte row buffer).

### 1.2 Layout — `LYT1` / `LYT2` (`layout.c:4-7`, `layout.c:164-192`)

```
LYT1: "LYT1" u8 index u8 bg u8 count   count × 16-byte element
LYT2: "LYT2" …                          count × 18-byte element
element: type x(u16) y(u16) w(u16) h(u16) font align valign fg bg size arrow
LYT2 adds: p[16] = spacing (int8, signed px, negative tightens)   p[17] = size high byte
```

* `layout.c:181`: `e->spacing = 0` unless the object is **LYT2**. The designer writes LYT2
  (`index.html:1633`) and uses `spacing` in its own preview (`index.html:582`).
* Element coordinates: `y` counts from the **bottom** of the panel (`index.html:586-592`).
* Element types: `ET_TEXT 1, ET_FLOOR 2, ET_ARROW 3, ET_LAMP 4, ET_RECT 5, ET_LINE 6, ET_NAME 7,
  ET_BITMAP 8, ET_NEXT 9, ET_OOS 10, ET_OOSF 11` (`app.h:1051-1065`).

### 1.3 Arrows — `ARR1` (`layout.c:494-553`, `index.html:1941-2026`)

```
"ARR1" u8 index u16 w u16 h u8 pad   + (w+7)/8 bytes per row, MSB first, 1 = lit
index 0 = up, 1 = down, 2 = both
```

* There is **one `ET_ARROW` element** on the glass; the **scene** picks the mask:
  `which = (arrows == 3) ? 2 : (arrows == 1 ? 0 : 1)` (`layout.c:504`) from `g_scene.arrows`
  (0 none, 1 up, 2 down, 3 both, `app.h:1127`).
* The mask is stretched **nearest-neighbour** into the element box: `dw = e->w ? e->w : w`,
  `dh = e->h ? e->h : h`, `sx = dx*w/dw`, `sy = dy*h/dh` (`layout.c:531-553`); only lit pixels are
  written, in `e->fg`; **nothing is filled behind it** (no `bg` fill for `ET_ARROW`,
  `layout.c:978-980`).
* **No ARR1 in the pack** → `draw_arrow_tri()` (`layout.c:458-490`) paints arithmetic triangles
  that span `e->w × e->h`.
* Designer side: a per-set uploaded PNG is thresholded — **`alpha > 100 && luminance > 40` = lit**
  (`index.html:1976-1995`); without an image the built-in triangle is generated
  (`index.html:2000-2019`).

---

## 2. How a text run is drawn (`draw_text`, `layout.c:305-453`)

1. `scale = scale_for(e, m) = round(size / ch)` clamped 1..8 (`layout.c:238-253`). The designer
   rasterises at the final height, so normally **scale = 1**.
2. `tw = text_w(e, s, scale)` = `FONT_TextWidth(slot, s, scale)` = **`n · cw · scale`**
   (`font.c:141-153`) **+ `(n-1) · spacing · scale`** (`layout.c:275-287`).
3. Placement: `align == 1` centres on the element box, or — when `w == 0`, which is the normal case
   for text since V2.13 — on **`e->x` as the middle of the ink** (`layout.c:363-379`); `valign`
   likewise; the run is then clamped to the panel, never shrunk (`layout.c:389-394`).
4. **Background box**: `if (e->bg != PAL_NONE)` → `LCD_FillArea(e->x, e->y, e->w, e->h, bg)` on a
   full repaint, or the band it is about to touch on a partial one (`layout.c:428-439`).
   `PAL_NONE` is `255`; the designer leaves `bg = 255` for text (`index.html:594`).
5. Per character (`layout.c:441-452`):

   ```c
   FONT_DrawChar(e->font, x, y, *s, e->fg, e->bg, scale);      /* the WHOLE cell cw x ch  */
   adv = (m->cw + e->spacing) * scale;                          /* fixed pitch + spacing    */
   x  += adv;
   ```

   `FONT_DrawChar` (`font.c:162-260`):
   * opaque (`bg != PAL_NONE`): one window of `cw×ch`, every pixel written (lit = fg, unlit = bg);
   * transparent (`bg == PAL_NONE`): only **runs of lit pixels** get a window.

So the glyphs on the glass are **cells of one fixed width, blitted one after another**, scaled by a
whole number, and the distance between two characters is exactly `cw + spacing` (× scale).

---

## 3. How the designer builds the cell — this is where the spacing comes from

`elRaster()` (`index.html:366-372`):

```js
const m = cellMetrics(chars, sp.family, sp.bold, sp.px);   // asc / desc / widest ink
cellH = round(m.asc + m.desc);                             // ink box height, not the em box
cellW = ceil(m.w) + 2;                                     // widest glyph ink + 2 px
```

* `m.w` is the **widest single glyph** of the element's charset (`cellMetrics`, `index.html:388-408`).
* A floor element's charset = `0123456789` + every `MAP` label and its uppercase (`charset()`,
  `index.html:1526-1549`, `charsFor()`, `index.html:346-356`) — so **one wide character anywhere in
  that set widens the cell of every digit of that font slot**.
* Each glyph is rasterised into that cell with its ink **centred** horizontally
  (`inkOffset`, `index.html:420-433`: `off = (cellW − ink)/2 + L`) and vertically (`asc` /
  `baselineFor`), 1-bit, alpha ≥ 128 (`glyphBits`, `index.html:1555-1583`).

Consequence (the "spacing between two numbers" complaint): in "10" the '1' has the slack of the
widest cell split on **both** sides and so does '0' — the run reads as `1 0`; and a run centred by
cells (`text_w` = n·cw) is centred by ink only because every ink is centred in its cell.

`spacing` (LYT2, per element, signed) is the only knob the format has: it shifts every gap by the
same amount (`adv = cw + spacing`). A **LYT1** pack has `spacing = 0` (`layout.c:181`).

---

## 4. "the arrows are rendered in a box" — the four possible sources

| # | source | file:line | how to recognise / fix |
|---|---|---|---|
| 1 | **the ARR1 mask itself is a box** — the PNG was thresholded `alpha > 100 && lum > 40`; a white/light background (or a screenshot with a frame) becomes **lit** | `index.html:1976-1995` | the drawn arrow fills its whole element box / its border. Fix: PNG with **transparent or black** background, or trim the mask to its ink (§5.2) |
| 2 | element **`bg != 255 (PAL_NONE)`** on a text element → the node fills `e->x/e->y/e->w/e->h` with `bg` before the glyphs | `layout.c:428-439` | set `bg = 255` in the element (designer default) — glyphs are then drawn transparent |
| 3 | **no ARR1 in the pack** → the arithmetic triangle fallback fills the whole `e->w × e->h` box | `layout.c:458-490`, `506-511` | the pack ships ARR1 only for sets some design uses (`index.html:2133-2138`); upload an image or accept the triangle |
| 4 | **partial repaint cannot restore the picture** → `bg_flat()` paints a flat rectangle of the design background under the element box | `layout.c:770-773, 796-799, 807-809, 818, 843, 902, 912, 919` | a flat box appears on a photographic background when the BG object is missing/unreadable (or came from a FAT file) |

Firmware never fills an `ET_ARROW` box by itself (`layout.c:978-980`) and never draws a frame around
an arrow — so a **frame around the arrows is either in the mask (#1)** or a flat background patch
(#4); a box around the **digits** is #2 (`bg != 255`).

---

## 5. What is needed to "render only the glyph and the arrows"

### 5.1 Text — ink only, tight

* **ink only**: keep `bg = 255` in the element record → `draw_text` skips the box fill and
  `FONT_DrawChar` takes its transparent path (lit runs only) — already implemented
  (`layout.c:223-260, 428`).
* **tight spacing** — the node has no per-glyph advance today. Options, increasing effort:
  1. **designer only**: put the wide labels (e.g. "GF", "B") in a *separate font slot* so the floor
     slot's `cw` is the digit ink width (`elRaster` picks the charset per element, `index.html:366`);
  2. **LYT2 `spacing`**: negative tightens the whole run (`layout.c:447`), but it is uniform — it
     cannot make '1' narrower than '0';
  3. **firmware: per-glyph advance** — the clean fix:
     * *computed on the node* (no format change): in `FONT_DrawChar`, while the rows are streamed,
       take the min/max lit column (the loop already walks every bit, `font.c:205-260`); advance by
       `inkWidth + gap` instead of `cw`. Needs a small per-slot cache (`uint16_t ink[FONT_CODES_MAX]`)
       and a gap (LYT2 `spacing` can serve as the gap);
     * *table in the pack*: `FNT3` = FNT2 + `count × u8 advance`, written by `fontObject()`
       (`index.html:1585-1614`) and read in `FONT_Load`.

### 5.2 Arrows — the glyph only, filling its box

* **trim the mask to its ink** in `arrowObject()` (`index.html:1997-2026`): compute
  `minX/maxX/minY/maxY` over the lit pixels, store `w = maxX-minX+1`, `h = maxY-minY+1` and only
  those rows/columns. `draw_arrow` already stretches the mask into the element box
  (`layout.c:531-553`), so a trimmed mask fills the box with the arrow and **no border** appears.
* **or drop the thresholded PNG** and let the built-in triangle be generated
  (`index.html:2000-2019`) — a clean box-free glyph; only the element box sets its size.
* if the PNG route stays, treat a light **opaque** background as background: e.g.
  `alpha > 100 && lum > 40 && alpha < 250` (or simply require transparent PNGs in the arrow panel).

---

## 6. Quick checklist for the pack on the bench

1. `LYT` element of the floor: `bg` must be 255 (else the box #2), `font` = the slot whose `cw` is the
   **digit** cell, LYT2 `spacing` (p[16]) = the gap you want.
2. `FNT` header of that slot: read `cw` / `ch` (FNT1 bytes 5/6, FNT2 bytes 5-6 / 7-8) — `cw` *is*
   the distance between two digits, whatever the digits look like.
3. `ARR1`: `w × h` in the header vs. the lit bounding box of the mask. If the mask is lit to its
   edges as a rectangle → source #1.
4. `BGD1` present and format 2/3 → no `bg_flat` patch (#4) when an element is repainted.
