# landing_node_LCD — 5" IPS CAN display node

Everything about the landing/car LCD node lives here: the vendor's original firmware and PCB
(reference), the new firmware, the layout designer (`Lcd_node_gui`) and the tools that push a
layout/font to the node over CAN-V through the dongle.

```
landing_node_LCD\
  5inch display ips\            <- vendor material, left untouched (reference + PCB + pictures)
  docs\
    lcd-node-protocol.md        <- CAN upload/runtime protocol (design)
    lcd-node-firmware.md        <- new firmware architecture
    lcd-node-flashing.md        <- how a node gets programmed (UART ROM loader, bootloader, CAN)
    lcd-node-v2.1-milestone.md  <- V2.1: the Mini-USB CDC port (console + protocol, no adapter)
  Lcd_node_gui\                 <- layout designer (single page, no dependencies)
  firmware\                     <- the new node firmware (replaces the picture-player)
  tools\                        <- packer + uploader (Node)
```

---

## 1. What the vendor node is

| Item | Value | Source |
|---|---|---|
| MCU | **STM32F103R8T6** (LQFP64) = **64 KB flash / 20 KB RAM**, config lives at `0x0801F000` | BOM U1, `config.c` |
| CAN | CAN1 **remapped to PB8/PB9**, 100 kbit/s (SJW 1, BS1 7, BS2 2, prescaler 36), transceiver **PCA82C251** (U7) | `ican.c:20-59`, BOM |
| CAN filter | mask 0 → **every frame is received**, the code decides | `ican.c:62-72` |
| Display | 5" IPS, **854×480**, 50-pin LCD header (`TK050F5590` / `TK050F9068` socket), driven by `lcd_mem.c` (`LCD_Init`, `LCD_SetArea`, `LCD_FillArea`, `LCD_PutStr`, `ShowBitmap`) | `lcd_mem.h`, BOM |
| Picture storage | **NAND flash** (U3 TSOP1-48, Samsung `K9F4G08U0` 4 Gbit / `K9F2G08U0` 2 Gbit) on SPI with a page/block model and `MEM_Direct_LCD()` streaming a page straight to the panel | `board.h`, `lcd_mem.h:53-63`, BOM |
| Isolated inputs | **PC817S / EL817S** optocouplers (U8, U9, U10) — the CREP pair and friends | BOM |
| Other | LED driver `MBI1816` (U6), 3V3 `AMS1117-3.3` (U4), `MC34063A` DC-DC, 8 MHz crystal, buzzer 5 V, 2 tack switches | BOM |
| USB | **USB-A female socket = the *device* port.** The firmware runs the ST mass-storage class (`USB\usb_bot.c` = bulk-only transport, `USB\usb_scsi.c` = SCSI disk) and `main.c` parks in `USB MODE` while `bDeviceState==CONFIGURED`, so the PC sees the **NAND as a removable disk**; `diskio.c`+FatFs is how the firmware then reads that same FAT volume. The vendor tool writes `mem.ATLAS` onto it — see `docs\lcd-node-vendor-tool.md` | `USB\`, `main.c:463-485`, `ATLAS_Display.exe` strings |
| Programming | **UART, not SWD**: the `PROGRAM` header is a 6-pin JST **XH** carrying `GND, VUSB, RX (PA10), TX (PA9), BOOT0, RESET`; the vendor firmware even disables JTAG+SWD (`main.c:403`), so UART is the only way in. ST's ROM bootloader (BOOT0=1, 8E1, ≤115200) or our own 2 Mbaud bootloader (`firmware\boot`) flash over those two wires with any USB-TTL adapter — see `docs\lcd-node-flashing.md` | BOM `HDR1X6 PROGRAM`, `uart.c:19-27`, `Display.pdf` |

### Where the floor comes from [source]

The node has **two** floor sources and picks one by `protocol` (menu step 3: `AUTO`, `CREP1`, `CREP2`,
`CAN`; `AUTO` latches whichever speaks first, see `docs\lcd-node-menu.md`):

* `protocol = 1` / `2` — the legacy CREP wire pair (`crep.c`: `CREP1_Loop` / `CREP2_Loop`, a 6-bit
  code clocked over two isolated inputs, `CREP_ARROW_UP 0x40` / `CREP_ARROW_DN 0x80`);
* `protocol = 3` — CAN: `0x010`, `floor = (D[1] & 0x3F) | ((D[4] & 0x30) << 2)` and the arrows from
  `D[4]` bits 4/5, exactly like the CAN-IO landing node (`docs\ican-canio-node.md`);
* call LEDs: `0x02C` = UP face bitmap, `0x02D` = DOWN face bitmap, bit `floor%8` of byte `floor/8`;
* a button press is sent back as `StdId = floor`, `DLC 1`, `D0 = btn`.

### What it does *not* do (and why we replace it)

The current firmware shows **one full-screen bitmap per floor** (`FABRICK\IPS 854X480\GF.png`,
`P0.png`…`P9.png`, `B1..B3`, `L`, `LL`, `M`, `P`, `R`, `RR`, `T`, `C`), chosen by the line
`FLOOR_<crep>=<png>` of a manifest and packed into a 50 MB `mem.ATLAS` (the format is decoded in
`docs\lcd-node-vendor-tool.md`). Consequences:

* adding a floor, changing a wording or a colour means **a new picture and a new 140 KB write** to
  the external flash for every label;
* there is no way to show something the artist did not draw (a building name, a custom string, a
  second language);
* the panel can only ever show the ~24 labels that happen to exist as files.

Meanwhile the display driver **already knows how to draw text** (`LCD_PutStr(..., sizex, sizey,
str)`), so the picture pipeline is a workaround, not a hardware limit.

---

## 2. What we are building

1. **New firmware** that renders the screen from a *description* instead of a picture: a layout
   (elements: floor number, arrows, call indicators, static text, building name), a floor→label
   table ("GF", "12", "P1"…), and **fonts as glyph bitmaps** — all stored in the node's own flash
   and drawn at run time with `LCD_PutStr`-style blitting.
2. **`Lcd_node_gui`** — a single-page designer: 854×480 canvas, drag elements, pick a font, three
   pre-designed formats, live preview, export the pack, and (with the dongle connected) **send it to
   the node over CAN-V**.
3. **Upload over CAN-V through the dongle** — the PC speaks SLCAN to the dongle (TCP 8090) exactly
   like the GUI's CAN tabs, so no extra hardware is needed. Only the *description* travels over CAN
   (a few KB), never the pixels: see `docs\lcd-node-protocol.md` for the numbers (a full font +
   three layouts is ~2 s at 100 kbit/s).
4. **V2.1 — the Mini-USB as the service port** (`docs\lcd-node-v2.1-milestone.md`): the board's own
   USB device (`D-` = PA11, `D+` = PA12) becomes a **CDC virtual COM port** that carries the boot log
   and the same `0xA5` protocol, so a node that is powered normally can be watched and fed from a
   laptop with one USB cable — no FTDI adapter on `PROGRAM`, no BOOT0/RESET lines in the way.
   **Flashing does not move**: it stays on `PROGRAM` + `stm32flash` (the ROM loader is UART only).

## 3. Order of work

| Step | What | State |
|---|---|---|
| 1 | protocol + firmware architecture written down (this folder) | done |
| 2 | `Lcd_node_gui` designer (layout, fonts, preview, export) | in progress |
| 3 | packer + CAN uploader (`tools\`) and the `/panel/lcd` route in the web GUI (both carriers) | done |
| 4 | new firmware: font engine, layout renderer, protocol handler, flash store | next |
| 5 | bring-up on one node, then the rest of the column | after 4 |
| 6 | V2.1: Mini-USB CDC console + protocol port (`docs\lcd-node-v2.1-milestone.md`) | **code written, needs the bench (M1-M6)** |

**V2.0 is specified in `docs\lcd-node-v2-milestone.md`**: the verified pin map (§1), the content model
(3 fonts, 3 arrow bitmaps, ≤6 text boxes, a background, **4 switchable designs** — two cabin, two
landing, chosen with the two buttons), the feasibility numbers, the milestone list M1-M8 with an
acceptance test each, and the open decisions.

The vendor firmware in `5inch display ips\` stays untouched: it is the reference for the panel
timings, the NAND bus and the CAN bit timing, and it is the rollback image (`Bin\Display.hex`). Its
design pipeline (the `ATLAS_Display.exe` USB-disk writer and the `mem.ATLAS` container) is documented in
`docs\lcd-node-vendor-tool.md`.
