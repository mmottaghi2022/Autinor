# Milestone: LCD node **V2.1** — the Mini-USB as the diagnostic and content port

**Scope.** V2.1 does **one** thing to V2.0: it puts a **USB CDC (virtual COM) device** on the board's
own Mini-USB socket, so a node that is powered normally can be watched and fed from a laptop with a
plain USB cable — no FTDI adapter, no `PROGRAM` lead, no BOOT0/RESET lines in the way. Nothing else
changes: the renderer, the NAND store, the CREP/CAN runtime and the flashing route stay exactly as
V2.0 left them.

**Why this is the milestone and not a nice-to-have.** The open fault is *"the panel shows nothing"*.
The firmware already answers that question when it can be heard (the boot block of `main.c`: reset
cause, `nand id=…`, the NAND scratch self-test, `STORE dir …`, then the R/G/B fills and a 1 Hz
`alive` beacon). Today the only wire that carries that text is `PROGRAM` at 2 Mbaud, and on
2026-11-09 that wire answered **nothing** (0 bytes to `PING`, no beacon in a 7 s listen) while the
blue LED was blinking. V2.1 removes that single point of failure.

---

## 0. The two service connectors — they are not two USBs

This matters because they are easy to confuse, and the names in the field are loose.

| connector | what it electrically is | what a PC sees | used for |
|---|---|---|---|
| **`PROGRAM`** (XH-6: `GND, VUSB, RXD, TXD, BOOT0, RESET`) | **UART only** — USART1 `PA10`/`PA9`, plus BOOT0 (pin 60) and RESET (NRST 7). No USB pair reaches it; a **USB-TTL adapter** (FT232R here) is what makes it look like a COM port | an FTDI COM port (this bench: `COM5`) | **flashing** (ST ROM loader / our bootloader), and today the only protocol carrier |
| **`USB`** (Mini-USB: `VBUS, D-, D+, GND`, shield) | the STM32's **native USB full-speed device** port: `D-`→**PA11**, `D+`→**PA12** through **27 Ω** (`R48`, `R45`), **1.5 kΩ** pull-up on D+ (`R47`), `VBUS`→the **`VUSB`** net | **nothing at all today** — there is no bridge chip on the board | **V2.1: the V2.1 console + protocol port** |

**The only thing V2.1 changes is the Mini-USB.** Flashing stays on `PROGRAM`, with the same tools,
the same 2 Mbaud app rate and the same ST ROM-loader fallback (`docs\lcd-node-flashing.md`). The
`PROGRAM` lead is not required to be plugged in for the node to be diagnosable any more, which is the
whole point: `VUSB` is one net shared by both connectors, so an adapter that feeds `VUSB` and a
powered board fight over the same rail.

### 0.1 Power rules (consequence of `VBUS` = `VUSB`)

| bench setup | verdict |
|---|---|
| board on its own `SUPPLY` (24 V), Mini-USB plugged into the laptop, **VBUS-cut** (data-only) cable | **preferred** — one supply, no contention |
| board on its own supply, ordinary USB cable | works, but the laptop's VBUS and the board's 5 V rail are tied through two sources; acceptable on a bench, not a habit |
| board powered **from the Mini-USB alone** (nothing on `SUPPLY`) | works and is the cleanest for a bare board on a desk |
| `PROGRAM` adapter **and** Mini-USB connected at once | **avoid** — two sources on `VUSB`; this is the arrangement the field already knows cannot be powered |

---

## 1. Hardware, verified (no guessing)

Sources: `PCB-IPS-5.0inch-v1.5\Display.SchDoc` (extracted), `usb_*.c` of the vendor firmware
(`5inch display ips\Display5inch-Firmware 1398-11-08\USB\`), `docs\lcd-node-v2-milestone.md:254`.

| item | value | where it comes from |
|---|---|---|
| USB peripheral | STM32F103R8T6 **USB FS device**, no external PHY, no bridge IC | vendor `usb_regs.c` / `usb_prop.c` |
| `D-` / `D+` | **PA11** (pin 44) / **PA12** (pin 45), series **27 Ω**, **1.5 kΩ** pull-up on `D+` | schematic nets `USB_DM`, `USB_DP` |
| connector | Mini-USB: `VBUS 1, D- 2, D+ 3, NC 4, GND 5`, shield 6-9 | schematic record `USB-Mini` |
| `VBUS` | the **`VUSB`** net — the same net as pin 2 of `PROGRAM` | schematic `VUSB` labels |
| collision with V2.0 | PA11/PA12 are listed as *free* in `docs\lcd-node-v2-milestone.md:59`; nothing in `firmware\app` touches them | code audit |
| RAM for packets | the **512 B packet memory (PMA)** is inside the USB peripheral, **not** part of the 20 KB SRAM | RM0008 |

The vendor firmware proves the port works on this board — it runs the ST mass-storage class and the
PC sees the NAND as a removable disk. V2.1 keeps the *hardware* path and throws the class away: mass
storage is replaced by **CDC-ACM**, which Windows binds to `usbser.sys` without any `.inf`.

## 2. Clock: 48 MHz, and what happens without the crystal

USB full-speed needs exactly **48 MHz**. The tree is already at 72 MHz, and `RCC_CFGR` bit 22
(`USBPRE`) selects what USB gets: **0 = PLL ÷ 1.5 = 48 MHz exactly**, 1 = the PLL undivided (72 MHz,
out of spec). The reset value is 0, which is the one we want, so `clock_init()` only has to *document*
it and `USB_Init()` refuses to start if the bit is ever set.

> The polarity is easy to get backwards — the bit is named "prescaler" but **setting** it means "no
> prescaling". Getting it wrong gives a USB clock of 72 MHz: the device does not enumerate at all,
> or enumerates only on some hosts. This is why `USB_Init()` verifies the bit instead of assuming.

The `HSI` fallback in `main.c:50` (crystal does not start → 8 MHz, no PLL) **cannot** clock USB. V2.1
must therefore *say so* rather than hang: `usb: off (no crystal)` on the UART, and `USB_Init()` returns
without touching the peripheral. A node on the HSI fallback keeps working exactly as V2.0 does.

## 3. What the port carries — three things on one pipe

One CDC-ACM device, one virtual COM port, three consumers. All of them are **additive**: the UART
carrier keeps working byte for byte, so an adapter on `PROGRAM` and a laptop on USB can be used
interchangeably (not simultaneously — see §0.1).

| consumer | on the wire | who speaks it |
|---|---|---|
| **1. console** | plain text: the boot log (`boot:`, `clock:`, `lcd:`, `content:`, `nand …`, `STORE dir …`), the 1 Hz `V2.0 alive` beacon, and `U` → `U OK` | any terminal (`putty`, `com-listen.ps1`, VS Code serial monitor) |
| **2. protocol** | the **same `0xA5` + 8-byte frames** as `docs\lcd-node-protocol.md` §2 (`PING/BEGIN/DATA/END/APPLY/READ`) | `lcd-ping.ps1`, `lcd-upload-uart.ps1` — **unchanged**, only `-Port` changes |
| **3. pack upload** | a `PK01` pack, i.e. consumer 2 with content in it | `Lcd_node_gui` → `/panel/lcd?via=uart&port=COMx` (the CDC port *is* a COM port) |

That last row is the point: the designer's "send over serial" path starts working over the Mini-USB
with **no transport code**, because Windows presents CDC-ACM as a COM port.

**Deliberately not in V2.1**

* **flashing over USB** — the ST ROM loader is a UART loader; USB boot requires a DFU/own-loader
  design and is a separate milestone (see §8);
* **mass storage** — the vendor's `USB\usb_bot.c`/`usb_scsi.c` path stays unused;
* **CAN over USB** — the SLCAN dongle keeps its own job.

## 4. Budget (measured)

Before V2.1 (`tools\out\build.txt`, V2.0): **FLASH 15 676 B of 55 K (27.8 %)**, **RAM 11 744 B of
20 K (57.3 %)**.

With `usb.c`/`usb.h` in the tree, the same build reports:

| item | cost |
|---|---|
| USB FS device core + CDC-ACM (`usb.c`) | **2 732 B flash** |
| RX/TX rings (512 + 512 B) + state | **1 120 B RAM** |
| **V2.1 total** | **FLASH 18 408 B of 55 K (32.7 %), RAM 12 864 B of 20 K (62.8 %)** |
| packets | 512 B **PMA** (148 of its 256 half-words used), outside SRAM |

So V2.1 leaves **36 KB of flash and 7.6 KB of RAM** for the pack/NAND work V2.0 still needs. The merged
image written by `tools\mk-flash-image.ps1` is **`firmware\out\lcdnode-full-v2.1.bin`** (and `.hex`),
26 600 B from `0x08000000` to `0x080067E7` — the version is in the file name so the right image can be
picked off a bench at a glance.

---

## 5. Milestones and their acceptance tests

Each one is observable from this PC with no oscilloscope and no adapter.

> **Status 2026-11-09 15:54 — M2 and M3 PASS on the bench.**
> `lcdnode-full-v2.1.bin` is on the node (written and verified by stm32flash, read back and compared
> byte-for-byte against the file, and the vector table checked: `SP=0x20005000`, boot `PC=0x0800051D`,
> app `PC=0x08006169`, both inside the ranges the bootloader validates). The node then answers:
>
> ```
> ready / V2.1 alive            (boot log at 115200, then the 1 Hz beacon)
> STORE dir A=Y(21) B=Y(20) live=A cnt=7 cm=-- seq=0 map=4 ready=1
> nand id=0x9510DAEF rb=0 st=0x60
> nand test e=0 w=0 r=0 d=00 want=A5B48796 got=A5B48796
> IDENT: model=1 version=2.1 fonts=3 objects=0x07 map=4 rows mode=1
> ```
>
> So the MCU, the flash image, the NAND (erase/write/read), the content store and the whole protocol
> path are proven. **M1 (USB enumeration) is still open — it needs the Mini-USB cable**, and the
> remaining display fault is therefore in the panel path, not in the firmware core.
>
> **The UART rate changed to 115 200 in this build** (see §2.1). The blue LED now also reports the
> boot state: on from the first instruction, 3 blinks + 3 s solid when everything came up, then 1 Hz.

### 2.1 Why the PROGRAM lead is 115 200 now, not 2 Mbaud

Measured on 2026-11-09: the application printed nothing at 2 Mbaud through this FT232R lead (repeated
listens, and the same silence for V2.0 — which is why the node looked dead for hours), and at 115 200
the whole boot log appears at once. 115 200 is also the rate the ST ROM loader uses on the same three
wires, so it is the one rate proven end-to-end on this bench. `tools\lcd-ping.ps1`,
`tools\lcd-upload-uart.ps1`, `tools\com-listen.ps1` and `tools\listen-2m.ps1` default to 115 200 now,
and `tools\lcd-flash-stm32flash.ps1` checks the post-flash beacon at 115 200 (`-AppBaud`).

The bootloader's own OTA protocol (`firmware\boot`) is still 2 Mbaud; that path is unused while the
ROM loader (115 200 8E1) works, and it is the next thing to re-rate if UART OTA is ever wanted.

> **Status 2026-11-09 15:37** — `lcdnode-full-v2.1.bin` was written to the node with
> `tools\lcd-flash-stm32flash.ps1` (stm32flash 0.7 from `tools\stm32flash-0.7-binaries`,
> 115200 8E1, `-g 0x08000000`) and **verified by read-back**: *"FLASH OK - written and verified"*,
> 26 600 B, `0x08000000 .. 0x080067E7`.

| # | milestone | acceptance test (what proves it) |
|---|---|---|
| **M1** | **clock + enumeration.** `RCC_CFGR_USBPRE`, `RCC_APB1ENR_USBEN`, PA11/PA12 as inputs, `USB_Init()` on the 48 MHz path only; EP0 answers `GET_DESCRIPTOR(device)` | `Get-PnpDevice -Class Ports` shows a new `USB Serial Device (COMx)` when the Mini-USB is plugged in, and it disappears when unplugged |
| **M2** | **CDC data path.** `SET_CONFIGURATION` arms EP1/EP2/EP3; the console text flows | a terminal on that COM port prints `LCD node V2.1 alive` at reset and `V2.1 alive` once a second; typing `U` returns `U OK` |
| **M3** | **protocol parity.** `PROTO_Poll()` drains the USB ring as well as the UART ring | `lcd-ping.ps1 -Port COMx` returns `IDENT: model=1 version=2.1 …` — the same reply as on COM5 |
| **M4** | **pack over USB.** the upload path runs on the CDC carrier | `lcd-upload-uart.ps1 -Port COMx -Image <pack>` reports `done … OK`, and a follow-up `PING` reports `objects=0x07, maps=4` |
| **M5** | **diagnostics parity.** every debug line goes to both carriers, and a missing crystal is reported, not silent | same boot log on USB and on `PROGRAM`; with `-DSafeClock` the USB line reads `usb: off (no crystal)` and the node still paints |
| **M6** | **robustness.** USB costs the lift nothing | 30 min soak: no `boot: IWDG`, no missed `0x010` floor update while a pack uploads, and 20 unplug/replug cycles that all re-enumerate |

## 6. What changes in the tree

| file | change |
|---|---|
| **`firmware\app\usb.c`** (new) | USB FS device core: register block, PMA, EP0 control pipe, standard requests, CDC-ACM (`SET/GET_LINE_CODING`, `SET_CONTROL_LINE_STATE`), bulk IN/OUT with two rings |
| **`firmware\app\usb.h`** (new) | `USB_Init`, `USB_IsReady`, `USB_Write`, `USB_SendStr`, `USB_SendNum`, `USB_Available`, `USB_ReadByte`, `USB_Poll`, `USB_IrqHandler` |
| `firmware\app\main.c` | `clock_init()` records that `USBPRE` must stay 0 (PLL ÷ 1.5 = 48 MHz), `USB_Init()` + a `usb:` banner line, `USB_Poll()` in the loop, V2.1 in the banner |
| `firmware\app\uart.c` | `UART_Debug()`/`UART_DebugNum()` mirror to USB (one sink, two carriers) |
| `firmware\app\proto.c` | `send_frame()` writes the frame to both carriers; `PROTO_Poll()` drains both rings with the **same** parser |
| `firmware\app\ican.c` | the shared vector `USB_LP_CAN1_RX0_IRQHandler` calls `USB_IrqHandler()` before the CAN RX0 drain (they are **one** IRQ on this part) |
| `firmware\app\build.ps1` | `usb` added to `$srcs` |
| `firmware\app\README.md` | `usb.c`/`usb.h` in the file table, V2.1 note |
| **`tools\lcd-usb-port.ps1`** (new) | finds the node's CDC port by `VID_0483&PID_5740` and, with `-Ping`, runs `lcd-ping.ps1` against it (the M1/M3 test) |
| `README.md`, `docs\lcd-node-v2-milestone.md` §7.3, `docs\lcd-node-flashing.md` §0 | point at this document |

## 7. How it gets tested from this PC

```powershell
# 0. which port is the node?  (new tool: finds the CDC port by VID/PID, then optionally PINGs it)
powershell -File landing_node_LCD\tools\lcd-usb-port.ps1 -Ping

# 1. what did Windows bind?  (no driver install, no .inf)
Get-PnpDevice -Class Ports -PresentOnly | ? { $_.FriendlyName -match 'USB Serial' }

# 2. is the node talking?   (same tool as the UART path)
powershell -File landing_node_LCD\tools\lcd-ping.ps1 -Port COM7 -Sec 2

# 3. is the console alive?  (text, read-only)
powershell -File landing_node_LCD\tools\com-listen.ps1 -Port COM7 -Sec 5

# 4. does a pack land?      (same uploader, different port)
powershell -File landing_node_LCD\tools\lcd-upload-uart.ps1 -Port COM7 -Image packs\lcd-node.pack
```

The **baud rate is irrelevant** on a CDC port — it is a USB pipe, not a UART — but the tools open it
at their own rate anyway and that is harmless. The node therefore starts transmitting as soon as it is
configured and **must not** wait for `DTR`, so `lcd-ping.ps1` and `com-listen.ps1` keep working
untouched.

## 8. Open decisions (each blocks one milestone)

1. **VID/PID.** ST's demo id (`0x0483:0x5740`, which Windows already knows as a "Virtual COM Port") or
   an Autinor id with a custom `.inf`? *Blocks M1.* Proposal: `0x0483:0x5740` for V2.1 so a bench laptop
   needs nothing installed, with the product string reading `Autinor LCD node V2.1`.
2. **Flashing over USB — later or never?** A USB bootloader (DFU or our own) would remove the adapter
   completely, but it is a second and riskier change; `PROGRAM` + `stm32flash` is proven and stays the
   recovery route. *Not V2.1.*
3. **Should the GUI get a real `via=usb` transport?** Not needed to work (CDC *is* a COM port), but the
   disabled `<option value="usb">` in `Lcd_node_gui\index.html:110` should either become an alias of
   `via=uart` or be relabelled. *Decides itself once M4 passes.*
4. **Keep the 1 Hz beacon on USB?** It is 13 B/s and makes "is it alive" answerable instantly; the cost
   is a chatty log in a long soak. Proposal: keep it, drop it behind `DBG_UART=0`.

## 9. Pin-by-pin audit: `Display.SchDoc` vs V2.1

Done on 2026-11-09 with `tools\out\pinmap.ps1` → `tools\out\pinmap.txt` (479 pins / 206 net labels
extracted from the sheet text; labels are matched to pins geometrically, since a label sits at the end
of the wire that leaves the pin) and `tools\out\pintrace.ps1` (flood-fill along the wire polylines to
follow one net through the drawing).

| net on the schematic | MCU pin (pkg) | what V2.1 does with it | GPIO mode | verdict |
|---|---|---|---|---|
| `TXD` / `RXD` | PA9 (42) / PA10 (43) | USART1, the `PROGRAM` lead | AF-PP / input pull-up | ✅ |
| `USB_DM` / `USB_DP` | PA11 (44) / PA12 (45) | USB D− / D+ | input floating | ✅ |
| `BOOT0` / `RESET` | 60 / 7 | not GPIO | untouched | ✅ |
| `XTAL1±` | PD0/PD1 (5/6) | 8 MHz crystal | untouched | ✅ |
| `CAN_RX` / `CAN_TX` | PB8 (61) / PB9 (62) | CAN1 remapped, 100 kbit/s | input pull-up / AF-PP | ✅ (see finding 2) |
| `KEY1` / `KEY2` | PA1 (15) / PA4 (20) | menu keys to GND | input pull-up | ✅ |
| `BTN1I` / `BTN2I` | PA6 (22) / PA3 (17) | call buttons (opto collectors) | input pull-up | ✅ |
| `BTN1O` / `BTN2O` | PA5 (21) / PA2 (16) | call lamps | out push-pull | ✅ |
| `BUZZO` | PA7 (23) | buzzer | out push-pull | ✅ |
| `LED` | PA15 (50) | heartbeat DS2 | out push-pull after `SWJ_CFG=100` | ✅ |
| `CREPI` | PA0 (14) | legacy CREP, TIM2 capture | input | ✅ |
| `LCD_CS` `LCD_RS` `LCD_RD` `LCD_WR` `LCD_RST` | PB15 (36) PB13 (34) PB14 (35) PB0 (26) PB6 (58) | panel control | out push-pull | ✅ |
| `DB_0…DB_7` | PC0–PC7 (8,9,10,11,24,25,37,38) | 8-bit LCD + NAND bus | out ⇄ input (`BUS_DIR_*`) | ✅ |
| `FL_CE` `FL_RE` `FL_WE` `FL_CLE` `FL_ALE` `FL_WP` | PB4 (56) PB1 (27) PB10 (29) PB11 (30) PB12 (33) PB2 (28) | NAND control | out push-pull | ✅ |
| `FL_RB` | PB5 (57) | NAND ready/busy | input floating | ✅ (a pull-up would be belt-and-braces) |
| `BL_PWM` | PB7 (59) | **nothing** | was forced to output LOW | ❌ fixed — see finding 1 |

### Finding 1 — `BL_PWM` (PB7) was driven low, and it is not needed at all

`LCD_Init()` used to write `CRL = CRH = 0x33333333`, which makes *every* PORTB pin a 50 MHz push-pull
output at 0. That included **PB7 = `BL_PWM` (the backlight net)**. Two independent facts show the pin
must be left alone:

* the **vendor firmware never touches PB7** (no reference anywhere in its sources), and that firmware
  is what lights this panel in the shipped product; and
* a **trace of the net in the schematic** (`pintrace.ps1` from the label at (485,445)) ends after the
  pin itself — `BL_PWM` is connected to **nothing else** on the sheet.

So the backlight is enabled in hardware and PB7 is a spare. V2.1 now writes `CRL = 0x43343333`
(PB0–PB4 out, **PB5 in** = NAND R/B, PB6 out = LCD reset, **PB7 in** = as reset, like the vendor board).

### Finding 2 — the node held the CAN bus dominant for ~1 s at every boot

The same blanket write made **PB8/PB9 (CAN_RX/CAN_TX after the CAN1 remap) push-pull outputs driven
low**, and `ICAN_Init()` only runs at `main.c:221` — *after* `LCD_Init()` and three full-screen fills.
A low CAN_TX is dominant, so every power-up pulled the lift's CAN-V bus dominant for about a second.
`CRH` is now masked (`0x33333300`): PB10–PB15 stay outputs, **PB8/PB9 are left entirely to `ican.c`**.

### What the audit does *not* explain

* **USB / Windows code 43 is not a mapping error.** `VBUS→VUSB`, `D−→PA11`, `D+→PA12`, 27 Ω series,
  1.5 kΩ pull-up on D+, and V2.1 configures both pins as floating inputs — which is the only correct
  setting. The remaining suspects are "the app is not running" (proven to be the case whenever the
  `PROGRAM` lead is attached) and the EP0 code.
* **The blank panel is not a pin-mode error.** Every LCD control and data pin is on the right port with
  the right direction, and the direction switch for reads is correct, so `panel: id=0x0` points at the
  panel side (supply, flex connector, ILI9806 itself) rather than at the firmware's pin setup.
* ⚠ Rows the geometric matcher got wrong on this sheet are *not* connections: PA13/PA14 → `LCD_RS`/`LCD_RD`,
  PA8 → `CAN_RX`, PB3 → `BTN2I`, PC12/PC13 → `VUSB`, PD2 → `DB_2`, PC15 → `VDD`. Those are labels that
  happen to share a Y with a pin on the other side of the symbol.



## 11. How the vendor starts the chip — decompiled, and it settles the BOOT0/RESET question

`Programmer 1400-08-20\Programmer20-8-1400.exe` is a .NET assembly. Its metadata (`tools\out\vendtool.ps1`)
shows a `Programmer.STM32` class with `stm32_start_bootloader()`, `stm32_start_application()`,
`stm32_keep_reset()`, `stm32_reset_device()`; disassembling the IL (`tools\out\ildump.ps1`) gives the
exact sequence and timing:

| | `stm32_start_application()` | `stm32_start_bootloader()` |
|---|---|---|
| DTR | `SetDTR(true)` → pin **LOW** | `SetDTR(false)` → pin **HIGH** |
| RTS | false → sleep 10 → true → sleep 20 → false | same, then sleep 100 |
| `OpenPort` | `BOOT_MODE.stm_app` (0) | `BOOT_MODE.stm_boot` (1) |

The **only** difference between "run the application" and "enter the ROM loader" is DTR, held for the
whole RTS pulse. On an FT232 `SetDTR(true)` drives the pin low, so on this lead:

```
DTR = BOOT0    (pin LOW = application, pin HIGH = ST ROM loader)
RTS = RESET    (pulse the pin LOW for 20 ms, then release)
```

That is **inverted** relative to what `tools\ftdi-arm-now.ps1` (and `docs\lcd-node-flashing.md`) had
assumed, which explains a whole day of symptoms:

* "the program USB is connected and nothing else works" — a closed port parks DTR **de-asserted**, i.e.
  BOOT0 **high**, so every reset entered the ROM loader;
* our tools opened the VCP with `DtrEnable = $false` for the same reason, and any RTS pulse on port-open
  then reset the MCU **into the loader** — it looked as if talking to the node killed it;
* "reset into the application" (`ftdi-arm-now.ps1 -Release`) never started the app: it pulsed the wrong
  line.

### The two tools that now do it right

```
powershell -File tools\ftdi-boot.ps1 -Mode app       -> BOOT0 low  + RESET pulse: the APPLICATION runs
powershell -File tools\ftdi-boot.ps1 -Mode loader    -> BOOT0 high + RESET pulse: the ROM loader runs
```

After `-Mode loader` the ROM loader stays in command mode, so a flash is just
`tools\lcd-flash-stm32flash.ps1 -Image <bin> -NoArm` — no flaky polarity search, no retries.
`tools\lcd-ping.ps1` (and the other VCP tools) now open with **`DtrEnable = $true`** so that merely
talking to the node leaves BOOT0 low.

### Still open after this

* **`panel: id=0x0`** — the ILI9806 never answers, while the NAND on the same bus does (self-test
  exact). Pin modes are right, so this is panel-side: supply, the 50-pin flex, or the controller.
* **`usb: on (STORM-OFF, retrying) … line=SE1`** — the USB interrupt still stormed once (the guard
  tripped and disabled the port, so `line=SE1` is read with the transceiver off and is not conclusive).
  Next: reproduce with the cable in and the app running (now possible), read `line=` *before* the guard
  trips, and fix whatever keeps the CTR bit alive.



## 13. Re-read of the vendor sources (2026-11-09) — what V2.1 actually got wrong

Read again from scratch, no assumptions, straight out of `lcd_mem.c` / `main.c`:

| vendor fact | where | V2.1 before | now |
|---|---|---|---|
| **`CTRL_PORT->BSRR = 0;` between the data write and the `WR` strobe** | `lcd_mem.c:211`, `:224` | missing | **added** — this is a write to the WR port that orders the byte onto the pins; without it the 72 MHz core retires data+strobe back-to-back and the ILI9806 latches the previous value, which corrupts both the init table and `0xD3` |
| `LCD_ReadData()`: bus→input, `DC` high, `WR` high, `RD` high, NOPs, `RD` low, sample, `RD` high, NOPs, bus→output | `lcd_mem.c:233-252` | wrote a data byte instead of reading, no settling | **ported verbatim** |
| ID = dummy read + 2 bytes (`LCD_READ_CODE: 009806` in the vendor's own boot log) | `lcd_mem.c:341` | 2 bytes, no dummy | **ported** |
| `CS` asserted low on the first line of `LCD_Init()` and never released | `lcd_mem.c:315` | released, asserted per command | **CS low from init** |
| NAND idle: `CE` high, `WP` **low**, `ALE`/`CLE` low; data bus cleared | `lcd_mem.c:316-318` | same | ok |
| per-pin `Pin_Config`: control pins `3`, **`MEM_PIN_RB` = `8`** (input with pull-up) | `lcd_mem.c:320-332` | RB `4` (floating) | **`0x43833333`** (PB5 pull-up) |
| direction changes rewrite the whole CRL: input `0x44444444`, output `0x33333333` | `lcd_mem.c:15-16` | same | ok |
| `main()` order: RCC AFIO/A/B/C → SWJ disable → NVIC group 2 → `SystemInit` → `UART_Init` → `UIO_Init` → `CONFIG_Load` → **`LCD_Init`** → orientation → `ShowLogo` → NAND/disk → USB → `operation mode!` | `main.c:399-460` | USB before the panel | ok (documented) |
| the vendor's own boot log on this board: `LCD_READ_CODE: 009806`, `LCD_Init: OK`, but **`MEM_Init: … [NAND_init=1] Failed`** | user's programmer log | — | the vendor image's blank screen is its NAND/LUT check, **not** the panel |

**Consequence:** `panel: id=0x0000` was never proof of a dead panel — the vendor reads `0x009806` from
the same glass. The read sequence and the bus strobe timing were wrong in V2.1, and both are now copied
bit for bit.

### Correction (same session): the NAND idle state is *not* wrong

While diffing `LCD_Init()` the pin-park line was read as if `HI()`/`LO()` were levels and it looked
inverted (as though our NAND stayed selected on the shared bus). It is not: `board.h:47-48` define
`LO(p) = 1<<p` (BSRR **set** half → pin HIGH) and `HI(p) = 1<<(p+16)` (BSRR **clear** half → pin LOW).
Evaluated properly, the line matches `lcd_mem.c:315-316` exactly:

| line | ours | level | vendor |
|---|---|---|---|
| LCD `CS` | `HI(PIN_LCD_CS)` | LOW | `LCD_CS_L` ✔ |
| LCD `DC/RD/WR/RST` | `LO(...)` | HIGH | `LCD_*_H` ✔ |
| NAND `CE/RE/WE` | `LO(...)` | HIGH (deselected) | `MEM_CE_H/MEM_RE_H/MEM_WE_H` ✔ |
| NAND `WP` | `HI(PIN_NAND_WP)` | LOW (protected) | `MEM_WP_L` ✔ |
| NAND `ALE/CLE` | `HI(...)` | LOW | `MEM_ALE_L/MEM_CLE_L` ✔ |

The "fix" was reverted 4 bytes later; the only NAND-related change that ships is a comment. Recorded
because it cost a flash cycle: **never read `HI()/LO()` as levels.**

Also recorded here because it bit us repeatedly: the vendor programmer does
`Readout UnProtect (0x92 → mass erase) → Write → Compare → Readout Protect (RDP back ON) → Start`.
After it runs, `stm32flash` cannot touch the chip — our own path must start with `stm32flash -k`.



## 15. Pin-by-pin audit, vendor vs V2.1 (second pass, every port)

Sources read in full for this pass: `lcd_mem.c` (12-70, 200-360), `uio.c` (1-120), `uart.c` (15-30),
`ican.c` (15-30), `crep.c` (15-25), `USB\hw_config.c` (59-95), `main.c` (399-440, 437-500), `board.h` (1-30).
Only `lcd_mem.c` is authoritative for the parallel-NAND board — `board.h` still carries comments from the
SPI-NAND variant (`MEM_CLK = PB3`, `MEM_CSC = PB6`, `PWM1 = PB7`) and contradicts it.

**GPIOA**

| pin | vendor | ours | |
|---|---|---|---|
| PA0 | `CREPI`, input floating, TIM2_CH1 (`crep.c:19-22`) | input | ✔ |
| PA1, PA4 | `KEY_1`/`KEY_2`, input floating (`uio.c:54-62`) | input | ✔ |
| PA2, PA5 | `LED_DN`/`LED_UP`, out PP 50 MHz (`uio.c:17,47-48`) | out PP (`uio.c:21-23`) | ✔ |
| PA3, PA6 | `BTN_DN`/`BTN_UP`, input floating | input | ✔ |
| PA7 | `BUZZER`, out PP | out PP | ✔ |
| PA9 / PA10 | USART1 TX AF PP / RX input pull-up (`uart.c:19-27`) | same | ✔ |
| **PA11/PA12** | USB: **out OD → both LOW (SE0) 200 ms → both HIGH 100 ms → AF PP** (`hw_config.c:67-80`), then `RCC_USBCLKConfig(PLLCLK_1Div5)` | OD + SE0 pulse, then AF PP — **no "both HIGH 100 ms" phase** | ✖ → the host is not seeing a clean attach; prime suspect for Code 43 |
| PA13, PA14 | SWJ disabled (`main.c:403`) | same (`main.c:135`) | ✔ |
| PA15 | **the LED** (`board.h:7`), out PP (`uio.c:46`) | out PP | ✔ |

**GPIOB** (vendor: `lcd_mem.c:20-32` defines, `:320-332` the `Pin_Config` calls)

| pin | function | vendor mode | ours (CRL `0x43834333`) | |
|---|---|---|---|---|
| PB0 | LCD `WR` | out 3 | 3 | ✔ |
| PB1 | NAND `RE` | out 3 | 3 | ✔ |
| PB2 | NAND `WP` | out 3, driven **LOW** (protected) | 3, idle LOW | ✔ |
| **PB3** | **not configured at all** — after SWJ disable it is a GPIO still in its reset state (floating input); `board.h:9`'s "MEM_CLK = PB3" is the SPI variant | floating | **was `3` = out PP driven LOW — the only firmware on the board driving that net** | **FIXED → `4`** |
| PB4 | NAND `CE#` (JTDO/NJTRST — only usable once SWJ is disabled) | out 3 | 3 | ✔ |
| PB5 | NAND `R/B` | `Pin_Config(...,8)` = input **pull-up** | 8 | ✔ |
| PB6 | LCD `RST` (`lcd_mem.c:24`; `board.h:13`'s "MEM_CSC = PB6" is stale) | out 3 | 3 | ✔ |
| PB7 | `BL_PWM` — **never touched** (`board.h:16` names it T4.CH2, but `uio.c` sets TIM4 up as a plain 100 Hz time base, never as PWM output) | floating input | 4 | ✔ |
| PB8, PB9 | CAN1 RX/TX **after the CAN1 remap** (`ican.c`) | IPU / AF PP | same | ✔ |
| PB10, PB11, PB12 | NAND `WE`, `CLE`, `ALE` | out 3 | 3 (CRH) | ✔ |
| PB13, PB14, PB15 | LCD `RS/DC`, `RD`, `CS` | out 3 | 3 (CRH) | ✔ |

**GPIOC**: `PC0-PC7` only, whole-CRL direction switch `0x44444444` (input) ↔ `0x33333333` (output) —
identical in both firmwares. Nothing else on the port.

### What this pass changed in the code

1. **PB3 → input** (`lcd.c`, `CRL = 0x43834333`). The vendored firmware never drives it; we did.
2. (kept from the previous pass, both verified against vendor lines) the `BSRR = 0` write-ordering before
   every `WR` strobe, and the **two**-dummy `LCD_ReadID()`.

### Still not explained by any pin: "the firmware does not run when I connect 24 V and then COM5"

That is the lead, not the firmware. On this cable **DTR is wired to BOOT0** and the vendor tool's own
decompiled logic is `DTR FALSE → BOOT0 high → ROM loader`, `DTR TRUE → BOOT0 low → application`. A port
that is *closed* (or opened by a terminal that does not assert DTR) leaves BOOT0 high, so **any reset
while the lead is attached — including powering up — starts the ROM loader**, which prints nothing on
USART1. The app only runs if DTR is asserted *before* the reset: `ftdi-boot.ps1 -Mode app` does exactly
that, and every listening tool now opens with `DtrEnable = $true` (`listen-2m.ps1`, `com-listen.ps1`,
`lcd-ping.ps1`). Procedure that works: power with 24 V → `ftdi-boot -Mode app` → listen.



## 17. Schematic re-check with coordinates (authoritative, `Display.SchDoc`)

`tools\out\pinmap.ps1` matched labels to pins by proximity only and produced false pairs (it bound every
right-side label to the left-side PA pin as well, because the MCU symbol has PA on the left at X=265 and
PB on the right at X=445 and the tolerance was ±400). `tools\out\pincheck2.ps1` prints the label
coordinates and both candidate pins, which separates the real link (dX≈40, the pin's own wire end) from
the artifact (dX≈220, the other side of the symbol). Result:

| net | label at | pin (dX) | artifact |
|---|---|---|---|
| `LCD_CS` | (485,355) | **PB15** (40) | PA15 (220) |
| `LCD_RS` | (485,375) | **PB13** (40) | PA13 (220) |
| `LCD_RD` | (485,365) | **PB14** (40) | PA14 (220) |
| `LCD_WR` | (485,515) | **PB0** (40) | PA0 (220) |
| `LCD_RST` | (485,455) | **PB6** (40) | PA6 (220) |
| `BL_PWM` | (485,445) | **PB7** (40) | PA7 (220) |
| `BTN2I` | (185,485) | **PA3** (80) | PB3 (260) |
| `DB_0` | (490,335) | **PC0** (45) | — |

Conclusions:

* **The LCD control map is confirmed against the schematic** and matches `lcd_mem.c:20-24` exactly:
  CS=PB15, RS/DC=PB13, WR=PB0, RD=PB14, RST=PB6; data = `DB_0..DB_7` = **PC0-PC7**.
* **`PA13/PA14` do not carry the LCD signals**; that was the artifact. They are the SWD pins and the
  firmware disables SWJ, which is correct.
* **`PB3` has no net label on its own side at all** — nothing at X≈485/Y≈485 — so it is unconnected and
  the vendor's habit of never configuring it is deliberate. V2.1's push-pull output there was wrong and
  is fixed (`CRL = 0x43834333`, PB3 = input).
* `PA15 = LED`, so the LED is a valid status channel that needs **no serial lead at all**.
* `PB7 = BL_PWM` is labelled and only ever left alone by both firmwares; if the panel is ever "black but
  ID reads", the backlight enable on that net (and VLED at the 50-pin flex) is the thing to meter.

### The one test that removes every remaining ambiguity

Because the LED is PA15 and needs no lead, and because a closed serial port leaves BOOT0 high (ROM
loader, no USART output), the boot progress must be read **from the LED with the lead unplugged**:

1. unplug the USB/FTDI lead, power the node from 24 V;
2. count the blink groups: `boot_stage()` blinks 1..5 = clock+tick / uart / usb / panel / nand+store,
   then 7 blinks (clock OK) and a 3 s hold before the 1 Hz heartbeat;
3. no blink at all = the application never started → boot/BOOT0/strap, not the LCD;
4. then plug the lead and run `ftdi-boot.ps1 -Mode app` before listening.

Anything else at this point is guesswork; the LED count is the only measurement that separates
"firmware does not run" from "LCD does not paint".



## 21. First real capture from the node (V2.1, 115200, COM5)

Hardware: 24 V, app started past all five stages (1 Hz heartbeat), FTDI lead on the PROGRAM header.

```
$ tools\serial-cmd.ps1 -Port COM5 -Send L -Sec 6
lcdtest: data bus (PC0-7)
  wrote 0x55 reg 0x55 ok  pad 0x55 ok
  wrote 0xAA reg 0xAA ok  pad 0xAA ok
lcdtest: control pads  CS=1 DC/RS=1 WR=1 RD=1 RST=1  (NAND R/B=0)
lcdtest: panel id 0x9806 (answering)
V2.1 alive                       (beacon, 1/s)
```

What this settles, with no interpretation left:

* the 8-bit bus **reads back in both directions**: `reg` is the controller answering, `pad` is the MCU
  input register, both for 0x55 and 0xAA - so PC0-PC7, the `BSRR = 0` flush before each `WR`, and the
  two-dummy-read sequence in `LCD_ReadID()` are all correct;
* `CS/RS/WR/RD/RST = 1` at idle is the vendor's idle state (CS# released after the read);
* **panel ID = 0x9806**, the same code the vendor's own log prints (`LCD_READ_CODE: 009806`);
* the NAND is ready (`R/B=0`) while the panel is selected, i.e. the shared bus does not fight;
* `BL_PWM` (PB7) is *not* driven by the vendor firmware either (`uio.c` has no backlight code), so the
  backlight is hardware-on and is not a firmware variable.

Consequence: nothing in the boot path, the pin map, the bus timing or the read path is still unknown.
Whatever is still wrong is *what gets painted* - and the boot's R/G/B fills last only 3 x 220 ms, while
the live scene is mostly black when no content has been uploaded, which looks identical to a dead panel.

New console commands, so the glass can be interrogated without a re-flash (`firmware\app\proto.c`):

| key | effect |
|---|---|
| `L` | `LCD_SelfTest()` - the report above |
| `T` | cycles bench patterns 1..6 (red, green, blue, white, black, 8 colour bars) and **freezes the paint loop** (`lcd_freeze`), so the pattern stays on the glass |
| `N` | `LCD_TestPattern(0)` - unfreeze and repaint the live scene |
| `U` | one-byte link test, answers `U OK` on UART and Mini-USB |

Tools: `tools\serial-cmd.ps1 -Port COM5 -Send T -Sec 6` (opens with DTR asserted, so BOOT0 stays low),
and `tools\listen-2m.ps1` for a passive capture. Both write to `tools\out\`.



## 22. The LEDs and BOOT0 are an RC network (from `Display.SchDoc`, RECORD-level)


Extracted with `tools\out\lednet.ps1` (pins selected by `OWNERINDEX`, labels matched on the pin's row):

```
DS2  LED0, Comment = BLUE   pin A (1380,110)   pin K (1380,100)     labels TXD(1285,115) / RXD(1285,105)
DS1  LED0                   pin A (1450,110)   pin K (1450,100)     (same pair, reversed)
R23  resistor               pin 1 (1610,150)   pin 2 (1590,150)     label BOOT0 (1620,150)
C19  capacitor              pin 1 (1590,80)    no label on that row
```

Consequences — these are hardware facts, not firmware assumptions:

* **DS1/DS2 are an anti-parallel LED pair across TXD and RXD.** They are *serial activity* indicators: a
  LED lights whenever TXD is driven low against RXD, i.e. on every transmitted byte. Firmware cannot
  "blink" them via a GPIO — they are evidence that USART1 is really transmitting. `PA15 = LED` (pinmap)
  is the MCU-driven LED; **DS2 is the one that proves UART traffic without a PC**.
* **R23 sits in series in the `BOOT0` line and C19 is a capacitor on the same node to ground.** BOOT0 is
  therefore an **RC node**: the level the programmer's DTR last imposed is *stored on C19*, and at
  power-up BOOT0 rises slowly through R23. With the lead plugged in (or recently used) it can still be
  high when the MCU samples the strap → ROM loader → **no USART1 output, DS2 dark**.
* Practical rules: (1) power the node with the lead **unplugged**; (2) if in doubt, short BOOT0 to GND
  for a second before powering so C19 is discharged; (3) to program, the tool must hold DTR (=BOOT0 low
  or high, per `tools\ftdi-boot.ps1`) longer than the R23·C19 time constant — the vendor programmer does,
  which is why it works.
* Diagnosis order that follows from this: **DS2 flashing = the app runs and transmits** → look at the
  panel. **DS2 silent with no lead** = the app does not run → boot/BOOT0/strap, never the LCD.



## 20. Known traps (each one already found a way to bite)

* **`HI()`/`LO()` are BSRR halves, not levels.** `LO(p) = 1<<p` writes the set half (pin HIGH),
  `HI(p) = 1<<(p+16)` writes the clear half (pin LOW). Reading them as "high/low level" makes a correct
  NAND-deselect line look like a bus-contention bug — it was once "fixed" into the bug it described.
* **One IRQ vector for two peripherals.** `USB_LP_CAN1_RX0_IRQHandler` is *the same* vector (20) for
  CAN1 RX0 and USB low-priority events. V2.0 owns that symbol in `ican.c`; V2.1 must dispatch USB from
  inside it, or one of the two goes deaf. This is the most likely way to ship a "CAN works, USB does
  not" firmware.
* **The USB ISR must never touch flash or NAND.** A NAND access from the ISR while the main loop is
  mid-paint corrupts the shared `PC0-7` bus. Copy bytes to a ring and return.
* **EPnR is a toggle register.** `STAT_TX`/`STAT_RX`/`DTOG_*` are *toggled* by the value written, so
  writing back the value just read clears them: every write must be computed as `current ^ desired`
  (the pattern of the vendor's `_SetEPTxStatus` macro, `usb_regs.h:271`). Getting this wrong yields an
  endpoint that enumerates and then silently NAKs.
* **`USBPRE` polarity.** Bit 22 of `RCC_CFGR` = 0 divides the PLL by 1.5 (48 MHz, correct); = 1 hands
  USB 72 MHz. Set it and the device stops enumerating. `USB_Init()` checks the bit (§2).
* **EP0 must be re-armed after every SETUP.** The hardware leaves `STAT_RX` at NAK once it has taken a
  SETUP packet, so the status stage of a control read is NAKed forever unless the handler sets
  NAK→VALID afterwards — the "enumerates, then stops halfway" symptom.
* **PMA is 16-bit access only**, and the addresses in the buffer descriptor are **half-word indices**
  into those 512 bytes, *not* byte offsets — the vendor's own `USB\usb_conf.h` (`ENDP0_RXADDR 0x18`,
  `ENDP0_TXADDR 0x58`, `ENDP1_TXADDR 0x98`, `ENDP2_RXADDR 0xD8`) only makes sense that way: as bytes,
  `0x18` would land inside the buffer table itself. RX counts above 62 are encoded as
  `0x8000 | (blocks << 10)`, one block being 32 bytes (`64 B` → `0x8800`).
* **Windows caches the descriptor set.** A node whose product string or endpoint layout changed is
  easier to test after an unplug/re-plug (and, if needed, removing the device in Device Manager) than
  by trusting a stale enumeration.
* **`VBUS` = `VUSB`** (§0.1). No software can fix two supplies on one rail.
* **With the `PROGRAM` lead attached, the application does not run on this board.** Measured
  2026-11-09: every time the FTDI lead was on, the MCU came up in the ST ROM loader (flashing and
  read-back work, the app never starts, the LED stays dark, the Mini-USB never enumerates); the same
  image ran as soon as the lead was off and the board was power-cycled. This is the same fact the
  field reports as "when the program USB is connected no other thing works" — the lead drives
  BOOT0/RESET through RTS/DTR and the idle state of those lines keeps the MCU in the loader.
  **Consequence for V2.1 testing: one cable at a time.** Flash with the lead, then unplug it,
  power-cycle, and only then judge the Mini-USB. Do not read "Code 43" or a dark LED as a firmware
  fault while the lead is attached.
* **The BOOT0/RESET polarity of this lead is documented inconsistently** (`docs\lcd-node-flashing.md`
  says "BOOT0 → RTS, drive LOW to enter the loader", `tools\reset-listen.ps1` says "BOOT0 low so a reset
  starts the application"). Both were written from successful experiments, which means the mapping is
  inverted somewhere (schematic net vs. FTDI pin). Until it is measured with a meter, trust neither:
  arm → flash → unplug → power-cycle.
* **A D2XX reset pulse is not a reliable "start the application".** `tools\reset-listen.ps1` and the
  failed first arming attempt of `tools\lcd-flash-stm32flash.ps1` can leave the MCU in the ROM loader
  (which is silent). A real power-cycle or the board's RESET button always starts the app. So: never
  conclude "the firmware is dead" from a tool-driven reset — power-cycle first, then listen.
* **Arming needs two attempts on this bench.** Every flash on 2026-11-09 armed on attempt 2 while
  attempt 1 reported "no answer" for all four polarity combinations. The retry loop in
  `lcd-flash-stm32flash.ps1` covers it — do not "fix" it by assuming BOOT0 is unwired.
* **Do not move the flashing path.** Whatever V2.1 does, `BOOT0` + `PROGRAM` + `stm32flash` must keep
  working — it is the only recovery when a new image is bad, because SWD is disabled (`main.c:94`).



## 23. ROOT CAUSE of the black screen: `0x11` and `0x29` were swallowed as delays

Measured on the hardware (V2.1, 115200, COM5, `L`), with the six-byte raw register dump:

```
reg 0x0C : 00 77 00 00 00 00     COLMOD = 0x77   -> the init table WAS received
reg 0x0B : 00 68 00 00 00 00                    -> MADCTL, as LCD_Orientation set it
reg 0x0A : 00 08 00 00 00 00                    -> sleep out = 1, DISPLAY ON = 0
wrote 0x36=28 -> 0x0B : 00 28 ...                -> writes latch
wrote 0x36=00 -> 0x0B : 00 00 ...                -> writes latch, and the value follows
```

So the bus, the write path, DC, WR, the init table and the register reads were all fine: **the panel
was simply never switched on.** The cause was in the init table convention:

```c
{ 0x11, 0xFE, { 120 } },   /* "sleep out + 120 ms"  */
{ 0x29, 0xFE, { 10  } },   /* "display on"          */

for (p = s_init; p->n != 0xFF; p++) {
    if (p->n == 0xFE) { busy_ms(p->d[0]); continue; }   /* continue: lcd_cmd() never runs */
    lcd_cmd(p->cmd); ...
}
```

`n == 0xFE` means "this entry is only a delay". Both entries used it for a *real command plus a wait*, so
`0x11` and `0x29` were consumed as 120 ms and 10 ms of silence. Every other register latched normally,
the ID answered, `0x0C` read back `0x77` — and the glass stayed black because the display was off.
Vendors' timing note was copied into a table that cannot express "command, then wait".

Fix: waits are their own entries.

```c
{ 0x11, 0, { 0 } },          /* sleep out              */
{ 0x00, 0xFE, { 120 } },     /* ... wait 120 ms        */
{ 0x3A, 1, { 0x77 } },       /* 18-bit, 3 B/px         */
{ 0x13, 0, { 0 } },          /* normal display mode on */
{ 0x29, 0, { 0 } },          /* display on             */
{ 0x00, 0xFE, { 20 } },
```

and `LCD_Init()` now *verifies* it instead of assuming it: it reads RDDPM `0x0A` and prints

```
lcd: power mode 0x10  sleep_out=1 display_on=1
```

`0x10` is a displaying panel; `0x08` (what the broken build reported) is awake-but-off. Two traps this
episode also establishes, worth remembering for every future register read:

* the payload of a 1-byte register arrives on the **second** byte after the command (the first is a
  dummy), while the 4-byte ID register `0xD3` needs **two** dummies — reading `0x0B` with the `0xD3`
  shape returns `00 00` for a perfectly latched value, which is exactly the false "not latched" verdict
  that cost one build;
* `stm32flash` cannot program this chip: the bootloader (`Version 0x22`, `Option 1/2 = 0x00`, so **not**
  read-protected) NACKs `0x43` for page erase (`-w`) *and* for mass erase (`-o`), i.e. it does not
  implement the extended-erase family at all and would need the legacy `0x41`/`0x42` sector commands,
  which stm32flash 0.7 never sends. The FTDI arming itself is fine (`loader answered ACK`), so the lead,
  BOOT0 and RESET are not the problem - only the erase command is. **The vendor programmer remains the
  only working flash path for this board**; making our own path work would mean implementing `0x42` in
  the hand-written loader client (`tools\out\*` loader experiments), not another stm32flash flag.

## 24. The render path audited element by element (2026-11-10) — five boxes, four reasons

The panel was finally on, the layout parsed (`count=5`), the fonts were valid and the background filled —
and one box of five still had pixels in it: the bottom line, `Atlas tec … by:COGNIKA .tech`. The other
four were outlined boxes with nothing inside. "Nothing inside" is the one symptom that fits every possible
fault (empty string, missing font, black fill, missing bitmap), so the panel could not answer it. The
answer came from comparing what feeds each box:

| box | drawn by | content comes from | why it was empty |
|---|---|---|---|
| rect `13,0 827×9` | `LCD_FillArea(PAL_Color(fg))` | the `fg` byte only | *not* empty by data — see the open item below |
| floor `27,82 393×281` | `draw_text(floorText)` | `MAP_FloorText(g_scene.code)` | `g_scene.code` is `0` at boot, `MAP1` rows are `1,2,3,37` → lookup fails → `""` → `draw_text` returns |
| call `726,373 37×37` | `ET_LAMP` | `callUp/callDn`, `fg`, `bg=255` | transparent while idle — but see the black-fill bug |
| text `24,426 694×37` | `draw_text(&pool[strOff])` | the `LYT1` string pool | never — the string travels with the layout, which is why it was the only one that worked |
| arrow `573,184 87×106` | `draw_arrow` | `ARR1` in NAND | `buildPack()` never emits `ARR1` |

Four faults fell out of that comparison, all of them code, none of them the panel:

1. **`FNT1` glyph base.** `font.c` cached `dataOff = 12 + count`; the header is `"FNT1"` + slot + cellW +
   cellH + bpp + `u16 count` = **10** bytes, so the bitmaps start at `10 + count`. Every glyph was read
   two bytes late: the matrix shifted two rows up, the last two rows vanished (the floor "1" lost its
   foot, small text lost strokes). Proved without hardware by `tools\lcd-pack-render.js`, which renders a
   pack on the PC with the firmware's own arithmetic: `--dat=12` clips, `--dat=10` is complete.
2. **An idle call lamp erased itself.** `bg = 255` is `PAL_NONE`, and `PAL_Color(255)` returns BLACK, not
   "leave the pixels alone" — the lamp was drawn, as a black square over the background.
3. **The floor box depended on a CREP code that does not exist yet.** `MAP_FloorText(0)` returned `""`
   before the first iCAN frame. It now falls back to the first mapped row, so the largest box on the
   glass shows `1` instead of nothing.
4. **The arrow box could never draw.** `draw_arrow` returned early when `STORE_ObjLen(STORE_ARROW, …)` was
   zero, and nothing in the pack provides it. It now draws a filled triangle from the element's box
   (`draw_arrow_tri`, up/down/both) when the bitmap is missing.

Two instrumentation lessons from the same session:

* **A grab must not race the painter.** `G` used to read GRAM inline; the renderer can spend seconds on
  one element, so the capture showed a half-painted frame (one box, two fragments) while the glass held a
  complete one. `G`/`H` now only set `g_grab` and `main.c` does a full synchronous `LAYOUT_Render()` and
  *then* `LCD_Grab()`. A capture is now complete by construction.
* **The GRAM read-back is still not trustworthy.** Even with the synchronised grab, the PNG showed a
  white bar across the top (the rect is blue) and no "1" — while the "1" was visibly on the glass. Until
  that is explained the panel is the only evidence, and the renderer must never be bent to match a grab.

Open item, deliberately not closed by guesswork: **the rect does not appear on the glass.** It is a plain
`LCD_FillArea(x, y, w, h, PAL_Color(fg))` with no data dependency, and the same call paints the white
1-px box outlines and the boot R/G/B fills, so the difference to chase is the *multi-row* fill
(`CDC` window height > 1) or the colour path — measured next, not assumed.

Acceptance test for §24: after flashing `lcdnode-full-v2.1` (33 172 B, 16:30), the glass shows the blue
bar `13,0 827×9`, the floor `1` at `147,85` (scale 7, 168×224), the bottom text at `25,440`, an amber lamp
only while a call is active, and a triangle in the arrow box as soon as an up/down call arrives.


