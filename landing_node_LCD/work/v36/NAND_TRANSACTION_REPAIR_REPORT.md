# NAND graphic-storage transaction repair (R1 / R3 / R4)

**Baseline:** `firmware_4` V3.6 (store.c built from the tree audited in `work/v36/NAND_GRAPHIC_TRANSACTION_AUDIT.md`)
**Patch:** `firmware_4/app/store.c` only — allocation, directory validation, end-of-upload rollback
**Date:** 2026-12-07
**Status:** source patch complete, host-side tests green, **nothing flashed, nothing transmitted**

---

## 0. Verdict in one paragraph

A graphic replacement is now safe. `STORE_Begin()` no longer drops directory entries and no longer commits
anything before the replacement has been written, validated and committed; it searches for a block-aligned run
that **no live entry of either recoverable directory copy references**, erases only that run, and returns a
clean `9` when no such run exists. The directory is validated structurally on load, so a pointer outside
`[128, 32768)`, a non-block-aligned start, a `len`/`pages` disagreement, an unknown `(kind,index)` or two
overlapping entries reject the whole copy instead of being silently clamped into looking valid. If the final
commit is refused, the in-RAM directory is rolled back to what the media still says. Consequence: **a failed
upload at any point leaves every previously stored object readable, byte-exact, with its original CRC** — proven
on a simulated NAND with injected program, erase, verify, torn-write and power-loss faults, and proven to be a
real change (the same scenario against the pre-patch allocator destroys the object).

---

## 1. Scope, authorization, boundaries

Authorized: prepare and implement an R1/R3/R4 firmware-source patch in `firmware_4/`, plus new files under
`work/v36/`. Not authorized and not done: flashing, resetting or power-cycling the node, opening COM4/COM5,
transmitting CAN, uploading objects, executing `Z`/`Q`/`R`/`APPLY` on hardware, changing the graphic protocol,
changing UID/session authentication, changing the dongle firmware, changing the GUI or the uploader, changing
the NAND directory format, and modifying the V2.56 / V3.3 / V3.5 baselines.

Everything below comes from source reading plus a host-side simulator. No hardware was touched, and the node's
NAND still holds whatever it held when this task started.

---

## 2. Files, hashes, diff

| file | before (SHA-256) | after (SHA-256) |
|---|---|---|
| `firmware_4/app/store.c` | `7E139F29C69D619E99B8D3F3B5BEAE75301C190CFB7E38F4749A2262F11BC4F7` | `90F507E373F9FA0FE03D31E9CBDE2ECA41FDB9E97B2CB683ACF95B35C2199C6D` |
| `firmware_4/app/store.h` | `1CFD9A8474F80ADAB68893C216EC4B06821EAB0B9F775F7EE67C5301E0BB46B9` | unchanged |
| `firmware_4/app/proto.c`, `nand.h`, `gen.h`, `font.c`, `layout.c`, `main.c`, `ican.c`, `uid.c` | — | unchanged |

* Unified diff for review: **`work/v36/store_repair.diff`** (430 lines, +244 / −81)
* Pristine pre-patch source kept for that diff: `work/v36/store.c.orig`
* `store.c` grew from 959 to 1112 lines. Line numbers below refer to the **patched** file with hash
  `90F507E3…C2199C6D`.

Nothing else under `firmware_4/` has a changed timestamp. The directory record layout (`DirEnt` 20 B,
`Directory` 500 B, `DIR_MAGIC`, `ENT_MAX`, `SLOT_USED`) and both copy positions (page 0, page 64) are
untouched, so a pack written by V3.6 is readable by the patched firmware and vice versa.

---

## 3. R1 — the allocator

### 3.1 What was wrong (from the source, not theorised)

Pre-patch `STORE_Begin()` (old lines 450-499):

```c
s_upStart = align_up(s_dir.nextPage);                            /* 64-page boundary          */
if (s_needWrap) s_upStart = DATA_FIRST_PG;                       /* V2.14 restart             */
if (s_upStart + need > DATA_LAST_PG) s_upStart = DATA_FIRST_PG;  /* V2.26 fence               */
if (dir_overlaps(s_upStart, need)) {                             /* the run holds a live object */
    dir_drop_range(s_upStart, need);                             /*   drop its entries ...    */
    if (dir_commit() != 0) return 9;                             /*   ... and COMMIT the drop */
}
for (b = 0; b < blocks; b++) NAND_EraseBlock(...);
```

The drop+commit happens **before a single byte of the replacement has arrived**. Once committed, the drop lives
in the copy with the higher `seq`, so the older copy (which still names the object) can never win recovery
again: from the store's point of view the object is gone. If the upload then fails — as it did 8 times out of 22
on the bench — the operator has lost a working object and gained nothing. Forward-only allocation hid this most
of the time; a wraparound made it certain.

### 3.2 What it does now

`STORE_Begin()` (patched, lines 450-490) has no destructive step left:

```c
uint32_t blocks = (s_upPages + NAND_PAGES_PER_BLK - 1) / NAND_PAGES_PER_BLK;
if (!alloc_run(blocks, &s_upStart)) {                  /* R1: safe search, or nothing            */
    s_upOn = 0;
    UART_Debug("store: no free run of "); ... ; return 9;
}
s_needWrap = 0;
for (b = 0; b < blocks; b++)
    if (NAND_EraseBlock((s_upStart / NAND_PAGES_PER_BLK) + b) != NAND_OK) { s_upOn = 0; return 9; }
```

`dir_busy_range()` (line 373) and `alloc_run()` (line 386):

```c
static uint8_t dir_busy_range(uint32_t pg, uint32_t pages)
{
    if (dir_img_overlaps(&s_dir, pg, pages))          return 1;   /* the live copy              */
    if (s_okA && dir_img_overlaps(&s_dirA, pg, pages)) return 1;  /* recoverable copy A         */
    if (s_okB && dir_img_overlaps(&s_dirB, pg, pages)) return 1;  /* recoverable copy B         */
    return 0;
}

static uint8_t alloc_run(uint32_t blocks, uint32_t *outPage)
{
    need = blocks * NAND_PAGES_PER_BLK;
    if (need > DATA_LAST_PG - DATA_FIRST_PG) return 0;         /* larger than the area        */
    from = clamp(s_dir.nextPage, DATA_FIRST_PG, DATA_LAST_PG);
    from = align_up(from, NAND_PAGES_PER_BLK);
    if (from + need > DATA_LAST_PG) from = DATA_FIRST_PG;      /* V2.26 fence                 */
    if (s_needWrap) from = DATA_FIRST_PG;                      /* V2.14 hint                  */
    for (lap = 0; lap < 2; lap++) {                            /* lap 0: from..end            */
        for (cand = (lap ? DATA_FIRST_PG : from);              /* lap 1: 128..from            */
             cand + need <= DATA_LAST_PG;
             cand += NAND_PAGES_PER_BLK) {
            if (lap == 1 && cand >= from) break;
            if (!dir_busy_range(cand, need)) { *outPage = cand; return 1; }
        }
    }
    return 0;
}
```

`dir_overlaps()` and `dir_drop_range()` are deleted: no code path in the store can drop a directory entry any
more. The only way an entry disappears is `STORE_Wipe()` (deliberate) or being replaced by a committed
replacement.

### 3.3 Geometry and alignment, stated exactly

* Page = 2048 B, block = 64 pages (`nand.h:4`). Erase granularity is a **block**, program granularity is a page.
* Directory copy A = page 0 (block 0), copy B = page 64 (block 1).
* Object area = `[DATA_FIRST_PG, DATA_LAST_PG) = [128, 32768)` pages; page 32768 = `DISK_FIRST_BLOCK 512`
  (64 MB), the first page of the FAT volume.
* Every run **starts on a 64-page boundary**, spans a whole number of blocks, and satisfies
  `start + blocks*64 <= 32768`. A 1-byte object still consumes one 128 KB block — unchanged, the erase geometry
  forces it.
* `nextPage` remains an unaligned *hint* (`startPage + pages` of the last commit). It is never dereferenced,
  and `alloc_run()` re-aligns and re-clamps it on every call, so a corrupt `nextPage` cannot aim the allocator at
  live data.
* The erase after allocation is the only place `NAND_EraseBlock()` is reached from the upload path, and it can
  only name blocks inside a run that `dir_busy_range()` declared free.

---

## 4. R3 — wraparound, replacement and reclamation

### 4.1 `s_needWrap` is now a hint, not a jump

`s_needWrap` is still set by `STORE_Data()` when a page program is refused (`store.c:525`, the V2.14 symptom:
a worn page that makes every later big object fail at the same offset). What changed is what it *does*: it used
to move `s_upStart` to `DATA_FIRST_PG` and then rely on the drop path to clear the way. Now it only sets the
starting point of the safe search:

```c
if (s_needWrap) from = DATA_FIRST_PG;   /* prefer the first data block, still skip live ranges */
```

Requirements met in this area:

* **Wraparound must not delete live entries** — the second lap (`lap = 1`) is a search, not a reset: every
  candidate is still passed through `dir_busy_range()`.
* **A full search before declaring storage full** — `alloc_run()` covers `[from, 32768)` and then `[128, from)`
  before it returns 0. There is no early "area full" exit any more; the old code gave up as soon as
  `start + need > DATA_LAST_PG` and jumped to 128 without checking whether 128 was free.
* **Replacement keeps the old entry and data until commit** — the entry is written by `dir_put()` only inside
  `STORE_End()`, after the length check, the running CRC check and the final partial-page program have all
  passed, and only then is it committed. `dir_put()` replaces in place, so a replacement costs no slot.
* **Failed or abandoned transfers consume no directory entry** — `begin` failure, `abort`, `data` failure, `end`
  length/CRC failure all return before `dir_put()`. 22 failed uploads leave `count` unchanged (test 14 asserts
  exactly this).
* **No unbounded loss** — `nextPage` is only advanced by a *successful* commit, so a run wasted by an abandoned
  upload is exactly the run the next attempt allocates again (it is unreferenced, hence "free" to
  `dir_busy_range()`), and it is erased again before use. Storage consumed by failures is therefore bounded by
  the size of the object in flight, and it is the same storage every time.

### 4.2 End-of-upload rollback (new)

`STORE_End()` used to leave the in-RAM directory describing an entry whose commit had just been refused: `s_dir`
kept the new `startPage`/`crc`, so a later `STORE_ObjRead()`/`STORE_ObjToLCD()` of that `(kind,index)` served
bytes the store had never committed, until the next reboot. The patch makes RAM agree with the media:

```c
DirEnt    e;
Directory before;                    /* R3: to undo the in-RAM change if the commit is refused */
...
s_upOn = 0;
before = s_dir;                      /* R3: the media is authoritative - remember what it still says */
if (dir_put(&e) != 0) return 8;      /* directory full - nothing was changed */
s_dir.nextPage = s_upStart + s_upPages;
if (dir_commit() != 0) {
    s_dir = before;                  /* restore the previous entry and the allocation hint */
    return 6;
}
store_refresh();
```

`Directory before` is 500 B of stack in `STORE_End()`. That is in line with existing practice — `dir_load()`
already puts two `Directory` records (1000 B) on the stack — and `STORE_End()` is not re-entrant and does not
run on the CAN interrupt path.

### 4.3 `STORE_Wipe()` keeps the two RAM images in step (new, RAM only)

The wiped directory is committed to one copy; the other copy still names the pre-wipe objects with a lower
`seq`, so it can never win recovery — but the allocator, which protects both images, would have kept those dead
ranges reserved. Two lines after the commit fix that, with no extra NAND write and no format change:

```c
s_dirA = s_dir;  s_dirB = s_dir;
```

---

## 5. The allocator's invariants

| # | Invariant | Where it is enforced |
|---|---|---|
| I1 | A block is erased only if no live entry of `s_dir`, `s_dirA` or `s_dirB` references any of its pages | `dir_busy_range()` ← `alloc_run()` |
| I2 | Every run is block-aligned and a whole number of blocks | `align_up`, `cand += NAND_PAGES_PER_BLK` |
| I3 | No run crosses `DATA_LAST_PG` (the FAT volume) | `if (from + need > DATA_LAST_PG)`, loop bound, `need > area` guard |
| I4 | Allocation either returns a run or changes nothing at all | `alloc_run()` has no side effects; the erase loop is after the success test |
| I5 | The directory is written only after payload length, payload CRC and the last page program have succeeded | `STORE_End()` order |
| I6 | A refused commit changes neither copy on the media and is rolled back in RAM | `dir_commit()` returns before `s_slot = next`; `s_dir = before` |
| I7 | A cycle (`lap 0` from `nextPage`, `lap 1` from 128) is always exhausted before "full" is reported | the two-loop search |
| I8 | Write/erase ordering is erase → program → verify (read-back) → publish (`s_slot`, RAM images) | `dir_commit()` |

---

## 6. Protecting BOTH recoverable directory generations

### 6.1 The mechanism

`dir_load()` (patched, line 222) no longer throws away the copy it did not select. It validates both, keeps both
images in RAM, and records which of them still count as recoverable:

```c
static Directory s_dirA, s_dirB;
static uint8_t   s_okA, s_okB;
...
if (NAND_ReadPage((uint8_t *)&a, DIR_A_PAGE, 0, sizeof(a)) == NAND_OK) okA = dir_validate(&a);
if (NAND_ReadPage((uint8_t *)&b, DIR_B_PAGE, 0, sizeof(b)) == NAND_OK) okB = dir_validate(&b);
s_dirA = a;   s_dirB = b;
s_okA  = okA; s_okB  = okB;
if (okA && (!okB || a.seq >= b.seq)) { s_dir = a; s_slot = 0; } else { s_dir = b; s_slot = 1; }
```

`alloc_run()` then treats the union of `s_dir`, `s_dirA`, `s_dirB` as busy (`dir_busy_range()`), and
`dir_commit()` refreshes the RAM image of the copy it has just written, so the union always describes what the
media actually holds:

```c
if (next == 0) { s_dirA = s_dir; s_okA = 1; }
else           { s_dirB = s_dir; s_okB = 1; }
```

* When both copies are equally up to date, the union is the live entry set: no loss of capacity.
* When they differ — the normal state right after a commit — the union is *current entries ∪ previous
  generation's entries*. The difference is exactly the objects that the last commit replaced. Those old ranges
  stay reserved **until the next commit overwrites the stale copy**, which is one successful upload later.
* After `STORE_Wipe()` the union is reset to the wiped (empty) directory in RAM, so a wipe frees everything at
  once.

RAM cost: 2 × `Directory` (2 × 500 B) + 2 flags. That is static RAM, not stack.

### 6.2 The power-failure matrix

The guarantee required is: *if recovery could select either copy after a power interruption, the allocator must
not erase data referenced by either recoverable copy until the newer directory is safely committed and the older
copy is no longer needed for recovery.* Point by point:

| Cut occurs | State of copy A | State of copy B | Recovery selects | Old object | Why |
|---|---|---|---|---|---|
| during `BEGIN` erase (no program yet) | generation N | generation N | either (identical) | intact | the erased run was free w.r.t. both |
| during `DATA` | N | N | either | intact | no directory write happened |
| during `dir_commit` **erase** of the inactive copy | N (live) | erased | A (only valid one) | intact | the erased copy held generation N−1 |
| during `dir_commit` **program** (torn page) | N (live) | half-written, CRC fails | A | intact | read-back never published; `s_dir` rolled back |
| after program, before the read-back compare | N | N+1, valid | B (higher seq) | *replaced* — correctly | the new entry's payload was fully written and CRC-verified before the directory was touched |
| after commit, before `store_refresh()`/reload | N | N+1 | B | *replaced* — correctly | `dir_load()` at boot re-derives everything |
| during the next upload's `BEGIN` erase | N | N+1 | B | intact | the run is free w.r.t. **both** copies |

The fifth row is the one that justifies not needing a format change: the copy that recovery would select after a
power cut is always either the *verified* new generation or the *protected* old one, never something in between.
That is why the R1 stop condition ("stop if safe two-generation reclamation needs a directory-format change")
is **not** triggered.

### 6.3 The precise moment old data becomes reclaimable

A page range named by generation *N* stops being reserved at the first `alloc_run()` that runs after **both** of
these have happened:

1. a commit wrote generation *N+1* in which the `(kind,index)` no longer names that range (`dir_put()`
   replaced it, or `STORE_Wipe()` cleared it), **and**
2. a later commit overwrote the copy that still held generation *N*, so both copies now agree.

Until (2), the range stays reserved even though the live directory no longer names it. That is deliberate: it is
the copy a power cut would fall back to if the new copy were ever unreadable. In practice (2) is the *next*
successful upload's commit, i.e. the cost is bounded to one object's worth of reserved space per generation.

This transition is asserted directly in test 10:

```
10 committed-then-powercut: the old range is still reserved (the superseded copy names it)   -> ok
10 committed-then-powercut: after the next commit the old range is reclaimable              -> ok
```

---

## 7. Insufficient free space

When `alloc_run()` returns 0, `STORE_Begin()` returns **9** and the protocol answers `NAK 9` on the `BEGIN`
frame (unchanged code path — `proto.c` passes `STORE_Begin()`'s rc straight through). At that moment, provably:

* no block has been erased, programmed or read;
* both directory copies on the media are byte-identical to what they were;
* both sequence numbers are unchanged;
* every live entry is unchanged (and, since the allocator never drops, nothing could have been dropped);
* the object that the operator was replacing is still the one the node serves, on the glass and over IDENT.

Test 12 asserts each of those, including "no NAND operation at all" and a byte comparison of both copies. The
`9` is the same code the store already used for "cannot erase the target block", so no protocol, GUI or uploader
change is needed to report it.

Three distinct "no" cases are collapsed into that one code (all of them clean):

1. the object is larger than the whole object area (`need > 32768 − 128`);
2. no free run exists anywhere (the realistic case: the area is genuinely full);
3. the chosen run's erase was refused by the device (`NAND_ErrBlock`-style worn block) — still nothing dropped,
   nothing committed, old pack intact.

---

## 8. R4 — directory validation and what happens to bad metadata

### 8.1 What was checked before, and what it cost

Pre-patch `dir_load()` accepted a copy if `magic` matched and the CRC of the bytes matched. That proves the
record was written by *this* firmware at some point; it says nothing about whether the pointers in it are
usable. The V2.26 incident is the documented cost: after the allocator walked into the FAT volume, an entry
whose pages had been reused was still "valid", so the node served FAT bytes as a picture (`BGD1 slot 0` holding
`"KDSM…"`) and the panel went flat with no error.

### 8.2 What is checked now — `dir_validate()` (patched, line 171)

| Check | Rejects when | Rationale |
|---|---|---|
| `magic == DIR_MAGIC` | a foreign or unwritten record | as before |
| `crc == CRC32(record − 4)` | torn or bit-rotted record | as before |
| `count <= ENT_MAX (24)` | nonsense count | a count above the array would walk off the end of `ent[]` |
| `nextPage <= DATA_LAST_PG` | an allocation hint past the fence | above `32768` it would aim the allocator into the FAT volume |
| `kind` ∈ {1..6} | unknown kind | a kind the readers never ask for is a sign of foreign metadata |
| `index <= kind_index_max(kind)` | index outside its kind | fonts 0-8, layouts 0-3, arrows 0-2, backgrounds 0-3, map 0, settings 0 |
| `len != 0 && pages != 0` | empty entry marked used | |
| `ceil(len/2048) == pages` | length and page count disagree | a mismatch means the readers would stop early or run past the object |
| `startPage >= 128` | points into the directory blocks | would overwrite a directory copy on the next erase |
| `startPage % 64 == 0` | not block-aligned | the erase geometry cannot honour it: erasing the containing block would kill a neighbouring object |
| `startPage + pages <= 32768` | crosses into the FAT volume | the V2.26 hazard |
| no two live entries overlap | overlaps | two objects claiming the same bytes; one of them is wrong and neither can be trusted |

`nextPage` is the one field that is *not* fatal when it is too small: below `128` it is clamped up by
`dir_load()`. That is deliberate and safe because `nextPage` is an allocation hint, never a data pointer — a
corrupted hint cannot make the store read or erase anything (every candidate is re-checked by
`dir_busy_range()`), so clamping it hides no corruption of data. Every other field above is a data pointer or a
length, and those are never clamped.

### 8.3 Recovery behaviour for invalid metadata

* **One copy fails, the other validates** → the valid copy is used. This is the whole point of the dual copy and
  it works identically to before; the difference is that a structurally impossible copy now counts as failed
  instead of being trusted.
* **Both copies fail** → the store starts from an empty directory *in RAM* (magic, `seq = 1`,
  `nextPage = 128`, `count = 0`); `STORE_Init()` then publishes it (existing code, line ~876). Nothing is
  reserved, nothing is served, and the console `Q`/`STORE_DbgPrint` line shows `A=N B=N`, which is the
  difference between "this node never had a pack" and "this node lost its pack". The previous objects become
  unreachable — the honest outcome, because with no trustworthy entry there is no way to tell which pages
  belonged to whom, and serving guessed bytes is exactly the failure this patch exists to prevent.
* **A copy that fails validation is never partially imported.** The check is per copy, not per entry, so a
  directory with one impossible entry is discarded as a whole rather than silently losing that one object and
  keeping the rest — a directory we cannot fully explain is not a directory we should trust.
* Nothing is repaired in place, and no copy is rewritten by the load path. `s_dir` in RAM is the only thing that
  changes, and only when *neither* copy is usable.

---

## 9. Test design and results (host-side only)

### 9.1 What exists

| file | role |
|---|---|
| `work/v36/host/nand_sim.js` | deterministic NAND model: page 2048 B / block 64 pages, sparse page store, full operation log, fault injection (`failEraseBlocks`, `failProgramPages`, `shortProgramPages` = power cut mid-program), and a hard **FAT guard** — any erase/program/read at or past page 32768 throws |
| `work/v36/host/store_model.js` | one-for-one model of the patched store: `dirValidate`, `dirLoad`, `dirCommit`, `dirPut`, `dirBusyRange`, `allocRun`, `begin`, `data`, `end`, `wipe`, `objRead`, `powerCycle`. Each function names the `store.c` range it mirrors; return codes are the firmware's (0/2/5/6/7/8/9) |
| `work/v36/host/store_repair.test.js` | the 16 required scenarios, 69 individual assertions (byte-level) |
| `work/v36/host/store_legacy_check.js` | discrimination check: the same scenario against the **pre-patch** allocator, reconstructed from `store.c.orig` |
| `work/v36/host/last-test-output.txt`, `legacy-check-output.txt` | captured output of the two runs |

**Why a model rather than the C:** this machine has no C compiler (`gcc`, `clang`, `arm-none-eabi-gcc` all
absent; node 22, git, python only), so the patch cannot be compiled or linked here. The model is the executable
form of the same algorithm, mirroring the patched C statement for statement — including the order of the checks
in `end()` and the exact rc values. What it does **not** prove is that the C compiles; see §11.1.

### 9.2 How to run

```powershell
cd D:\Projects\Autinor\landing_node_LCD
node work\v36\host\store_repair.test.js     # exit 0 = all pass
node work\v36\host\store_legacy_check.js    # exit 0 = the suite discriminates
```

Latest run (captured in `last-test-output.txt`):

```
store repair host tests: 69 passed, 0 failed
all checks passed
```

### 9.3 Requirement → test map

| # | Required scenario | Test | Result |
|---|---|---|---|
| 1 | replace an object with sufficient forward space | 1 | pass |
| 2 | abort immediately after BEGIN | 2 | pass |
| 3 | abort after several DATA frames | 3 | pass |
| 4 | inject a page-program failure | 4, 13 | pass |
| 5 | inject an erase failure | 5, 13 | pass |
| 6 | inject a CRC mismatch | 6, 13 | pass |
| 7 | inject a length mismatch | 7, 13 | pass |
| 8 | inject a directory commit failure | 8, 13 | pass |
| 9 | power loss during directory-copy programming | 9 (torn program) | pass |
| 10 | power loss after directory commit, before graphic reload | 10 | pass |
| 11 | fill the area until wraparound is required | 11, 15 | pass |
| 12 | attempt a replacement when no safe free range exists | 12 | pass |
| 13 | old object readable after every failed replacement | 2-9 each, plus 13 (all seven modes, before and after a reboot) | pass |
| 14 | unrelated live objects remain readable | 14 (font + background + map through a failed replacement) | pass |
| 15 | the FAT volume at page 32768 is never touched | 15 (40 uploads, every operation range checked) | pass |
| 16 | the allocator does not erase pages referenced by either recoverable generation | 16 (12 replacements, each allocation checked against both images before the erase) | pass |

What "pass" means in each case, concretely — every failure-injection test compares **actual NAND bytes**:

* both directory copies (`readPage` of page 0 and page 64) are byte-identical to the pre-failure snapshot;
* both sequence numbers are unchanged;
* the live entry still names the old `startPage`, `len` and `crc`;
* the old object reads back **byte-exact** through `objRead`, not merely "an entry exists";
* an unrelated object (background, map) reads back byte-exact;
* the erase/program log contains no operation on the old object's block, and none at or past page 32768;
* after `powerCycle()` (RAM lost, media kept) the same object is still the one served.

Test 15 additionally checks *every* object the store accepted over a 40-upload mixed-size run (including a
1 229 770 B background and five abandoned uploads) — all of them read back byte-exact, before and after a
reboot.

### 9.4 Proof that the suite is not vacuous

`store_legacy_check.js` runs one scenario against both allocators: an object is in the pack, the append pointer
is aimed at that object's block (what a wraparound does), an upload starts and then dies — the bench pattern
that lost 8 objects out of 22.

```
pre-patch allocator : {"begin":0,"fontStillLive":false,"fontIntact":false,"fontIntactAfterReboot":false,"count":2}
repaired allocator  : {"begin":0,"fontStillLive":true,"fontIntact":true,"fontIntactAfterReboot":true,"count":2}
legacy loses the object : true
repair keeps the object  : true
DISCRIMINATION OK - the tests above would have caught the old bug
```

Note `count: 2` in **both** rows: the pre-patch allocator destroyed a live object while the directory count
stayed exactly the same. That is the concrete reason this suite compares bytes rather than counts.

---

## 10. Read-time integrity review (documented, not changed)

The task asked for this to be reviewed and, if missing, proposed separately rather than folded in. **It is
missing.**

`STORE_ObjRead()` (store.c:690-717), `STORE_ObjToLCD()` (line 719-726) and `STORE_ObjLen()`/`dir_find()`
(lines 322-331) look an entry up by `(kind,index)` and then stream the pages. The entry's `crc` field is
**never re-verified on read**: the CRC that `STORE_End()` checked covers the bytes as they arrived over CAN,
and once committed nothing ever compares it against the bytes in NAND again. The loaders that parse structure
(`map_load()` checks the `MAP1` magic and bounds, `font.c`/`layout.c` check their own headers) get a shape check
but not an integrity check, and the 1.2 MB background is streamed straight to the panel by
`NAND_StreamToLCD()` with no checksum at all.

Consequence today: a page that degrades in the field is detected only indirectly, by a parser rejecting a
header. A background that rots outside its header region paints corrupt pixels with no error anywhere.

**Proposed follow-up (not part of this patch, not implemented here):** a `STORE_Verify(kind, index)` that
re-reads the object and compares it against the stored CRC, surfaced on the console `Q` line as a per-object
`ok/bad` bit — then, optionally, call it for one object per boot in round-robin so the whole pack gets audited
without a long stall. That touches the read path and the console output, both outside R1/R3/R4, so it belongs in
a separate change with its own review.

---

## 11. Unresolved limitations

**11.1 The C has not been compiled.** No C toolchain exists on this machine, so the patch is verified by reading
and by a model, not by the compiler. Before it is flashed it should get one build (`build.ps1` / the Keil
project in `firmware_4/`), and the warning output is worth reading for two things: `-Wunused-function` (the two
deleted helpers are gone, so this should be clean) and any signed/unsigned comparison inside `dir_validate()`
(`e->index > kind_index_max(e->kind)` promotes both sides to `int`, which is correct for values 0..255).

**11.2 Stack use in `STORE_End()` grew by ~500 B** (`Directory before`). `dir_load()` already uses 1000 B, so
the frame is within what the firmware already tolerates, but a map-file check of `Main_Stack` should confirm the
worst-case path before release. If it is tight, `before` can be made `static` like `dir_commit()`'s `rb` — 500 B
of permanent RAM instead of stack, which works only because `STORE_End()` is not re-entrant.

**11.3 After a *failed* commit, the RAM flags for the clobbered copy are stale.** `dir_commit()` erases the
inactive copy and may then fail; `s_okA`/`s_okB` still claim that copy is recoverable, so `dir_busy_range()`
keeps reserving the ranges it used to name until the next successful commit rewrites it. This is fail-safe
(it over-reserves, never under-reserves) but it can waste capacity for one upload and, in the extreme, make a
legitimate upload answer `NAK 9` once. Clearing the flag on failure would be more precise; it was left out to
keep the commit path's change surface minimal. Worth revisiting if a `NAK 9` is ever seen without a genuinely
full area.

**11.4 The superseded generation is protected for one upload too long.** Deliberate, and quantified in §6.3: the
old range of a replaced object stays reserved until the next commit. With 66 MB of object area and a 1.2 MB
background this is irrelevant in practice, but it is a real, bounded cost, not an accident.

**11.5 The allocator is a linear scan.** `alloc_run()` walks at most 510 block candidates, each against ≤ 3 × 24
entries: bounded and fast enough for an upload path, but it is O(area/64 × entries) rather than a free list. A
free list would need its own persistent structure (a format change, out of scope).

**11.6 The simulator models behaviour, not silicon.** It models page/block semantics, one-shot program and erase
failures, torn programs, and it enforces the FAT boundary. It does not model wear levelling, ECC, the device's
internal bad-block table or read-disturb. None of those change the transaction logic under test, but a hardware
soak is the only way to see the real device's bad-block behaviour — explicitly outside this task.

**11.7 Not addressed here (unchanged, carried over from the audit).** Whether `s_reloadPending` is guaranteed to
be consumed after `STORE_End()`; the host-side improvement to print the *first* NAK detail per object instead of
the last; and the still-unanswered question of why `STORE_Begin()` failed on the FNT1 upload (the §8 DIAG
counters from the audit remain the way to answer it). None is a safety issue for this patch, and all of them
would touch protocol/GUI code that was out of bounds.

---

## 12. Confirmation: nothing outside the patch moved

| Area | State |
|---|---|
| `firmware_4/app/store.c` | **modified** (the only firmware file) |
| `firmware_4/app/store.h` | untouched — hash identical; no API, struct, `ENT_MAX`, kind list or rc code changed |
| `firmware_4/app/proto.c` | untouched — the graphics protocol is byte-identical: same opcodes, frame layout and NAK codes |
| UID / session authentication (`uid.c`, `uid.h`, `gen.h`) | untouched |
| NAND directory format (magic, record size, both copy positions, slot layout) | untouched |
| Dongle firmware | untouched (not in this repository) |
| GUI `Lcd_node_gui/index.html`, uploader `tools/lcd-can-v36-upload.js`, upload server, start scripts | untouched |
| `firmware/`, `firmware_2/`, `firmware_3/` (V2.56 / V3.3 / V3.5 baselines) | untouched |
| Serial upload path, `tools/lcd-upload.js` | untouched |
| Hardware | not flashed, not reset, no COM port opened, no CAN frame sent |

New files only:

```
work/v36/NAND_TRANSACTION_REPAIR_REPORT.md   (this report)
work/v36/store_repair.diff                   (the patch, unified diff)
work/v36/store.c.orig                        (pre-patch source, for the diff)
work/v36/host/nand_sim.js
work/v36/host/store_model.js
work/v36/host/store_repair.test.js
work/v36/host/store_legacy_check.js
work/v36/host/last-test-output.txt
work/v36/host/legacy-check-output.txt
```

---

## 13. Reviewing and applying

1. Read `work/v36/store_repair.diff` (430 lines, +244 / −81). The hunks are, in order: the two-generation RAM
   images; `kind_index_max()` / `dir_img_overlaps()` / `dir_validate()`; the rewritten `dir_load()`;
   the image refresh in `dir_commit()`; `dir_busy_range()` / `alloc_run()` replacing
   `dir_overlaps()` / `dir_drop_range()`; the new `STORE_Begin()` allocation block; the `STORE_End()` rollback;
   the `STORE_Wipe()` image sync.
2. Re-run the two node commands in §9.2 — deterministic, no hardware, no network.
3. Build `firmware_4` with the normal toolchain and check the warnings named in §11.1 and the stack figure in
   §11.2.
4. Only then consider flashing. When the node is next on the bench, the observable change is: a failed upload
   leaves `Q`'s `cnt` and the served object exactly as they were, and a full area reports `NAK 9` on `BEGIN`
   with the pack still painting.

*End of report.*







