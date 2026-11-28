# firmware_2 — the type-2 line, version **V3.2**

This tree is the next generation of the landing-node firmware. It was created from the working **V2.56**
sources in `../firmware/` so that the field line stays exactly as it is while the commissioning work happens
here. **`firmware/` is the shipping line. `firmware_2/` is the development line.**

```
firmware/     V2.56  field + bench, graphics upload over CAN proven, 22-object pack in NAND
firmware_2/   V3.2   same graphics protocol byte for byte + UID identity, seeded discovery,
                     96-bit targeting with a generation that is persisted before it is acknowledged
```

## What V3.2 adds (and what it deliberately does not)

| | |
|---|---|
| identity | the STM32 factory **96-bit UID** at `0x1FFFF7E8` — read only, never written (`app/uid.c`) |
| console | one boot line `id: uid=AABBCCDDEEFF001122334455` and one `gen: window 1..32767 ok …` |
| audit fixes | `boot/flashmap.h`: config page `0x0800FC00` (was `0x0801F000`, past the end of 64 KB flash) and `APP_MAX_SIZE` 55 KB (was 47 KB) |
| discovery | host-seeded rounds, `slot = disc_slot(uid, seed, round) & 15` × 40 ms; answers are marked as answers (`d1`) — see `docs/stage3-discovery-and-generation.md` |
| targeting | 96-bit confirmation before any upload; **generation** 16-bit, unsigned modular compare, persisted so a reboot cannot reopen an old transaction |
| **ordering** | a session is **not acknowledged until its generation is on the settings page and read back**; a failed write refuses the session (`SES_GEN_FAIL`); a torn record is not recognised as a generation |
| field/programming split | a session opens only on the programming link — checked at TARGET, at the 96-bit confirm and again at activation; a TARGET at 100 kbit/s on the iCan bus is refused (`SES_NET`) |
| graphics protocol | **unchanged** — `0x2A0`/`0x2A1`, PING/BEGIN/DATA/END/APPLY/READ/ABORT/BEGIN2/PROGRESS/ARM; the six-byte DATA payload is untouched |
| runtime iCan bus | **unchanged** — 100 kbit/s, `0x040+floor` |
| not yet | firmware update over CAN (NAND staging + bootloader programming). Designed in `docs/`, **gated** on the bootloader NAND self-test, not implemented |

Nothing was removed. The V2 protocol is intact, so an existing host tool still reaches a node — it simply
cannot start an upload any more without targeting first (`BEGIN` → NAK 10, which is the point).

## Build

```powershell
# bootloader first (the merged image needs its .hex)
powershell -ExecutionPolicy Bypass -File firmware_2\boot\build-boot.ps1
# application (+ merged image named from APP_VERSION_* in app.h)
powershell -ExecutionPolicy Bypass -File firmware_2\app\build.ps1 -Clean
```

Outputs (this line keeps its own directories, it never writes into `firmware/`):

```
firmware_2\boot\out\boot.hex            bootloader
firmware_2\app\out\lcdnode.bin          application only      (not flashable at 0x08000000)
firmware_2\out\lcdnode-full-v3.1.bin    boot + app merged     <- this is the flashable image
firmware_2\out\build.txt                compile log + memory usage
```

The bench rate is a define, never a runtime switch — the two networks stay two images:

```powershell
powershell -ExecutionPolicy Bypass -File firmware_2\app\build.ps1 -Define CAN_RATE_KBPS=500
```

`vendor-cmsis` is a **junction** to the vendor CMSIS tree and does not survive a copy, a zip or a clone; both
build scripts re-create it through `link-cmsis.ps1` automatically, and the same file exists at the top of this
tree for a manual check:

```powershell
powershell -ExecutionPolicy Bypass -File firmware_2\link-cmsis.ps1 -Check
```

## Measured (V3.2, bench 500 kbit/s build)

| | used | region | headroom |
|---|---|---|---|
| app FLASH | 47 616 B | 55 KB | 8 704 B |
| app RAM | 17 432 B | 20 KB | 3 048 B |
| bootloader FLASH | 1 716 B (`boot/out/boot.bin`, the production bootloader) | 8 KB | 6 476 B |
| merged image | 55 808 B (= 8 192 boot region + 47 616 app) | — | — |

Against V2.56 (44 804 B flash / 17 376 B RAM) that is **+2 812 B flash, +56 B RAM** for identity, seeded
discovery, sessions, the persisted generation with its write ordering, and the reserved-block audit.
SP=0x20005000, reset PC=0x08000559 — inside the bootloader, so the merged file is the one to flash.

The bootloader self-test variant (`boot_nand.c` + `STAGE1_NAND_SELFTEST`) is a **separate** build and is not
the 1 716 B artefact above; it is hardware-pending (see `docs/stage1-nand-feasibility.md`).

## Documents

- `docs/phase1-audit.md` — the milestone's items A–E checked against the source, with numbers and file:line
  evidence.
- `docs/stage1-nand-feasibility.md` — the NAND staging decision, the reserved block, and the bootloader
  self-test that is still **hardware-pending**.
- `docs/stage2-3-report.md` — the reserved-block audit, the NODE ID page, discovery/sessions as first built.
- `docs/stage3-discovery-and-generation.md` — **the review changes (V3.1)**: seeded discovery rounds, the
  generation window and its persistence, the field/programming split, and exactly which tests are verified
  and which are hardware-pending.
- `docs/v3-protocol-design.md` — UID identity, targeted sessions, batch distribution, and the firmware-update
  design with the alternatives and their consequences.
- `milestone_type 2 firmware.md` — the requirement document, unchanged.

## Rules this tree keeps

1. **Never** write the UID to flash or NAND; it is ROM.
2. The floor number stays the runtime address; the UID is never used on the live iCan bus.
3. The live lift bus keeps 100 kbit/s. Any faster rate is a bench build, named as such.
4. Nothing that already works is removed to make a new feature easier.
5. No image is flashed to hardware automatically — flashing stays a deliberate, separate action.
