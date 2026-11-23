# Milestone: LCD node **V2.7** — the floor number that was never drawn

**Scope.** One fix. Found on a real CAN signal right after V2.6 was flashed: *arrows work, the floor
number never appears, the background re-renders now and then, out-of-service comes and goes.*

---

## 1. What the node actually had

Captured on COM5 (921 600), with the node on the live pair:

```
can 010: 00 32 00 06 82 A0 98 80 -> code=50 arrows=0 -> OUT OF SERVICE (50)      (47 of 47 frames)
...
render: enter
  el 1 restore: 443 ms  el 1 start type=2 box=41,123 360x280 font=2 size=328 fg/bg=1/255
  text: slot 2 has none of these glyphs - box left alone
  el 5 restore: 85 ms  el 5 start type=10 box=138,20 700x36 font=4 size=32 fg/bg=4/255 , paint 23 ms
render: 535 ms, 2 el
```

* `el 1` is the **floor box** (`type=2`), and its font is **slot 2**.
* `el 5` is `type=10` = the **out-of-service box**, and it *did* paint.

So the number was not lost in the CAN path at all. Two reads over the same link (OP_READ) say why:

| object | content |
|---|---|
| `FONT1` slot 2, bytes 10..19 | `20 2D 41 43 47 49 4B 4E 4F 69` = **` - ACGIKNOi`** |
| `MAP1` | 4 rows: `1`→"1", `2`→"2", `3`→"3", `37`→"GF" |

**Font slot 2 carries ten glyphs and not one digit.** The map's labels are `1`, `2`, `3`, `GF` — not a
single character of which exists in that slot. `layout.c`'s guard ("a text whose font was missing must not
leave a solid box, so draw nothing") then left the element alone: a landing panel with no floor number, for
every code, forever.

**Cause: the pack.** The designer built the glyph set of that font slot from something that is not the map
labels (its ten letters look like a leftover label), and the floor element points at it. Nothing in the
firmware can invent digits that are not in the object.

## 2. The fix (firmware side)

`layout.c`: new `text_covered()`, and `draw_text()` now tests **the whole string** against the element's
slot. If the slot cannot draw it, the run is drawn with **slot 0** — the built-in 8x16 printable-ASCII set
that every pack ships — scaled by the same `size` rule, so the number keeps its height but loses
resolution. The console says so, once per paint:

```
  text: slot 2 lacks this string, using slot 0 (fix the pack's fonts)
```

If even slot 0 cannot cover the string, nothing is drawn (the old behaviour) rather than a box of
nonsense. `app.h` → `APP_VERSION_MINOR 7`, so the beacon reads `v2.7 alive`.

## 3. The fix the pack needs (designer side)

The node now shows the number, blocky. To get the design back exactly:

* the glyph set of the font used by the **floor** element must contain every character of the **map's
  labels** (`1 2 3 GF` → at minimum `0-9`, `G`, `F`, `-`, `P`, `B`, `L`, `C`, `R`, `M`, ` `);
* the designer should refuse to export a floor element whose font does not cover the labels — that check
  is `text_covered()` in the firmware, and it belongs in `Lcd_node_gui` too, as a warning at export.

## 4. The other two symptoms, explained (no change made)

| symptom | cause |
|---|---|
| **background re-renders** | `el 1 restore: 443 ms`. The floor box is 360x280 over the design's background, so every repaint of that box first re-streams the background patch from NAND, then draws the number. It is the price of a background *image* behind the number; the fix would be a bigger RAM cache, and there is none (RAM is at 93 %). |
| **out-of-service comes and goes** | The controller sends `D[1]=50` in `0x010` between real codes. Our protocol treats 50/52 as out-of-service, so the OOS box appears with a 50 and disappears with the next real code. Correct for our protocol — but see §5. |

## 5. Open decision: what 50 and 52 mean at this site

Our design (since V2.0) treats **50 = out of service**, **52 = out of service - F**, hides the floor box and
paints `ET_OOS`/`ET_OOSF`. The **vendor's** table in `main.c:110` is different:

```
50 -> "--"      52 -> "*"      NOSIGNAL_FLOOR = 52 + (3<<6)   /* 52 is what it BLINKS on signal loss */
```

So on this controller, 50 may well mean *"show a dash"* and 52 *"no signal"*, not the two out-of-service
pages. Both behaviours are defensible; they are **not** the same on the glass. Options:

1. keep 50/52 as OOS (today) and let the pack carry the wording, or
2. follow the vendor: 50/52 become ordinary map rows (`"--"`, `"*"`) and the OOS boxes are only used when
   the designer adds them deliberately.

That is a product decision, not a defect — it needs to be answered before the next pack is built.

## 6. Acceptance

| do | expect |
|---|---|
| flash v2.7, watch the console | `v2.7 alive` every second |
| a floor code arrives | `text: slot 2 lacks this string, using slot 0` once, and the number appears |
| arrows change | arrows repaint, the number stays |
| re-exported pack | the line above disappears and the number is drawn at its designed resolution |
