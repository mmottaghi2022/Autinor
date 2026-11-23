# LCD node — hardware pin-out and firmware cross-check

**What this is.** The pin-out of the V1.5 board (`PCB-IPS-5.0inch-v1.5`), read out of the
schematic, next to what the *new* firmware (`firmware\app`) actually configures. Purpose: prove that
the firmware drives the right MCU pins for the four field connectors — `SUPPLY` (5-pin), `PROGRAM`
(6-pin XH), `USB` (Mini-USB) and `BTN` (4-pin) — and for the panel/NAND bus.

**Sources**

| what | where |
|---|---|
| schematic (Altium `Display.SchDoc`, converted to KiCad 10) | `5inch display ips\PCB-IPS-5.0inch-v1.5\kicad\Display.kicad_sch` |
| BOM / designators / values | `Display.xlsx`, `Display-sheet.xlsx` |
| vendor firmware (reference, untouched) | `5inch display ips\Display5inch-Firmware 1398-11-08` |
| current firmware | `firmware\app\board.h`, `uio.c`, `uart.c`, `ican.c`, `crep.c`, `lcd.c`, `main.c` |
| earlier pin notes | `docs\lcd-node-v2-milestone.md` §1 |

**Method.** The KiCad schematic is a machine file, so the netlist was extracted from it rather than
read by eye (`docs\hw\pinout_check.py`): every symbol pin is placed, wires/junctions/labels are
merged, and identical label texts are joined, exactly as Eeschema does. Symbol orientations are
resolved per instance by scoring all eight symmetries against the wire/label anchors — in two passes,
so a part that sits between two nets (pin on a wire on one side, a GND symbol on the other) cannot be
flipped the wrong way. Result: **64/64 U1 pins and 375/480 pins of the whole sheet land on a wire or
label**, and the two instances the conversion had rotated (`DB1`, `DB2`) were auto-corrected. The
extracted net list is kept as `docs\hw\netlist-Display.txt`.

**Verdict.** Every pin the firmware touches matches the schematic — **34/34 checks pass**
(`docs\hw\pinout_check.py`). The mapping is not the problem. This circuit does hide one behavioural
trap that the current firmware walks into (§5.1: it will emit phantom button frames), plus a
documentation trap (§5.2) and a wrong sentence in an older note (§5.3).

---

## 1. The MCU

`U1` = **STM32F103R8T6**, LQFP64, 64 KB flash / 20 KB RAM (the `T7` suffix is the same die in the
−40…105 °C grade; the pin-out below is identical). 8 MHz crystal `Y1` on OSC_IN/OSC_OUT, PLL ×9 →
72 MHz; `VDD` = 3.0 V from `U4` (AMS1117-3.0 — the BOM description says "3.3 V", the part value says
3.0 V; check the marking before you assume either).

Full pin table. "firmware use" is what `firmware\app` does with it today.

| pin | name | net | connected to | firmware use |
|---|---|---|---|---|
| 1 | VBAT | VDD | 3.0 V rail | — |
| 2 | PC13 | — | unused | — |
| 3 | PC14-OSC32_IN | — | unused | — |
| 4 | PC15-OSC32_OUT | — | unused | — |
| 5 | OSC_IN/PD0 | `XTAL1+` | `Y1.2`, `C17` 22 pF | 8 MHz HSE |
| 6 | OSC_OUT/PD1 | `XTAL1-` | `Y1.1`, `C18` 22 pF | 8 MHz HSE |
| 7 | NRST | `RESET` | `PROGRAM.5`, `C19` 100 nF, `R26` 4.7 K↑ | reset (also driven by the programmer) |
| 8 | PC0 | `DB_0` | `LCD.15`, `U3.29` | panel/NAND bus D0 |
| 9 | PC1 | `DB_1` | `LCD.16`, `U3.30` | D1 |
| 10 | PC2 | `DB_2` | `LCD.17`, `U3.31` | D2 |
| 11 | PC3 | `DB_3` | `LCD.18`, `U3.32` | D3 |
| 12 | VSSA | GND | | — |
| 13 | VDDA | VDD | | — |
| 14 | PA0 | `CREPI` | `U8.4` (PC817 C), `R6` 47 K↑ | CREP input, TIM2_CH1 capture |
| 15 | PA1 | `KEY1` | `K1`, `R10` 47 K↑, `C7` | menu key 1 |
| 16 | PA2 | `BTN2O` | `R18` 2.2 K → `Q3` base | **call lamp DOWN drive** |
| 17 | PA3 | `BTN2I` | `U10.4` (C), `R17` 4.7 K↑ | **call button DOWN read** |
| 18 | VSS_4 | GND | | — |
| 19 | VDD_4 | VDD | | — |
| 20 | PA4 | `KEY2` | `K2`, `R16` 47 K↑, `C8` | menu key 2 |
| 21 | PA5 | `BTN1O` | `R11` 2.2 K → `Q1` base | **call lamp UP drive** |
| 22 | PA6 | `BTN1I` | `U9.4` (C), `R9` 4.7 K↑ | **call button UP read** |
| 23 | PA7 | `BUZZO` | `R14` 2.2 K → `Q2` base | buzzer |
| 24 | PC4 | `DB_4` | `LCD.19`, `U3.41` | D4 |
| 25 | PC5 | `DB_5` | `LCD.20`, `U3.42` | D5 |
| 26 | PB0 | `LCD_WR` | `LCD.11` | panel WR# |
| 27 | PB1 | `FL_RE` | `U3.8` | NAND RE# |
| 28 | PB2/BOOT1 | `FL_WP` | `U3.19`, `R22` 4.7 K↓ | NAND WP# (+BOOT1, see §1.1) |
| 29 | PB10 | `FL_WE` | `U3.18` | NAND WE# |
| 30 | PB11 | `FL_CLE` | `U3.16` | NAND CLE |
| 31 | VSS_1 | GND | | — |
| 32 | VDD_1 | VDD | | — |
| 33 | PB12 | `FL_ALE` | `U3.17` | NAND ALE |
| 34 | PB13 | `LCD_RS` | `LCD.10` | panel RS/DC |
| 35 | PB14 | `LCD_RD` | `LCD.12` | panel RD# |
| 36 | PB15 | `LCD_CS` | `LCD.9` | panel CS# |
| 37 | PC6 | `DB_6` | `LCD.21`, `U3.43` | D6 |
| 38 | PC7 | `DB_7` | `LCD.22`, `U3.44` | D7 |
| 39 | PC8 | — | unused | — |
| 40 | PC9 | — | unused | — |
| 41 | PA8 | — | unused | — |
| 42 | PA9 | `TXD` | `PROGRAM.3` | USART1 TX |
| 43 | PA10 | `RXD` | `PROGRAM.2` | USART1 RX |
| 44 | PA11 | `USB_DM` | `R45` 27 R → `USB.2` | USB D− |
| 45 | PA12 | `USB_DP` | `R48` 27 R → `USB.3`; `R47` 1.5 K↑ VDD | USB D+ |
| 46 | PA13 | — | unused | SWDIO — SWJ is disabled in firmware |
| 47 | VSS_2 | GND | | — |
| 48 | VDD_2 | VDD | | — |
| 49 | PA14 | — | unused | SWCLK — SWJ is disabled in firmware |
| 50 | PA15 | `LED` | `R24` 1 K → `DS2` (blue) → GND | run/heartbeat LED |
| 51 | PC10 | `OPT1` | **no other pin on the net** | — (spare) |
| 52 | PC11 | `OPT2` | **no other pin on the net** | — (spare) |
| 53 | PC12 | — | unused | — |
| 54 | PD2 | — | unused | — |
| 55 | PB3 | — | unused | JTDO — left floating |
| 56 | PB4 | `FL_CE` | `U3.9`, `R21` 4.7 K↑ | NAND CE# |
| 57 | PB5 | `FL_RB` | `U3.7` | NAND R/B# |
| 58 | PB6 | `LCD_RST` | `LCD.13` | panel RESET |
| 59 | PB7 | `BL_PWM` | **no other pin on the net** | — (see §5.2) |
| 60 | BOOT0 | `BOOT0` | `PROGRAM.4`, `R23` 1.5 K↓ | boot select |
| 61 | PB8 | `CAN_RX` | `U7.4` | CAN1 RX (remap) |
| 62 | PB9 | `CAN_TX` | `U7.1` | CAN1 TX (remap) |
| 63 | VSS_3 | GND | | — |
| 64 | VDD_3 | VDD | | — |

### 1.1 Two pins that do double duty

* **PB2 = BOOT1 *and* NAND WP#** (`FL_WP`), held **low** by `R22` 4.7 K. That is what makes the
  programmer work: with `BOOT0 = 1` (link/pin 4) and `BOOT1 = 0` the ST ROM loader starts. If `R22`
  were a pull-up (older notes read it that way), `BOOT0 = 1` would boot from SRAM instead and
  `stm32flash` would see nothing.
  The same pull-down is why the NAND comes up **write-protected** — the firmware drives `PB2` high to
  program/erase, which is exactly what `board.h` says (`NAND_WP_L` = protected).
* **PA15 / PB4 / PB3 are JTAG pins.** `PA15` (LED) and `PB4` (NAND CE#) only behave as GPIO after
  `AFIO->MAPR SWJ_CFG = 100`, which `main.c` does at boot (and the vendor does in `main.c:403`).
  Consequence: **SWD is off**; programming is UART-only through `PROGRAM`.


---

## 2. The four field connectors

Designators are the schematic's. `↑`/`↓` after a resistor means pull-up / pull-down.

### 2.1 `SUPPLY` — 5-pin terminal (`TERM 5R`, BOM: *Header, 5-Pin*)

This is the 24 V + CAN + CREP landing-panel cable.

| pin | schematic net | goes to | note |
|---|---|---|---|
| 1 | `CREP` | `R7` 10 K → `U8.1` (PC817 LED A), LED K = `Earth` | the CREP floor code wire, isolated |
| 2 | `CANH` | `U7.7` (PCA82C251 CANH), `DZ4` SMJB30CA → GND | CAN high |
| 3 | `CANL` | `U7.6` (PCA82C251 CANL), `DZ3` SMJB30CA → GND | CAN low |
| 4 | (unnamed) | `DB1.3` — one AC input of the MB2S bridge | **+24 V** |
| 5 | (unnamed) | `R4` 10 R (2512) → `Earth` / `DB1.4` | **0 V / LGND**, inrush-limited |

* Pin 4/5 go through a **bridge rectifier (`DB1` MB2S)**, so the 24 V input is polarity-free: 24 V AC
  or either DC polarity produces `VHH` on `DB1.2`. The board ground (`GND`) is the bridge's **V−**.
* `Earth` is **not** `GND`. It is the supply-side reference (`DB1.4`, `R4`, the CREP opto return, the
  `D2` clamp) and is used only by the isolated CREP input. That is why the CREP signal can come from a
  different earth than the display's 0 V.
* There is **no 120 Ω CAN terminator on the node** — termination has to be in the harness or the
  dongle.
* Pin numbering comes straight from the converted Altium symbol (pin 1 is the top pin in the drawing,
  and every pin number was cross-checked against its net). If the harness was made to the printed
  legend `lgnd / can_H / can_L / +24V / crep`, ring it out once against pins 2 and 3 before plugging
  it in — swapping CAN_H/CAN_L is harmless, swapping CREP with either of them is not.

**Chain, pin 1 (CREP) to the MCU:**

```
SUPPLY.1 ──R7 10K── U8.1 (A)      U8 (PC817)      U8.4 (C) ── PA0  (U1 pin 14, net CREPI)
                    U8.2 (K) ── Earth             U8.3 (E) ── GND
        D2 1N4148: A = Earth, K = the R7/U8.1 node (reverse clamp)
        R6 47K from CREPI to VDD (pull-up)
```

So `PA0` idles **high** and goes **low** while the CREP pair is clocked. `firmware\app\crep.c` captures
it on TIM2_CH1/CH2 (both edges, `IndirectTI`) — matching the schematic's single-wire topology.

**Chain, pins 2/3 (CAN) to the MCU:**

```
SUPPLY.2 CANH ─ U7.7 ─┐
SUPPLY.3 CANL ─ U7.6 ─┴─ PCA82C251 ─ U7.4 RXD ── PB8  (U1 pin 61, CAN_RX)
                                     U7.1 TXD ── PB9  (U1 pin 62, CAN_TX)
        U7.3 VCC = 5 V (VCC), U7.2 GND, U7.5 VREF n/c, U7.8 RS n/c (high speed)
```

CAN1 is **remapped** (`AFIO->MAPR` bits 14:13 = 10) — that is why it is PB8/PB9, not PA11/PA12.

### 2.2 `PROGRAM` — 6-pin JST-XH (BOM: `XH-6`)

The only programming/flash port; the vendor firmware disables SWD, and so do we.

| pin | net | MCU pin | note |
|---|---|---|---|
| 1 | GND | — | |
| 2 | `RXD` | PA10, **pin 43** | MCU *receive* → connect the adapter's **TX** here |
| 3 | `TXD` | PA9, **pin 42** | MCU *transmit* → adapter **RX** |
| 4 | `BOOT0` | pin 60 | pulled down by `R23` 1.5 K for normal run; drive high for the ROM loader |
| 5 | `RESET` | NRST, pin 7 | low pulse resets; `R26` 4.7 K↑ + `C19` 100 nF |
| 6 | `VUSB` | — | **5 V** from the USB VBUS rail (also `USB.1`, `C13`, `D6` anode) |

* Pin 6 is the **5 V** rail, not 3.3 V. It can power the node through `D6` → `VCC` → `U4` → `VDD`
  when no 24 V is present; leave it unconnected if the node is already powered.
* PA9/PA10 are 5 V-tolerant (FT) on this part, so a 5 V TTL adapter works, but 3.3 V is the safe
  choice.
* Flashing sequence the header supports: `BOOT0 = 1` + reset → ST ROM loader (8E1, ≤115200) →
  `stm32flash`, or our own 2 Mbaud bootloader. Both use pins 2/3 only.


### 2.3 `USB` — Mini-USB (device port)

| pin | net | MCU pin | note |
|---|---|---|---|
| 1 | `VUSB` | — | VBUS 5 V → `C13`, `D6` → `VCC`, `PROGRAM.6` |
| 2 | D− | PA11, **pin 44** via `R45` 27 R | |
| 3 | D+ | PA12, **pin 45** via `R48` 27 R; `R47` 1.5 K to VDD | full-speed device |
| 4 | NC | — | not connected |
| 5 | GND | — | |
| 6–9 | shield | GND | |

Note where the 1.5 K pull-up sits: `R47` is on the **MCU side** of `R48` (VDD → `USB_DP`), not on the
connector side. It works, it is just not the usual placement — recorded so an "invisible device"
investigation does not chase it.

### 2.4 `BTN` — 4-pin terminal (`TERM 4R`, BOM: *Header, 4-Pin*)

The landing-panel call buttons **and** their lamps — two wires, shared.

| pin | net | what it is |
|---|---|---|
| 1 | `BTN1` | UP call wire: read through `U9`, lamp sunk by `Q1` |
| 2 | `BTN2` | DOWN call wire: read through `U10`, lamp sunk by `Q3` |
| 3 | `VHH` | **raw 24 V** (bridge output, not regulated) |
| 4 | `GND` | 0 V — the panel's common |

**UP line, `BTN1`:**

```
read : VHH ── U9.1 (A) ─ U9 (PC817) ─ U9.2 (K) ── R12 10K ── BTN1
       U9.4 (C) ── BTN1I ── PA6 (U1 pin 22)        U9.3 (E) = GND
       R9 4.7K from BTN1I to VDD (pull-up, MCU side)
drive: PA5 (U1 pin 21) ── R11 2.2K ── Q1 (BC817) base;  E = GND
       Q1 collector ── R27 47R ── BTN1
       D3 1N4148 across the load: A = collector, K = VHH (flyback)
       RGLOW1 (not fitted) from BTN1 to GND
```

**DOWN line, `BTN2`:** identical with `U10`, `R19` 10K, `R17` 4.7K↑, PA3 (pin 17) for the read,
`R18` 2.2K + `Q3` + `R28` 47R for the drive on PA2 (pin 16), `D5` flyback, `RGLOW2` not fitted.

Polarity: the opto LED is fed from `VHH` through 10 K into the `BTN` wire. When the field contact pulls
the wire to `GND` (button pressed) the LED conducts, the phototransistor pulls `BTN1I/2I` low →
**active-low at the MCU**. The firmware configures PA3/PA6 as input pull-up and treats low as pressed,
which matches.

> The drive and the read sit on the **same wire**. See §5.1 — this is the one place where the new
> firmware needs to copy a trick from the vendor's `uio.c`.

### 2.5 `K1`, `K2` — the two 6×6 tacks on the board

| signal | MCU | circuit |
|---|---|---|
| `KEY1` | PA1 (pin 15) | `K1` 1A/1B → PA1, 2A/2B → GND, `R10` 47 K↑, `C7` 100 nF |
| `KEY2` | PA4 (pin 20) | `K2` → PA4, `R16` 47 K↑, `C8` 100 nF |

Active low, RC-debounced on the board; the firmware adds its own 60 ms filter.

### 2.6 Buzzer and the two on-board LEDs

| item | MCU | circuit |
|---|---|---|
| buzzer `BUZZER` (5 V) | PA7 (pin 23) | PA7 → `R14` 2.2 K → `Q2` base, E = GND, C → `BUZZER.2`; `BUZZER.1` = `VCC` (5 V) |
| `DS2` blue | PA15 (pin 50) | PA15 → `R24` 1 K → `DS2` A, K = GND — **high = on** |
| `DS1` red | — | not on any MCU net and its anode has no other connection in the conversion: a board indicator, not firmware-controlled |

PA7 is a plain on/off drive through `Q2` — there is **no** PWM path to the buzzer on this board
(`PB7`/TIM4_CH2 does not reach it, see §5.2), so the vendor's `buzzer_pattern` volume shaping cannot be
reproduced without a hardware change; the firmware's on/off beep is the honest behaviour.

### 2.7 Panel and NAND

* **Panel** `LCD` (50-pin, `TK050F5590` socket):
  `LCD.15-22` = D0-D7 → PC0-PC7; `LCD.9` CS → PB15; `LCD.10` RS/DC → PB13; `LCD.11` WR → PB0;
  `LCD.12` RD → PB14; `LCD.13` RESET → PB6; `LCD.4/5/6` IM0/1/2 = GND (8080 8-bit); `LCD.23-43` =
  GND (unused upper data, DE/PCLK/HSYNC/VSYNC); `LCD.2/3` = VDD.
  Backlight: `LCD.50/51` (A) = `VLED`, `LCD.47/48/49` (K3/K4/K5) = `BL_K` → `U6` MBI1816
  OUT6/OUT7/OUT12. `LCD.45/46` (K1/K2) and `LCD.44` (PWM) are **not connected**.
* **NAND** `U3` (TSOP1-48): `IO0-7` → PC0-PC7 (shared with the panel), CE# PB4, RE# PB1, WE# PB10,
  CLE PB11, ALE PB12, WP# PB2, R/B# PB5; VCC/VCCq = VDD.
* Backlight brightness is **fixed**: `JBL`/`R3` 1.5 Ω from `VHH` to `VLED` and the MBI1816 sinks a
  constant current with `OE` (pin 19) tied to GND. There is no MCU brightness control on V1.5.

---

## 3. Power rails

| rail | source | feeds |
|---|---|---|
| `VUSB` | Mini-USB VBUS (or `PROGRAM.6`) | `D6` (SS34) → `VCC`, `C13` |
| `VCC` (≈5 V) | `U2` MC34063 buck from `VHH` (`L1` 220 µH, `D1` SS34), or `VUSB` via `D6` | `U7` CAN, `U6` MBI1816, buzzer, `U4` in, `DZ2` 5.6 V clamp |
| `VDD` (3.0 V) | `U4` AMS1117-3.0 from `VCC` | MCU, NAND, panel logic, all pull-ups |
| `VHH` (raw 24 V) | `DB1` bridge from `SUPPLY.4/5`, `CE1` 100 µF/50 V | `BTN.3`, the two opto LEDs, `U2` in, backlight resistor |
| `VLED` | `VHH` → `JBL`/`R3` 1.5 Ω (`U5` L78M24 not fitted) | panel backlight anodes |
| `Earth` | `SUPPLY.5` through `R4` 10 Ω, `DB1.4` | CREP opto return, `D2` — **not** connected to GND |


---

## 4. Firmware ↔ schematic, pin by pin

Generated by `docs\hw\pinout_check.py` from `firmware\app\board.h` and the driver sources, compared
with the extracted net names. "expected" is the net the schematic puts on that MCU pin.

| board.h / driver | MCU pin | schematic net | expected | result |
|---|---|---|---|---|
| `PIN_KEY1` = 1 | PA1 / 15 | `KEY1` | `KEY1` | OK |
| `PIN_KEY2` = 4 | PA4 / 20 | `KEY2` | `KEY2` | OK |
| `PIN_BTN_UP` = 6 | PA6 / 22 | `BTN1I` | `BTN1I` | OK |
| `PIN_BTN_DN` = 3 | PA3 / 17 | `BTN2I` | `BTN2I` | OK |
| `PIN_LED_UP` = 5 | PA5 / 21 | `BTN1O` | `BTN1O` | OK |
| `PIN_LED_DN` = 2 | PA2 / 16 | `BTN2O` | `BTN2O` | OK |
| `PIN_LED_RW` = 15 | PA15 / 50 | `LED` | `LED` | OK |
| `PIN_BUZZER` = 7 | PA7 / 23 | `BUZZO` | `BUZZO` | OK |
| `PIN_LCD_CS` = 15 | PB15 / 36 | `LCD_CS` | `LCD_CS` | OK |
| `PIN_LCD_DC` = 13 | PB13 / 34 | `LCD_RS` | `LCD_RS` | OK |
| `PIN_LCD_WR` = 0 | PB0 / 26 | `LCD_WR` | `LCD_WR` | OK |
| `PIN_LCD_RD` = 14 | PB14 / 35 | `LCD_RD` | `LCD_RD` | OK |
| `PIN_LCD_RST` = 6 | PB6 / 58 | `LCD_RST` | `LCD_RST` | OK |
| `PIN_NAND_RE` = 1 | PB1 / 27 | `FL_RE` | `FL_RE` | OK |
| `PIN_NAND_WP` = 2 | PB2 / 28 | `FL_WP` | `FL_WP` | OK |
| `PIN_NAND_CE` = 4 | PB4 / 56 | `FL_CE` | `FL_CE` | OK |
| `PIN_NAND_RB` = 5 | PB5 / 57 | `FL_RB` | `FL_RB` | OK |
| `PIN_NAND_WE` = 10 | PB10 / 29 | `FL_WE` | `FL_WE` | OK |
| `PIN_NAND_CLE` = 11 | PB11 / 30 | `FL_CLE` | `FL_CLE` | OK |
| `PIN_NAND_ALE` = 12 | PB12 / 33 | `FL_ALE` | `FL_ALE` | OK |
| bus PC0…PC7 | PC0-PC7 / 8-11, 24-25, 37-38 | `DB_0`…`DB_7` | `DB_0`…`DB_7` | OK (8/8) |
| `uart.c` USART1 TX | PA9 / 42 | `TXD` | `TXD` | OK |
| `uart.c` USART1 RX | PA10 / 43 | `RXD` | `RXD` | OK |
| `ican.c` CAN1 RX | PB8 / 61 | `CAN_RX` | `CAN_RX` | OK |
| `ican.c` CAN1 TX | PB9 / 62 | `CAN_TX` | `CAN_TX` | OK |
| `usb.c` USB D− | PA11 / 44 | `USB_DM` | `USB_DM` | OK |
| `usb.c` USB D+ | PA12 / 45 | `USB_DP` | `USB_DP` | OK |

**34 checks, 0 mismatches.**

Also consistent, though not a "pin number":

* `AFIO->MAPR = 0x04000000` (`ican.c:37`) = CAN1 remap **and** leaves `SWJ_CFG = 100`; `main.c:143`
  sets `SWJ_CFG = 100` at boot for PA15/PB4. The schematic needs exactly that (`PA15` = LED,
  `PB4` = NAND CE#).
* `lcd.c` leaves **PB7 as an input** and does not touch it — correct, `BL_PWM` goes nowhere.
* `lcd.c` leaves **PB3 floating** — correct, it goes nowhere and is JTDO.
* Nothing in the firmware claims PA8, PC8, PC9, PC12, PD2, PC10 (OPT1) or PC11 (OPT2): all are free
  on the board, so the firmware is not fighting a hidden function.


---

## 5. What the comparison turned up

Nothing is mis-wired in the firmware. Five things are worth knowing, in order of consequence.

### 5.1 The call lamp drives the call input — firmware needs the vendor's mask

`BTN1` is **one wire** that carries both directions: `Q1` sinks the lamp current into it, and the same
wire feeds `U9`'s LED through `R12`. Consequence:

```
PA5 HIGH  ->  Q1 on  ->  BTN1 pulled to ~0 V  ->  U9 LED conducts  ->  PA6 reads LOW ("pressed")
```

So **lighting the UP call lamp makes the node see the UP button pressed.** The vendor knew: `uio.c`
only updates the button state while the lamp output is *low* —

```c
if (LED_UP_V)      btnU_count = 0;      /* vendor uio.c:139 */
else { ... debounce and set/clear bit 0 ... }
if (LED_DN_V)      btnD_count = 0;      /* vendor uio.c:156 */
```

— i.e. the read is ignored for as long as the corresponding lamp is lit. Our `firmware\app\uio.c`
polls PA6/PA3 unconditionally (`UIO_Poll`, called every 10 ms from `main.c:464`), while `main.c:533`
drives the lamps from `g_scene.callUp / callDn`. The sequence that results:

1. a `0x02C` frame (UP call bitmap) lights the UP lamp through `g_scene.callUp`,
2. ~60 ms later `UIO_Poll` decides "button pressed" and `ICAN_SendButton(1)` goes out,
3. when the lamp is cleared the same happens in reverse (release).

That is a phantom press/release pair for every lamp change. Not a mapping bug — the pins are right —
but it is a behavioural bug against this schematic, and the fix is one condition in `UIO_Poll`:
do not feed `stableUp`/`stableDn` while `PIN_LED_UP` / `PIN_LED_DN` is high (and keep the previous
mask, exactly as the vendor does).

Why it was easy to miss: with a *digital-only* reading of the schematic the two nets look separate
(`BTN1I` and `BTN1O`), and they are separate **MCU** pins. The coupling is through the field wire.

### 5.2 `BL_PWM` (PB7) goes nowhere — and that is correct

`PB7` carries the net label `BL_PWM`, but the net has **exactly one pin**: U1.59. The panel's `PWM` pin
(`LCD.44`) is not connected, and the backlight driver (`MBI1816`) has `OE` tied to GND and no PWM
input. Reading `board.h`/`Display.pdf` one could believe PB7 is the brightness control; on V1.5 there
is nothing on the other end of it.

`firmware\app\lcd.c` already treats PB7 as an unused input (and says so in a comment). Keep it that
way: driving it is harmless but meaningless, and every write to `GPIOB->CRL` is a chance to break
PB6/PB5.

### 5.3 An earlier note has PA3 and PA6 swapped

`docs\lcd-node-v2-milestone.md` §1.2 says *"PA3 = BTN_UP, PA6 = BTN_DN"*. The schematic, the vendor
firmware (`uio.c:10-11`) and `board.h` (`PIN_BTN_UP 6`, `PIN_BTN_DN 3`) all say the opposite:

* **PA6 = BTN1I = UP read**, **PA3 = BTN2I = DOWN read**,
* **PA5 = BTN1O = UP lamp**, **PA2 = BTN2O = DOWN lamp**.

The firmware is right and the prose is wrong. The same document (§1.3, "Buzzer") also calls `PB7` a
"TIM4_CH2 PWM" output — it is not connected (§5.2).

### 5.4 PC10 / PC11 are labelled `OPT1` / `OPT2` but have no second pin

Two single-pin nets on the MCU: `OPT1` (PC10, pin 51) and `OPT2` (PC11, pin 52). They look like spare
optocoupler inputs (U8/U9/U10 are the three fitted ones; there is no U12), so on V1.5 they are
**test pads / future inputs**, not a fourth and fifth field input. Firmware leaving them alone is
correct.

### 5.5 Small things a bring-up will ask about

* **`VUSB` on `PROGRAM.6` is 5 V**, and it is diode-ORed into `VCC`. Powering the node from a USB-TTL
  adapter is possible; feeding 5 V into pin 6 *and* 24 V into `SUPPLY` is not harmful (two diodes),
  but it is pointless.
* **No CAN termination on the node** — 120 Ω must come from the harness/dongle, otherwise a short stub
  will look like a bad transceiver.
* **`VDD` is 3.0 V by part value** (`AMS1117-3.0`), even though the BOM description says "3.3 V".
  Anyone measuring "3.3 V" and finding 3.0 V is looking at a board that matches its schematic.
* **`Earth` ≠ `GND`**: only the CREP input lives on `Earth`. Do not strap them together on the bench
  unless you are deliberately testing without isolation.
* **SWD is unavailable** by design (PA13/PA14 unused, SWJ disabled). Every bring-up must go through
  `PROGRAM` — which is exactly what `docs\lcd-node-flashing.md` already says.

---

## 6. Reproducing the check

```
python docs\hw\pinout_check.py
```

It re-parses `Display.kicad_sch`, rewrites `docs\hw\netlist-Display.txt`, then compares the firmware's
pin numbers against it and prints `OK`/`FAIL` per line (exit code 1 on a mismatch). Run it after any
change to `board.h`, or if the schematic is ever revised — a new board revision is exactly where a
quiet pin move would otherwise cost a day on the bench.

