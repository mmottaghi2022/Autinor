# Flashing the LCD node — three routes, ranked

From the schematic (`PCB-IPS-5.0inch-v1.5\Display.pdf`, text-extracted): the **`PROGRAM` header is a
6-pin JST XH carrying `GND, VUSB, RXD, TXD, BOOT0, RESET`** — it is a **UART programming header**, and
SWDIO/SWCLK (PA13/PA14) are *not* on it. The MCU also has `USB_DM`/`USB_DP` wired through 27 Ω with a
1.5 kΩ pull-up on D+ (a USB **device** port, which is what the USB-A socket presents, matching the
FatFs `diskio.c` in the vendor firmware).

## 0.0 On a machine that has never flashed this node

Three things are machine setup, not code, and each of them fails in a way that looks like a code bug:

| symptom | cause | what to do |
|---|---|---|
| `Cannot find the vendor CMSIS tree` / `stm32f10x.h: No such file or directory` when building | `firmware\vendor-cmsis` is a **junction**; a copy/ZIP/clone leaves it empty | `powershell -File landing_node_LCD\firmware\link-cmsis.ps1` (builds also call it) |
| `Unable to load DLL 'ftd2xx.dll'` | the FTDI CDM driver puts `ftd2xx.dll` in `System32`; it is not there by default | nothing: `tools\ftdi-dll.ps1` falls back to the vendor copy in `can IO landing node\Programmer 1400-08-20\CDM-…` |
| the fallback copy loads but every call fails oddly | that vendor DLL is **32-bit** and a 64-bit PowerShell cannot load it | also automatic: `ftdi-dll.ps1` re-runs the script under 32-bit PowerShell (`SysWOW64`), which is why the tools print `ftdi: … re-running under 32-bit PowerShell` once |
| `FT_Open rc=2` | **no FTDI adapter on this PC** (rc=3 = the adapter is held by another tool) | plug the `PROGRAM` lead in |

COM numbers are irrelevant to the D2XX tools (`ftdi-flash.ps1`, `ftdi-boot.ps1` open the device by
**index**, not by `COMx`), so a new PC reassigning `COM5` → `COM7` changes nothing. Only the *console*
readers take a port: `tools\lcd-upload-uart.ps1 -Port COMx`, and the `lcd-ping.ps1` / capture scripts.

## 0. Which connector, exactly — there is only ONE usable serial port

| connector | is it serial? | can it flash? | use it for |
|---|---|---|---|
| **`PROGRAM` (XH-6)** | **yes — USART1: TXD = PA9, RXD = PA10** | **yes** | **flashing and the content pack — this is the lead you need** |
| `USB-A / Mini-USB socket` | no — STM32 USB *device* (mass storage in the vendor firmware) | no | **V2.1**: the CDC console/protocol port (`docs\lcd-node-v2.1-milestone.md`); nothing in V2.0 |
| `BTN` (TERM 4R) | no | no | landing call buttons + their two lamps |
| `SUPPLY` (TERM 5R) | no | no | power |
| CAN (CANH/CANL, and PB8/PB9 via `U7`) | no (CAN, not UART) | no | the runtime bus and the `0x2A0` pack path |

So: **three wires on the `PROGRAM` header — adapter TX → `RXD`, adapter RX → `TXD`, `GND` → `GND`** —
are enough for both jobs, because the bootloader, the application and the ST ROM loader all use the
same USART1 (PA9/PA10) at different rates.

**⚠ The adapter must be TTL, not RS-232.** A real RS-232 converter swings ±12 V and will destroy
PA9/PA10. The FTDI "USB Serial Port" seen on this PC (FT232R) is TTL and is exactly right; set it to
**3.3 V** if it has a voltage selector. Leave `VUSB` alone unless the adapter is meant to power the
board — the panel backlight draws far more than an adapter should supply.

`BOOT0` and `RESET` decide *which* loader runs:

| BOOT0 | RESET | what runs | rate | tool |
|---|---|---|---|---|
| **1** (jumper high) | press/reset | **ST ROM loader** (system memory) | 115200 **8E1** | `tools\lcd-flash-romloader.ps1` |
| **0** | press/reset | our bootloader, listening 300 ms, then the app | **2 Mbaud 8N1** | `tools\lcd-flash-uart.ps1` |
| 0 | power up normally | the application: it keeps the UART and takes the pack at any time | **115 200 8N1** (V2.1; it was 2 Mbaud — see `docs\lcd-node-v2.1-milestone.md` §2.1) | `tools\lcd-upload-uart.ps1`, `tools\lcd-ping.ps1` |

None of the three needs DTR/RTS: the tools do not toggle them (deliberately — the header's BOOT0/
RESET are usually a jumper and a button), so press the buttons when the tool asks.

## 0.1 What the adapter's BOOT0/RESET are actually wired to (measured 2026-11-08)

`COM5` on this PC is the FT232R (VID_0403&PID_6001, driver FTSER2K 2.12.36.20). It is **one device**:
the virtual COM port and the D2XX handle are the same hardware and are **mutually exclusive** —
while a D2XX handle is open, `COM5` answers "Access to the port is denied".

The vendor programmer drives `BOOT0` and `RESET` through that FTDI's modem outputs. The pin map was
brute-forced with `tools\ftdi-arm.ps1` (96 CBUS bit-bang combinations all failed; the modem lines work):

| line | driven as | to enter the ROM loader |
|---|---|---|
| **BOOT0** | **RTS** | drive **LOW** (`FT_ClrRts`) |
| **RESET** | **DTR** | pulse **LOW ~60 ms**, then **HIGH** (`FT_ClrDtr` → `FT_SetDtr`), idle HIGH |

> **Correction (the table above is what `tools\ftdi-arm.ps1` assumed, and it is backwards.)**
> Splitting the vendor's own programmer (`Programmer20-8-1400.exe`, see `ftdi-boot.ps1`) gives
> `stm32_start_application(): SetDTR(true), SetRTS(false), 10 ms, SetRTS(true), 20 ms, SetRTS(false)` —
> and for an FT232 `SetDTR(true)` drives the pin **LOW**. So the working map, and the one
> `ftdi-boot.ps1` / `ftdi-flash.ps1` use, is **DTR = BOOT0** (pin low = application, high = ROM loader)
> and **RTS = RESET** (pulse low). Arming with the reversed map is exactly why "reset into the
> application" kept leaving the chip in the loader.

> **Plugging the lead in parks the chip in the ROM loader.** With the adapter idle, DTR is *deasserted* =
> the pin is **HIGH** = `BOOT0 = 1`, and a USB plug-in pulses RESET, so the MCU starts in **ST's ROM
> loader**: nothing runs, the panel keeps its last picture, and the console is silent at 921600 — a
> `0x7F` at 115200 **8E1** answers `0x79` (measured 2026-11-16, right after "I connected the dongle and it
> showed nothing"). Start the application once after connecting:
>
> ```
> powershell -File landing_node_LCD\tools\ftdi-boot.ps1 -Mode app      # or: open the port with DTR
>                                                                      # asserted and press the board's RESET
> powershell -File landing_node_LCD\tools\lcd-can-selftest.ps1 -Reset   # does both, then asks 'K'
> ```


`BOOT0` is only sampled at reset, so the chip **stays** in the loader after the handle is closed —
`FT_Close()` however glitches DTR/RTS, which can reset it again, so the reliable pattern is to arm and
talk on **one** D2XX handle (`tools\ftdi-flash.ps1`).

## 0.2 The chip as found, and what had to be unlocked first

Read back over D2XX at 115200 8E1 (latency timer **1 ms** — at the default 16 ms answers arrive in
clumps and get mis-parsed):

```
0x7F        -> NAK            already in command mode
0x00 GET    -> bootloader 0x22, 11 commands 00 01 02 11 21 31 43 63 73 82 92
0x02 GET-ID -> 01 04 10 79    PID 0x0410 = STM32F103 medium density
0x01 status -> 22 00 00 79    version 2.2, protection bytes 00 00
0x11 READ   -> NAK            <-- flash was READ-OUT PROTECTED (RDP level 1)
0x43 ERASE  -> NAK            <-- because of RDP/WRP
0x31 WRITE  -> refused
```

So the board did not hold an empty, unlocked flash: it was **RDP level 1**. The unlock sequence that
worked is `0x92 0x6D` (readout unprotect, which mass-erases) → `ACK`, then `ACK`, after which the flash
reads back as all `0xFF` and `0x73 0x8C` (write unprotect) also answers `ACK`.

**Quirks of this particular loader** (worth remembering, it is not a textbook AN3155 implementation):

* the `0x01` reply carries **no length byte** (`22 00 00 79`, not `01 22 00 00 79`);
* `0x43` does **not** accept the usual complement byte — `43 BC` is NAKed, `43` alone is accepted
  silently (it is waiting for its arguments);
* after `0x92`/`0x73` it stops answering until it is offered `0x7F` again, so every phase boundary has
  to re-sync;
* the write command (`0x31`) is the last open piece. Verified so far: `0x31 0xCE` ACKs, the 4-byte
  address + XOR checksum ACKs, and then the data phase is refused. What has been **ruled out**:
  a `N-1`/complement length pair after the address (the loader goes silent - it is waiting for data),
  and the checksum convention (XOR of the data, its complement, XOR with the address, additive sum and
  even *no* checksum byte all get the same NAK). So the refusal is not the checksum and not the
  framing of it. The `-Probe` switch on `tools\ftdi-flash.ps1` runs the discriminating experiments
  (4/16/64/256-byte blocks against flash, and a write to SRAM at `0x20000000` as the control - a real
  ST loader accepts a RAM write), and it also shows the second half of the problem: this loader drops
  out of command mode very easily, so every phase needs `0x7F` re-sync, a liveness `GET`, and a pause.
* `0x73` write-unprotect answers **ACK**, and the chip then **resets itself** a moment later (option
  bytes are being rewritten) - which looked like a dead loader until a 600 ms pause + re-sync was added.


## 0.3 Keil → one flashable image


```
Keil: project firmware\app\lcdnode.uvprojx  →  Build           →  firmware\app\out\lcdnode.hex
merge:  tools\mk-flash-image.ps1 -Boot firmware\boot\out\boot.hex -App firmware\app\out\lcdnode.hex `
                                 -Out firmware\out\lcdnode-full-v2.1.hex -Bin firmware\out\lcdnode-full-v2.1.bin
flash:  tools\lcd-flash-stm32flash.ps1 -Image firmware\out\lcdnode-full-v2.1.bin -Port COM5   (BOOT0 = 1)
```

The image name carries the version on purpose (`...-v2.1.bin`): on a bench with several builds around,
the file that goes on the node has to be identifiable at a glance — `V2.1` = the build with the
Mini-USB CDC port.

The merge tool refuses an application that does not start at `0x08002000` (that is where the
bootloader jumps) and refuses overlapping images, so a wrong IROM setting in Keil cannot reach the
chip unnoticed. `-DryRun` on the flash tool checks the image and the port before touching anything.

## 1. ST's ROM bootloader over UART — works today, nothing to write, no probe

| item | value |
|---|---|
| pins | PROGRAM header: **TXD = PA9**, **RXD = PA10**, GND, plus BOOT0 and RESET to get into the loader |
| setting | BOOT0 = 1 while RESET is released → the chip runs the **system memory** bootloader |
| serial | USART1, **8 data + EVEN parity + 1 stop (8E1)**, auto-baud up to 115200 (some parts 230400) |
| tool | `stm32flash -w Display.bin -v -g 0x0 COM3` or STM32CubeProgrammer (UART mode) |

This is the **factory path**: it needs a real BOOT0 high, i.e. a jumper/plug on the header, so it is
for the bench, not for a panel already on the wall. It also means a €3 USB-TTL adapter is enough to
program the board — no ST-Link.

## 2. Our own bootloader over UART — the field path (recommended)

Because the same two wires (PA9/PA10) are the node's debug UART, a bootloader we write can accept an
image over them **at the app's own 2 Mbaud**, which is fast:

| image size | at 115200 (ROM loader) | at 2 000 000 (our loader) |
|---|---|---|
| 40 KB app, wire only | ≈ 3.6 s | ≈ 0.2 s |
| 40 KB app, incl. flash erase | ≈ 5–7 s | ≈ 1.5–2 s |

How it works: a 2-byte flag in the config page says "stay in boot"; the app sets it when asked
(a serial command, or an `APPLY` command over CAN) and resets; the bootloader then either
(a) waits for an image on the UART, or (b) copies an image that was previously staged in the **NAND**
and verifies it before jumping. No BOOT0, no jumper, no probe — just a cable (or nothing at all, if
staged over CAN).

Cost: the bootloader lives in flash, so the split has to be decided now — with 64 KB total:

```
0x08000000  bootloader   8 KB    (UART/CAN image receive + copy + CRC + jump)
0x08002000  application  ≤ 48 KB (renderer, protocol, NAND store)
0x0801F000  config page  4 KB    (vendor struct + our fields + the "stay in boot" flag)
```

## 3. Over CAN only — no cable at all

The same image can be streamed on `0x2A0`, staged in the NAND by the app, then copied by the
bootloader at the next reset. Slowest (≈ 40 s for 40 KB at 100 kbit/s) and it needs a working app to
receive it, but it is the only route that needs no physical access whatsoever.

## Recommendation

Write the new firmware **split from day one** (8 KB boot / ≤48 KB app) even though we flash the first
node with route 1 over UART. Retrofitting a bootloader later means re-laying the flash map and
re-flashing every node by hand; deciding now costs nothing and gives UART + CAN updates forever.
