# Update speed — why a floor change took 20 s and what it costs now

Target: **a floor number must appear in under a second.** Everything below is measured on the node or
counted from the code at 72 MHz; nothing is estimated from a datasheet marketing figure.

## 1. What the silicon allows

| path | how it is wired | cost per unit | measured / derived ceiling |
|---|---|---|---|
| **LCD (ILI9806)** | 8-bit 8080, **3 byte-writes per pixel** (B, G, R — `lcd.c:429-434`) | `STR ODR` + 2 × `STR BSRR` ≈ 6 cycles, +3 loop ≈ **8 cycles/byte** = 24 cycles/pixel | **3.0 M pixel/s** → full 854×480 frame **137 ms**; the floor box (740×40 = 29 600 px) **9.9 ms** |
| **NAND (S34ML, 2 KiB page)** | bit-banged on GPIOB, `nand_read()` ≈ 10–12 cycles/byte | **~340 µs per page** (341 µs for the bytes + 25 µs tR) | **~5.6 MB/s**; 15 KB (the floor box's picture) **2.7 ms** |
| **NAND → LCD streamer** (format 3, raw 24-bit) | whole pages, no CPU unpacking | — | a full frame measured **≈0.5 s** (1.23 MB), i.e. NAND 190 ms + LCD 137 ms + overheads |
| RAM | 20 480 B total, **18 840 B used** | — | **1 640 B free**: no framebuffer, no stripe cache (740×40×2 B = 59 KB) |

So the *hardware* would repaint the whole screen in ~0.35 s and the floor box in ~15 ms.

## 2. What it actually did

`bg: 20236 ms` for one background frame = **49.4 µs per pixel = 3 550 cycles/pixel**, where the panel needs
24. Two causes, both in `layout.c`:

1. `LAYOUT_Render()` repainted the background **and all six elements on every render**, so a new floor number
   cost the same as a new picture;
2. the decoders emitted **pixel-at-a-time** through `LCD_Pixel()` and pulled the stream byte-at-a-time.

The 20 s was therefore a code path, not the parts.

## 3. What changed (V2.4)

**Partial repaint.** `LAYOUT_Render()` now keeps a snapshot of what is on the glass — per element its painted
rectangle plus a FNV-1a hash of everything that decides what it draws (string, box, colours, font, size,
arrow/call/OOS state) — and a key for the background (design index, object length, flat colour). If the key
matches, only the elements whose hash changed are repainted; the rest of the glass is left alone.

**Region restore (`bg_restore()`).** Before an element is redrawn, the picture is put back **only under the
rectangle it covered**. format 2 (4 bpp, what the designer emits) is packed rows with a **fixed stride**, so
row `yy` starts at `74 + yy*rw` and pixel `x` sits in byte `x/2`: one seek per row, no index object, no
decode of the rows above. format 3 streams a row at a time through `NAND_StreamToLCD`; format 1 (variable
line runs) walks the stream but writes only the band. A FAT-painted background (`BG<n>.BIN`) cannot be seeked
by pixel row, so it falls back to the old full repaint.

**Invalidation.** `LAYOUT_Invalidate()` is called when a pack is committed or the settings are applied, so a
re-uploaded picture of the same length is never skipped.

**Exact erase rectangle.** `draw_text()` reports the rectangle it really covered (a run is aligned in its box,
moved to stay on the panel and may overflow the box), so the next change erases exactly that.

Cost of the new state: **624 B of RAM** (8 snapshots + a 512 B row buffer), 18 216 → 18 840 B.

## 4. Measured result (2026-11-17, node on the bench)

Two probes settle where the time goes:

```
lcd fill: 20000 px in 24 ms = 1 us/px          <- the PANEL is fast: 20 000 px in 24 ms
el 0 restore: 16496 ms                          <- 300 row-reads of ONE element = 55 ms per read
render: 16643 ms, 1 el                          <- one element, restored from the picture
render: 2 ms, 0 el                              <- nothing changed: the glass already matched
```

Readings that follow from these two numbers:

* **The panel is not the limit.** 1 µs/px → 410 000 px would be 0.41 s, and the floor box 30 ms. (The
  `~46 µs per pixel` comment in `lcd.c` dates from an early build and is obsolete.)
* **`STORE_ObjRead()` costs ~50 ms per CALL, whatever its length** — 210 B and 512 B both cost the same:
  16 496 ms / 300 rows and 20 236 ms / 402 background refills give 55 ms and 50 ms. So the 20 s background
  is *not* NAND bandwidth (205 KB at 5.6 MB/s is 37 ms) and *not* decoding: it is **~400 calls × 50 ms**.
* The budget therefore sits in the NAND page-read path — the command/address/wait phase of
  `NAND_ReadPage()` — not in the pixel writes, the RLE decode or the RAM.

Which is why a **RAM cache of the box would not have helped enough anyway**: the floor box is 740×40 px =
88.8 KB raw / 14.8 KB packed against 1.6 KB of free RAM, and with 1 µs/px the *paint* of it is only 30 ms.
Caching cannot beat fixing a 50 ms call.

### What is in place now

* partial repaint: only changed elements are repainted (`render: partial`), snapshot per element (hash of
  string/box/colours/font/size/arrow+call+OOS state) and a **picture-identity** key, so a code that switches
  to a design inheriting the same picture does **not** repaint the background (`0 el` when nothing changed);
* a *partial* paint of a text run clears only the cells the digits cover, not the whole 740×40 band
  (`draw_text(..., fillBox)`) — that is the difference between 29 600 px and ~1 500 px per change;
* opaque elements get their fill colour back instead of the picture (`bg != PAL_NONE`), transparent ones get
  the picture back through `bg_restore()` (fixed-stride seek, `74 + yy*rw`);
* `LAYOUT_Invalidate()` on pack commit / settings apply;
* console `N` (floor codes 2,3,4,5…) and `F` (panel fill rate) for measurement, plus per-phase
  `el N restore: X ms, paint Y ms` and `render: X ms, N el`.

### The remaining fix (not yet done)

Make one `STORE_ObjRead()` cheap, or use fewer of them:

1. **instrument `NAND_ReadPage()`** — time the `nand_wait_ready()` spin separately from the byte loop; a
   210-byte read should be ~25 µs (tR) + 210 × ~0.14 µs, i.e. **~50 µs, not 50 ms**;
2. **read a band in one call** instead of one call per row: the floor box is 40 rows × 428 B = 16.9 KB of
   contiguous object bytes, which is 40 × 50 ms today and would be one call (≈ 50 ms + 3 ms of transfer) if
   the API could fill a caller buffer bigger than 512 B;
3. then the floor change becomes ≈ 30 ms of panel + one NAND read — comfortably inside 1 s, and the full
   background drops from 20 s to well under 1 s at the same time.

## 7. Root cause of the 20 s (measured 2026-11-17, console `R`)

```
nand: id=0 ms   64B=34 ms   x10=334 ms   512B=33 ms   bad=0
```

* `id=0 ms` — a command/address sequence with no page read is instant;
* `64B = 34 ms`, `512B = 33 ms`, `10 x 64B = 334 ms` — a page read costs a **fixed ~33 ms whatever its
  length**, and every read returns correct data (`bad=0`).

That constant is `nand_wait_ready()`: `NAND_TIMEOUT = 200 000` iterations × ~12 cycles ≈ 33 ms. The chip's
**R/B pin does not read back on this board** — a floating input that drifts high after ~33 ms, long after the
data is valid — so every read spun the whole timeout and then read good data. Not the palette, not the box,
not the pixel writes, not NAND bandwidth.

`nand_wait_ready()` now waits tR (~44 µs, `tR` max is 40 µs for the S34ML) unconditionally and then keeps a
**bounded** 5 000-iteration poll for anything genuinely slower (a read straight after an erase). Program and
erase still verify the status byte through `nand_wait()`, which is the authority for those.

Expected after the fix (from the measurements above): a page read ~40 µs instead of 33 ms, so the full
background (402 reads) ≈ 16 ms of NAND + ~0.5 s of panel instead of 20 s, and a box restore of 300 rows
≈ 12 ms of NAND + 130 ms of panel instead of 16.5 s.

### The other two levers the operator proposed (both valid)

* **Fit the box to the text.** `draw_text()` reports the run rectangle and a partial repaint clears only
  that, so the declared 740×40 band no longer costs 29 600 px per change. Setting the element's `w`/`h` to
  **0 in the designer** makes the run define the box outright.
* **Give the number a fill colour** (`bg` ≠ 255, the Element card's fill control). An opaque element is
  cleared with `LCD_FillArea` in that colour — **no NAND read at all** — while `bg = 255` (transparent, what
  the current pack has on the floor element) requires fetching the picture underneath. With a fill, a floor
  change is pure panel time (~1 µs/px).
* The 4-byte palette is **not** a data-size problem: 16 entries = 64 B per picture, and the panel is written
  3 B/px regardless (8-bit bus, B/G/R), while the picture is stored at 4 bpp (0.5 B/px) in NAND.



## 5. What is still slow, and why that is acceptable

A **design switch** (a code whose map row points at a different layout — e.g. entering the out-of-service
design) still takes the full path: `render: full`, `bg: ~20 000 ms`. That is the background decode, not the
elements, and it happens on state changes that are rare in the field (out of service, cabin ↔ landing).

If that also has to be sub-second, the next step is the one measured above: the raw-24-bit path already runs
a full frame in ~0.5 s, so storing the designer's picture as format 3 (or fixing the format-2 decode loop to
a row buffer, 1 440 B, and blitting) brings a full repaint to ~0.2–0.5 s. Neither is needed for the floor
number.

## 6. How to verify

```
powershell -File tools\out\fchange2.ps1      # N x4 (floor codes) + O (out of service), prints render ms
powershell -File tools\out\kask.ps1          # K: CAN counters / loopback
```

Both open COM5 with **DTR asserted** — DTR is `BOOT0` on this cable, and with it released the node runs ST's
ROM loader instead of the application (see `lcd-node-usb-and-boot-trace.md` §3.1).
