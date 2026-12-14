# R6 — Build Artifact Integrity and Stale ELF Audit

**Scope.** Read-only investigation of the relationship between committed source, the committed
firmware binaries and the build outputs present in the working tree of
`landing_node_LCD/firmware_4`. No file in the repository was modified, staged, deleted,
regenerated or checked out during this audit; nothing was built, flashed, uploaded, or
connected to a serial port, the CAN bus or the NAND.

| | |
|---|---|
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `9c31513ea56c3d13d53ec101bbc7343103974ea4` (parent `8c4f667c055b2d4215d59319064be4cb7fe431e9`) |
| HEAD subject | `fix(can): correct TX wait budget for APB access timing` |
| toolchain used for inspection | `arm-none-eabi` 13.2.1 20231009 (the repo's own `tools/gcc-arm`) |
| evidence | `git ls-tree` / `git cat-file` / `git log -S` / `nm` / `objdump -d` / `objdump --dwarf` / raw byte search |

**Verdict in one paragraph.** Fourteen (14) generated files are tracked under
`firmware_4/app/out/`, `firmware_4/boot/out/` and `firmware_4/out/`, 1,723,104 bytes in total,
all last written by the single import commit `cc758bd` and never updated since, while every one
of them that matters is modified in the working tree. The committed `app/out/lcdnode.elf`
(`be6d4141…`, 638,204 B) is **not** a release build of the current source and is not even a
release build of its own source: it is a **`-DDIAG_TRACE` diagnostic build of the pre-R6 tree**.
`ican_tx` still spins on a fixed `t = 40000UL` (`movw r3,#40001` at `0x0800931c`), `STORE_Tick`
does not exist in it, and the `#ifdef DIAG_TRACE`-only string literals `"[TX] DROP id="`,
`"all mailboxes busy"` and `"[RX]"` are baked into its `.rodata` — literals that cannot be
present in a release build of either revision. The committed merged image
`out/lcdnode-full-v3.6.bin` (62,224 B) embeds that same stale app image verbatim
(62,224 = 8,192 + 54,032; the current pair is 59,332 = 8,192 + 51,140), and
`tools/ftdi-flash.ps1` defaults to *the newest `firmware\out\lcdnode-full-v*.bin`* — so on a
fresh clone the default flash path leads to the stale image. The bootloader artifacts are the
one exception: `boot.bin`/`boot.elf`/`boot.hex` are byte-identical to the committed blobs, which
is direct evidence that this toolchain and flag set do reproduce identical bytes for identical
source. Recommendation: stop tracking ordinary build outputs (option **C**), publish release
binaries only through a hash-stamped manifest, and never flash a binary that has no manifest.

---

## 1. Initial repository state

Recorded before any inspection command that could touch the index. The working tree was already
dirty by design and was left exactly as found.

```
branch                     fix/v36-nand-can-flow-control
HEAD                       9c31513ea56c3d13d53ec101bbc7343103974ea4
HEAD^                      8c4f667c055b2d4215d59319064be4cb7fe431e9
git status --short         145 entries
  modified tracked          44
  deleted tracked            2
  untracked                 99
tracked files in the repo  823
tracked files in firmware_4 136
```

The 7 pre-existing modifications under `landing_node_LCD/tools/` — the ones this project has
been carrying deliberately — are still present and uncommitted:

```
 M landing_node_LCD/tools/com-listen.ps1
 M landing_node_LCD/tools/ftdi-boot.ps1
 M landing_node_LCD/tools/ftdi-flash.ps1
 M landing_node_LCD/tools/lcd-can-doctor.js
 M landing_node_LCD/tools/lcd-can-ident.js
 M landing_node_LCD/tools/lcd-flash-stm32flash.ps1
 M landing_node_LCD/tools/lcd-upload.js
```

Two pre-existing deletions (unrelated to this audit, untouched):

```
 D .devcontainer/Dockerfile
 D .devcontainer/devcontainer.json
```

There are **no** non-output changes anywhere under `firmware_4/app`, `firmware_4/boot`,
`firmware_4/shared` or `firmware_4/tests`: every change below those directories is a generated
file. In other words the *source* in the working tree is exactly the source at HEAD
`9c31513` — including the C1 correction — while the *binaries* in the working tree are whatever
the last local build produced.


---

## 2. Tracked build artifact inventory

Derived from the Git **index**, not from filenames: `git ls-files firmware_4` returns 136 files,
of which 14 are generated artifacts. No `.o`, `.a`, `.lst`, `.axf` or `.srec` is tracked — the
object directories `app/out/obj/` and `boot/out/obj/` are untracked build intermediates, and
`tests/out/` is likewise untracked.

Every one of the 14 was last written by the **same** commit, `cc758bd`
("V3.6: add firmware_3 and firmware_4 (sources, docs, tests, build images)", 2026-12-08), which
is also the only commit that has ever touched `app/out/`, `boot/out/` or `out/`. Total committed
artifact bytes: **1,723,104** (~1.64 MiB).

### 2.1 Binaries (byte-comparable)

| Repository path | Git status | Committed blob | Committed | Worktree | Worktree SHA-256 (first 16) | Purpose | Source correspondence |
|---|---|---|---|---|---|---|---|
| `app/out/lcdnode.elf` | **modified** | `be6d41412cb9` | 638,204 B | 628,040 B | `DDDBBF206D4A110F` | linked app image + DWARF | **known WRONG** — pre-R6, `-DDIAG_TRACE` (§3) |
| `app/out/lcdnode.bin` | **modified** | `848df4fecfd1` | 54,032 B | 51,140 B | `6DC039BC17EEF440` | raw app flash image | **known WRONG** — made from the stale ELF |
| `app/out/lcdnode.hex` | **modified** | `de0d091356e0` | 152,055 B | 143,918 B | `F1F75C1A8546655A` | Intel HEX of the same | **known WRONG** — same |
| `boot/out/boot.elf` | clean | `17cff90e4763` | 270,268 B | 270,268 B | `5140B60074EDD778` | linked bootloader + DWARF | **matches current source** (§5) |
| `boot/out/boot.bin` | clean | `26f10e955268` | 1,716 B | 1,716 B | `B2DD1FEB4737AA1F` | raw bootloader image | **matches current source** |
| `boot/out/boot.hex` | clean | `0bcdfef7ca60` | 4,913 B | 4,913 B | `4D2294A1FC81D988` | Intel HEX of the bootloader | **matches current source** |
| `out/lcdnode-full-v3.6.bin` | **modified** | `517a4f594cef` | 62,224 B | 59,332 B | `3727DB50C3FC0F34` | boot+app merged image — **the file the flash tools consume** | **known WRONG** — embeds the stale app image (§3.4) |
| `out/lcdnode-full-v3.6.hex` | **modified** | `8684ee72f664` | 156,831 B | 148,707 B | `5FCEECB1C2F6BB82` | merged Intel HEX | **known WRONG** — same |

### 2.2 Text / log artifacts

These are `text: auto` + `eol: lf` in `.gitattributes`, so Git **normalises line endings** on the
way into the object database. Their committed blob is therefore *not* a byte copy of the produced
file (see §5.3): a worktree file can be 772 bytes larger than its blob and still be reported
clean.

| Repository path | Git status | Committed blob | Diff vs HEAD | Purpose | Source correspondence |
|---|---|---|---|---|---|
| `app/out/lcdnode.map` | **modified** | `67e81057dfa8` | 1,026 insertions / 1,044 deletions | linker map, diagnostic | describes the **stale** image — it lists `ICAN_DiagDump` at `0x08009848`, matching the committed ELF (§3.3) |
| `boot/out/boot.map` | clean | `b2c0e50ea2a0` | none (EOL only) | linker map, diagnostic | current boot source |
| `out/build.txt` | **modified** | `491392e44eed` | 7 / 29 | app build log (timestamp, absolute paths, warnings) | describes the **current** C1 build in the worktree |
| `out/build-boot.txt` | **modified** | `056c3db56c01` | 1 / 1 | boot build log | current; differs only in the `=== build HH:mm:ss` line |
| `out/cmsis-link.txt` | clean | `1d58a29a135e` | none | CMSIS junction re-link log | current |
| `out/merge.txt` | **modified** | `e6391479729b` | binary (UTF-16 redirect) | captured output of `tools/mk-flash-image.ps1` | describes the stale merge in the committed blob |

Two properties of this group matter for any policy decision:

1. **They cannot be reproducible by construction.** `build.ps1:29` writes
   `=== build <Get-Date HH:mm:ss>` as the first line of every log, and every log embeds the
   absolute toolchain path (`D:\Projects\Autinor\tools\gcc-arm\…`). A build log is a record of one
   machine at one instant, so committing one is committing a timestamp.
2. **They cannot be hashed meaningfully from the repository.** Because of the EOL filter, the
   SHA-256 of `git show HEAD:…lcdnode.map` is not the SHA-256 of the file the linker wrote. Only
   `boot.map` demonstrates this cleanly today: 85,696-byte blob, 86,468-byte worktree file, and
   `git status` reports it **clean**.

### 2.3 What is not tracked (but exists)

```
?? landing_node_LCD/firmware_4/app/out/obj/      (objects + .d files of the last app build)
?? landing_node_LCD/firmware_4/boot/out/obj/     (same for the bootloader)
?? landing_node_LCD/firmware_4/tests/out/        (test harness binaries, built by run-tests.ps1)
```

These directories are untracked but **not ignored** — `.gitignore` contains no rule for
`firmware_4/app/out`, `boot/out`, `out/` or `tests/out`, which is why they appear as `??` in every
`git status` instead of staying invisible.

### 2.4 The problem is repo-wide, not firmware_4-only

`git ls-files` over the whole repository returns **97** artifact-like paths (`.elf .bin .hex .map .o
.a .lst .axf .srec`, or anything below an `out/` directory) totalling **10,248,522 B** (~9.8 MiB):

| directory | files | committed bytes |
|---|---|---|
| `landing_node_LCD/firmware_4/app/out` | 4 | 1,132,248 |
| `landing_node_LCD/firmware_4/boot/out` | 4 | 362,593 |
| `landing_node_LCD/firmware_4/out` | 6 | 228,263 |
| `landing_node_LCD/firmware_3/app/out` | 6 | 1,218,596 |
| `landing_node_LCD/firmware_3/boot/out` | 4 | 362,593 |
| `landing_node_LCD/firmware_3/out` | 8 | 635,073 |
| `landing_node_LCD/work/v36` (images, maps, ELFs) | 7 | 2,212,005 |
| `landing_node_LCD/work/v36/images` | 12 | 2,671,234 |
| `landing_node_LCD/work/v36/sim/out` + 4 QEMU run dirs | 28 | 783,073 |
| `tools/out` (curated analysis CSVs/markdown — intended) | 18 | 642,844 |

Observations that matter for the policy decision:

- **`firmware_3` has exactly the same problem** as `firmware_4`: 18 tracked artifacts, including
  `app/out/v34-diag.bin` and `app/out/v34-release.bin` sitting next to the ordinary outputs, plus
  three merged images `lcdnode-full-v3.3/v3.4/v3.5.bin`. It is out of scope for this task but will
  need the same treatment.
- **`firmware/` (V2.x) and `firmware_2/` (V3.3) are clean** — 91 and 63 tracked files respectively,
  **zero** artifacts. So the repo already contains a precedent for not committing build output.
- `work/v36/images/` is a **deliberate** set of named images (`A-100k-diag-*`, `B-500k-diag-*`) kept
  for reference — i.e. the "designated release/diagnostic artifact" pattern of option C already
  exists here, informally, with `diag` in the name where it belongs.
- The QEMU harness binaries `work/v36/sim/out/store_harness.elf` and `store_harness_qemu.elf`
  (328,976 B each) are tracked build products of the test harness, and the `qemu-run-*` directories
  are captured session logs (`commands.gdb`, `gdb.err`, `qemu.err`, `summary.txt`) — pure scratch.

---

## 3. Stale ELF findings

### 3.1 The two objects being compared

```
committed  HEAD:landing_node_LCD/firmware_4/app/out/lcdnode.elf
           blob      be6d41412cb93a6fe8340dd9d9dc023c515591ea
           size      638,204 B
           sha256    C0A309532564897074708FA7E1D1F40096F88E400C2E506FC94033A69B7562F6

worktree   landing_node_LCD/firmware_4/app/out/lcdnode.elf
           size      628,040 B
           sha256    DDDBBF206D4A110FEBC9FA1F4405272D6DC9FD8C40D9DF161EDC03F7DE3F3C20
```

The worktree ELF is the one produced by the last local build (`out/build.txt`: 51,084 text /
56 data / 17,672 bss; FLASH 51,140 B of 55 KB = 90.80 %, RAM 17,720 B of 20 KB = 86.52 %). It is
the only binary in this tree that contains the C1 correction.

The committed ELF has a **proven** origin, and it is not a build of any committed tree: it is
byte-identical to `work/v36/lcdnode-after-patch.elf`, a diagnostic image produced during the
earlier R6 investigation (§3.8).

### 3.2 `ican_tx` — the committed ELF still carries the fixed 40,000-iteration wait

```
0800931c <ican_tx>:                                   (committed ELF, 96 bytes)
 800931c:  movw  r3, #40001        @ 0x9c41      <- the literal
 8009320:  push  {r4, r5, lr}
 8009322:  ldr   r4, [pc, #84]
 8009324:  ldr   r5, [r4, #8]                    <- CAN1->TSR, TME0 test
 8009326:  lsls  r5, r5, #5
 8009328:  bmi.n 800933e
 800932a:  ldr   r5, [r4, #8]                    <- TME1
 800932c:  lsls  r5, r5, #4
 800932e:  bmi.n 8009370
 8009330:  ldr   r5, [r4, #8]                    <- TME2
 8009332:  lsls  r5, r5, #3
 8009334:  bmi.n 8009374
 8009336:  subs  r3, #1                           <- t--
```

The source at HEAD compiles to something structurally different:

```
08009564 <ican_tx>:                                   (worktree ELF, 172 bytes)
 8009564:  push    {r3, r4, r5, r6, r7, lr}
 800956c:  bl      800954c <ICAN_Rate>            <- budget now depends on the bit rate
 8009572:  mov.w   r2, #26                        <- ICAN_TX_CYCLES_PER_ITER (C1)
 8009578:  moveq   r3, #100                       <- kbps==0 guard
 800957a:  muls    r3, r2
 8009580:  udiv    r2, r2, r3                     <- budget = 130*72000/(kbps*26)
```

**Answered explicitly:**

- Does `ican_tx_budget()` use the 26-cycle C1 calculation in the committed ELF? **No.** There is no
  `ican_tx_budget` symbol, no `udiv`, no `ICAN_Rate` call in `ican_tx`, and no `#26` literal in it.
  The wait is a compile-time constant.
- Does the old 40,000-iteration wait remain? **Yes.** `movw r3,#40001` is the only occurrence of
  that value in the whole image, and 40,001 is exactly what GCC emits for
  `uint32_t t = 40000UL;` tested with `if (!t--)` — the counter is tested after the decrement, so
  the literal is 40,001. That construct exists in the import revision of the file
  (`cc758bd:firmware_4/app/ican.c:681` `uint32_t t = 40000UL;` … `:689` `if (!t--) return 0;`) and
  was replaced by `ican_tx_budget()` in `8c4f667`. It does **not** exist anywhere in the source at
  HEAD — `git grep 40000 HEAD -- firmware_4/app` finds only the `main.c` clock guards
  (`guard < 400000UL`), `nand.c:117` `nand_wait(40000)` and unrelated register constants.
- Is `STORE_Tick()` present? **No** — symbol absent. It was introduced in `8c4f667`.
- Is the R6 incremental-erase implementation present? **No** — see the `s_upState` / `s_upBlocks`
  row in §3.3; the import revision of `store.c` (1,269 lines vs 1,403 at HEAD) contains neither the
  upload state machine nor `STORE_Tick`.

### 3.3 Symbol-level comparison

| symbol | committed ELF | worktree ELF |
|---|---|---|
| `STORE_Tick` | **absent** | `0x08004320`, 0x78 (`T`) |
| `STORE_Begin` | `0x08004418`, 0x1AC | `0x080044bc`, 0x1B4 |
| `STORE_Data` | `0x08004320`, 0xD0 | `0x08004398`, 0xE4 |
| `STORE_End` | `0x08004938`, 0x1E8 | `0x080049e4`, 0x204 |
| `ican_tx` | `0x0800931c`, 0x60 | `0x08009564`, 0xAC |
| `ICAN_Send` | `0x08009a60`, 0xAC | `0x08009610`, 0x28 |
| `PROTO_PollCan` | `0x08008ff4`, 0x250 | `0x08008e5c`, 0x154 |
| `s_txWaitMax`, `s_upState`, `s_upBlocks` | **absent** | present |
| `ICAN_DiagDump` | **present** (`0x08009848`) | absent |
| `ICAN_RingStats`, `ican_ring_count/lost_data/lost_control/overwrote` | **present** | absent |
| `ICAN_SetRate.part.0` | **present** | absent |
| `.text` / `.rodata` | 44,424 / 9,276 B | 42,592 / 8,216 B |

The STORE_ row matters: the committed binary's STORE API is the **complete** current set minus
exactly one function (`STORE_Tick`). It is not an ancient binary from another product — it is this
code one revision earlier. And `.text` runs the "surprising" way round: the committed image is
*larger*, because the newer source removed code and `--gc-sections` dropped what stopped being
referenced (§3.5).

### 3.4 The merged flash image is stale by arithmetic, without building anything

`tools/mk-flash-image.ps1` concatenates the 8 KB boot region and `lcdnode.bin` verbatim:

```
committed:  62,224 B = 8,192 + 54,032   (54,032 = committed app/out/lcdnode.bin)
worktree:   59,332 B = 8,192 + 51,140   (51,140 = worktree  app/out/lcdnode.bin)
```

Both identities hold exactly. Therefore the committed `out/lcdnode-full-v3.6.bin` contains the
stale pre-R6 diagnostic app image byte for byte, while its name still says `v3.6` — the version
comes from `app.h`, which never changed. This is the file `tools/ftdi-flash.ps1` picks by default
(`[string]$Image = ''  # empty = the newest firmware\out\lcdnode-full-v*.bin`, line 32) and the file
the upload server hands out.

### 3.5 The committed ELF is also a diagnostic (`-DDIAG_TRACE`) build

`ICAN_DiagDump()` is called at both revisions **only inside** `#ifdef DIAG_TRACE`
(`proto.c:1989` at HEAD, `proto.c:1953` at `cc758bd`). A release build compiles the call away and
`--gc-sections` then drops `ICAN_DiagDump`, `ICAN_RingStats` and the four `ican_ring_*` getters —
exactly what the worktree ELF shows. The **committed** ELF retains all of them, and a raw byte
search of the two images shows why:

| string literal (compiled only under `#ifdef DIAG_TRACE`) | committed ELF | worktree ELF |
|---|---|---|
| `"[TX] DROP id="` | **present** | absent |
| `"all mailboxes busy"` | **present** | absent |
| `"[RX]"` | **present** | absent |

Those literals sit inside `#ifdef DIAG_TRACE` blocks of `ican.c` at both revisions (`cc758bd` lines
485/500/711/722/753; HEAD 489/504/800/811/842). Their presence in the committed ELF is possible
only if that image was compiled with `-DDIAG_TRACE`. It also explains the `ICAN_Send` size
(0xAC vs 0x28 — the diag block with four `UART_Debug()` calls is compiled in) and most of the
`.text`/`.rodata` excess (+1,832 / +1,060 B).

**This makes the committed ELF worse than merely stale.** A diagnostic build differs from a release
build in ways that matter at the bench: it prints CAN traffic from the main loop, it touches UART in
otherwise quiet paths, and it is 10 KB larger. It was never a shippable image at any revision.

### 3.6 Version strings cannot date a binary

`APP_VERSION_MAJOR 3` / `APP_VERSION_MINOR 6` (`app.h:13-14`) feed the boot banner, the once-a-second
beacon, `MAP_InfoLine()` and both identification paths. They are identical in the committed ELF, the
worktree ELF and every intermediate build, so "the node answers v3.6" proves nothing about which
source produced the image. Only code and hash comparisons do.

### 3.7 Where the committed app artifacts actually came from — proven

The committed `app/out/` set is a **copy of an out-of-tree investigation build**, not the output of
`build.ps1` run on the committed tree. Three hash identities prove it, each computed by
re-deriving the file from the investigation artifact and comparing against `git show HEAD:…`:

| committed file | re-derived from | result |
|---|---|---|
| `app/out/lcdnode.elf` | `work/v36/lcdnode-after-patch.elf` (638,204 B) | **byte-identical**, sha256 `C0A309532564897074708FA7E1D1F40096F88E400C2E506FC94033A69B7562F6` |
| `app/out/lcdnode.bin` | `arm-none-eabi-objcopy -O binary` of that ELF | **byte-identical**, sha256 `75F5D4A5956DBFA390D5B1FE986BE8CC5BA245920FEDE36D447DE7484419519F` |
| `app/out/lcdnode.hex` | `arm-none-eabi-objcopy -O ihex` of that ELF | **byte-identical**, sha256 `C0647A524F481C2E0BCA41377B454F50C17FA0824E3CE78D53FDC383911486EC` |
| `app/out/lcdnode.map` | `work/v36/map-after-patch.map` | **identical modulo line endings** (287,957 characters each after LF normalisation) |

The sibling artifact `work/v36/lcdnode-prepatch.elf` (632,104 B, sha256 `FE60D961…`) is in turn
identical to `work/v36/images/B-500k-diag-lcdnode.elf` — the deliberately **diagnostic** build of the
pre-R6 baseline at 500 kbit/s. So the sequence was: pre-R6 source built as a diagnostic image
(`prepatch` = `B-500k-diag`), patched in place during the investigation (`after-patch`), and that
`after-patch` output was then copied into `firmware_4/app/out/` and committed with the tree.

Consequences, and they are stronger than "stale":

- the committed ELF corresponds to **no commit at all** — neither `cc758bd` nor HEAD. It was built
  from a working copy that existed only on the investigating machine;
- it is a **diagnostic** build (`-DDIAG_TRACE` proven in §3.5), 10 KB larger and chattier on UART
  than a release image;
- its `ican_tx` is the **pre-R6 fixed 40,000-iteration** implementation (§3.2).

### 3.8 Verdict

The committed `app/out/lcdnode.elf` is **wrong in three independent ways**: it is not a build of the
committed source, it predates the R6 work (no `STORE_Tick`, fixed 40,000-iteration TX wait, no upload
state machine), and it is a `-DDIAG_TRACE` diagnostic build that was never a release candidate. It
must not be flashed, published, used as a timing baseline, or compared against. `app/out/lcdnode.bin`,
`app/out/lcdnode.hex`, `app/out/lcdnode.map`, `out/lcdnode-full-v3.6.bin` and
`out/lcdnode-full-v3.6.hex` inherit the defect; the two merged files are the dangerous ones because
the flash and upload tools read them by default.

This also settles the question the task set: the file is **not** merely an old release. It is an
investigation by-product that was swept into a commit by `git add` of a directory, which is exactly
the failure mode that §7's policy has to make impossible.

---

## 4. Source-to-binary correspondence evidence

Filenames, timestamps and version strings were excluded as evidence from the start (§3.6). What
follows is what the bytes actually support, graded by confidence.

| # | Claim | Evidence | Confidence |
|---|---|---|---|
| 1 | The committed ELF is **not** a build of HEAD `9c31513` | no `udiv`/`ICAN_Rate` call/`#26` in `ican_tx`; `STORE_Tick`, `s_txWaitMax`, `s_upState` absent; `.text` 44,424 vs 42,592 B; no DIAG-only literals in the HEAD build but present in this one | **proven** |
| 2 | It is an **out-of-tree diagnostic build of pre-R6 code** | the committed ELF is byte-identical to `work/v36/lcdnode-after-patch.elf`, which together with `lcdnode-prepatch.elf` (= `B-500k-diag-lcdnode.elf`) forms a prepatch/after-patch pair from the R6 investigation; its `ican_tx` reproduces the pre-R6 implementation instruction for instruction; its STORE_ symbol set is the current set minus exactly `STORE_Tick` | **proven** (§3.7) |
| 3 | It was compiled with **`-DDIAG_TRACE`** | `"[TX] DROP id="`, `"all mailboxes busy"`, `"[RX]"` present in it and absent from the release build; all three exist only inside `#ifdef DIAG_TRACE` blocks at both revisions | **proven** |
| 4 | Same toolchain and optimisation flags as the current build | DWARF `DW_AT_producer` of both images: `GNU C99 13.2.1 20231009 -mcpu=cortex-m3 -mthumb -mfloat-abi=soft -march=armv7-m -g3 -Os -std=gnu99 -ffunction-sections -fdata-sections -fno-common` — identical strings (GCC does not record `-D`/`-I` options there, which is why the `-DDIAG_TRACE` of claim 3 does not appear) | **proven** |
| 5 | Which exact commit produced it | **no commit at all** — it is a copy of `work/v36/lcdnode-after-patch.elf`, an out-of-tree build from a working copy during the R6 investigation (§3.7). The exact working-copy state that was compiled is not recoverable: GCC 13 `-g3` embeds no source checksum | **proven** that it is no commit; the precise working-copy content is **unknown** |
| 6 | The worktree ELF corresponds to HEAD | contains `ICAN_TX_CYCLES_PER_ITER 26`, `STORE_Tick` (`0x08004320`/0x78), `s_upState`, `s_txWaitMax`, no DIAG literals; built 51,140 B inside the 55 KB region — all consistent with HEAD and the C1 commit | **strong, not proven** — no rebuild-and-compare was performed (§5.5), so this rests on markers rather than on a hash equality |
| 7 | The bootloader artifacts correspond to the current boot source | `boot.bin`/`boot.elf`/`boot.hex` are byte-identical to the blobs committed in `cc758bd`, i.e. two builds of unchanged boot code produced identical bytes | **strong** |

### 4.1 How correspondence *can* be established, for the record

There is exactly one sound procedure: build the source at a given commit with the recorded
toolchain and flags, in an isolated output directory, and compare SHA-256 of `lcdnode.bin`,
`lcdnode.elf` and `lcdnode-full-v3.6.bin` against the released values. Everything short of that is
an inference from code shape. The manifest proposed in §7.3 exists precisely because of this: the
hash is the only artefact-level fact that survives being copied, renamed or committed.

### 4.2 A second hazard: nothing in the tree records what was built

No file in `firmware_4` states which source revision a given `lcdnode-full-v3.6.bin` came from.
The version number rounds both to `v3.6`. The build log `out/build.txt` is the only witness, it is
overwritten by every build, it is not committed, and it is a timestamped machine-local document
(§2.2). That is the root cause the policy in §7 has to fix; the stale ELF is just its first
victim.

---

## 5. Build reproducibility findings

### 5.1 What the build needs (all of it is present locally)

| item | value |
|---|---|
| compiler | `arm-none-eabi-gcc` **13.2.1 20231009** (Arm GNU Toolchain 13.2.rel1), `tools/gcc-arm/arm-gnu-toolchain-13.2.Rel1-mingw-w64-i686-arm-none-eabi/bin` — found by `build.ps1:43` via a recursive search under `tools\gcc-arm`, so the tree can move between machines |
| driver | `firmware_4/app/build.ps1` (no make, no CMake, PowerShell only) |
| sources | 24 names at `build.ps1:58` `$srcs` + `vendor-cmsis/…/system_stm32f10x-.c` + startup assembly `startup_stm32f10x_md.s` |
| compile flags | `-mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD` + four `-I` + `-ffunction-sections -fdata-sections -fno-common` |
| link flags | same set + `-T app/linker.ld -specs=nosys.specs -specs=nano.specs -Wl,--gc-sections -Wl,-Map=… -Wl,--print-memory-usage` |
| linker script / startup | `firmware_4/app/linker.ld`, CMSIS `startup_stm32f10x_md.s` |
| CMSIS | `firmware_4/vendor-cmsis` — a **junction**; `build.ps1:31-40` re-creates it through `link-cmsis.ps1` when the probe header is missing. That is why a naive copy of the tree fails to build |
| post steps | `objcopy -O ihex/-O binary`, then `tools/mk-flash-image.ps1` merges boot+app and names the output from `app.h` |
| environment variables | none; every path derives from `$PSScriptRoot` |

Nothing has to be installed and no dependency is missing for the firmware build. (The *test* build
is a different story and is unchanged by this audit: `run-tests.ps1` reports “the 3 C program(s)
were NOT run (no host compiler)”, and `qemu-system-arm` exits `STATUS_DLL_NOT_FOUND`.)

### 5.2 Is it deterministic?

**For the payload: yes, as far as this tree can demonstrate.** Two facts support it.

1. No source references `__DATE__` or `__TIME__` (search over `app/*.c`, `app/*.h`: **0 hits**), so
   no compiler-generated timestamp can enter `.rodata`.
2. `boot.bin` (1,716 B), `boot.elf` (270,268 B) and `boot.hex` (4,913 B) in the worktree are
   **byte-identical** to the blobs committed in `cc758bd`: the import build and the later local
   build — different days, unchanged source — produced the same bytes. `boot.map` is logically
   identical too (`git status` clean); its 772-byte size difference is pure CRLF→LF.

**For the by-products: no, and it cannot be.** Three reasons, all visible in the files:

- `build.ps1:29` writes `=== build <HH:mm:ss>` as line 1 of every log, and every log embeds the
  absolute toolchain path and the full `argv` (`out/build.txt:3`);
- the `.map` files contain absolute object paths, so they change if the tree moves;
- `out/merge.txt` is a UTF-16 redirect of a child PowerShell's console stream (`build.ps1:185`),
  detected by Git as binary.

### 5.3 Git normalisation breaks artifact hashing

`.gitattributes` marks everything `text: auto` + `eol: lf`. Tracked *text* artifacts are therefore
stored with LF and restored with CRLF, so **the committed blob is not the file the tool wrote**
(`boot.map`: 85,696-byte blob vs 86,468-byte worktree file, reported *clean*). A manifest must hash
the **binary** the build produced, never a `git show` of a normalised text file.

### 5.4 Path dependence

`-g3` puts absolute source paths into DWARF (both images carry
`D:\Projects\Autinor\landing_node_LCD\firmware_4\app\main.c`), and the map and log carry absolute
paths too. So “reproducible” here means **same absolute path + same toolchain + same source**; a
build from `C:\Temp\…` produces a different ELF hash by construction. Machine-independent
reproduction needs `-ffile-prefix-map=<repo>=.` (one entry in `build.ps1:67` `$common`) —
proposed, not applied.

### 5.5 Can a clean build be done without touching tracked files? Not with today's script

`build.ps1` hardcodes its outputs (`:52` `$outDir = Join-Path $root 'out'`, `:53`
`$objDir = $outDir/obj`, `:26` `$logDir = $fwDir/out`) and has **no output-directory parameter**
(`:10-15` accepts only `-Clean`, `-Verbose2`, `-SafeClock`, `-Define`). A build today would rewrite
**eight tracked artifacts**:

```
app/out/lcdnode.elf   app/out/lcdnode.map   app/out/lcdnode.hex   app/out/lcdnode.bin
out/build.txt         out/merge.txt         out/lcdnode-full-v3.6.bin   out/lcdnode-full-v3.6.hex
```

(plus `out/cmsis-link.txt` if the CMSIS junction had to be re-created). That is why no build was run
in this task: it would have modified tracked files, which the task forbids — and `git checkout` /
`git restore` to undo it is equally forbidden.

The procedure that *would* be safe — **for a later authorised task, not executed here** — is one of:

```powershell
# A. after adding -OutDir/-ObjDir/-LogDir parameters to build.ps1 (a small, reviewable change):
powershell -NoProfile -File landing_node_LCD\firmware_4\app\build.ps1 `
           -Clean -OutDir C:\Temp\bld\out -ObjDir C:\Temp\bld\obj

# B. without touching build.ps1: build inside a copy of the tree, placed so that <x>\tools\gcc-arm
#    is still reachable (build.ps1:43 searches $repo\tools\gcc-arm). vendor-cmsis must be re-created
#    rather than copied (build.ps1:31-40 does that automatically when the junction is empty).
```

What A would prove: that HEAD builds, and what the hashes of the resulting files are. What **neither**
would prove: bit-identity with a release built at another path, unless §5.4 is fixed first.

### 5.6 Reproducibility: the questions and the answers
| question | answer |
|---|---|
| Does the current source build? | **not tested here** (would have dirtied tracked outputs). Nothing suggests it does not: the worktree artifacts are a complete successful build of the current source, including `Memory region FLASH: 51,140 B / 55 KB 90.80 %` |
| Is the payload bit-reproducible on this machine? | **evidenced** — the bootloader triple is identical across two builds |
| Is it reproducible across machines/paths? | **no** — absolute paths in DWARF and map (§5.4) |
| Are logs/maps reproducible? | **no, by design** (§5.2) |
| Can it be built without dirtying the repo? | **not today** — no output-directory parameter (§5.5) |

---

## 6. Repository policy options compared

Three approaches were considered. The criteria are the task's six, plus one that this audit makes
unavoidable: *can the rule be enforced by a machine rather than by discipline?*

| | **A. keep everything tracked, rebuild in every commit** | **B. track nothing, publish releases separately** | **C. track only designated release artifacts** |
|---|---|---|---|
| risk of flashing stale firmware | **high in practice** — the invariant is a human habit; it was already broken at the first commit | **low** for the repository; residual risk is a stale *local* build | **low**, and the only reliable one, because the file is bound to a hash (§7.3) |
| reviewability | **poor** — ~1.7 MB of binary/map/log in every source commit; the real 28-line change disappears | **best** — diffs are source only | **good** — release commits are rare, small and labelled |
| reproducibility | **no benefit**; 6 of 14 artifacts can never match (timestamp, absolute paths, EOL filter) | **best** — only source is versioned, so determinism is the only claim | **good** |
| repo size / noise | **worst** — +1.7 MB per rebuild, and ELFs do not delta-compress | **best** — −9.8 MB immediately, no growth | **bounded** — ~211 KB per release (bin + hex + manifest) |
| release traceability | **strong if enforced**, worthless if not | **weak** — a clone cannot say what was shipped; needs an external record | **best** — `git log -- releases/` answers it offline |
| suitability here | **poor**: no CI, one developer, artifact churn on every bench iteration | **good** | **best** |

### 6.1 Option A — keep generated artifacts tracked

The merit is real: `git clone` gives you the bytes that were shipped, offline, forever. The defect is
that the invariant ("artifacts must match the source in the same commit") is not checkable by Git and
not checkable by hash either, because the logs and maps are non-reproducible by construction (§5.2)
and the text artifacts are EOL-normalised (§5.3). So the rule degrades into "someone remembered to
rebuild" — and the only way to enforce it is CI that builds, which is exactly what this project does
not have. The evidence in §3.7 shows the failure mode: a directory was `git add`-ed and a diagnostic
image from a scratch build went in with it, and nobody could tell from the commit.

Cost: 1,723,104 B of firmware_4 artifacts now, growing by ~1.7 MB per rebuild. Rejected.

### 6.2 Option B — track nothing

Clean and honest: the repository holds source, the build reproduces the payload, releases live
elsewhere. Reviewability and size are optimal. Two problems for this project specifically:

1. **Traceability goes external.** A clone at some future date can rebuild HEAD but cannot prove
   that the image on a particular machine at a customer was the one built from commit X.
2. **It throws away something that already works**: `work/v36/images/` is a hand-curated set of named
   images that documents the R6 investigation, and it is genuinely useful.

Option B is the right treatment for *ordinary* build output — and indeed `firmware/` and `firmware_2/`
already behave this way (§2.4) — but it needs a release record to be complete. That is option C.

### 6.3 Option C — track only designated release artifacts

This is option B for intermediates plus a small, explicit, rarely-touched release area. It matches
what the project already does informally (`work/v36/images/`, and `firmware_3/app/out/v34-diag.bin`
next to `v34-release.bin`), and it is the only option whose correctness can be checked by a machine:
the manifest carries the hash, the flash tool re-hashes the file before writing it.

The one trap to design out: a designated release must never be reachable through a build-output path,
because `tools/ftdi-flash.ps1` defaults to "the newest `firmware\out\lcdnode-full-v*.bin`". Releases
must live in their own directory, keyed by version and commit, and the flash tools must be pointed at
it explicitly (or at a path with a manifest).

### 6.4 Recommendation

**Option C.** Ignore every ordinary build output; keep exactly one directory per release holding the
merged `.bin`, the merged `.hex` and a `MANIFEST.txt` with the hashes and the provenance; make
flashing refuse anything without a manifest.

---

## 7. Recommended artifact policy

### 7.1 Rules

1. **No generated file is tracked at its build path.** Ignore, explicitly:
   `firmware_*/app/out/**`, `firmware_*/boot/out/**`, `firmware_*/out/**`, `firmware_*/tests/out/**`,
   `**/obj/**`, `work/*/sim/out/**`. Today none of these paths has a `.gitignore` rule, which is why
   the object directories appear as `??` in every status (§2.3).
2. **Exactly one tracked location for firmware bytes:**
   `landing_node_LCD/firmware_<n>/releases/<MAJOR.MINOR>-<commit7>/`, containing
   `lcdnode-full-<MAJOR.MINOR>.bin`, `lcdnode-full-<MAJOR.MINOR>.hex` and `MANIFEST.txt`.
   The `.elf` is **not** part of a release by default: 638 KB of which roughly 586 KB is DWARF, and
   the addresses it would prove are covered by the manifest hash. Keep it only for a build that is
   under investigation.
3. **A build output directory is never a release directory.** Publishing is an explicit copy step
   (`tools/make-release-manifest.ps1`) that copies and hashes; `build.ps1` never writes into
   `releases/`.
4. **Binary filters.** `.gitattributes` must mark `*.bin *.elf *.hex` as `-text`, so Git stops
   normalising artifacts (§5.3). Maps and logs stay untracked, so their normalisation stops mattering.
5. **Flashing requires a manifest.** `tools/ftdi-flash.ps1` and the upload server must refuse an
   image that has no sibling `MANIFEST.txt`, or whose SHA-256 does not match the file. The current
   default — "the newest `firmware\out\lcdnode-full-v*.bin`" — must go in the same change: with
   rule 1 in force that glob matches nothing, and with the old habit it matches a stale file.
6. **Diagnostic builds are labelled and are never releases.** If a build must carry `-DDIAG_TRACE`,
   its artifact names must say so (the repo already does this in `work/v36/images/`: `A-100k-diag-*`,
   `B-500k-diag-*`), and the manifest must record `defines: DIAG_TRACE`.
7. **Investigation images stay as they are.** `work/v36/images/` is deliberate documentation of the R6
   investigation and should be kept. `work/v36/sim/out/` (harness ELFs, `.gdb` scripts, `gdb.err`,
   console captures, four `qemu-run-*` sessions) should not be tracked: it is scratch from runs that
   are not reproducible in any case.

### 7.2 What a clone should look like afterwards

```
landing_node_LCD/firmware_4/
  app/            sources + build.ps1 + linker.ld             (tracked)
  boot/           sources + build script                       (tracked)
  shared/         ota_map.h                                    (tracked)
  tests/          model tests, harness sources, run-tests.ps1   (tracked)
  vendor-cmsis/   junction target, headers                      (tracked)
  releases/
    v3.6-9c31513/
      MANIFEST.txt
      lcdnode-full-v3.6.bin        59,332 B
      lcdnode-full-v3.6.hex       148,707 B
  app/out/        (ignored — rebuilt locally, never committed)
  boot/out/       (ignored)
  out/            (ignored)
```

A fresh clone then contains **no flashable file outside `releases/`**, which makes the stale-ELF
failure impossible rather than merely unlikely.

### 7.3 The release manifest

One plain-text file per release, machine-checkable, no tool required to read it:

| field | why it is there |
|---|---|
| `schema` | version of this format, so the checker can evolve |
| `release` | `<MAJOR.MINOR>-<commit7>`, matching the directory name |
| `source_commit` | full 40-hex commit the build came from |
| `worktree_state` | clean, or which paths were dirty (a build from a dirty tree is not a release) |
| `branch` | context only |
| `firmware_version` | `APP_VERSION_MAJOR.MINOR` from `app.h` |
| `protocol_id` | note that the wire identity is derived from `APP_VERSION`; there is no separate `PROTO_VERSION` macro in the tree |
| `toolchain` | exact `arm-none-eabi-gcc` version string and path |
| `build_config` | the exact compile/link flags, the `defines`, the linker script |
| `elf_sha256`, `bin_sha256`, `hex_sha256`, `merged_*` | the hashes of every published file |
| `sizes` | byte sizes, so a mismatch is visible without hashing |
| `memory` | `FLASH used / region / %`, `RAM used / region / %`, `text`/`data`/`bss` |
| `build_date` | recorded for the human, explicitly **not** part of the identity |
| `disassembly` | what was verified in the bytes: e.g. `ICAN_TX_CYCLES_PER_ITER=26 present`, `STORE_Tick present`, `no 40001 literal`, `no DIAG_TRACE literals` |
| `tests` | model / C / QEMU results, **with what was not run stated** |
| `hardware` | `none` until someone has put it on a board, and which board |

Illustrative example. **The values are the real measurements of the current worktree build**
(§3.1, §5.6, `out/build.txt`), but **no such file has been created** — publishing is a later,
authorised task:

```
schema           1
release          v3.6-9c31513
source_commit    9c31513ea56c3d13d53ec101bbc7343103974ea4
worktree_state   dirty: build outputs + landing_node_LCD/tools/*; app/ boot/ shared/ tests/ clean
branch           fix/v36-nand-can-flow-control
firmware_version 3.6
protocol_id      derived from APP_VERSION (no PROTO_VERSION macro exists)
toolchain        arm-none-eabi-gcc 13.2.1 20231009 (Arm GNU Toolchain 13.2.rel1)
build_config     -mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD
                 -ffunction-sections -fdata-sections -fno-common
                 -specs=nosys.specs -specs=nano.specs -Wl,--gc-sections
                 linker: app/linker.ld
elf_sha256       DDDBBF206D4A110FEBC9FA1F4405272D6DC9FD8C40D9DF161EDC03F7DE3F3C20
bin_sha256       6DC039BC17EEF4402A4CD30C728C1B4796851D4BBDE14E07FAA15AC8C7E62F73
hex_sha256       F1F75C1A8546655A82A442A25D29EBEE1D7B5CF71822FF0ABC38E969419B224C
merged_bin       lcdnode-full-v3.6.bin  59,332 B
                 sha256 3727DB50C3FC0F3484B8CD8AB64A5EB4C487D479079A4D1A0D7EE926E8E46F51
merged_hex       lcdnode-full-v3.6.hex 148,707 B
                 sha256 5FCEECB1C2F6BB825017E3C657174C74B551E1D0DBC29874CCF93DFBDB5A10F5
sizes            elf 628,040 B   bin 51,140 B   hex 143,918 B
memory           FLASH 51,140 / 55,360 B (55 KB) 90.80 %
                 RAM   17,720 / 20,480 B (20 KB) 86.52 %
                 text 51,084  data 56  bss 17,672
build_date       2026-12-06 (recorded, not part of the identity)
disassembly      ICAN_TX_CYCLES_PER_ITER=26 present (mov.w r2,#26 in ican_tx)
                 STORE_Tick present (0x08004320, 0x78)
                 no 40001 literal anywhere in .text
                 no DIAG_TRACE literals ("[TX] DROP id=", "all mailboxes busy", "[RX]")
tests            model: 5 mirrors, 257 assertions, 0 failures
                 C: NOT run (no host compiler)    QEMU: NOT run (STATUS_DLL_NOT_FOUND)
hardware         none
```

How this prevents an old binary from being mistaken for the current firmware:

- **the version string stops being evidence.** Two builds months apart both say `v3.6`; their
  `bin_sha256` cannot collide.
- **the commit travels with the bytes**, in the manifest and in the directory name, so a release
  traces back to source without trusting a filename.
- **a checker can refuse.** `Get-FileHash lcdnode-full-v3.6.bin` must equal `merged_bin`, and
  `git rev-parse <source_commit>^{commit}` must succeed. The stale file in §3 fails the first test
  instantly: its hash is in no manifest, because it was never a release.
- **`disassembly` states what was verified in the bytes**, so "the source has the fix" and "the image
  has the fix" stop being the same sentence — the distinction this whole audit exists to draw.
- **`worktree_state` and `tests`** stop a scratch build or a half-tested build from being published
  as if it were a release.

---

## 8. Safe implementation plan for a later authorised task

Nothing here was executed. The order is chosen so that the repository is never left without a
flashable image and so that no tracked file is touched by a build that would not already have
touched it.

**Step 0 — settle the pre-existing dirt first.** The 7 `tools/` modifications and the untracked
`work/v36/*.md` reports should be committed or explicitly parked before this work starts, otherwise
the change below cannot be reviewed against a known baseline. (Risk: none; no rollback needed.)

**Step 1 — produce one good build and keep it.** Run the existing in-place build *before* untracking
anything, so that dirtying the artifacts is harmless:

```powershell
powershell -NoProfile -File landing_node_LCD\firmware_4\app\build.ps1 -Clean
```

Then verify the **bytes**, not the source: `ican_tx` contains `mov.w r2,#26`; `STORE_Tick` is present;
`40001` appears nowhere; none of the three `DIAG_TRACE` literals is present. Risk: this rewrites eight
tracked files — acceptable exactly once, here, because step 3 untracks them.

**Step 2 — create the release directory and manifest** with a new script
`tools/make-release-manifest.ps1` that refuses to run if `firmware_4/app`, `boot`, `shared` or `tests`
differ from HEAD, copies `lcdnode-full-v3.6.bin/.hex` into `firmware_4/releases/v3.6-<commit7>/`,
computes SHA-256, extracts the memory figures from `out/build.txt`, scans the binary for the four
disassembly markers and writes `MANIFEST.txt`. Risk: a new file only — rollback is deleting the
directory.

**Step 3 — untrack the 14 artifacts without deleting them**, and ignore their paths in the *same*
commit so the tree is never left with output that is untracked but not ignored:

```powershell
# all 14 paths, explicit — `git rm --cached`, never plain `git rm`
git rm --cached --quiet landing_node_LCD/firmware_4/app/out/lcdnode.bin   # … and the other 13
git commit          # together with the .gitignore and .gitattributes changes
```

Add to `.gitignore`: `firmware_*/app/out/`, `firmware_*/boot/out/`, `firmware_*/out/`,
`firmware_*/tests/out/`, `**/obj/`, `work/*/sim/out/`. Add to `.gitattributes`:
`*.bin -text`, `*.elf -text`, `*.hex -text`.
Risk: a bench that relied on `git checkout` to restore an image loses that path — mitigate by having
the release directory hold the same bytes first (step 2). Rollback: `git revert` of one commit
restores tracking; no history rewrite is involved.

**Step 4 — make flashing refuse unmanifested images.** In `ftdi-flash.ps1` (and the upload server):
drop the "newest `firmware\out\lcdnode-full-v*.bin`" default, require an explicit `-Image`, and verify
a sibling `MANIFEST.txt` whose hash matches. This is the change that actually prevents the incident;
steps 1-3 only remove the stale file. Risk: the flash path gains a failure mode — test it with a
deliberately stale copy and confirm it refuses.

**Step 5 — repeat for `firmware_3`** (18 artifacts, including `v34-diag.bin` and `v34-release.bin`),
keeping its historical merged images as releases if they are still wanted.

**Step 6 — make builds path-independent** (`-ffile-prefix-map=<repo>=.` in `build.ps1:67`) so a
release can be reproduced on another machine and checked by hash, and add the optional
`-OutDir/-ObjDir/-LogDir` parameters so future builds need not dirty anything at all.

**Step 7 — prove it.** In a scratch clone: build from source, compare every hash against the
manifest, confirm `git status` is clean afterwards, and confirm that no `lcdnode-full-v3.6.bin` exists
anywhere outside `releases/`.

---

## 9. Limitations and unverified assumptions

- **L1 — no build was run.** §5 records what the build needs and predicts that HEAD compiles, but this
  audit did not run `build.ps1`, because that rewrites eight tracked files and the task forbids
  modifying repository state (§5.5). Every statement about "the current build" describes artifacts
  already present in the worktree, whose provenance is the last local build's log — not a rebuild
  performed here.
- **L2 — no hardware contact.** Nothing was flashed; no serial port, no CAN traffic, no NAND access.
  Any claim about behaviour on a board is out of scope and is not made.
- **L3 — the provenance of the committed ELF is proven; the provenance of its *source* is not.** §3.7
  proves the committed file is a copy of `work/v36/lcdnode-after-patch.elf` by three independent byte
  identities. Which exact working-tree state was compiled into that ELF cannot be recovered: GCC 13
  `-g3` embeds no source checksum, and the tree was patched in place during the investigation. What is
  proven about its content: pre-R6 `ican_tx` (the 40,001 literal), no `STORE_Tick`, `-DDIAG_TRACE`
  literals present.
- **L4 — the determinism argument for the bootloader is indirect.** "Two builds produced identical
  `boot.bin/elf/hex`" assumes the worktree boot artifacts came from a real build. Supporting evidence:
  `boot/out/obj/` exists untracked and `out/build-boot.txt` was rewritten (its first line is a
  timestamp). It was not observed happening.
- **L5 — text artifacts cannot be compared by hash at all** (§5.3). Comparisons of `bin`/`elf`/`hex`
  in this report are byte-exact; comparisons involving `map`/`txt` are either modulo-EOL (said so
  where used) or taken from `git status`.
- **L6 — the `-DDIAG_TRACE` conclusion** rests on three string literals that exist only inside
  `#ifdef DIAG_TRACE` blocks at both revisions. That is conclusive for "the macro was defined"; it does
  not establish which *other* `-D` options that build used, because the DWARF producer string does not
  record macro definitions (§4 claim 4).
- **L7 — repository-wide counts** (97 artifacts, 10,248,522 B) come from `git ls-files` plus one
  `git cat-file -s` per path; the selection rule is "extension matches, or the path contains `/out/`".
  A generated file with an unusual name outside any `out/` directory would be missed.
- **L8 — the repo-size opinion in §6 is a reasoned estimate, not a measurement.** No
  `git count-objects` or `gc` experiment was run to quantify what the 9.8 MB of tracked artifacts
  actually costs in the object database.
- **L9 — the policy recommendation is judgement.** Options A/B/C were compared against the listed
  criteria; none was trialled. In particular, "option A cannot be enforced without CI" is an argument
  from this repository's practice — the very first commit contained an artifact that does not match
  its source — not a general rule.
- **L10 — `firmware/` and `firmware_2/` were only checked for tracked artifacts** (0 and 0). Their
  build scripts, determinism and outputs were not examined; the same audit must be repeated for them
  before the policy is applied repo-wide.
