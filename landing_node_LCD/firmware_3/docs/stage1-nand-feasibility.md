# Stage 1 — NAND feasibility and bootloader independence (decision 3 + condition 6)

Requirement: *"Before proceeding with OTA programming, demonstrate that the bootloader can independently
initialize and operate the NAND hardware, including the shared LCD/NAND data bus"*, and verify geometry, bad
blocks and ECC before reserving the block.

## 1. Geometry — verified in source, not assumed

| fact | value | evidence |
|---|---|---|
| page | 2048 B data + 64 B spare | `app/board.h:103-104`, `app/nand.c` addressing |
| block | 64 pages = 128 KiB | `app/board.h:105` |
| chip | S34ML02G (Spansion/MirrorBit), 2 Gbit | node console reports `nand id=0x9500F1EF`; `nand.h` header |
| capacity | 256 MB = 2048 blocks = 131 072 pages | manufacturer part number |
| address cycles | 5 (2 column + 3 row) | `app/nand.c:282-286` — copied verbatim |

## 2. The reserved block

**Block 1023 — pages 65 472..65 535 — 128 KiB.** One `ota_map.h` defines it for both builds
(`firmware_2/shared/ota_map.h`, added to both include paths), so app and bootloader cannot drift apart — the
defect the Phase‑1 audit found in the config page.

Why block 1023 and not the top of *this* chip: `disk.h` says the firmware must work on the 128 MB variant as
well, and block 1023 is the last block of the 128 MB map, so it exists on both. Where it sits relative to
everything else:

| owner | range | in pages |
|---|---|---|
| object store directory | blocks 0–1 | 0 .. 127 |
| graphics objects | blocks 2 … 511 | 128 .. 32 767 (`DATA_LAST_PG`) |
| FAT volume (disk.c) | blocks 512 … ~576 | 32 768 .. ~36 900 |
| **OTA staged image** | **block 1023** | **65 472 .. 65 535** |
| unused on the 256 MB chip | blocks 577 … 2047 | — |

Nothing else can reach it: `store.c` stops at `DISK_FIRST_BLOCK` and `disk.c` allocates upward from its own
first block. The reservation costs no existing data.

## 3. Bad-block handling — none existed; a read-only check now does

There is **no bad-block table anywhere** in the driver (verified: no ECC/bad-block symbol outside diagnostics).
The spare area is never written by this firmware, so a factory marker is still intact:

`BOOTNAND_IsBadBlock(block)` reads the spare bytes of page 0; any value other than `0xFF` = bad.

Policy per the decision: **report, never silently relocate.** The application must refuse to stage an image
if block 1023 is bad and say so over CAN; the bootloader must refuse to program from it. No automatic fallback
block is introduced, because a silent second choice is exactly how a graphics pack once got overwritten.

## 4. ECC — the driver has none, and that has consequences

Verified: `nand.c` performs no ECC calculation or correction, and nothing programs the 64-byte spare area.

Consequences the OTA design must respect:

1. **Every integrity check must be end-to-end.** The staged image is protected by a CRC32 in the header and
   verified **twice**: once when the last frame arrives, and again **by reading it back out of NAND** before the
   state becomes `READY`. A bit error introduced between receive and read-back is caught by the second check.
2. **A staged image cannot be trusted forever.** Without ECC a single flipped bit is undetectable between
   checks, so the image is consumed in the same power session whenever possible, and the read-back check runs
   immediately before flash programming.
3. Later phase (not now): 1-bit ECC per page in the spare area, or a per-page CRC so a damaged page can be
   re-sent instead of the whole image.

## 5. Staged-image states (decision 1)

Defined in `shared/ota_map.h`; the application may only ever read them, the bootloader performs the writes:

```
EMPTY       0xFFFFFFFF  erased block, nothing staged
RECEIVING   "RECV"      transfer in progress
READY       "READY"     complete, CRC verified (receive + read-back)
PROGRAMMING "PROG"      the bootloader is writing internal flash
VERIFIED    "VERI"      flash re-read identical to the staged image
FAILED      "FAIL"      do not boot from this image
```

`VERIFIED` is **not** reusable. It stays until the new application has actually started and reported itself
running — the decision's "do not mark the staging area reusable immediately after programming Flash". Only the
running application clears the block back to `EMPTY`.

## 6. Bootloader independence — code and measured cost

`boot/boot_nand.c` (+ `boot_nand.h`) is a register-level copy of the proven sequence: no CMSIS, no `board.h`,
no dependence on any application initialisation. It enables `RCC_APB2ENR` for GPIOB/GPIOC, configures the pins,
resets the chip, reads the ID, reads pages and spare bytes, and tests bad blocks. **It cannot write or erase**,
so no bug in it can destroy graphics, the FAT volume or a staged image.

It carries over the measured board quirk from `app/nand.c` (V2.16): this board's `R/B` pin does not read back,
so a read waits a fixed tR (~44 µs) instead of polling — polling would cost 33 ms per page, i.e. 18 s for a
45 KB image.

| build | FLASH | of 8 KB | RAM |
|---|---|---|---|
| bootloader, production (reader compiled but unreferenced, dropped by `--gc-sections`) | **1 716 B** | 20.95 % | 2 080 B |
| bootloader, bench build with the NAND report (`-Define STAGE1_NAND_SELFTEST`) | **2 872 B** | 35.06 % | 2 080 B |

**Cost of the NAND reader: 1 156 B of the 6 476 B the bootloader has free, 0 B of RAM.** The production
bootloader pays nothing until the OTA write path is wired in Stage 6.

## 7. The bench demonstration (the evidence decision 6 asks for)

The line is printed by the **bootloader**, before the application runs:

```powershell
# 1. build the bench bootloader that reports on the NAND at every boot
powershell -ExecutionPolicy Bypass -File firmware_2\boot\build-boot.ps1 -Define STAGE1_NAND_SELFTEST
#    the build also leaves a copy at firmware_2\out\boot-selftest.hex

# 2. flash it the normal way (/flash page, method stm32flash) and open the console
#    921600 8N1 on the PROGRAM lead
```

Expected console line, straight from the bootloader:

```
boot nand: id=9500F1EF reserved_block=0400 bad_block=0 page0=FF FF FF FF FF FF FF FF
```

- `id=9500F1EF` — the bootloader talked to the chip on its own;
- `reserved_block=0400` — 1023 decimal, the one definition in `ota_map.h`;
- `bad_block=0` — block 1023 is factory-good, so the staging area is usable;
- `page0=FF …` — the reserved block is erased: nothing staged, and no graphics data lives there.

Then re-flash the production image (`firmware_2\out\lcdnode-full-v3.0.bin`) to remove the bench print.

**Not done, deliberately:** this document does not claim a hardware result. The report above is what the board
must print; until it is on the console, Stage 1 is "built and measured", not "demonstrated on hardware".

## 8. Budget after Stage 1

| | used | region | free |
|---|---|---|---|
| app FLASH | 45 008 B | 55 KB | 11 312 B |
| app RAM | 17 392 B | 20 KB | 3 088 B |
| boot FLASH (production) | 1 716 B | 8 KB | 6 476 B |
| boot FLASH (NAND reader + OTA write path, projected) | ~2 900–3 500 B | 8 KB | ~4 700 B |
| merged image | 53 200 B (boot `0x08000000..0x080006B3`, app `0x08002000..0x0800CFCF`) | — | — |

## 9. Next stages

- **Stage 2** — UID display on the service page (console already done in V3.0).
- **Stage 3** — discovery (`0x7E0 'I'`), slotted answers, TARGET + UID confirm + session with a generation counter.
- **Stage 4** — no broadcast `BEGIN`: every transfer must be individually confirmed first.
- **Stage 5** — app-side staging writer with the states above and the read-back verification.
- **Stage 6** — bootloader: program flash from the staged image, re-read verify, repeat after power loss.
- **Stage 7** — host tools and the per-node GUI.
