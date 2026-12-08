# V3.6 (A1) — Host UID Correction: Integration Report

**Authorization: A1 only. Scope held: no firmware change, no image rebuild, no flashing, no CAN frame, no COM4,
no COM5, no GUI change, no NAND, no BEGIN/DATA/END/APPLY, no production controller.**

| item | value |
|---|---|
| file integrated | `tools/lcd-can-ident.js` |
| original | **`49F51B4810DE297363FA8B07C0542721B47FCE5DCE83A3B5DA708A6511AB4526`**, 19 486 B, 385 lines |
| modified | **`99FF7C8B0F96F7AC89B4D90DD5C9C0735537DA6B1C71BB3C18D939E419B3568A`**, 26 983 B, 501 lines |
| change size | `1 file changed, 199 insertions(+), 83 deletions(-)` |
| new module | `tools/uid-core.js` — `EDCA92E48D317C398332469FCB6A64935A5623A7A7567450CF59CF852A1A7DAC`, 12 286 B |
| tests | **54 + 59 + 42** assertions pass (module, integrated tool, firmware models) and **21/21** existing host-tool checks pass |
| git | nothing staged, nothing committed, `HEAD` still `54daf2c` |
| verdict | the correction is integrated and proven offline; **the bench is untouched and still unauthorised** |

---

## 1. Step 1 — state preserved before editing

| item | value |
|---|---|
| original size / lines / mtime | 19 486 B / 385 / 2026-11-28 12:34:44 |
| original SHA256 | `49F51B4810DE297363FA8B07C0542721B47FCE5DCE83A3B5DA708A6511AB4526` |
| recoverable copy | `work/v36/host/lcd-can-ident.pre-a1.js` |
| copy verified | hash **identical** to the original before any edit |
| restore | `Copy-Item "work\v36\host\lcd-can-ident.pre-a1.js" "tools\lcd-can-ident.js" -Force` |
| git before | 66 entries dirty, `firmware_3/` untracked, `tools/lcd-can-ident.js` **not known to git** (so the change does not appear in `git diff`; the preserved copy + hashes are the provenance) |
| git after | 69 entries, **0 staged**, `HEAD` `54daf2c` — no unrelated file staged or committed |

The pre-edit copy is the authoritative "before" for every diff below.

---

## 2. Step 2 — what was integrated, requirement by requirement

| requirement | implementation | proof (§4 IDs) |
|---|---|---|
| explicit `--uid` with exactly 24 hex characters | `parseArgs()` → `U.parseUid24()`; stored as `opt.uid` (upper-case) + `opt.uidBytes` (12 bytes) | C1–C5 |
| strict hexadecimal and length validation | length checked first (message names 24 and the 10-byte discovery limit), then per-character hex naming the offending index | D1–D6 |
| UID tag in the verified firmware byte order | `U.tagOf()` = `uid[0] \| uid[1]<<8 \| uid[2]<<16 \| uid[3]<<24` = `UID_Word(0)` (`uid.c:38-50`) | C3, and module test B2 |
| `UID_LO` = bytes 0–5 | `U.buildUidLo()` → `0C u0..u5 sid` | E2 |
| `UID_HI` = bytes 6–11 | `U.buildUidHi()` → `0D u6..u11 sid` | E3 |
| refuse an incomplete 10-byte discovery UID | `need12()` throws for anything ≠ 12 bytes; `reconcileDiscovery()` refuses without `--uid`; the tool refuses to attempt a session | E8, F4, H3–H5 |
| never access undefined UID bytes | the old `uid12[10]`/`uid12[11]` construction is gone; discovery now produces an explicitly named `uid10` plus `uid12: null` | G1 |
| validate the UID against the discovered bytes | `U.reconcileDiscovery(part0, part1, opt.uid)` compares the ten wire bytes one by one and names the first mismatch | F1, F2 |
| transaction receive watermarks | every received frame carries a monotonic `seq`; each request records `cursor = frameSeq` **before** writing and matches only `seq > cursor` | G5, and §3.3 |
| reject stale responses | `U.matchAnswer()` returns them in `stale[]`; the tool reports the count | F3 |
| delayed responses handled correctly | a delayed `8B 01` is *seen* and *reported*, never taken as the ACCEPT | F2, G5 |
| `detail === 0` required for SES_ACCEPT | `matchAnswer(frames, cursor, 'accept')` matches only `detail === 0` | G5 |
| BEL / dongle errors classified | `U.parseSlcan()` → `bel` / `error` / `malformed`; BEL counter + timestamps + a line in every report | G4, §3.4 |
| generation handling preserved | the generation rules, defaulting and `--gen`/`--replay` logic are untouched; only the frame **builder** moved | B5, and the diff: the replay block changes only its argument |
| no firmware protocol change | no firmware file touched; the frames are byte-identical for a correct UID | E1–E4 |

### 2.1 Where the module lives now (a decision worth recording)

The tested logic was in `work/v36/host/uid-core.js`. It is now:

| file | role | hash |
|---|---|---|
| **`tools/uid-core.js`** | the single implementation; the tool requires it as `./uid-core.js` | `EDCA92E48D317C398332469FCB6A64935A5623A7A7567450CF59CF852A1A7DAC` |
| `work/v36/host/uid-core.js` | **588-byte pointer** (`module.exports = require('../../../tools/uid-core.js')`) so the 54-assertion suite and the V3.6 documents keep their path | `670EBA4789C10F9AF666AE57C0C239F5E02846C5436AFC82167AD1EE95422DE3` |

Rationale: a production tool should not depend on a scratch directory, and two copies would drift. Moving the
file keeps **one** implementation; the pointer keeps every existing reference valid. `uid-core.test.js` is
byte-unchanged (`08C5955AAA4D3AB84FA39DC5836581A398854F389E9F6A7563FF9C34B8A52128`) and still passes.

---

## 3. Behaviour changes — including the ones that are *not* about UID construction

### 3.1 Command-line compatibility

**Every pre-existing flag parses exactly as before** (verified by ident A1–A12 and B1–B10: `--host`, `--port`,
`--kbps`, `--tag`, `--gen`, `--sid`, `--op`, `--rounds`, `--session`, `--deselect`, `--expire`, `--replay`,
`--stale-end`, `--no-wait`, `--mask`, `--quiet`, and the `SCMD` rate table).

**No production caller invokes this tool** — a repository-wide search finds references only in
`firmware_*/docs/*.md` and in the tool's own header, so nothing downstream breaks.

### 3.2 Deliberate changes an operator will notice

| # | change | before | after | why |
|---|---|---|---|---|
| 1 | **session requires `--uid`** | a session could be attempted from discovery alone, which **threw** inside `hex()` (unhandled rejection) and sent nothing | refuses at once: `session NOT ATTEMPTED: the 96-bit UID is not proven` + exit code 2 | the 10-byte value can never build `UID_HI`; a clear refusal replaces an exception |
| 2 | **unknown option is an error** | silently ignored, the run continued | `unknown option: --nope` → usage → exit 2 | a typo must not quietly change what runs (the V3.5 build-lesson) |
| 3 | **`--help` / `-h` added** | not recognised (ignored, then it would connect) | usage, exit 0, **before** the socket exists | makes the CLI inspectable without a dongle |
| 4 | **slot-model check needs 12 bytes** | computed from `wordsOf(10-byte)` → the third word read two *zero* bytes → wrong predictions reported as `SLOT MODEL MISMATCH` | `slot model: NOT CHECKABLE … pass --uid`, verified properly when `--uid` matches | a prediction computed from missing data is worse than no prediction |
| 5 | **answer selection** | "the **last** `0x8B` in the window", detail unchecked | watermark (`seq > cursor`) and `detail === 0` for ACCEPT; other answers listed | a delayed `8B 01` used to be read as the confirm answer |
| 6 | **`frames` is no longer cleared** before TARGET / UID halves | cleared, so stale answers were invisible and watermarks impossible | kept; the monotonic `seq` filters | lets the tool *report* what it ignored |
| 7 | **BEL is counted and printed** | discarded (only `t…` lines were parsed) | `dongle BEL (refused transmit) seen N time(s)` | a command that never left the host looked like a lost frame |
| 8 | **discovery print** | `uid=XXXXXXXX XXXXXXXX XXXXXXXX` (last group cut to 4 chars for a 20-char UID) | `uid=XXXXXXXX XXXXXXXX XXXX ??` + `tag=0x5447B992` + `floor` + `flags` + `(last 2 UID bytes not on the bus - pass --uid)` | print exactly what the wire carried |

Nothing else changed: the discovery algorithm, the replay / stale-END / expiry probes, the generation logic and
every frame's id/DLC/layout are untouched (in the diff, the replay block's only edit is its argument).

### 3.3 Watermark semantics (why clearing was removed in two places)

`frameSeq` increments on every accepted CAN frame and never resets. A request records `from = frameSeq`, then
writes; `U.matchAnswer(frames, from, …)` accepts only `seq > from` and returns older ones in `stale[]`. The two
remaining `frames.length = 0` calls (discovery round start, `beginBroadcast` / `endWithSid`) drop history, not
the counter, so later watermarks still work — exercised by the suite with them in place.

### 3.4 BEL handling

`U.parseSlcan()` classifies each line: `frame` (id + bytes), `bel` (0x07 — the dongle refused to transmit),
`error` (an SLCAN `F…` line), `malformed` (DLC ≠ payload length), or `null` (banner/prompt: ignored). Counters:
`belCount`, `busErrors`, `malformed`; each BEL is kept with a timestamp in `bels[]` and summarised in the report.


---

## 4. Step 3 — regression testing (exact results)

| # | suite | command | result | exit |
|---|---|---|---|---|
| 1 | syntax | `node --check tools/lcd-can-ident.js` | clean | **0** |
| 2 | **module** — the 54 existing UID-core tests | `node work/v36/host/uid-core.test.js` | **`uid-core.test.js: 54 passed, 0 failed`** | **0** |
| 3 | **integration** — the real tool | `node work/v36/host/ident.test.js` | **`ident.test.js: 59 passed, 0 failed`** | **0** |
| 4 | existing firmware model tests | `firmware_4/tests/run-tests.ps1` | ring model **33 checks, 0 failures**; session model **40 checks, 0 failures**; `RESULT: all 2 test program(s) pass`. The C variants were **skipped: no host C compiler on this workstation** — pre-existing and unrelated to A1 | 0 |
| 5 | existing host-tool suite | `work/phase2/tests/run-tests.ps1` | **`RESULT: 21 passed, 0 failed`** (session timeout never proceeds, exclusive ownership, stale-lease recovery, no out-of-protocol frames, takeover rules, server interruption) | 0 |

### 4.1 What `ident.test.js` covers (59 assertions, groups A–H)

| group | n | content |
|---|---|---|
| A | 12 | every default unchanged (`host ''`, `port 8090`, `kbps 500`, `op 1`, `rounds 12`, all switches false, `uid null`), empty argv has no errors, `SCMD` map unchanged |
| B | 10 | every pre-existing flag parses to the same value (`--host`, `--port`, `--kbps`, `--tag` as hex, `--gen`, `--sid`, `--op`, `--rounds`, the eight switches) |
| C | 5 | `--uid` accepted: 24 hex, separators tolerated, upper-cased, 12 bytes, tag `0x5447B992`, no errors |
| D | 7 | `--uid` rejected: 20 chars (discovery width), 26 chars, non-hex, empty; unknown option reported; no half-parsed value left; `--help` recognised |
| E | 9 | **frame construction by the real tool**: TARGET / `UID_LO` / `UID_HI` bytes, lengths, op bit in d5, generation little-endian, sid in both halves, a 10-byte UID **throws**, sid 0 refused |
| F | 4 | reconciliation: the wire UID accepts, **a wrong byte 7 is refused by name**, the refusal is a value not an exception, no `--uid` refuses to guess |
| G | 5 | source guards: no `uid12[10..11]`, requires `./uid-core`, `require.main === module`, BEL classified, ACCEPT matched only on detail 0 |
| H | 7 | **black-box CLI**: `--help` → exit 0 + usage; a 10-byte `--uid` → **exit 2** + `24 hex characters` + the discovery hint; an unknown option → exit 2 + named |

Suites 1–3 are pure JS, suite 4 is host-compiled models, suite 5 is the mock-CAN host suite. **No dongle was
contacted, no socket was opened, no CAN frame was transmitted**: the tool's runtime sits behind
`require.main === module`, and the three black-box cases all exit at parse time.

---

## 5. Step 4 — review

### 5.1 Hashes

| artefact | SHA256 | size |
|---|---|---|
| **ORIGINAL** `tools/lcd-can-ident.js` (= the preserved copy) | `49F51B4810DE297363FA8B07C0542721B47FCE5DCE83A3B5DA708A6511AB4526` | 19 486 B |
| **MODIFIED** `tools/lcd-can-ident.js` | `99FF7C8B0F96F7AC89B4D90DD5C9C0735537DA6B1C71BB3C18D939E419B3568A` | 26 983 B |
| `tools/uid-core.js` (new) | `EDCA92E48D317C398332469FCB6A64935A5623A7A7567450CF59CF852A1A7DAC` | 12 286 B |
| `work/v36/host/uid-core.js` (now a pointer) | `670EBA4789C10F9AF666AE57C0C239F5E02846C5436AFC82167AD1EE95422DE3` | 588 B |
| `work/v36/host/ident.test.js` (new) | `2D39EB6D3699CE3B21AA6F4B84EB9A138CE6A2DC2810620E09B2763937E82100` | 8 043 B |
| `work/v36/host/uid-core.test.js` (unchanged) | `08C5955AAA4D3AB84FA39DC5836581A398854F389E9F6A7563FF9C34B8A52128` | 7 941 B |
| `work/v36/host/lcd-can-ident.a1.diff` (full diff) | `12DFC4CCE258DC178643CE8E3B31B4B47F607292ADC99E9A3500930630AC3A66` | 24 478 B (430 lines) |
| `work/v36/host/lcd-can-ident.pre-a1.js` (restore point) | `49F51B4810DE297363FA8B07C0542721B47FCE5DCE83A3B5DA708A6511AB4526` | 19 486 B |

### 5.2 Diff shape

```
1 file changed, 199 insertions(+), 83 deletions(-)
```

The complete unified diff is `work/v36/host/lcd-can-ident.a1.diff` (430 lines). Its hunks, by purpose:

| hunk | change |
|---|---|
| 1 | header usage lines: `--session --uid <24 hex>` (documents the new requirement) |
| 2 | `require('./uid-core.js')`; `parseArgs()` extracted as a pure function; `--uid` / `--help`; validation before any socket; `usage()` |
| 3 | frame reader: `parseSlcan`, monotonic `seq`, BEL / error / malformed counters |
| 4 | `parseAnswers`: `uid10` (10 bytes, named honestly) + `tag` + `uid12: null` |
| 5 | discovery: complete the UID from `--uid` when the tag matches; slot model only with 12 bytes |
| 6 | discovery report: `??` for the missing bytes, `NOT CHECKABLE` message, BEL line |
| 7 | session helpers: `buildSessionFrames`, watermark-based `targetSent` / `uidConfirmSend` / `waitSessionAccept`, `detail === 0` for ACCEPT |
| 8 | session block: resolve + reconcile the UID, refuse with exit 2 when unproven; runtime wrapped in `main()`; `module.exports` |

### 5.3 Behaviour changes unrelated to UID construction

All of them are §3.2, and each is a deliberate consequence of "never guess": `--uid` required, unknown options
and `--help` handled at parse time, the slot-model check no longer computed from missing bytes, BELs reported.
No change to the discovery algorithm, the replay / stale-END / expiry probes, the generation rules, the session
ids or any frame's id/DLC/layout.


---

## 6. Restrictions — upheld

| restriction | status |
|---|---|
| no firmware modification | **none** — `firmware/`, `firmware_2/`, `firmware_3/`, `firmware_4/` untouched by this step |
| no image rebuilding | none |
| no hardware flashing | none |
| no CAN transmission | none — no socket was opened; the three CLI runs exit at parse time |
| no COM4 ownership | none |
| no COM5 access | none |
| no GUI change | none — `tools/icangui-web.ps1` and `Lcd_node_gui/` untouched |
| no NAND operations | none |
| no BEGIN/DATA/END/APPLY | none transmitted |
| no production controller | not connected |
| nothing staged or committed | `git diff --cached` = 0 entries, `HEAD` = `54daf2c` |

---

## 7. Outstanding authorisation

| id | action | why it is still needed |
|---|---|---|
| **A4** | flash a V3.6 image (100 k or 500 k DIAG) and restore the 100 k V3.5 image afterwards | the tool is ready; the board still runs V3.5 |
| **A5** | take the SLCAN channel (GUI down) and transmit | the only way to prove `TARGET → 8B 01 → UID_LO → UID_HI → 8B 00` |
| **A6** | the 20-run handshake matrix, ≥5 with the menu open | the pass criterion from the V3.4 / V3.6 plans |
| **A2** *(optional)* | extend the identity answer so all 96 bits can be read from the bus | would remove the `--uid` requirement; a protocol change, not needed for the test |

### 7.1 The command for the first authorised bench run

```powershell
# read the UID from the node console first (that needs its own authorisation):
#     id: uid=<24 hex>
node tools\lcd-can-ident.js --session --uid <24 hex> --kbps 500
# expect:   tag answer: 1 (uid halves wanted)
#           uid confirm: 0 (accepted)
# and no BEL lines, no "session NOT ATTEMPTED", no "uid halves" repeated in the answer list
```

---

## 8. Verification recipe (offline, repeatable)

```powershell
cd D:\Projects\Autinor\landing_node_LCD
node --check tools\lcd-can-ident.js                    # exit 0
node work\v36\host\uid-core.test.js                    # 54 passed, 0 failed   (exit 0)
node work\v36\host\ident.test.js                       # 59 passed, 0 failed   (exit 0)
node tools\lcd-can-ident.js --help                     # usage, exit 0, no socket
node tools\lcd-can-ident.js --session --uid 92B94754313835014132
                                                       # exit 2: "24 hex characters", no socket
git --no-pager diff --no-index --stat work\v36\host\lcd-can-ident.pre-a1.js tools\lcd-can-ident.js
```

Rollback is one command:

```powershell
Copy-Item work\v36\host\lcd-can-ident.pre-a1.js tools\lcd-can-ident.js -Force
```

---

## 9. Verdict

**"Integrate the already-tested implementation into tools/lcd-can-ident.js" — met.** The tool now builds every
session frame from `tools/uid-core.js`, requires a full 12-byte UID, validates it against the ten bytes the wire
carries, and correlates answers with a watermark instead of "the last `0x8B`".

**"Preserve command-line compatibility wherever possible" — met**: every pre-existing flag keeps its meaning and
its default (A1–A12, B1–B10); the only new requirements are `--uid` for a session (which previously crashed) and
that an unknown option is no longer ignored.

**"Independently testable without hardware" — met**: 54 + 59 assertions, both green, plus the pre-existing
firmware model suite (73 checks) and the host-tool suite (21 checks) unchanged and green.

The diagnostic target itself is **still open**: nothing in this step proves that a 500 kbit/s node opens a
session, because that needs A4 / A5 / A6. What is now true is that a *wrong* reason for failure can no longer be
mistaken for the truth — the tool says `NOT ATTEMPTED` with a named byte, or reports what it heard, instead of
throwing inside `hex()` and sending nothing.

