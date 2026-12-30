# V4.6 broadcast batch — wake-up note for the next agent (2026-12-22, end of day)

**READ THE FILES, NOT THIS NOTE.** The user asked explicitly that the next agent re-derive the state from
the code and the logs. Everything below is a pointer to where to look plus the *claims* the previous agent
made — treat every claim as unverified until you see it in the file or in a fresh log.

---

## UPDATE 2026-12-26 (third agent) — read `work\v46\evidence-20261226-100k-floor-after-boot.md`

Two facts that are NEWER than everything below:

* **The 3-node V4.6 broadcast batch COMPLETED on hardware** — `tools/out/v46-journal.json`:
  batch `20261222T123300`, `state=closed ok=true phase=done`, 18 objects, 41 910 / 41 910 B, 6994 frames,
  started 12:33:00 UTC, closed 12:39:16 UTC, all three nodes `sidOk end2 ok ack 64`, APPLY sent,
  attempt counter `last=103 state=idle`, `v36-gen.txt` = 1535. `tools/out/v46-run.log` holds that run: it
  needed **3 wake bursts** (2 x 33 s settle) and the per-node REWAKE before the 500 kbit/s wake-check
  passed, then ran 18 objects straight through (`object N committed on all 3 node(s)`). The note's
  "never completed on hardware" is obsolete.
* **"The node ignores the floor command at 100 kbit/s after start-up"** — investigated 2026-12-26 with
  COM5 + the GUI agent API: a `0x010` floor frame put on the 100 kbit/s bus is received and repainted
  (`can 010: ... code=N` + `render: 87 ms, 1 el`, COM5 read-only); the apparent failure is the **~24 s
  boot silence** of the node (bootloader stay-boot wait ~10 s + `BOOT_STAGE_BLINKS` 5.5 s + LCD/NAND
  boot 3.5 s + a 6.5 s blink/hold block after `can: ok` before the main loop drains CAN). Details,
  timestamps and the fix candidates are in `work\v46\evidence-20261226-100k-floor-after-boot.md`.
* **CAN doctor now identifies nodes by UID and shows the short id (SID)** — `tools/lcd-can-doctor.js`
  (watch mode) + `Lcd_node_gui/can-doctor.html`; measured on a 4-node 100 kbit/s bus (3 x V4.6 + 1 x
  V2.44). `OP_PING`/`OP_BATCH` cannot give the SID at 100 kbit/s (OP_BATCH is 500-only, `proto.c:1768`);
  the `'S'` channel does (SID_ACK = sid + uid[0..3], which also proves the UID). See
  `work\v46\CAN_DOCTOR_UID_SID.md`.




## UPDATE — re-verified 2026-12-22 ~14:05 local (second agent, after reading the files)

### Where the note above is wrong

| note said | the files say |
|---|---|
| `tools/out/v46-journal.json` -> **absent** | it **exists**: `state=closed, ok=false, batch 20261222T101748, phase=rewake`, error `connect ETIMEDOUT 192.168.1.52:8090`, closed 13:50:02 |
| "last `v46-run.log` at 13:42: no SID_ACK … no PING answer at 100 kbit/s either" | `v46-run.log` holds ONE batch, `20261222T101748` (13:47:48): **SID trio answered**, `WAKE answer: a node is at 500 kbit/s (1/1)`, 4 × `OP_BATCH PING (wake-check)` silent, `PING at 500 kbit/s -> <uid>` then `silent`, `REWAKE -> <uid> at 100 kbit/s`, then `LINK error: read ECONNRESET` and `connect ETIMEDOUT` (phase rewake) |
| (not in the note) | a **newer** batch ran at 13:54:58, `20261222T102458` (the GUI log the user pasted): SID ok -> wake answered -> **8 OP_BATCH PING rounds and 2 targeted PINGs all silent at "500 kbit/s"** -> REWAKE `'P'` at 100 kbit/s **MISSING** -> `FAILED: node(s) not on the 500 kbit/s programming bus`. No BEGIN2, no attempt consumed (`v44-attempt.txt` still `last=63 state=idle`) |

Still true (re-checked): `v44-attempt.txt` `last=63 / state=idle`; server on 8092 = pid 16912, started
11:45:03 (older than the 12:05:29 edit of `lcd-v36-upload-server.ps1`); `lcdnode-full-v4.6.bin` 54 740 B,
written 12:57:32, SHA-256 `665B96…B6441` = `firmware_4/VERSION.md` (so the V4.6b image is on disk —
whether the bench node runs it is still unproven; IDENT minor is 6 either way).

Fresh probes after the 13:54:58 batch:
* `node tools/lcd-can-identify.js --kbps 100 --quiet 3 --max-rounds 5` at 13:58 → **FOUND 0 node(s)**
  → the node is no longer at 100 kbit/s (it did leave it when it answered `'P'`).
* `node tools/lcd-can-identify.js --kbps 500 …` at 13:59 → `connect ETIMEDOUT 192.168.1.52:8090`
  → the dongle stopped accepting TCP again. **Power cycle required** before anything else.

### What the two logs say together

At 100 kbit/s the node answers everything (SID_ACK, then the `'P'` wake); at "500 kbit/s" nothing answers;
a second `'P'` at 100 kbit/s is not answered either. The V4.6 transport never **confirmed** the rate:
`work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md` §8 requires "the first frame after each open is a
rate-sensitive probe … no answer -> re-open the connection, do not take the rate on faith", and the working
V4.4 path does exactly that (`onProgBus` -> `pingHere` -> `reconnectAt` -> `pingHere`). `dial()` in
`tools/lcd-can-v46-upload.js` wrote `C`/`S6`/`O`, slept 400 ms and took the rate on faith — so a dongle
that stayed on 100 kbit/s is indistinguishable from a node that never woke, and the engine blamed the node.

### Change made (host tools only, no firmware change)

* `tools/v46-core.js`: new `buildPing(tag)` — the targeted PING (0x2A0 op 0x01 + tag LE), the rate-sensitive
  probe; `tools/v46-batch.js` now uses it (`pingBytes` -> `K.buildPing`) instead of its own copy.
* `tools/lcd-can-v46-upload.js`: `dial()` split into `openAt(rate)` + `pingProbe()` + `dial(rate)`. After
  every open a targeted PING goes to the first node of the plan; an IDENT answer confirms the rate. No
  answer -> `link: NO answer to the targeted PING at <rate> kbit/s after the open - the dongle did not take
  the rate (V4.6 milestone §8) - re-opening the connection`, one re-open (`RATE_TRIES = 2`), then the link
  is used anyway and the engine's own probe says what answers.
* `work/v36/host/v46-core.test.js`: +2 checks for `buildPing` (v46-core now **27**, was 25).
* Suites: v46-core 27, v46-batch 63, v46-journal 17, v44-attempt 44, v44-batch-plan 50, v44-core 56,
  v44-server-mock 35 all pass. **`v44-gui-model` FAILS one check (L12)** — pre-existing: it hashes
  `tools/lcd-can-v36-upload.js`, which is modified vs git HEAD (`git status`), not by this change.

### Round 2 — bench run after the rate fix (node + dongle power-cycled), 14:20-15:05 local

Log of the user's run (all three checks now pass, then a NEW failure):

    LINK 100 kbit/s ... (rate confirmed: the node answered a targeted PING)
    1 ms    SID trio -> ... sid=1            SID ok
    204 ms  WAKE ... 263 ms WAKE answer: a node is at 500 kbit/s (1/1)
    LINK 500 kbit/s ... (rate confirmed: the node answered a targeted PING)   <- node IS at 500
    919/1045/1168/1290 ms  OP_BATCH PING rounds 1..4          no answer
    1413 ms PING at 500 kbit/s -> <uid>     1630 ms ... ANSWERS
    1630 ms FAILED: node(s) at 500 kbit/s do not answer OP_BATCH

**217 ms**: that is how long the targeted PING took to come back. The engine waited
`max(windowMs(1), batchWaitMs) = 120 ms` per OP_BATCH round and rejects an answer whose round has
already moved on (`b.round !== s.round`), so every OP_BATCH answer - which the node DID send - arrived
one round late and was dropped. That is a HOST bug, not firmware: `windowMs()` is the CAN slot time only,
the WiFi dongle's round trip (60-460 ms on this bench) was in `opts.latencyMs` and defaulted to 0.

Fixed:
* `tools/v46-batch.js`: `setLatency(ms)` (recomputes `s.windowMs = windowMs(N) + latency`), exported;
  `tools/v46-batch.test.js` T17 (bus with a 217 ms round trip: fails without the latency window, commits
  with it) -> **v46-batch 71**.
* `tools/lcd-can-v46-upload.js`: `pingProbe()` measures the round trip, `latencyMs()` = `max(250, 2*RTT)`
  (capped 1200; `--latency` overrides), `eng.setLatency()` after every `dial()`, log line
  `link: round trip <n> ms -> response window <w> ms`.

Next run (15:00, same node, `--recover` because my next command had killed the uploader mid-cleanup):
100 kbit/s confirmed, round trip 268 ms -> window 538 ms, **OP_BATCH round 1 answered** ("every node
answers OP_BATCH at 500 kbit/s after the wake"), `TARGET_SID ... gen=1019` -> **SES 3 = SES_STALE_GEN**.

**The node's persisted generation is AHEAD of `tools/out/v36-gen.txt`** (gen.h: "newer" is
`(n - stored) & 0xFFFF` in 1..32767, so every value below `stored` is refused). `lcd-can-v36-upload.js`
already solved this: on `8B 03` it probes `n = GEN+1, +2, +4 ... +16384`. V4.4/V4.6 never got that.

Fixed:
* `tools/v46-batch.js`: on `SES 3` the session phase re-sends TARGET_SID with `spec.bumpGen(genStep)`
  (`genStep` 2, 4, 8 ... until `< 32768`), the same exponential probe, one event line
  `TARGET_SID: SES_STALE_GEN - the node is ahead of this host's generation counter, retrying with gen N`;
  without a `bumpGen` callback the refusal is still a hard failure (T18).
* `tools/lcd-can-v46-upload.js`: `bumpGen` writes the accepted value to `v36-gen.txt` (`saveGen`).
* `tools/v46-batch.test.js` T18 (node stored gen 400 / 30000 ahead -> recovers; no callback -> fails) ->
  **v46-batch 71**, v46-core 27, v46-journal 17.

State after the last (failed) run: `v46-journal.json` closed, `v44-attempt.txt` `last=63 state=idle`
(no attempt was ever allocated - the batch still has not reached BEGIN2), and the NODE IS STUCK AT
500 kbit/s: `identify --kbps 100` gets nothing and the SID trio + PING at 100 are silent
(`no SID_ACK ... no PING answer at 100 kbit/s either`). A node at 500 returns to 100 only after
`PROG_IDLE_MS` (30 s) and only if `ICAN_SetRate(100)` succeeds - V4.6b retries that every 20 ms; an
older V4.6 build gives up and stays at 500 until a power cycle. **Power-cycle the node, then re-run.**

### Round 3 — the batch reached DATA and committed object 1 (batch 20261222T112404)

User log after the node was power-cycled:

    LINK 100 ... (rate confirmed)   link: round trip 75 ms -> response window 252 ms
    SID trio -> SID ok ... WAKE answer ... LINK 500 ... (rate confirmed)
    OP_BATCH PING round=1/2 -> "every node answers OP_BATCH at 500 kbit/s after the wake"
    TARGET_SID gen=1020 -> SES 3 -> gen 1022/1026/.../1530 (the exponential probe) -> accepted
    BEGIN2 att=64 len=1625 -> DATA stream 271 frames -> silence windows 64/128/192/256 ->
    OP_BATCH PROGRESS round=3 -> END2 att=64 crc=0x6ca6a8a4 -> **object 1 committed on all 1 node(s)**

Then the NEXT object died:

    attempt counter refused: allocating
    BEGIN2 broadcast att=1 kind=1 len=688
    FAILED: BEGIN2 refused by 92B947543138350141323433 (NAK 14)

**Cause**: `v44-attempt.js` is fail-closed and holds ONE id at a time (`allocate()` needs `state=idle`),
while the engine asks for a fresh id per object. Attempt 64 was still `allocating`, so `allocate()`
refused, `nextAttempt` returned the fallback `1`, and the node refused att 1 as stale
(`att <= s_attHigh` = 64 -> NAK 14). V4.4 closes each attempt with `A.finish()` after that object's
END2 verdict; the V4.6 uploader only closed it at the very end of the batch.

Fixed (V4.6e):
* `tools/v46-batch.js`: `state().verdictNow` = the verdict of the object in flight (independent of
  `done`), so the transport can see it when the engine asks for the next object's id.
* `tools/lcd-can-v46-upload.js`: `nextAttempt` calls `A.finish(OUT)` first when the previous object has
  a verdict, then `A.allocate(OUT)`; logs `attempt counter: attempt N closed - state idle` per object.
* `tools/v46-batch.test.js` T19: one id per object, the previous verdict is visible at that moment, the
  ids differ, the batch still commits -> **v46-batch 75**, v46-core 27, v46-journal 17.

State after this run: `v44-attempt.txt` `last=64 state=idle`; `v46-journal.json` closed; the node is
AT 500 kbit/s again (the SID cleanup at 100 kbit/s was sent while the dongle was at 100 and the node at
500, so it was not heard) -> the next run fails at the SID trio with "no PING answer at 100 kbit/s
either" until the node is power-cycled (or flashed with the V4.6b image, whose `prog_rate_tick` retry
would bring it back to 100 by itself).

### Round 4 — "every session needs a power cycle": the 100 kbit/s row of the rate table (V4.6c)

Console on **COM5, 921600 8N1** (`tools\com-listen.ps1 -Port COM5 -Baud 921600 -Sec 12 -Send <hex>`):

    Q  ->  "clock: 72000 kHz ... STORE dir ... Q: done"                     node alive, main loop running
    K  ->  "can: rec=135 tec=0 lec=4 error-passive"
           "can rx  : PB8=1  edges in 2 s=0  frames received=0"
           "can loopback: TX+RX ok, id=0x10 code=2"
           "can ack  : NO ACK - nobody else answering on this pair (tec 0->0) tsr=0x1C000009"
    B  ->  "can sweep: listening 1.2 s at each rate / 100k..500k: 0 frame(s) / can sweep: back to 100 kbit/s"
           (no "transition REFUSED" line: every rate change works)

After `B` the node answered identify at 100 kbit/s at once (`FOUND 1 node(s)`), so it had NOT been at 100.

**Cause (firmware, `app/ican.c` `s_rates[]`):** the 100 kbit/s row is `{ 36, 7, 1, 100 }` = 1 sync +
8 tq (TS1 field 7) + 2 tq (TS2 field 1) = **11 tq -> 90.909 kbit/s**, 9 % off. `ICAN_Init()` (boot)
writes TS1 field 6 by hand (`:501-504`) = 10 tq = 100.000 kbit/s exactly, and `ICAN_SetBitrate(36)`
(console B/K) writes the same 6 - which is why a **power cycle** or the **B key** restores it.
`back_to_field_rate()` -> `request_rate(100)` -> `ICAN_SetRate(100)` programs 90.9 kbit/s, so after every
session (session expiry / PROG_IDLE_MS) the node leaves 500 for a rate nobody uses and answers nothing at
any rate. This is also the real cause of the V4.6b bench note "after a V4.4 upload the node no longer
answered the 'S' trio nor a targeted PING at 100 kbit/s" - the switch never failed, it SUCCEEDED with the
wrong timing, so the V4.6b retry could not help.

Fixed: `s_rates[0]` `{ 36, 7, 1, 100 }` -> `{ 36, 6, 1, 100 }`; rebuilt 15:06,
`firmware_4/out/lcdnode-full-v4.6.bin` 54 740 B SHA-256 `31F168C0…37CE972` (VERSION.md "V4.6c").
**The node must be flashed with it** - until then, `B` on the console is the workaround (no power cycle).

Also fixed in the host (`lcd-can-v46-upload.js`): the failing-link NOTE blamed the dongle; it now says
POWER-CYCLE THE NODE when the unconfirmed link is 100 kbit/s, and after a failed batch the uploader waits
up to 35 s for the node to return to 100 kbit/s before the SID cleanup (instead of sending it into the
void).

### Round 5 — the batch COMPLETED; progress bar fixed

* Batch **20261222T114323 (15:43)**: `state=closed ok=true phase=done`, 18 objects, 41 910 / 41 910 B,
  6994 frames, 11:43:23 → 11:45:29 UTC (126 s), node END2 ok, APPLY sent, counter `last=85 state=idle`.
  **First complete V4.6 broadcast batch on hardware.** Node answers at 100 kbit/s afterwards.
* The run before it (`20261222T113953`, 15:10) was working too - objects 1 and 2 committed, object 3 at
  53 % - and the **operator stopped it because the GUI progress bar stayed at "global DATA 0 %"**.
* Cause: `tools\lcd-v36-upload-server.ps1` `/v46/log` sent `journal` ONLY in the `done` branch; the page
  (`Lcd_node_gui\index.html` `poll()` -> `if (d && d.journal) render(d.journal, ...)`) therefore never
  redrew while the batch ran. Fixed: `journal = (Read-V46Journal)` added to both running branches (the
  `$script:V46Proc` one and the `Read-V46Flag` one). The server on 8092 has to be restarted to load it
  (`stop-v36-upload.ps1` + start) - done at 15:18 (pid 16912 -> 3224).
* Latency window tightened: `latencyMs()` = `max(300, lastRtt + 200)` (was `2 * lastRtt`), so the
  321-408 ms round trip gives a 523-608 ms window instead of 818 ms.

### Round 6 — 3-node batch: the mixed-rate wake (20261222 ~15:22)

Log: 3 nodes (56FF70.., 50FF6C.., 39FF6B..), SID trios ok for all three, `WAKE: 3 'P' request(s)` ->
**`WAKE answer: ... (1/3)`** -> at 500 every OP_BATCH round and every targeted PING silent -> REWAKE at
100: node1 MISSING, **node2 answered**, node3 MISSING -> second wake-check at 500 still silent -> FAILED.

Cause: the burst of three tag-addressed `'P'` frames (2 ms apart) got only ONE answer, so 2 nodes went to
500 and one stayed at 100. **A node still at 100 kbit/s error-flags every 500 kbit/s frame** (V4.5
lesson) - in a mixed bus nothing is heard at either rate: OP_BATCH, the ping probe and the second
wake-check are all destroyed, and the error storm leaves the nodes/console in a bad state (the COM5 node
printed nothing afterwards). The old answer to that ("one 'P' per missing node at 100") cannot fix a
mixed bus; it just adds more error frames.

Fixes:
* `tools/v46-batch.js`: on a failed wake-check (after the ping probe) the engine now **settles**:
  `settleMs` 33 s with the bus SILENT (phase `settle`, rate 100, nothing sent) so every woken node falls
  back to 100 kbit/s by itself when its 30 s programming window expires, then the **wake burst is
  repeated** (`wakeCycles: 2`); the per-node `rewake` stays only as the last resort before failing.
* `tools/lcd-can-v46-upload.js`: the rate probe now pings **every node** and accepts ANY ident answer
  (`probeTags`), not just node 1 - in this run node 1 was the one still at 100, so the probe declared
  "dongle did not take the rate" twice while the link was fine.
* **Silence window scales with the node count** (user requirement): `eng.setLatency(latencyMs() * N)` ->
  window = N x (RTT+200) + windowMs(N). 3 nodes at 155 ms RTT: 3 x 355 + 8 = **1073 ms** per pause (was
  363 ms). One node is unchanged (357 ms).
* Tests: v46-batch 75, v46-core 27 all pass.

State after that run: nodes left in a mixed/error state - **power-cycle all three nodes** (and the dongle
if 8090 is deaf) before the next attempt.

## What the user is trying to do

Program STM32 "LCD node" boards over CAN through a WiFi SLCAN dongle at `192.168.1.52:8090` (SLCAN on TCP).
The **V4.6** uploader (`tools/lcd-can-v46-upload.js` + `tools/v46-batch.js`) is a multi-node BROADCAST
batch: one SID assignment trio per node ('S' on 0x7E0 @100 kbit/s) -> wake 'P' -> switch to 500 kbit/s ->
`TARGET_SID` per node -> one broadcast BEGIN2 -> one shared DATA stream -> END2 -> APPLY.
The **V4.4** sequential uploader (`tools/lcd-can-v44-upload.js`) WORKS on the bench and must stay working.

The user is angry: many attempts, the dongle keeps needing a power cycle, the V4.6 batch has never
completed on hardware yet. Be precise, verify before claiming, do not repeat the previous agent's mistakes.

## Files to read first (in this order)

| file | why |
|---|---|
| `firmware_4/app/proto.c` | the node's protocol: `sid_request()` ('S' channel), `OP_TARGET_SID`, `OP_BATCH` (0x11) + `slotted_send()`/`resp_tick()`, `ack_for()`, `OP_BEGIN2` (only sets `s_pendOn`), `OP_DATA` (the FIRST DATA frame calls `STORE_Begin`), `prog_rate_tick()` (rate switch 100<->500), `session_tick()` |
| `firmware_4/app/proto.h` | constants: `OP_TARGET_SID 0x10`, `OP_BATCH 0x11`, `STS_BATCH 9`, `BATCH_OP_PING/PROGRESS/STATUS 1/2/3`, `RESP_SLOT_MS 3`, `SID_CHAR 'S' 0x53`, `SID_ANS 0x83`, `SID_REQ_LO/HI/SET 1/2/3`, `PROG_CHAR 'P' 0x50`, `BATCH_MAX_NODES 64` |
| `tools/v46-core.js` | frame builders/parsers (`buildSidLo/Hi/Set`, `buildWake`, `buildTargetSid`, `buildBatch`, `parseSidAck`, `parseWakeAck`, `parseSessionAnswer`, `parseAckNak`, `parseBatch`, `windowMs`) |
| `tools/v46-batch.js` | the broadcast state machine (phases: sid -> wake -> pingprobe -> rewake -> batch -> session -> begin2 -> data -> ackwait -> end2 -> apply) |
| `tools/lcd-can-v46-upload.js` | SLCAN transport: `dial()` (a rate switch = a NEW TCP connection), `closeLink()`, `serverGone()`, attempt counter, journal |
| `tools/lcd-can-v44-upload.js` | the WORKING sequential uploader; its `wakeBatch()` documents the 'P' wake rules measured on this bench |
| `tools/lcd-can-identify.js` | discovery at 100 kbit/s (what the GUI "detect nodes" runs) |
| `tools/v44-attempt.js`, `tools/out/v44-attempt.txt` | the shared attempt-id counter (fail-closed: `idle`/`allocating`/`recovery`) |
| `tools/lcd-v36-upload-server.ps1` | HTTP server on 8092 (routes `/v44/*`, `/v46/*`, `/identify`); its shutdown block `Stop-ServerChildren` is at the END of the file |
| `tools/stop-v36-upload.ps1` | stops the server and the node senders |
| `Lcd_node_gui/index.html` | the V4.6 + V4.4 panels (search `v46uids`, `v46detect`, `v44hint`) |
| `D:\Projects\Autinor\tools\icangui-web.ps1` | the main GUI server (OTHER repo dir): `/api/can/close` documents what this dongle needs on close; its `/api/can/upload` probe was patched today |
| `tools/out/v46-run.log`, `v46-journal.json`, `v44-run.log`, `v44-attempt.txt`, `v36-upload.log` | the evidence of the last runs |
| `firmware_4/VERSION.md` | V4.6 section + the "V4.6b" paragraph (rate-switch retry) |

## Claims of the previous agent — VERIFY EACH IN THE FILES

1. "The firmware opens the store on the FIRST DATA frame, not in BEGIN2" -> check `proto.c` `case OP_DATA`
   (`if (s_pendOn) rc = STORE_Begin(...)`) and `case OP_BEGIN2` (only `s_pendOn = 1`). Consequence used:
   an OP_BATCH PROGRESS round after BEGIN2 answers `0xFF` ("no upload") on a good BEGIN2 — that killed
   batch `20261222T094856` (session accepted, BEGIN2 sent, PROGRESS -> 0xFF).
2. "Since Phase A every ACK/NAK of a node that holds a SID is slotted (SID-1)*3 ms" -> check `ack_for()` and
   `slotted_send()` in proto.c. Consequence used: the engine now waits for the slotted BEGIN2 ACK per node.
3. "A node that answers 'P' switches itself to 500 kbit/s 6 ms after its answer; a node left at 100 kbit/s
   error-flags every 500 kbit/s frame and kills the whole 500 phase" -> check `prog_rate_tick()`,
   `request_rate()`, and the comments in `lcd-can-v44-upload.js` `wakeBatch()`.
4. "One failed `ICAN_SetRate()` used to leave the node on the wrong rate for ever" -> the previous agent
   changed `prog_rate_tick()` to retry every 20 ms (V4.6b) and rebuilt
   `firmware_4/out/lcdnode-full-v4.6.bin` (54 740 B, SHA-256 in `firmware_4/VERSION.md`).
   Check whether the node on the bench was flashed with this build (the user said "it is 4.6" — not which
   build). Verify via the node console ("can: rate -> 500 kbit/s"; the old build says
   "can: rate change FAILED").
5. "The dongle's SLCAN task dies on an abrupt client close: it then answers ICMP but not 8090 until
   power-cycled" -> see the long comment in `icangui-web.ps1` `/api/can/close` (measured 2026-12-02) and the
   `politeClose`/`closeLink` in the four node tools. The previous agent also observed connect + immediate
   Close() with no 'C' sent wedging the dongle (it did that by accident with a PowerShell probe).
   What exactly the dongle requires is NOT proven — test carefully, always send `C\r` before closing.
6. "The V4.6 engine used to send a 7-byte TARGET_SID (dropped by proto.c because DLC != 8)" -> fixed in
   `v46-core.js` `buildTargetSid()` (8 bytes now) + test in `v46-core.test.js`.
7. "The attempt counter is fail-closed; the V4.6 uploader now calls `A.finish()` when the attempt has a
   verdict (END2 ok/fail, BEGIN2 NAK, DATA NAK)" -> check `verdict()` / `attVerdict` in `v46-batch.js` and
   the end of `lcd-can-v46-upload.js`. `lcd-can-v44-upload.js` gained `--release-attempt` (new today).

## State on disk at the end of 2026-12-22 (~13:45 local = UTC+3:30)

Re-check, do not trust:
```
tools/out/v44-attempt.txt   -> last=63, state=idle   (attempts 62 and 63 were released by hand today)
tools/out/v46-journal.json  -> absent (the last run closed it)
tools/out/v44-running.txt / v46-running.txt / upload-lock.txt -> absent
server on 8092: pid 16912, STARTED 11:45:03 — i.e. BEFORE the 12:05:29 edit of
  lcd-v36-upload-server.ps1 (Stop-ServerChildren).  It must be restarted to load that.
dongle 192.168.1.52:8090: deaf at the end (TCP connects, no CAN answers; ICMP fine) -> power cycle needed.
node 92B947543138350141323433 on the bench; a second node was seen by discovery at one point ("found 2
  node(s): 1 added") — a node left at 100 kbit/s poisons the 500 kbit/s phase.
```

## What has NOT been achieved / the open problem

**The V4.6 broadcast batch has never completed on hardware.** The best run so far (batch `20261222T094856`)
reached: SID ok -> wake ok -> wake-check ok -> `TARGET_SID ... accepted` -> `BEGIN2 att=62` -> then failed on
the (wrong) "upload open?" PROGRESS round (now removed). No DATA frame has ever been sent in a V4.6 batch.

After the last fix (BEGIN2 ACK wait -> DATA) there was no completed run yet because the dongle went deaf
again (last `v46-run.log` at 13:42: `no SID_ACK ... no PING answer at 100 kbit/s either`, 4 s after
`/identify` at 100 kbit/s had found the node).

Order to work on it:
1. Get the dongle into a state where `/identify?kbps=100` finds the node (power cycle), then run the
   V4.6 single-node batch and read `tools/out/v46-run.log` + `v46-journal.json`.
2. If the wake-check fails: the log now prints `PING at 500 kbit/s -> <uid>` + `ANSWERS`/`silent`, which
   separates "node not at 500" from "node at 500 but OP_BATCH ignored".
3. If DATA starts: watch the 64-frame silence windows (`windowMs(N)`), DATA ACK/NAK, END2 status 7,
   APPLY, and the attempt counter going back to `idle`.
4. Then the 3-node batch (the 3 nodes used earlier: 50FF6C067587545010401867, 39FF6B063139583344501243,
   56FF70067586534959411167) — the real purpose of V4.6.

## Rules the user cares about

* Always prove a claim from a file or a fresh log; do not hand-wave. The user asked for precision.
* Do not modify `D:\Projects\Autinor\tools\icangui-web.ps1` again without telling the user (one probe patch
  was made today; it is outside this repo).
* Never open a TCP connection to the dongle and close it without sending `C\r` first.
* The V4.4 sequential path must keep working — it is the production route the user relies on.
* Tests: `node work/v36/host/v46-batch.test.js` (63), `v46-core.test.js` (25), `v46-journal.test.js` (17),
  `v44-*.test.js`, and the QEMU firmware tests
  (`powershell -File firmware_4\tests\run-c-tests-qemu.ps1`, 7 programs, `proto_v46_test` 228 checks).
