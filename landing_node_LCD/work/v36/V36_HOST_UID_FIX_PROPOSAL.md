# V3.6 — Host UID Correction Proposal (`tools/lcd-can-ident.js`)

**Status: proposal only. `tools/lcd-can-ident.js` has NOT been modified.** Everything proposed here already
exists as a **separate, offline-testable implementation**:

| file | role |
|---|---|
| `work/v36/host/uid-core.js` | the proposed logic, as pure functions (no socket, no timers, no globals) |
| `work/v36/host/uid-core.test.js` | **54 assertions, 0 failures, exit 0** — no dongle, no node, no CAN |

```
node work/v36/host/uid-core.test.js      ->  uid-core.test.js: 54 passed, 0 failed
```

---

## 1. The defect this corrects

`tools/lcd-can-ident.js` currently does this:

```js
// :97  -- hex() is called on every byte before anything is written
const hex = a => a.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join('');

// :113-127 -- the discovery answer is parsed into TEN bytes
const uid12 = pending.uid6.concat(f.bytes.slice(2, 6));      // 6 + 4 = 10
out.push({ uid12, uidHex: hex(uid12), ... });

// :209-219 -- and then indices 10 and 11 are used as if they existed
send(0x2A0, [0x0C, uid12[0], ..., uid12[5], sid]);           // UID_LO  (all 8 bytes defined)
await sleep(60);
send(0x2A0, [0x0D, uid12[6], ..., uid12[11], sid]);          // UID_HI  (10, 11 = undefined)
```

`uid12[10]` and `uid12[11]` are `undefined`, so `hex()` throws inside `send()` **before writing a byte**:
**`UID_HI` is never transmitted.** The node then holds half a confirmation, never reaches `uidHave == 3`, and
— by design — **answers nothing**. The operator sees "UID_LO: no answer, UID_HI: no answer, no ACCEPT", which
is indistinguishable from a lost frame or a dead node.

Two further weaknesses in the same tool make the resulting verdict untrustworthy even when frames do arrive:

* `waitSessionAccept()` (`:221-225`) returns **the last `0x8B` frame in the window** without checking `detail`.
  Because this node's answers can land one exchange late (measured on the bench), a delayed `8B 01` — the
  TARGET's own answer — is taken as "the confirm answer" and reported as a failure.
* a **BEL** from the dongle (a refused transmit) is silently discarded: the reader only keeps lines matching
  `t(7E0|2A1)...`.

And the root cause underneath: **the bus cannot deliver 12 UID bytes.** `firmware/proto.h:65`

```c
#define DISC_ANS1  0x82   /* d1 of answer part 1 (uid[6..9], floor, flags) */
```

part 0 = `uid[0..5]`, part 1 = `uid[6..9] + floor + flags` → **10 of 12**. `uid[10]` and `uid[11]` must come
from somewhere else, and the production tool has no such input at all.

---

## 2. The eleven requirements, and where each is implemented

| # | requirement | implementation | test(s) |
|---|---|---|---|
| 1 | accept an explicit full UID as 24 hex characters | `parseUid24(text)` → `{ok, bytes[12], hex, tag}` | A1–A3, A9, A10 |
| 2 | validate length and hexadecimal characters | exact 24-char check with a message naming the count and the 10-byte discovery limit; per-character hex check that names the offending index | A4–A8 |
| 3 | verify the tag calculation against the firmware | `tagOf()` = `uid[0] \| uid[1]<<8 \| uid[2]<<16 \| uid[3]<<24`, i.e. `UID_Word(0)` (`uid.c:38-50`) | A3 (`0x5447B992` for the wire UID), B2 |
| 4 | build `UID_LO` from bytes 0–5 | `buildUidLo()` → `[0x0C, u0..u5, sid]` | C1 |
| 5 | build `UID_HI` from bytes 6–11 | `buildUidHi()` → `[0x0D, u6..u11, sid]` | C2 |
| 6 | reject incomplete discovery data instead of treating 10 bytes as complete | `need12()` throws for any array that is not 12 bytes; `reconcileDiscovery()` refuses to run without `--uid` and says "10 of the 12" | C3, G5 |
| 7 | resolve `35 30` vs `35 01` from source evidence | `reconcileDiscovery()` compares the supplied UID against the ten bytes the wire actually carries **byte by byte** and names the differing index | G1–G4, G7 |
| 8 | transaction response watermarks | `matchAnswer(frames, cursor, want)` — only `seq > cursor` belong to the request; everything ≤ cursor is returned as `stale[]` | F1–F5 |
| 9 | require the exact expected detail for `SES_ACCEPT` | `matchAnswer(..., 'accept')` matches only `kind==='session' && detail===0`; `classifyAnswer()` names every other status | D1, D2, F4, F6 |
| 10 | handle dongle BEL / error responses explicitly | `parseSlcan()` → `{type:'bel'}`, `{type:'error'}`, `{type:'malformed'}` | E3, E4, E6 |
| 11 | offline tests for valid/invalid UIDs, frame construction, stale/delayed responses, malformed frames | `uid-core.test.js`, 54 assertions, exit code as the verdict | all |

Extra, for completeness: `genNewer()`/`genUsable()` mirror `gen.h` so a host can pre-check a generation instead of
learning the rules from `8B 03` (tests H1–H6).

---

## 3. `35 30` vs `35 01` — resolved from source evidence

The dispute is a single byte: **`uid[7]`**. Everything else in the two records agrees.

| source | `uid[0..5]` | `uid[6]` | **`uid[7]`** | `uid[8]` | `uid[9]` | `uid[10..11]` |
|---|---|---|---|---|---|---|
| the brief ("full 12-byte UID") | `92 B9 47 54 31 38` | `35` | **`30`** | `41` | `32` | `34 33` |
| the bus, identity answer, measured | `92 B9 47 54 31 38` | `35` | **`01`** | `41` | `32` | *not transmitted* |
| `work/uart-session.ps1` default | `92B947543138` | `35` | **`01`** | `41` | `32` | `34 33` |

### 3.1 What the firmware actually sends (proven)

`proto.c`, `discovery_tick()`:

```c
u = UID_Bytes();
r[0] = DISC_CHAR;                                   /* 'I'                                        */
r[1] = (s_discPart == 0) ? DISC_ANS0 : DISC_ANS1;
if (s_discPart == 0) { r[2]=u[0]; r[3]=u[1]; r[4]=u[2]; r[5]=u[3]; r[6]=u[4]; r[7]=u[5]; }
else                 { r[2]=u[6]; r[3]=u[7]; r[4]=u[8]; r[5]=u[9];
                       r[6]=floor_base;
                       r[7]=(STORE_IsReady()?1:0)|(STORE_PicMask()?2:0); }   /* NOT the FIND flags */
```

So part 1's second payload byte **is** `uid[7]`, taken straight from `UID_Bytes()` — the very array that
`UID_Matches()` (`uid.c:67-76`) compares against the host's 12 bytes. Measured frame:
`49 82 | 35 01 41 32 | 01 | 00` → `uid[7] = 0x01`, `floor = 1`, flags `0x00`. (No intermediate copy exists, and
CAN frames are CRC-protected: a corrupted `0x01` would have been rejected and retransmitted, not delivered twice
identically.)

### 3.2 Why the tag does not settle it

`tagOf()` uses `uid[0..3]` only, so **both candidate UIDs produce the same tag `0x5447B992`**. TARGET therefore
succeeds either way; the discrepancy surfaces only at `UID_HI`, where a wrong byte yields **`8B 02`
(SES_UID_BAD)** — an answer, not silence. Tests **B2/B3** assert exactly this: same tag, different byte 7.

### 3.3 Conclusion and the rule the tool must follow

* **`uid[7] = 0x01` is the board's value.** `0x30` is either a different board or a transcription artefact in the
  brief.
* The tool must **not guess**: it compares `--uid` byte-wise against the ten bytes the wire delivers and fails
  with `UID byte 7 differs: discovery 0x01, --uid 0x30`, naming the index (tests G3, G4).
* The human tiebreaker is the boot line: `main.c:288-289` prints `id: uid=<UID_Hex()>` (`menu.c:149` repeats it),
  which is `UID_Bytes()` printed directly.
* `uid[10..11]` cannot be verified from the bus at all; they come from `--uid`, and
  `reconcileDiscovery().proof` says so in the tool's own output instead of hiding it.


---

## 4. The patch to the production tool (proposed, **not applied**)

Minimal, additive; every piece is already tested through `uid-core.js`:

```js
// 1. option
const opt = { ..., uid: null };
else if (a === '--uid') opt.uid = args[++i];

// 2. after discovery, before TARGET: reconcile, or stop
const U = require('../../../work/v36/host/uid-core.js');       // or vendor the functions in
const rec = U.reconcileDiscovery(pick.uid6, pick.part1, opt.uid);
if (!rec.ok) { rec.errors.forEach(e => say('    ' + e)); process.exit(2); }
const uid = rec.uid;                       // 12 bytes: proven 10-byte prefix + --uid tail

// 3. frame construction (replaces the hand-built arrays)
send(0x2A0, U.buildTarget(uid, sid, gen, op));
send(0x2A0, U.buildUidLo(uid, sid));
await sleep(60);
send(0x2A0, U.buildUidHi(uid, sid));       // throws instead of emitting undefined

// 4. reading the socket: classify every line, never drop a BEL
const p = U.parseSlcan(line);
if (p && p.type === 'bel') log('    the dongle REFUSED to transmit (BEL) - the frame never left');
if (p && p.type === 'frame') frames.push({ seq: ++seq, at: Date.now(), id: p.id, bytes: p.bytes });

// 5. correlation (replaces waitSessionAccept)
const m = U.matchAnswer(frames, cursorAtSend, 'accept');    // detail must be exactly 0
if (!m.found) { log every m.seen entry with its seq }        // no more "the last 8B wins"
```

Changes an operator will notice (all fixes):

* `--uid` is required for a CAN session, because discovery cannot complete;
* a wrong `--uid` fails **before** any frame is sent, naming the byte;
* a delayed `8B 01` is reported as "seen, detail 1" instead of being mistaken for the ACCEPT;
* a BEL is reported as a refused transmit.

Nothing in the patch changes the protocol: for a *correct* 12-byte UID the frames it builds are byte-identical to
today's (asserted by C1, C2, C4, C8).

---

## 5. Test evidence

```
$ node work/v36/host/uid-core.test.js
uid-core.test.js: 54 passed, 0 failed
$ echo $LASTEXITCODE
0
```

| group | n | covers |
|---|---|---|
| A | 10 | 24-hex parsing, separators, 20/22-char rejection, non-hex, empty, non-string |
| B | 3 | same tag for `35 01` and `35 30`, different byte 7 |
| C | 9 | `UID_LO`, `UID_HI`, 10-byte refusal, TARGET tag/gen/sid, op bit, invalid sid/gen, SLCAN line, out-of-range byte |
| D | 7 | ACCEPT vs `8B 01`, `SES_NET`, `NAK 10`, `NAK 11`, IDENT minor, malformed |
| E | 6 | frame parse, value check, BEL, error line, banner ignored, DLC mismatch |
| F | 6 | watermark, stale rejected, **delayed `8B 01` not accepted**, accept found, empty window |
| G | 7 | reconcile with the wire UID, `35 30` rejected naming byte 7, refusal without `--uid`, malformed/short input |
| H | 6 | generation window: +1, same, +32767, +32768 refused, wrap, zero |

Dependency-free (`node`, no npm), deterministic (no clock, no socket), verdict as exit code → can gate a build.

---

## 6. What this proposal does **not** do

| not fixed | why | where it belongs |
|---|---|---|
| a 100 kbit/s node still refuses a CAN session | firmware policy (`SES_NET` unless exactly 500 k) | unchanged on purpose |
| discovery still carries 10 of 12 bytes | that is the wire format (`proto.h:65`) | P2: add an additive third part `0x83` — version bump + tool update; not needed for the handshake |
| it does not prove a session works | only hardware can | authorisation A4/A5/A6 |
| the GUI still cannot open a session | no `0x0B/0x0C/0x0D/0x8B` in the server | separate work |

---

## 7. Authorisation required before this becomes code in `tools/`

| id | action |
|---|---|
| **A1** | apply §4 to `tools/lcd-can-ident.js` — host-only, reversible, frames unchanged for a correct UID |
| **A2** | *(optional, later)* extend the identity answer so a host can learn all 96 bits from the bus |
| **A5/A6** | the bench run that would use the patched tool (SLCAN ownership, 500 k image, 20 handshake repetitions) |

Until A1 is granted, `tools/lcd-can-ident.js` stays exactly as it is and `work/v36/host/` is where the correction
is developed and tested.

