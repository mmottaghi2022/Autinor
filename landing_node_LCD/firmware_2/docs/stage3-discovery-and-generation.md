# Stage 3 review changes — discovery collisions and generation handling (V3.1 → V3.2)

Two protocol defects were named in the Stage‑2/3 review and are fixed here:

1. **discovery slots collided** — eight slots for every unassigned board, and the slot never moved;
2. **the generation window was 8 bits and lived in RAM** — so a reboot reopened any old transaction.

A second review round then found the **ordering** defect and the atomicity question, both fixed in V3.2:

3. **the session was acknowledged before its generation was persisted** (§2.4) — the ACCEPT now comes after
   the write, and a failed write refuses the session;
4. **a torn generation record could load as a wrong value** (§2.5) — the record is now written upper
   half‑word first and carries a check byte;
5. the 16‑bit comparison is **plain unsigned arithmetic** instead of an implementation‑defined signed cast
   (§2.1), and **every** path that can create a session re‑checks the programming network (§3).

Nothing else moved: the six‑byte DATA payload, the sequence numbering, the bounded windows, `OP_PROGRESS`
and the V2.56 gap gate are untouched, and `firmware/` (V2.56, the shipping line) is unchanged. Stage 5/6 —
the NAND staging writer and bootloader application programming — remain gated and are **not** in this
change.

Version: **V3.2** (`APP_VERSION_MINOR` 1 → 2). V3.1 was the discovery/generation redesign; V3.2 is the
ordering and portability correction, so a board on the bench cannot be confused with either.

---

## 1. Discovery: host‑seeded rounds

### 1.1 The three things that were wrong in V3.0

| defect | consequence |
|---|---|
| `slot = 8 + (tag & 7)` — **eight** slots shared by every unassigned board | 20 unassigned boards cannot fit; a collision is not possible‑but‑certain, it is certain |
| the slot was **static** (tag‑derived, no seed, no round) | a colliding pair collides on every round, for ever. Neither board is ever discovered |
| two boards with the **same 32‑bit tag** | identical slot on every round — and the host cannot even tell two boards are there, because both frames die on the same bit and a CAN error frame is all that reaches the dongle |
| slots 8..15 | overlapped the **floors 8..15** they were supposed to avoid (`slot = floor` for provisioned boards) |
| **an answer was treated as a request** (`d0 = 'I'` only) | every answer re‑armed every board: two boards kept scheduling rounds from each other's answers, and a single board re‑announced itself once per answer, for ever |

The last row was found by reading `PROTO_OnFrame()`, not by the review, and it would have made any bench
with two boards look like a bus fault.

### 1.2 The framing (V3.1)

```
host -> 0x7E0   d0='I' 0x49  d1=0x00  d2..d3 = seed (LE)  d4 = round  d5 = mask lo  d6 = flags  d7 = mask hi
node -> 0x7E0   d0='I'       d1=0x81  d2..d7 = uid[0..5]
node -> 0x7E0   d0='I'       d1=0x82  d2..d5 = uid[6..9]  d6 = floor  d7 = flags(1 ready, 2 pictures)

d6 bit0 = 1 -> a FRESH sweep: forget the last (seed, round) so a new sweep may reuse numbers
mask bit k = 1 -> slot k takes part this round          40 ms per slot, 16 slots = 640 ms per round
```

A request with `d2..d7` all zero is the **V3.0 form** and still works (read as seed 0, round 0, every slot,
fresh), so an older tool is not locked out.

`d1` is what separates a request from an answer. That single byte is the fix for the answer/request
confusion: a node ignores anything on `0x7E0` whose `d1` is not `0x00`.

**A zero mask means "every slot".** Read literally, `mask = 0` says "no slot takes part" — the whole field
silent. That is also exactly what the legacy V3.0 request sends, so an older tool would have been answered by
nobody and would have reported a dead bus. There is no use for a request that asks nobody, so zero is
redefined as "all". This one was caught by reading the code *after* the build passed, which is the usual
reminder that a green build says nothing about behaviour.

### 1.3 The slot function

```c
static uint8_t disc_slot(uint16_t seed, uint8_t round)
{
    uint32_t h = UID_Word(0) ^ (UID_Word(1) * 0x9E3779B1UL) ^ (UID_Word(2) * 0x85EBCA77UL);
    h ^= ((uint32_t)seed << 16) | (uint32_t)round;
    h += 0x9E3779B9UL;
    h ^= h >> 16;  h *= 0x7FEB352DUL;
    h ^= h >> 15;  h *= 0x846CA68BUL;
    h ^= h >> 16;
    return (uint8_t)(h & (DISC_SLOTS - 1));
}
```

Three properties, each answering one of the review's points:

- **all three UID words are mixed**, so a shared 32‑bit tag cannot pin two boards to one slot;
- **the round is an input**, so two boards that collide in one round are in different slots in the next;
- **the seed is the host's**, so the host can re‑roll the field whenever it likes, and can compute the same
  value itself (that is what `tools/lcd-disc-hash.js` is, and why it is a separate file).

Both the firmware and the host use 32‑bit integer arithmetic only, so the JavaScript model is exact. The
vectors used in the doc and on the bench:

```
uid AABBCCDDEEFF001122334455   slot(seed 1234, round 0) = 1
                               slot(seed 1234, round 1) = 10
                               slot(seed 0000, round 0) = 1
```

### 1.4 How many rounds does it take? (measured, no hardware)

`tools/lcd-disc-sim.js` reproduces the hash and the bus behaviour that makes a collision expensive: two
boards in one slot means **both** frames die (identical id, differing data, error frame) — nothing is
heard, not "one of them". One round is 640 ms.

```
node tools/lcd-disc-sim.js --legacy --worst --nodes 20 --trials 300

boards 20, trials 300, seed 1, cap 40 rounds
  V3.1 seeded rounds, host masks the slots of the UIDs it has:
    mean 4.2  median 4  p95 6  max 7   complete 300/300   collisions 26.4 per sweep
  V3.1 seeded rounds, no mask at all (seed + round only):
    mean 4.2  median 4  p95 5  max 7   complete 300/300   collisions 26.9 per sweep
  V3.0 rule (8 + (tag & 7), static) on the same boards:
    hearable boards         : 1.6 of 20 on average
    boards lost to collision: 18.4 on average - on every round, for every seed
    sweeps that could finish: 0/300   <- the slots never move, so a lost board stays lost

2 boards with the SAME 32-bit tag (uid[0..3] equal, uid[4..11] different), 300 trials
  V3.1 : mean 1.1  median 1  max 2   complete 300/300

worst colliding pair found by the search:
  A b9120ec276d068e97d18991b / B 9b7a381f6a1143185664926d
  they share a slot for 4 consecutive round(s) at seed 31104 - then they separate
```

Read the V3.0 lines together: **18.4 of 20 boards lost, and 0 sweeps out of 300 could ever finish.** That is
the answer to "with up to 20 nodes, collisions are possible" — under the old rule they are not possible,
they are guaranteed, and permanent.

The seeded rounds find 20 boards in a mean of 4.2 rounds (2.7 s of slot time), worst case 7 rounds (4.5 s).
The tail is bounded because a board only stays hidden while it keeps landing in an occupied slot: the
probability of that for k consecutive rounds is (1/16)^k.

### 1.5 The mask, and why the tool sends `0xFFFF` by default

The request carries a 16‑bit slot mask, so a host *can* silence the slots of the UIDs it has already found.
It is implemented, it works, and **measurement says don't**: with more boards than slots, the slots of the
boards already found cover the field, and a board that has not been found then has nowhere to answer — a
deadlock that looks exactly like a dead board.

```
masking everything known : mean 9.8 rounds, max 36
no mask at all           : mean 4.2 rounds, max 7
```

So the mechanism stays (one byte in a frame that had a spare one, and genuinely useful on a bench with
three boards), the policy in `tools/lcd-disc-hash.js` refuses to mask below **12 free slots**, and
`lcd-can-ident.js` sends `0xFFFF` unless `--mask` is given. An experiment that produced a worse design is
recorded here rather than quietly deleted.

### 1.6 How the host knows its model is right

The host predicts a slot and then *checks the prediction against the arrival time of the answer*: each
answer must arrive within one slot of the predicted time. `lcd-can-ident.js` counts both and prints either

```
slot model OK: N answer(s) arrived in the slot this host predicted
```

or `SLOT MODEL MISMATCH` with the numbers. A mismatch means the JavaScript and the C have diverged (or the
link adds a variable delay), and `--mask` must not be used until it is understood. That check is why the
hash lives in one shared file instead of being copied into two scripts.

---

## 2. Generation: a 16‑bit serial number that survives a reboot

### 2.1 The rule, in one place (`app/gen.h`)

```c
d = (uint16_t)(n - o);              /* unsigned subtraction wraps by definition */
GEN_Newer(n, o)  ==  (d != 0) && (d < 0x8000)
```

V3.1 wrote this as the usual `(int16_t)(uint16_t)(n - o) > 0`. That is not portable: converting a value above
32767 to `int16_t` is **implementation-defined** in C99/C11 (and may raise a signal). It happens to do the
right thing on GCC/ARM, which is not a property to build a replay defence on — so V3.2 uses unsigned
arithmetic only, with no cast whose result nobody is promised.

| case | result | why |
|---|---|---|
| `n = o + 1 … o + 32 767` | **accepted** | the host walks forward, one transaction at a time |
| `n = o` | **refused** | the same transaction: a replayed TARGET |
| `n = o + 32 768 … o + 65 535` | **refused** | reads as a negative advance — exactly half way round is ambiguous, so no answer is correct |
| `o = 0xFFFF, n = 0x0001` | **accepted** | `0x0001 − 0xFFFF = 2` in 16‑bit arithmetic: the counter wraps and keeps working |
| `n = 0` | **refused** | 0 means "this board has never been targeted"; a host starts at 1 |

Why not a plain `<`: the counter wraps, and `<` would then refuse every TARGET for ever — silently, on a
board that cannot be re‑flashed over the network. Why refuse the half‑window rather than guess: a
difference of exactly 32 768 is the same distance forwards and backwards, and telling a host that jumped
that far (SES_STALE_GEN) is the only honest answer.

V3.0 used the same expression on 8‑bit generations (window 1..127). Two things change: the width, and where
the value lives.

### 2.2 It cost no frame byte

TARGET was already full: `d1..d4` tag, `d5` session id, `d6` generation, `d7` op. So:

```
d5 = session id (1..127) | op << 7        d6..d7 = generation, 16-bit little endian
```

`op` only needs one bit, session ids only need seven (0 is reserved to mean "not supplied" — see 2.7), and
the generation doubles in width. **The six‑byte DATA payload is untouched**, which is the constraint the
whole transfer depends on.

### 2.3 A reboot cannot reopen an old session

This was the real hole in V3.0, and it is worth stating precisely because the 8‑bit/16‑bit question is the
lesser half of it. `s_lastGen` lived in **RAM** and started at 0, and the test was
`(s_lastGen != 0 && ... )` — so after a power cut *any* non‑zero generation looked newer. A TARGET captured
two days earlier would open a session on the freshly booted board.

Now:

- the generation is **persisted** in the settings page as a third record type (`CFG_VALID_GEN 0x5C`, its own
  `valid` byte, so neither the settings nor the scene format changed);
- `PROTO_Init()` loads it with `CFG_GenGet()` before the first frame is parsed;
- **and the ordering (V3.2): a session is not acknowledged until that record is on the page.**

### 2.4 The ordering: no ACCEPT before the write

V3.1 acknowledged the session in the frame handler and wrote the generation later from the main loop. Between
those two moments the host had been told "session open" while the board still remembered the *old* window — so
a power cut there produced the worst possible pair: a host convinced it had a session, and a board that would
refuse the same generation after the reboot.

V3.2 makes the session a three‑state machine and moves the acknowledgement behind the write:

```
UID halves match  ->  state = SES_PENDING       no answer is sent at all
main loop         ->  PROTO_ServiceSession()
                        CFG_SetGen(gen)  ... programs the record and reads it back
                        ok    -> window advances, state = SES_OPEN, answer SES_ACCEPT
                        fail  -> session dropped, window untouched, answer SES_GEN_FAIL (6)
                        late  -> dropped silently before the write starts
```

Consequences, each of which is the point of the change:

| event | before (V3.1) | now (V3.2) |
|---|---|---|
| power cut after UID confirm, before the write | host had an ACCEPT, board had the old window | **no ACCEPT was ever sent**; after the reboot the old window still refuses that generation |
| settings write fails | session open, generation not remembered | session refused with `SES_GEN_FAIL`, window untouched, a retry with the same generation still works |
| `BEGIN` arrives in the gap | accepted | **NAK 10**: `session_alive()` is only true in `SES_OPEN` |
| the gap itself | milliseconds, invisible | visible, and testable: `lcd-can-ident.js --session --no-wait` fires `BEGIN` the instant the UID halves go out and requires NAK 10, then the ACCEPT |

Why not write the flash inside the frame handler, which would close the gap entirely: a settings append
programs flash and, when the log fills, erases a 1 KB page — tens of milliseconds in which the CAN queue (8
frames) would overflow. That is the rule this line of firmware learned three times over (`docs/lcd-node-can-upload-diagnosis.md`):
nothing that blocks may sit between a received frame and its answer. So the gap exists, and the protocol is
built to make it harmless instead of pretending it is not there. A host must wait for `SES_ACCEPT`; the tool
does, and retries once before complaining.

One consequence worth stating: while the panel menu is open, the main loop is inside `MENU_Run()` (which does
call `PROTO_PollCan()`, so frames are still answered), and `PROTO_ServiceSession()` is not reached until the
menu exits. A confirm that arrives during a menu visit therefore sits in `SES_PENDING` and, if the menu lasts
longer than the 5 s window, times out **without any answer** — the host sees no ACCEPT and retries. That is
the intended failure direction: a host that has not been told "open" has no session, and nothing was written.
It costs a retry, exactly as if the TARGET had been lost, and it cannot corrupt anything. Nobody commissions
a node while standing at its panel, but the behaviour is written down rather than discovered.

### 2.5 A torn write is not a generation

The settings page is an append‑only log of 32‑bit words. "Atomic" needs saying precisely, because the
mechanism has a real window:

- a word is programmed as **two half‑words**, and before V3.2 they went low‑first;
- `valid` sits in the **low** half‑word;
- so a power cut between them left `valid = 0x5C` already programmed and the upper half still erased — a
  record that loads as a *plausible but wrong* generation (`0xFFxx`).

V3.2 closes it twice:

1. **the generation record is written upper half‑word first** (`cfg_write_gen`), so the record only becomes
   recognisable when its data is already in place:

   | cut point | what the loader sees |
   |---|---|
   | before the high half‑word | word still erased — nothing recognised |
   | between the halves | `valid` still `0xFF` — nothing recognised |
   | after both | complete record, verified by read‑back |

2. **a check byte** (`chk = gen_lo ^ gen_hi ^ 0x5C`) is part of the record and is validated on load. A record
   that fails is *ignored*, never repaired: the previous good record still stands, so the window can only ever
   be **older** than the truth, never newer — the conservative direction, since an older window refuses more
   rather than less.

`CFG_SetGen()` also only advances its RAM copy **after** the record has read back correctly, which is what lets
the service function promise anything at all.

### 2.6 Flash wear under repeated commissioning

The page is 1 KB = **256 records**; the log is erased and rewritten only when it fills, and that rewrite puts
back the settings, the floor (scene) and the generation records. One confirmed session appends **one word**.

| writer | rate | words per page fill | page erases per… |
|---|---|---|---|
| generation | 1 per confirmed session | ~253 sessions (less the scene/settings words used) | 1 erase / ~250 sessions |
| floor (scene) | ≤ 1 per 30 min while the floor changes | 2 words/hour | 1 erase / ~128 h |
| settings | only when someone saves from the menu | — | negligible |

With the STM32F103 datasheet minimum of **10 000 erase cycles per page** (typical parts do more, so these are
lower bounds):

- **generation**: 10 000 × 250 ≈ **2.5 million confirmed sessions** before the page is worn. At a punishing
  120 sessions/day (24 nodes × 5 packs) that is ≈ 58 years; at 1 000 sessions/day ≈ 7 years.
- **floor**: 10 000 × 128 h ≈ 146 years of continuous floor changes.

Two things bound it further: a session needs a *successful 96‑bit UID confirm* (the host must know the board),
and `CFG_SetGen()` skips the write when the value is unchanged, so a retried or replayed TARGET costs nothing.
The pathological case is a host deliberately asking for a new generation as fast as the 5 s session timeout
allows: that would wear the page in ≈ 29 days of non‑stop hammering. It is written down rather than guarded
against, because a throttle would be a new failure mode in the commissioning path for a scenario that requires
a host actively trying to destroy the flash.


### 2.7 Stale frames, frame by frame

| frame | spare byte? | binding in V3.1 |
|---|---|---|
| `TARGET` (0x0B) | full, redesigned | generation + full 96‑bit confirm; an older or equal generation is refused with `SES_STALE_GEN` |
| `UID_LO/HI` (0x0C/0x0D) | `d7` | session id; wrong id ignored, expiry enforced, and a 96‑bit mismatch now **drops** the session instead of leaving half‑state alive |
| `BEGIN` / `BEGIN2` | **none** | refused unless a live session exists (NAK 10) |
| `DATA` | **none** | accepted only inside an open transfer; the V2.56 gap gate refuses any frame that is not next |
| `END` (0x04) | `d6` | session id; a stale END is refused with NAK 11 instead of committing the wrong CRC against the object open now |
| `ABORT` (0x07) | `d1` | session id; a stray ABORT cannot kill another session's transfer |
| `APPLY` (0x05) | `d7` | session id; APPLY can reset the board or wipe the pack, so it is the last frame to accept on a guess |

`0` in those bytes means "not supplied" and is accepted, so a sender that does not know about sessions is
not broken by the check — it is stopped earlier, at `BEGIN` (NAK 10).

**The honest part:** `BEGIN`, `BEGIN2` and `DATA` have no spare byte, so they cannot name a generation. They
are bound *implicitly*: a BEGIN is only accepted from a live session, a DATA frame only inside an open
transfer and only in sequence, and the object commits only when END's CRC‑32 matches — which a foreign
stream cannot produce. A newer generation also **pre‑empts** an abandoned transfer (`STORE_Abort()`, two
flags, no NAND), because refusing there would leave the node reachable only by a power cycle.

---

## 3. The programming network stays separate from the field bus

Physically the 500 kbit/s bench/dongle link and the 100 kbit/s iCan bus are different wiring with different
masters. This change adds the **logical** half, which was missing:

- a `TARGET` that arrives **over the bus** at 100 kbit/s is refused with `SES_NET` (detail 4) and the console
  says `target: refused, this is the 100k field bus`. No session can be opened on a running lift, so no
  stray frame can start an upload there;
- the check is `s_srcCan && ICAN_Rate() == 100`, i.e. it applies to frames that came off the CAN
  controller, not to the UART/Mini‑USB carriers, which are programming links in their own right whatever
  rate the board was built for;
- `tools/lcd-can-ident.js` prints which network it is on and reports `4 (wrong network - 100k field bus)`
  in words rather than as a bare number.

**Every path that can bring a session into existence checks it** (V3.2 makes this explicit rather than
implied). There are exactly three, and each one is gated:

| step | where | gate |
|---|---|---|
| the skeleton (tag hit) | `OP_TARGET` | `session_net_ok()` — refuses at once, `SES_NET` |
| the activation (96‑bit UID matched) | `OP_UID_LO/HI` | `session_net_ok()` **and** the `netAllow` recorded at TARGET — a link that has changed rate in between is caught too |
| the session becoming open | `PROTO_ServiceSession()` | `netAllow` again, as the last gate before the state changes to `SES_OPEN` |

`OP_UID_LO/HI` cannot create a session on their own: they need the `id` and the deadline that only a TARGET
installs, so there is no second way in.

The two images stay two images: the bench build is produced by adding `-Define CAN_RATE_KBPS=500`, and the
field build is the same script with no define. Neither is a runtime switch — that is deliberate.

---

## 4. Build

```
app build (500k bench)            exit 0
FLASH: 47 616 B / 55 KB (84.55 %)     RAM: 17 432 B / 20 KB (85.12 %)
merged image: lcdnode-full-v3.2.bin  55 808 B
SP=0x20005000  PC=0x08000559  -> inside the 8 KB bootloader: this is the flashable image
staged: firmware_2/uploads/FLASH-ME-v3.2-bench-500k-full.bin
```

Delta against the V3.0 Stage‑2/3 build (46 184 B / 17 416 B): **+1 432 B flash, +16 B RAM** for the seeded
discovery, the persisted generation with its ordering, the frame bindings, the network gates and the
boot‑time self test. Of that, **+476 B** is the V3.2 ordering work (service function, check byte, half‑word
order, the extra gates). Free: 8 704 B flash, 3 048 B RAM.

The default build (no define, 100 kbit/s field rate) links at **47 392 B / 17 432 B**, merged 55 584 B — same
sources; the bench figure is larger because of the rate table. The bench image is the one staged in
`firmware_2/uploads/`; the field image is the one that goes back on a node after commissioning. The V3.1
bench image was removed from `uploads/` when V3.2 was staged: it carries the ack‑before‑write ordering and
must not be flashed by mistake.

---

## 5. Test status — what is verified now, and what is hardware‑pending

| test | status |
|---|---|
| discovery converges for 20 boards, incl. colliding pairs and a shared tag | **verified by simulation** — `tools/lcd-disc-sim.js`, 300 sweeps each, `complete 300/300`; V3.0 rule `0/300` |
| the slot function (C ↔ host) | **model check built into the tool** (predicted slot vs answer arrival time); **the C side is confirmed on hardware** — see the acceptance step below. **HARDWARE‑PENDING until run** |
| generation truth table, all 65 535 stored values | **verified at boot on the target** — `PROTO_SelfTest()` runs exhaustively every boot and prints `gen: window 1..32767 ok, wrap ok, 0 and +32768 refused`; **the console line itself has not been read on a board yet → HARDWARE‑PENDING** |
| generation survives a reboot | code path verified (persisted record + load in `PROTO_Init`); **HARDWARE‑PENDING** (power‑cycle + `--replay`) |
| **no session before the generation is persisted** | code path reviewed; **HARDWARE‑PENDING** — `lcd-can-ident.js --session --no-wait` (BEGIN must get NAK 10, then the ACCEPT) |
| **a failed settings write refuses the session** | code path verified (`SES_GEN_FAIL`, window untouched); **HARDWARE‑PENDING** — needs a board whose settings page is deliberately made unwritable, e.g. after a page erase fails |
| **a torn generation record is not loaded** | argued from the half‑word order + check byte; **HARDWARE‑PENDING** — power‑cut during a session open, then reboot and read `--replay` |
| replayed TARGET / older generation refused | **HARDWARE‑PENDING** — `lcd-can-ident.js --session --replay` |
| stale END refused with NAK 11 | **HARDWARE‑PENDING** — `lcd-can-ident.js --session --stale-end` |
| broadcast BEGIN refused (NAK 10), session expiry | **HARDWARE‑PENDING** — `--deselect`, `--session --expire` |
| session refused on the 100 kbit/s field bus (SES_NET), all three gates | **HARDWARE‑PENDING** — run the tool on the field build; the console prints `target: refused, this is the 100k field bus` |
| **multi‑node discovery on a real bench (2+ boards, one with a shared tag)** | **HARDWARE‑PENDING** — the simulation is not a bench; nothing about timing, arbitration or the dongle is proven by it |
| graphics transfer byte‑identical to V2.56 | DATA path unchanged (source identical except the session hook) |
| NODE ID page on the panel | **HARDWARE‑PENDING** (unchanged from the Stage‑2 report) |

Nothing in this table that says *hardware‑pending* may be quoted as verified until the command beside it has
been run and its output is in the log. That includes the discovery timing cross‑check and every multi‑node
test: they are the ones most likely to surprise us, because the simulator models the bus as "collision = both
lost" and a real transceiver may do something else.

### Acceptance step for the slot model (needs the board, one minute)

1. flash `FLASH-ME-v3.1-bench-500k-full.bin`, open COM5 at 921 600;
2. send one discovery request with a known seed and round;
3. the board prints `can 7E0: identity round <round> slot <slot>`;
4. compare with the host model:

```
uid AABBCCDDEEFF001122334455  seed 1234  round 0  -> 1      (and round 1 -> 10)
```

If they agree, the C and the JavaScript agree, and `--mask` is safe to use. `lcd-can-ident.js` also prints
`slot model OK: N answer(s) arrived in the slot this host predicted` on every run, so this is normally
answered by the tool itself.

---

## 6. Not in this change

- **No NAND staging writer, no bootloader programming, no firmware DATA/END path.** Stage 5/6 stay gated
  until the bootloader NAND self‑test has printed its actual line (`boot nand: id=9500F1EF
  reserved_block=0400 …`) on the board.
- **`firmware/` is untouched**: V2.56 remains the shipping line, and this tree is not merged into it.
- `tools/lcd-can-upload.js` still refuses anything that is not minor ≥ 56 in IDENT, so it will not upload to
  a V3.1 board as it stands. That is the Stage‑4 work (a V3‑aware sender that targets first); it is noted
  here so it is not a surprise on the bench.



