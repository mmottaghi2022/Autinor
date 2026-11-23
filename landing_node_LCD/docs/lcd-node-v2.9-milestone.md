# Milestone: LCD node **V2.9** — the half-applied pack, and what 50/52 mean

**Scope.** Four firmware fixes + three designer guards, from one field session. No pack-format change.

```
FLASH 40 228 B / 55 KB  71.4 %     RAM 19 312 B / 20 KB  94.3 %    0 warnings
firmware\out\lcdnode-full-v2.9.bin  48 420 B
```

## 1. Why the font on the glass was not the font that was chosen

Not a mapping bug — the upload log says it:

```
   obj 1: 18587 B  FNT1          (the floor number: 89x119 raster, 13 glyphs)
   NAK 3 at frame 1376 of object 1 (attempt 1)
   NAK 3 at frame 2144 of object 1 (attempt 2)
   obj 1: 18587 B sent, END -> NAK 3
   1 object(s) failed: APPLY skipped
```
`NAK 3` is a **dropped DATA frame** (sequence mismatch). The node was repainting the panel while the font
streamed: a paint blocks the main loop for hundreds of ms, the UART ring is 512 B (5.5 ms at 921 600), and
everything sent during a paint is lost. The object was retried, lost again, and the uploader moved on — so
the **layout was committed but FNT1 slot 2 was not**, and the node then had:

* `el 1 … font=2 size=358` → slot 2 still held the *old* 22×29/10 font (` - ACGIKNOi`), which cannot draw a
  digit → layout.c fell back to **slot 0** (V2.7 rule) → the number appeared in the 8×16 menu face, and
  because a 16×16 cell at 358 px is square, it was far wider than the design's 89×119 raster → it spilled
  across the panel. Both reported symptoms, one cause.

**Fix:** the paint now waits for **1500 ms** of line silence instead of 200 (`main.c`). The inter-object gap
in the host is longer than 200 ms, which is how a repaint could start inside a pack; 1.5 s is longer than
the slowest paint (~0.5 s) and is still immediate on a quiet line, which is what a live CAN floor change is.

## 2. 50 → ET_OOS, 52 → ET_OOSF (again)

V2.8 gave 50 to the map; a controller that sends 50 then showed a floor number where the panel must say
*out of service*. V2.9 restores the two states, and `52 + (3<<6)` (the vendor's `NOSIGNAL_FLOOR`) lands in
`ET_OOSF` as well. `MAP_FloorText()` refuses 50/52 again, and an unmapped code still draws the code itself.

## 3. ELEMENT_MAX 8 → 10

A real cabin design reached nine elements and the designer refused to build it. `ELEMENT_MAX` is 10 in
`app.h` and `ELEMENT_MAX` is 10 in `Lcd_node_gui` (`checkDesigns`, and `addEl` refuses beyond it). Cost:
+44 B of the one `Design` kept in RAM — RAM moved 93.3 % → **94.3 %**, 1 168 B left for stack.

## 4. Designer guards (no more silent half-packs)

| guard | why |
|---|---|
| `sendVia()` **refuses** when `packSource !== projectJson()` | a pack built before an edit describes the old design; sending it is how a node ends up with a new layout and an old font. Edit → **Build** → Send. |
| `addEl()` refuses past `ELEMENT_MAX`, and `checkDesigns()` reports it | the node cannot store the 11th element |
| `checkDesigns()` warns when a text's font is **taller than its box** (`358 px in 280 px`) | the node does not clamp a run to its box, so it spills over what is below |
| the button is now **`verify node (resets it)`** | *verify* pulses RESET (ftdi-boot), the board reboots and repaints from its store — which looks exactly like "it uploaded by itself" |

**There is no auto-send in the designer**: `sendVia()` is reachable only from the *send to node* button, and
`D:\Projects\Autinor\tools\icangui-web.ps1` has no watcher on the project. What looked like an automatic
upload was the board resetting and repainting.

## 5. Acceptance

| do | expect |
|---|---|
| flash v2.9 | `v2.9 alive` every second |
| build + send the pack | every `FNT1` ends in `ACK (committed)` — **no `NAK 3`** for the 18 587 B one |
| look at the floor | Arial Black at 358 px, `text: slot 2 lacks this string` gone from the console |
| controller sends 50 | `ET_OOS` box, no floor number under it |
| controller sends 52 (or `52 + (3<<6)`) | `ET_OOSF` box, floor kept underneath |
| a 9-element design | builds, and the node paints all nine |
