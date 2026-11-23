# LCD node V2.0 — application firmware

The renderer the whole folder has been building towards: content arrives as a `PK01` pack (over CAN
`0x2A0` or the serial lead), lands in NAND, and is drawn from a data source at run time. Nothing on
the screen is a bitmap sent from a PC except the arrows and the background.

Status: **all modules written; no compiler on the development PC, so the first build and the bench
work are the remaining steps** (see "What is verified" at the bottom — nothing here claims to be
tested on hardware).

## 1. Files

| file | role |
|---|---|
| `board.h` | **the pin map**, bus macros, palette, constants — every entry traced to the vendor source |
| `app.h` / `app.c` | shared types (element, design, font header, scene), the palette, the two globals |
| `main.c` | clock 72 MHz, 1 ms tick, IWDG, boot order, the main loop, fault reset |
| `lcd.c` / `lcd.h` | ILI9806 init sequence, window, fill, pixel — 3 bytes per pixel, `0xBBGGRR` |
| `nand.c` / `nand.h` | parallel NAND: read/write/erase, status, and the NAND→panel stream |
| `store.c` / `store.h` | **the data source**: objects + directory + A/B commit, the CREP map in RAM |
| `font.c` / `font.h` | `FNT1` header + code table in RAM, glyphs read from NAND, blit |
| `layout.c` / `layout.h` | `LYT1` parse, element drawing, arrows (`ARR1`), background (`BGD1`) |
| `map.c` / `map.h` | code → text, the `NEXT` list from the `0x2A2` bitmask, the info line |
| `proto.c` / `proto.h` | `BEGIN/DATA/END/APPLY/READ`, acks, and the runtime `0x010`/`0x02C`/`0x02D` |
| `ican.c` / `ican.h` | CAN1 100 kbit/s on PB8/PB9, RX queue, button TX |
| `uart.c` / `uart.h` | USART1 2 Mbaud, RX ring, the `0xA5` framing, debug output |
| `usb.c` / `usb.h` | **V2.1**: the Mini-USB CDC port on PA11/PA12 — device core, EP0, descriptors, the second debug sink and the second protocol carrier (`docs\lcd-node-v2.1-milestone.md`) |
| `uio.c` / `uio.h` | K1/K2 with short/long, call buttons + lamps, buzzer, heartbeat |
| `crep.c` / `crep.h` | the legacy two-wire CREP decode (TIM2 on PA0) |
| `config.c` / `config.h` | settings in the last flash page, append-log like the vendor's |
| `menu.c` / `menu.h` | the seven-page two-key menu |

**CMSIS only — no StdPeriph.** Everything is register level, so the tree builds in the vendor's Keil
project *and* with a GCC toolchain, with no library dependency to keep in sync.

## 2. Building in the vendor Keil project

1. open `Display5inch-Firmware 1398-11-08\Display.uvproj`;
2. remove the vendor application files (`main.c`, `lcd_mem.c`, `nand.c`, `nand_old.c`, `diskio.c`,
   `usb_*`, `crep.c`, `ican.c`, `uio.c`, `uart.c`, `config.c`, `SegTable.c`);
3. add every `.c` from this folder;
4. **include paths**: this folder, plus `Libraries\CMSIS\CM3\CoreSupport` and
   `Libraries\CMSIS\CM3\DeviceSupport\ST\STM32F10x` (that is where `stm32f10x.h` lives — the only
   include this tree does not carry itself);
5. **IROM1 starts at `0x08002000`, size `0xDC00` (55 KB)**: 8 KB is the bootloader
   (`boot\flashmap.h`) and the last 1 KB page (`0x0800FC00`) is the settings page, so 55 KB is the
   hard ceiling for this image. IRAM at `0x20000000`, size `0x5000` (20 KB);
6. define `VECT_TAB_OFFSET=0x2000` (or call `NVIC_SetVectorTable(NVIC_VectTab_FLASH, 0x2000)` before
   enabling interrupts) — otherwise the vector table points at the bootloader;
7. build, then flash with `tools\lcd-flash-uart.ps1` (2 Mbaud) or the ST ROM loader.

For a **GCC** build instead: `linker.ld` in this folder has the memory map; the vendor tree supplies
`core_cm3.c`, `system_stm32f10x.c` and the CMSIS startup for medium-density parts. Nothing else is
needed — there is no library to compile.

`DBG_UART` (uart.c) is 1 by default so the M1 bring-up prints *"LCD node V2.0 alive"*. Set it to 0 for
a silent production image.

## 3. Where content lives

```
NAND page 0     directory copy A        block 0
NAND page 64    directory copy B        block 1
block 2 ..       object data, forward
```

A directory entry is `{used, kind, index, startPage, pages, len, crc}`. An upload writes into fresh
pages and keeps the old objects; `STORE_End` writes the new directory into the *other* copy with a
higher sequence number. A power cut can destroy at most the copy being written.

## 4. Wire formats (what the firmware parses)

**`FNT1`** `"FNT1" u8 slot u8 cw u8 ch u8 bpp u16 count` + `count×u8 code` + `count×glyph`
(rowBytes = `ceil(cw/8)` per row, `ch` rows, MSB first).

**`LYT1`** `"LYT1" u8 index u8 bg u8 count` + `count×16-byte element` + NUL-terminated strings for
every text/name element, in order. Element = `type u16 x u16 y u16 w u16 h u8 font u8 align
u8 valign u8 fg u8 bg u8 size u8 arrow`.

**`MAP1`** `"MAP1" u8 count` + `count×(u8 crep u8 design u8 len chars)`.

**`SET1`** parsed only as far as `active_mode`; anything missing keeps the config value.

**`ARR1`** `"ARR1" u8 index u16 w u16 h` + 1-bit bitmap (rowBytes × h) — the arrow PNGs.

**`BGD1`** `"BGD1" u16 w u16 h u8 format` + payload; `format 0` = one `u32` colour, `format 1` =
line-wise RLE: per line, `(u16 runLength, u32 colour)` until the line is full.

`ARR1`/`BGD1` are optional: without them the arrows simply do not draw and the background falls back
to the design's palette colour, so a pack from today's designer still works.

## 5. What is verified, and what is not

**Verified here** (static, no hardware): every declared function is defined; all includes resolve;
brace/paren balance clean in all 33 files; the object formats above match `Lcd_node_gui`'s
`fontObject`/`layoutObject`/`mapObject` byte for byte; the CRC-32 is the same polynomial the designer
and the host senders use (proven on real packs against `tools\lcd-crc-check` logic).

**Not verified** (needs a Keil build and the board): the panel init sequence on this exact glass, the
NAND timing on the shared bus, the paint duration, and the whole M2/M4/M8 chain. Do M1 → M2 first;
if the panel stays dark, `LCD_ReadID()` over UART tells you whether the bus is alive before you touch
anything else.
