# LCD node — new firmware architecture

Replaces the "one bitmap per floor" firmware in `5inch display ips\Display5inch-Firmware 1398-11-08`
with a renderer: the screen is drawn from a layout + floor labels + fonts, all of which arrive over
CAN-V (`docs\lcd-node-protocol.md`). The vendor firmware stays as the rollback image
(`Bin\Display.hex`).

## 1. Hard constraints that shape everything

| Constraint | Consequence |
|---|---|
| 854×480 RGB565 = **819 KB** of pixels, but the MCU is an **STM32F103R8T6: 64 KB flash, 20 KB RAM** | never buffer a frame: draw straight to the panel window (`LCD_SetArea` + data), exactly like `LCD_FillArea` does today; keep the renderer's state table small (a layout is parsed into ≤32 element records of 16 bytes, not into a tree) |
| 64 KB flash, the vendor app is ≈ 38 KB of it, config page at `0x0801F000` | only ~20 KB free: **fonts, layouts, labels and background pictures go to the NAND** (`U3`, 128-512 MB), which also means there is **no room for two firmware slots**; firmware updates go over the **UART bootloader** (`firmware/boot`, 2 Mbaud) — see below, SWD is not available |
| panel is a **parallel 8080 bus**: 8-bit data on `PC0-PC7`, control on `PB15 CS / PB13 DC / PB14 RD / PB0 WR / PB6 RST`, ILI9806 → full-screen fill ≈ 0.35 s at ~1.5 MB/s | **dirty-region redraw only**: the floor digits, the arrows, the call lamps |
| the same `PC0-PC7` bus is shared with the **parallel NAND** (`PB4 CE, PB11 CLE, PB12 ALE, PB1 RE, PB10 WE, PB2 WP, PB5 R/B`) | panel and NAND can never be driven at once: painting from NAND is a read-then-write stream (`MEM_Direct_LCD`), and an upload paints only between chunks |
| 100 kbit/s CAN on **CAN1 remapped to PB8/PB9** | description-only upload (§5 of the protocol doc) |
| a running lift must never see a wrong floor | double-buffered slots + CRC; the old layout stays active until `APPLY` |
| the vendor CREP two-wire input arrives on **PA0** (TIM2 capture, both edges on one pin) | keep it as a floor source (`protocol = 1` CREP1 / `2` CREP2), CAN as `protocol = 3`, `0` = AUTO |
| **JTAG/SWD are disabled in software** (`main.c:403 GPIO_Remap_SWJ_Disable`) and are not on the header | the `PROGRAM` XH-6 header (`USART1 PA9/PA10`, BOOT0, RESET, 2 Mbaud) is the **only** way in — a bad application image must always be recoverable through BOOT0+RESET |

The full pin map, with the source file and line for every entry, is in
`docs\lcd-node-v2-milestone.md` §1.

## 2. Modules

| file | role |
|---|---|
| `main.c` | init, 20 ms tick, the scene state machine (`BOOT`, `NORMAL`, `UPLOAD`, `FAULT`) |
| `ican.c` | **kept** from the vendor firmware: `0x010` floor/arrows, `0x02C`/`0x02D` call bits, button TX, plus `0x2A0`/`0x2A1` dispatch |
| `crep.c` | **kept**: legacy two-wire floor decode |
| `lcd_mem.c` | **kept**: panel driver + SPI-flash page layer (`MEM_ReadPage`, `MEM_WritePage`, `MEM_EraseBlock`, `MEM_Direct_LCD`) |
| `font.c` | font slot table, glyph lookup, `FONT_Blit(x, y, code, fg, bg)` |
| `layout.c` | parse a `LYT1` object (≤6 text boxes), `LAYOUT_Render(floor, arrows, calls)`, `LAYOUT_RedrawDirty()`; blits arrows from `ARR1` and streams the background from `BGD1` in strips |
| `menu.c` | the two-key menu (`firmware/app/menu.c`, `docs\lcd-node-menu.md`): K1/K2 short and long, 4-mode selection, CREP map pages, 12 s abandon |
| `map.c` | **the input side: CREP code → (layout index, text)** (`MAP1`); no vendor table, a code with no row draws nothing. The active *mode* overrides the design index (V2.0) |
| `store.c` | A/B slots in the external flash: header (magic, version, CRC, length, active flag), commit-by-swap |
| `proto.c` | the upload state machine: `BEGIN`/`DATA`/`END`/`APPLY`/`READ`, sequence acks, CRC-32 |
| `config.c` | extended vendor struct: `orientation`, `protocol`, `beep`, `floor`, **`active_layout`**, `valid` |

## 3. Drawing model

```
                 +-----------------------------+  element list from LYT1
 floor label  -> |  [2] floor label   font 1   |  -> MAP1[crep] gives the text AND the layout
                 |  [3] arrow up/down font 1   |  -> ican/crep arrow bits
                 |  [4] call lamp     font 1   |  -> 0x02C/0x02D bit for this floor
                 |  [7] building name font 0   |  -> string pool in the layout
                 +-----------------------------+
```

`map.c` is the entry point: the CREP code arrives (CAN `0x010` `D1 & 0x3F`, or the legacy wire),
`MAP1` gives the layout index and the text, and `layout.c` draws that layout with that text.

`LAYOUT_Render()` walks the element list. For each text element it draws a background rectangle
(`LCD_FillArea`) and then glyph by glyph (`FONT_Blit`), so a partial refresh only repaints the
rectangles of the elements whose value changed — that is what keeps a floor change under ~20 ms
instead of a 0.35 s full repaint.

## 4. Font format (`font.c`, designer side in `Lcd_node_gui`)

```
"FNT1"  u8 count  u8 cellW  u8 cellH  u8 bpp(1|2)  u16 first_code  u16 last_code
then (last-first+1) u16 offsets, then the glyph bitmaps (row-major, cellW*cellH*bpp/8 bytes)
```

`bpp = 1` gives crisp two-colour glyphs (all the current designs need); `bpp = 2` allows the four
palette colours for anti-aliased or colour-glyph designs. Three slots are enough in practice:
`0` = small text (8×16), `1` = floor label (40×64), `2` = reserved for a second script.

## 5. Boot / failure behaviour

1. read `config` (vendor struct + our fields) — if `valid != 0x5A`, load defaults;
2. read both slot headers, pick the newest with a matching CRC; if both are bad → **vendor picture
   mode** (the old firmware's behaviour is emulated by a built-in default layout);
3. show the layout for the current floor as soon as the first `0x010` (or CREP code) arrives;
4. `UPLOAD` scene runs in parallel with `NORMAL`: paint continues, uploads write the inactive slot,
   and only `APPLY` swaps slots and forces one full repaint.

## 6. What is needed to build it

* **Keil MDK** (the vendor project `Display.uvproj` already has the STM32F10x StdPeriph tree, CMSIS and
  the linker settings) — the new files drop into the same project, **retargeted to `0x08002000`** (8 KB
  is reserved for our bootloader at `0x08000000`, see `firmware/boot/flashmap.h`);
* **no SWD probe is needed or possible**: JTAG/SWD are disabled by the vendor firmware (`main.c:403`)
  and PA13/PA14 are not on the header. The first flash of every node goes over the **`PROGRAM` header**
  with `tools\lcd-flash-uart.ps1` (2 Mbaud) or the ST ROM loader (`tools\lcd-flash-romloader.ps1`,
  115200 8E1, BOOT0 = 1);
* after that, `APPLY`-based updates come over CAN **and** the pack can be re-uploaded over the same
  serial lead (`tools\lcd-upload-uart.ps1`), so a node on a bench never needs a dongle;
* one node on the bench with the panel, which is what the `Lcd_node_gui` **send over serial** /
  **send over CAN-V** buttons are for.
