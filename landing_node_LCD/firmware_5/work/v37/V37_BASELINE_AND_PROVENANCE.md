# V3.7 — baseline and provenance (Phase 1)

| field | value |
|---|---|
| date | 2026-12-15 |
| branch | `fix/v36-nand-can-flow-control` |
| **HEAD at the start of this task** | `c0463b3987a22fdbb427dfe4b1cc14e6b1d429af` (`c0463b3`, "V3.6 R6: hardware upload validation run + dongle firmware backup + working tree snapshot") |
| working tree at start | 4 modified tracked files (all from the previous session: `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md`, `work/v36/sim/harness.c`, `work/v36/sim/out/store_harness_qemu.elf`, `work/v36/sim/proposed/run-qemu.ps1`), 0 staged, 55 untracked entries (evidence, `firmware/can_dongle_v1015_rawtx/`, `.vscode/launch.json|tasks.json`, object files, vendor dirs) |
| previous safety commit | `c0463b3` is indeed the branch tip (`git log -1`), also `origin/fix/v36-nand-can-flow-control` |
| changes made in this task before reading the sources | **none** (all probes were read-only; the sandbox build ran in `C:\Temp\v37build`, the repo's tracked V3.6 artefacts were not touched) |

## 1. The image that is flashed on the node

| item | value |
|---|---|
| file | `landing_node_LCD/firmware/uploads/lcdnode-full-v3.6-500k.bin` |
| size | 59 632 B |
| SHA-256 | `A8673ACAE811AD8419E628C28C3D4EFBA4AD22C0E77081492ACAD5C142E4E208` |
| second copy (same bytes) | `landing_node_LCD/firmware/out/lcdnode-full-v3.6-500k.bin` |
| reported by | `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md` §1 (the image the 2026-12-15 hardware run used) |
| tracked in git? | **no** — the whole `landing_node_LCD/firmware/` tree is outside git (ignored); see §5, gap 1 |

The node answers this image's IDENT as `02 00 01 06 03 00 00 00` on 0x2A1 (status 2 = IDENT,
detail 0, model 1, **version byte 0x06**, font slots 3, object mask 0x00, map count 0) and the 0x2A0
TARGET gate requires `ICAN_Rate() == 500` (`proto.c`), so the running firmware is the **V3.6
500 kbit/s** build.

## 2. Source provenance — and it reproduces byte for byte

The tree is `landing_node_LCD/firmware_4` at HEAD `c0463b3`:

| item | value |
|---|---|
| tree object | `430924dbde2dc31fccb753d359c5847337d95a56` (`git rev-parse HEAD:landing_node_LCD/firmware_4`) |
| source changed since `9c31513`? | no — `git diff 9c31513..HEAD -- firmware_4` touches only build artefacts (`app/out/*`, `out/*`, `tests/out/*`) |
| blob `app/app.h` | `881b3fabce501cdebce36e25bb89521cfcebc1ab` |
| blob `app/build.ps1` | `4d5b9dc090890fb50efcca941e5cd3817a372ccf` |
| blob `app/proto.c` | `4fab8d35762e4e5e8da9d9b866a514e22be7e250` |
| blob `app/ican.c` | `83907661ebc1089770b33af4f006ed46e38fdef3` |
| blob `app/ican_ring.c` | `0d833dd6dc532e7ca8aa62ce6221d5b9f1f4c561` |
| blob `app/store.c` | `d35ebed0e347d08936d32bb19f23f79c4f2e3cc7` |
| blob `app/main.c` | `844010eabbe41c8bd708278c3546c888b1ec6bdd` |
| blob `VERSION.md` | `85d47d8c26126fa51afb57fbcd5789421a95a218` |

**Reproduced** (not assumed). An isolated sandbox (`C:\Temp\v37build`, junctions to
`tools\gcc-arm` and the vendor CMSIS tree, sources copied from `firmware_4`) was built with the
production commands:

| build | defines | result |
|---|---|---|
| 500 kbit/s production | `-Define @('CAN_RATE_KBPS=500')` | `lcdnode-full-v3.6.bin` **59 632 B, SHA-256 `A8673ACA…E4E208`** — identical to the flashed image |
| default (100 kbit/s) | none | `lcdnode-full-v3.6.bin` 59 332 B, SHA-256 `3727DB50C3FC0F3484B8CD8AB64A5EB4C487D479079A4D1A0D7EE926E8E46F51` — identical to the tracked `firmware_4/out/lcdnode-full-v3.6.bin` |

Toolchain: `tools/gcc-arm/arm-gnu-toolchain-13.2.Rel1-mingw-w64-i686-arm-none-eabi` (arm-none-eabi-gcc 13.2.1).
The build tolerates a different source path (the sandbox path differs from the repo path and the
hashes still match): nothing in the image depends on `__FILE__`/`__DATE__` (grep: no occurrences).

Build configuration (`app/build.ps1`): `-mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD`,
`-ffunction-sections -fdata-sections -fno-common`, app sources `main app lcd nand store font layout
map proto ican ican_ring uart usb uio crep config menu crc32 disk msc uid ota_layout_guard` + CMSIS
`system_stm32f10x` + `startup_stm32f10x_md.s`; `-T app/linker.ld` (FLASH 0x08002000, 55 KB; RAM 0x20000000, 20 KB),
`-specs=nosys.specs -specs=nano.specs -Wl,--gc-sections`.
The 100 kbit/s build reports FLASH 51 140 B (90.80 %) / RAM 17 720 B (86.52 %) in `out/build.txt`.

### Version constants

| where | value |
|---|---|
| `app/app.h:13` | `APP_VERSION_MAJOR 3` |
| `app/app.h:14` | `APP_VERSION_MINOR 6` |
| IDENT (0x2A1 status 2) byte 3 | `APP_VERSION_MINOR` → `0x06` |
| doctor (0x7E0) answer bytes 2..3 | `APP_VERSION_MAJOR`, `APP_VERSION_MINOR` → `03 06` |
| map info line | derived from the same two macros (`map.c`) |
| bootloader | **no version string at all** (no `VERSION`/banner in `boot/*.c`) — a gap, recorded |

### CAN rate configuration

`CAN_RATE_KBPS` is a **build-time define** (`ican.c:243-247` → `ICAN_BOOT_KBPS`, `ican.c:407-433`):
when it is set and ≠ 100 the firmware pins the cell at boot (`ICAN_SetRate(CAN_RATE_KBPS)`) and prints
`can: pinned to 500 kbit/s (dedicated-bus build)`. The flashed image contains that string exactly once
(§4) → it really is the 500 kbit/s build. `CAN_PROG_KBPS 500` in `proto.c` is the protocol rule that a
session may only be opened at 500 kbit/s; it is independent of this define.

### Bootloader / application merge

`app/build.ps1` reads the version from `app.h` and calls `tools/mk-flash-image.ps1 -Boot
boot/out/boot.hex -App app/out/lcdnode.hex -Out out/lcdnode-full-<ver>.hex -Bin out/lcdnode-full-<ver>.bin`:
boot at 0x08000000 (8 KB region, 1 716 B used), gap, app at 0x08002000. Boot artefacts used:
`boot/out/boot.bin` 1 716 B `B2DD1FEB4737AA1FE2E2BDD8FEC4F94B2500B7F3DA8B382E11795EC8C31B4017`,
`boot/out/boot.hex` 4 913 B `4D2294A1FC81D9886465FCF23DD622BD75E2AA1EB9D9B6942CEAF34CC8A89AF5`
(boot sources dated 11-28, unchanged since).

## 3. The separate diagnostic image (not the production image)

`work/v36/images/B-500k-diag-full.bin`, 61 604 B,
`C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905` — built 2026-12-06 with
`DIAG_TRACE=1 CAN_RATE_KBPS=500` (see `build-B-500k-diag.txt`). It carries the DIAG strings (`[DISP]`,
`[RX] id=`, `[DIAG] rx=`, `[TX] queued`, `[SES] state=`), the production image carries none (§4).
Never to be flashed as a release.

## 4. Diagnostic-code exclusion check on the production image

Byte-scan of `firmware/uploads/lcdnode-full-v3.6-500k.bin` (counts of ASCII occurrences):

| string | production (flashed) | diag `B-500k-diag-full.bin` |
|---|---|---|
| `pinned to ` / `dedicated-bus build` | 1 / 1 | 1 / 1 |
| `[DISP]` | 0 | 2 |
| `[RX] id=` | 0 | 1 |
| `[DIAG] rx=` | 0 | 1 |
| `[TX] queued` | 0 | 1 |
| `[SES] state=` | 0 | 1 |
| `[TX] DROP`, `[Q] FULL`, `fovr=`, `qfull=`, `DIAG_TRACE` | 0 | (present) |

So the flashed V3.6 production image is free of the DIAG instrumentation, and the check discriminates
(the diag image fails it as expected).

## 5. Provenance gaps and inconsistencies found (recorded, NOT fixed here)

1. **The flashed image is not tracked in git.** `landing_node_LCD/firmware/` (the V2.x tree that now
   also holds `out/lcdnode-full-v3.6-500k.bin` and `uploads/lcdnode-full-v3.6-500k.bin`) is outside
   version control. The artefact exists on this disk only; its identity is safe only because the
   build reproduces it (§2) and its SHA-256 is quoted in the R6 report. `versions/v3.6/` now holds the
   uncompiled source snapshot (owner request) + `MANIFEST.txt`.
2. **No build log exists for the 500 kbit/s artefact.** `firmware_4/out/build.txt` records the
   100 kbit/s build (12-08 16:11, no `defines:` line); nothing records the 500 kbit/s compile that
   produced `A8673ACA…`. That build was reconstructed here by rebuilding until the hash matched.
3. **Two different artefacts are both called "v3.6".** `firmware_4/out/lcdnode-full-v3.6.bin`
   (tracked, 59 332 B, `3727DB50…`) is the 100 kbit/s build; the node runs the 500 kbit/s build
   (59 632 B, `A8673ACA…`). `build.ps1` names the merged image from the version macros only, so a
   500 kbit/s build **overwrites** the 100 kbit/s file of the same name — the collision the
   preservation policy §6 describes, observed in practice (the `-500k` in the flashed file name is a
   hand-made rename).
4. **`VERSION.md` lags the source.** Its V3.6 entry says V3.6 = V3.5 + version number + define
   auditing; the R6 work (commits `8c4f667` "bounded CAN TX wait; NAND erase moved out of the DATA
   handler" and `9c31513` "correct TX wait budget") changed `store.c`, `store.h`, `ican.c`, `ican.h`,
   `proto.c` behaviour (`STORE_Tick()` plan/erase split, `ican_tx_budget()`) without a VERSION.md
   entry. The version *number* is unaffected (still 3.6) but the release notes are incomplete.
5. **Bootloader has no version identity** — only the application reports a version.
6. `work/v36/images/` keeps `A-100k-diag-*` / `B-500k-diag-*` diagnostic images beside the R6 reports;
   they are correctly labelled and not release candidates.

## 6. Baseline summary for the V3.7 decision

* **Production source baseline**: `firmware_4` at `c0463b3` (tree `430924db…`), identical to the
  `9c31513` source.
* **Production build**: `app/build.ps1 -Define @('CAN_RATE_KBPS=500')` → merged image 59 632 B,
  SHA-256 `A8673ACAE811AD8419E628C28C3D4EFBA4AD22C0E77081492ACAD5C142E4E208`.
* **The flashed image is reproducible** — verified by rebuilding, not assumed.

