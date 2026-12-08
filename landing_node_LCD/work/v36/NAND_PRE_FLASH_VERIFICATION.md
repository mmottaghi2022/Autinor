# V3.6 NAND repair — pre-flash verification

**Subject:** `firmware_4/app/store.c` after the R1/R3/R4 transaction repair
**Purpose:** close the open limitations, compile the real firmware, measure stack and SRAM, prove directory
compatibility — **without touching hardware**
**Date:** 2026-12-07
**Verdict: READY TO FLASH, with the caveat that no hardware has been run** (see §9.2)

---

## 0. Summary of results

| Task | Result |
|---|---|
| 1 — directory validity-state ambiguity | **Closed**, and it exposed a real bug (§3.4). Every commit failure now leaves the allocator protecting every generation recovery could select; 4 failure modes x 12 assertions, plus a whole-area sweep of 510 block candidates |
| 2 — temporary over-reservation | **Quantified exactly**: the extra reservation equals *one previous generation*, verified at every one of 12 successive replacements; maximum measured **32 pages = 64 KB**; collapses on the next commit; storage-full fails with **zero** NAND operations |
| 3 — compile the actual firmware | **Built**: Arm GNU Toolchain 13.2.rel1, `gcc 13.2.1 20231009`, exact argv recorded, **0 errors**, 11 warnings (**none new** — the store.c warning set is byte-identical to pre-patch), FLASH **54032 / 56320 B (95.94 %)**, RAM **17912 / 20480 B (87.46 %)** |
| 4 — stack / SRAM | **Measured, not estimated**: `-fstack-usage` frames + call graph from the real ELF. Deepest thread chain **1180 B** (was 1152 B, **+28 B**), deepest ISR **196 B**, conservative worst case **1376 B** against **4616 B** available → **3240 B margin**. The "+500 B in STORE_End" is gone: the frame is **96 B** (was 72 B) |
| 5 — NAND format compatibility | **Proven**: a 22-object legacy pack validates and loads; 4 legacy shapes accepted (including `nextPage = 0` and a free slot full of garbage); 17 malformed shapes + 1 CRC case rejected; a rejected copy is dropped without affecting the valid one |
| 6 — report | this document |

**Two code changes were made during this verification** (both inside R1/R3, both forced by evidence, not by
taste):

1. the two full `Directory` RAM copies were replaced by two **compact page-range sets** (212 B instead of
   1000 B) and the 500 B `Directory` rollback frame in `STORE_End()` by a **30 B targeted rollback** — the
   build had only ~2.8 KB of RAM spare and this keeps the patch at **+224 B RAM / +28 B stack**;
2. **every** directory-commit failure now protects the union of the previous and the attempted generation.
   The earlier version *dropped* the protection when the erase was refused, assuming the target copy was gone;
   the media check in §3.2 proves the old record is still valid there, i.e. still selectable — that was a
   genuine under-reservation bug, found by the new test, and fixed.

`s_okA/s_okB` no longer exist. The state is now `s_genLive`, `s_genOld` (a validated range set) and `s_oldOk`,
and every transition is driven by what the media was read back as — see §3.3.

---

## 1. What this verification changed in the source

| change | why | effect |
|---|---|---|
| `Directory s_dirA, s_dirB` -> `BusySet s_genA, s_genB` (+ `s_genLive`/`s_genOld`/`s_oldOk`) | two 500 B records cost 1000 B of a 20 KB RAM that was already 86 % full | **-788 B** RAM |
| `gen_clear/gen_add/gen_from_dir/gen_merge_dir/gen_overlaps` | the allocator needs the *ranges* a generation names, not the record | 4 B per range, 26 ranges per set |
| `Directory before` in `STORE_End()` -> `DirEnt prev` + `count0` + `nextPage0` | a whole-record copy to undo a one-entry change | **-470 B** stack |
| `dir_commit_failed(code)` — one exit for all four failure codes | the target page's content after a failure is unknown, so all four cases need the same union | correctness (§3.4) |
| `STORE_Wipe()` failure path moved the pre-wipe ranges into `s_genOld` | after a refused wipe the media still serves the old pack | correctness |

Nothing outside `firmware_4/app/store.c` was edited. `store.h`, `proto.c`, `uid.c`, `gen.h`, the GUI, the
uploader, the dongle and the V2.56/V3.3/V3.5 trees are untouched (§8).

---

## 2. Task 1 — the directory validity-state ambiguity, resolved

### 2.1 The question

The repair report flagged this as a limitation: after a failed `dir_commit()`, `s_okA`/`s_okB` were left
claiming the clobbered copy was still recoverable, which made the allocator over-reserve "until the next
successful commit". That is safe but not *precise*, and it was written down as unresolved. The instruction now
is that the flags must represent **verified media state**, not a convenient value.

### 2.2 What the media actually contains after each failure

`dir_commit()` has exactly four failure points. For each, the test (`store_preflash.test.js`, Task-1 block)
establishes the media, the RAM directory, the range sets, and which generation a reboot adopts. One full
iteration is reproduced below; the other three differ only in the columns shown.

| failure | code | target copy after the failure | other (live) copy | RAM after rollback | reboot adopts | allocator protects |
|---|---|---|---|---|---|---|
| block erase refused | 1 | **valid — still the OLD record** (nothing was erased) | valid, unchanged | old entry, old `nextPage` | OLD | live ∪ old ∪ attempted |
| page program refused | 2 | erased / partial → CRC fails | valid, unchanged | old entry, old `nextPage` | OLD | live ∪ old ∪ attempted |
| read-back refused | 3 | **valid — the NEW record** (the write did land) | valid, unchanged | old entry, old `nextPage` | **NEW** | live ∪ old ∪ attempted |
| read-back differs | 4 | torn → CRC fails | valid, unchanged | old entry, old `nextPage` | OLD | live ∪ old ∪ attempted |

Two of these are the interesting ones:

* **erase refused (1)** — the page is untouched, so the *previous* generation is still sitting there and still
  validates. Recovery can select it. The allocator must therefore keep protecting the ranges it names.
* **read-back refused (3)** — the program worked and only the verification read failed. The media holds the
  new generation with the higher `seq`, so after a reboot **the new object is served**. That is correct (its
  payload was fully written and CRC-verified before the directory was touched), and it means the ranges of
  *both* generations must be protected in the window before that reboot.

### 2.3 The invariant, and how it is checked

> **Invariant (R1).** For every block-aligned candidate block B in `[128, 32768)`: if the allocator reports B
> free, then no directory copy that `dir_validate()` would accept on the media references any page of B.

The test does not check this by argument, it **sweeps all 510 candidates** after every failure scenario
(before and after a simulated reboot) and compares the allocator's answer against the copies that validate on
the media at that moment — `reserveSoundness()` in `store_preflash.test.js`. Result: `bad = 0 / 510` in all
eight sweeps.

### 2.4 The bug this found

The earlier code did this on an erase failure:

```c
if (NAND_EraseBlock(blk) != NAND_OK)
{
    s_dbgCmCode = 1;
    gen_clear(s_genOld);        /* "the copy is gone" */
    s_oldOk = 0;
    return -1;
}
```

The media check in §2.2 shows the copy is *not* gone: no erase happened, so the previous generation is intact
and selectable. Clearing the flag could let a later allocation erase pages that the fallback copy still
names — exactly the hazard the repair exists to remove, in a narrower window. It is now:

```c
static int dir_commit_failed(uint8_t code)
{
    s_dbgCmCode = code;
    gen_merge_dir(s_genOld, &s_dir);    /* previous ∪ attempted: the two candidate generations */
    s_oldOk = 1;
    return -1;
}
```

with all four failure points returning through it. The union is bounded by `BUSY_MAX = ENT_MAX + 2`, because a
generation differs from the previous one by at most one entry (a replacement), and it is collapsed again by
the next successful commit. Over-reserving for one upload after a failed commit is the correct trade: an
object's pages must never be handed out while any copy could still name them.

`s_oldOk` therefore no longer means "verified valid" only — it means **"recovery might select this"**, which
is the property the allocator needs, and §2.2 shows it is derived from what the media holds (read back), never
from an assumption.

### 2.5 `STORE_Wipe()` after this change

If the wipe commit is refused, `s_dir` has already been emptied in RAM, so the pre-wipe ranges could have been
lost. The failure path now moves them into `s_genOld`:

```c
if (dir_commit() != 0)
{
    /* the copy still live on the media is what a reboot would serve: keep exactly those ranges protected */
    s_genOld->n    = s_genLive->n;
    s_genOld->full = s_genLive->full;
    memcpy(s_genOld->r, s_genLive->r, sizeof(s_genOld->r));
    s_oldOk = (uint8_t)((s_genOld->n || s_genOld->full) ? 1 : 0);
    return -1;
}
```

`s_dir` stays empty in RAM (the operator was told the wipe failed; the media is the authority and a reboot
restores it), but nothing can be erased that the media still serves.

---

## 3. Task 2 — how long old object pages stay reserved, measured

### 3.1 The lifecycle, in five steps

For an object `(kind,index)` that already exists and is replaced:

1. `STORE_Begin(..)` allocates a run that no live entry of **either** recoverable copy references. The old
   object's pages are untouched — they are referenced, therefore not candidates.
2. The payload is written and CRC-verified. Still nothing has changed in any directory.
3. `STORE_End()` puts the new entry in the RAM directory and calls `dir_commit()`, which writes the **inactive**
   copy. After the read-back verifies, the two copies are: *new generation* (live) and *previous generation*
   (still valid, lower `seq`).
4. The previous generation's ranges — including the old object's pages — **stay reserved**, because a power cut
   before the next commit would still let the older copy be selected (e.g. if the newer copy later rots).
5. The **next** successful commit overwrites that stale copy. From that moment the old pages are referenced by
   nothing that can be selected, and `alloc_run()` hands them out again.

Steps 3-5 are what "bounded to one upload" means, and §3.2 measures it.

### 3.2 The measurement (reproduced from `work/v36/reservation-report.txt`)

One background slot replaced twelve times, sizes cycling 40 000 → 64 000 B. "reserved" is the number of
distinct pages the allocator will not hand out; "extra" is `reserved - live`, i.e. the cost of the transaction.

```
step  size(B)  pages  live  reserved  extra  expected  ranges
   0    40000     20    20        20      0         0  [[128,148]]
   1    48000     24    24        44     20        20  [[192,216],[128,148]]
   2    56000     28    28        52     24        24  [[256,284],[192,216]]
   3    64000     32    32        60     28        28  [[320,352],[256,284]]
   4    40000     20    20        52     32        32  [[384,404],[320,352]]
   5    48000     24    24        44     20        20  [[448,472],[384,404]]
   6    56000     28    28        52     24        24  [[512,540],[448,472]]
   7    64000     32    32        60     28        28  [[576,608],[512,540]]
   8    40000     20    20        52     32        32  [[640,660],[576,608]]
   9    48000     24    24        44     20        20  [[704,728],[640,660]]
  10    56000     28    28        52     24        24  [[768,796],[704,728]]
  11    64000     32    32        60     28        28  [[832,864],[768,796]]
  12    40000     20    20        52     32        32  [[896,916],[832,864]]

maximum temporary reservation: 32 pages = 65536 B = 64 KB
object area: 63.8 MB (32640 pages) -> the peak costs 0.10 % of it
```

Read the two range columns: at every step the allocator protects **exactly two ranges** — the live object and
the one it replaced. `extra` equals the *previous version's* page count exactly, on all twelve steps (the test
asserts equality, not a bound). So:

* **(1)** the old object stays protected while a recoverable copy names it — visible in every row: the second
  range is the previous version;
* **(2)** the replacement becomes active only after the commit — the first range is the new version and it is
  the one `objRead()` returns (asserted);
* **(3)** the superseded copy is overwritten by the following commit, never "repaired" or deleted by the
  allocator;
* **(4)** after that commit only live pages remain reserved — asserted as
  `uniquePages(protected) == uniquePages(live)` (both 21 pages in the test's step-13 check);
* **(5)** a full area fails without deleting anything — test `2 storage-full`: `BEGIN` returns 9, the erase /
  program log is **empty**, both copies keep their `seq`, the entry is intact before *and after* a reboot.

### 3.3 Maximum temporary reservation, stated as a rule

For one transaction the extra cost is the larger of (a) the object being replaced, and (b) nothing else — a
generation differs from its predecessor by at most one entry. So:

```
temporary reservation  <=  size of the object being replaced, rounded up to whole blocks
```

With the biggest object in the pack (the 1 229 770 B background = 601 pages = 10 blocks) the worst case is
**640 pages / 1.25 MB**, i.e. 2 % of the 63.8 MB object area, for the duration of one upload. After a *failed*
commit the reservation is the union (§2.4) — also at most one extra object — until the next successful commit.

### 3.4 Placement, and why failures do not leak storage

`nextPage` only advances on a **successful** commit, so the run wasted by an abandoned upload is exactly the
run the next attempt gets: it is referenced by nothing, so `dir_busy_range()` reports it free, and it is erased
again before use. Storage consumed by failed uploads is therefore the size of the object in flight, not
cumulative. The append pointer walks forward and wraps at the fence (§3.2 shows it stepping 128 → 192 → 256 …
→ 896), after which the ranges freed by earlier generations are reused in the same way.

---

## 4. Task 3 — the firmware actually compiles

### 4.1 Toolchain (found in the repository, not guessed)

```
D:\Projects\Autinor\tools\gcc-arm\arm-gnu-toolchain-13.2.Rel1-mingw-w64-i686-arm-none-eabi\bin\arm-none-eabi-gcc.exe
arm-none-eabi-gcc.exe (Arm GNU Toolchain 13.2.rel1 (Build arm-13.7)) 13.2.1 20231009
```

Companion tools present in the same `bin`: `arm-none-eabi-size`, `-objdump`, `-nm`, `-objcopy`. There is no
`make.exe`; the project builds through `firmware_4/app/build.ps1`, which drives gcc directly (the Makefile and
the Keil project use the same flags and memory map).

### 4.2 The exact command and the exact argv

```powershell
& firmware_4\app\build.ps1 -Verbose2 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')
```

(**-Verbose2** turns on `-Wall -Wextra`; the define array must be passed in-process — via `-File` PowerShell
collapses it into a single `-D` and the image silently differs. That trap is in the build log for the record.)

argv recorded by the script itself (`firmware_4/out/build.txt`, copied to `work/v36/build-after-patch.txt`):

```
arm-none-eabi-gcc.exe -mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD
  -Ifirmware_4\app -Ifirmware_4\shared -I...\vendor-cmsis\CM3\CoreSupport
  -I...\vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x
  -ffunction-sections -fdata-sections -fno-common
  -DDIAG_TRACE=1 -DCAN_RATE_KBPS=500
```

Link: `-Tfirmware_4/app/linker.ld -specs=nosys.specs -specs=nano.specs -Wl,--gc-sections
-Wl,-Map=... -Wl,--print-memory-usage`.

**No build configuration was changed.** Same flags, same defines, same linker script as the pre-patch V3.6
diagnostic build; only `store.c` differs.

### 4.3 Errors and warnings

**0 errors.** 11 warnings, of which **6 are compiler warnings, all pre-existing**:

| warning | file | introduced by this patch? |
|---|---|---|
| `comparison of integer expressions of different signedness` | `lcd.c:666` | no |
| `'lcd_data_slow' defined but not used` | `lcd.c:243` | no |
| `'lcd_readReg' defined but not used` | `lcd.c:228` | no |
| `'"/*" within comment'` | `ican.c:765` | no |
| `'txt_num' defined but not used` | `menu.c:48` | no |
| `comparison of integer expressions of different signedness` | `store.c:898` (`map_load`) | **no — proven** |

The store.c one is the only warning in the patched file, and it is the same warning the pre-patch file
produced: both versions were compiled with identical flags and the normalised warning lists are **identical**
(`store.c.orig:588` -> `store.c:898`, same message, same column, shifted by the inserted code). No new warning,
and no `-Wunused-function` for the deleted helpers.

The remaining 5 warnings come from newlib (`_close`, `_lseek`, `_read`, `_write` "not implemented") and the
linker's `LOAD segment with RWX permissions` notice — both present in the baseline build too.

### 4.4 Images, and how they compare with capacity

| item | baseline (pre-patch) | patched | delta |
|---|---|---|---|
| FLASH (app region, 55 KB = 56320 B) | 53412 B (94.84 %) | **54032 B (95.94 %)** | **+620 B** |
| RAM (.data + .bss + 2 KB stack guard, 20 KB) | 17688 B (86.37 %) | **17912 B (87.46 %)** | **+224 B** |
| `.text` | 53364 B | 53976 B | +612 B |
| `.data` | 48 B | 56 B | +8 B |
| `.bss` | 17648 B | 17864 B | +216 B |
| `lcdnode.bin` | 53412 B | 54032 B | +620 B |
| `lcdnode.hex` | 150321 B | 152055 B | +1734 B |
| merged image `out/lcdnode-full-v3.6.bin` | — | **62224 B** | — |

Capacity check on the STM32F103R8T6 (64 KB flash):

* app region `0x08002000..0x0800FBFF` = 55 KB → **2288 B spare (4.06 %)**;
* boot (8 KB) + app = 62224 B of the 63488 B available before the settings page → **1264 B spare**;
* the settings page `0x0800FC00..0x0800FFFF` is untouched by the image.

ELF, map and hex/bin are in `firmware_4/app/out/` and `firmware_4/out/`; copies of the ELF and map are kept in
`work/v36/` (`lcdnode-after-patch.elf`, `map-after-patch.map`) next to the pre-patch pair, so the two builds can
be compared later without rebuilding.

---

## 5. Task 4 — stack and SRAM, measured from the real image

### 5.1 Method (and what is measured vs. computed)

* **Frame sizes: measured.** Every translation unit was recompiled with `-fstack-usage` using the same flags as
  the build, giving a `.su` file per unit with the exact frame size GCC allocated (including spills).
* **Call chains: computed.** The call graph is extracted from `arm-none-eabi-objdump -d out/lcdnode.elf`
  (`bl`/`blx` targets), and the deepest **simple** path is computed from each root (`Reset_Handler`, `main` and
  every `*Handler`). Symbol suffixes (`.isra.0`, `.part.0`, `.constprop.1`) are normalised so the frames line up.
* **Not modelled:** indirect calls through function pointers (none in this firmware's hot paths), tail calls
  (`b.w`, which drop the caller's frame, so ignoring them over- rather than under-states), and more than one
  level of interrupt nesting (assumed one, which is what the app enables).

Raw data: `work/v36/stack-analysis.txt`, frames in `work/v36/warnings-stackusage.txt`.

### 5.2 Frames that changed

| function | before | after | delta |
|---|---|---|---|
| `STORE_End` | 72 B | **96 B** | **+24 B** |
| `dir_load` | 1016 B | 1024 B | +8 B |
| `STORE_Wipe` | 8 B | 16 B | +8 B |
| `dir_validate` (new) | — | 32 B | new |
| `gen_from_dir` / `gen_add` / `gen_merge_dir` / `dir_commit_failed` (new) | — | 16 B each | new |
| `STORE_Begin`, `STORE_Data`, `dir_commit`, `dir_find` | 40 / 32 / 32 / 16 | unchanged | 0 |
| `dir_load`'s two `Directory` locals | 1000 B | 0 | **-1000 B** (the copies are gone; only the two `Directory a, b` read buffers remain, 1024 B total) |

**The "+500 B in `STORE_End()`" is resolved: it is now 96 B, i.e. +24 B over the pre-patch 72 B.** The 500-byte
`Directory before` copy was replaced by a 30-byte targeted rollback (one `DirEnt` + `count` + `nextPage`), which
is all `dir_put()` can change.

### 5.3 Worst-case stack, before and after

```
                        before                        after
deepest thread chain    1152 B                        1180 B      (+28 B)
  main(104) -> STORE_Init(8) -> dir_load(1016/1024) -> [dir_validate(32) -> CRC32_Calc(12)]
deepest single ISR       196 B                         196 B      (unchanged)
  USB_LP_CAN1_RX0_IRQHandler(8) -> USB_IrqHandler(88) -> usb_tx_kick(88) -> pma_write(12)
thread + one ISR        1348 B                        1376 B      (+28 B)
```

The store never runs in interrupt context: `ican.c` contains no `STORE_`/`PROTO_` call at all — its ISR only
counts, calls `USB_IrqHandler()` and drains the CAN FIFO. So the store's frames are always reached from the main
loop, and the interrupt contribution is the fixed 196 B above.

The upload path proper is far below the boot path: `main(104) → PROTO_Poll(8) → PROTO_PollCan(32) →
PROTO_OnFrame(40) → proto_byte(88) → handle_frame(48) → STORE_End(96) → dir_commit(32) → NAND_WritePage(24)`
≈ **472 B**. The deepest chain in the whole firmware is *boot*, because of `dir_load()`'s two 500-byte read
buffers — which is pre-existing, and the reason the repair deliberately did **not** add another copy there.

### 5.4 SRAM margin

From the patched map:

```
_estack      = 0x20005000     (top of the 20 KB)
_ebss        = 0x20003DF8     (end of .data+.bss)
._user_heap_stack reserves 0x800 (2048 B) -> ends at 0x200045F8
```

* stack space available above `.bss`: `0x20005000 - 0x20003DF8` = **4616 B**
* worst case measured: **1376 B** → **3240 B margin (70 % headroom)**
* the linker's own `_Min_Stack_Size = 0x800` (2048 B) guard is satisfied and is larger than the measured worst
  case by 672 B — the guard is a link-time reservation only (`. = . + _Min_Stack_Size`), there is no runtime
  stack-overflow trap in this firmware, so the margin above is what actually protects it.
* the link would fail if `.data + .bss` grew by another 1544 B (`0x608`): that is the true RAM headroom, and this
  patch consumed 224 B of it.

**Conclusion: the increase is explained (+28 B worst case, +224 B static), measured, and leaves a 3240 B margin.
The STM32F103R8T6 has no unexplained stack growth after this patch.**

---

## 6. Task 5 — compatibility with the existing NAND directory format

### 6.1 The legacy pack is accepted

`store_preflash.test.js` builds the directory a real node carries today — 22 objects laid out forward,
block-aligned from page 128, `nextPage` at the end of the last object:

```
5 x FNT1 (1 625 B)   4 x FNT2 (170 000 B)   4 x layout (3 200 B)   1 x map (900 B)
1 x settings (120 B) 3 x arrow (2 048 B)    4 x background (200 000 B, slot 0 = 1 229 770 B)
```

Results: `dir_validate()` accepts it; `dir_load()` loads all 22 entries; `dirBusyRange()` refuses every one of
their page ranges; `objLen(BG,0)` reports 1 229 770 B; both copies are treated as recoverable; the next
allocation is placed after the pack (`nextRun == align_up(nextPage)`), never on it.

### 6.2 Legacy shapes that must NOT be rejected — and are not

| shape an older firmware could leave behind | rule that could have rejected it | result |
|---|---|---|
| `nextPage = 0` (nothing allocated yet) | `nextPage > DATA_LAST_PG` | accepted; clamped to 128 on load, objects still protected |
| `nextPage = DATA_LAST_PG` exactly | same | accepted |
| `font index 8` (`store.h:52` "fonts 0-8") | `index > kind_index_max(kind)` | accepted |
| a **free** slot (`used = 0`) full of garbage (kind 9, `startPage 1`, `pages 9999`) | kind/index/range rules | accepted — free slots are ignored, as they must be |

The last row matters: a checker that validated every 20-byte slot instead of every *used* slot would reject
every directory that ever had an object deleted or wiped.

### 6.3 Malformed images that must be rejected — and are

Each case starts from the valid legacy pack, mutates one field, and **recomputes the record CRC**, so the CRC
rule cannot be what rejects it:

| mutation | rule |
|---|---|
| font index 9 / layout index 4 / arrow index 3 / background index 4 | `index <= kind_index_max(kind)` |
| unknown kind 7 / kind 0 | kind in 1..6 |
| `startPage 130` (not block-aligned) | `startPage % 64 == 0` |
| `startPage 64` (inside the directory blocks) / `startPage 0` | `startPage >= 128` |
| pages pushed so the range crosses 32768 | `start + pages <= 32768` |
| `len` changed so it no longer matches `pages` | `ceil(len/2048) == pages` |
| `pages = 0` on a used slot / `len = 0` on a used slot | non-empty entry |
| two backgrounds given the same `startPage` | no two live entries overlap |
| `nextPage = 32769` | `nextPage <= 32768` |
| `count = 25` | `count <= ENT_MAX` |
| magic = `"SID2"` | `magic == DIR_MAGIC` |
| record CRC broken on purpose (structure intact) | `crc == CRC32(record - 4)` |

17 structural cases + 1 CRC case, all rejected, all by the intended rule.

### 6.4 Recovery with one corrupted copy

A copy with `font index 9` and a **higher** `seq` is placed on page 0 and the valid pack on page 64. Result: the
corrupt copy is refused, the valid one is loaded (22 entries), `s_oldOk = 0` (the refused copy contributes no
reservation), and every object of the valid copy is protected. Nothing is clamped into looking valid.

---

## 7. New test results

| suite | checks | result | file |
|---|---|---|---|
| transaction repair (previous round, unchanged scenarios) | 69 | **pass** | `work/v36/host/store_repair.test.js` |
| pre-flash verification (Tasks 1, 2, 5) | **104** | **pass** | `work/v36/host/store_preflash.test.js` |
| discrimination vs. the pre-patch allocator | 3 | **pass** | `work/v36/host/store_legacy_check.js` |
| reservation measurement | table | **reproduced** | `work/v36/host/store_reservation_report.js` |

```
store repair host tests: 69 passed, 0 failed
pre-flash verification tests: 104 passed, 0 failed
DISCRIMINATION OK - the tests above would have caught the old bug
```

All of it is deterministic and host-only: `node work/v36/host/<script>.js` (no hardware, no network, no COM
port). The Task-1 tests add the media/flag/reboot/protection matrix of §2.2, the 510-candidate reservation sweep
of §2.3 and the "device refused the program but the record landed anyway" case; Task 2 adds the exact
per-step reservation assertion and the storage-full case; Task 5 adds the legacy pack and the 22 accept/reject
cases above.

---

## 8. Source state, hashes, and what was touched

| item | value |
|---|---|
| `firmware_4/app/store.c` (patched) | `6F9B5BE4CB0D100C96BA0A77C9ECF236FCDB27D777F07DBAD4EC60A887CC41F8` — 1269 lines |
| `firmware_4/app/store.c` (pre-patch, kept as `work/v36/store.c.orig`) | `7E139F29C69D619E99B8D3F3B5BEAE75301C190CFB7E38F4749A2262F11BC4F7` — 959 lines |
| `firmware_4/app/store.h` | `1CFD9A8474F80ADAB68893C216EC4B06821EAB0B9F775F7EE67C5301E0BB46B9` (unchanged) |
| patch for review | `work/v36/store_repair.diff` — 631 lines, +409 / −99 (`7A4F00771C5DA476E35B73954320C5F42824706BE6FBD4B561E3DBE08A36CEE1`) |

**Only `firmware_4/app/store.c` was edited.** A recursive scan of `firmware_4/` for source files modified in this
session returns that one path; everything else with a fresh timestamp is a build output under `app/out/` or
`out/` (`lcdnode.elf/.map/.hex/.bin/.o`, `build.txt`, `merge.txt`, `lcdnode-full-v3.6.*`).
`work/v36/` holds only new files: this report, the diff, the pristine source, the two ELFs and maps, the stack
and reservation data, the host tests.

Untouched, as required: `proto.c`, `proto.h` (protocol unchanged), `uid.c`, `uid.h`, `gen.h` (session/UID
unchanged), the NAND directory format (`DIR_MAGIC`, 500-byte record, both copy positions, slot layout),
`Lcd_node_gui/index.html`, `tools/lcd-can-v36-upload.js`, `tools/lcd-v36-upload-server.ps1`, the dongle
firmware, the serial upload path, and `firmware/`, `firmware_2/`, `firmware_3/` (V2.56 / V3.3 / V3.5).

**No hardware was touched:** nothing flashed, no reset, no power cycle, COM4/COM5 never opened, no CAN frame
sent, no graphic uploaded, no `Z`/`Q`/`R`/`APPLY` executed on a node.

---

## 9. Remaining blockers and open items

**9.1 No hardware run — by instruction.** Everything here is source, compiler and simulator evidence. The image
is built and fits, but the first real upload is still a bench exercise, and this report does not claim
otherwise. The single most valuable bench check when it happens: abort one upload mid-`DATA`, then read `Q` —
`cnt`, `seq` and the served object must be unchanged from before the attempt.

**9.2 The original FNT1 failure is still unexplained.** This patch makes a failed upload *safe*; it does not
explain why the V3.6 `STORE_Begin()` failed on that object earlier. The audit's §8 DIAG counters
(`d_data_rx`, `d_begin_rc[8]`, `d_data_rc[8]`, `d_end_rc[8]`) remain the way to answer that, and they are not in
this build.

**9.3 Read-path CRC is still not verified.** Unchanged from the repair report: `STORE_ObjRead()`/`ObjToLCD()`
stream pages without comparing the stored CRC. Proposed separately as `STORE_Verify()`, deliberately not
implemented here.

**9.4 `s_reloadPending` consumption is still untraced.** Unchanged; a protocol-path question outside R1/R3/R4.

**9.5 The tests exercise the model, not the binary.** The 173 checks run against `store_model.js`, which mirrors
the patched C function by function, and against `nand_sim.js`, which models page/block semantics and the fault
injection. What the compile in §4 adds is that the C is *valid and fits*; what no host test can add is
silicon-level behaviour (ECC, real bad blocks, wear). A bench soak is the remaining evidence.

**9.6 Flash is at 95.94 %.** 2288 B spare in the app region. Any further diagnostic feature (the §9.2 counters
included) has to be checked against that budget before it is added.

*End of report.*




