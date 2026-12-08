# Phase 1 audit — facts checked against the source, not the comments

Scope: `firmware/` (the V2 line, currently **V2.56**) as the basis for `firmware_2/` (**V3.0**).
Every item below was verified by reading the file named; line numbers are from the V2 tree at the time of the
audit. Where documentation and source disagree, the source is treated as the truth.

## A. Flash configuration address mismatch — CONFIRMED, and it is a real bug

| where | says | verdict |
|---|---|---|
| `firmware/app/config.c:10` | `#define CFG_BASE 0x0800FC00UL` | **correct**: last 1 KB page of a 64 KB part |
| `firmware/app/linker.ld:5-7,21` | app `0x08002000..0x0800FBFF` (55 KB), settings page `0x0800FC00..0x0800FFFF` | consistent with `config.c` |
| `firmware/boot/flashmap.h:27` | `#define CONFIG_BASE_ADDR 0x0801F000UL` | **wrong**: past the end of 64 KB flash (a 128 KB part address) |
| `firmware/boot/flashmap.h:24` | `APP_MAX_SIZE = 47 KB` | **wrong**: smaller than the 55 KB the linker uses |

Consequence, not cosmetic: `boot.c` reads `CFG_W_FLAGS` (bit0 = stay in boot) through
`cfg_word()` from `CONFIG_BASE_ADDR + index*4`. The application writes that flag through `config.c` at
`0x0800FC00 + 65*4`. **The two addresses differ, so the bootloader has never seen the flag**: the documented
5 s "stay in boot" window (`OTA_WAIT_SYNC_STAY`, `flashmap.h:62`) could not happen. That is audit item C
answered by item A.

The 47 KB limit is a second, independent defect: a legitimate 47–55 KB image would be rejected with
`OTA_ERR_LEN` while the linker happily produced it.

Fixed in `firmware_2/boot/flashmap.h` (V3.0): `CONFIG_BASE_ADDR = 0x0800FC00`, `APP_MAX_SIZE = 55 KB`.
The configuration *format* is untouched — no migration needed, no vendor data moved.

## B. Bootloader update safety — CONFIRMED unsafe for power loss

`firmware/boot/boot.c:221-267` (`ota_receive`):

- erases and programs each 1 KB page **as the bytes arrive** (`:249-259`), i.e. *before* the CRC is known;
- checks the CRC only at the end (`:262-263`);
- on a timeout or CRC failure it returns to `main()` **with the application region already partly overwritten**.

`jump_to_app()` (`:270-285`) then accepts any image whose stack pointer is in SRAM and whose reset vector is
inside the app region. A half-written image satisfies both, so the bootloader can jump into a partial
application. The old application is already gone at that point.

This is the flaw the milestone names. It cannot be fixed by "check the CRC earlier" — the image is written
in place and there is nowhere else to put it, which is why the recovery strategy in
`v3-protocol-design.md` §4 is a decision the project has to take explicitly.

## C. Boot request flag — present in the application, invisible to the bootloader

- `APPLY_RESET` is `3` (`proto.h:33`) and `APPLY_WIPE` is `6` (`proto.h:34`, V2.54). A firmware-update
  preparation command must therefore be a **new** opcode; reusing 6 (as some notes suggested) would wipe the
  graphics pack instead of starting an update.
- The flag itself is only useful once item A is fixed: same page, same word, both sides.

## D. Application and bootloader size — built, measured, not quoted

| | used | region | headroom |
|---|---|---|---|
| application FLASH | **44 804 B** | 55 KB (`0xDC00`) | **11 516 B** |
| application RAM | **17 376 B** | 20 KB | **3 104 B** (84.8 %) |
| bootloader FLASH | see `firmware_2/out/build-boot.txt` | 8 KB | — |
| merged image (V2.56 field) | 52 996 B = 8 192 boot + 44 804 app | — | — |

Two things follow:

1. **Flash is not the binding constraint; RAM is.** 3 KB of SRAM is what an identity record, a session state
   machine and an OTA staging buffer must share with the renderer. Any design that buffers a 1 KB flash page
   *plus* a session table *plus* a second font row has to justify every byte.
2. The largest image the bootloader may accept is `APP_MAX_SIZE` = 55 KB, so there is ~11 KB of room for the
   V3.0 additions before the architecture has to change. This is the number to watch in every later phase.

## E. Existing protocol — measured surface that must not move

| id | direction | meaning |
|---|---|---|
| `0x2A0` | host → node | command frame, `d0` = opcode |
| `0x2A1` | node → host | answer frame, `d0` = status (0 ACK, 1 NAK, 2 IDENT, 5 PROGRESS) |
| `0x7E0` | host → node | doctor request (`d0=0`, `d2 bit0=1`, `d3=floor`), answer on `0x7E0` |
| `0x040+floor` | iCan | the runtime lift bus, 100 kbit/s |

Opcodes in use: `0x01` PING, `0x02` BEGIN, `0x03` DATA, `0x04` END, `0x05` APPLY, `0x06` READ, `0x07` ABORT,
`0x08` BEGIN2 (>64 KB object), `0x09` PROGRESS (V2.55), `0x0A` ARM (V2.56 gap gate). `APPLY_*` sub-codes:
1 design, 2 settings, 3 reset, 4 vendor, 5 floor, 6 wipe.

V3.0 keeps **all of it** byte for byte. New commands start at `0x0B`.

## Files the milestone lists that are not where it says

| listed | reality |
|---|---|
| `firmware/boot/build.ps1` | the bootloader build is `firmware/boot/build-boot.ps1` |
| `tools/lcd-flash-uart.ps1`, `tools/mk-flash-image.ps1`, `docs/lcd-node-protocol.md`, `docs/lcd-node-uart-flash.md` | all present and used |

## What this audit changes in `firmware_2/` before any feature work

1. `boot/flashmap.h`: `CONFIG_BASE_ADDR` → `0x0800FC00`, `APP_MAX_SIZE` → 55 KB (items A and D).
2. `app/app.h`: version **3.0**, with the milestone's intent recorded next to the number.
3. `app/uid.c` + `app/uid.h`: UID read/format/compare, and one console line `id: uid=…` at boot. No CAN
   behaviour is changed by this — it is the identity the later phases consume.
