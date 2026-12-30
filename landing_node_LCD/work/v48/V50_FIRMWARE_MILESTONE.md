# V5.0 — LCD node firmware milestone: glyph-accurate rendering + an unambiguous DATA ACK count

**Status:** milestone specification (draft) — 2026-12-30.
**Basis:** the source as it stands today (V4.6c + the V4.7 host work): `firmware_4/app/{font.c,font.h,
layout.c,layout.h,proto.c,proto.h,app.h}` and the designer `Lcd_node_gui/index.html`.
**Parent:** V4.6 (`work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md`), V4.7
(`work\v47\V47_FLOOR_MAP_MILESTONE.md`).
**Supporting analysis:** `work\v47\GLYPH_RENDER_V46_REPORT.md` (job 1, every `file:line`) and
`work\v47\HANDOFF_WAKEUP_2026-12-28.md` §"JOB 1" + `work\v47\WAKEUP_PROMPT_2026-12-28.md` (job 2).

`APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 0` → IDENT `d2 = 5`, `d3 = 0x00`; doctor answer `05 00`.

**Tree:** `landing_node_LCD\firmware_5` — V5.0 is developed **there**, copied from `firmware_4` at V4.6;
`firmware_4\` is left untouched (`FIRMWARE_VERSION_PRESERVATION_POLICY.md` §2: work that changes behaviour
starts in a new firmware directory). Every `app/...` path below is relative to `firmware_5`.

**Status 2026-12-30 — implemented in `firmware_5` (build 13:04:47):**

| roadmap item | firmware | designer / host | state |
|---|---|---|---|
| §1.3 per-glyph advance **FNT3** | `font.c/.h` (`FONT_Load` hdr 3, `FONT_Prepare` offsets, `s_adv[]`, `FONT_Advance`), `layout.c` `draw_text` + `text_w` | `elRaster`/`glyphBits`/`fontObject` emit FNT3 (ink at its own origin, advance = the typeface's); slot 0 stays FNT1 | **done** |
| §1.4 arrow without a frame | none (the node stretches the mask) | V5.1: the mask is the ink at the drawn size (`arrowMaskV5`) and `draw_arrow()` fits + centres it; V5 threshold/polarity | **done** (V5.1 image) |
| §1.7 full-colour element colours **LYT3** | `app.h`, `layout.c`, `font.c/.h`, `menu.c` | `layoutObject` writes LYT3 only when a colour is not a palette entry | **done** |
| §2 DATA ACK count 16 bits | `proto.c` `ack_for_d3` / `ack_for_data` (d1 = low, d3 = high) | `v46-core` `count16`; `v46-batch` `ack16`; uploader `--ack16`; server `ICAN_V46_COUNT16`; page checkbox | **done** |
| floor anchor removed, Fonts card removed, font list = Windows fonts, colour dialog | — | `Lcd_node_gui\index.html` | **done** |

Build: `firmware_5\out\lcdnode-full-v5.0.bin` **55 024 B**, SHA-256
`4a2fd987d79d44b57332a905e26b2e2e7769c97fd87b2416184937664fb719b8`, FLASH 46 832 B (83.15 %), RAM 13 600 B
(66.41 %). Tests: `firmware_5` builds clean · `preview_render_check` 30 passed · `gui-font-test` all passed ·
`v46-core` 30 passed · `v46-batch` 81 passed (`all pass`).

---

## 0. The two jobs, in this order

| # | job | why it is first / second |
|---|---|---|
| 1 | **sizing and render of the glyphs** (floor number + arrows): draw only the glyph, no box, correct spacing between two digits, arrows without a frame | it is what the operator sees on the glass today; it is **pack + render**, no protocol change except an optional `FNT3` |
| 2 | **the DATA ACK byte length** — the accepted-frame count must be unambiguous past 256 | it is the upload **transfer rate**: the host cannot verify a gate > 256 frames today and clamps at 4× (256) |

Both are additive. A V4.6 host must keep working against a V5 node and a V4.6 node must keep working
against the V5 host (the table in §3).

---

## 1. Job 1 — sizing and render

### 1.1 What the V4.6 node does today (facts, with `file:line`)

| piece | behaviour | where |
|---|---|---|
| font cell | **one `cw` × `ch` for the whole slot**; no per-glyph width/bearing/advance in FNT1/FNT2 | `font.c:56-83`, `app.h:1112-1122` |
| glyph bitmap | 1-bit, `rowBytes = ceil(cw/8)`, MSB first, `ch` rows, streamed from NAND | `font.c:162-264` (`rowBytes` `:177`, streamed read `:196-198`) |
| advance | `x += (cw + spacing) * scale` — fixed pitch + the element's `spacing` | `layout.c:441-452` |
| run width | `text_w = n·cw·scale + (n-1)·spacing·scale` (centring uses this, i.e. centres by **cells**) | `layout.c:275-287`, `font.c:141-153` |
| `spacing` | only in **LYT2** (`p[16]`, signed px); LYT1 → 0 | `layout.c:164-192`, `:181` |
| box behind text | `if (e->bg != PAL_NONE)` → `LCD_FillArea(e->x,e->y,e->w,e->h, bg)` before the glyphs | `layout.c:428-439` |
| arrow mask | `ARR1` 1-bit mask stretched **nearest-neighbour into the element box**, lit pixels in `e->fg`, nothing filled behind | `layout.c:494-553`, `:978-980` |
| arrow set | chosen by the **scene** (`arrows` 1/2/3 → mask 0/1/2), not by the element | `layout.c:504` |
| no ARR1 | arithmetic triangle filling the whole box | `layout.c:458-490` |

Designer side (`Lcd_node_gui/index.html`): `cellW = ceil(widest glyph ink of the element's charset)
+ 2` (`:366-372`), glyph ink **centred** in its cell (`inkOffset` `:420-433`), charset of a floor
element = `0-9` **plus every MAP label** (`charset()` `:1526-1549`), arrow PNG thresholded
`alpha > 100 && luminance > 40 = lit` (`:1976-1995`), ARR1 built in `arrowObject()` (`:1997-2026`).

### 1.2 The three visible defects and their real cause

1. **Spacing between two digits is wrong.** `cw` is the widest glyph of the slot's charset (+2 px) —
   one wide label in the MAP widens *every* digit cell — and each ink is centred in that cell, so a
   narrow `1` gets the slack on **both** sides: `10` reads as `1 0`. `spacing` is uniform and cannot
   fix it (`adv = cw + spacing`).
2. **A box around the digits** = `e->bg != PAL_NONE` on that text element (the node fills the element
   rectangle first). A pack with `bg = 255` never shows it.
3. **Arrows in a box** — the firmware never draws a frame; the box comes from
   (a) the **ARR1 mask itself** (a light/opaque PNG background is thresholded as *lit*),
   (b) **no ARR1** → the triangle fallback fills the element box, or
   (c) **`bg_flat()`** painting a flat rectangle of the design background where the picture could not
   be restored (`layout.c:770-773`, `796-799`, `807-809`, `818`, `843`, `902`, `912`, `919`).

### 1.3 V5 design — text

* **Per-glyph advance (the real fix).** Add to the font object an optional advance table, `FNT3`:

  ```
  "FNT3" u8 slot u16 cw u16 ch u8 bpp u16 count     (same 12-byte header as FNT2)
  count × u8 code
  count × u8 advance                                 NEW: the glyph's OWN advance at the raster size, 1..255
  count × glyph bitmap
  ```

  **What the advance is (2026-12-30):** the advance the typeface itself gives that glyph at the raster
  size (`round(measureText.width)` with the font string `glyphBits()` draws with), **not** the ink width —
  an ink-width advance sets two glyphs solid against each other (`spacing` defaults to 0) and throws the
  face's bearings away. The glyph is therefore rasterised **at its own origin** (no `inkOffset` centring)
  in a cell as wide as the widest *advance* of the slot + 2. The exact rule, the worked example and the
  screen the operator checks it on: `work\v48\V50_RENDER_PROPOSAL.md` (the designer preview in
  `Lcd_node_gui\index.html` already implements it: header **render** + **test floor**).

  **Range guard.** `cw` is `u16` (the designer caps it at `FONT_CELL_W_MAX` = 400, `index.html:153`)
  but the advance is one byte, so `FNT3` is emitted **only for a slot whose widest advance ≤ 255**; such
  a slot is written as `FNT2` exactly as today and the node draws it with `advance = cw`. A `u16`
  advance table (+256 B of RAM for the `s_adv` cache) is deliberately not used: it only helps a cell
  wider than 255 px, i.e. one glyph on a 480 px panel. `FONT_Load` rejects an `FNT3` with `cw > 255`
  or an advance of 0 / > cw (`m->valid = 0`, the same as any other malformed header).

  `FONT_Load` (`font.c:44-100`, the FNT2 branch it extends is `:66-74`) recognises `hdr[3] == '3'` and
  sets `m->hdr = 3`. Because the object is `hdr(12) | codes(count) | advance(count) | glyphs`,
  `dataOff = 12 + 2*count` and **the code table moves**: `FONT_Prepare` reads it at `dataOff - count`
  today (`font.c:38`) and that offset has to become header-dependent (`dataOff - 2*count` for
  `hdr == 3`) — otherwise every glyph index is looked up in the advance table. The advances sit at
  `dataOff - count` and are cached in a static `s_adv[]` loaded exactly like `s_codes`
  (`font.c:19-42`): one slot at a time inside `FONT_Prepare`, `FONT_CODES_MAX` = 128 B of RAM
  (`app.h:1037`), same `if (s_codesSlot == slot) return 0;` gate. For `FNT1/FNT2` (no table)
  `advance = cw` exactly as today.
  `FONT_Advance(slot, c)` (new, beside `FONT_TextWidth`, `font.c:141-153`) returns the advance and
  `FONT_DrawChar` keeps its 0/1 return (`font.c:162-163`: `menu.c:42` and `layout.c:445` both ignore
  it). `draw_text` advances `x += (advance + spacing) * scale` (`layout.c:445-451`), and
  `text_w`/`FONT_TextWidth` sum the advances (`layout.c:275-287`, `font.c:141-153`) so centring is by
  **ink**, not by cells. `menu.c:35-46` keeps its fixed `m->cw * MENU_SCALE` advance (`:43`): slot 0
  is the 8x16 system font and stays FNT1/FNT2, so the menu is untouched.
* **Ink-only is the default.** A text element with `bg = PAL_NONE (255)` takes the transparent path
  (`font.c:223-260`). The designer already writes `bg = 255` for text (`index.html:1663`,
  `w.u8(isTextType(e.type) ? 255 : …)`; the comment is `:1659-1662`); the milestone adds a designer
  check that refuses to pack a text element with a `bg` set (a `bg` on text is a box by definition).
  The firmware keeps honouring `bg` for old packs.
* **Sizing is unchanged:** `ch` = ascent + descent of the ink at `0.92 · px`, `size` = the height the
  design asked for, `scale = round(size / ch)` clamped 1..8 (`layout.c:238-253`) — normally 1 because
  the designer rasterises at the final height. V5 changes the **advance** only.
* **`spacing`** keeps its meaning (extra px at scale 1, signed, LYT2 p[16]) and becomes the **gap**
  between two ink boxes: `advance + spacing`.
* **The floor's centre anchor is removed (designer only, 2026-12-30).** V2.22 wrote `align = 1` for the
  floor so that `1`, `12` and `GF` shared one centre (`layout.c:368-379`); that clamp (`x >= box/2`,
  `index.html:871-874`) is what kept the number `(box − run)/2` px from the panel edge, the box being the
  **widest** MAP label. V5.0 writes **`align = 0`** instead: `x` is the left edge of the run, the node
  already draws it that way (`layout.c` align 0) — **no firmware change**. The right edge stays bounded by
  the widest label. A project saved earlier stored a centre in `x` and is read as a left edge now.
  Implemented in the preview: `work\v48\V50_RENDER_PROPOSAL.md` §2.4.

### 1.4 V5 design — arrows

* **Designer + firmware (as shipped, V5.1)**: the mask is the picture's **ink at the size it is drawn**.
  `arrowInkBox()` measures the ink in a 256 px working raster (the V5 threshold), `arrowMaskV5()` rasters
  exactly that box fitted into `arrowSize()` **keeping the aspect** — one mask pixel = one panel pixel —
  and `arrowObject()` writes those w/h into the `ARR1`. `draw_arrow()` **fits** the mask into the element
  box (tighter axis decides the scale) and **centres** it (`layout.c:554-575`, V5.1) instead of stretching
  it. Two operator reports drove this: the V5.0 trim + stretch squashed a square PNG in a 90x110 box
  ("the aspect ratio and size are different") and upscaled ink that was smaller than the box
  ("the quality is low"). The trim pass is gone — the mask already IS the ink box. `ARR1` format
  unchanged; a V4.6 node still stretches the same mask (aspect only). See `preview_render_check` §4/§11.
* **Designer threshold (as shipped)**: `ink = alpha > 100 && lum > 40` (the V4.6 test — an arrow on a
  transparent background is untouched). A **light opaque picture** — the border ring is ≥ 3/4 opaque and
  lit — is inverted *inside the opaque area*, so a dark arrow on white/photographic comes out as the ink
  and transparent margins stay background. *(An earlier draft used `alpha < 250` for ink plus a majority
  flip; it emptied every ordinary opaque arrow PNG — `D:\arrow up.png` — see `preview_render_check` §10.)*
* **Designer preview feedback (as shipped)**: the canvas shows the picture of the set the toolbar's
  arrow selector asks for — the node's own rule (`layout.c:525-527`: 0 stop, 1 up, 2 down, 3 both), with
  stop showing the BOTH set so the element stays visible. An "up" upload therefore only appears while the
  selector says up, which read as "the upload did nothing". The arrow panel now names the set on screen,
  paints a 72×72 picture of each set's mask (`paintArrowThumbs`), flags a picture whose threshold finds
  **no ink**, and gives each row a `show` button that moves the selector (`showArrowSet`); the selector
  gained a `both` option and now opens on `up`. See `preview_render_check` §11.
* **Firmware**: `draw_arrow()` (V5.1) — fit + centre instead of stretch (see the first bullet).
* **Quality ceiling + aspect lock (V5.2, designer only)**: `ARR1` is **1 bit per panel pixel**, so the edge of
  an arrow is a 1-px staircase at best — the mask must be *the same size* as what is drawn. Three things
  broke that: the mask budget was capped at 256 px (an arrow box bigger than that was upscaled → double
  stairs), the mask field always showed a number, so touching it pinned a small raster, and the downscale
  used the default bilinear filter. Now: cap 512 px (= `s_ar[64]`: a 512 px row is 64 B, the node's own
  limit; `arrowSize()`, `readJson()` and the panel's max all agree), `imageSmoothingQuality = 'high'` for
  the rasterisation, and the `mask` field is **auto** (empty) unless the operator pins a number.
  `arrowInkAspect()` feeds the new **aspect lock**: a `lock w/h` tick box on the arrow element (typing w
  sets h and vice versa, `e.arLock` travels with the project) and a `box = picture` button
  (`fitArrowBox()`: h = w / aspect, lock on), so the box can be wrapped around the picture exactly — the
  arrow then fills its box and the mask is 1:1. See `preview_render_check` §12.
* **Open at the picture's own size (V5.3, designer only)**: an upload used to leave the arrow inside the
  90x110 preset box, so a 500 px picture arrived as a 90 px arrow ("it opens at small pixels"). The file
  input now measures the ink in *source* pixels (`arrowInkSize`) and gives the selected arrow element that
  size (`applyArrowNaturalSize`, clamped to the panel) with the aspect lock on, so the arrow opens at full
  resolution; `box = picture` does the same on demand. The panel prints the picture's own px next to its
  aspect and warns when the box exceeds the 512 px mask budget. One caveat kept from the shared-raster
  design: the three `ARR1` sets are rasterised at the LARGEST arrow box of the project, so a much smaller
  arrow element in another design is served by nearest-neighbour downsampling.

### 1.5 Designer font slot rule (keeps the old packs sane)

`elRaster()` measures the slot's cell as the widest **advance** + 2 (the bitmap width) and `fontObject()`
writes the per-glyph **advance** = that glyph's own advance (§1.3). Two elements that differ only in
advances still share a slot (the advance table travels with the slot). `charset()` unchanged. When the
slot's widest advance is above 255 (§1.3 range guard) `fontObject()` writes `FNT2` exactly as today.

### 1.6 Acceptance — job 1

| # | test | pass |
|---|---|---|
| T1 | `10` on the glass: the gap between the `1` ink and the `0` ink equals the gap between `0` and `0` (photos + pixel measure) | equal, ±1 px |
| T2 | `1` / `11` / `GF` centred on the same `e->x` | the advance box centred to 1 px of `e->x` (the ink sits inside its own side bearings) |
| T3 | text element with `bg = 255` → no rectangle behind the digits (`layout.c:428` not taken) | on the glass |
| T4 | `FNT1`/`FNT2` pack on a V5 node | identical to V4.6 output (advance = cw) |
| T5 | `FNT3` pack on a V4.6 node | V4.6 `FONT_Load` reads the `FNT3` header as FNT1 (`font.c:66` else-branch, `:75-83`): `cw = hdr[5]` (≤ 255), `ch = hdr[6] = 0` → `return` at `:84-85`, so the slot stays invalid → `FONT_HasGlyph` 0 for every char (`:134-139`) → `layout.c:419-425` draws **nothing** for that element and logs "text: slot N has none of these glyphs - box left alone". Nothing crashes, no other slot is touched; a pack built for a V4.6 node must stay `FNT2` |
| T6 | arrow PNG with a white background | no box (threshold) — and a trimmed `ARR1` fills the element box with no border |
| T7 | `tests/proto_v46_test.c` set + the V4.4 regression | unchanged (no protocol change in job 1) |

### 1.7 Full-colour element colours — `LYT3` (implemented 2026-12-30)

The panel is **24-bit**: `lcd.h` writes three bytes a pixel (`LCD_PIXEL_INLINE`), COLMOD is 0x77, and the
background picture is already raw-24 (`bgRaw24Object`). Only the **element** colour could not say so:
one byte `fg` / `bg` per element, mapped by `app.c PAL_Color()` (6 entries, `app.c:11-23`).

* **Format.** `LYT3` = `LYT2` + 6 bytes per element: `p[18..20]` = fg **R,G,B**, `p[21..23]` = bg **R,G,B**
  (24-byte records). `p[13] == 255` still means "no fill", so the bg RGB is don't-care then; `p[12]/p[13]`
  keep the nearest palette index (a V4.6 node reads those, and they are what `bg_flat`/debug use).
* **Firmware.** `app.h`: `COL_NONE` + `Element.fgC / bgC` (0x00BBGGRR, the byte order the panel takes).
  `layout.c`: `ver3` in `design_read()` (stride 24, `p[18..23]` → `fgC/bgC`; LYT1/LYT2 fall back to
  `PAL_Color()`), every `PAL_Color(e->fg/bg)` site now reads `e->fgC/bgC`, and the repaint hash covers
  both colours. `font.c/h`: `FONT_DrawChar()` takes colour words (`COL_NONE` = transparent).
  `menu.c` maps its palette index itself (`PAL_Color(fg)`).
* **Flat design background** was already full colour on the wire (a BGD1 `RLE_SOLID` object carries a
  24-bit colour word, `layout.c bg_restore`) — the designer now sends the picked colour there, so it
  works on a V4.6 node as well.
* **Compatibility.** A V4.6 node cannot read `LYT3` (`design_read()` returns with `d->valid = 0` → the
  design draws nothing). The designer therefore writes `LYT3` **only for a design that carries a colour
  which is not a palette entry**; everything else stays `LYT2` and still works on V4.6.
* **Identity.** `APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 0` → IDENT `05 00`, doctor `05 00`.
* **Cost (V5.0, built 2026-12-30 in `firmware_5`):** FLASH 46 608 B / 55 KB (82.76 %), RAM 13 472 B / 20 KB
  (65.78 %); image `firmware_5\out\lcdnode-full-v5.0.bin` **54 800 B**, SHA-256
  `f0f12fa33291d5903ee839560972441bc59ca75d91602c6ddd4de600bd02e512`.
* **Checks:** firmware builds clean; `node work\v48\preview_render_check.js` → 30 passed (LYT2 when all
  colours are palette entries, LYT3 when one is picked, the RGB bytes, +6 B per element, palette byte);
  `node tools\gui-font-test.js` → all checks passed; `tools\lcd-pack-inspect.js` now reads LYT1/LYT2/LYT3.
* **Where it lives:** `firmware_5\app\{app.h, layout.c, font.c, font.h, menu.c}` — `firmware_4` (V4.6) was
  restored and rebuilt (FLASH 46 548 B, RAM 13 392 B) and is not part of this release.

---

## 2. Job 2 — the DATA ACK byte length (transfer rate)

### 2.1 What happens today

* The progress ACK is `ack_for(OP_DATA, 0, s_seqExpect)` (`proto.c:945`), where
  `s_seqExpect = (STORE_Uploaded() / 6u) & 0xFFu` (`proto.c:939`) → **8 bits**, and it fires every
  `DATA_ACK_EVERY = 64` accepted frames (`proto.c:323`, `:942`).
* An answer frame is `[status, detail, d2..d7]` and **d2..d7 are the identity block**
  `[op, floor_base & 0x3F, uid tag LE]` (`ack_for()`, `proto.c:502-526`, block filled at `:507-512`;
  copied into `f[2..7]` by `send_frame()`, `proto.c:404-438`, `:412-415`) — there is no free payload
  byte in an ACK/NAK.
* V4.6 answers are **slotted**: 3 pending slots per node (0 ACK, 1 NAK/END2, 2 batch), one answer per
  slot (`RSP_N`, `slotted_send()`, `resp_tick()` `proto.c:448-478`) → a newer progress ACK
  **overwrites** a pending one (coalescing).
* Host: `parseAckNak` reads `detail = b[1]`, `op = b[2]`, `floor = b[3]`, `tag = b[4..7]`
  (`tools/v46-core.js:130-135`); the ACK gate (`--ackevery` / `ICAN_V46_ACK_EVERY` / the page's
  **ACK gate 1×…16×**) checks the gate against `detail`.
* ⇒ **a gate above 256 frames cannot be verified**: `detail = 0` comes back after 256 accepted frames
  and is byte-identical to a half-gate ACK, so the uploader clamps at **256 frames (4×)**
  (bench log: *"a gate of 1024 frames is NOT checkable - the node reports (accepted frames & 0xFF)
  and ACKs every 64: detail 0 comes back after 256 accepted frames … clamped to 256 frames (4×)"*).

### 2.2 V5 design — 16-bit accepted count in the same ACK frame

**d3 carries the high byte of the accepted-frame count for DATA ACKs** (it carries `floor_base` for
every other opcode):

```
DATA progress ACK (status 0, op 0x03):
   [ 0x00 , count & 0xFF , 0x03 , (count >> 8) & 0xFF , tag0 , tag1 , tag2 , tag3 ]
     status   detail          op        d3 (was floor)      uid[0..3] (identity, unchanged)
   count = (STORE_Uploaded() / 6) & 0xFFFF      <- ABSOLUTE, not a delta
```

* **Old hosts** (V3.6 / V4.4 / V4.6 uploaders) read `detail` (the low byte) exactly as today and
  ignore `floor` on a DATA ack → **unchanged behaviour, unchanged byte**.
* **New host** reads `count16 = detail | (floor << 8)` and verifies the gate against it; because the
  count is absolute, a coalesced (overwritten) ACK is harmless — the newest value is all the host
  needs, so `RSP_N` / `slotted_send()` / `resp_tick()` are **not** touched.
* **Wrap**: 65536 frames (≈ 393 KB of payload) — the host knows how many frames it has sent, so it
  resolves the counter modulo 65536 against `sent` (unambiguous while a gate < 32768 frames); the
  page keeps 1×…16× (256…4096 frames).
* **The high byte comes from `STORE_Uploaded() / 6` (`uint32_t`) — never from `s_seqExpect`**, which is
  masked to 8 bits at `proto.c:939` and is only the console mirror of `want` (`proto.c:880-882`). The
  two call sites that carry a count are the periodic ACK (`proto.c:945`) and the duplicate ACK
  (`proto.c:913`, `ack_for(OP_DATA, 0, want)` where `want` is that same low byte, `:892`).
* **Node capability**: `APP_VERSION_MAJOR 5` → IDENT `d2 = 5`, `d3 = 0x00`, doctor answer `05 00`.
  The host enables the 16-bit read + gates > 256 only when the node says **major ≥ 5**; a V4.6 node
  keeps the 256 clamp.
* **Serial / UART / Mini-USB**: unchanged (same frame, same detail byte).

### 2.3 Alternatives considered (and why not)

| option | verdict |
|---|---|
| **A. high byte in d3 for DATA ACKs** (above) | **chosen** — same 8-byte frame, identity block intact, old hosts unaffected |
| B. new status byte for a 16-bit count | loses the identity block (`op/floor/tag`) → cannot be attributed on a shared bus; rejected |
| C. `OP_BATCH` op=4 "count" | `STS_BATCH` is full (`[9, op, round, sid, token, st]`) → would need yet another status; no gain over A |
| D. reduce ACK coalescing only | helps a little, does not make a wrapped byte unambiguous — not a fix on its own |

### 2.4 Expected effect (indicative, 500 kbit/s, RTT ≈ 150 ms measured on the bench)

| gate | frames per gate | frame time | pause ≈ RTT | link utilisation |
|---|---|---|---|---|
| 256 (4×, today's clamp) | 256 | 67 ms | 150 ms | ≈ 31 % |
| 512 (8×) | 512 | 133 ms | 150 ms | ≈ 47 % |
| 1024 (16×) | 1024 | 266 ms | 150 ms | ≈ 64 % |
| 4096 (64×, future) | 4096 | 1065 ms | 150 ms | ≈ 88 % |

(`0.26 ms` per 8-byte DATA frame — `tools/v46-core.js:52` `FRAME_MS`; RTT from the 2026-12-29 upload
log: `link: round trip 146 ms → response window 550 ms`.)

### 2.5 Files

| # | file | change |
|---|---|---|
| 1 | `app/app.h` | `APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 0` |
| 2 | `app/proto.c` | `ack_for()` gains a variant (`ack_for_count(op, detail, hi)`) that puts `hi` in d3; the DATA progress ACK (`:945`) and the duplicate ack (`:913`) use it with `(STORE_Uploaded()/6) >> 8`; every other caller keeps `floor_base` in d3 |
| 3 | `app/proto.h` | comment block for the V5 ACK layout (no new constant needed) |
| 4 | `tests/proto_v46_test.c` or a new `proto_v50_test.c` | T8: DATA ACK at frame 256 → `detail = 0x00, d3 = 0x01`; frame 512 → `0x00 / 0x02`; a non-DATA ack still carries `floor_base` in d3; the V4.4 regression (220 checks) unchanged |
| 5 | `tools/v46-core.js` | `parseAckNak` exposes `count16` (`detail \| floor << 8`) when asked |
| 6 | `tools/v46-batch.js` | gate verification uses `count16` when the node is V5; allows 512/1024; wrap resolution against `sent` |
| 7 | `tools/lcd-can-v46-upload.js` | log line: `ACK gate 1024 verified by the 16-bit count (frame 1024)` |
| 8 | GUI page ACK gate select | enable 8× / 16× when the node answers V5 |
| 9 | `firmware_4/VERSION.md` | V5.0 entry: image `out/lcdnode-full-v5.0.bin`, size + SHA-256, FLASH/RAM use |

**Must keep working:** V4.4 sequential upload (`tools/lcd-can-v44-upload.js`), the answer slots
(`RESP_SLOT_MS 3`, `slotted_send()/ack_for()`), the attempt counter (`tools/v44-attempt.js`), the
V4.6c rate fix `s_rates[0] = { 36, 6, 1, 100 }` (do **not** revert), the V4.6g pre-flight and the
dedicated-bus check (`work\v47\V46_UPLOAD_ICAN_ON_BUS_2026-12-29.md`).

### 2.6 Acceptance — job 2

| # | test | pass |
|---|---|---|
| T8 | unit (`proto_v50_test.c`): DATA ACK at frame 256/512/1024 → `detail` low, `d3` high; non-DATA acks keep `floor_base` | exact bytes |
| T9 | V4.6 uploader against a V5 node | same gate clamp (256), same timings, no error |
| T10 | V5 uploader against a V5 node, gate 16× (1024), 3 nodes, 1.38 MB pack | every gate confirmed, no "ambiguous"/"half-gate" retries, faster than 4× |
| T11 | V5 uploader against a V4.6 node | 256 clamp kept, upload unchanged |
| T12 | host test suites `v46-core`, `v46-batch`, `v46-journal`, `v44-attempt`, `v44-batch-plan`, `v44-core`, `v44-server-mock` | pass (L12 is a known pre-existing failure) |

---

## 3. Compatibility matrix

| host ↓ / node → | V4.6 | V5.0 |
|---|---|---|
| V3.6 / V4.4 / V4.6 uploader | as today | as today (reads `detail`; `d3` ignored on DATA) |
| V5 uploader / GUI | 256 clamp kept (node is < 5) | 16-bit count, gates up to 16× |
| `FNT3` pack | the slot reads as invalid (`ch = 0`) → that element draws **nothing** (T5); a pack for a V4.6 node must be `FNT2` | per-glyph advance |

---

## 4. Not in V5.0

* the iCAN's own firmware / the vendor menu, the dongle, the GUI pages (except the ACK-gate select);
* `draw_arrow` hardening against a framed mask (the designer trim covers it);
* an `FNT3`-aware PING/IDENT capability list (the version byte is enough);
* reducing `DATA_ACK_EVERY` (a 16-bit absolute count makes the 64-frame interval irrelevant to
  verifiability);
* the `0x2A1` answer slot layout and `RESP_SLOT_MS`.

---

## 5. Order of work

1. Job 1 firmware: `FNT3` in `font.c/font.h` + `draw_text`/`text_w` advance in `layout.c`; tests.
2. Job 1 designer: advance table in `fontObject()`, `arrowObject()` trim, PNG threshold, "no `bg` on
   text" check; rebuild a pack, flash a node, T1-T6.
3. Job 2 firmware: `ack_for_count` + the DATA ACK high byte; `APP_VERSION 5.0`; test T8.
4. Job 2 host: `v46-core` `count16`, `v46-batch` gate/wrap, uploader log, page gate options; T9-T12.
5. `firmware_4/VERSION.md` entry (image, size, SHA-256, FLASH/RAM), flash the bench nodes.

---

## 6. References

* `work\v47\GLYPH_RENDER_V46_REPORT.md` — how the glyphs/arrows are rendered today (job 1 basis).
* `work\v47\HANDOFF_WAKEUP_2026-12-28.md` §"JOB 1" — the ACK-byte job as first written.
* `work\v47\WAKEUP_PROMPT_2026-12-28.md` — the same, condensed, with the must-keep-working list.
* `work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md` — SID / TARGET_SID / slotted answers / OP_BATCH.
* `docs\ican-canio-node.md` — the vertical bus (0x010, 0x023, 0x02C…) for the upload context.


