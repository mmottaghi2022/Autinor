# firmware_4 — Mini-USB disabled in production (`ENABLE_MINI_USB`): audit + change report

**Date:** 2026-12-16
**Scope:** `landing_node_LCD/firmware_4` (V4.0 tree), `firmware_4/app/*`, `firmware_4/out/*`, `firmware_4/VERSION.md`
**Baseline:** branch `fix/v36-nand-can-flow-control`, git HEAD `b3e7a5e916d6bb4c40b25209972f0e3beed68f73b3e7a5e`
**Not done:** nothing committed, staged, pushed, flashed; no COM port, CAN frame or NAND access; no
`git reset/checkout/clean/stash/rebase`.

---

## 0. Answers at a glance

| question | answer |
|---|---|
| switch | `ENABLE_MINI_USB` in `app/app.h`, **default 0** |
| who forces it in production | `build.ps1` adds `-DENABLE_MINI_USB=0` when the switch is not named (recorded in the `argv:` line of `out\build.txt`) |
| production (0) build | **OK** — FLASH 43 144 B, RAM 13 328 B; merged 500 kbit/s `out\lcdnode-full-v4.0.bin` 51 336 B `28619F7C…A8E2` |
| legacy (1) build | **OK** — FLASH 51 432 B, RAM 17 720 B; merged `out\lcdnode-full-v4.0-usb-500k.bin` 59 624 B `4E1CE9D3…F2D1` — **byte-identical to the image built before this change** |
| cost of the port | 8 288 B flash / 4 392 B RAM |
| CAN1 RX0 vector | present in both: table entry for IRQ 20 → `USB_LP_CAN1_RX0_IRQHandler`+1 (checked in the binary) |
| CAN receive path | `fifo_drain`, `ICAN_Service`, `ICAN_Init`, `ICAN_Send`, `ican_tx`, `ICAN_Pop`, `ICAN_EnsureReady`, `ican_ring_push`, `ican_ring_pop`, `ICAN_SetRate.part.0` — **instruction-for-instruction identical** in the two builds |
| shared vector with USB off | `USB_LP_CAN1_RX0_IRQHandler` = `s_irqCount++` + `b.w fifo_drain`, 8 instructions; no `bl USB_IrqHandler` |
| USB code in the production image | none — 0 of 19 checked USB/MSC/DISK symbols in the map, no `usb.o`/`msc.o`/`disk.o` object in it |
| USB sources | all kept: `usb.c`, `usb.h`, `msc.c`, `msc.h`, `disk.c`, `disk.h` in the tree; compiled and unchanged in behaviour by `ENABLE_MINI_USB=1` |
| automated check | `build.ps1`: the three sources are dropped from the link when the switch is 0 (**a stray `USB_*` call is a link error**) and a post-link map check fails the build if a USB/MSC/DISK symbol is present or `USB_LP_CAN1_RX0_IRQHandler`/`fifo_drain` is missing |
| Mini-USB pin-out | confirmed from the schematic: **PA11 = USB_DM (pin 44, R45 27 Ω → USB.2 D−)**, **PA12 = USB_DP (pin 45, R48 27 Ω → USB.3 D+, R47 1.5 K↑ to VDD)**; now also in `board.h` (`PIN_USB_DM` 11, `PIN_USB_DP` 12) |

---

## 1. Original USB execution paths (before the change)

Everything below was read from the current sources, not from earlier audits.

### 1.1 The resources the port owns

| resource | where | note |
|---|---|---|
| pins **PA11 = D−, PA12 = D+** | `usb.c:874-880` (`USB_Init`) | written as CRH nibbles 12 and 16, driven open-drain for the SE0 disconnect, then AF push-pull. `board.h` had no entry for them before this change |
| `RCC->APB1ENR USBEN` | `usb.c:859` | USB clock; `USBPRE` (CFGR bit 22) checked at `usb.c:856` |
| USB registers `0x40005C00` (EPnR, CNTR, ISTR, FNR, DADDR, BTABLE) and PMA `0x40006000` | `usb.c:48-49`, `usb.c:31-46` | only touched by `usb.c` |
| **interrupt 20 = `USB_LP_CAN1_RX0_IRQn`** | enabled in `ican.c:384-386` (for CAN) and again in `usb.c:895-896`; serviced by `ican.c:570` `USB_LP_CAN1_RX0_IRQHandler` | **shared with CAN1 RX0** — the one real coupling point |
| endpoints | `usb.c` (EP0 control, EP1 IN/EP2 OUT CDC, EP4 IN / EP5 OUT Mass Storage; BTABLE 0, layout comment `usb.c:103`) | descriptors incl. the CDC + MSC function descriptors are `usb.c` data |
| NAND blocks **512 … 577** (FAT volume + relocation pool + 2 metadata blocks) | `disk.h:53-60`, `disk.c` | `DISK_FIRST_BLOCK` 512 — above the object store; `ota_layout_guard.c` statically asserts the ranges do not overlap |

### 1.2 The call graph before the change

```
main.c
  ├─ USB_Init()                         main.c:299   (after the banner, before CFG_Load/LCD_Init)
  ├─ USB_IsUp() → "usb: ready/off"      main.c:302
  ├─ DISK_Init()                        main.c:369   mounts or FORMATS the FAT12 volume in NAND 512+
  ├─ DISK_DbgPrint()                    main.c:445
  └─ while(1): USB_Poll()               main.c:510
                 ├─ usb_tx_kick()             (CDC IN pipe)
                 ├─ MSC_Poll()                msc.c:269 → DISK_Flush(), DISK_DirList(), DISK_Write()
                 ├─ usb_msc_kick() → MSC_TxGet() → DISK_Read()   (NAND work, main loop only)
                 └─ usb_msc_rx_arm() → MSC_RxReady()

USB_LP_CAN1_RX0_IRQHandler (ican.c:564)
  ├─ USB_IrqHandler()                   usb.c:764  (EP0 setup, EP2 OUT CDC → ring, EP4/EP5 → MSC_TxDone/MSC_RxPacket)
  └─ fifo_drain()                       ican.c     (the CAN FIFO0 consumer)

PROTO_Poll (proto.c:2120)
  ├─ UART_Available()/UART_ReadByte()   carrier 1 (USART1)
  ├─ USB_Available()/USB_ReadByte()     carrier 2 — the same parser
  └─ PROTO_PollCan()                    carrier 3 (CAN)

send_frame (proto.c:289)
  ├─ ICAN_Send(ID_DOWN, f)              the bus answer (first, V3.3)
  ├─ UART_SendByte/ UART_Send           the 0xA5 frame on the PROGRAM lead
  └─ USB_WriteAll(wire, 9, 50)          the same frame on the Mini-USB — up to 50 ms blocking wait

uart.c  UART_Debug / UART_DebugNum / UART_DebugHex → USB_SendStr / USB_SendNum   (second console sink)
lcd.c:589  USB_SendStr("slow-mode done");  lcd.c:709  USB_SendStr("pattern ok")
proto.c:1528  'U' → USB_SendStr("U OK");   proto.c:1654  'Q' → USB_DbgPrint()
layout.c:1055/1063  LAYOUT_Background → DISK_PaintBackground(index / 0)   (BGn.BIN from the FAT volume)
```

### 1.3 Who else depends on `disk.c` / `usb.c` / `msc.c`?

| module | dependency on the USB files | conclusion |
|---|---|---|
| `layout.c` | `DISK_PaintBackground()` — the "background is a file on the USB volume" feature | USB-only feature → guarded by the switch |
| `store.c` | `#include "disk.h"` for **`DISK_FIRST_BLOCK` only** (a constant: the store must stop below the volume) | compile-time constant, no link dependency — `disk.h` stays |
| `ota_layout_guard.c` | `#include "disk.h"` for `DISK_*_BLOCK` constants (`#if DISK_LAST_BLOCK >= OTA_AREA_BLOCK`, ...) | compile-time only — `disk.h` stays |
| `ican.c` | `USB_IrqHandler()` in the shared vector | guarded by the switch; the vector keeps its name |
| `proto.c`, `uart.c`, `lcd.c`, `main.c` | `USB_*` calls | guarded by the switch |

**No non-USB feature needs `disk.c`'s code.** The constants in `disk.h` are still needed by `store.c` and
`ota_layout_guard.c`, and the header is kept untouched.

### 1.4 The shared vector and CAN reception

`USB_LP_CAN1_RX0_IRQn` (20) is one vector for CAN1 RX0 and the USB low-priority events on this part.
Before the change the handler called `USB_IrqHandler()` first and `fifo_drain()` second
(`ican.c:564-569`). With USB compiled out:

* the USB peripheral is never clocked (`USBEN` never set) and `CNTR` is never written, so the only source
  for IRQ 20 is CAN1 RX0;
* the handler still is the strong symbol `USB_LP_CAN1_RX0_IRQHandler` (the name the Cortex-M vector table
  carries for IRQ 20) and still ends in `fifo_drain()`;
* `fifo_drain()`, `ICAN_Service()` (the main-loop fallback drain) and the ring functions are byte-identical
  to the USB build — see §5.

`send_frame()` no longer has any wait in front of `ICAN_Send()`: the CAN answer was already first (V3.3),
now the 50 ms `USB_WriteAll()` behind it is gone too.

### 1.5 The Mini-USB connector in the board pin-out (asked explicitly)

| connector pin | net | MCU pin | evidence |
|---|---|---|---|
| USB.2 | `USB_DM` (unnamed at the connector, `R45.1–USB.2`) | **PA11**, U1 pin **44**, via `R45` 27 Ω | `docs\hw\netlist-Display.txt:54` (`U1.44 PA11 USB_DM R45.2`), `:119`; `docs\hw\pinout-hardware-vs-firmware.md` §1 (pin 44), §2.3, §4 |
| USB.3 | `USB_DP` | **PA12**, U1 pin **45**, via `R48` 27 Ω; `R47` 1.5 K pull-up to VDD on the MCU side | netlist `:55`, `:120`; pinout doc §2.3 |
| USB.1 | `VUSB` (VBUS 5 V, also `PROGRAM.6`, `C13`, `D6`) | — | netlist `:125`, `:157` |
| USB.5 / 6–9 | GND / shield | — | netlist `:161-165` |

`docs\hw\pinout_check.py` already carries these two lines (`(11,'A','USB_DM','usb.c')`, `(12,'A','USB_DP','usb.c')`),
so the 34/34 pin check covers them. What was missing was the pin-out in the firmware's own `board.h`; it
now has `PIN_USB_DM 11` / `PIN_USB_DP 12` with the schematic reference, and `usb.c` builds its CRH writes
from those macros instead of the literals `<< 12` / `<< 16` (same bits — the `ENABLE_MINI_USB=1` image is
byte-identical to the old one, §4).

Note the pins are **not** CAN: CAN1 is remapped to PB8/PB9 (`ican.c`, `AFIO->MAPR`), which is why PA11/PA12
are free for the USB device peripheral.

---

## 2. Changed files and exact changes

Every change is inside the new switch or is DIAG-only. `usb.c`, `usb.h`, `msc.c`, `msc.h`, `disk.c`,
`disk.h` are **not deleted**; `usb.c` gets one cosmetic edit (§2.10).

| # | file | change |
|---|---|---|
| 1 | `app/app.h` (`:12-29`) | new **build-options block**: the `ENABLE_MINI_USB` comment + `#ifndef ENABLE_MINI_USB / #define ENABLE_MINI_USB 0 / #endif` |
| 2 | `app/board.h` (`:124-133`) | new **Mini-USB pin-out block**: `PIN_USB_DM 11`, `PIN_USB_DP 12` with the schematic references |
| 3 | `app/build.ps1` (`:102-120`) | reads the switch out of `-Define`; when it is absent adds `-DENABLE_MINI_USB=0` to the compiler line and logs `defines: ENABLE_MINI_USB=0 (production default - Mini-USB off)`; removes `usb`, `msc`, `disk` from `$srcs` unless the value is `1`; logs `mini-usb: ENABLE_MINI_USB=<v> -> sources ...` |
| 4 | `app/build.ps1` (`:185-212`) | **post-link static guard** (§8) |
| 5 | `app/ican.c` (`:8-10`, `:565-576`) | `#if ENABLE_MINI_USB` around `#include "usb.h"` and around `USB_IrqHandler()` in `USB_LP_CAN1_RX0_IRQHandler`; the vector name and the `fifo_drain()` call are untouched |
| 6 | `app/main.c` (`:22-25`, `:301-313`, `:379-384`, `:459-461`, `:526-529`) | includes of `usb.h`/`disk.h` guarded; `USB_Init()` + `usb: ready/off` print; `DISK_Init()` + `disk: ok` print; `DISK_DbgPrint()`; `USB_Poll()` + `loop: usb ok` trace. With the switch at 0 the boot says `usb: off (ENABLE_MINI_USB=0)` and `disk: off (ENABLE_MINI_USB=0) - no USB volume` |
| 7 | `app/proto.c` (`:23-25`, `:293-295`, `:316-324`, `:1535-1537`, `:1663-1665`, `:2147-2152`) | include guarded; `uint8_t wire[9]` and the `USB_WriteAll(wire, 9, 50)` block in `send_frame()`; `USB_SendStr("U OK")` in the `'U'` console key; `USB_DbgPrint()` in `'Q'`; the `while (USB_Available()) proto_byte(USB_ReadByte());` carrier in `PROTO_Poll()` |
| 8 | `app/uart.c` (`:7-9`, `:95-97`, `:123-125`, `:151-153`) | include guarded; `USB_SendStr`/`USB_SendNum` mirrors in `UART_Debug`, `UART_DebugNum`, `UART_DebugHex` |
| 9 | `app/lcd.c` (`:7-9`, `:591-593`, `:713-715`) | include guarded; `USB_SendStr("slow-mode done")`, `USB_SendStr("pattern ok")` |
| 10 | `app/layout.c` (`:1053-1071`) | `#if ENABLE_MINI_USB` around both `DISK_PaintBackground()` calls in `LAYOUT_Background()`; comment says why |
| 11 | `app/usb.c` (`:51-54`, `:874-882`) | `USB_DM_CRH` / `USB_DP_CRH` derived from `PIN_USB_DM`/`PIN_USB_DP`; the two CRH writes and the `BRR` write use them (same bits) |
| 12 | `firmware_4/VERSION.md` | new top section: the switch, the file list, the build commands, the two image hashes |
| 13 | `firmware_4/out/*`, `firmware_4/app/out/*` | rebuilt (production, USB off) + new named copies `-nousb-500k` and `-usb-500k`; `build.txt` / `merge.txt` are the production build's logs |
| 14 | `work/v36/MINI_USB_DISABLE_AUDIT.md` | this report |

Nothing else was touched: no CAN file changed (`ican.c` only gains the `#if` around the USB call), no
protocol logic, no ring buffer, no rate table, no timing constant.

---

## 3. The feature switch

```c
/* app/app.h, lines 12-29 */
/* ENABLE_MINI_USB -- the Mini-USB port: the CDC console and the USB Mass Storage volume
 * (usb.c + msc.c + disk.c; PA11 = D-, PA12 = D+ ...).  0 PRODUCTION / 1 legacy. */
#ifndef ENABLE_MINI_USB
#define ENABLE_MINI_USB     0
#endif
```

* **default 0 in the header** — a build that never mentions the switch (Makefile, Keil project, a stray
  direct `gcc` call) gets the production behaviour.
* **explicit in the production build** — `build.ps1` appends `-DENABLE_MINI_USB=0` to `$common` unless
  `-Define` names the switch, so the compiler line recorded in `out\build.txt` (`argv:`) shows it:

  ```
  defines: CAN_RATE_KBPS=500
  defines: ENABLE_MINI_USB=0 (production default - Mini-USB off)
  mini-usb: ENABLE_MINI_USB=0 -> sources main app lcd nand store font layout map proto ican ican_ring uart uio crep config menu crc32 uid ota_layout_guard
  ```
* **legacy**: `& firmware_4\app\build.ps1 -Define @('ENABLE_MINI_USB=1','CAN_RATE_KBPS=500')` →
  `defines: ENABLE_MINI_USB=1 CAN_RATE_KBPS=500`, sources include `usb`, `disk`, `msc`.
* `ENABLE_MINI_USB` passes build.ps1's define audit (the name is referenced in `app/*.c|*.h`).
* all decisions are `#if` — there is no runtime branch, no flag and no dead code left in the production
  binary.

---

## 4. Production and legacy build results

Toolchain: arm-none-eabi-gcc 13.2.1 (`tools\gcc-arm\…13.2.Rel1-mingw-w64-i686-arm-none-eabi`), the same
`-Os -g3 -std=gnu99 -DSTM32F10X_MD` flags as always. Logs: `firmware_4\out\build.txt` (the production
build, current) — the legacy log and both transcript copies were kept in `C:\Temp\build_usb1.txt` /
`build_usb0_final.txt`.

| | **production** `ENABLE_MINI_USB=0` | **legacy** `ENABLE_MINI_USB=1` |
|---|---|---|
| command | `build.ps1 -Define @('CAN_RATE_KBPS=500')` | `build.ps1 -Define @('ENABLE_MINI_USB=1','CAN_RATE_KBPS=500')` |
| defines line | `CAN_RATE_KBPS=500` + `ENABLE_MINI_USB=0 (production default - Mini-USB off)` | `ENABLE_MINI_USB=1 CAN_RATE_KBPS=500` |
| sources | main app lcd nand store font layout map proto ican ican_ring uart uio crep config menu crc32 uid ota_layout_guard (19) | the same + `usb`, `disk`, `msc` (22) |
| compile | all `ok`, no errors | all `ok`, no errors |
| link | **ok**, no undefined symbols | **ok**, no undefined symbols |
| `arm-none-eabi-size` | text 43 092 · data 52 · bss 13 284 · dec 56 428 | text 51 376 · data 56 · bss 17 672 · dec 69 104 |
| FLASH (55 KB) | **43 144 B (76.61 %)** | **51 432 B (91.32 %)** |
| RAM (20 KB) | **13 328 B (65.08 %)** | **17 720 B (86.52 %)** |
| `app\out\lcdnode.bin` / `.hex` | 43 144 / 121 439 B | 51 432 / 144 749 B |
| merged image `out\lcdnode-full-v4.0…` | `lcdnode-full-v4.0.bin` **51 336 B** (also saved as `…-nousb-500k`) | `…-usb-500k.bin` **59 624 B** |
| merged SHA-256 | `28619F7C5C8561E9F25DE74768FEE65AE652D1B63B64BF34D178A02BA2F5A8E2` | `4E1CE9D39A0841392200A4C8BC58B635B188AAF920288887B84FC0A9EEF9F2D1` |
| merged `.hex` SHA-256 | `A824618CEE729BB31E34C3A8684DBB94599BE666C029E2A892A12E0FC3680FB3` (126 215 B) | `156CB9EBBE266B0871387F4AB801A01A69F530CBDB1BEDD0CBE0252C4A645183` (149 525 B) |
| post-link guard | `--- mini-usb guard ok: no USB/MSC/DISK symbol in the image, USB_LP_CAN1_RX0_IRQHandler + fifo_drain present ---` | not applicable (guard runs for 0 only) |

**The legacy image is the pre-change production image byte for byte** (`4E1CE9D3…`, 59 624 B — the V4.0
500 kbit/s image built earlier today and flashed to the bench node). Switching the port back on therefore
reproduces the old firmware exactly; nothing but the switch differs.

The production build is deterministic: every production run (12:28:16, 12:30:07, 12:35:41 with
`-Verbose2` / `-Wall -Wextra`, and the last one after the `uart.c` warning fix) produced the same
`28619F7C…` / 51 336 B; the legacy build reproduced `4E1CE9D3…` / 59 624 B on each of its runs.
Compiler warnings with `-Wall -Wextra`: the pre-existing ones only (`lcd.c` sign-compare + 2 unused
functions, `store.c` sign-compare, `ican.c` comment, `menu.c` unused function) — the one warning this change
had introduced (`uart.c` `keep` variable unused when `ENABLE_MINI_USB=0`, in `UART_DebugNum`) is fixed by
putting that declaration inside the switch as well.

Files left in `firmware_4\out\` after this task:

| file | bytes | SHA-256 | what |
|---|---|---|---|
| `lcdnode-full-v4.0.bin` / `.hex` | 51 336 / 126 215 | `28619F7C…` / `A824618C…` | **production, V4.0, 500 kbit/s, Mini-USB off** |
| `lcdnode-full-v4.0-nousb-500k.bin` / `.hex` | 51 336 / 126 215 | same | the same image under a telling name |
| `lcdnode-full-v4.0-usb-500k.bin` / `.hex` | 59 624 / 149 525 | `4E1CE9D3…` / `156CB9EB…` | legacy `ENABLE_MINI_USB=1` (== the pre-change production image) |
| `lcdnode-full-v4.0-500k.bin` / `.hex` | 59 624 / 149 525 | `4E1CE9D3…` / `156CB9EB…` | the earlier copy of the same pre-change image (untouched) |
| `lcdnode-full-v4.0-diag-500k.*`, `lcdnode-full-v4.0-diag2-500k.*` | 62 572 / 62 548 | `CDEDF8EA…` / `1D9C9DDE…` | the two DIAG bench images of the CAN investigation (untouched) |

`firmware_4\app\out\*` and `out\build.txt` / `out\merge.txt` belong to the **production** (USB off) build,
because that was built last.

---

## 5. CAN interrupt and receive-path verification

Everything below was measured on the two ELF files of §4 (`C:\Temp\v40_usb0_lcdnode.{elf,map,bin}` and
`…usb1…`, script `C:\Temp\usb_verify.ps1`, results `C:\Temp\usb_verify.txt`). The "legacy" (`usb1`) binary is
the pre-change production image (§4), so it is the before/after reference.

### 5.1 The vector table still routes IRQ 20 to the CAN handler

Read as a 32-bit word at byte offset `(16 + 20) × 4 = 0x90` of the app binary, compared with the symbol
address in the linker map (+1 for the Thumb bit):

| image | vector[IRQ 20] | `USB_LP_CAN1_RX0_IRQHandler` in the map | result |
|---|---|---|---|
| `ENABLE_MINI_USB=0` | `0x080092B5` | `0x080092B4` | **ok** |
| `ENABLE_MINI_USB=1` | `0x080093AD` | `0x080093AC` | **ok** |

### 5.2 The handler itself (`objdump -d`)

`ENABLE_MINI_USB=0` — 8 instructions, `s_irqCount++` then a tail branch into `fifo_drain`:

```
ldr   r2, [pc, #12]      @ counter address
ldrh  r3, [r2, #0]
adds  r3, #1
uxth  r3, r3
strh  r3, [r2, #0]
b.w   fifo_drain
```

`ENABLE_MINI_USB=1` — 10 instructions, the same plus `bl USB_IrqHandler`:

```
ldr   r2, [pc, #20]
push  {r3, lr}
ldrh  r3, [r2, #0]
adds  r3, #1
uxth  r3, r3
strh  r3, [r2, #0]
bl    USB_IrqHandler
ldmia.w sp!, {r3, lr}
b.w   fifo_drain
```

### 5.3 The FIFO0 path is instruction-for-instruction identical

Both ELFs disassembled, per-function instruction text compared after removing absolute addresses
(`0x08xxxxxx` / bare 5–8-digit hex) from the operands; instruction count compared as well:

| function | usb0 (USB off) | usb1 (USB on) | identical |
|---|---|---|---|
| `fifo_drain` (FIFO0 → ring, the ISR body) | 62 | 62 | **yes** |
| `ICAN_Service` (main-loop drain, PRIMASK section) | 27 | 27 | **yes** |
| `ICAN_Init` | 119 | 119 | **yes** |
| `ICAN_Send` | 17 | 17 | **yes** |
| `ican_tx` (mailbox wait / NART) | 70 | 70 | **yes** |
| `ICAN_Pop` | 20 | 20 | **yes** |
| `ICAN_EnsureReady` (V3.5 retry) | 68 | 68 | **yes** |
| `ican_ring_push` | 69 | 69 | **yes** |
| `ican_ring_pop` | 21 | 21 | **yes** |
| `ICAN_SetRate.part.0` | same | same | **yes** |

Whole-ELF comparison: **208 functions exist in both, 198 have identical normalised disassembly, 10 differ**
— and the 10 are exactly the ones the switch touches or whose USB parameter goes away:

`LAYOUT_Background`, `LCD_SlowMode`, `LCD_TestPattern`, `main`, `PROTO_Poll`, `send_frame`, `UART_Debug`,
`UART_DebugHex`, `UART_DebugNum`, `USB_LP_CAN1_RX0_IRQHandler`.

No function of `ican.c`'s receive path is in that list. Only in `usb1`: 48 functions (the `usb.c`/`msc.c`/
`disk.c` code and the `disk.c` helpers `meta_*`, `relocate`, `get32`, `NAND_IsErased`). Only in `usb0`: none.
(`proto_byte` exists as a function in `usb1` only because with the USB loop gone GCC inlines its single
remaining call into `PROTO_Poll`; its source is untouched.)

Caveat of the method: normalising absolute addresses would hide a change that only alters an absolute
constant. The instruction counts match and the two handlers are listed above in full, so a control-flow
change in the receive path would not survive the check; a pure constant change inside `fifo_drain` is
covered by the source being untouched in that file's receive code.

Three public helpers — `ICAN_RxIrqSeen`, `ICAN_RxByPollSeen`, `ICAN_RingStats` — sit at address 0x0 with
their sections (0x14 / 0x14 / 0x54 B) in **both** maps: `--gc-sections` discards them in both builds (their
callers were inlined or compiled out before this task). Pre-existing, not caused by this change.

### 5.4 Symbol table

Checked in the two linker maps (present = `True`):

| symbol | `ENABLE_MINI_USB=0` | `ENABLE_MINI_USB=1` |
|---|---|---|
| `USB_Init`, `USB_Poll`, `USB_IrqHandler`, `USB_WriteAll`, `USB_SendStr`, `USB_SendNum`, `USB_Available`, `USB_ReadByte`, `USB_DbgPrint`, `USB_IsUp` | **absent ×10** | present ×10 |
| `MSC_Init`, `MSC_Poll`, `MSC_TxGet`, `MSC_RxPacket` | **absent ×4** | present ×4 |
| `DISK_Init`, `DISK_Read`, `DISK_Write`, `DISK_PaintBackground`, `DISK_DbgPrint` | **absent ×5** | present ×5 |
| `USB_LP_CAN1_RX0_IRQHandler` | **present** | present |
| `fifo_drain`, `ICAN_Service`, `ican_ring_push` | **present** | present |

The build's own guard (§8) reported the same on every production build.

### 5.5 Strings in the two app binaries

| string | usb0 | usb1 |
|---|---|---|
| `usb: off (ENABLE_MINI_USB=0)` | yes | no |
| `disk: off (ENABLE_MINI_USB=0)` | yes | no |
| `ready (Mini-USB CDC, 48 MHz)` | **no** | yes |
| `usb: host opened the port` / `usb: host closed the port` | **no** | yes |
| `disk: ok` | **no** | yes |
| `U OK` | yes | yes |

---

## 6. USB files remain available

All USB sources and headers are still in `firmware_4/app/` and were **not deleted**:

| file | state | compiled by `ENABLE_MINI_USB=1`? |
|---|---|---|
| `usb.c` (36.6 KB) | present; one cosmetic edit: PA11/PA12 literals → `PIN_USB_DM`/`PIN_USB_DP` macros (`usb.c:51-54`, `:874-882`) | yes |
| `usb.h` | present, untouched | (header) |
| `msc.c` (12.4 KB) | present, untouched | yes |
| `msc.h` | present, untouched | (header) |
| `disk.c` (18.0 KB) | present, untouched | yes |
| `disk.h` | present, untouched (still included by `store.c` / `ota_layout_guard.c` for its `DISK_*_BLOCK` constants) | (header) |

The CDC + Mass Storage implementation (descriptors, endpoints, PMA layout, the FAT12 volume and its
relocation scheme) is therefore reactivated by one switch and a rebuild; §4 shows that doing so returns
the previous production image bit for bit.

---

## 7. Flash / RAM comparison

| measure | legacy `ENABLE_MINI_USB=1` | production `ENABLE_MINI_USB=0` | change |
|---|---|---|---|
| FLASH used (build.ps1 memory usage) | 51 432 B (91.32 % of 55 KB) | **43 144 B (76.61 %)** | **−8 288 B** (−16.1 %) |
| RAM used | 17 720 B (86.52 % of 20 KB) | **13 328 B (65.08 %)** | **−4 392 B** (−24.8 %) |
| `.text` | 51 376 | 43 092 | −8 284 |
| `.data` | 56 | 52 | −4 |
| `.bss` | 17 672 | 13 284 | −4 388 |
| app `lcdnode.bin` | 51 432 | 43 144 | −8 288 |
| app `lcdnode.hex` | 144 749 | 121 439 | −23 310 |
| merged `lcdnode-full-v4.0*.bin` | 59 624 | 51 336 | −8 288 |
| merged `lcdnode-full-v4.0*.hex` | 149 525 | 126 215 | −23 310 |

The RAM saving is the USB rings + PMA shadow + `msc.c` sector buffers + `disk.c`'s `s_boot`/`s_fat`/`s_dir`/
`s_scratch`/`s_map` (all `static` in those three files).

---

## 8. Static automated check (prevent accidental reactivation)

Two mechanisms, both in `firmware_4/app/build.ps1`:

1. **Source exclusion** (`build.ps1:116-118`). With `ENABLE_MINI_USB` ≠ 1 the names `usb`, `msc`, `disk`
   are removed from `$srcs` before anything is compiled. Any unguarded `USB_*`/`MSC_*`/`DISK_*` call left in
   another file therefore fails at **link time** with an undefined reference — the port cannot come back
   silently.
2. **Post-link map guard** (`build.ps1:185-212`). After the link, with the switch at 0, the script reads
   `app\out\lcdnode.map` and fails the build (`--- MINI-USB GUARD FAILED (ENABLE_MINI_USB=0) ---`,
   `exit 1`) when
   * any of `\obj\usb.o`, `\obj\msc.o`, `\obj\disk.o` is in the image, or any of `USB_IrqHandler`,
     `USB_Init`, `USB_Poll`, `USB_WriteAll`, `USB_SendStr`, `USB_Available`, `USB_ReadByte`, `USB_DbgPrint`,
     `MSC_Init`, `MSC_Poll`, `MSC_TxGet`, `DISK_Init`, `DISK_Read`, `DISK_Write`, `DISK_PaintBackground`
     appears in it — **or**
   * `USB_LP_CAN1_RX0_IRQHandler` or `fifo_drain` is **missing** from it (the CAN receive path must be there).

   On success it writes one line into `out\build.txt`, seen in every production build here:
   `--- mini-usb guard ok: no USB/MSC/DISK symbol in the image, USB_LP_CAN1_RX0_IRQHandler + fifo_drain present ---`.

Both run on every plain build; there is no separate step to remember.

---

## 9. Residual risks and limitations

1. **`Makefile` and `lcdnode.uvprojx` are not maintained build paths.** `Makefile`'s `SRC` list is already
   stale (it lacks `ican_ring.c`, `uid.c`, `ota_layout_guard.c`, `usb.c`, `msc.c`, `disk.c` — it predates
   V3.x) and was not changed here. The Keil project still lists `usb.c`/`msc.c`/`disk.c`; with the header
   default of `ENABLE_MINI_USB=0` such a build would compile them but nothing would call them, and it would
   **not** run the map guard. Use `build.ps1` for anything that is flashed. (Stated, not fixed — out of scope.)
2. **Console text changed**: the boot prints `usb: off (ENABLE_MINI_USB=0)` instead of `usb: ready …`, and
   `disk: off (ENABLE_MINI_USB=0) - no USB volume` instead of `disk: ok`; the `Q` console key no longer
   prints the `usb:` line (`USB_DbgPrint` is USB-only). Nothing on the CAN side changes.
3. **The BGn.BIN-from-FAT background path is gone in production** (by design — the volume no longer exists).
   The stored `BGD1` object path in `LAYOUT_Background()` is untouched.
4. **The Mini-USB pins stay unconfigured**: PA11/PA12 keep their reset state (floating input); the board's
   1.5 K pull-up on D+ (R47) remains, so a PC sees at most an unenumerated pull-up. `RCC_APB1ENR_USBEN` is
   never set and `CNTR` is never written.
5. **Not verified on hardware.** Per the rules nothing was flashed, no COM port or CAN traffic was used. The
   production image `lcdnode-full-v4.0.bin` (`28619F7C…`) is built only; the bench node still runs the
   `lcdnode-full-v4.0-diag2-500k.bin` DIAG image of the CAN investigation. A boot-log capture
   (`usb: off (ENABLE_MINI_USB=0)` / `disk: off …` and a normal 1 Hz `v4.0 alive`) would be the first
   physical check when it is flashed.
6. **Disassembly comparison method** — see the caveat in §5.3 (address normalisation); the check is strong
   for control flow and instruction counts, weaker for a pure absolute-constant edit inside a function whose
   source did not change.
7. **`ICAN_RxIrqSeen`/`ICAN_RxByPollSeen`/`ICAN_RingStats` are GC-discarded in both builds** (pre-existing),
   so no claim is made about them.

---

## 10. Working tree and git state at the end of the task

* HEAD unchanged: `b3e7a5e916d6bb4c40b25209972f0e3beed68f73b3e7a5e` (branch `fix/v36-nand-can-flow-control`).
* Nothing staged, nothing committed, nothing pushed.
* The working tree was **already dirty** when this task started (this session's V4.0 bump, the DIAG builds,
  the uploader fixes, the `uart.c` DIAG guard, and unrelated pre-existing edits). All of it was preserved:
  no reset / checkout / clean / stash was used.
* Files edited **by this task**: `firmware_4/app/app.h`, `board.h`, `build.ps1`, `ican.c`, `main.c`,
  `proto.c`, `uart.c`, `lcd.c`, `layout.c`, `usb.c`; `firmware_4/VERSION.md`; `firmware_4/out/*` +
  `firmware_4/app/out/*` (rebuilt, new `-nousb-500k` / `-usb-500k` copies); new
  `work/v36/MINI_USB_DISABLE_AUDIT.md`.
* Untouched on purpose: `usb.h`, `msc.c`, `msc.h`, `disk.c`, `disk.h`, `ican_ring.c/.h`, the CAN timing and
  protocol code, `firmware_4/boot/*`, `tools/*`, `Lcd_node_gui/*`.
