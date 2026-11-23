# LCD node V2.3 — the node is a USB drive

Status: **flashed and running V2.3** — `firmware\out\lcdnode-full-v2.3.bin` (40 388 B), `flash exit 0`,
and the node then boots with `disk: 4 MB FAT12, 128 clusters x 32 KB, meta seq 1, spares 0` and beacons
**`v2.3 alive`** (30 beacons in a 30 s window — `tools\out\show-version.txt`). The banner and beacon are
derived from `app.h`, so what the glass, the console and the file name say can no longer disagree.
The colour defect that this milestone closes is **fixed on glass** (see §4), by the pack/upload, not by
firmware.

## 1. What V2.3 adds

| | |
|---|---|
| USB Mass Storage | the Mini-USB keeps the CDC console on EP1/EP2 and **adds a second function** on EP4 IN / EP5 OUT; `usbstor.sys` binds with no `.inf` (`usb.c`, `msc.c`) |
| a real filesystem | a 4 MB **FAT12** volume in NAND blocks 512+ (`disk.c`): 512-byte sectors, 32 KB clusters, label **AUTINOR LCD**, two alternating metadata blocks so a power cut keeps the previous copy |
| graphics as files | `BG0.BIN`..`BG3.BIN` in the root directory become the design's background (`DISK_PaintBackground()`), in the same 24-bit B,G,R the pack format 3 uses |
| a colour diagnostic | console `C` (`LCD_ColourTest()`): reads back `COLMOD`/`MADCTL`, paints six bars in two halves (`LCD_Pixel` vs `LCD_FillArea`) and prints the stored `BGD1` header plus its first pixel as `B G R` |
| a name that cannot drift | `firmware\app\build.ps1` now reads `APP_VERSION_MAJOR/MINOR` from `app.h` and merges the boot+app image as `lcdnode-full-v<major>.<minor>.bin`; the number used to be typed by hand, which is why the V2.3 build once shipped as `lcdnode-full-v2.2.bin` while only the chip said 2.3 |
| a banner that cannot lie | `main.c` derives **`LCD node V2.3 alive`** and the once-a-second **`v2.3 alive`** beacon from the same macros. Both were hard-coded `V2.1` through the V2.2 and V2.3 builds — the boot banner and the only line on the wire disagreed with the chip, so "there is no V2.3" was the correct reading of the evidence. The word `alive` is kept because that is what `tools\*.ps1` match on |
| a font per element | `FONT_SLOTS` is 8 and an element names its own font: family, weight and height. Slot 0 is the node's own 8×16 menu font (`menu.c`), slots 1-7 hold whatever the designs use. The designer derives the slots from the elements (`index.html fontTable()`), rasterises each one at `height/scale` and never writes a size back — see `lcd-node-render-defects.md` round 5 |

## 2. Numbers (this build)

```
FLASH   32 196 B of 55 KB   57.17 %      app at 0x08002000 .. 0x08009DC3
RAM     18 384 B of 20 KB   89.77 %      ~2 KB of stack - the tightest build so far
boot     1 716 B at 0x08000000           merged image 0x08000000 .. 0x08009DC3 = 40 388 B
transfer: 158 blocks of 256 B, 921 600 baud console, 32 frames per ACK (a 425 KB pack in ~11 s)
```

## 3. How to build, flash and verify

```
powershell -File landing_node_LCD\firmware\app\build.ps1        # builds AND merges the v2.3 image
powershell -File tools\out\msc-test.ps1                         # build + flash + boot + console capture
```

`msc-test.ps1` writes `msc-test.txt` (build/image/flash exit codes), `msc-flash.txt` (the programmer),
`msc-boot.txt` (18 s of console) and `msc-disks.txt` (what Windows sees).

On the console, V2.3 identifies itself in the info line — `v2.3 ok r4 m1` — and adds:

```
disk: 4 MB FAT12, 128 clusters x 32 KB, meta seq N, spares 0     (first boot: "no volume, formatting")
sb0 -> blk 512                                                   superblock map
dir: BG0.BIN 1229760 B                                           after SYNCHRONIZE CACHE
bg: file BG0.BIN 1229760 B                                       the picture that was painted
colour: colmod=0x77 madctl=0x68 bgfmt=3 854x480 px0=11 22 33
```

854 x 480 x 3 = 1 229 760 B, so BG0.BIN must be exactly that (B,G,R per pixel, row-major).

## 4. The colour defect: closed

The glass showed a sunset-topped lake as an all-blue scene. Measured on the photo against the picture
that was sent (`|R-B| > 20`, immune to the phone's white balance):

```
sent picture : warm 28.1 %   blue 58.7 %
glass        : warm  2.1 %   blue 86.1 %        warmest surviving points = the amber text, not the picture
```

Yet the **data was always right**: the pack payload matched the designer's `bgImage` to within
3.6 levels, the decoded pack (`tools\out\pack-bg-raw24.png`) renders the orange sunset faithfully, and
the amber element text on the same photo is warm — so the panel, its BGR order, `LCD_Pixel`,
`LCD_FillArea` and MADCTL `0x68` were all correct. The orange was missing because the node was not
painting that picture at all: the 425 KB packs carried `BGD1 design 0` as **format 2 (16 colours)** and
`lcd-pack-120730/124047.bin` had **no `BGD1` for design 0 at all**, so the node kept a stale background.

Fix: upload a pack with **full colour 24-bit** (format 3) for every design and, once, untick "picture
already on the node" so the background is really sent. Result: **the picture is correct on glass** —
confirmed by the operator. No firmware change was needed for colour.

## 5. Still open

* the USB drive has not yet been exercised on a host: in every run so far only the FTDI **PROGRAM lead**
  was plugged in, so Windows showed nothing new (`tools\out\msc-disks.txt`: only the FTDI serial
  converter). To test it, plug a cable into the node's **own Mini-USB socket**, then expect a removable
  drive `AUTINOR LCD` (4 MB, FAT12) with no `.inf`; copy `BG0.BIN` (854 × 480 × 3 B, B,G,R), eject, and
  read `dir: BG0.BIN 1229760 B` / `bg: file BG0.BIN 1229760 B` on the console;
* paint time for a format-3 background has not been measured on glass (the 19 s observed earlier was
  NAND I/O, not the fill: the fill itself is 84 cycles/pixel, ~1.2 us, 0.5 s full screen);
* whether 96 x 128 glyphs are enough for the floor number at the real viewing distance;
* `tools\lcd-read-obj.ps1` returns rubbish for every object kind — do not use it; use the console
  (`STORE dir`, `lyt1:`, `bg:`, `colour:`);
* `grab` / `panel.png` captures are not trustworthy.
