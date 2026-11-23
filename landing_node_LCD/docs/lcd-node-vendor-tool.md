# What the vendor tool actually is (and why "UART tool" was the wrong name)

The folder `5inch display ips` carries the original design pipeline:

| file | what it is |
|---|---|
| `ATLAS_Display new verjen.exe` (2019, 639 KB) | **Delphi** program: pick a drive, pick a picture folder, write the package |
| `FABRICK\ATLAS_Display.exe` (2017, 566 KB) | the older build of the same thing |
| `FABRICK\ATLAS-AHMADI.txt` | the **layout manifest** of an installed site (§2) |
| `FABRICK\ATLAS-AHMADI.ATLAS` | 50.55 MiB **picture container** written to the node (§3) |
| `FABRICK\IPS 854X480\*.png`, `IPS 480X854\*.png` | the source pictures, one per floor code |

**It has no serial code at all.** The strings of both executables contain not one `COM`, `Baud`,
`SerialPort`, `9600`, `115200` or `FTD`: what they do contain is `GetLogicalDrives`,
`GetDriveTypeA`, `comboDrive`, `No drive was selected!`, `\\.\PhysicalDrive`, `DeviceIoControl`,
volume lock/dismount messages, `TFatImage`/`UnitFAT` and `\mem.ATLAS`.

So the vendor pipeline is:

1. the node is plugged into the PC through the **USB-A socket on the board** (the STM32 runs the
   mass-storage class: `USB\usb_bot.c`, `usb_scsi.c` in the firmware), so it appears as a removable
   **disk**;
2. `ATLAS_Display.exe` writes a small FAT volume (label `ATLAS TEC`) and puts **`mem.ATLAS`** on it;
3. at boot the firmware scans NAND for the 20-byte signature and uses that file
   (`main.c:439-454`: `strncmp(buff, "ATLAS TEC TFT DISPLAY", 20)==0` → `image_offset`).

The only serial path in this product family is the **firmware** ROM loader (`Programmer20-8-1400.exe`
for the CAN-IO board: .NET + FTD2XX + ST bootloader). Pictures never went over a wire.

That also answers "nothing is shown on the panel": the vendor firmware draws **pictures from
`mem.ATLAS`**. A board whose NAND holds no `ATLAS TEC TFT DISPLAY` signature boots, prints its debug
banner, enters OPERATION MODE - and shows a blank panel. Pressing buttons in the new designer cannot
change that; the node needs a package written (USB today, `PK01` tomorrow).

---

## 2. The manifest — `ATLAS-AHMADI.txt` (the real vendor model)

Per orientation, an INI with the layout boxes and, decisively, **one picture per CREP code**:

```ini
[LANDSCAPE]
PATH=E:\...\FABRICK\IPS 854X480
BOX_ARROW1=30,40,270,440          ; x1,y1,x2,y2 - the up/down arrow area
BOX_ARROW2=0,0,0,0                ; unused in landscape (portrait has one per end)
BOX_FLOOR=290,40,830,390          ; the floor-text area
ARROW1_U=ARROW UP.png
ARROW1_D=ARROW DOWN.png
ARROW1_B=ARROW BOTH.png
ARROW1_N=                         ; empty = draw nothing for "no arrow"
BACKGROUND=BG.png
FLOOR_0=0.png
...
FLOOR_63=
```

`FLOOR_n` **is** the CREP code table: the code the controller sends indexes this list. The installed
site `AHMADI` uses:

| codes | picture | meaning |
|---|---|---|
| 0-19 | `0.png` … `19.png` | the numeric floors |
| 20 | `L.png` | lobby |
| 21-27 | `-1.png` … `-7.png` | basements |
| 28 / 52 | `C.png` / `T.png` | |
| 29 / 49 | `R.png` / `RR.png` | |
| 30-31 | `B.png` / `B1.png` | |
| 32-35, 38-43 | `P.png`, `P1`-`P3`, `P4`-`P9` | parking levels |
| 36 | `M.png` | |
| **37** | **`GF.png`** | **ground floor - the code that puzzled us** |
| 44-48 | `20.png` … `24.png` | |
| 50 | `--.png` | the no-signal placeholder |
| 51, 53-63 | *(empty)* | codes with nothing assigned |

This is exactly what our `MAP1` replaces - a *code → what to show* table - except ours carries text
and a design index instead of an 800 KB bitmap. `docs\lcd-node-protocol.md` §4 `MAP1` is the direct
descendant of `FLOOR_n=`.

## 3. The container — `ATLAS-AHMADI.ATLAS`

```
0000  "ATLAS TEC TFT DISPLAY IMAGE V1.0"   32 bytes, NUL padded (the boot signature)
0020  u16 480 = panelW, u16 854 = panelH    (the portrait set is the one inside this file)
0024  u16 x,y,w,h  x3                      BOX_ARROW1, BOX_ARROW2, BOX_FLOOR as (x,y,w,h)
      100,38,280,181   100,570,280,182   50,240,380,300      <- matches the manifest exactly
0040  00 08 00 00                          = 2048, the start of the frame data
0044  ...                                  a table of increasing u32 values, ~305 000 apart
```

Reading the boxes as **(x, y, w, h)** - not the two-corner form the manifest writes - reproduces the
manifest byte for byte (`100+280=380`, `38+181=219`, `50+380=430`, `240+300=540`). 50.55 MiB over 64
pictures is ~828 KB per picture, i.e. one **854×480 RGB565 frame plus slack**: the container is a
stack of full-screen frames, which is why the vendor needed 50 MB and we need ~5 KB.

## 4. What this means for our node

| | vendor | ours |
|---|---|---|
| transport | USB mass storage (`mem.ATLAS` on a FAT volume) | CAN-V `0x2A0` pack, or UART `0xA5`+frame (`docs\lcd-node-protocol.md` §7) |
| what is stored | 64 full-screen bitmaps, 50 MB | fonts + 3 layouts + a text map, ~5 KB |
| floor table | `FLOOR_n=<png>`, fixed at build time | `MAP1` rows, editable from the designer **and from the node's own menu** |
| changing one label | new 50 MB package over USB, node on a bench | a few hundred bytes over the bus, or page 5/6 of the menu |
| flashing | ST ROM loader on the PROGRAM header | same header, our own bootloader |

Consequences worth acting on:

* **`FLOOR_n` import**: the manifest is a perfectly good migration source. Importing
  `ATLAS-AHMADI.txt` into the designer would seed `MAP` with `crep=37 → "GF"` on layout 0 etc., so an
  existing site is re-created in minutes instead of being re-typed. The boxes give the arrow and
  floor areas directly.
* **Keep reading `mem.ATLAS`**: a node that still holds the vendor package in NAND is not dead - the
  new firmware can keep drawing it (`APPLY 4`, "vendor picture mode"), which is the safety net if a
  `PK01` upload goes wrong on site.
* **Do not call it "the UART tool"**: the vendor tool is a disk writer and the UART is the
  programmer's. Two different jobs, two different leads - confusing them is what led to a reset being
  pressed while nothing was listening.

### Recovering what the vendor tool wrote

`ATLAS-AHMADI.ATLAS` is 50 MB of frames, so `IPS 854X480\*.png` next to it are the *sources*, not
extractions: the modern equivalent of the whole folder is one `.json` from the designer plus a ~5 KB
`PK01` pack. If an old node's NAND has to be preserved, copy `mem.ATLAS` off it over the same USB disk
(it is a plain FAT file) - the frames can then be decoded with the header above.

