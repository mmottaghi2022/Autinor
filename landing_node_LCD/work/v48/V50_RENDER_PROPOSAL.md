# V5.0 — glyph render proposal (what the designer's LCD screen now shows)

**Status:** proposal, 2026-12-30. **Implemented in the designer PREVIEW only** (`Lcd_node_gui/index.html`);
nothing in `firmware_4\` and nothing in the pack format has been changed. Confirm it on screen and the
firmware follows (§4).
**Parent:** `work\v48\V50_FIRMWARE_MILESTONE.md` §1 (this document replaces its "advance = ink width"
wording — see §2.1.2).

---

## 0. How to look at it

Open `Lcd_node_gui\index.html` (Ctrl+Shift+R — the page is cached hard).

| control | what it does |
|---|---|
| header **render** | `V5 proposal - per-glyph advance (NOT in the firmware yet)` = the proposal (**default**); `V4.6 today - one cell per glyph` = exactly what the node on the bench draws now |
| header **test floor** | type any text (`10`, `11`, `GF`, `0`) → the floor box of the canvas shows it. **Preview only**: the CREP map, the pack and the node are untouched. Empty = back to the CREP row's label; picking another CREP clears the box |
| line right of **test floor** | the run width in both modes (`slot 2: V5 173 px, V4.6 262 px`) and any character the slot does not carry (`not in the slot: Z`) — the node draws nothing for a glyph that is not in the slot |
| **spacing** (element panel) | still the one uniform knob: extra px per gap. Watch the digits move as you change it |
| element panel, **edge stop** line | how close the selected text can get to the panel edge and why (`0 px left, 199 px right (x = left edge; box 262 = widest label, "1" = 63)`); updates while you drag and while you type. §2.4 |

The canvas is the LCD: same panel size, same coordinates, same colours. Switching **render** changes
nothing else, so an A/B on the same design is one click.

**V4.6 mode is now honest about arrows**: the node never draws the uploaded PNG, it draws the 1-bit
mask stretched into the element box (`layout.c:494-553`). The preview used to draw the PNG, which hid
the frame the operator sees on the glass.

---

## 1. What is wrong today (V4.6)

| # | symptom | cause | where |
|---|---|---|---|
| 1 | `10` reads as `1 0` | one cell width `cw` for the whole slot (= widest ink of the slot **+ 2**), every glyph rasterised **centred** in that cell, pen advances `cw + spacing` → a narrow `1` carries the slack of the widest glyph (the `G` of a MAP label like `GF`) on both sides | `font.c:56-83`, `font.c:162-264`, `layout.c:441-452`, `index.html:366-372`, `420-433` |
| 2 | the run is centred by cells | `text_w = n·cw + (n-1)·spacing` | `layout.c:275-287`, `font.c:141-153` |
| 3 | arrows show a frame | the PNG is thresholded `alpha > 100 && lum > 40` (a light/opaque background = ink) and the mask is the whole `w × h` rectangle, stretched into the element box | `index.html:1976-1995`, `1997-2026`, `layout.c:531-553` |
| 4 | a box behind the digits | only when the element record carries `bg != 255` — this designer always writes 255 for text | `layout.c:428-439`, `index.html:1663` |

---

## 2. The proposed rule (this is exactly what the preview now does)

### 2.1 Text — proportional, per glyph

1. **Raster at the glyph's own origin.** Each glyph is drawn at x = 0 of its cell (its natural side
   bearings stay inside the bitmap); the cell is as wide as the widest **advance** of the slot (+2 px)
   instead of the widest *ink* (+2). Today the ink is centred in the cell (`inkOffset`).
2. **One advance per glyph.** `advance = round(the advance the typeface itself gives that glyph)` at the
   raster size (the font string `glyphBits()` draws with, `0.92 × height`), clamped 1..255. Carried by
   **FNT3** = FNT2 + `count × u8 advance` (`count` bytes, `dataOff = 12 + 2·count`).
   *This replaces the milestone's "advance = ink width":* an ink-width advance makes two glyphs touch
   (`spacing` defaults to 0) and throws the face's own bearings away, so `10` would become `10` set solid.
   The typeface's advance is what a text editor shows, so "correct" here means "the same as the font".
3. **Pen.** `x += (advance + spacing) · scale`; `text_w` = Σ advances + (n−1)·spacing → the run is
   measured, centred (`align 1`) and clamped by what it really covers.
4. **`spacing`** (LYT2 `p[16]`) is unchanged in the pack and now means *extra px added to every gap*.
5. **Ink only** — no `bg` fill, transparent path (`font.c:223-260`); unchanged.

Measured by the smoke test (`work\v48\preview_render_check.js`, synthetic proportional face):
floor `10` → **V4.6 262 px (2 cells of 131)**, **V5 173 px (advance 63 + 110)**, pen step 107 → 63 px.

### 2.2 Arrows — the glyph only, filling its box

1. **Threshold**: `alpha > 100 && lum > 40` — a pixel is ink when it is opaque enough and not black.
   This is the V4.6 test, so an arrow PNG on a **transparent** background works exactly as it always did.
2. **Light opaque picture**: if (almost) the whole **border ring** is opaque and lit (≥ 3/4 of it), the
   picture is a background: the mask is inverted **inside the opaque area** (ink = the dark part), so a
   dark arrow on a white / photographic picture comes out right. Transparent pixels are never turned
   into ink. An arrow on transparency never qualifies — its border is not opaque.
   *(An earlier draft required `alpha < 250` for ink and flipped on a majority vote over the whole mask;
   that erased every ordinary arrow PNG — `D:\arrow up.png`, a light opaque arrow on transparency, came
   out empty. Fixed in the designer, covered by `preview_render_check` §10.)*
3. **Ink at the drawn size (V5.1)**: the ink box is measured, then rasterised fitted into the arrow box
   **keeping its aspect**, one mask pixel = one panel pixel; `draw_arrow` **fits** that mask into the
   element box (tighter axis) and **centres** it (`layout.c:554-575`). No trim, no stretch, no upscale —
   the arrow keeps its shape and its edges. The V5.0 draft trimmed the mask and let the node stretch it,
   which squashed a square PNG in a 90x110 box and blew up ink that was smaller than the box (the
   "aspect ratio / quality" report).
   **V5.2 (designer)**: the raster budget is 512 px (the node's `s_ar[64]` row limit) instead of 256, the
   downscale asks for `imageSmoothingQuality = 'high'`, the `mask` field is auto unless pinned, and the
   arrow element has an **aspect lock** + `box = picture` button. `ARR1` is 1 bit per pixel, so a sharp
   edge is only possible when the mask is the size of the drawn figure; an anti-aliased arrow would need
   a new object type (not in this milestone).
4. No ARR1 in the pack → the built-in triangle, unchanged (`layout.c:458-490`).

### 2.3 Unchanged

Cell height and `scale` (`layout.c:238-253`), vertical placement, the missing-glyph behaviour
(`layout.c:419-425`), slot 0 / the node's menu (`menu.c:35-46`), `LYT2`, the CREP map, the background,
the whole upload path.

### 2.4 The floor anchor is REMOVED (2026-12-30)

V2.22 put the floor on its **centre** (pack `align = 1`, drawn at `x − text_w/2`) so that labels of
different length shared one centre. That is what held the number `(box − run)/2` px away from the panel
edge — the box is the **widest** label the CREP map can produce, and the clamp held `x ≥ box/2`.

V5.0 places the floor like every other text element:

* `x` is the **left edge** of the run; `centreAnchor()` (`index.html:673-689`) now returns `false`;
* the pack writes **`align = 0`** (`layoutObject`, `index.html:1841`) — the node already draws a
  box-less text element from `x` when `align == 0` (`layout.c:368-379`), so **no firmware change**;
* the left edge is now reachable exactly (only the first glyph's own left bearing stays);
* the **right** edge is still bounded by the widest label: `x ≤ W − box`, so the run on screen stops
  `(box − shown)` px short of the right edge. Shorten the widest MAP label and both walls move;
* a project saved before this change stored a **centre** in `x` — it is now read as the left edge, so
  the number moves right by half its run until it is dragged back.

The element panel now prints the numbers live:

```
edge stop 0 px left, 199 px right  (x = left edge; box 262 = widest label, "1" = 63)     <- V5
edge stop 0 px left, 131 px right  (x = left edge; box 262 = widest label, "1" = 131)    <- V4.6
```

---

## 3. What to judge on the page (acceptance, T1–T6 of the milestone §1.6)

| # | do this | proposal must show |
|---|---|---|
| T1 | `test floor` = `10`, then `00`, then `11` | the gap between the `1` ink and the `0` ink looks like a `0 0` gap (the `1` no longer drags the widest glyph's slack); ±1 px |
| T2 | `test floor` = `1`, `11`, `GF` (with `GF` in the map) | all three sit centred on the same `e->x` |
| T3 | any floor text | no rectangle behind the digits in either mode |
| T4 | switch **render** V4.6 → V5 | the digits tighten; the glyph shapes, height, colour and position do not move |
| T5 | `spacing` −8 … +16 | every gap changes by that many px, nothing else |
| T6 | upload an arrow PNG with a white/opaque background, look at both modes | V4.6 = the frame (mask = whole rectangle); V5 = the arrow fills the box, no border |

---

## 4. What the go-ahead changes (firmware, then designer)

**Firmware (V5.0) — `firmware_4\app`:**

| file | change |
|---|---|
| `font.c` | `FONT_Load` recognises `FNT3` (`hdr[3] == '3'`): `dataOff = 12 + 2·count`; reject `cw > 255`; **`FONT_Prepare` reads the code table at `dataOff − 2·count` for `hdr == 3`** (`font.c:38` today is `dataOff − count`) and caches the advances in `s_adv[]` (`FONT_CODES_MAX` = 128 B); new `FONT_Advance(slot, c)`; `FONT_TextWidth` sums advances (`cw` when no table) |
| `layout.c` | `draw_text`: `adv = (advance + spacing) · scale` (`:441-452`); `text_w` sums the advances (`:275-287`) |
| `app.h` | `APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 0` → IDENT `05 00` |
| tests | `FNT3` load/prepare/advance, `text_w` centring, `FNT1/FNT2` unchanged (advance = cw) |

**Designer — on the same go-ahead** (not yet): `glyphBits()` rasterises at the glyph's origin (no
`inkOffset`), `fontObject()` writes `FNT3` when the slot's widest advance ≤ 255 (else `FNT2` exactly as
today), `arrowObject()` calls `arrowBitmapFromImage(img, W, H, 2)` — the new threshold — **and trims the
mask to its ink**. No other change.

**Order matters:** flash the V5 firmware **first**. A V4.6 node reads an `FNT3` header as FNT1
(`ch = 0`) and draws **nothing** for that element (`font.c:84-85` → `layout.c:419-425`), so a pack built
with FNT3 must not reach a V4.6 node.

**Cost:** +128 B of RAM (`s_adv`, one slot at a time), 1 extra byte per glyph in NAND, one extra NAND
page read per slot change (the advance table sits next to the code table).

---

## 5. Known limits / open points

* A glyph whose ink overhangs to the **left** of its own origin (italic faces) may clip by a pixel or two
  in the cell; the built-in faces have no overhang. Fix, if ever needed: a per-slot left pad.
* The proposal keeps the **typeface's** spacing. If a tighter, uniform ink gap is preferred, that is a
  different rule (advance = ink + constant) and `spacing` cannot emulate it per glyph — say so before
  the firmware is written.
* The flat patch that can appear on a **photographic** background (`bg_flat()`, `layout.c:770-773` …) is
  not a glyph rule: it happens when the picture cannot be restored. The uploader already reports whether
  `BGD1` is on the node.
* `work\v48\preview_render_check.js` runs the preview's own code under Node and checks that the two modes
  differ exactly as above (`node work\v48\preview_render_check.js` → `20 passed`).

---

## 6. Designer UI changes that came with this work (2026-12-30)

* **The "Fonts" card is gone.** It described the old three-raster model ("one family for the whole panel")
  and listed the element fonts a second time; the Element card already names the slot, the raster and the
  height of the selected element (`fontHint`). Removing it also removed the "scan installed fonts" button
  and the slot-0 menu-font dropdown (the project file still carries `sysFont`, `SYS_FONT` is unchanged).
* **The font `<select>` is the Windows font list.** `initFonts()` → `askSystemFonts()` reads the families
  with the Local Font Access API (`window.queryLocalFonts()`, Chrome/Edge 103+, one permission prompt,
  needs a user gesture), caches them in `localStorage` (`lcd.sysfonts`) so the next load is complete with
  no prompt, and merges them after the curated `FONT_BASE` list (A..Z, no duplicates, base names not
  repeated). The gesture rule is handled: a quiet attempt at start-up, then one retry on the first
  click/key. Without the API the curated list stays and the header says so.
* `tools\gui-font-test.js` was stale (sliced to the last `</script>`, referenced the removed `fontKey` /
  `buildFonts`, parsed only FNT1/LYT1, expected a 128 px cap): repaired — it now checks the font list merge
  and the FNT1/FNT2 + LYT1/LYT2 pack layout. `node tools\gui-font-test.js` → **all checks passed**.
* **The floor slot always carries `0-9 G F P B L -`** (`FLOOR_GLYPHS`, `charset()`/`charsFor()`): every pack
  built from the designer includes those glyphs in the floor font slot whatever the CREP map holds, so a
  standard landing label can be typed on the node without rebuilding a font. Any other character is still
  added by a MAP row (it joins the same slot); the cell width and the FNT3 advances are measured over the
  whole set.

---

## 7. Colour is full colour now (2026-12-30)

The panel was always 24-bit (three bytes a pixel, `lcd.h`), and the background picture was already raw-24;
only the **element** colour was trapped in a 6-entry palette (`app.c PAL_Color()`), because the element
record had one byte `fg`/`bg`.

* **Designer**: the Windows colour dialog (`<input type="color">`) next to **colour**, **fill** and the
  design **background** now sets the **exact** colour (`e.fgHex` / `e.bgHex`, `formats[i].bgHex`); the
  palette `<select>` still exists and clears the hex again. The preview paints the real colour.
* **Pack**: a design that carries any non-palette colour is written as **`LYT3`** (24-byte records, +6
  bytes per element: fg R,G,B then bg R,G,B). A design whose colours are all palette entries stays
  `LYT2` — so packs for the V4.6 nodes keep working. A flat background colour travels in the BGD1
  `RLE_SOLID` object, which is full colour on **any** node version.
* **Firmware V5.0** (`work\v48\V50_FIRMWARE_MILESTONE.md` §1.7), in **`landing_node_LCD\firmware_5`**
  (copied from `firmware_4` at V4.6 — `firmware_4` stays untouched, `FIRMWARE_VERSION_PRESERVATION_POLICY.md`
  §2): `LYT3` parse, `Element.fgC/bgC`, `FONT_DrawChar()` colour words, `menu.c` maps its palette index.
  Built: `firmware_5\out\lcdnode-full-v5.0.bin` 54 800 B, FLASH 46 608 B (82.76 %), RAM 13 472 B (65.78 %),
  `APP_VERSION 5.0`.
* **Watch out**: a `LYT3` design is invisible on a V4.6 node (it cannot read the magic). Flash the V5
  firmware before uploading a pack that carries a picked colour.
* **Checks**: `node work\v48\preview_render_check.js` → 30 passed (adds the LYT2/LYT3 switch, the RGB
  bytes, +6 B per element, the palette byte).

