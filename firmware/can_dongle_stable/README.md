# can_dongle — ESP-IDF USB-CAN dongle firmware (ESP32-S3 + TWAI)

SLCAN (LAWICEL) adapter firmware for the custom ESP32-S3 USB-CAN dongle. It turns the
dongle into a drop-in replacement for a CANable-style adapter, so the existing repo tooling
works unchanged:

```powershell
powershell -File tools\can\cansniff.ps1 -Port COM4 -Seconds 30 -OutName can-h-idle.log
node tools\can\can-capture.js report tools\out\can-h-idle.log
```

| Item | Value |
|---|---|
| MCU | ESP32-S3 (detected: QFN56 rev v0.2, 4 MB flash, MAC `10:20:ba:14:da:b8`) |
| CAN controller | TWAI (ESP32-S3 built-in CAN 2.0B), 11-bit and 29-bit, listen mode available |
| USB | the chip's own USB-Serial/JTAG (no TinyUSB) — esptool auto-reset keeps working |
| Default bit rate | 100 000 bit/s (what `VERJEN 4.23` asks for, `docs\ican-can-buses.md` §1.3) |
| Default pins | TWAI TX = GPIO4, TWAI RX = GPIO5 (override at build time) |

## Wiring (from the board schematic)

```
ESP32-S3 GPIO10 -> transceiver TXD     (schematic net CAN_TX, module pad 18 = IO10)
ESP32-S3 GPIO9  <- transceiver RXD     (schematic net CAN_RX, module pad 17 = IO9)
ESP32-S3 GND    <-> transceiver GND
transceiver VCC = board 3V3            (SO8 CAN part, TJA1042T/ISO1050 style pinout)
transceiver CANH -> bus CANH, transceiver CANL -> bus CANL
```

Source: `D:\Projects\ki cad\...\Dongle\Dongle_kicad.kicad_pcb` (Altium import) — pads
`16 = IO46`, `17 = CAN_RX`, `18 = CAN_TX`, `19 = LED4` on the ESP32-S3-WROOM footprint.

Do not use GPIO19/GPIO20 for CAN — they are the USB D+/D- of the dongle connector.
GPIO26..GPIO32 are the SPI flash; GPIO33..GPIO37 do not exist on the S3.

120 Ω termination belongs at the two physical ends of the pair, not on the dongle.

## Build and flash

```powershell
# toolchain, once (per-user, no admin)
powershell -File tmp\idf.ps1                  # clones ESP-IDF v5.4.1 and installs esp32s3 tools

# build + flash, pins as wired on your board
powershell -File tools\can\flash-dongle.ps1 -Port COM4 -TxPin 4 -RxPin 5
```

Manual equivalent:

```powershell
. "$env:USERPROFILE\esp\esp-idf\export.ps1"
cd firmware\can_dongle
idf.py set-target esp32s3                     # first time only
idf.py -DDONGLE_CAN_TX_GPIO=4 -DDONGLE_CAN_RX_GPIO=5 build
idf.py -p COM4 -b 921600 flash
```

`idf.py monitor` is only useful while the console is on UART0 — the USB port carries pure
SLCAN, which is the point.

## Protocol

Host → dongle (CR or LF terminated), dongle → host as `t<id3><dlc><data>`:

| Command | Meaning | Reply |
|---|---|---|
| `O` | open the bus | `\r`, or BEL if the TWAI driver fails |
| `C` | close the bus | `\r` |
| `S0`..`S8` | 10k 20k 50k **100k** 125k 250k 500k 800k 1M | `\r` |
| `V` | firmware version | `V1013\r` |
| `F` | status flags | `F<2 hex>\r` (bit0 overrun, bit1 bus errors) |
| `t3017 05 02 …` | transmit 11-bit standard frame | `\r` / BEL |
| `T…`, `r…`, `R…` | extended / remote frames | `\r` / BEL |
| `Z0`, `Z1`, `M…`, `m…`, `N` | accepted and ignored | `\r` |
| `A` | **pin auto-detect** (see below) | `#` comment lines |

Frames received from the bus are emitted as
`t<id:3 hex><dlc:1><data:2*dlc hex>\r` — exactly what `tools\can\cansniff.ps1` parses.

## Pin auto-detect (`A`)

Because the dongle is a custom board, the firmware can find the transceiver RX pin by
itself: `A` installs the TWAI controller in **listen-only** mode (it never transmits, so it
cannot disturb a live bus) on every safe S3 GPIO in turn, 200 ms each, and reports the pins
that actually see frames:

```
# pin scan: 100000 bit/s, 200 ms per pin
#   GPIO4: 41 frames
# pin scan: RX looks like GPIO4 (41 frames)
```

`tools\can\slcan-probe.ps1 -Port COM4 -PinScan` drives this from the PC.

## Troubleshooting

| Symptom | Cause |
|---|---|
| no frames at all | wrong bit rate (`slcan-probe.ps1` sweeps it), CANH/CANL swapped, no common GND, transceiver unpowered |
| frames but constant errors, `F02` | TX pin wrong, so nothing acknowledges — the bus partner goes error-passive |
| dongle silent while a capture runs | the host asserted DTR+RTS: on this chip that is the reset/boot strap. Keep both deasserted (the repo tools now do) |
| `invalid header: 0xffffffff` in a terminal | the flash is still blank — flash the firmware |
