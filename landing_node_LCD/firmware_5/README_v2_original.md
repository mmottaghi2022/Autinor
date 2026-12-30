# firmware — the new LCD node images

Two images, one decision that has to be respected by both: the flash split in
`boot\flashmap.h`.

```
0x08000000  bootloader      8 KB   boot\boot.c        (UART OTA + jump)
0x08002000  application   ≤ 47 KB  app\*.c            (renderer + CAN protocol + NAND store)
0x0801F000  config page      1 KB  (vendor config.c keeps using it)
```

## Keil targets

The vendor project (`5inch display ips\Display5inch-Firmware 1398-11-08\Display.uvproj`) already has
the STM32F10x library tree, the startup file and the debugger settings. Add **two targets** to it:

| target | source | IROM1 | notes |
|---|---|---|---|
| `boot` | `boot\boot.c` | `0x08000000`, size `0x2000` | no library needed, no interrupts |
| `app` | everything else (vendor + our modules) | `0x08002000`, size `0xBC00` | must set `SCB->VTOR = 0x08002000` in its init |

The vendor's `SystemInit()` in `main.c` currently writes `SCB->VTOR` for a 0x08000000 image; change
that one line to

```c
SCB->VTOR = 0x08002000UL;      /* the application now lives after the 8 KB bootloader */
```

and the interrupt table follows the split. `Display.hex` (the untouched vendor image) stays as the
rollback build: flashing it over the ROM loader restores the original picture player.

## Build order

1. `boot` → flash once (ROM loader, `tools\lcd-flash-uart.ps1 -RomBoot`, or SWD if the pads are
   accessible).
2. `app` → `tools\lcd-flash-uart.ps1 -Port COMx -Image app.bin` (2 Mbaud, ~0.4 s for 40 KB).
3. From then on: `app` updates over UART, layouts/fonts/labels over CAN
   (`docs\lcd-node-protocol.md`), and the vendor picture mode stays reachable with `APPLY 4`.

## After moving the tree to another machine

Two things do not travel with a copy, and both used to show up as a confusing compile error:

| what | what happens | fix |
|---|---|---|
| `firmware\vendor-cmsis` | it is a **directory junction** to `5inch display ips\Display5inch-Firmware 1398-11-08\Libraries\CMSIS`, so a copy/ZIP/git clone leaves an **empty folder** and every build stops at `board.h:13:10: fatal error: stm32f10x.h: No such file or directory` | `powershell -File landing_node_LCD\firmware\link-cmsis.ps1` (idempotent; `-Check` = exit 1 if the link is dead). `build.ps1` and `build-boot.ps1` run it themselves when the header is missing |
| the toolchain | `tools\gcc-arm\...` must be present; nothing is installed globally | copy `tools\gcc-arm` with the tree |

Every script here derives the repo root from `$PSScriptRoot` (no `D:\Projects\Autinor` anywhere), so a
different drive letter or folder name needs no edit. Verify a new machine with:

```
powershell -File landing_node_LCD\firmware\link-cmsis.ps1 -Check
powershell -File landing_node_LCD\firmware\boot\build-boot.ps1     # boot.bin 1716 B
powershell -File landing_node_LCD\firmware\app\build.ps1           # merged lcdnode-full-v<ver>.bin
```

The logs land in `tools\out\` (`build-boot.txt`, `build.txt`, `merge.txt`, `cmsis-link.txt`).

## What is left to write

| file | state |
|---|---|
| `boot\flashmap.h` | done — the memory split + the OTA protocol constants |
| `boot\boot.c` | done — 2 Mbaud receiver, CRC, page writer, jump |
| `app\map.c` | next — CREP code → (layout, text) |
| `app\layout.c` | next — LYT1 renderer with dirty regions |
| `app\font.c` | next — FNT1 glyph blit |
| `app\store.c` | next — NAND A/B slots |
| `app\proto.c` | next — `0x2A0`/`0x2A1` state machine |
| vendor `ican.c`, `crep.c`, `lcd_mem.c`, `config.c` | kept as they are |
