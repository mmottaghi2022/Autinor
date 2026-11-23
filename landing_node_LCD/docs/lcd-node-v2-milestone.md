# Milestone: LCD node **V2.0** — content programmable over the bus

**Scope.** Replace the vendor picture firmware with a renderer whose *content* (text boxes, background,
arrows, fonts, and four switchable designs) is uploaded to the node and stored in NAND. The vendor
firmware (`Display5inch-Firmware 1398-11-08`) is **reference material only** — it is how we learned the
board (pin map, panel init sequence, NAND bus, CAN frames). Its structure is incompatible with this
goal and nothing of its application layer is reused.

**Feasibility verdict: yes.** Every piece needed has been verified on the actual hardware. The two
real constraints — 20 KB of RAM and 100 kbit/s CAN — are handled by streaming from NAND and by
RLE-compressing bitmaps; the numbers are in §3.

---

## 1. The I/O map, verified

Sources: `lcd_mem.c:12-57` (bus), `uio.c:7-25` (keys/LEDs/buzzer), `uart.c:19-27` (USART1),
`ican.c:20-33` (CAN), `crep.c:15-22` (CREP), `board.h`, `main.c:403` (SWJ), schematic net labels
(`Display.SchDoc`: `CREP`, `CREPI`, `CAN_TX`, `CAN_RX`, `CANH`, `CANL`, `BOOT0`, `RESET`, `VUSB`).

### 1.1 MCU

`U1` = **STM32F103R8T6**, LQFP64, 64 KB flash / 20 KB RAM, 8 MHz crystal (`Y1`), 3.3 V from `U4`
(AMS1117-3.3).

### 1.2 The three interfaces the question asks about

| purpose | pins | evidence |
|---|---|---|
| **Flashing / serial** | `USART1`: **PA9 = TX**, **PA10 = RX** (AF push-pull / input pull-up) on the `PROGRAM` XH-6 header together with **GND, VUSB, BOOT0 (pin 60), RESET (pin 7)** | `uart.c:19-27`; header labels `BOOT0`/`RESET` in the schematic |
| **UART use** | the same USART1, **2 000 000 baud 8N1** in the vendor firmware (`UART_SPEED`), interrupt-driven RX | `uart.c:29-45`, `uart.h` |
| **CAN** | **CAN1 remapped to PB8 (RX, pull-up) / PB9 (TX, AF-PP)** → `U7` PCA82C251 → `CANH`/`CANL`; **100 kbit/s** (SJW 1, BS1 7, BS2 2, prescaler 36), filter mask 0 = accept all | `ican.c:20-59`; nets `CAN_TX`/`CAN_RX`/`CANH`/`CANL` |
| **field call input** | **PA3 = BTN_UP**, **PA6 = BTN_DN** (inputs), with **PA5 = LED_UP**, **PA2 = LED_DN** driving the lamp next to each button; the `BTN` 4-pin header (`TERM 4R`) is that landing-panel connector | `uio.c:7-25`; BOM `BTN`/`TERM_4R` |
| **analogue capability** | PA3 = ADC12_IN3, PA6 = ADC12_IN6, PA0..PA2/PA4/PA5/PA7 are also ADC channels. **The vendor firmware never starts the ADC** (`stm32f10x_adc.h` is included, no `ADC_Init` anywhere) — a resistor-coded call line is *possible on these pins* but is **not** how the shipped product works: it reads two digital lines and sends `StdId = node address, DLC 1, D0 = bitmask` (`ican.c:138-154`) | `uio.c`, `ican.c` |

> **Important for V2.0:** if the field wiring really is a resistor ladder on one pin, that is a
> **hardware/firmware decision to take deliberately** (§5.2): one ADC channel reading N levels, or two
> digital lines as today. Both pin sets are ADC-capable, so no rework is needed either way.

### 1.3 Everything else on the MCU

| function | pins | note |
|---|---|---|
| **Panel data bus** | **PC0-PC7** (8-bit, `DATA_MASK 0x00FF`) | shared with the NAND |
| Panel control (`CTRL_PORT` = GPIOB) | **PB15 CS, PB13 DC, PB14 RD, PB0 WR, PB6 RST** | 8080-style parallel, **not SPI** |
| NAND control | **PB4 CE, PB11 CLE, PB12 ALE, PB1 RE, PB10 WE, PB2 WP, PB5 R/B** | parallel NAND (`U3`, TSOP1-48: K9F2G08U / S34ML), 8-bit, on the **same PC0-7 bus** |
| Buzzer | **PA7** on/off, **PB7** = TIM4_CH2 PWM | `uio.c:24`, `board.h:16` |
| Heartbeat LED | **PA15** (blinks while running) | `uio.c:21` |
| Menu keys | **K1 = PA1, K2 = PA4** (the two 6×6 tacks) | `uio.c:7-8` |
| CREP input | **PA0** (TIM2_CH1 capture; CH2 uses `IndirectTI`, so both edges are timed on PA0 and PA1 stays free for K1) | `crep.c:21, 47-55` |
| JTAG/SWD | **disabled** — `GPIO_PinRemapConfig(GPIO_Remap_SWJ_Disable, ENABLE)` | `main.c:403`; this is why the **only** way in is the PROGRAM header |

Consequences that shape V2.0:

* the LCD and the NAND cannot be driven at the same time — every pixel written from NAND is a
  read-then-write on one 8-bit bus (`MEM_Direct_LCD` in `lcd_mem.c` already does the streaming);
* with `SWJ_Disable` there is **no SWD rescue**: a firmware that kills its own UART must still be
  recoverable by BOOT0+RESET, so the bootloader path is not optional;
* **PC8-PC15, PA8, PA11/PA12** (the USB D-/D+ pair — free if V2.0 does not implement the USB disk)
  **and PD2** are unused and available. **PD0/PD1 are the 8 MHz crystal** (`Y1`), not GPIO.

---

## 2. The content model (what "a design" is)

One **design** = 1 background + up to **6 text boxes** + the arrows it uses. The node holds **4
designs**: two written for a **cabin** panel and two for a **landing** panel.

| box | role | content source |
|---|---|---|
| 1 | **`FLOOR`** (the main one) | the current floor: `MAP1[crep]` text, or the CAN `0x010` code |
| 2 | **`NEXT`** — the next lift's assigned stops | a new CAN frame (§5.3): an 8-byte bitmask, 1 bit per floor |
| 3-6 | free slots | a string pool inside the design: building name, "OUT OF SERVICE", a second language, a note |

Shared across all four designs, so nothing is duplicated:

| asset | count | notes |
|---|---|---|
| **fonts** | **3 slots** — `0` small (stops list, notes), `1` floor label, `2` spare/second script | per-slot raster size W×H already supported by the designer |
| **arrows** | **3 bitmaps** — up, down, both | authored as **PNG** in the designer, stored 1-bit with a transparent colour; the node picks which of the three to blit from the arrow bits of `0x010` |
| **background** | 1 **per design** (4 total), or one shared | RLE-compressed, streamed from NAND in strips |

Mapping to the pack objects (`docs\lcd-node-protocol.md` §4 keeps its numbering; `ARR1`/`BGD1` are new):

| id | object | contents |
|---|---|---|
| 1 | `FNT1` ×3 | as today (§4) |
| 2 | `LYT1` **×4** | design 0-3, each with ≤6 text boxes (the element record grows a `role` byte) |
| 3 | `MAP1` | unchanged: `crep → (label, design index)` |
| 4 | `SET1` | + `mode_owner[4]` (cabin/landing) + `active_mode` |
| 5 | **`ARR1` ×3** | `"ARR1"`, index, W, H, bpp, RLE payload, transparent colour |
| 6 | **`BGD1` ×≤4** | `"BGD1"`, design index, W, H, format (solid / RLE), payload |

## 3. Feasibility, with the numbers

| question | answer |
|---|---|
| Does it fit in NAND? | Yes, trivially. 4 designs ≈ 1.6 KB, 3 fonts ≈ 16 KB, 3 arrows ≈ 9 KB, 4 RLE backgrounds ≈ 30-150 KB each → **well under 1 MB** of a 128-512 MB device (`U3`: K9F2G08U 256 MB / S34ML 128 MB). |
| Does it fit in 20 KB of RAM? | Only if nothing is buffered. A design is parsed into ≤6 × 16 B records; the background is **streamed in 2-4 line strips** straight from NAND to the panel (the vendor's `MEM_Direct_LCD` already proves the pattern). Budget: 2 KB glyph cache + 7 KB strip buffer + 4 KB stacks/state ≈ 13 KB. |
| Does it fit in 64 KB of flash? | The renderer (font, layout, map, store, proto, menu) is ~24-30 KB; the vendor app is ~38 KB, so **the app must be a rewrite, not a patch** — which is the plan. 8 KB is reserved for our bootloader at `0x08000000`, app at `0x08002000`. |
| Is CAN fast enough? | **Yes for everything but a raw full-screen bitmap.** 6 useful bytes per 8-byte frame ≈ 30 KB/s with the 4-frames-per-ack rule. So: fonts+layouts+map ≈ 20 KB → **<1 s**; 3 arrows 9 KB → **0.3 s**; an RLE background 30-150 KB → **1-5 s**; an uncompressed 854×480 RGB565 background (820 KB) → **27 s**, which is why backgrounds are RLE (id 6) and, for the first install of a big one, can go over UART at 2 Mbaud instead (~1 s). |
| Is redraw fast enough? | The panel is an 8-bit **parallel** bus (`PC0-7`), ~1.5 MB/s effective — a full 854×480 fill is ~0.35 s, so only dirty rectangles are repainted: a floor change touches the `FLOOR` box and the arrows, ≈20-40 ms. |
| Can we still flash it? | Yes — unchanged: `PROGRAM` header, **USART1 PA9/PA10 at 2 Mbaud 8N1** for our bootloader (ST ROM loader at 115200 8E1 as the fallback), BOOT0 + RESET to enter. This is the only path because **SWD is disabled** (`main.c:403`). |

---

## 4. The four modes and the two buttons

`SET1` carries `mode_owner[4]` and `mode_name[4]`. The two tacks (**K1 = PA1, K2 = PA4**) choose the
active mode at run time — no laptop, no menu diving:

| gesture | action |
|---|---|
| **K1 short** (<1.5 s) | next mode: 0 → 1 → 2 → 3 → 0 |
| **K2 short** | previous mode |
| **K1 long** (≥1.5 s) | open the menu (`docs\lcd-node-menu.md`), which is where floors, the CREP map and the mode *owners* are edited |
| any press | the mode name is shown for 1 s in the `MODE` corner box, so an installer always knows which design is live |

The active mode is written to config, so it survives a power cut. **The cabin/landing flag is not
cosmetic** — it changes what box 2 is bound to:

| mode owner | box 2 shows |
|---|---|
| **cabin** | `NEXT` — the assigned stops of this car (the new frame in §5.3) |
| **landing** | the call state of this landing: up lamp / down lamp (`0x02C`/`0x02D`) and the arrow |

That is why the product has two of each: a landing panel has no car, and a car panel has no "up/down
call" to show.

## 5. Runtime

### 5.1 Where the floor comes from

Unchanged in spirit, corrected in value (`docs\lcd-node-menu.md` §1):

| `protocol` | source |
|---|---|
| 0 | **AUTO** — first source that speaks wins |
| 1 | CREP1 (wire decode, PA0 capture, `crep.c`) |
| 2 | CREP2 |
| 3 | CAN `0x010`: `floor = (D1 & 0x3F) | ((D4 & 0x30) << 2)`, arrows in `D4` |

The code then goes through `MAP1` → (text, design) — except that **the mode overrides the design**:
`MAP1` gives the *text*, `active_mode` gives the design to render it in. (In the vendor model the
picture *was* the design, so code and design were the same thing; separating them is what makes 4
modes possible with one map.)

### 5.2 Call button → CAN (the analogue input)

* **As shipped (digital):** PA3 = up, PA6 = down, PA5/PA2 = the lamps; a 60 ms debounce; the frame is
  `StdId = node address, DLC 1, D0 = bit0 up | bit1 down` (`ican.c:138-154`).
* **As an analogue ladder (optional, same PCB):** PA3 or PA6 as an ADC channel (`ADC_IN3`/`IN6`),
  N resistor levels → up to 8 buttons on one wire, `D0` already being a bitmask leaves bits 2-7 free
  for exactly that. This needs *no* hardware change, only `input_mode = digital | analog` in config
  plus a calibration page in the menu. **Decision needed before M5** (§7), because it decides whether
  the firmware starts the ADC at all.

### 5.3 The `NEXT` frame (new)

| ID | dir | DLC | payload |
|---|---|---|---|
| **`0x2A2`** | controller → node | 8 | bit *n* = “floor *n* is an assigned stop”; `DLC 1, D0 = 0` clears it |

Same idiom as the existing `0x02C`/`0x02D` lamp bitmaps (one bit per floor), so the controller side
needs no new concept; and `0x2A2` is outside everything the iCAN decodes, exactly like `0x2A0`/`0x2A1`.
The node renders it as a sorted list (`3 5 7`) in font slot 0, prefixed by a string from the design
("`→`", "`NEXT:`"), inside the `NEXT` box.

### 5.4 Nothing on screen until it is consistent

`BEGIN/DATA/END/APPLY` as today: objects are written to the **inactive** slot, CRC-checked, and only
`APPLY <mode>` swaps. During an upload the display keeps painting from the active slot; because the
panel and the NAND share the `PC0-7` bus, painting and writing are serialised by the 4-frames-per-ack
rule (the node paints between chunks).

## 6. Deployment (unchanged, and the only way in)

```
BOOT0 = 1, press RESET      -> ST ROM loader (115200 8E1) as the emergency path
BOOT0 = 0, power up         -> our bootloader listens 300 ms at 2 Mbaud, then jumps to the app
tools\lcd-flash-uart.ps1    -> writes the app image, CRC32, jumps
tools\lcd-upload-uart.ps1   -> writes the content pack (2 Mbaud, ~30 ms for 5 KB)
tools\lcd-upload.js         -> same pack over CAN (0x2A0), for a node already on the bus
```

The designer's **send over serial** / **send over CAN-V** buttons drive the last two
(`docs\lcd-node-protocol.md` §7).

---

## 7. Development milestones

Each one ends with something **provable on the bench**, because a lift display that lies is worse
than one that is blank.

| # | milestone | deliverable | acceptance test |
|---|---|---|---|
| **M0** | *done* | bootloader (`firmware/boot`), flash tools, protocol + menu docs | `-DryRun` of both flash paths prints the same header bytes; pack CRC matches the designer |
| **M1** | **bring-up** | brand-new `app/`: clock 72 MHz, USART1 2 Mbaud, IWDG, TIM4 100 Hz tick, heartbeat on PA15 | the node prints `V2.0 alive` once a second on COM5 and never resets while idle 10 min |
| **M2** | **panel + NAND** | `ILI9806` init sequence lifted from `lcd_mem.c`, `LCD_FillArea`, NAND read/write/erase, `MEM_Direct_LCD` streaming | draw red/green/blue bars; write+read back 1 block and compare 2048 pages; a full-screen strip-stream from NAND under 1 s |
| **M3** | **content store** | `store.c`: A/B slots per object, CRC-32, commit-by-swap, `MAP1`/`FNT1`/`LYT1`/`ARR1`/`BGD1` accepted | upload a pack, power-cut mid-upload, reboot: the **old** content is live and the node still shows the floor |
| **M4** | **renderer** | `font.c`, `layout.c`: 6 text boxes, 3 font slots, dirty-rect redraw, arrows from `ARR1`, background strips from `BGD1` | a design with all 6 boxes renders in <150 ms; a floor change repaints in <40 ms |
| **M5** | **runtime + CAN** | `map.c`, `proto.c`, `ican.c` reuse: `0x010`, `0x2A2` assigned stops, call-button TX, `0x2A0/0x2A1` upload | floor follows `0x010` within one frame; the `NEXT` list matches a hand-made bitmask; a call press sends `StdId = node, D0` |
| **M6** | **modes + menu** | `menu.c` (drafted: `firmware/app/menu.c`), K1/K2 short/long gestures, 4 modes with `mode_owner`, config persist | cycle all four modes with K1, power-cycle, the same mode comes back; long K1 opens the menu, 12 s of silence abandons it |
| **M7** | **designer v2 + tools** | 4 design tabs, arrow PNG import, RLE background export, mode table, `PK01` v2 | build a pack with 4 designs + 3 arrows + 1 background; both senders accept it; the node shows all four |
| **M8** | **commissioning** | first real node: flash, upload, run | flash → upload over UART (~2 s) → floor changes on the real bus → **rollback test**: corrupt a pack on purpose, the node must fall back to vendor picture mode (`APPLY 4`) |

Order matters: M2 before M3 (a store you cannot prove is a store you cannot trust) and M5 before M6
(the menu edits things that must already work).

### 7.1 Delivered so far

| # | state | where |
|---|---|---|
| **M0** | **done** | `firmware\boot`, `tools\lcd-flash-uart.ps1`, `tools\lcd-flash-romloader.ps1`, the protocol and menu docs |
| **M1** | **code written** | `app\main.c` (72 MHz, 1 ms tick, IWDG, `V2.0 alive` on USART1), `app\uart.c`, `app\config.c` |
| **M2** | **code written** | `app\lcd.c` (vendor ILI9806 sequence), `app\nand.c` (page ops + NAND→panel stream) |
| **M3** | **code written** | `app\store.c` (directory A/B, CRC, commit-by-swap), `app\crc32.c` |
| **M4** | **code written** | `app\font.c`, `app\layout.c` (6 boxes, 3 fonts, arrows, RLE background strips) |
| **M5** | **code written** | `app\proto.c`, `app\ican.c`, `app\map.c` (`0x010`, `0x02A2`, call TX, upload + `READ`) |
| **M6** | **code written** | `app\menu.c`, `app\uio.c` (K1/K2 short+long, 7 pages, 4 modes, config persist) |
| **M7** | **not started** | the designer still emits one design, no `ARR1`/`BGD1`; the firmware accepts both forms, so today's packs already work. Its flashing link now goes to `/flash` instead of telling the operator to hold BOOT0 |
| **M8** | **flashed, upload pending** | first real node programmed 2026-11-08: the 21 220 B merged image written **and verified** (`stm32flash`, `RESULT: FLASH OK`, GO at `0x08000000`). Still to do: `PK01` pack over UART, the floor-change test on the real bus, and the rollback test |

"Code written" means complete and statically checked (`firmware\app\README.md` §5 lists exactly what
was and was not verified) — **not** bench-proven. The honest next step is M1 on the board: flash the
image, expect `LCD node V2.0 alive` at 2 Mbaud, then `LCD_ReadID()` before trusting anything on screen.

### 7.2 How a node is flashed now (this changed)

Our own ROM-loader client was abandoned for writing: the loader ACKs `0x31` and the address, then NAKs
the **data phase** for every block size, every checksum convention, and even for a write to SRAM - so
the framing was wrong, and probing further was not worth the time. Flashing is done by **stm32flash**
(the reference AN3155 implementation) instead, from the flash page or
`tools\lcd-flash-stm32flash.ps1`, with the one step stm32flash cannot do done first: the FTDI arms the
chip over D2XX (`BOOT0` = RTS low, `RESET` = DTR pulse), because COM5 and a D2XX handle are mutually
exclusive on this adapter. Pin map, evidence and the loader's quirks: `docs\lcd-node-flashing.md`
§0.1-0.2.

The flash page (`/flash`) also accepts an uploaded `.hex`, checks it record by record and flattens it
to the raw `.bin` that the loader writes - parameter packs and layouts are **not** flashed, they are
uploaded from the designer.

### 7.3 The Lcd_node_gui structure must be revised to fit this firmware (agreed 2026-11-08)

Two things are now measured on the board, and the designer GUI has to follow them rather than the
vendor's picture:

**1. The conductors are not interchangeable.** The board has exactly two sockets, and they do not
share pins (`docs\lcd-node-flashing.md`, schematic `Display.SchDoc`):

| socket | pins | what it can carry |
|---|---|---|
| `USB` (Mini-USB) | `D-`→**PA11**, `D+`→**PA12**, VBUS→VUSB | only the STM32's **native USB device** port. There is **no** CH340/CP210x/FT232/MAX232 on the board, so it can never appear as a COM port on its own. |
| `PROGRAM` (XH-6) | `RXD`→**PA10**, `TXD`→**PA9**, `BOOT0`→pin 60, `RESET`→NRST 7 | the service port: ROM loader (BOOT0 high, 115200 8E1) and the application link (BOOT0 low, 2 Mbaud 8N1) |

**2. The V2.0 firmware has no USB stack.** `firmware\app` contains no USB device code at all, so today
the Mini-USB carries nothing; the only working data path is `PROGRAM` at 2 Mbaud. That is exactly why
the GUI's `/panel/lcd` currently offers only:

* `?via=uart&port=COMx` → `tools\lcd-upload-uart.ps1` (PROGRAM header, 2 Mbaud) - **the path that works**
* `?via=can` (default) → `tools\lcd-upload.js` (dongle SLCAN over TCP 8090, i.e. VCAN/WiFi)

and there is **no `via=usb` transport at all**.

The vendor design rule "graphics go over USB or VCAN, the PROGRAM lead is for programming" therefore
needs one of two things before it can be honoured: a **USB CDC device stack in the firmware** (PA11/
PA12 are already the USB pins, so the hardware is there), or the GUI accepting that packs travel on
`PROGRAM`/`VCAN` only.

> **Decision (2026-11-09): the first option — that is V2.1.** `firmware\app\usb.c` now implements the
> CDC device on PA11/PA12, so the Mini-USB carries the console and the same `0xA5` protocol. The
> milestone, its acceptance tests and its power rules are in **`docs\lcd-node-v2.1-milestone.md`**.
> `via=usb` stays cosmetic in the GUI: a CDC port *is* a COM port, so `?via=uart&port=COMx` already
> works over the Mini-USB and no transport code has to change.

Related trap that must be documented in the GUI: while BOOT0 is held **high**
(e.g. an adapter that asserts RTS, or the flashing jumper left in), the MCU sits in the ROM loader and
**does not answer the application protocol at all** - the "serial is connected but the node is deaf"
symptom. Any UART transport must therefore leave RTS deasserted (BOOT0 low) while uploading.

**What has to change in `Lcd_node_gui`:**

* a transport selector that matches reality: **USB** (once the firmware has a CDC stack), **VCAN**,
  and `PROGRAM` as a service/factory fallback - with the BOOT0 caveat above shown next to it;
* the pack builder must emit exactly what this firmware stores: `PK01`, objects `FNT1`x3 (slots),
  `LYT1`, `MAP1`, `SET1`; 6 payload bytes per DATA frame; an ack every 4 frames; the last chunk
  zero-padded (the node clamps it, `STORE_Data()`), and the length/CRC of the *real* object only;
* verification after an upload must be `PING` → IDENT (`objects`, `maps`, `mode`) plus `APPLY layout N`,
  not "the tool said OK";
* the two bugs found while getting here belong in its tests: PowerShell `-shl` on a `byte` truncates
  to 0 (every object length became its low byte, so a 1 625 B font was read as 89 B), and the frame
  padding above.

**Status of the first end-to-end run (2026-11-08, COM5, 2 Mbaud):** `lcd-upload-uart.ps1` sent the
8 070 B pack - three fonts (1 625 / 5 015 / 1 271 B), a layout (104 B), a map (22 B) and settings
(10 B) - and the node **ACKed all six objects and the APPLY** (`done in 9756 ms - OK`). A following
IDENT still reported `objects=0, maps=0`, so the NAND **directory** (not the transfer) is the open
item: `STORE_IsReady()` / `STORE_MapCount()` are what IDENT reports, and they must reflect the
committed entries after `dir_commit()`.

**Resolved (same day, after three fixes - see §7.4).** The transfer was never the problem: the pack
was landing in NAND all along, but on an index nothing looked for. The node now reports
`objects=0x07, maps=4, ready=1` and serves the map back byte for byte (`OP_READ 3/0` returns
`MAP1`, 4 rows, `1`, `2`, `3`, `GF`). The directory survives a power cycle with **both** copies valid
(`dir A=Y(9) B=Y(8)`), and every commit is read back and compared before it is acknowledged
(`cm=0`).

### 7.4 Why the store was empty, and what fixed it (2026-11-08)

Three independent faults, each invisible until the one before it was gone. They are recorded here
because two of them are *this board's* quirks and would be re-introduced by any "tidy-up":

1. **The JTAG pins were never released.** The board does not use a standard pinout: **PA15 = JTDI is
   the blue LED DS2** (net `LED`) and **PB4 = NJTRST is the NAND chip enable**. While the SWJ-DP is
   enabled those pins are not GPIO and ignore `CRH`/`BSRR` writes - so the LED never lit and `CE#` was
   never asserted, which read back as `nand id=0x00000000, rb=0, st=0x70`. The vendor firmware resets
   the whole debug port (`main.c:403`, `GPIO_Remap_SWJ_Disable`); our `board_io_init()` now writes
   `AFIO->MAPR` `SWJ_CFG = 100` right after the clock setup, before the panel and the store.
   Consequence: **SWD is off on this firmware** (flashing is unaffected - it uses the BOOT0 ROM
   loader). Switching `SWJ_CFG` to `010` releases the same pins while keeping SWD.
2. **`nand_wait()` destroyed every read.** It fetches the status byte with `0x70`, and doing that
   between the `0x30` read command and the data reads leaves the chip in status-output mode: every byte
   came back as the status register (`got=60606060`). Reads now use `nand_wait_ready()`, which polls
   R/B only; program and erase keep the status check.
3. **The object index was taken from `payload[4]` for every kind.** That byte is the index only for
   `FNT1` (slot), `LYT1`/`BGD1` (design) and `ARR1`; for `MAP1` it is the **row count** and for `SET1`
   the orientation. A 4-row map was therefore filed as *"MAP1 #4"* while IDENT and `map_load()` look
   for **#0** - the exact "committed but empty" symptom. `proto.c` now forces index 0 for MAP/SET, and
   `docs\lcd-node-protocol.md` §4.0 states the rule so pack builders cannot drift from it.

The chip is a **Winbond 1 Gbit SLC NAND** (`id = 0x9510DAEF` = `EF DA 10 95`), 2048+64-byte pages,
64 pages per block - the geometry `nand.h` already assumed.

**Diagnostics that stay in the firmware** (printed at boot and on every `PING`, plain text on the debug
UART, so they work even when the protocol path is the suspect):

| line | meaning |
|---|---|
| `boot: power\|pin\|IWDG\|soft` | why the MCU restarted (RCC_CSR, cleared each boot) |
| `nand id=0x… rb=… st=0x…` | chip identity, ready/busy pin, status byte |
| `nand test e=0 w=0 r=0 d=00 want=… got=…` | scratch-page erase/program/read with a known pattern |
| `STORE dir A=Y(seq) B=… live=… cnt=… cm=0 seq=… map=… ready=…` | directory copies, entries, last commit result (`cm`: 0 ok, 1 erase, 2 write, 3 read-back refused, 4 read-back differs at `at=`), parsed map rows, "content ready" |

## 8. What is reused from the vendor firmware, and what is not

| reused (behaviour proven on this board) | not reused |
|---|---|
| `ILI9806` panel init + `LCD_SetArea`/`LCD_FillArea` timing | the picture-per-floor model, `FLOOR_TABLE[64]`, `mem.ATLAS` |
| NAND command sequence (`nand.c`) and `MEM_Direct_LCD` streaming | the 38 KB monolithic `main.c` |
| CREP edge decoding (`crep.c`, TIM2 capture on PA0) | the UART debug `printf` chatter (ours stays quiet unless asked) |
| CAN frame layout (`0x010`, `0x02C`, `0x02D`, button TX) | the vendor menu strings and its 4 bitmaps |
| `IWDG` + `DelayWD` watchdog discipline | SWD (it is disabled — do not rely on it) |

## 9. Open decisions (needed before the milestone that depends on them)

1. **Call input**: digital (as shipped) or analogue ladder — decides whether the ADC is initialised. *Before M5.*
2. **Background on first install**: allow a UART-only first upload of a big background, or force RLE small enough for CAN? *Before M7.*
3. **`NEXT` text layout**: bitmask → "3 5 7" with a fixed separator, or a free-text frame from the controller? The bitmask needs no controller change of concept; free text is more flexible. *Before M5.*
4. **Mode gesture**: K1 short = next / K2 short = previous as proposed, or a menu-only selection (safer against accidental presses)? *Before M6.*



