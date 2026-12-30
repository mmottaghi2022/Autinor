# Stage 2 & 3 — UID display, discovery, targeting, sessions (+ the reserved-block audit)

## 1. Reserved-block audit — the FAT volume question

You were right to ask. "Above the graphics region" is not a proof, so every allocator was read line by line.

### Does the FAT volume reach block 1023? No.

`disk.c` (verified, not inferred):

| what | expression | blocks |
|---|---|---|
| volume start | `DISK_FIRST_BLOCK` (`disk.h:53`) | **512** |
| 32 superblocks | `s_map[i] = DISK_FIRST_BLOCK + i`, `i < DISK_SUPERBLOCKS` (= 128 clusters × 64 sectors / 256) | 512 … 543 |
| relocation pool | `DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + s_spareUsed`, `s_spareUsed < SPARE_BLOCKS` (32) | 544 … 575 |
| metadata A/B | `META_A = DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + 32`, `META_B = META_A + 1` | 576 … 577 |

**Volume capacity**: 128 clusters × 32 KiB = **4 MiB**, i.e. 32 × 128 KiB superblocks described by a 4 MiB FAT12
BPB. That is the whole partition. The highest block the module can ever touch is **577**.

### Every owner, and the guarantee

| owner | blocks | pages |
|---|---|---|
| store directory A/B | 0 … 1 | 0 … 127 |
| graphics objects (`DATA_LAST_PG`) | 2 … 511 | 128 … 32 767 |
| FAT volume + spare + metadata | 512 … 577 | 32 768 … 36 991 |
| NAND scratch self-test (console `R`) | 900 | 57 600 … 57 663 |
| unused | 578 … 1022 | — |
| **OTA staged image** | **1023** | **65 472 … 65 535** |

Now enforced **by the compiler**, not by a comment: `app/ota_layout_guard.c` refuses to build if

- `DISK_LAST_BLOCK >= OTA_AREA_BLOCK` (the FAT volume could reach the reservation),
- the object store's `DATA_LAST_PG` could reach it,
- the self-test block is inside it,
- the reservation is not exactly one erase block, or not on a block boundary,
- the block does not exist on the part, or cannot hold a 55 KB image plus its header page.

`disk.h` gained `DISK_SPARE_BLOCKS` and `DISK_LAST_BLOCK` so the guard has one source to read, and `disk.c` now
uses `DISK_SPARE_BLOCKS` instead of its own literal 32.

### Device identity — corrected: it is the W29N01HV

`NAND_ReadID()` returns `0x9500F1EF` because it packs the four ID bytes LSB first, so the sequence on the wire is
**EF F1 00 95**:

- `0xEF` = JEDEC manufacturer **Winbond**
- `0xF1` = **W29N01H** device code

→ **W29N01HV, 1 Gbit = 128 MB, 1024 blocks, 65 536 pages**, page 2048 + 64 spare. That agrees with your physical
marking and with `disk.h`'s "128 MB chip" note. My earlier draft said S34ML02G / 256 MB / 2048 blocks — it came
from a **comment** in `nand.h`, exactly the kind of claim the milestone warns about. Corrected in
`shared/ota_map.h` and in the Stage-1 document.

Consequence: block 1023 is the **last block of the part**, a common place for a factory bad-block marker — hence
the mandatory bad-block check before staging, and honest reporting (not silent relocation) if it is bad.

## 2. Stage 2 — UID on the service page

`app/menu.c`: page 7, caption **NODE ID**, read-only (`PAGE_MAX` 7 → 8 pages, wrap unchanged). The 96 bits are
drawn as **three lines of eight hex characters** (8 × 24 px = 192 px, fits the 480 px portrait mount), read in
the same order as the console line `id: uid=AABBCCDDEEFF001122334455`. K2 does nothing on that page; long K1
still exits the menu. The console output from V3.0 is unchanged.

## 3. Stage 3 — discovery, targeting, sessions

### Discovery (broadcast, slotted, non-blocking)

**Revised in V3.1** — see `stage3-discovery-and-generation.md` §1 for the framing, the measurements and the
two defects that this section described as working:

```
host -> 0x7E0   d0='I' 0x49, d1=0x00, d2..d3 seed, d4 round, d5+d7 mask, d6 flags
node -> 0x7E0   d0='I', d1=0x81, d2..d7 = uid[0..5]
node -> 0x7E0   d0='I', d1=0x82, d2..d5 = uid[6..9], d6 = floor, d7 = flags(1 ready, 2 pictures)
```

The slot is `disc_slot(uid[0..2], seed, round) & 15` — UID-derived and re-hashed every round — with the
40 ms slot kept. The V3.0 text here said `slot = floor` (provisioned) or `8 + (tag & 7)` (blank); that
overlapped floors 8..15, could not fit 20 blank boards, and pinned two boards with a shared tag together for
ever. Answers are now distinguishable from requests (`d1`), which V3.0 was not: every answer re-armed every
board.

### Session (temporary, per node, per operation)

```
0x2A0 d0=0x0B TARGET   d1..d4 = uid tag, d5 = sid 1..127 | op<<7, d6..d7 = generation (16-bit LE)
0x2A1 status 0x8B      detail 0 accepted · 1 send the uid halves · 2 uid mismatch · 3 stale generation
                              4 wrong network (100k field bus) · 5 bad session id
0x2A0 d0=0x0C UID_LO   d1..d6 = uid[0..5],  d7 = session id
0x2A0 d0=0x0D UID_HI   d1..d6 = uid[6..11], d7 = session id   -> opens ONLY if the full 96 bits match
0x2A0 d0=0x04 END      d1..d4 = CRC-32, d5 = 1, d6 = session id
0x2A0 d0=0x07 ABORT    d1 = session id
0x2A0 d0=0x05 APPLY    d1 = cmd, d2 = arg, d7 = session id
```

Rules implemented:

- **A node whose tag does not match answers nothing at all** — silence, no state change, so two nodes can never
  collide on an answer.
- The **full 96-bit UID must match** (`UID_Matches`) before a session opens; a tag alone never selects a board.
  A mismatch now drops the session instead of leaving half-state alive.
- **Generation**: 16 bits, modular compare (`gen.h`: window 1..32767, the ambiguous 32768 refused, wraparound
  accepted) and **persisted in the settings page**, so a reboot cannot reopen an old transaction. This replaces
  the 8-bit RAM-only window this report originally described as sufficient — it was not: after a power cut any
  non-zero generation looked newer.
- **Timeout**: 5 s without a valid in-session frame; each accepted DATA frame refreshes it.
- `BEGIN`/`BEGIN2` are refused with **NAK 10** unless the session is alive — the "no broadcast upload" rule. A
  V2.56 host that starts a transfer without targeting now gets NAK 10; that break is deliberate and it is the
  defect the milestone names. V2.56 nodes are untouched (`firmware/` unchanged).
- **Sessions only open on the programming link**: a TARGET arriving over the bus at 100 kbit/s is refused with
  detail 4.
- The six-byte DATA payload, the sequence numbering, the bounded windows, `PROGRESS` and the V2.56 gap gate are
  **unchanged** — targeting is decided before the stream starts, so no byte of the stream was spent on it.

### Test tool

`tools/lcd-can-ident.js` (new): `--deselect` proves a broadcast BEGIN is refused; `--session --tag` walks tag →
UID halves → open; `--session --expire` proves the timeout. It parses clean; results need the bench.

## 4. Build result (500 kbit/s bench — the dedicated programming network)

```
app build (500k) exit = 0
FLASH: 46 184 B / 55 KB (82.00 %)      RAM: 17 416 B / 20 KB (85.04 %)
merged: 54 376 B  PC=0x08000559  bench500=True  flashable=True
firmware_2\uploads\FLASH-ME-v3.0-bench-500k-full.bin
```

Delta against V3.0 Stage 1: **+1 176 B flash, +24 B RAM** for the NODE ID page, discovery, sessions and the
layout guard. Free: 10 136 B flash, 3 064 B RAM.

Two defects were caught by building rather than by reading: a C-style `/* */` comment in a PowerShell build
script (PowerShell has no such comments), and a `(uint32_t)` cast inside an `#if` in the layout guard (the
compiler reported it against `disk.h`, not against the guard — worth remembering).

## 5. Test status — verified vs pending

| test | status |
|---|---|
| reservation cannot collide with any allocator | **verified by the compiler** — the build only succeeds because the bounds hold |
| UID display formatting (3 × 8 hex) | code path verified; **panel check pending hardware** |
| discovery, slots, full-UID session, NAK 10, expiry | **pending hardware** (tool ready; node must run **V3.1**) |
| graphics transfer still byte-identical | DATA path unchanged (source identical to V2.56 except the session hook) |
| physical bad-block state of block 1023 | **pending** the Stage-1 bootloader self-test line |

**Superseded in V3.1.** The discovery slot rule and the 8-bit generation described in §3 above were changed
after review: seeded rounds, UID+seed+round slots, a 16-bit persisted generation, and session ids in the
spare byte of END/ABORT/APPLY. `stage3-discovery-and-generation.md` is the current record — including which
of these are verified (simulation, compiler, boot-time self test) and which are still **hardware-pending**
(anything that needs a board: replay, stale END, expiry, the SES_NET refusal, the NODE ID page). The build
figures in §4 are also superseded: V3.1 links at 47 140 B flash / 17 432 B RAM (bench 500 kbit/s).
