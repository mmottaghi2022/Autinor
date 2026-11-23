# Mini-USB, BOOT0/BOOT1 and how this board is armed — traced from `Display.SchDoc`

Sources, not guesses:

* `5inch display ips\PCB-IPS-5.0inch-v1.5\Display.SchDoc` (768 512 B), parsed by
  `tools\out\schstr.js` (string extraction) and `tools\out\nets.js` (record/coordinate matching).
  Raw hit lists: `tools\out\sch-all.txt`, `tools\out\nets.txt`.
* The vendor programmer's behaviour, decompiled earlier (milestone §11), re-checked here against the
  netlist.

## 1. The processor

`U1`, 64 pins. The pin numbering settles the part: `NRST` = 7, `BOOT0` = 60, `PA9` = 42, `PA10` = 43,
`PA11` = 44, `PA12` = 45, `PA13/JTMS/SWDIO` = 46, `PB2/BOOT1` = 28 — an **STM32F103 in LQFP64**
(matches the ROM bootloader ID `0x22` that `stm32flash` reports).

| pin | name | net / connection (from the netlist) |
|---|---|---|
| 60 | `BOOT0` | `BOOT0` → **PROGRAM header pin 4**, through `R23` (series) with `C19` to GND |
| 7 | `NRST` | `RESET` → **PROGRAM header pin 5**, through `R26` (series) |
| 28 | `PB2/BOOT1` | `BOOT1`, exported as a sheet port at `545,495` — nothing local ties it |
| 42 | `PA9` | `USART1 TX` → the PROGRAM lead (ROM loader channel) |
| 43 | `PA10` | `USART1 RX` → the PROGRAM lead |
| 44 | `PA11` | **`USB_DM`** (via `R45`) — USB FS device D− |
| 45 | `PA12` | **`USB_DP`** (via `R48`) — USB FS device D+, with `R47` beside it (pull-up) |
| 46 | `PA13` | SWDIO (SWD stays available) |

## 2. The Mini-USB connector

Designator `USB`, 9 pins: `1 VBUS`, `2 D-`, `3 D+`, `4 NC` (ID), `5 GND`, `6..9 S` (the four shield
tabs). Standard 5-pin **Mini-USB** footprint, wired **straight to the MCU's USB FS device**: `D-` →
`R45` → `USB_DM` → PA11, `D+` → `R48` → `USB_DP` → PA12, with `R47` (the 1.5 kΩ class pull-up) on the
D+ side.

Two consequences that define what the old firmware was doing:

1. **This is a USB *device* port on the MCU, not a USB-UART bridge.** There is no FT232/CP210x between the
   connector and the processor. Windows showing a **mass-storage drive** therefore means the *vendor
   application itself* enumerated as a USB Mass Storage Class device and served its graphics from its own
   NAND — not a bootloader, and not the ROM.
2. **`VBUS` is not sensed by the MCU.** Pin 1 goes to the 5 V rail only; no `VBUS` net reaches any U1 pin.
   The application cannot detect a cable by VBUS, so it must keep the USB peripheral enabled or detect the
   host by bus activity. "Insert cable" cannot be an interrupt on this design.


## 3. How the board is armed and unarmed

There is exactly one arming interface: the **PROGRAM header**, pin 4 = `BOOT0`, pin 5 = `RESET`. Both are
driven by the serial lead — on the vendor cable by the FTDI's **DTR (→ BOOT0)** and **RTS (→ RESET)**,
which is why the decompiled programmer does:

```
SetDTR(true)             -> BOOT0 low   -> the application boots        ("unarmed")
SetDTR(false)            -> BOOT0 high  -> the ROM bootloader boots     ("armed")
pulse RTS low for 20 ms  -> NRST low    -> actually takes the reset
```

and why our tools open the port with `DtrEnable = $true`: a port opened with DTR released parks BOOT0
*high*, so every reset lands in the ROM loader and the application never starts.

`R23` (series into BOOT0) with `C19` to ground is an RC node: when the lever is released `BOOT0` decays
instead of snapping, so the level at the instant `NRST` releases is what decides. That is the physical
reason "connect the lead and it sometimes boots, sometimes waits in the loader".

### 3.1 Why CAN stops working the moment the serial lead is plugged in

This is the same mechanism, seen from the CAN side, and it is **not** an electrical conflict — nothing of
the lead touches the CAN pins. Straight out of `Display.SchDoc` (record coordinates, not guesses):

| what | where in the schematic | net |
|---|---|---|
| U1 pin **61** `PB8` at `445,425` | net label `CAN_RX` at `485,425` | **CAN_RX → PB8** |
| U1 pin **62** `PB9` at `445,415` | net label `CAN_TX` at `485,415` | **CAN_TX → PB9** |
| U7 pin 7 `CANH` at `225,1060`, pin 6 `CANL` at `225,1040` | labels `CANH`/`CANL` at `265,1060` / `265,1040` | the pair |
| U1 pin **60** `BOOT0` at `265,295` | label `BOOT0` at `1285,125`, header `PROGRAM` at `1225,155` | **PROGRAM pin 4** |
| U1 pin **7** `NRST` at `265,275` | label `RESET` at `1285,135` | **PROGRAM pin 5** |
| U1 pin **42** `PA9` at `265,415`, pin **43** `PA10` at `265,405` | header `RXD`/`TXD` | **PROGRAM pins** |
| header pin at `1275,145` | label `VUSB` (+ bulk cap at `765,200`) | 5 V from the adapter |

The CAN pair and the serial lead share **no net**. What they do share is the *processor's state*:

* the lead's **DTR** is wired to `BOOT0` (PROGRAM pin 4) and its **RTS** to `NRST` (pin 5), see §3;
* an adapter sitting idle has DTR **de-asserted = pin HIGH**, so `BOOT0 = 1`;
* plugging the lead pulses reset (the USB plug itself, and again when a program opens the port), and with
  `BOOT0 = 1` the MCU starts **ST's ROM loader**, not the application;
* in the ROM loader `ICAN_Init()` never runs: `CAN1` stays in reset, its filter and RX0 interrupt are never
  programmed and the node never acknowledges a frame. The transceiver still drives the bus waveform onto
  PB8 — the pin sees it, but there is no CAN peripheral behind the pin any more.

So "the CAN signal does not reach the processor" is really "the processor is running the bootloader".
Measured on this board: with the lead in and nothing resetting it, `0x7F` at **115200 8E1** answers
`0x79` — the ROM loader's hello — while the panel keeps its last picture and the console at 921600 is
silent.

**What to do** (any one is enough):

1. **Assert DTR while the port is open.** On an FT232 `SetDtr(true)` drives the pin LOW → `BOOT0 = 0` →
   the application. Every console helper in `tools\out` (`alive.ps1`, `kask.ps1`, `floodtest.ps1`,
   `bsweep*.ps1`) now sets `DtrEnable = $true` **before** `Open()`; opening with the default
   (`DtrEnable = $false`) is what used to park the chip in the loader.
2. **Reset into the application once**, with DTR already asserted:
   `powershell -File landing_node_LCD\tools\ftdi-boot.ps1` (default `-Mode app` does exactly
   `SetDTR(true)` → RTS low 20 ms → release), or press the board's RESET button while the port is open
   with DTR asserted.
3. **Unplug the lead for CAN work.** A field node has no lead, which is why the fault looks like
   "only on the bench": with the lead out, `BOOT0` is pulled by `R23`/`C19` and the application runs.

**Confirmed on the board, 2026-11-17.** Same node, same bus, two opens of COM5:

| port opened with | console | CAN |
|---|---|---|
| `DtrEnable = $false` (default) | 0 bytes at 921600 | nothing decoded; `0x7F` at 115200 8E1 answers `0x79` = ROM loader |
| `DtrEnable = $true` | 677 B: `v2.3 alive`, `fonts=0xFF`, `render: design=0 count=6` | `can 010: … -> code=50 -> OUT OF SERVICE (50)`, `can 100k: 6 frame(s)`, 0 at every other rate; panel shows OUT OF SERVICE |

So the board is fine, the CAN pair is fine and 100 kbit/s is right — the only thing that was "not reaching
the processor" was the application, because the lead was holding the chip in ST's ROM loader.



For the ROM loader to be chosen the strapping must be `BOOT0 = 1` **and** `BOOT1 = 0`; `BOOT0 = 1` with
`BOOT1 = 1` selects SRAM instead and nothing answers on the serial line or on USB. `PB2/BOOT1` leaves the
sheet as a port with no local resistor in this document, so its pull-down lives on another sheet — the
vendor programmer does reach the loader, which proves it is low in practice, but meter it once before
trusting a new flashing path.

## 4. What this means for the flash GUI

Two independent paths exist on this hardware, and they must not be confused:

**Path A — the application serves the drive (what the vendor did).**
Implement a USB FS Mass Storage Class device in our own firmware on PA11/PA12 and let the node expose its
NAND as a small FAT volume. Windows shows a drive, the designer drops the pack file in, the firmware feeds
it to the store. No arming, no programmer, and the fastest path from a laptop on the bench — but it is a
*service* carrier, not a replacement for CAN, which is the one that reaches a deployed node. It needs a
USB device stack in the app (the F103 has the hardware, our own V2.1 CDC already runs on PA11/PA12, and
the vendor's MSC source is in the tree) and it must cope with `VBUS` not being sensed.

**Path B — the ROM bootloader over the same connector (recovery / first flash).**
The F103 bootloader (`0x22`) is documented to expose, besides USART1, a **USB DFU** interface on PA11/PA12
— the very pins of the Mini-USB. If that holds on this silicon, the recovery path is: arm (`BOOT0` high,
reset) → the node appears as `0483:DF11` → flash with `dfu-util` → unarm (`BOOT0` low, reset). One
measurement settles it, and if it works the vendor programmer stops being the only way to write this
board — which also removes the "vendor tool reprotects RDP, so a mass erase is mandatory" problem.

## 6. Which carrier for *graphics* — CAN (V2/V2.1, already built) vs USB

Measured inputs, not theory: a full pack is **8 084 B** (3 × `FNT1` + `LYT1` + `MAP1` + `SET1`); the CAN
bus runs **100 kbit/s** on PB8/PB9 (`ican.c`); our protocol is 8-byte `0x2A0` frames with one ack per
4 DATA frames; the measured full upload over the existing path was `done in 9756 ms - OK`.

| carrier | raw | pack (8 KB) | needs | field-deployable |
|---|---|---|---|---|
| **CAN `0x2A0`** (V2/V2.1, done) | 100 kbit/s, 8 B frames | **~9.8 s measured** | existing iCAN pair, no cable to the node | **yes** — the reason it exists |
| UART on PROGRAM lead @115 200 | 11.5 KB/s | ~0.7 s | FTDI lead, DTR/RTS arming | bench |
| UART @2 Mbaud | 200 KB/s | ~40 ms | same, and the node's 2 Mbaud setting | bench |
| **USB MSC** (vendor's scheme) | USB FS bulk, ~0.2–1 MB/s | **<0.1 s + 1–2 s enumeration** | Mini-USB cable, USB stack | service |

**Verdict.** For graphics, **speed is not the problem** — 8 KB over CAN in ten seconds is fine for content
that changes a few times a year, and CAN is the only carrier that reaches a node inside a lift shaft
without opening it, which is exactly why V2/V2.1 put the pack protocol on `0x2A0` in the first place.
USB MSC is 100× faster but it is a *bench* facility.

So: **keep CAN as the production graphics carrier, add USB as a service carrier, and do not replace it.**
That is cheap because of how the firmware is already built — `proto.c` is "one parser, two carriers", so a
USB transport only has to hand the same `PK01` byte stream to the same state machine; no format change, no
second parser, and the designer's upload button does not care which pipe is used.

Two engineering facts that decide the shape of the USB path:

* the vendor's MSC code is in the tree (`usb_bot.c`, `usb_scsi.c`, `usb_desc.c` of the ST USB-FS-Device
  library) and can be ported rather than invented;
* endpoint budget on the F103 is **EP0 + 7**: MSC alone (3 pairs) and CDC alone (3 pairs + 1 interrupt) both
  fit, a *composite* CDC+MSC uses every endpoint there is. Prefer a **mode switch** (a console/protocol
  command that puts the node into "drive mode" for a few minutes) over a composite descriptor set.

## 7. Entering the ROM loader without touching BOOT0

On the F1 the system bootloader lives at `0x1FFFF000` and can be *jumped to from the application* after
resetting the peripherals. That means a flashed node can arm itself:

```
console/protocol "BOOT"  ->  deinit clocks, SP = *(0x1FFFF000), PC = *(0x1FFFF004)
```

and then `dfu-util -d 0483:df11 -a 0 -s 0x08000000:leave -D lcdnode-full-v2.1.bin` flashes it over the
Mini-USB **without BOOT0, without the FTDI lead and without the vendor programmer**. BOOT0 (PROGRAM pin 4)
remains the recovery route for a blank or corrupt chip — the only case where hardware arming is
unavoidable.


**What must not be used:** the mass-storage drive is not a firmware download channel. Writing a `.hex`
into it does nothing unless the running application implements that; and because the vendor tool
**re-enables read protection after flashing**, a chip that has been through the vendor programmer can only
be re-flashed after a full mass erase (`0x92` unprotect), which any flashing path of ours must perform
itself.

## 5. Open measurements (cheap, each removes a guess)

1. `BOOT0` high + reset, then `dfu-util -l` on the Mini-USB → is `0483:DF11` listed? (decides Path B)
2. Meter `PB2/BOOT1` during reset → 0 V expected for the loader.
3. Meter `R47` → confirm the D+ pull-up value and that it is hard-wired to 3V3, not switched.
4. Read `R23`/`C19` values from `Display-sheet-bom.pdf` for the BOOT0 RC time constant.
