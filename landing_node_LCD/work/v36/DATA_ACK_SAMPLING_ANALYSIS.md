# V3.6 — Why the first DATA acknowledgement was missed, and the host-only fix

**Mode:** read-only investigation + a patch prepared *outside* the production tree. No port, no socket, no CAN
frame, no device command, no NAND, no firmware change. `tools/lcd-can-v36-upload.js` is **unmodified**.
**Date:** 2026-12-07

---

## 1. The inconsistency, and how it resolves

The previous report said the uploader "samples DATA NAKs every 12 frames", which implies the answer to DATA
frame 0 could be skipped. **Reading the code, that is not true**: the watermark for the DATA phase is taken
*once, before the first frame* (`:400`), so the answer to DATA frame 0 is inside the very first window, and a
late answer simply falls into a later window. **The sampling point cannot exclude it** - and the new tests prove
that on the model (S1, S2, S3b).

So the miss has to be explained *before* the host:

> **The node owes one answer per DATA frame and can carry only three at a time.** `ican_tx()` takes one of the
> three bxCAN mailboxes and, if all three are busy, **drops the frame** (`ican.c:684-691`, counted in
> `s_txNoMailbox`). At 500 kbit/s an 8-byte frame occupies the bus for ≈230 µs, so a 12-frame burst generates
> answers faster than they can drain; the surplus is dropped inside the node and never reaches the wire. This
> repo already recorded the consequence: *"all three mailboxes busy and the frame is dropped (counted in
> `s_txNoMailbox`, invisible on the wire)"* (`work/v35/V35_FIRMWARE_AUDIT.md:49-50`), and `ican.h:39-42` adds
> that the counters exist in the release build and **only the DIAG build prints them** - which this image is.

Two readings of the observed log remain possible, and the patch distinguishes them:

| reading | what happened | what the host sees |
|---|---|---|
| **(a) nothing got through during the burst** | every DATA-phase answer was dropped (mailboxes) | no `DATA:` line; only END's answer, on a quiet bus |
| **(b) one late NAK-7 got through** | a single `01 07` arrived after the last boundary and was adopted by the END gate (`:426-427` takes the **last** status 0/1 frame in the 400 ms window) | no `DATA:` line; `END: NAK 7` - **exactly the observed log** (model S3c) |

And a consequence that changes the earlier conclusion: **the detail observed is 7, not 9.** A real
`STORE_Begin()` refusal returns rc **9** on the first DATA frame, and a late one would have been reported by the
END gate with **its own detail, 9** (model S6). Detail **7** is `ack(1, 7)` = "no transfer open"
(`proto.c:551-555`), emitted when the first DATA frame arrives with `s_pendOn` **already cleared** - i.e.
**`STORE_Begin()` may never have been called for object #1 at all.** That is now the leading hypothesis, not
"the allocator refused".

---

## 2. Task A — the eight questions, with line references

| # | question | answer |
|---|---|---|
| 1 | **When is the watermark captured?** | `mark = cursor()` **once per object, before the DATA loop** (`:400`), re-armed at each boundary *after* the filter (`:410`). BEGIN has its own `c` per try (`:367`); END its own `c` (`:417`, `:529`). |
| 2 | **When are responses appended to `frames[]`?** | In the socket reader, asynchronously: `s.on('data')` → `U.parseSlcan` → `frames.push({seq: ++seq, id, bytes, at: Date.now()})` (`:154-167`), keeping only ids `0x2A0/0x2A1/0x7E0` (`:166`). `seq` is **monotonic and never reset**. |
| 3 | **What exact range is inspected at each boundary?** | `frames.filter(f => f.seq > mark && f.id === 0x2A1 && f.bytes[0] === 1)` (`:409`), run after `await sleep(opt.gap)` following the 12th send; then `mark = cursor()` (`:410`). First match wins (`a[0]`). |
| 4 | **Excluded by cursor, array reset, sequence comparison or timing?** | **Cursor: no** - `mark` predates frame 0, so `seq > mark` includes the answer. **Array reset: none** - `frames` only grows (`:167`). **Sequence: no** - strictly increasing. **Timing: defers only** - `mark` advances solely past frames *already parsed*, so a late answer keeps `seq > mark` and is caught at the next boundary (proved: S2, S3b). |
| 5 | **Does the reader run concurrently?** | Yes - an event callback (`:154`), independent of the send loop; every `await sleep()` yields to it. |
| 6 | **Could it arrive after the first boundary?** | Yes, and then it is caught at boundary *n* (S2: caught at frame 24). Only an answer arriving **after the last boundary** escapes the DATA phase and lands in END's window instead (S3c: `01 07` → `END: NAK 7`). |
| 7 | **Are responses removed or consumed before inspection?** | Never removed. `mark`/`c` are the only "consumption": they move a watermark forward, the array keeps everything. |
| 8 | **Can an old response be mistaken for a new one?** | Yes, three ways: BEGIN accepts **any** status-0 frame (`:372`); DATA takes the **first** NAK in the window (`:411`); END takes the **last** status 0/1 frame in a 400 ms window (`:426-427`). S3b/S3c quantify both directions. |

### 2.1 The event timeline (object #1: 1 625 B = 271 DATA frames, burst 12, gap 4 ms)

```
   t=0 ms     BEGIN ack received; mark = cursor()                        :400
   t=0..25    prime(): PING sent, sleep 25 ms                            :182
   t=25       DATA #0  <-- the frame that calls STORE_Begin()            proto.c:525
   t=25       DATA #1..#11 sent back to back, no awaits                  :401-406
   t=29       boundary 1: sleep 4, filter seq>mark, mark=cursor()        :407-410
   t=29..58   boundary 2 ...
   ...        every ~29 ms (25 prime + 4 gap) up to frame 264
   t=667      frames 265..270 sent
   t=671      gap                                                        :416
   t=696      END watermark, END sent                                    :417-421
   t=1096     END window closes: the LAST status 0/1 wins                :423-428
```

With the patch the probe sits at **t=145** (t=25 + 120 ms) and every later boundary shifts by the same 120 ms -
which is why S3c moves from "END adopts it" to "the last boundary catches it".

### 2.2 Why a quiet window matters (the node side)

`ican_tx()` (`ican.c:679-701`): three mailboxes, a bounded spin, then `return 0` - **the frame is dropped, not
queued**. In a 12-frame burst the node must answer 12 times while the bus also carries 12 inbound frames, so the
answer queue exceeds three mailboxes within a few frames and the remainder is lost. Reading the answer
immediately after DATA #0 - when the bus carries exactly one inbound and one outbound frame - is the one moment
when it reliably survives.

---

## 3. The proposed host-only patch (prepared, NOT applied)

Files: `work/v36/host/lcd-can-v36-upload.firstdata.js` (the patched copy) and
`work/v36/host/lcd-can-v36-upload-firstdata.diff` (47 lines, **+22 / −1**, two hunks, `node --check` clean).
The production file `tools/lcd-can-v36-upload.js` was **copied, never edited**.

```diff
     let s = 0, sent = 0, nak = null, mark = cursor();
+    /* V3.6 DIAG (first DATA acknowledgement). The frame below that opens the object is DATA frame 0:
+       STORE_Begin() runs there (proto.c:525) and its return code is acked on that same frame (proto.c:547).
+       The answer must be read on a QUIET bus, because ican_tx() has three mailboxes and DROPS an answer when
+       all three are busy (ican.c:684-691, counted in s_txNoMailbox and "invisible on the wire" per
+       work/v35/V35_FIRMWARE_AUDIT.md:49-50) - which is why a NAK emitted inside a 12-frame burst never
+       arrives. fr0Mark is the watermark taken BEFORE that frame, so no earlier answer can be mistaken for it. */
+    const fr0Mark = mark, t0 = Date.now();
+    let said0 = false;
     for (let off = 0; off < len && !nak; off += 6) {
       ...
       send(0x2A0, fr);
       s = (s + 1) & 255; sent++;
+      if (sent === 1) {
+        /* Read the answer to the frame that opened the object, before the rest of the burst can bury it. */
+        await sleep(120);
+        const a0 = frames.filter(f => f.seq > fr0Mark && f.id === 0x2A1 && f.bytes[0] === 1);
+        if (a0.length) {
+          const c0 = U.classifyAnswer(a0[0].bytes);
+          say('    DATA#0 <- 0x' + a0[0].id.toString(16).toUpperCase() + ' ' + p_hex(a0[0].bytes) +
+              '   rx#' + a0[0].seq + '   +' + (a0[0].at - t0) + ' ms   ' + c0.text +
+              '   STORE_Begin rc=' + a0[0].bytes[1]);
+          nak = c0.text; said0 = true;
+          break;                                   /* no END: the node already dropped the transfer */
+        }
+      }
       if (sent % opt.burst === 0) {
       ...
-    if (nak) { say('    DATA: ' + nak + ' - retrying the object'); await sleep(300); continue; }
+    if (nak) { if (!said0) say('    DATA: ' + nak + ' - retrying the object'); await sleep(300); continue; }
```

What it prints, per object, when the answer survives:

```
    DATA#0 <- 0x2A1 01 09   rx#412   +2 ms   NAK 9   STORE_Begin rc=9
```

Raw bytes, CAN id, monotonic receive sequence, delay from the first DATA frame, decoded status/detail and the
`STORE_Begin()` return code - the last of which tells the two hypotheses apart: **rc=9** = the allocator/erase
refused; **rc=7** = the node had no transfer open, so `STORE_Begin()` was never called for that object.

---

## 4. Tests

`work/v36/host/dataack_model.js` mirrors the sampling of `:150-171`, `:400-414`, `:419-431` (both modes);
`work/v36/host/dataack.test.js` drives it with scheduled answer arrivals. Pure simulation: no socket, no port,
no CAN frame, no NAND.

```
node work/v36/host/dataack.test.js      ->  first-DATA acknowledgement tests: 27 passed, 0 failed
```

| scenario | requirement | result |
|---|---|---|
| **S1** NAK 2 ms after DATA#0 (before boundary 1) | NAK arrives **before** the first boundary | old sampler **does** catch it - at frame 12. Patch catches it at frame 1 |
| **S2** NAK 40 ms after DATA#0 (after boundary 1) | NAK arrives **after** that boundary | old sampler catches it at frame 24; patch still at frame 1 |
| **S3** stale `01 07` already in `frames[]` before the object | delayed response from an earlier object | excluded by both watermarks (BEGIN's `c`, DATA's `mark`, END's `c`) |
| **S3b** stale `01 07` 50 ms into the object | same, inside the phase | old: caught by the **DATA** sampler at frame 24. Patch: attributed to DATA#0 at frame 1 - documented limit, same retry, 1 frame instead of 24 |
| **S3c** stale `01 07` at 750 ms (after the last boundary) | same, after the phase | old: **`END: NAK 7`** with no `DATA:` line - **exactly the observed log**. Patch: no longer misreported as the END verdict |
| **S4** no answer at all | no response | no line, no verdict in either mode; patch adds exactly 120 ms and still sends all 271 frames |
| **S5** status-0 answer 2 ms after DATA#0 | successful first DATA ack | not treated as a refusal; all 271 frames sent; commits on the END ACK |
| **S6** `01 09` at 1000 ms (after the phase) | resolves the inconsistency | END reports detail **9** - so a late Begin refusal would have shown as `NAK 9`, not the observed `NAK 7` |

The two tests that matter for the original question are **S1/S2** (the sampling point cannot exclude the answer)
and **S3c/S6** (what a single late answer produces, with detail 7 or 9 respectively).

---

## 5. Wire compatibility

| aspect | changed? | why |
|---|---|---|
| CAN ids, DLC, frame layout | **no** | the patch only *reads* `frames[]`; no `send()` is added, removed or altered |
| UID / TARGET / UID_LO / UID_HI | **no** | untouched code path |
| generation checks (`gen.h`, SES_STALE_GEN search) | **no** | untouched |
| BEGIN / DATA / END payload bytes | **no** | identical bytes in identical order |
| what the node receives | **less** | after a confirmed first-DATA NAK the object stops: the remaining DATA frames and the END are not sent. The node already cleared `s_xferOn/s_pendOn` at that point (`proto.c:542-548`), so those frames could only have produced `ack(1,7)` (`:551-555`) |
| firmware | **no change** | nothing in `firmware_4/` was touched |
| protocol semantics | **no change** | the object is retried exactly as today (`continue` → next attempt), just sooner |

The one *behavioural* difference for the node is that a failed object now costs 1 DATA frame instead of 273 (271
DATA + END), which also removes ~272 dropped-answer attempts from a bus that is already dropping them.

---

## 6. Files and hashes

### 6.1 Before preparation (production, unmodified)

| file | SHA-256 | size |
|---|---|---|
| `tools/lcd-can-v36-upload.js` | `F1C2B02C5355FF803944D9E830A231D9F99F5513232689DD126E3999CD361407` | 30 168 B |
| `firmware_4/app/store.c` | `6F9B5BE4CB0D100C96BA0A77C9ECF236FCDB27D777F07DBAD4EC60A887CC41F8` | 49 265 B |

### 6.2 Prepared under `work/v36/host/` (new files only)

| file | SHA-256 | size |
|---|---|---|
| `lcd-can-v36-upload.firstdata.js` (patched copy, `node --check` clean) | `B543413585A20D6E5BFCC2314EDF3DB6B0CF7AF45F71EEBE5D30E11401B804C9` | 31 635 B |
| `lcd-can-v36-upload-firstdata.diff` (47 lines, +22 / −1) | `C8BC386A110F2A1D5DA9FDD7FCD46654CB7A4BD1814C76893CE18F3D3D3D0813` | 2 717 B |
| `dataack_model.js` (model of the sampling, old + new) | `E286F5E34AF45451F9B8CEC9E22C3964F7758C9F8901CBBA2143BB7F59A0E026` | 4 661 B |
| `dataack.test.js` (8 scenarios, 27 checks) | `1E5AB0D3064C55739C5B80AAD13F67BFAB74066413EDC581193C1BA470BB3BE4` | 7 897 B |
| `dataack-test-output.txt` (captured run, exit 0) | `B17F33452EB8ABC690F5F3E27204F35314A30265A0F6988C6A9973BB88136E41` | 1 505 B |
| `work/v36/DATA_ACK_SAMPLING_ANALYSIS.md` (this document) | `FE6687A811A66AC84A28CE623877247FAF230359D40DB05ED7D661E37F469BEC` | 14 725 B |

### 6.3 After preparation

`tools/lcd-can-v36-upload.js` is **byte-identical** to §6.1 (verified after the copy and the edits) - the patch
exists only as a patched *copy* plus a diff, exactly as required. `firmware_4/` untouched; no build was run; no
device was contacted.

### 6.4 What is proven, and what is not

**Proven:** the sampling watermark cannot exclude the answer to DATA frame 0 (code + S1/S2/S3b); the observed
`END: NAK 7` with no `DATA:` line is exactly what one late `01 07` produces (S3c); a late `01 09` would have been
reported as `NAK 9` (S6); the patch is wire-compatible and stops the object after one frame.

**Not proven:** whether the node dropped every DATA-phase answer (reading (a)) or sent one late (reading (b)).
That needs the patched tool plus a real run, and it is a five-line answer in the log: `DATA#0 … rc=9` (allocator
refused) versus `DATA#0 … rc=7` (no transfer was open, so `STORE_Begin()` was never reached) versus no line at
all (the answer never got out - then the node's `s_txNoMailbox` counter, already compiled into this DIAG image,
becomes the next measurement).



