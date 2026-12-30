# V4.2 CAN upload of object #9 (BGD1 1 229 770 B) — failure diagnosis

**Input:** the GUI log of the run started 2026-12-20 11:36:11 (server pid 20424, `TRANSMITTING 2320.6 s`,
`object 9/20 · 162928/1380044 B · 12 %`), pack `v36-upload-pack.bin` (20 objects, 1 380 149 B), bus 500 kbit/s,
dongle `192.168.1.52:8090` (v1015 raw-sync), node at **V4.2** (proved in the log, §1).

**Nothing was changed and nothing was sent** — this is a read-only diagnosis of the log plus the source of the
three programs involved (`firmware_4/app/proto.c`, `tools/lcd-can-v36-upload.js`,
`firmware/can_dongle_v1015_rawtx/main/slcan.c`).

---

## 0. Verdict in six lines

1. **The node is fine and V4.2 is doing exactly what it was built to do.** Every answer in the log is status 0
   (progress ack, each one exactly 64 frames apart) or status 2 (IDENT, minor `0x02` = V4.2). There is **not one
   refusal (status 1) anywhere** except the one `NAK_NO_SESSION` after a 5 s session gap (§4.3).
2. **The uploader writes ~2× faster than the dongle→node pipeline can carry.** Measured from the log: one
   progress ack (64 DATA frames, + 5⅓ priming PINGs that sit in the same queue) arrives every **≈355 ms** →
   ≈**195 SLCAN lines/s**, i.e. **5.1 ms per frame**. The uploader writes 12 DATA + 1 PING every ~33 ms →
   ≈**405 lines/s**. Net growth of the queue: **+210 lines/s** for as long as the DATA loop runs.
3. **So when the uploader sends END, thousands of its own DATA frames are still queued ahead of the END.** The
   node keeps answering DATA (a progress ack every 355 ms) for the whole of the uploader's **8 s** END window,
   so the window never goes quiet.
4. **The END verdict only reads the last status-0/1 frame of that window** (`lcd-can-v36-upload.js:494-524`). The
   last one is a progress ack (detail 64/128/192, or 0 every 256 frames) → *"END: status 0x0 detail 64 - retrying
   the object"* → **the object is restarted from BEGIN although the node never refused anything.**
5. **The retry stacks another full copy behind the first** (same FIFO queue) → the backlog grows, the next
   attempt's BEGIN is answered late or not at all, the 5 s session expires and is reopened (`SES_STALE_GEN`), and
   the run can never converge: 2320 s, 12 %, still "retrying".
6. **The 2× speed gap is the dongle's TCP SLCAN path, not the node**: `slcan_task` (prio 10) takes `s_outLock`
   and then blocks up to 10 ms in `usb_serial_jtag_read_bytes()` (`slcan.c:917,978-986`) while the TCP client task
   needs the same mutex **for every SLCAN line** (`slcan.c:1027`). Only the lines that fit in the ~1 ms window
   between the USB task's 10 ms hold and its `vTaskDelay(1)` get out: **≈2 lines / 11 ms ≈ 180 lines/s**.

**Who is to blame:** the host uploader (pacing + END/BEGIN verdict) and the dongle's TCP/mutex interaction.
**Not** the node, and not the V4.2 change.

---

## 1. What the log proves about the node

| log text | decode | conclusion |
|---|---|---|
| `02000102030F0400` (dozens in the BEGIN windows) | `02` = status 2 IDENT, `00` detail, then `ident[0..5]` = model 1, **minor 2**, font slots 3, mask `0F`, maps 4, mode 0 (`proto.c:503-513`, `app.h:33`) | the node runs **V4.2** (`APP_VERSION_MINOR = 2`) and answers every PING it receives |
| `0040000000000000`, `0080000000000000`, `00C0000000000000`, `0000000000000000` in the END windows | status 0, detail = `(STORE_Uploaded()/6) & 0xFF` = **next seq wanted** (`proto.c:708-715`, `DATA_ACK_EVERY 64`, `proto.c:271`) | the 64-frame progress ack of V4.2, in the exact 64/128/192/0 cycle — the node is **accepting and storing** DATA the whole time |
| `010A000000000000` | status 1, detail `0x0A` = 10 = `NAK_NO_SESSION` | the only refusal in the whole log (§4.3) |
| **no other status-1 frame anywhere** | — | the node never said gap (9), closed transfer (7), overflow (6) or CRC (5): **the stream it is receiving is contiguous and valid** |
| `0000000000000000@+351ms` ×7 then `0040000000000000@+589ms`, `0000000000000000@+776ms` (obj #4) | seven `ack(0,0)` answers to seven duplicate BEGINs arriving together (each answered in the same millisecond), then the object's 64-frame ack, then END's `ack(0,0)` | the node drains a burst of frames in **< 1 ms** — it is not the bottleneck |

V4.2 changed only two things that could be visible here: the progress ack is every **64** accepted frames
(`proto.c:271,711-715`) and persistent DATA refusals are rate-limited to 1/64 (`data_nak_due()`). Neither is in
play: there are no refusals, and the acks in the log are exactly the 64-frame cadence.

---

## 2. The measurement that drives everything: 64 frames per 355 ms

Object #9, attempt 1, `END answer … status-0/1 frames in window`:

```
0000@+333  0040@+667  0080@+1017  00C0@+1384  0000@+1724  0040@+2107  0080@+2488
00C0@+2883  0000@+3277  0040@+3739  0080@+4046  00C0@+4353  0000@+4763  0040@+5102
0080@+5484  00C0@+5829  0000@+6208  0040@+6548  0080@+6914  00C0@+7289  0000@+7670
0040@+8142
```

- 22 intervals, 7809 ms → **355 ms per progress ack = 64 accepted DATA frames** → 180 DATA frames/s.
- Per 64 DATA frames the queue also carries 64/12 = **5.33 priming PINGs** (the uploader's `prime()` sends one
  PING before every 12-frame burst, `lcd-can-v36-upload.js:205,458`). Same measurement in the BEGIN windows:
  **55 IDENTs per 11 acks = 5.0 : 1** (obj #4 `try 4/8`, 4 s window).
- 69.3 SLCAN lines per 355 ms → **5.1 ms per line, ≈195 lines/s** end to end (host line → dongle → CAN → node).

The same cadence is present **from the very first object**: obj #1 (271 frames):
`00C0@+275ms  0000@+646ms  0000@+1030ms` → 371 ms between the 192- and 256-frame acks. So 355–370 ms per 64
frames is the *steady-state line rate*, not a backlog artefact.

**The uploader's write rate** (`lcd-can-v36-upload.js:36-38,194-205,457-476`): defaults `burst 12`, `gap 6 ms`,
`prime()` = PING + `sleep(25)` → 13 lines per ≈32–33 ms → **≈400 lines/s** (≈365 DATA frames/s). Even with 5 ms
of JavaScript overhead per burst it is still ≈350 lines/s.

| | lines/s | ms/line |
|---|---|---|
| uploader writes | ≈400 | 2.5 |
| dongle→node carries | ≈195 | 5.1 |
| **queue grows by** | **≈205** | |

---

## 3. Why the log's verdicts are "END: status 0x0 detail N"

`lcd-can-v36-upload.js:494-524`:

```js
for (let t = 0; t < 16 && quiet < 2; t++) {          // 16 x 500 ms = 8 s MAX
  await sleep(500);
  const a = frames.filter(f => f.seq > c && f.id === 0x2A1 && (f.bytes[0] === 0 || f.bytes[0] === 1));
  const last = a.length ? a[a.length - 1] : null;
  if (last && last.seq !== endSeq) { end = last; endSeq = last.seq; quiet = 0; }
  else quiet++;
}
if (end && end.bytes[0] === 0 && end.bytes[1] === 0) { … "committed (END ACK)" … }
say('    END: ' + U.classifyAnswer(end.bytes).text + ' - retrying the object');
```

- While the node is still chewing through the queued DATA, a fresh status-0 frame arrives every 355 ms, so
  `quiet` never reaches 2 → the loop runs its 16 polls (8 s) and `end` is whatever ack came last.
- A 64-frame progress ack has `detail = 64 / 128 / 192 / 0`; `classifyAnswer` reads it as
  *"status 0x0 detail 64"* → **"retrying the object"**. That is the line that ends objects #3, #6 and #9.
- **Hazard in the same rule:** every 4th progress ack has `detail 0` and is byte-identical to END's `ack(0,0)`.
  If the 16th poll happens to end on such a wrapped ack, the uploader prints **"committed (END ACK)" although
  the node has not even seen the END**. Per attempt that is a ~25 % false-success chance on a busy bus. It did
  not happen in this log (the failed verdicts are all detail 64/128/192) — but it is live.

### The BEGIN window has the same trap

`lcd-can-v36-upload.js:402-421` accepts a BEGIN as answered when the **last** status-0/1 frame of the window is
`0000`. While the leftover stream is still draining, a wrapped `0000` appears every 256 frames (≈1.4 s), so the
rule fires at a random moment whether or not the node ever saw the BEGIN:

- obj #9 attempt 1: `BEGIN answered (+122 ms)` — real (the bus was quiet after obj #8's 3.5 s settle).
- obj #9 attempt 2: 8 inner tries all failed (windows full of `0200…` IDENTs + the ack grid), then
  `BEGIN unanswered (attempt 2/4) - the node is busy`; later "answered" at **+2634 ms**, then **+5952 ms**, then
  **+779 ms** — while acks kept arriving at 3/s in the same windows. Those are the wrapped `0000`s of the
  previous copy, not BEGIN answers.
- obj #4: 8 tries unanswered, then "answered" at +2634 ms and +5952 ms — the latter followed by a genuine commit,
  because by then the leftover had really drained.

This matters because it makes the uploader **stream a new copy of the object into a queue that is already
minutes long**, instead of waiting.

---

## 4. The failure chain, object by object

`T_write` = 12 frames / 33 ms ≈ 365 DATA frames/s. Queue lag at END ≈ `(400/195 − 1) × T_write ≈ 1.05 × T_write`
(if the queue was empty at BEGIN). The END window survives a lag of **< 7 s** only.

| # | object | bytes | DATA frames | T_write | lag at END | what the log shows |
|---|---|---|---|---|---|---|
| 1 | FNT1 | 1 625 | 271 | 0.7 s | 0.8 s | 3 acks (`00C0`, `0000`×2) then 1 s quiet → **committed** ✓ genuine |
| 2 | FNT1 | 605 | 101 | 0.3 s | 0.3 s | `0040`, `0000` → **committed** ✓ |
| 3 | FNT2 | 107 769 | 17 962 | 49 s | ≈53 s | 4 attempts, END windows full of acks (21–22 each) → detail **64, 64, 192, 128** → **failed** ✗ verdict error |
| 4 | FNT1 | 546 | 91 | 0.25 s | leftover from #3 | 8 BEGIN tries unanswered, more, then "answered" → END window = leftover acks (detail 192) → retried → 5 more BEGIN tries → committed ✓ (`0000`×7 BEGIN acks, `0040`, `0000`) |
| 5 | FNT1 | 688 | 115 | 0.3 s | 0.3 s | `0040`, `0000` → **committed** ✓ |
| 6 | FNT2 | 31 849 | 5 308 | 14.5 s | ≈16 s | **BEGIN refused: NAK_NO_SESSION** → reopen (IDENT, `SES_STALE_GEN` → gen 1090, TARGET `8B 01`, `UID confirm 8B 00`) → 3 END windows full of acks → detail **192, 192, 128** → **failed** ✗ verdict error |
| 7 | FNT1 | 458 | 77 | 0.2 s | 0.2 s | 1 BEGIN try unanswered (leftover of #6), then `0040`, `0000` → **committed** ✓ |
| 8 | LYT2 | 102 | 17 | 0.05 s | — | `0000` → **committed** ✓ |
| 9 | BGD1 | 1 229 770 | 204 962 | 561 s | ≈600 s | attempts 1..N: END windows full of acks → detail **64, 192, …** → **still retrying at 2320 s, 12 %** ✗ |

**The boundary predicted by the numbers (T_write > ~7 s → object > ~16 KB) is exactly the boundary in the log:**
every object ≤ 1 625 B committed; 31 849 B, 107 769 B and 1 229 770 B never can. That is the 8 s END window
meeting the queue lag.

### 4.1 Why a retry makes it worse (not better)

The queue is a plain FIFO byte stream (host `sock.write` → kernel → WiFi → dongle `recv` → one line at a time on
the bus). So when attempt 2 starts:

```
[ attempt 1: … DATA(158 000) DATA(158 001) … END ]  [ attempt 2: BEGIN DATA(0) DATA(1) … END ]  [ attempt 3 … ]
                              ^ the node is here while the host has already written attempt 2's BEGIN
```

- Each attempt is delivered in order, so the node **probably did commit objects #3 and #6** (and every complete
  attempt of #9 commits when its END finally arrives) — the GUI's "failed" is the *host's* verdict.
- Attempt 2's BEGIN is read ~lag seconds after it was written → the 8-try / 36 s BEGIN loop gives up first → the
  windows fill with the leftover IDENTs (`02000102030F0400`) and acks of attempt 1.
- A BEGIN the node *does* get aborts the open transfer (`OP_BEGIN` → `STORE_Abort()`, `proto.c:549`) and restarts
  at seq 0 → the copy in flight is thrown away. The stream stays contiguous (details stay on the 64/128/192 grid)
  because the queue is FIFO — that is why no NAK ever appears.
- The GUI bar is `sent * 6` of the uploader's own `sock.write` (`onPart`, `:471-474`), **not** what the node
  accepted: `BGD1 158904/1229770 B` = 26 484 frames written into the socket ≈ 73 s of streaming; `12 %` is
  host-side bytes, not 12 % stored. `object 9/20 · 162928/1380044 B` = 143 642 (objects #1..#8) + 19 286 B.

### 4.2 `RX BEL at 303993 / 522956 / 1789792 / 2061883 ms`

`twai_tx_raw_sync()` returned false → `out_bel()` (`slcan.c:297-379,416-417`): either TBS was not free within
20 ms (`s_txTmo`, step 1) or the single-shot frame was not ACKed within 20 ms (`s_txFail`, step 4). Either way
**that SLCAN line's frame is dropped and the host never retries it** (`send()` is fire-and-forget, `:195-200`).
If the dropped line was a DATA frame, the node (this uploader never sends `OP_PROGRESS`, so `s_gapGate` is 0)
takes the legacy resync path (`proto.c:663-685`) and stores the rest 6 bytes early → CRC mismatch at END → **NAK 5
for that copy**. Four BELs = up to four dead copies. Here the ack grid stayed on 64/128/192 after each BEL, so
the dropped line was a PING/BEGIN — but the mechanism is armed.

`Y` (the dongle's `txOk/txFail/txTmo`, `slcan.c:891-906`) would split TBS-timeout from TCS-failure; the uploader
does not read it (`dongleReport()` asks `V P D F` only, `:243`).

### 4.3 The session reopen

`BEGIN refused: NAK_NO_SESSION` (obj #6) → the node's session had expired after **5 s without an in-session
frame** (`SESSION_MS 5000`, `proto.c:78`, `session_tick`, `proto.c:297-324`). The uploader reopened: PING →
IDENT → TARGET → `8B 03 SES_STALE_GEN` (the node stored gen 1089) → bump to **gen 1090** → TARGET → `8B 01` →
UID halves → `8B 00 SES_ACCEPT`. A TARGET aborts a pending transfer on the node (`proto.c:965-979`, noted in the
uploader `:327-345`) — another copy discarded. The expiry itself is a symptom: the node had received *nothing*
for 5 s, i.e. the two ends were running tens of seconds apart in time.

---

## 5. The real throughput ceiling: the dongle's TCP path

`firmware/can_dongle_v1015_rawtx/main/slcan.c`:

```c
static void pump_commands(void)                                    // :914-931
{
    int n = usb_serial_jtag_read_bytes(buf, sizeof(buf), pdMS_TO_TICKS(10));   // :917  blocks up to 10 ms
    ...
}

static void slcan_task(void *arg)                                  // :968-988  prio 10 (dongle_config.h:76)
{
    for (;;) {
        if (s_bridge) pump_bridge();
        else if (xSemaphoreTake(s_outLock, portMAX_DELAY) == pdTRUE) {
            pump_commands();                                       // <-- 10 ms BLOCKING while holding s_outLock
            if (s_netClient < 0) pump_rx();
            maybe_banner();
            out_flush();
            xSemaphoreGive(s_outLock);
        }
        vTaskDelay(1);                                             // 1 ms tick (sdkconfig.defaults:23)
    }
}
```

and the TCP client (`slcan_net_client`, prio 5, `:1001-1059`) takes/releases the **same** `s_outLock` **per SLCAN
line**:

```c
for (int i = 0; i < n; ++i) { … if (c == '\r') { …
    if (xSemaphoreTake(s_outLock, portMAX_DELAY) == pdTRUE) { handle_command(); … }   // :1027  one line per take
    if (outLen) send(cl, s_netOut, outLen, 0);
} }
```

With `CONFIG_FREERTOS_HZ = 1000` (`sdkconfig.defaults:23`):

- `slcan_task` holds `s_outLock` for **≈10 ms per iteration** (the USB read, which times out because nobody is
  typing on the dongle's USB side) and then sleeps 1 ms. The TCP task can only get a line out in that ~1 ms
  window: one raw-sync TX is ≈0.25–0.35 ms of wire time + reply → **2–3 lines per 11 ms ≈ 5 ms per line ≈ 190
  lines/s**.
- **Measured in the log: 5.1 ms per line / 195 lines/s.** Same number.

So the node receives at most ~180 DATA frames/s no matter what the host does, while the host writes ~365. Every
object > ~16 KB runs into the 8 s END window.

---

## 6. What is *not* the problem

| candidate | why it is excluded |
|---|---|
| V4.2 firmware (64-frame ack, NAK rate limit) | acks are status 0 at exactly the 64-frame cadence; no NAKs at all; IDENT minor `0x02`; the failure boundary is object size, not ack cadence |
| the node's main loop | answers 7 duplicate BEGINs in the same millisecond; 64 frames/355 ms is the *dongle's* line rate, and `handle_frame` does a 6-byte copy + a few compares (`proto.c:553-717`) |
| CAN bus / arbitration | no bus error, no gap NAK, no overrun evidence; the stream the node sees is contiguous |
| the session / UID | opened once; the one expiry happened during a 5 s hole in host traffic and was recovered |
| the GUI | it starts the uploader with the defaults and parses its stdout; nothing in the parse broke |

---

## 7. What to do now (bench)

1. **Press "■ cancel upload".** The uploader is still writing into the same queue; leaving it running only builds
   a longer FIFO of stale copies. Closing the socket discards the host-side queue (the dongle's own `recv`
   buffer is 128 bytes, `slcan.c:1005`).
2. Wait ~10 s before any new run (the dongle's link cooldown is 6 s, `lcd-can-v36-upload.js:144`), then press
   **`I` on the node's console** before/after and read `txnom/fovr/ldata/lctl/over/txwmax/irq/polldrn` —
   `txnom > 0` or `txwmax` near 720 would show drops; the clean ack stream suggests none.
3. Check what the node actually holds ("verify node" / doctor): **objects #3 (FNT2) and #6 (FNT2) were very
   probably committed** by the node even though the GUI counted them failed. Object #9 is committed only if one
   complete copy's END arrived — the `BGD1 158904 B` progress suggests one copy was cut short inside its DATA
   loop, so it is not guaranteed.
4. **Fastest way to get the background on the panel today: the PROGRAM lead (COM5).** `lcd-upload-uart.ps1` waits
   on one ack per 64-frame block — V4.2's cadence is exactly its flow control — and the GUI's own estimate for the
   1.2 MB object there is ~4 min at 12 KB/s (vs ~19 min even at the dongle's present 195 lines/s).

---

## 8. Fixes (in priority order)

### H1 — uploader: pace on the node's progress acks instead of the clock (`tools/lcd-can-v36-upload.js`)

- Keep at most **one ack period in flight**: send 64 DATA frames (or 128), then wait until a progress ack whose
  `detail` matches the expected count arrives (timeout ~2 s) before sending the next group. This self-adapts to
  whatever the dongle can do (195 lines/s today, thousands/s after D1) and removes the queue for ever.
- Keep `prime()` only if the "first frame after a quiet gap is dropped" claim is confirmed (it is unsourced,
  `CAN_NAND_TIMING_AND_SYNC_AUDIT.md:424`); at 1 PING / 12 frames it is 8 % of all lines and 25 ms of dead time
  per 12 frames.
- Optional floor while the dongle is unfixed: `--gap` large enough for 12 frames to take ≥ 70 ms (≈160 frames/s)
  — but the server does not forward `--burst/--gap` today (`V42_GUI_COMPATIBILITY_CHECK.md:42-48`).

### H2 — uploader: the END verdict must not accept a progress ack as the answer (`:486-525`)

- If status-0 frames are still arriving, **the transfer is alive**: keep waiting (liveness = acks still coming).
  Only two outcomes are legitimate: `ack(0,0)` **after ≥1 s of silence**, or a status-1 NAK.
- Do not end on the 16th poll with "the last thing I saw" as the verdict.
- Same for BEGIN (`:402-421`): a `0000` only counts once the bus is quiet (or after the leftover is drained, H3).

### H3 — uploader: never retry into a live queue

- Before a retry BEGIN (and before the next object), wait for quiet on `0x2A1` (≥1.5 s). Otherwise every retry
  adds a full copy, poisons the next BEGIN, and can expire the session.
- On a genuine failure use `OP_PROGRESS`/`ABORT` instead of restarting from frame 0; `s_gapGate` + NAK 9 exist on
  the node for exactly this (`proto.c:655-673`).

### H4 — host housekeeping (already open items)

- Forward `--burst/--gap` from `lcd-v36-upload-server.ps1`; add `'Y'` to `dongleReport()` (`V P D F Y`) so a BEL
  is split into TBS-timeout vs TCS-failure; fix the stale "every 16 frames" comments.
- The GUI estimate "~2 min over a dedicated 500 kbit/s CAN bus" for 1.2 MB is wrong for this dongle: 195 lines/s
  × 6 B ≈ **1.1 KB/s → ~19 min** for object #9, ~21 min for the whole pack.

### D1 — dongle: the 20× lever (`firmware/can_dongle_v1015_rawtx/main/slcan.c`)

- Do not call the 10 ms-blocking `pump_commands()` while holding `s_outLock`, and skip the USB side entirely
  while a TCP client owns the stream (`s_netClient >= 0`) — the USB task has nothing to do then.
- Do not take/release `s_outLock` per SLCAN line in `slcan_net_client`: take it once per `recv` chunk and
  coalesce the replies; enlarge `buf[128]` (5.8 lines per recv).
- With those the link is wire-limited (~2 000 frames/s at 500 kbit/s): object #9 ≈ 2 min, the pack ≈ 2.5 min.

---

## 9. Evidence class

| claim | class |
|---|---|
| node emits only 64-frame progress acks, no NAKs, IDENT minor `02` = V4.2 | **proved** by the log bytes (`proto.c:271,506,711-715`) |
| line rate ≈195 lines/s, 5.1 ms/line | **measured** from the log timestamps (§2) |
| uploader writes ≈400 lines/s | **from code** (`:36-38,205,457-476`); not directly timestamped in the log |
| END/BEGIN verdict mis-reads progress acks | **proved** from the log text + code (`:402-421,494-524`) |
| the 195 lines/s ceiling is the dongle's `s_outLock` / 10 ms USB read | **inferred** from `slcan.c:917,968-988,1027` + `sdkconfig.defaults:23`; matches the measured 5.1 ms/line to ~6 %. Not confirmed on the wire — one `Y` read before/after, or a timed `t`-line loop over the socket, would confirm it in a minute |
| objects #3/#6 probably committed on the node | **inferred** from FIFO ordering; check with "verify node"/doctor |

---

## 10. Bench confirmation (user, 2026-12-20, after pressing Cancel)

> "as I cancelled the upload the background picture appeared on node!"

**This closes the loop on §4.1: the node committed object #9 (BGD1 1 229 770 B) while the uploader was still
reporting "failed / retrying".** The queue is FIFO, so a complete copy (BEGIN → 204 962 DATA → END) is delivered
whole and commits; the node only shows it after the commit, and the GUI's host bar was `sent*6` of its own
socket writes, not what the node had accepted.

Consequences for the next run:
- Objects #3 (FNT2 107 769), #6 (FNT2 31 849) and #9 (BGD1) are **on the node now** — "verify node"/doctor should
  confirm them. The remaining objects are the small ones (#10..#20: layouts, small BGD1s, MAP1, SET1, 3 ARR1),
  the size class that committed fine in this log (80 B … 2 110 B).
- **The session reopen (TARGET, gen 1090) did not damage a committed object** — a TARGET only aborts a transfer
  that is still open (`proto.c:1066-1076`); copies that had already received their END stayed committed.
- Re-uploading #9 before the §8 fixes repeat the same 19-minute lag (the node does store it again when its END
  arrives, but the host will again report "retrying").

---

## 11. Protocol audit: BEGIN / END and the 0x2A1 reply

### 11.1 What the node's reply frame actually is

`send_frame(status, detail, payload)` (`proto.c:332-366`): `f[0] = status`, `f[1] = detail`,
`f[2..7] = payload or 0`; `ack(status, detail)` = `send_frame(status, detail, 0)` (`:368-371`).
**There is no request/opcode echo anywhere in the frame** — every 0x2A1 frame is "status + detail (+ 6 bytes)".

Producers of status 0 (ACK) on 0x2A1 (`ack(0` in `proto.c`):

| line | call | answer to | bytes on the wire |
|---|---|---|---|
| `:430` | `ack(0, 0)` | READ finished | `00 00 00 00 00 00 00 00` |
| `:550` | `ack(0, 0)` | **BEGIN accepted** | `00 00 00 00 00 00 00 00` |
| `:682` | `ack(0, want)` | **duplicate DATA frame** | `00 <want> 00 …` |
| `:714` | `ack(0, s_seqExpect)` | **every 64th accepted DATA frame (V4.2)** | `00 <accepted/6 mod 256> 00 …` |
| `:746` | `ack(0, 0)` | **BEGIN2 accepted** | `00 00 00 00 00 00 00 00` |
| `:814` | `ack(0, 0)` | **END committed** | `00 00 00 00 00 00 00 00` |
| `:839` | `ack(0, 0)` | APPLY accepted | `00 00 00 00 00 00 00 00` |
| `:954` | `ack(0, 0)` | ABORT accepted | `00 00 00 00 00 00 00 00` |
| `:978` | `ack(0, 0)` | ARM accepted | `00 00 00 00 00 00 00 00` |

Other statuses: `1` = NAK (detail = code, failures only), `2` = IDENT, `3` = READ data, `5` = PROGRESS
(`send_frame(5, 0, p)` at `:1227`: `d2..d5` = bytes accepted LE, `d6` = transfer open — **only** as the answer to
an explicit `OP_PROGRESS` 0x09 request, `:1199-1229`), `0x8B` = session answer.

**The reply's data is correct** (`detail` = the next sequence the node wants, from `STORE_Uploaded()`, `:708`),
**but it is not self-identifying**: `00 00 00 00 00 00 00 00` has **seven** producers, and the 64-frame progress
ack with `accepted ≡ 0 (mod 256)` (every 4th one in V4.2) is byte-identical to it. That is the protocol-inherent
ambiguity already recorded in `work/v36/host/can-data-ack-correlation-audit.md` §1.3 (`detail 0 is overloaded`) —
and the log shows the production uploader hitting it in both directions:

- **false failure**: the last status-0/1 frame of the 8 s END window is a progress ack (`detail 64/128/192`) →
  *"END: status 0x0 detail 64 - retrying the object"* although the node refused nothing;
- **false success**: if that last frame happens to be a wrapped progress ack (`0000`), the uploader prints
  *"committed (END ACK)"* although the node has not seen the END (≈25 % per attempt on a busy bus);
- **false BEGIN**: `BEGIN answered (+N ms)` fires on any wrapped `0000` in the window while an old stream is
  draining (the +779 / +1891 / +2634 / +5952 / +6660 ms lines of the log).

### 11.2 BEGIN handler (`proto.c:517-551`, `:719-747`)

- Requires a live session (`:521`), else NAK 10; refuses when the *other* carrier owns the open transfer (NAK 7).
- **`STORE_Abort()` at `:549`**: *any* BEGIN — including a retry after a mis-verdict — throws away the object
  being received and restarts at `s_seqExpect = 0`, `s_dataCount = 0`, `s_dataNak = 0` and **`s_gapGate = 0`**
  (`:548`). The V3.6 uploader never sends `OP_PROGRESS`/`OP_ARM`, so the gap gate stays 0 and the node takes the
  legacy "resync and store" path (`:663-685`): one lost DATA frame (a dongle BEL, an overflow) silently shifts the
  stream by 6 bytes and only END's CRC notices (NAK 5).
- The reply is `ack(0,0)` with **no echo of kind/len/CRC accepted**.
- `OP_PROGRESS` right after BEGIN reports `open = STORE_UploadOpen()` = **0**, because `STORE_Begin()` only runs on
  the **first DATA frame** (`s_pendOn`, `:596-637`) — so even the unambiguous status-5 probe cannot confirm a
  BEGIN until the first DATA has landed (then `d6 = 1`, `d2..d5 = 6`).

### 11.3 END handler (`proto.c:749-816`)

- Owner check → NAK 7 (`:756-760`); on CAN a live session and `f[6] == s_ses.id` are mandatory → NAK 11
  (`:771-778`); `f[5] == 1` makes `f[1..4]` the CRC-32 for BEGIN2 objects (`:790-794`); `STORE_End()` rc → NAK
  `1+rc` (5 = CRC/length, 6 = NAND); success → `s_reloadPending`, `g_lastCommitMs`, **`ack(0,0)`** (`:814`).
- The success answer carries **no count, no CRC echo, no opcode** — identical bytes to a BEGIN ack and to a
  wrapped progress ack (§11.1).
- Post-commit the reload runs when the bus is quiet (`:801-809`), which is why a BEGIN sent too early goes
  unanswered (the uploader's settle, `:39-42`).

### 11.4 What the loader does with those frames (`tools/lcd-can-v36-upload.js`)

| where | rule | why it is wrong |
|---|---|---|
| `:417-421` BEGIN | "last status 0/1 frame in the window must be `00 00`" | a wrapped progress ack (or the previous END's ack) satisfies it (§11.1) |
| `:494-524` END | "last status 0/1 frame after ≤16×500 ms; `00 00` → committed, else → retry" | a progress ack (`detail != 0`) is not a refusal; a wrapped `0000` is not a commit |
| `:457-476` DATA | only looks for status 1 at 12-frame boundaries; the final partial burst is never sampled | `detail` — the node's authoritative "next seq wanted" — is never compared with the frame just sent → no flow control at all |
| `uid-core.js:136` | maps `status 5 → 'progress'` | known, but **no host tool ever sends `OP_PROGRESS` (0x09) over CAN** → the one unambiguous probe the protocol already has is unused |

### 11.5 Fix options

**P1 — host-only, no wire change (can be done now)**

1. **Pace on `detail`**: send at most 64 DATA frames (one ack period), then require a status-0 frame whose
   `detail == (accepted_expected mod 256)`. A status-0 that does not advance `detail` is a leftover → ignore.
   This is the node's real flow-control signal and it removes the queue (§2).
2. **BEGIN**: drain to quiet (≥1.5 s without a 0x2A1 frame) *before* sending BEGIN; accept `ack(0,0)` only after
   that quiet. Unambiguous confirm (optional): send the first DATA frame, then `OP_PROGRESS` and require
   `status 5, d6 = 1, d2..d5 = 6`.
3. **END**: accept `ack(0,0)` only when it is the **first** status-0/1 frame after ≥1 s of silence **and** the last
   progress ack consumed showed `detail == frames_sent mod 256`. A continuing ack stream = "still draining", not a
   failure. Never re-BEGIN before quiet.
4. Delete the "last frame in the window" verdicts.

**P2 — wire change for V4.3 (recommended; backwards compatible; no length change)**

- `ack()` frames carry zeros in `d2..d7` today. Put the answered opcode in **`d7`** (`0x02` BEGIN, `0x03` DATA
  progress/duplicate/refusal, `0x04` END, `0x05` APPLY, `0x06` READ, `0x07` ABORT, `0x0A` ARM). IDENT/READ/PROGRESS
  keep their payload; only status 0/1 gain the echo. Old hosts read `d0/d1` only → unaffected; the loader can then
  attribute every frame exactly (`00 00 … 04` = END, `00 00 … 02` = BEGIN, `00 kk … 03` = a DATA ack).
- Alternative (bigger): answer the periodic ack with **status 5** (accepted bytes LE + open) instead of
  status 0/detail. Cleaner, but it changes the serial host's `Receive-Ack` contract (`lcd-upload-uart.ps1` waits on
  the 64-frame ack) → more review.






