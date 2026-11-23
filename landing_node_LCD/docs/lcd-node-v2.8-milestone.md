# Milestone: LCD node **V2.8** — what 50/52 mean, and a 4× cheaper repaint

**Scope.** Three changes, no format change. Built from the live bus session of V2.7 (COM5, 921 600).

```
FLASH 40 196 B / 55 KB  71.4 %      RAM 19 104 B / 20 KB  93.3 %      0 warnings
firmware\out\lcdnode-full-v2.8.bin  48 388 B
```

## 1. 50 and 52 — the pack decides the text

The old rule (V2.0 … V2.7) hijacked 50 and 52 in `proto.c` as *out of service*, hid the floor box and
painted the `ET_OOS`/`ET_OOSF` elements. On a controller that sends `D[1]=50` as an ordinary code that
produced: no number, and an out-of-service box that came and went.

New rule, exactly as specified:

| received | meaning | what the node does |
|---|---|---|
| **52 with both arrows** = `52 + (3<<6)`, the vendor's `NOSIGNAL_FLOOR` | **no signal** | paints `ET_OOSF`, keeps the last floor under it |
| anything else, **50 included** | a floor | `MAP_FloorText(code)` → the pack's row for that code |
| a code with **no map row** | unknown | shows the **code itself** (`50`, `5`, …) |

* `proto.c`: the `code == 50` branch is gone; only `floorc == 52 && arrows == 3` sets `g_scene.oos = 2`.
* `map.c`: the 50/52 early-return is gone, and the "no row → first row's label" fallback (which turned an
  unknown code into somebody else's floor) is now "no row → the code".

**To show text for 50** add a MAP row in the designer — `50 → "Out of Service"` or `50 → "--"`, whatever the
site's legend says — and it is drawn by the floor element's font like any other floor. `ET_OOS` (type 10) is
now unused by the firmware; `ET_OOSF` (type 11) is the no-signal box.

## 2. The repaint: 4 background rows per NAND read

Measured in V2.7: `el 1 restore: 443 ms` for a 360×280 floor number. The partial repaint already restored
only the rectangle the element's *ink* covered (`s_pe[i]`), so the cost was not the box — it was **319
separate `STORE_ObjRead` calls, one per background row, each paying a full NAND page read (~1.4 ms)**.

V2.8 batches them: rows are contiguous (`74 + yy*rw`), four rows fit in one page (`4 × 428 = 1712 B`), so one
read now serves four rows.

* `store.c/h`: `STORE_RenderScratch()` hands out the 2 048 B upload buffer, but **only while no upload is
  open** (`s_upOn == 0`); a paint never runs during an upload (`main.c` gates it on `PROTO_Quiet` +
  `PROTO_IsBusy`). If that contract is ever broken the renderer silently falls back to the per-row path.
* `layout.c` `bg_restore()` format 2 (4 bpp): grouped reads, same pixel maths, same nibble handling.

Expected: **443 ms → ~110–130 ms** for the same rectangle (4× fewer page reads; the pixel expansion is
unchanged). No RAM was added — the scratch is a buffer that already existed.

### Still on the table (not done)

* **Opaque floor box** (designer): `bg` ≠ `0xFF` on the floor element turns the restore into
  `LCD_FillArea` — no NAND at all (~90 ms at the measured 84 cycles/px).
* **Smaller number**: the restore area is quadratically proportional to `size` (328 px today).
* **Caching the background** in RAM is not possible: the patch is ~100 000 px, and RAM has 1 376 B free.

## 3. Kept from V2.7

An element whose font slot cannot draw its string is drawn with **slot 0** (8×16 ASCII, scaled by the same
size rule) and the console says `text: slot N lacks this string, using slot 0 (fix the pack's fonts)`. The
real cure is still the pack: the glyph set of the floor element's font must contain the map labels.

## 4. Acceptance

| do | expect |
|---|---|
| flash, watch the console | `v2.8 alive` every second |
| a floor code arrives | the number appears; if the pack font is still wrong, the `text: slot …` line appears too |
| 50 arrives | the floor box shows 50's map text (or `50`), **not** the out-of-service box |
| `52 + both arrows` arrives | the `ET_OOSF` box appears, floor stays |
| floor changes | `el 1 restore:` should read ~100–130 ms where it read 443 ms |
