# NAND graphic transaction audit — does a failed upload ever destroy the working graphics?

**Status: read-only audit.** No firmware was flashed or modified, no CAN frame was transmitted, no serial
port was opened, no object was uploaded, no `Z`/APPLY was issued, no NAND write was performed while
producing this document. Every statement is labelled:

| label | meaning |
|---|---|
| **[SRC]** | proven by reading the source, with `file:line` |
| **[TEST]** | proven by an experiment run earlier in this work (evidence quoted) |
| **[HYP]** | hypothesis — consistent with the evidence, **not** proven |

Firmware tree: `firmware_4/` (V3.6).

---

## 0. Executive summary

* **Lookup is by `(kind, index)`** through one directory held in RAM and loaded from two NAND copies. **[SRC]**
* **The directory is a dual-copy journal; the object data is *not* copy-on-write in the strict sense.**
  New data is appended forward, so normally the old object survives — but **when the append pointer wraps,
  `STORE_Begin()` erases blocks and drops directory entries *before* the replacement has been received**
  (`store.c:326-342`). That path breaks the guarantee you want. **[SRC]**
* **Activation point** = `dir_commit()` returning 0 inside `STORE_End()` (`store.c:433`), then the RAM
  reload flag (`proto.c:707`). Until the reload runs the glass may still paint the *old* object from RAM
  caches although NAND already holds the new one. **[SRC]**
* **NAK 7 at END = `STORE_End()` return code 7 = `s_upOn == 0`** (`store.c:400-401` → `proto.c:696-700`).
  The other NAK 7 site (ownership, `proto.c:659-663`) cannot fire for a CAN-to-CAN transfer, because
  `xfer_owner_ok()` passes when `s_xferOn == 0` or the carriers match (`proto.c:223-226`). **[SRC]**
* The **root cause of the last FNT1 failure is not proven**: the first-cause code (`STORE_Begin()` rc) is
  sent on the **first DATA frame's** acknowledgement (`proto.c:547`), and the host never displayed it.
* **The ESP32 dongle firmware is not in this repository** (`work/v34/CAN_SESSION_FAILURE_AUDIT.md:317`), so
  its first-frame loss and load stalls can only be described behaviourally. **[SRC/HYP]**

**Safety verdict (short form): a failed replacement preserves the previous graphics only while the object
area has free space ahead of the old object and no wrap is triggered. It is not guaranteed.**

---

## 1. NAND layout and geometry

**[SRC] `store.c:4-10`**

```
page 0        directory copy A      (block 0 page 0)
page 64       directory copy B      (block 1 page 0)
block 2..     object data, allocated forward
```

**[SRC] `store.c:19-34`**

```c
#define DIR_MAGIC       0x32444952UL   /* "RID2" */
#define ENT_MAX         24
#define SLOT_USED       0xA5
#define DIR_A_PAGE      0
#define DIR_B_PAGE      (NAND_PAGES_PER_BLK)          /* 64  */
#define DATA_FIRST_PG   (2 * NAND_PAGES_PER_BLK)      /* 128 */
#define DATA_LAST_PG    ((uint32_t)DISK_FIRST_BLOCK * NAND_PAGES_PER_BLK)
```

**[SRC] `nand.h:4`** — one page = 2048 B + 64 B spare, one block = 64 pages; with `DISK_FIRST_BLOCK = 512`
the object area is pages 128..32767 = **64 MB**, and pages ≥ 32768 belong to the FAT volume
(`store.c:26-34`, the V2.26 "never walk into the volume" fence).

This matches the bench console **[TEST]**:

```
STORE dir A=Y(153) B=Y(154) live=A cnt=0 cm=0 seq=155 next=128 lim=32768 map=0 ready=0
nand id=0x9500F1EF rb=0 st=0x60
```
(`next=128` = `DATA_FIRST_PG`; `153/154` are directory **sequence numbers**, not pages.)

### Records

**[SRC] `store.c:36-55`**

```c
typedef struct { uint8_t used, kind, index, rsv; uint32_t startPage, pages, len, crc; } DirEnt;  /* 20 B */
typedef struct { uint32_t magic, seq, nextPage; uint16_t count, rsv;
                 DirEnt ent[ENT_MAX]; uint32_t crc; } Directory;
```

**[SRC] `store.h:17-22`** — kinds, identical to the pack's object ids:

```c
#define STORE_FONT 1   /* + slot 0..2 */    #define STORE_SET   4
#define STORE_LAYOUT 2 /* + design 0..3 */  #define STORE_ARROW 5
#define STORE_MAP 3                          #define STORE_BG    6 /* + design 0..3 */
```

## 2. Object identity and the lookup path (Phase 1 §1, questions 1-7)

**1. Graphics are identified by `(kind, index)` — [SRC].** `dir_find(kind, index)` (`store.c:194-203`) is
the only lookup. There is no name and no string key.

**2. No filename or name-based lookup exists anywhere — [SRC].** `DirEnt` has no path/string field
(`store.c:36-45`); the pack carries a numeric object id only (`store.h:16-22`).

**3. The directory maps `(kind,index) → startPage, pages, len, crc` — [SRC].** Those are exactly the entry
fields (`store.c:36-45`) filled at commit (`store.c:419-426`).

**4. Read path: directory → physical page → read → *length/magic checks only* — [SRC].**

```c
uint32_t STORE_ObjLen(kind, index)                 store.c:522  dir_find(...)->len, 0 if absent
int      STORE_ObjRead(kind, index, off, buf, len) store.c:528  dir_find, then NAND_ReadPage
int      STORE_ObjToLCD(kind, index, off, len)     store.c:556  NAND_StreamToLCD(startPage*PAGE + off)
```

`STORE_ObjRead` derives `page` and the in-page offset from `startPage * NAND_PAGE_SIZE + off`
(`store.c:537-543`). `STORE_ObjToLCD` streams straight to the panel (`store.c:562`, `nand.h:25-27`) and is
the fast background path.

**The entry CRC is not re-verified on read.** It is checked once, at commit (`store.c:407-411`). Reads
verify *headers*: font magic/dataOff (`font.c:38, :56`), layout header (`layout.c:116-119`), background
header + palette (`layout.c:645-646, :667, :692-693, :1117, :1170`). **A later-corrupted object is served
on trust** — the directory is a claim, not a per-read verification.

**5. No fixed-address reads — [SRC].** Every font/layout/arrow/background/map read in `font.c`
(`:38, :56, :196`), `layout.c` (`:71, :116-119, :506-542, :645-693, :740, :796-898, :917, :1103-1127,
:1163-1235`) and `store.c:578-598` goes through `STORE_ObjLen/ObjRead/ObjToLCD`. No literal page numbers
exist outside `store.c`'s layout defines.

**6. One lookup, several typed callers — [SRC].** `FONT_Load/FONT_LoadAll` → `STORE_FONT`;
`LAYOUT_Load` → `STORE_LAYOUT`; arrows → `STORE_ARROW`; backgrounds → `STORE_BG` (`STORE_ObjToLCD` for the
row-by-row path, `layout.c:1227, :1235`); map → `STORE_MAP` (`store.c:566-598`). All end in `dir_find`.

**7. Missing / duplicate / corrupt / invalid — [SRC]**

| case | behaviour |
|---|---|
| absent | `dir_find` → 0, `STORE_ObjLen` = 0 (`store.c:522-527`) → caller falls back (flat colour, vendor font) |
| duplicate `(kind,index)` | impossible — `dir_put` overwrites in place (`store.c:205-218`) |
| data erased/reused under a live entry | **served anyway** (no CRC at read); `dir_drop_range` is the only defence and runs just before a block is reused (`store.c:242-265`) |
| `used != 0xA5` | skipped (`store.c:199, :229, :251`) |
| count ≥ 24 | `dir_put` → -1 → `STORE_End` → 8 → NAK 8 (`store.c:214-215, :430-431`) |

### Latest entry vs cached copy — [SRC]

Reads resolve through the RAM directory, which `dir_commit()` replaces (`store.c:146-192`) and
`store_refresh()` re-derives (`store.c:620-623`), so **new reads always see the newest entry**.

**But the renderer caches object contents in RAM**: `LAYOUT_Load` copies a whole layout into `d->pool`
(`layout.c:116-119`), `FONT_Load` caches glyph tables (`font.c:38-60, :196`), the map lives in RAM
(`store.c:100-101, :566-598`). After a commit the firmware only sets `s_reloadPending = 1`
(`proto.c:707`, "ACK FIRST, RELOAD LATER", `proto.c:702-706`); the main loop reloads later. **So
"committed in NAND" and "on the glass" are two different moments** — and `s_ready` (which gates the
content path at boot, `main.c:344`) is only `dir_find(STORE_FONT,0) && mapCount` (`store.c:623`), i.e. it
does not look at layouts or backgrounds at all.

## 3. The two directory copies — validity, selection, recovery (Phase 1 §2)

**[SRC] `store.c:110-143` (`dir_load`)**

```c
NAND_ReadPage(&a, DIR_A_PAGE, ...); okA = (a.magic == DIR_MAGIC) && (a.crc == CRC32_Calc(&a, sizeof(a)-4));
NAND_ReadPage(&b, DIR_B_PAGE, ...); okB = (b.magic == DIR_MAGIC) && (b.crc == CRC32_Calc(&b, sizeof(b)-4));
if (!okA && !okB) { /* fresh empty directory: seq = 1, nextPage = DATA_FIRST_PG */ }
if (okA && (!okB || a.seq >= b.seq)) { s_dir = a; s_slot = 0; } else { s_dir = b; s_slot = 1; }
if (s_dir.nextPage < DATA_FIRST_PG) s_dir.nextPage = DATA_FIRST_PG;
```

| question | answer |
|---|---|
| valid copy | magic `RID2` **and** CRC32 over `sizeof(Directory)-4` — **[SRC]** `:118-121` |
| newest copy | `a.seq >= b.seq`, A wins ties — **[SRC]** `:138` |
| one valid, one corrupt | the valid one wins (`!okB` / `!okA`) — **[SRC]** `:138-139` |
| both corrupt | an **empty** directory is synthesised (`seq=1`, count=0, `nextPage=128`): no pages are named, so all previous content becomes unreachable — **[SRC]** `:126-137` |
| seq wraparound | **not handled.** `seq` is `uint32_t` (`store.c:49`), `dir_commit` does `s_dir.seq++` (`:154`), and the comparison is plain `>=`. After 2^32 commits the older copy would win. Practically unreachable, but unhandled — **[SRC]** |
| commit writes the inactive copy and reads it back | **yes**: erase that block, write, read back, byte-compare; any mismatch refuses the commit (`s_dbgCmCode` 1..4) — **[SRC]** `:146-192` |
| old copy untouched until the new verifies | **yes** — only the inactive block is erased — **[SRC]** `:149-168` |
| recovery can select a directory pointing at erased data | **yes.** `dir_load` validates only the record's own CRC: it never checks that `startPage/pages` lie inside `128..32767`, that the pages still hold the object, or that `len`/`crc` match the media. `nextPage` is only clamped *upwards* to 128 (`:140-141`), never to `DATA_LAST_PG` — **[SRC]** |

Bench evidence consistent with "the record alone is trusted": after the wipe the console showed
`next=128 lim=32768 cnt=0` **[TEST]**.

## 4. Replacement: the exact call chain and the transaction timeline (Phase 2)

### 4.1 Call chain, with the state each step changes

| step | code | what happens |
|---|---|---|
| 1 | `proto.c:439-472` OP_BEGIN | session gate `:443-450`, ownership `:454-458`, then `s_xferOn=1`, `s_xferCan=s_srcCan`, `s_pendOn=1`, `s_pendKind=f[1]`, `s_pendLen`, `s_pendCrc`; **`ack(0,0)` at `:471`** |
| 2 | `proto.c:510-550` first DATA | session gate `:492`, ownership `:502`, `objIdx = payload[4]` (`:520`; forced 0 for MAP/SET `:522-523`), **`STORE_Begin(...)` at `:525`**, `s_pendOn=0`; on rc → clear transfer state, `ack(1, rc)` (`:527-548`) |
| 3 | `store.c:268-346` `STORE_Begin` | kind/len → 2 (`:272-273`); `s_upPages` (`:282`); block-aligned start from `nextPage` (`:293`); **`s_needWrap` forces restart at 128** (`:298-303`); fence + wrap to 128 if it would pass `DATA_LAST_PG`, rc 9 if it cannot fit (`:305-321`); **`dir_overlaps` → `dir_drop_range` → `dir_commit`** (`:326-335`); erase the blocks, rc 9 on failure (`:337-342`); `s_upOn = 1` (`:344`) |
| 4 | `store.c:348-386` `STORE_Data` | `if (!s_upOn) return 7` (`:353-354`); trims zero padding to the announced length (`:360-362`); page program, rc 6 on failure and `s_needWrap = 1` (`:373-380`) |
| 5 | `store.c:396-448` `STORE_End` | `if (!s_upOn) return 7` (`:400-401`); byte count vs `s_upLen` else 5 (`:402-406`); running CRC vs declared CRC else 5 (`:407-411`); last partial page rc 6 (`:412-417`); build entry (`:419-426`); `dir_put` rc 8 (`:430-431`); `nextPage = startPage + pages` (`:432`); **`dir_commit()` rc 6 (`:433`)**; `store_refresh()` (`:435`) |
| 6 | `proto.c:696-700` | `rc = STORE_End(); if (rc) { ack(1, rc); break; }` |
| 7 | `proto.c:702-707` | positive ack, then `s_reloadPending = 1` — active in NAND, **not yet on the glass** |
| 8 | main loop | reload re-reads through `dir_find` → the new object is painted |

### 4.2 Timeline — which copy is authoritative, which pages are safe to erase

| stage | authoritative directory | state of the OLD object | new data pages |
|---|---|---|---|
| old object active | A (say) | entry present, pages leased | — |
| BEGIN received | A | untouched | — |
| **`STORE_Begin` runs** | A | **untouched *unless* the allocation target overlaps it** — `dir_overlaps`/`dir_drop_range` may drop entries and `dir_commit` publishes that drop (`store.c:326-335`) | erased, then written |
| DATA in progress | A (possibly minus the dropped entries) | if dropped at Begin it is already unreachable, **before the new object exists** | partially written |
| END validates length/CRC | A | same | complete or rejected |
| `dir_put` + `dir_commit` | **B** (written, read back, verified) | entry replaced for the same `(kind,index)`; pages still intact | committed |
| after commit, before reload | B | pages intact (garbage soon); the glass may still show the old bytes | committed |
| reload | B | unreachable | on the glass |
| a later wrap erases those pages | B | **only now physically destroyed**; `dir_drop_range` removes such an entry (`store.c:242-265`) | — |

### 4.3 The ten Phase-2 questions, answered from the code

1. **New pages without touching the old object's pages?** *Normally yes* — block-aligned forward from
   `nextPage` (`store.c:293`). **Not always**: `s_needWrap` and the `DATA_LAST_PG` fence restart at
   `DATA_FIRST_PG` (`:298-303, :312-321`), which can be exactly where old objects live. **[SRC]**
2. **Can it erase a block holding the old object before the replacement is complete?** **Yes** — the erase
   is inside `STORE_Begin` (`:337-342`), before a single DATA byte is accepted. **[SRC]**
3. **Does `dir_drop_range()` remove old entries before the new object is committed?** **Yes**, and it
   commits that removal immediately (`:326-335`). **[SRC]**
4. **Failed halfway — is the old entry still valid?** In the forward case yes (nothing touched it, no
   commit). After a wrap: **no**. **[SRC]**
5. **CRC error at END — is the old object still available?** Forward case: yes, `STORE_End` returns 5
   **before** `dir_put`/`dir_commit` (`:402-411, :430`). After a wrap: no. **[SRC]**
6. **New copy fails to write/verify — is the old authoritative?** **Yes**: `dir_commit` returns -1 without
   advancing `s_slot` (`:159-191`), `STORE_End` maps it to rc 6 (`:433-434`). Caveat: a wrap-time *drop*
   commit may already have succeeded. **[SRC]**
7. **Power loss anywhere — what loads?** `dir_load` picks the valid copy with the highest `seq` (`:138`):
   either the old directory or a fully verified new one. **But** entries dropped by a wrap-time
   `dir_drop_range` commit are gone in *both* copies. **[SRC]**
8. **When does the new version become active?** At `dir_commit()` success inside `STORE_End` (`:433`); on
   the glass only when the reload flag is consumed (`proto.c:707`). **[SRC]**
9. **Old pages reclaimable only after the new entry is committed?** **No.** Reclaim happens when a later
   upload erases the block, and that decision precedes validation (`:326-342`). **[SRC]**
10. **Does it guarantee the old stage survives every possible failed upload?** **No.** Forward-case
    failures are safe; the wrap / `s_needWrap` / fence paths are not. **[SRC]**

### 4.4 Verdict on the two-copy design — [SRC]

It is a **dual-copy metadata journal with verify-after-write**: the record is atomic, one of the two copies
always survives, and a torn write is rejected. Object **data** is copy-on-write *incidentally* — the
append-only allocator happens not to reuse pages it still references. Once it wraps (by design at
`DATA_LAST_PG`, or early via `s_needWrap`), "allocate before destroy" is lost: pages are erased and entries
dropped first, and the upload can still fail afterwards. `store.h:7-9` states the intended guarantee
("writes into freshly allocated pages and keeps the old objects") — true in the common case, not enforced.

## 5. NAK 7 — the exact mapping (Phase 3 §1-2)

**There are four distinct places that can put detail `7` on the wire.** They are *not* the same thing, and
the recent log could not distinguish them:

| # | site | condition | reaches the wire as |
|---|---|---|---|
| A | `proto.c:454-458` OP_BEGIN | `s_xferOn && !xfer_owner_ok()` | `ack(1,7)` |
| B | `proto.c:502-506` OP_DATA | `!xfer_owner_ok()` | `ack(1,7)` |
| C | `proto.c:551-555` OP_DATA | `!STORE_Busy()` (no object open) | `ack(1,7)` |
| D | `proto.c:659-663` OP_END | `!xfer_owner_ok()` | `ack(1,7)` |
| **E** | `store.c:400-401` via `proto.c:696-700` | `STORE_End()` returns **7** (`!s_upOn`) | `ack(1, rc)` → `ack(1,7)` |

`xfer_owner_ok()` is:

```c
static uint8_t xfer_owner_ok(void) { return (uint8_t)(!s_xferOn || (s_srcCan == s_xferCan)); }  /* :223-226 */
```

**Consequence (source-proven):** for a CAN-originated transfer, `s_srcCan == s_xferCan == 1`, so A, B and D
can only fire if `s_xferOn` is 1 with a *different* carrier — impossible here. They would also have fired
*before* the END. Therefore **the observed END NAK 7 is case E: `STORE_End()` returned 7 because
`s_upOn == 0`** — which is exactly "no object was ever opened for writing". **[SRC]**

This corrects the earlier provisional reading in the same direction, but it is now proven from the caller,
not assumed: `proto.c:696-700` passes the store's return code straight through as the NAK detail.

### 5.1 `s_upOn`: where it is set and cleared — [SRC]

| event | effect | line |
|---|---|---|
| `STORE_Begin` succeeds | `s_upOn = 1` | `store.c:344` |
| `STORE_Begin` other failure paths | `s_upOn = 0` | `store.c:318, :331, :340` |
| `STORE_Data` page program fails | `s_upOn = 0` | `store.c:378-379` |
| `STORE_End` length/CRC/final-page failure | `s_upOn = 0` | `store.c:404, :409, :415` |
| `STORE_End` success | `s_upOn = 0` (after the entry is built) | `store.c:428` |
| `STORE_Abort()` | `s_upOn = 0` | `store.c:450-454` |
| session expiry (main loop) | `STORE_Abort()` | `proto.c:240-245` |
| TARGET pre-emption | `STORE_Abort()` | `proto.c:965-974` |

### 5.2 Can BEGIN be acknowledged while the DATA never reaches storage? — **Yes, by construction.** [SRC]

* OP_BEGIN acks (`proto.c:471`) **before any DATA exists** and only records `s_pendOn/s_pendKind/s_pendLen/s_pendCrc`.
* `STORE_Begin()` is called **only from the first DATA frame** (`proto.c:510-525`).
* If **no DATA frame ever arrives**, nothing opens the object: `s_pendOn` stays 1, `s_upOn` stays 0, and the
  next thing that touches the store is `STORE_End()` → **rc 7 → NAK 7**, exactly what was observed.

So an acknowledged BEGIN proves only that the node parsed the BEGIN frame; it proves nothing about DATA.

### 5.3 What the DATA handler can reject before storage — [SRC]

Order inside `case OP_DATA` (`proto.c:474-555`): session gate (`:492-496`, NAK 10) → ownership (`:502-506`,
NAK 7) → `s_pendOn` → `STORE_Begin` (rc NAK) → `STORE_Busy` (`:551-555`, NAK 7) → sequence/gap gate
(`:569-580`). **Every one of those is before `STORE_Data`**; `STORE_Data` is only reached afterwards.

### 5.4 The recent FNT1 failure: proven vs unknown

**Proven [SRC + TEST]**

* The session was open and BEGIN was acknowledged (host log; and `[SES] pending=1 open=1` in the console
  capture).
* `seq` stayed 156 → **no `dir_commit` ever ran** → `STORE_End` never reached `dir_put`/`dir_commit`.
* The END NAK 7 is case E → `s_upOn == 0` at END time.
* Therefore **`STORE_Begin()` never succeeded** for that object: either it was never called (no DATA frame
  reached the handler) or it returned non-zero.

**Not proven — and this is the gap**

* **The first-cause code is on the wire and was not captured.** If `STORE_Begin` returned rc, that rc is
  sent as `ack(1, rc)` on the **first DATA frame** (`proto.c:547`). A returned 2 would appear as NAK 2,
  a page-program failure as NAK 6 (`store.c:378-379`), a full/erase failure as NAK 9 (`store.c:318-341`).
  The host's DATA monitor only inspects the *last* burst window and only for status 1 frames, so all of
  these were invisible. **This is a host-side evidence gap, not a firmware ambiguity.**
* Whether the DATA frames arrived at all is likewise unproven: the only console capture taken during a
  *successful* transfer showed `qfull=0 fovr=0 ldata=0 over=0` (`[DIAG] rx=… qfull=0 qmax=4 …`), but no
  capture exists for a failing single-object run with DATA frames visible (`[RX] id=0x2A0 … d=0x3`).
* **No NAND failure may be inferred.** Every NAND counter available (`nand … rb=0 st=0x60`,
  `[DIAG] fovr=0`, `cm=0`) is clean.

**Hypotheses, ranked (all [HYP], none proven)**

1. **The DATA frames never reached the node** (bridge loss — see §6). Consistent with: BEGIN and END are
   single frames separated by quiet gaps, while DATA is 271 frames in ~23 bursts of 12 with 4 ms gaps;
   the same bridge is known to drop the first frame after a quiet gap.
2. **`STORE_Begin` returned 9** (erase refusal / cannot fit). Consistent with the code path in
   `store.c:305-342`, but contradicted by a healthy NAND status and by the fact that much larger objects
   committed minutes earlier.
3. **`STORE_Begin` returned 2** — impossible here: `kind = 1` (`STORE_FONT`), `len = 1625`, both valid
   (`store.c:272-273`).

Resolving 1 vs 2 needs only the detail byte of the first DATA-frame NAK — see the instrumentation plan (§8).

## 6. The ESP32 dongle — separate findings (Phase 4)

**Source availability: the dongle firmware is NOT in this repository. [SRC]**

* A recursive scan for `*slcan*`, `*dongle*`, `*twai*`, `*can_dongle*` sources returns nothing.
* `work/v34/CAN_SESSION_FAILURE_AUDIT.md:317` says it explicitly: *"…to every CAN counter (dongle source is
  outside this tree)"*.
* `work/GRAPHIC_UPDATE_RATE_WINDOW_DESIGN.md:779` records `firmware/can_dongle_v2/main/*.{c,h}` → **no match**.

So **none of the behaviour below can be attributed to specific dongle source lines**. What exists is
behavioural evidence from this bench (plus `work/v34/CAN_UID_SESSION_500K_DIAGNOSIS.md:119`, which cites
`slcan.c:881` / `slcan_net_client` from an original vendor tree that is also absent here).

| observed behaviour | evidence | status |
|---|---|---|
| **drops the first frame after a quiet gap** | A/B on the UID halves: with LO,HI only HI arrived (`have=2` forever); with HI,LO only LO arrived (`have=1` forever) — the node's own console confirmed which half it saw | **[TEST]**, mechanism **[HYP]** |
| **stops answering under sustained load** | after 2 × 205 000 frames (two 1.2 MB backgrounds) `/api/can/status` reported `link:none` / "did not answer on 8090" while the GUI's socket was open | **[TEST]**, mechanism **[HYP]** |
| **stops accepting clients until power-cycled** | after several connect/abandon cycles: `connect ETIMEDOUT`, and the device disappeared from the ARP table; only a power cycle restored it | **[TEST]** |
| **single client, no idle timeout** | the GUI owns 8090; the V3.6 sender can only work through a "hold" lease because a second client hears nothing | **[TEST]** |
| abrupt close leaves a stale client | the GUI's own comment, `tools\icangui-web.ps1:3585-3592`: *"Its SLCAN task does not survive losing its client abruptly (a RST from a killed process)"* | **[SRC]**, of the GUI's recorded experience, not of dongle source |

**Load arithmetic [HYP]:** at 500 kbit/s an 8-byte frame is ≈ 0.25 ms of wire time; 12 frames per 4 ms window
is ≈ 75 % bus utilisation in bursts. A small ESP32 SLCAN bridge with a shallow queue and no flow control is
at the edge of its capability there — consistent with both the first-frame loss after a gap and the total
stall under 205 000-frame bursts, but **not proven** and not explained by anything in the STM32, whose
counters (`qfull=0`, `fovr=0`, `txnom=0`, `cm=0`, `rb=0 st=0x60`) are clean throughout.

**GUI vs uploader competition is settled by design, not by the bridge:** only the GUI server owns the SLCAN
socket; the sender asks it to release the link (`/api/can/close?hold=N`) and the GUI keeps `CanBusyUntil` set
so no polling route reopens it (`tools\icangui-web.ps1:3613-3626`, `:1483`). Two concurrent clients are no
longer possible — and when they *were*, the symptom was "the node did not answer", not a bridge fault. **[SRC]**

## 7. Minimal safe repair (Phase 5) — proposal only, nothing implemented

The requirement "a failed replacement must leave the previous graphics usable" is broken by **one**
mechanism: `STORE_Begin` destroys pages/entries *before* the new object is validated. The smallest change
that closes every case in your table makes allocation **non-destructive until commit**.

### R1 — never erase a block that still holds a live object (the core fix)

In `STORE_Begin`, before erasing (`store.c:337-342`), test the target range against the **live** entries and,
if it overlaps, *skip forward* to the next free run instead of dropping them:

```
proposed:  while (dir_overlaps(start, blocks*BLK) || start + blocks*BLK > DATA_LAST_PG) {
               start += BLK;                                   /* skip, do not drop */
               if (start + blocks*BLK > DATA_LAST_PG) {
                   start = DATA_FIRST_PG;
                   if (++lap > 1) return 9;                    /* genuinely full */
               }
           }
```

Only a second lap with no free run may fall back to `dir_drop_range`, and then the victim must not be the
object being replaced. With R1 the erase step is provably harmless: new data always lands where no live entry
points, so a failed transfer cannot have destroyed anything.

### R2 — the old object's pages stay leased until the new entry is committed

No new state is needed: `dir_put` replaces the entry only at the end (`store.c:430`), and until then the old
range is "live", so R1 skips it. Reclamation then happens exactly as today, when a *later* upload's
allocation reaches those pages.

### R3 — `s_needWrap` must not be a blind restart

`store.c:298-303` restarts at page 128 after one refused page program. Under R1 the restart must also respect
live ranges, or the same hazard returns.

### R4 — validate the directory against the media at load (defence in depth)

In `dir_load`, ignore entries with `pages == 0`, `startPage < DATA_FIRST_PG`, or
`startPage + pages > DATA_LAST_PG`, and clamp `nextPage` into `[DATA_FIRST_PG, DATA_LAST_PG]`. This converts
"recovery picked a directory pointing at lost data" into "that entry is ignored" (`store.c:110-143`).

### R5 — the 24-entry limit and replacement: no change needed

* `dir_put` replaces in place (`store.c:205-218`) → **replacing an existing `(kind, index)` does not consume a
  new slot**.
* A **failed or interrupted transfer consumes no capacity at all** — it never reaches `dir_put` (`store.c:430`
  is after validation).
* Capacity is therefore only about *distinct* `(kind,index)` pairs: your 22-object pack maps to at most 22
  entries (the 9 font objects collapse onto their slots), which fits in 24 — but with no margin. Adding a
  fifth design or a sixth font slot would need `ENT_MAX` raised (it is a memory cost of 20 B per entry in a
  `Directory` record that must fit one NAND page: 24 × 20 = 480 B, so 64 entries would still fit `2048` B).

**So: the GUI does not need to look up and clear anything before a replacement.** Replacing is automatic and
correct today; the defect is only in *when pages may be destroyed*.

**Cost:** R1 + R3 ≈ 20 lines local to `STORE_Begin`, R2 free, R4 ≈ 10 lines in `dir_load`. No new filesystem,
no format change, no wire-protocol change.

### 7.5 Failure-point table, evaluated against today's code and against R1

| failure point | required result | today (source-proven) | after R1-R4 |
|---|---|---|---|
| before BEGIN | old object active | **yes** — nothing touched | yes |
| after BEGIN, before DATA | old object active | **yes** — `s_pendOn=1` only | yes |
| during DATA | old object active | **yes** (forward alloc) / **no** after a wrap | yes |
| length mismatch (`rc 5`) | old object active | **yes** — no `dir_put` | yes |
| CRC mismatch (`rc 5`) | old object active | **yes** — no `dir_put` | yes |
| NAND write failure (`rc 6`) | old object active | **yes** — no commit; but `s_needWrap` arms a future wrap | yes |
| directory commit failure (`rc 6`) | old object active | **yes** — `s_slot` not advanced | yes |
| power loss during directory commit | old or fully committed new | **yes** — CRC + `seq` choose the survivor | yes |
| power loss after commit | new version loads | **yes** (after the reload) | yes |
| garbage collection | never erases the only valid version | **NO** — `store.c:326-342` erases and drops first | yes |

---

## 8. DIAG-only instrumentation proposal (Phase 6) — proposal only, not implemented

Goal: turn "NAK 7" into a named cause without changing any behaviour. Everything below is additive,
`#ifdef DIAG_TRACE`, and lives in RAM as counters printed on demand — no new RAM buffers, no new NAND writes.

### 8.1 Counters (RAM cost ≈ 60 B total, all `uint16_t`)

| counter | increment where |
|---|---|
| `d_data_rx` | `proto.c:474` OP_DATA entered |
| `d_data_rej_ses` | `proto.c:492-496` (session gate) |
| `d_data_rej_own` | `proto.c:502-506` (ownership) |
| `d_data_rej_nostore` | `proto.c:551-555` (`!STORE_Busy`) |
| `d_begin_rc[8]` | `proto.c:525` after `STORE_Begin`, bucketed by return code 0..7 |
| `d_data_rc[8]` | `store.c:386` return of `STORE_Data` |
| `d_end_rc[8]` | `store.c:448` return of `STORE_End` |
| `d_nand_e`, `d_nand_w`, `d_nand_r` | the three `!= NAND_OK` sites (`store.c:338, :376, :413`) |
| `d_dir_commit[5]` | `s_dbgCmCode` already holds 0..4 — reuse it, count each value |
| `d_ring_drop` | the `0x2A0` overflow branch in `ican.c` (already `s_qfull`) |

### 8.2 One new console line (extend `STORE_DbgPrint`, already called by `Q`)

```
Q: store d=… begin[0..7]=… data[0..7]=… end[0..7]=… nand(e/w/r)=… dir[0..4]=… needWrap=…
```

Rationale: the existing line already prints `cnt/cm/seq/next/lim/map/ready`; adding the buckets makes the
*first* failure visible, which is precisely the datum missing for the FNT1 case.

### 8.3 The three existing traces that must be enabled for a failing run

`DIAG_TRACE` already prints `[RX] id=… d=…`, `[DISP] … op=…`, `[Q] FULL` and `[TX] DROP` (`ican.c:26`,
`proto.c:1420`). A capture during a *failing* single-object upload with those unfiltered answers the open
question directly:

| observation | conclusion |
|---|---|
| `[RX] d=0x3` lines present | DATA reached the interrupt → the frame arrived |
| `[RX] d=0x3` absent | DATA never reached the node (bridge / RF / wiring) |
| `[Q] FULL - dropped id=2A0 b0=0x3` | received, lost in the software ring |
| `[DISP] … op=0x3` then nothing | reached the handler, rejected there (the NAK detail names the gate) |
| `[STORE] begin rc=9` | store refused the allocation (erase/full) |
| `begin rc=0` then `end rc=7` | impossible by construction — would indicate a code defect |

### 8.4 Host-side, no firmware change at all

The uploader should print the **first** NAK it sees for an object (detail byte included) instead of only the
last one in a burst window. That single line would have identified the FNT1 cause without touching the node:
`ack(1, rc)` from `STORE_Begin` arrives on the first DATA frame (`proto.c:547`).

## 9. Unresolved questions and evidence still needed

| # | question | status | evidence needed |
|---|---|---|---|
| 1 | Did the DATA frames of the failing FNT1 upload reach the node? | **open** | an unfiltered `DIAG_TRACE` console capture of one failing single-object upload (`[RX] d=0x3`) |
| 2 | What return code did `STORE_Begin` produce? | **open** | the detail byte of the first DATA-frame NAK, or the `begin[..]` buckets of §8.2 |
| 3 | Was the node's CAN cell really parked ("node alive, CAN dead") in the last sessions? | **proven for the 100 k period** (REC 121, no `[RX]`, no `can: recovered` line), **not proven** for the later single-object run | a console capture with `[DIAG] rx=…` during the failure |
| 4 | Does the dongle drop DATA in bursts, or only after a gap? | **not proven** | a dongle-side capture; the dongle source is not in this repo |
| 5 | Is the NAND in this board healthy at the pages used? | **no evidence of a fault** (`rb=0 st=0x60`, `fovr=0`, `cm=0`) | `R` (NAND scratch test) on request — explicitly **not** run in this phase |
| 6 | Does the store area hold a stale directory entry pointing at reused pages *right now*? | **unknown** — `cnt=0` at the last reading, so nothing is at risk at present | a `Q` report after any future upload |
| 7 | Would R1 alone satisfy all ten cases? | **design-level yes** (see §7.5) | implementation + a bench test that fails an upload on purpose and re-reads `cnt`/`idx` |
| 8 | Is `s_reloadPending` guaranteed to be consumed (activation on the glass)? | **not traced in this audit** | read `PROTO_TakeReload`/main-loop site (not examined here) |

**Evidence intentionally NOT collected in this phase:** no COM5 capture, no `Q`, no `Z`, no `R`, no CAN frame,
no upload, no APPLY, no flash. Phase 3's missing datum is therefore still missing — and it is the *only* thing
separating "the bridge lost the DATA" from "the store refused the object".

---

## 10. Verdict

* **Current safety verdict:** **NOT PROVEN — and in the garbage-collection path it is provably violated.**
  Forward allocation does keep the old object alive through every ordinary failure (BEGIN, DATA interruption,
  length/CRC mismatch, NAND write error, directory commit failure, power loss during commit). But
  `STORE_Begin` erases the target blocks **and** may drop live directory entries (`store.c:326-342`) before a
  single byte of the replacement is validated, so an upload that fails after a wrap can leave the node
  without the old object and without the new one.
* **Lookup mechanism:** **`(kind, index)` only** — `dir_find` (`store.c:194-203`); no names, no fixed
  addresses; all reads (`font.c`, `layout.c`, `store.c`) resolve through `STORE_ObjLen/ObjRead/ObjToLCD`.
* **Activation point:** `dir_commit()` success inside `STORE_End` (`store.c:433`), then the reload flag
  (`proto.c:707`); on the glass only when the cached copy is reloaded.
* **Rollback behaviour:** a failed transfer leaves the old entry untouched **in the forward case** (no
  `dir_put`, no commit); after power loss the directory with the higher `seq` wins (`store.c:138`). In the
  wrap case the old entry may already be gone, in both copies.
* **NAK 7:** `STORE_End()` return code 7 (`store.c:400-401`) passed through by `proto.c:696-700` = **no
  object was open for writing (`s_upOn == 0`)**. The ownership NAK 7 sites cannot produce it for a CAN→CAN
  transfer (`proto.c:223-226`).
* **FNT1 failure:** proven = session open, BEGIN acked, no `dir_commit` (seq unchanged), `s_upOn == 0` at END.
  Not proven = whether DATA ever arrived, and what `STORE_Begin` returned.
* **Dongle:** its failure modes are **not** explained by source in this repository (source absent). Its
  behaviour is separately established by test (first-frame loss, stall under sustained load, no client
  recovery) and is **not** caused by the STM32, whose counters stay clean.
* **Recommended repair:** R1 (skip live ranges instead of dropping them, `store.c:326-342`) + R3 (make
  `s_needWrap` respect live ranges) + R4 (validate entries against the data window at load). ≈30 lines, no
  format change, no protocol change; R5 confirms replacing never costs a directory slot and failed uploads
  cost none.
* **Next authorized action (nothing run yet):** with your approval, either
  1. implement §8's DIAG counters + one console line and capture **one** failing single-object upload — this
     closes question 1 and 2 without any behaviour change; or
  2. implement R1+R3+R4 and run the failure-injection test (kill the transfer mid-DATA, then read `Q` and
     confirm `cnt` and the old entry are unchanged).

  Neither touches the wire protocol, and both are testable without a full pack.

---

*Prepared as a strictly read-only audit. No firmware was flashed or modified, no CAN frame was transmitted, no
serial port was opened, no object was uploaded, no `Z`/APPLY was issued and no NAND write was performed.
Production sources are untouched: `store.c`/`store.h` 2026-11-25, `proto.c` 2026-12-02, `nand.h` 2026-11-09.*









