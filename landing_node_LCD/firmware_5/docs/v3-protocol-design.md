# V3.0 protocol design — identity, targeting, and firmware update

Status: **Stages 1–3 implemented in `firmware_2/` as V3.1** (vision at the time of writing was "design only";
the parts that changed since are marked and cross-referenced). Every opcode below is additive: none collides
with the V2 set (`0x01`–`0x0A` on `0x2A0`), which V3.1 keeps unchanged. Stage 5/6 (NAND staging writer,
bootloader programming) are **not** implemented and remain gated on the bootloader NAND self-test.

## 1. Identity: the UID is who the board is

| | |
|---|---|
| source | STM32F103 medium-density UID, `0x1FFFF7E8`, 96 bits, read-only ROM (`uid.c`) |
| never written | not to flash, not to NAND, no copy to "make it ours" |
| full UID | what the host stores and compares; 12 bytes, printed as 24 hex characters |
| 32-bit tag | `UID_Word(0)`, for framing only — **never** the identity |
| collision rule | if two nodes answer with the same tag, the host must fetch both full UIDs before acting; a tag is a hint, a UID is a decision |

`floor_base` remains the *installed position* and the runtime address (`0x040+floor`). A board swap produces a
new UID on the same floor — by design.

## 2. Discovery (host‑seeded rounds) — revised in V3.1

```
host -> 0x7E0  d0='I' 0x49, d1=0x00, d2..d3 = seed, d4 = round, d5 = mask lo, d6 = flags, d7 = mask hi
node -> 0x7E0  d0='I', d1=0x81, d2..d7 = uid[0..5]
node -> 0x7E0  d0='I', d1=0x82, d2..d5 = uid[6..9], d6 = floor, d7 = flags   (floor 0 = unprovisioned)
```

Two answer frames per board, so every board can be enumerated. `slot = disc_slot(uid[0..2], seed, round) & 15`
with 40 ms per slot (640 ms per round); the delay is scheduled from the main loop and never slept in the RX
path. All three UID words are mixed, so a shared 32-bit tag cannot pin two boards together; the round is an
input, so a collision costs one round instead of every round; the host may mask the slots of the UIDs it
already has and re-rolls the seed each round.

The V3.0 draft used `slot = 8 + (tag & 7)` — which overlapped the floors 8..15 it was meant to avoid — and
tested only `d0` on a request, so an answer re-armed every node on the bus. Both are fixed. Framing, the
measured convergence (20 boards in 4.2 rounds, and 0/300 sweeps under the old rule) and the mask experiment
are in `docs/stage3-discovery-and-generation.md` §1.

Existing behaviour preserved: `d0=0, d2 bit0=1, d3=floor` ("who is alive") and the `'N'` answer are untouched,
so the doctor and every older tool keep working. A request with `d2..d7` all zero is the V3.0 form and is
still answered.

## 3. Targeted session (one node accepts, everyone else ignores)

A 96-bit UID does not fit in a CAN frame, and putting it in every DATA frame would cost bus time that the
transfer cannot spare. So targeting is done **once per session**, and the rest of the transfer keeps the
existing frames:

```
host -> 0x2A0  d0=0x0B  TARGET  d1..d4 = uid tag (low 32 bits), d5 = session id 1..127 | op<<7,
                                d6..d7 = generation 16-bit (LE)
```

Rules:

1. Only a node whose **tag matches** makes the (cheap) first cut.
2. It then verifies the **full UID**: if the host has not yet supplied it in this session, the node answers
   `d0=0x8B, d1=1` = "tag hit, send my full UID". The host echoes the 12 bytes in two frames; the node compares
   with `UID_Matches()` and only then enters the session. This keeps the common case (a tag that is unique on
   the bus) at two frames, and makes a tag collision cost four more instead of causing a wrong write.
   A 96-bit mismatch answers `d1=2` and **drops** the session.
3. In-session commands that have a spare byte carry the session id in it: `END` d6, `ABORT` d1, `APPLY` d7,
   and the UID halves in d7. A frame naming a different id is refused (NAK 11); `0` means "not supplied" and
   is accepted, so an older sender is stopped earlier — at `BEGIN`, with NAK 10.
4. A session expires after 5 s without a valid frame, or immediately on `ABORT` (`0x07`), which V3.0 keeps.
5. `BEGIN`/`BEGIN2` on a node with **no** session are refused with **NAK 10** — the "no broadcast upload"
   rule. A node *with* a session accepts them; that is the "prevent accidental acceptance by every node"
   requirement.
6. The **generation** must be newer than the last accepted one, compared modularly (window 1..32 767, the
   ambiguous half-window refused, wraparound accepted) and **persisted in the settings page**, so a reboot
   cannot reopen an old transaction. See `gen.h` and §2 of `docs/stage3-discovery-and-generation.md`.
7. A session can only be opened on the **programming link**: a TARGET arriving over the bus at 100 kbit/s is
   refused with `d1=4` (wrong network).

Session state costs ~16 bytes of RAM: session id, generation, tag, full UID (only while verifying), op,
deadline.

## 4. Firmware update over CAN — the decision this project has to take

Constraints that make this hard, all measured (see `phase1-audit.md`):

- app region is 55 KB, the current image is 45 008 B, so **11 KB free** — there is **no second bank**;
- the application is *executing from the region that must be erased*;
- power can be lost at any instant.

### Option A — stage in NAND, bootloader programs (RECOMMENDED)

```
1. host targets one UID, op=2 (firmware)                        [§3]
2. app receives the image into a NAND area reserved for it      (never the graphics area)
3. app validates: header, target id, length, CRC32              (it can refuse before touching flash)
4. app sets CFG_FLAG_UPDATE in the config page and resets
5. bootloader sees the flag, reads the image from NAND,
   erases + programs the app region page by page, verifies by re-reading, then clears the flag
6. boot jumps only if the image still validates; otherwise it stays in the bootloader
   and accepts a UART image (existing route)
```

Why this is the safe one: the image exists **twice** (NAND + flash) and NAND survives a power cut, so the
programming step is repeatable — the bootloader simply repeats it on the next boot if it was interrupted.
`STORE_Wipe()` semantics are untouched because the OTA image lives in a reserved range that `store.c` never
allocates (currently `next=2627` of 32768 pages used, so reserving the top ~64 pages for OTA costs nothing).

Cost: the bootloader needs a minimal NAND reader (8080 bus + page read ≈ 1–1.5 KB of its 6.4 KB headroom) and
the application needs an upload path that writes to that reserved area instead of the graphics store.

### Option B — program flash directly from the application (in place)

The app erases and programs its own region, running the flash routines **from RAM**, with interrupts masked for
the duration of a page erase (~20–40 ms; the panel and the iCan bus stall during it).

Cost: no bootloader change. But the old application is destroyed page by page, so a power cut leaves **nothing
executable** and the node must be recovered over UART. It also blocks the live iCan bus for tens of
milliseconds per page, which is exactly what must not happen in a running lift.

**Recommendation: Option A.** It costs ~1.5 KB of bootloader flash we have, and it converts "bricked node" into
"node retries on next boot". Option B is only acceptable on a bench and must be documented as such.

### Image header (both options, same format)

```
off  size  field
0    4     magic 'LNF2'
4    2     format version (1)
6    2     header length (32)
8    4     image length (bytes, excluding this header)
12   4     crc32 over the image bytes
16   4     firmware version (major<<16 | minor)
20   2     target: MCU id 0x0410 (STM32F103 medium density)
22   2     hardware id (board revision, 0 = any)
24   4     app start address (0x08002000)
28   4     reserved / build id
```

The bootloader must reject on **any** of: magic, format, length > `APP_MAX_SIZE` (55 KB), length 0, CRC,
target MCU, app start ≠ `APP_BASE`, vector table (SP in SRAM, reset vector inside `APP_BASE..APP_END`). A CRC
match alone is not validity.

## 5. Proposed message table (all additive)

| id | dir | frame | meaning |
|---|---|---|---|
| `0x7E0` | host→node | `d0='I', d1=0/1` | identity request, part 0 / part 1 |
| `0x7E0` | node→host | `d0='I', d1=part, …` | identity answer (uid halves, floor, flags) — slotted |
| `0x2A0` | host→node | `d0=0x0B` TARGET | open a targeted session (tag + session id + op) |
| `0x2A1` | node→host | `d0=0x8B` | session answer: `d1=1` want full UID, `d1=0` accepted, `d1=2` rejected |
| `0x2A0` | host→node | `d0=0x0C` UID_ID | session + 4 UID bytes in `d1..d4` (two frames: 0x0C, 0x0D) |
| `0x2A0` | host→node | `d0=0x0E` FW_BEGIN | firmware session: header fields, `d7`=session |
| `0x2A0` | host→node | `d0=0x0F` FW_DATA | 6 image bytes in `d1..d6`, `d7`=session (same pacing/gap rules as graphics) |
| `0x2A0` | host→node | `d0=0x10` FW_END | CRC32, then verify-and-prepare-for-boot |
| `0x2A1` | node→host | `d0=0x90..` | firmware answers: accepted offset, validation result, error code |
| `0x2A0` | host→node | `d0=0x11` FLOOR_SET | assign floor to the targeted UID, answer echoes the stored value |

Firmware DATA reuses the V2.56 recovery model exactly (`OP_PROGRESS` + the gap gate), because a firmware image
has the same "one lost frame ruins everything" problem as a 1.2 MB background — and it is 45 KB, i.e. 7 500
frames, so it will lose frames.

## 6. Open questions for the project (blocking Phase 2/4)

1. **OTA staging**: Option A (NAND staging + bootloader programs, recommended) or Option B (in-place from the
   app, bench only)? This decides how big the bootloader becomes and whether a failed update is recoverable
   without a cable.
2. **Session granularity**: one session per node per operation (recommended, simplest) or a persistent session
   that survives several operations until explicitly closed?
3. **Reserved NAND range**: how many pages for the OTA image? 64 pages = 128 KB covers 55 KB several times
   over; needs agreement before `store.c` gains a "never allocate here" boundary.
4. **Answer slots**: 40 ms per slot is inherited from the existing proposal; with 20 nodes the worst case is
   20 × 40 ms = 800 ms per discovery sweep. Acceptable, or should the host sweep in windows of 8?
5. **Host side**: extend `/candoctor` plus a per-node panel in the existing GUI server, or a separate tool? The
   milestone says extend where practical; the existing server already owns the dongle socket, so extending it
   avoids a second client on port 8090.
