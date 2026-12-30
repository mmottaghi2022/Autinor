# V4.6 — V3.6 / V4.4 uploaders removed (2026-12-26)

## Why

`detect nodes` on the V4.6 panel answered **"an upload is already in progress (v44, pid 5036) - only one upload
can run at a time"**. That was a real process: a V4.4 uploader (`tools/lcd-can-v44-upload.js`) was still alive
and held `tools/out/upload-lock.txt` (`kind=v44`, `pid=5036`); `Read-UploadLock` only discards a lock whose
pid is gone (server:145-159), so a *live* V4.4 run blocks V4.6 for as long as it runs - and it also competes for
the dongle's single SLCAN client.

Two uploaders that are no longer used are two more ways to lose the dongle (or the lock). They were removed.

## What V4.6 actually requires (`tools/*.js` require graph, measured)

    lcd-can-v46-upload.js -> uid-core.js, v46-core.js, v46-batch.js, v44-attempt.js, v46-journal.js
    v46-batch.js          -> uid-core.js, v44-core.js, v46-core.js
    v46-core.js           -> v44-core.js, uid-core.js
    v46-batch-plan.js     -> uid-core.js, v44-attempt.js
    v46-journal.js        -> (nothing)
    lcd-can-identify.js   -> uid-core.js

**Kept, because V4.6 uses them as libraries** (they are NOT the V4.4 uploader):

| file | what V4.6 uses it for |
|---|---|
| `tools/v44-core.js` | frame builders/parsers: `buildBegin2`, `buildApply`, `OP.*`, `APPLY.*`, `classifyAnswer` |
| `tools/v44-attempt.js` | the fail-closed attempt counter (`load`, `allocate`, `finish`) and the shared upload lock (`readLock`) |
| `tools/uid-core.js` | UID/tag primitives, `classifyAnswer` |

**Removed (the uploaders themselves):**

| removed | why |
|---|---|
| `tools/lcd-can-v36-upload.js` | V3.6 uploader (only thing `/upload` + `/probe` could start) |
| `tools/lcd-can-v44-upload.js` | V4.4 uploader (pid 5036 was one of these) |
| `tools/v44-batch-plan.js` | the V4.4 request→plan helper (only `/v44/batch` used it) |
| `tools/lcd-v36-upload-server.ps1`: routes `/upload`, `/probe`, `/v44/batch`, `/v44/status`, `/v44/stop`, `/v44/log` | the routes that spawned them |
| `Lcd_node_gui/index.html`: `#v36up` section + its script, `#v44up` section + its script | the two panels (and their buttons) |
| tests of the removed code: `v36-upload`, `v44-batch-plan`, `v44-uploader-args`, `v44-gui-model`, `v44-server-mock` (+ helpers `mock-node.js`, `mock-v44-uploader.js`, `mocktest.js`, `runonce.js`, `lcd-can-v36-upload.firstdata.js`) | they test files that no longer exist |

The 8092 server now serves only: `/`, `/uid`, `/gui`, `/status`, `/cancel`, `/log`, `/identify`, `/remember`,
`/v46/batch`, `/v46/status`, `/v46/log`, `/v46/stop`, `/v46/recover`. Its dead V4.4/V3.6 bookkeeping
(`$script:V44Proc`, `$script:RunProc` …) is left in place but can never be set any more: every reference to
it is null-guarded, and removing it would have meant rewriting `/status`, `/cancel` and `/log` in the same
edit as the fix (more risk, no behaviour change).

## Verification

| check | result |
|---|---|
| `lcd-v36-upload-server.ps1` PowerShell parse | **0 errors** |
| `index.html` script blocks (2 left: designer, V4.6 panel) | **both parse** (`new Function` on each) |
| page text search `v36` / `v44` | **no hits** |
| `work/v36/host/*.test.js` (12 left) | **all pass**: v46-batch 75, v46-core 27, v46-journal 17, v44-core 56, v44-attempt 44, uid-core 54, uid-core-v44 16, ident 59, dataack, can-data-diagnostic, store_preflash, store_repair |
| `node tools/lcd-can-v46-upload.js --plan … --dry` | still runs (uses only the kept libraries) |
| 8092 server restarted (pid 7888) and probed | `/status` ok · `/v46/status` ok · **`/v44/batch` → `unknown route`** · **`/upload` → `unknown route`** |

Backups of the two edited files: `%TEMP%\bak-lcd-v36-upload-server.ps1`, `%TEMP%\bak-index.html`.

## Also done in the same session (V4.6f — tick list + SID clear)

- `index.html`: the V4.6 panel's "node UIDs" textarea is now a **tick list** (one row per detected node,
  checkbox + floor + flags; `detect nodes` fills it; saved in `localStorage`; a node whose 24-hex UID is not
  known gets a disabled box with the reason). The ticked rows, in list order, are SID 1, 2, …
- unticked detected nodes travel to the server as `others`; `v46-batch-plan.js` writes `other=<uid>` lines;
  `lcd-can-v46-upload.js` reads them; `v46-batch.js` sends **SID_LO + SID_HI + SID_SET 0** for each of them
  before it assigns its own SIDs. Reason: a SID is RAM only and is not unique on a bus — after the doctor
  scan the three nodes held SID 1/2/3, and a 1-node batch that re-uses SID 1 would otherwise have opened a
  session on *two* nodes (`TARGET_SID` addresses by SID alone).
- **Bug in the first cut (found on the bench, 12:55, batch `20261226T092512`):**
  `stepSid()` read `nodes[s.sidI].sidOk` — after the clear `s.sidI === N`, so `nodes[N]` is undefined →
  `Cannot read properties of undefined (reading 'sidOk')` right after "SID clear -> 2 node(s) …".
  Fixed: the "all nodes have a SID" branch (`if (s.sidI >= N)`) now comes **first** in `stepSid()`
  (`tools/v46-batch.js:119-135`). The next run (12:55:12, after the patch) passed the clear and reached
  `phase wake`.
  Regression test: **`work/v36/host/v46-others.test.js`** (10 checks: trio first, no clear before the SID,
  clear trio emitted and nothing thrown on the way, event names the node, wake follows, ticked node never
  gets `sid=0`, a batch without `others` sends no clear at all, planner dedupe/validation).
  Full suite after the fix: **13 files, all pass** (v46-batch 75, v46-others 10, v46-core 27, v46-journal 17,
  v44-core 56, v44-attempt 44, uid-core 54, uid-core-v44 16, ident 59, dataack, can-data-diagnostic,
  store_preflash, store_repair).
- **V4.6g pre-flight (`lcd-can-v46-upload.js` `doctorPreflight()`):** a node that cannot be woken is
  *invisible* to the tick list — the identity scan (`0x7E0 'I'`) is answered by V4.5+ only, while the doctor
  request (`0x7E0`, `d2 bit0 = 1`, `d3 = floor`) is answered by every firmware (`proto.c:2076-2120`).
  Before the first frame of a batch the uploader now sweeps floors 0..63, collects the `'N'` answers
  (floor, version major/minor, flags) and **refuses to start** when anything older than V4.5 answers:

      a node on this bus CANNOT be woken: floor 1 runs v2.44 - the 'P' wake needs V4.5 or newer, so that
      node stays at 100 kbit/s and error-flags every 500 kbit/s frame (the 500 kbit/s phase then answers
      nobody: "the bus is MIXED"). Disconnect it or flash V4.6, then start again. Nothing was sent.

  Bench 2026-12-26 (batch `20261226T092512`): the run passed the SID clear, got `WAKE answer 1/1`, then
  every `OP_BATCH PING` round at 500 kbit/s was silent → "the bus is MIXED" → it never named a cause. The
  V2.44 node (floor 1) is the standing suspect: it has no `'P'` handler and cannot leave 100 kbit/s.
  Other facts of that run: the 8092 server was restarted at 12:56:39 while the batch ran (the uploader then
  stops by design: "the upload server is gone"), the woken node did not return to 100 kbit/s in 35 s
  (→ power-cycle the NODE), and the dongle went `ECONNRESET` → `connect ETIMEDOUT` again (needs a power
  cycle) - the wedge now happens right at the 100↔500 rate switches, i.e. the dongle's `S` command
  (`bus_close()`/`bus_open()` → TWAI stop/uninstall/install) is a second trigger next to the unread-socket
  one.

## V4.6h — the wake must include the unticked nodes (2026-12-26, correction)

**Correction of an earlier claim of mine:** the `'P'` *answer* does **not** cascade. The answer is
`[0x50, 0, 0xF4, 0x01, 0, 0, 0, 0]` and the receiver reads d1..d4 as the tag
(`proto.c:1981-1984`), so an answer looks like tag `0x0001F400` — nobody takes it as a request. Only the
**addressed** node leaves 100 kbit/s.

Consequence, and the real cause of the standing "the bus is MIXED": a node left at 100 kbit/s error-flags
every 500 kbit/s frame (`GRAPHIC_UPDATE_RATE_WINDOW_DESIGN.md` §A.2; measured again and again on this bench:
one node ticked, `WAKE 1 'P' request(s)`, `WAKE answer 1/1`, then every `OP_BATCH` round and the targeted
PING at 500 kbit/s silent, twice).

Fix: `enterWake()` (`tools/v46-batch.js`) now emits one `'P'` per node in the batch **and one per `other`
node** (still 2 ms apart, same tag rules). The unticked nodes receive no data: their SID is cleared
(`SID_SET 0`, no `OP_BATCH` answer) and a CAN `DATA` frame with no live session is dropped silently
(`proto.c` handle_frame, V4.3 S1 note) - they only stop disturbing the bus. They fall back to 100 kbit/s by
themselves after `PROG_IDLE_MS` (30 s of silence).
`work/v36/host/v46-others.test.js` now also checks the extra wake (12 checks).

## Self-healing journal (2026-12-26)

The uploader closes its journal on every normal exit and on an unhandled error (`main().catch`), and it
stops itself when the server disappears (`serverGone()`); but a **killed** process cannot write: restarting
the 8092 server (`stop-v36-upload.ps1` → `Stop-Tree`) left `state=running` behind and the next start was
refused with "a previous V4.6 batch did not close ... POST /v46/recover".

`lcd-v36-upload-server.ps1` now has `Close-StaleV46Journal()`: a journal that says `state=running` while
**no uploader process exists** (`$script:V46Proc` gone and the pid in `v46-running.txt` dead) is closed as
failed right there (state=closed, ok=false, error="the uploader process was gone …", closed=now) and the
new batch goes ahead — a V4.6 batch always starts with fresh SIDs, a new generation and an `OP_BATCH`
check of every node before any DATA, so that start *is* the reconciliation. Called from `/v46/status` (so
the page never shows a running batch that is not running) and from `/v46/batch`. The file is written
**UTF-8 without BOM** (the uploader's `JSON.parse(fs.readFileSync(..., 'utf8'))` would throw on a BOM).

Verified on the running server (pid 3452): fake journal `state=running` + no uploader → `/v46/status`
answers `journal.state=closed, ok=false, closed=2026-12-26T09:44:28.987Z`, file has no BOM, and
`JSON.parse` in node accepts it. Server PowerShell parse: 0 errors.
