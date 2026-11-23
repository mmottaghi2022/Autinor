# UART flashing — our own bootloader (route 2) + the ROM loader fallback (route 1)

Two different things share the same two wires (`TXD = PA9`, `RXD = PA10`, on the `PROGRAM` XH-6
header). Keep them straight:

| | ROM bootloader (route 1) | our bootloader (route 2) |
|---|---|---|
| how it starts | **BOOT0 = 1** at reset | always runs first; jumps to the app after 300 ms |
| serial setting | **8 data + EVEN parity + 1 stop**, ≤115200 | **8N1** at **2 000 000** (the app's own rate) |
| tool | `stm32flash`, STM32CubeProgrammer | `tools\lcd-flash-uart.ps1` |
| purpose | factory + unbrick (always works, ROM code) | normal field update, no jumper |

---

## 1. Flash map (decided once, in `firmware\boot\flashmap.h`)

```
0x08000000  bootloader      8 KB   image receive (UART) + CRC + flash write + jump
0x08002000  application   ≤ 47 KB  renderer + CAN protocol + NAND store
0x0801F000  config page     1 KB   vendor ee_packet + our fields + "stay in boot" flag
```

STM32F103R8 medium density: **1 KB pages**, so the app region is pages 8..30 and the config page is
page 31 (the vendor already uses `0x0801F000`, so that page is unchanged).

## 2. OTA protocol (8N1 @ 2 000 000)

All multi-byte fields little-endian. Every reply starts with the same 4-byte sync.

```
PC  -> boot : 55 AA 'U' 'P' 01 len32 crc32      open a transfer (len = image bytes)
boot -> PC  : 55 AA 'A' 'C' 01                  ready
PC  -> boot : len bytes                         the raw image, no framing
boot -> PC  : 55 AA 'O' 'K' 01                  CRC ok, flash written, app will start
              55 AA 'N' 'A' 01 err               failure (err: 1 len, 2 crc, 3 flash, 4 page)
```

* The bootloader waits **300 ms** for the first `0x55`; nothing arrives → it jumps to the app, so a
  normal power-up is not delayed noticeably. With the "stay in boot" flag set it waits **5 s**.
* CRC-32 (same polynomial as the designer/packer) is computed over the image bytes as they arrive,
  so no second pass and no RAM buffer for the whole image.
* Writing is page by page: erase page → program half-words → verify the last word. The app is only
  marked valid **after** the whole CRC matches, so a power cut during flashing leaves the bootloader
  in charge (the panel shows nothing, but the board is recoverable).
* The bootloader never erases its own region or the config page.

## 3. How the app asks for an update

`APPLY` command `6` over CAN (or the character `!` on the UART) sets the "stay in boot" flag in the
config page and resets. Next start the bootloader waits 5 s for an image; if none arrives it clears
the flag and starts the old app, so a forgotten update cannot brick a lift.

## 4. Flashing with a USB-TTL adapter

Wiring (XH-6 `PROGRAM`, or the same pins on the board):

```
adapter GND  -> header GND
adapter TXD  -> header RXD      (PA10 of the node)
adapter RXD  -> header TXD      (PA9  of the node)
adapter 3V3  -> header VUSB     (only if the board is not otherwise powered)
```

```powershell
# normal update, our bootloader, 2 Mbaud
powershell -File landing_node_LCD\tools\lcd-flash-uart.ps1 -Port COM3 -Image Display.bin

# check the file and the timing without touching the board
powershell -File landing_node_LCD\tools\lcd-flash-uart.ps1 -Image Display.bin -DryRun

# first flash / recovery: the factory ROM loader, BOOT0 high, 8E1
powershell -File landing_node_LCD\tools\lcd-flash-romloader.ps1 -Port COM3 -Image boot.bin
powershell -File landing_node_LCD\tools\lcd-flash-romloader.ps1 -Image boot.bin -DryRun
```

### The vendor's own programmer confirms this path

`can IO landing node\Programmer 1400-08-20\Programmer20-8-1400.exe` (107 KB) is a .NET assembly whose
strings give it away: `FTD2XX_NET`, `FT_OPEN_BY_SERIAL_NUMBER`, `FT_PARITY_EVEN`, `STM32_CMD_INIT`,
`stm32_send_command`, `SendMemCommand`, `STM32_ACK` / `STM32_NACK`, `BOOT_MODE`, `fl_end`. So Autinor
flashes these F103 nodes **through the FTDI adapter, speaking the ST ROM bootloader** - exactly the
route above, only behind a GUI (and with a keypad form for the node address).

Two consequences:

* the adapter must be a **genuine FTDI** part for their tool, because it talks D2XX and not a COM
  port; **installing the FTDI CDM package gives both** things at once - the virtual COM port for
  `lcd-flash-*.ps1` *and* `ftd2xx.dll` for the vendor EXE;
* our tools do the same protocol over the COM port, so we are not dependent on their EXE (or on a
  specific adapter brand) once the driver is installed.

## 5. Why 2 Mbaud is the number to aim for

| image | @115200 (ROM loader) | @2 000 000 (ours) |
|---|---|---|
| 40 KB, wire time | ≈ 3.6 s | ≈ **0.2 s** |
| 40 KB, realistic total | ≈ 5–7 s | ≈ **1.5–2 s** |

The realistic number is dominated by **flash**, not by the wire: a medium-density F103 erases a 1 KB
page in ~20–40 ms, so 40 pages cost ~1–1.5 s whatever the baud rate. That is still fast enough to
re-flash a node while somebody walks to the landing door, and it is 3–4× better than the ROM loader
(which also cannot use our 2 Mbaud).
