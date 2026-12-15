# Investigation — V3.3 CAN UID session failure

**Status:** source inspection complete. No production file was modified, nothing was built or flashed,
and no frame was transmitted while producing this document.

**Tree under inspection:** `firmware_2/` (V3.3 baseline). Every reference below is
`firmware_2/app/<file>:<line>` in that tree.

**Observation being explained** (from the bench, restated, not re-tested):

| link | TARGET `0x0B` | UID_LO `0x0C` | UID_HI `0x0D` | result |
|---|---|---|---|---|
| UART 921 600, 0xA5 framing | `8B 01` SES_UID | — | — | `8B 00` SES_ACCEPT, then BEGIN ACK |
| CAN 500 kbit/s, `t2A0` | `8B 01` SES_UID, console `target: tag hit, uid halves wanted` | no answer | no answer | BEGIN → NAK 10 |

---

## 0. Headline result — this is a proof, not a hypothesis

Both carriers run **the same handler** on **the same 8 bytes**:

```c
/* proto.c:1297-1306  — the CAN carrier */
if (id == ID_UP)                       /* ID_UP = 0x2A0, proto.h:12 */
{
    s_srcCan = 1;
    handle_frame(data);                /* no DLC test, no opcode filter */
    s_srcCan = 0;
    return 1;
}

/* proto.c:1876-1881  — the UART/USB carrier */
s_buf[s_count++] = b;
if (s_count == 8)
{
    s_inFrame = 0;
    handle_frame(s_buf);               /* s_srcCan stays 0 */
}
```

Inside `handle_frame()` the two UID cases are **carrier-independent** except at one single point,
`uidHave == 3` (`proto.c:1023-1062`), which consults `session_net_ok()` (`proto.c:157-160`). Every
branch of that block **sends an answer**:

| condition | line | answer |
|---|---|---|
| `!session_net_ok() \|\| !s_ses.netAllow` | 1028-1036 | `ack(STS_SESSION, SES_NET)` = `8B 04` |
| `UID_Matches()` | 1037-1050 | none yet — `SES_PENDING`, then `PROTO_ServiceSession()` answers |
| `PROTO_ServiceSession()` success | 2055 | `8B 00` |
| `PROTO_ServiceSession()` write fails | 2047 | `8B 06` |
| deadline expired before persist | 2026-2031 | session dropped, console line, **no bus answer** |
| uid mismatch | 1051-1061 | `8B 02` |

The only silent paths are the two guards **before** the halves are stored:

```c
/* proto.c:1002-1010 */
if (s_ses.state != SES_NONE || f[7] != s_ses.id)
    return;                                   /* silent */

/* proto.c:1011-1018 */
if ((int16_t)(msTimer - s_ses.deadline) > 0)
    return;                                   /* silent */
```

At the moment the halves arrive, `s_ses.state == SES_NONE` and `s_ses.id == sid` were both set by the
TARGET that was answered 120 ms earlier (`proto.c:956-963`), and `SESSION_MS = 5000`
(`proto.c:75`) cannot have expired. So **if the halves had reached `handle_frame()`, one of them would
have stored its bit and the pair would have produced an answer.** No answer was produced.

> **Conclusion A:** on the CAN carrier the UID_LO/UID_HI frames never reach `handle_frame()`.
> The loss is upstream — in the dongle's transmit path, the bxCAN receive path, or the node's
> software receive ring. It is **not** a validation, session-state, tag, UID-byte-order or
> carrier-policy difference, because none of those can be silent here.

This also disposes of the most attractive wrong answers:
* not the acceptance filter — `FR1 = FR2 = 0` with mask mode means **accept everything** (`ican.c:300-307`);
* not the opcode — `0x0B` and `0x0C` travel on the same id, same DLC, same handler;
* not `s_srcCan` — the only use is `session_net_ok()`, and its failure answers `SES_NET`;
* not the rate gate — TARGET answered `SES_UID` rather than `SES_NET`, which is only reachable when
  `ICAN_Rate() == CAN_PROG_KBPS` (`proto.c:908-910`), i.e. the cell is at exactly 500 kbit/s.

---

## A. Exact CAN command path, stage by stage

| # | stage | source | what it does | rejection / loss condition |
|---|---|---|---|---|
| 1 | host to dongle, SLCAN parser | `can_dongle_v2/main/slcan.c:292` (outside this tree) | `if (twai_transmit(&msg, pdMS_TO_TICKS(20)) == ESP_OK) out_ch('\r'); else out_bel();` | **BEL** when no TX slot frees within 20 ms. The host sees `\r` or `\a`, never a CAN event, so a refused frame is invisible to the node and to every CAN counter. |
| 2 | ESP32 TWAI transmit | dongle firmware (outside this tree) | TX queue with auto-retransmit | a frame can wait behind an unacknowledged one; the node cannot detect a frame that never left the dongle |
| 3 | STM32 bxCAN receive | `ican.c:300-311` | CAN1 on PB8/PB9; `FS1R &= ~1` (32-bit scale), `FM1R &= ~1` (mask mode), `FR1 = FR2 = 0` so **accept everything**; `FMPIE0` set; `USB_LP_CAN1_RX0_IRQn` at priority 1 | none for our frames. **ACK is produced in hardware before the filter** (`ican.c:363-378`), so "the node ACKs" never proves delivery. |
| 4 | FIFO0 (3 mailboxes) | hardware | holds up to 3 frames | overrun (`FOVR0`) if not drained within 3 frames. **No overrun counter exists in this tree**: `s_rxFrames` counts only frames successfully drained (`ican.c:408-409`). |
| 5 | RX0 interrupt | `ican.c:481-486` | `s_irqCount++`, `USB_IrqHandler()`, `fifo_drain()` | vector shared with USB low-priority events (`ican.c:478-480`); `ICAN_RxIrqSeen()` (`ican.c:545-548`) reports whether it ever ran |
| 6 | `fifo_drain()` | `ican.c:383-443` | copies RIR/RDTR/RDLR/RDHR; `id = rir >> 21`; `dlc = rdtr & 0x0F` clamped to 8; 8 data bytes from RDLR/RDHR; push; `RF0R |= RFOM0`; loops while `FMP0` | correct for standard frames with IDE = 0, which is what the dongle sends; no loss and no mangling inside |
| 7 | software ring insert | `ican_ring.c:13-40` | 31 usable slots (`ICAN_RING_QLEN = 32`, one reserved) | **the only silent loss on the node side:** full **and `f->id == 0x2A0`** means the *arriving* frame is discarded and `lost++` (`ican_ring.c:25-31`). Any other id replaces the newest queued frame (`ican_ring.c:36-39`). UID_LO/UID_HI are `0x2A0`, so they take the **drop** branch. |
| 8 | `ICAN_Pop()` | `ican.c:557-570` | pops one frame, copies id/dlc/8 bytes | none (consumer side is lock-free) |
| 9 | `PROTO_PollCan()` | `proto.c:1943-1946` | `ICAN_Service();` then `while (ICAN_Pop(&id,data,&dlc)) PROTO_OnFrame(id,data,dlc);` | draining stops when the ring is empty; nothing else consumes the ring here |
| 10 | `PROTO_OnFrame()` | `proto.c:1138-1306` | bumps `g_canFrames`/`s_canLastMs`; `0x7E0` discovery and doctor branches; then `id == ID_UP` gives `s_srcCan = 1; handle_frame(data); s_srcCan = 0;` (`proto.c:1297-1306`) | **no DLC test and no opcode filter** on the `ID_UP` path |
| 11 | `handle_frame()` | `proto.c:391-395` | `switch (f[0])` | unknown opcode falls to `default:` and is ignored silently; `0x0C`/`0x0D` are explicit cases |
| 12 | `case OP_UID_LO / OP_UID_HI` | `proto.c:980-1021` | silent guard (`state != SES_NONE \|\| f[7] != s_ses.id`), silent guard (deadline), then store 6 bytes and OR the `uidHave` bit | the two silent returns of §0, both provably not taken on arrival |
| 13 | `uidHave == 3` | `proto.c:1023-1062` | net gate, `UID_Matches()`, move to `SES_PENDING` | every branch answers; only the later persist timeout is silent |
| 14 | `SES_PENDING` to `SES_OPEN` | `proto.c:2019-2057`, called from `main.c:593` | `CFG_SetGen()`, then `SES_OPEN` and `8B 00` | `CFG_SetGen` failure gives `8B 06`; deadline gives a drop plus a console line only |

### Code that can consume queued frames before the protocol handler

| routine | source | effect |
|---|---|---|
| `ICAN_LoopbackTest()` | `ican.c:757-766` | **`while (ICAN_Pop(&rid, rdata, &rdlc));` empties the software ring**, then puts the cell into loopback (`BTR |= 0x80000000 | 0x40000000`, `ican.c:774`) and restores BTR afterwards |
| `ICAN_TestAck()` | `ican.c:665-715` | loads mailbox 0 directly and waits up to 20 ms; does not touch the ring |
| `ICAN_Service()` | `ican.c:521-541` | drains **FIFO0**, not the ring: safe, idempotent, PRIMASK-serialised |
| `MENU_Run()` | `menu.c:239` calls `PROTO_PollCan()` on every pass of the menu loop | keeps the ring drained while the menu is open: safe for the receive path (but see §E4) |

One of the two - `ICAN_LoopbackTest()` - is reachable only from the console (`K`, the CAN self-test).
**If `K` runs while a session is being opened, the UID halves can be drained by the self-test instead of
by the protocol handler** - a situational but real way to lose exactly these two frames.

---

## B. UART vs CAN — what is actually different (Investigation C)

| aspect | UART / Mini-USB | CAN 500 kbit/s | carrier-specific? |
|---|---|---|---|
| entry point | `proto_byte()` `proto.c:1452`, calls `handle_frame(s_buf)` at `:1880` | `PROTO_OnFrame()` `proto.c:1138`, calls `handle_frame(data)` at `:1303` | **yes — the only structural difference** |
| framing | `0xA5` + 8 bytes; a partial frame goes stale after 50 ms (`proto.c:1963-1967`) | bxCAN FIFO0 (3 deep) to `fifo_drain()` to a 31-slot ring | yes (loss characteristics differ) |
| `s_srcCan` | stays 0 | set 1 around the one call, `proto.c:1302-1304` | yes |
| DLC validation | none needed: exactly 8 bytes accumulate (`s_count == 8`) | `dlc = rdtr & 0x0F`, clamped to 8 (`ican.c:394-396`); **`handle_frame()` never receives `dlc`**, so a short frame is handled with zero-filled tail bytes | no effect on 8-byte frames |
| sid extraction | `f[7]` (`proto.c:1002`) | same code | **no** |
| UID byte order | `uid[base+i] = f[1+i]`, `base = (f[0]==OP_UID_LO) ? 0 : 6` (`proto.c:984`, `:1020`) | identical | **no** |
| tag comparison | `tag = f[1] \| f[2]<<8 \| f[3]<<16 \| f[4]<<24` against `UID_Word(0)` (`proto.c:875-881`, `uid.c:38-50`) | identical | **no** |
| session state machine | `session_alive/touch/drop`, `SES_NONE/PENDING/OPEN` — one shared instance (`proto.c:96-97`, `:162-234`) | identical | **no** |
| generation handling | `s_lastGen`, `GEN_Newer()`, `CFG_SetGen()` — one shared path (`proto.c:928-939`, `:2044`) | identical | **no** |
| rate gate | short-circuited by `!s_srcCan` (`proto.c:159`), always allowed | `ICAN_Rate() == 500` required at TARGET (`:908-910`) **and again** at activation (`:1028-1036`) | yes, but its failure **answers `SES_NET`** |
| required ordering or delay | none: `SESSION_MS = 5000` (`proto.c:75`) is the only deadline; no inter-frame minimum | same | **no** |
| ownership of an open transfer | `s_srcCan == s_xferCan` (`proto.c:207-210`) | same rule, mirrored | irrelevant before BEGIN |
| answer path | `send_frame()` writes **all three** carriers: CAN `ID_DOWN`, UART `0xA5`, USB (`proto.c:242-271`) | identical | no |

**B conclusion.** The two carriers invoke the same session functions with the same byte layout, the
same tag arithmetic and the same byte order. Exactly **one** carrier-specific rule can refuse a UID
phase - the 500 kbit/s gate - and it answers `SES_NET` rather than staying silent. The asymmetry
therefore cannot originate at `handle_frame()` or below; it must originate where the carriers differ
*before* that call, i.e. in transport.

One useful side effect of `send_frame()`: an answer to a CAN request is also emitted on UART and USB,
so a console capture sees the same `8B xx` bytes. A CAN-side session attempt is therefore observable
on COM5 without a CAN analyser.

---

## C. Queue behaviour, answered from this tree (Investigation B)

**C1. Does the receive ring drop the newest or the oldest when full?**
Neither, and the two cases are deliberately different (`ican_ring.c:13-40`):

* `0x2A0` (which is what UID_LO/UID_HI are): the **arriving** frame is discarded,
  `return ICAN_RING_DROPPED`, `lost++`. Nothing already queued is touched, so the byte stream the
  uploader is sending keeps a tail hole that go-back-N can repair.
* any other id: the **newest queued** frame is replaced in place, head and tail untouched
  (`ican_ring.c:36-39`), so the frame that just arrived survives.

The oldest queued frame is never dropped in either branch.

**C2. Is FIFO0 drained correctly?**
Yes. `fifo_drain()` (`ican.c:383-443`) performs the bxCAN read/release handshake in the right order -
copy RIR/RDTR/RDLR/RDHR, then `RF0R |= RFOM0` - and loops while `FMP0` is set. Two potential readers
are serialised: the ISR cannot preempt itself, and the loop-side `ICAN_Service()` masks interrupts
around the drain and restores the *saved* PRIMASK (`ican.c:488-541`). The documented hazards
(duplicate copy, released slot, double head advance) are all covered by that model (`ican.c:445-474`).

**C3. Can anything consume frames before the protocol handler?**
Only the console self-test: `ICAN_LoopbackTest()` drains the ring with
`while (ICAN_Pop(&rid, rdata, &rdlc));` (`ican.c:766`). `ICAN_TestAck()` uses mailbox 0 and does not
read the ring; `ICAN_Service()` drains FIFO0 only. In the normal path nothing else consumes.

**C4. Is an overflow counted?**
Partly, and this is a real instrumentation gap:

| overflow | counted? | where |
|---|---|---|
| software ring | yes, saturating | `r->lost` (`ican_ring.c:28-29`, `:37-38`), read via `ican_ring_lost()` |
| ring, per frame, with detail | only under `DIAG_TRACE` | `s_qDrops`, `[Q] FULL - dropped id=… b0=…` (`ican.c:427-435`, `:98-105`) |
| **FIFO0 overrun (`FOVR0`)** | **no counter anywhere** | `s_rxFrames` counts drained frames only (`ican.c:408-409`) |
| dongle TX refusal (BEL) | not visible to the node at all | dongle only (`slcan.c:292`) |

**C5. Can UID_LO and UID_HI be lost when transmitted close together?**
Yes, but the mechanisms are narrower than "close together" suggests:

1. **Ring full.** Both are `0x2A0`, so both take the *drop arriving* branch. The ring is 31 deep and an
   8-byte standard frame at 500 kbit/s occupies the wire for ~120 bits (~0.24 ms), so **31 slots are
   filled in roughly 7-8 ms of full-rate traffic**. The main loop therefore only has to be blocked for
   ~8 ms for the ring to start refusing upload frames - and a repaint blocks for *hundreds* of
   milliseconds (`main.c:571-584`), as does a NAND page program / settings append.
2. **Dongle TX refusal.** `twai_transmit(..., pdMS_TO_TICKS(20))` returns non-OK when no TX slot frees in
   20 ms and the frame is dropped with a BEL to the host (`slcan.c:292`). That is outside this tree but
   it is the one stage where a closely-spaced second frame has a *bounded* window to fit into.
3. Nothing in the node's own receive path is timing-sensitive between the two frames: `SESSION_MS` is
   5000 ms (`proto.c:75`) and there is no inter-frame minimum.

**C6. Can a CAN diagnostic or console routine consume queued frames?**
Yes: the `K` self-test, as in C3. No other routine does.

### The quantitative consequence

For our specific bench observation (TARGET answered, then LO immediately and HI 120 ms later, both
lost) the ring-full story requires the ring to have been full *before* the halves arrived, i.e. the
main loop had already been blocked. That is possible, not proven. The dongle-side path, by contrast,
needs no node-side condition at all. This is why the ranking in §F puts the dongle and the ring ahead
of everything else, and why the instrumentation in §D is built to separate them in one run.

---

## D. Minimum diagnostic instrumentation (Investigation D)

Most of it **already exists** and only needs a build with `-Define DIAG_TRACE=1`. Nothing in this
document was built or flashed.

| existing trace | source | tells you |
|---|---|---|
| `[RX] id=2A0 dlc=8 d=0C …` | pushed `ican.c:406-412`, printed `:108-119` | the frame **left FIFO0** - the dongle and the hardware delivered it |
| `[Q] FULL - dropped id=2A0 b0=0C` | `ican.c:427-435`, printed `:98-105` | the frame reached the node and the **ring refused it** |
| `[DIAG] rx= qfull= qmax= txok= txfail= lost=` | header `ican.c:27-33` | aggregate loss, and `qmax` = ring high-water mark |
| `[DISP] id=2A0 dlc=8 op=0C st=0 sid=01 gen=… have=…` | `proto.c:1151-1168` | the frame reached **`PROTO_OnFrame`**, with the session state at that instant |
| `[UID_LO] handler entered`, `REJECTED_STATE`, `REJECTED_SESSION` | `proto.c:985-1000`, `:1004-1009` | **which of the two silent guards fired** |
| `[UID_LO] DISPATCHED (half stored, have=1)` | `proto.c:1067-1068` | the half was stored |
| `[UID] ACCEPTED - DISPATCHED to PROTO_ServiceSession` | `proto.c:1048` | the 96-bit match happened |
| `target: session open (uid confirmed, generation persisted)` | `proto.c:2056` | the write landed and the ACCEPT was sent |
| `target: confirm timed out before persist - no session` | `proto.c:2029` | `SES_PENDING` expired without a write |
| `[TX] queued id=2A1 …` / `[TX] DROP …` | `ican.c:622-629`, `:652-654` | the answer was loaded, or every mailbox was busy |
| `ICAN_RxIrqSeen()` / `ICAN_RxByPollSeen()` | `ican.c:545-555` | which receive path is carrying the traffic |

### Decision table

| what appears | conclusion |
|---|---|
| no `[RX]` for the half | the frame **never reached FIFO0**: dongle TX refusal (BEL at the host), wrong rate, or the cell not in normal mode |
| `[RX]` **and** `[Q] FULL` | received, then **ring full** - the main loop was blocked for >~8 ms (repaint, NAND page program, settings append) |
| `[RX]`, no `[Q]`, no `[DISP]` | should be impossible (`PROTO_PollCan` pops to empty); if seen, the frame was consumed by `ICAN_LoopbackTest` (`K`) or the poll stopped running |
| `[DISP] op=0C`, no `[UID_LO] handler entered` | a **silent guard** fired: `state != SES_NONE` or `f[7] != sid` |
| `[UID_LO] DISPATCHED (have=1)`, no `[DISP] op=0D` | the **second** half was lost - the same transport analysis, one frame later |
| `[UID] ACCEPTED`, no `target: session open` | `CFG_SetGen` did not complete |

### Three counters that do not exist yet (proposal only — **not implemented**)

1. **`fifoOverruns`** — read/clear `CAN1->RF0R & CAN_RF0R_FOVR0` in `ICAN_Service()` and in the ISR,
   printed beside `rx=`. Today a FIFO0 overrun is indistinguishable from a frame that never arrived,
   which is the single biggest blind spot (C4).
2. **`opUidLo` / `opUidHi`** — incremented inside `case OP_UID_LO / OP_UID_HI` in `proto.c`
   **before** the silent guards, printed in the console self-report. This is the only gap left between
   "popped" and "one of the two silent returns".
3. **`maxPollGapMs`** — high-water mark of the interval between two consecutive `PROTO_PollCan()`
   calls. `qmax` shows how full the ring got; this shows **why**. It is the measurement that confirms
   or kills the ring-full hypothesis, in two lines inside `PROTO_PollCan()`.

Free of charge: `ican_ring_lost()` (`ican_ring.c:57-59`) exists and is not printed anywhere in the
current self-report.

---

## E. Generation persistence — exact call sequence (Investigation E)

### E1. What the code does

`CFG_SetGen()` (`config.c:465-494`), reached only from `PROTO_ServiceSession()` (`proto.c:2044`):

1. `gen == 0` → `-1` immediately (`config.c:469-470`); 0 is reserved for "never targeted" (`gen.h:51-55`).
2. `s_otaGenValid && s_otaGen == gen` → return `0` **without writing** (`config.c:471-472`). A retried
   TARGET with the same generation therefore costs no flash wear.
3. otherwise `cfg_free_slot()` (`:474`); when the log is full: `CFG_Save()` (erase the page and write the
   settings record back), then re-write the **scene** record, then re-find a slot (`:475-486`).
4. `gen_write_next(gen)` (`:488`); on failure → `-1` with **RAM untouched** (`:489`, and the contract is
   stated at `:461-464`).
5. only then `s_otaGen = gen; s_otaGenValid = 1;` (`:491-492`).

### E2. The five questions, answered

| question | answer | evidence |
|---|---|---|
| Can repeated calls fill the settings page? | **Yes, eventually.** The log holds 256 records (`config.c:453-455`); the next append triggers one erase + rewrite cycle. That is a wear event and a multi-millisecond blocking operation, **not** a lock-out. | `config.c:474-486` |
| Is persistence called more than once per session? | **No.** `PROTO_ServiceSession()` returns unless `state == SES_PENDING` (`proto.c:2023-2024`) and flips to `SES_OPEN` immediately after the write (`:2053`). A repeated TARGET with the same generation short-circuits at `config.c:471`. | `proto.c:2019-2057` |
| Can a failed append leave the configuration subsystem unavailable? | **No global "config disabled" state exists.** `CFG_SetGen` returns `-1` and leaves RAM as it was. The one sharp edge: if `CFG_Save()` succeeds but the scene rewrite fails (`:482-483`), the page has been erased and the function still returns `-1` - settings survive, the scene record may not, and the node returns to the default screen on the next boot. | `config.c:461-494` |
| Can `SES_GEN_FAIL` occur after an apparently successful session? | **Not for the same generation.** The ACCEPT is sent only after the write succeeded (`proto.c:2052-2055`); `SES_GEN_FAIL` is the other branch (`:2046-2049`). A *later* session with a new generation can fail (full page + failing erase). | `proto.c:2044-2056` |
| Does the protocol keep servicing CAN if persistence fails? | **Yes, unconditionally.** `PROTO_PollCan()` (`proto.c:1922-1947`) never consults the config layer; the only consequence of a failure is the dropped session and the `8B 06` answer. | `proto.c:1922-1947` |

### E3. The "protocol went quiet after a successful UART session" report

This can be settled from source without new measurements, because of one chain:

* the 1 Hz `v3.3 alive` beacon is printed through `UART_Debug` (`proto.c:660`), and
  `UART_Debug()` **returns immediately when `PROTO_IsBusy()`** (`uart.c:82-92`);
* `PROTO_IsBusy()` is `STORE_Busy() || s_pendOn` (`proto.c:1982-1985`).

The heartbeat kept arriving, so `PROTO_IsBusy()` was **false** at those moments, so `s_pendOn == 0` and
the store was idle. The node was therefore **not** stuck in a transfer, not waiting on a NAND write,
and not blocked in the config layer.

> **Conclusion E:** generation persistence is **not** the cause of the post-session silence. With
> `s_pendOn == 0` the protocol still answers everything that needs no session (PING, doctor,
> discovery), and `BEGIN` would answer `NAK 7`/`NAK 10` rather than nothing. The silence is again in
> the receive path, exactly as in §0.

One related timing fact worth recording, because it will bite any CAN upload: a session dies after
`SESSION_MS = 5000` of *no in-session frame* (`proto.c:75`, `:162-172`), and `session_tick()` then
aborts the transfer that session owned (`proto.c:217-234`). A host pacing gap above 5 s silently kills
the session mid-transfer.

### E4. A second, source-verified silent path — the confirm during a menu visit

Not the cause of the CAN observation (the console never printed `target: uid confirmed…`, so the pair
never completed), but it belongs in this audit because it produces the same *external* signature -
"TARGET answered, then nothing" - and because it is the only remaining silent branch in the session
lifecycle:

* `PROTO_ServiceSession()` is called from exactly one place, `main.c:593`, inside the main loop block;
* while the panel menu is open the CPU is inside `MENU_Run()`, a blocking loop that services CAN
  (`menu.c:239`) but never returns to `main.c:593`;
* so a confirm that arrives during a menu visit reaches `SES_PENDING` and **stays there**;
* after `SESSION_MS = 5000` the deadline branch (`proto.c:2026-2031`) drops it **without any bus
  answer** - "as if the confirm had never arrived" (`proto.c:2015`).

This is already recorded on the firmware side
(`firmware_2/docs/stage3-discovery-and-generation.md:264-266`). Two consequences for the bench:

1. a node left with its menu open cannot complete a session at all, and the host sees precisely
   "TARGET answered, halves unanswered, BEGIN → NAK 10";
2. the distinguishing evidence is the console: with a menu open the line
   `target: uid confirmed, waiting for the generation to persist` **does** appear (both halves landed),
   whereas in our CAN observation it did not. That single line separates E4 from the transport loss in
   §F.

### Addendum for the diagnostic run (§G)

Because of E4, the §G run must state the panel state: the menu closed and the demo loop not running.
Otherwise "no ACCEPT" is ambiguous between a lost half and a menu-blocked service routine.

---

## F. Diagnosis, ranked by evidence

| rank | cause | where | evidence | confidence | how to confirm |
|---|---|---|---|---|---|
| 1 | **Dongle transmit path drops the frame** | `can_dongle_v2/main/slcan.c:292` and the TWAI queue above it (outside this tree) | the only stage with *measured* fragility on this bench: four SLCAN commands written back-to-back produced **one** echo, so the dongle's own input/queue path loses closely spaced commands; and a refused `twai_transmit` is a **BEL to the host, invisible to the node and to every CAN counter** | high that a silent loss path exists; medium that it is *the* cause here | host side: check whether each half's `t` command returns `\r` or `\a`; node side: `[RX]` absent for that half |
| 2 | **Software ring full: `0x2A0` frames dropped on arrival** | `ican_ring.c:25-31` | the **only silent drop inside the node's receive path**; 31 slots at 500 kbit/s fill in ~7-8 ms and a repaint blocks hundreds of ms (`main.c:571-584`) | medium-high for uploads in general, medium for this two-frame case (requires the ring to have been full *before* the halves arrived) | `[Q] FULL - dropped id=2A0 b0=0C` plus `qmax`; add `maxPollGapMs` (§D) |
| 3 | **FIFO0 overrun** (3-deep hardware FIFO) | `ican.c:383-443`; `RF0R & FOVR0` | needs both the ISR and the loop-side service starved for ~0.7 ms; today **unmeasurable** because nothing counts `FOVR0` | low-medium as a cause, but a genuine blind spot | add `fifoOverruns` (§D) |
| 4 | **Console `K` self-test drained the halves** | `ican.c:757-766` | `ICAN_LoopbackTest()` empties the ring and briefly puts the cell into loopback | low (situational: console activity must overlap the session) | `[RX]` present, no `[Q]`, no `[DISP]`, and a `K` in the console log |
| 4b | **Confirm arrives while the panel menu is open**: `SES_PENDING` is never serviced, the deadline drops it with no answer | `PROTO_ServiceSession` is called only from `main.c:593`; `MENU_Run()` blocks there and only services CAN (`menu.c:239`); timeout at `proto.c:2026-2031` | source-verified and already recorded at `firmware_2/docs/stage3-discovery-and-generation.md:264-266`; **excluded for this observation** because the console never printed `target: uid confirmed, waiting for the generation to persist` | low here, high as a general trap for any bench run with the menu open | record the panel state during the run; the console line above separates it from a transport loss |
| 5 | ~~Session / tag / UID / ordering / rate rejection~~ | `proto.c:980-1062`, `:2019-2057` | **excluded** by §0: every branch below the guards answers, and the guards provably were not taken | - | - |
| 6 | ~~Carrier-specific validation difference~~ | `proto.c:1297-1306` vs `:1876-1881` | **excluded** by §B: same `handle_frame`, same bytes; only `s_srcCan` differs and its single use answers `SES_NET` | - | - |
| 7 | ~~Generation persistence / config lock-out~~ | `config.c:465-494` | **excluded** by §E: no disabled state, the protocol loop is independent of the config layer, and the heartbeat proves `s_pendOn == 0` | - | - |

**One sentence:** the CAN session failure is a *transport* loss of two specific frames following a
TARGET that was itself delivered, and the only two places in the whole chain that can lose those frames
silently are the dongle's TX path and the node's 31-slot `0x2A0` drop-on-full policy.

---

## G. Proposed minimal diagnostic build (design only — nothing built or flashed)

No production code change is needed for the first round: **compile the existing tree with `DIAG_TRACE`
defined** (the documented knob is `build.ps1 -Define NAME=VALUE`, see `uart.h:24`), which enables every
trace in §D - `[RX]`, `[Q] FULL`, `[DISP]`, `[UID_LO]/[UID_HI] handler entered`, `REJECTED_STATE`,
`[UID] ACCEPTED`, `[TX] queued/DROP` - with the "the ISR never prints" discipline already built into
`ican.c:11-36`.

**Run:** console capture on COM5 at 921 600 (`DtrEnable = true`, no reset pulse), then one CAN session
attempt from the host: TARGET, then UID_LO, then UID_HI, halves spaced several hundred milliseconds
apart, repeated a few times.

**Read it in this order:**

1. `[RX] id=2A0 … d=0C` present for both halves?
   * **absent** → rank 1: the frame never reached the node. Go to the dongle (and check whether the
     host saw `\r` or `\a` for that command).
   * **present** → continue.
2. `[Q] FULL` for `b0=0C`/`b0=0D`? → rank 2, ring full; `qmax` and `maxPollGapMs` quantify it.
3. `[DISP] … op=0C` present? **absent** → the ring was emptied by something else (rank 4) or the poll
   stopped running.
4. `[UID_LO] handler entered` present? **absent** while `[DISP] op=0C` is present → a silent guard; the
   trace says which one.
5. `[UID] ACCEPTED` then `target: session open`? If the first appears without the second, the flash
   write path is the subject - and only then is §E worth re-opening.

**Acceptance criterion for whichever fix follows:** two UID halves arriving 120 ms apart on CAN at
500 kbit/s always complete the pair (`SES_ACCEPT` visible on the bus within 1 s), and BEGIN is then
acknowledged - 20 out of 20 repeats, with no UART session involved.

---

## H. The last known-good CAN upload — how it worked, and what broke it

**Which upload succeeded.** Not this tree. `firmware_2/README.md:8` states it plainly:

```
firmware/     V2.56  field + bench, graphics upload over CAN proven, 22-object pack in NAND
firmware_2/   V3.2   same graphics protocol byte for byte + UID identity, seeded discovery,
                     96-bit targeting with a generation that is persisted before it is acknowledged
```

So the working CAN upload ran on the **V2.56 line** (`firmware/app/proto.c`). On the V3.3 node on the
bench, the only session that ever reached `SES_OPEN` in this effort was opened **over UART**; every CAN
attempt stopped at `SES_UID` and then `NAK 10`.

### H1. The sequence that worked (V2.56)

| step | frame | what the node did | source |
|---|---|---|---|
| 1 | `C`, `S6`, `O` on the dongle | SLCAN close, 500 kbit/s, open | host side |
| 2 | `0x2A0` `01 00…` | `send_frame(2,0,ident)` — IDENT *before* any console work | `firmware/app/proto.c:133-156` |
| 3 | `0x2A0` `02 kind len16 crc32` | **BEGIN with no session at all**: set `s_pendOn/Kind/Len/Crc`, `s_seqExpect = 0`, `STORE_Abort()`, `ack(0,0)` | `firmware/app/proto.c:158-169` |
| 4 | `0x2A0` `03 seq d0..d5` | first DATA opens the object (`STORE_Begin`), **acks before the NAND write** | `firmware/app/proto.c:171-200` and the B11 note |
| 5 | … 12 DATA frames per 4 ms … | fire-and-forget bursts, acks drained but not awaited; gap repaired by resync (V2.13) or `OP_PROGRESS`/`OP_ARM` (V2.56) | `tools/lcd-upload.js:241-287` |
| 6 | `0x2A0` `04 00…` | `STORE_End()` → verify + commit → `ack(0,0)`, the log line `END -> ACK (committed)` | `tools/lcd-upload.js:296-308` |
| 7 | `0x2A0` `05 01` | APPLY the active layout | `tools/lcd-upload.js:316` |

**Measured on this bench, v2.46 node, 500 kbit/s** (`tools/lcd-upload.js:251-257`):

```
1625 B sent in 0.3 s = 6.2 KB/s (1054 frames/s, 0 NAK) ... END -> ACK (committed)
12 frames per 4 ms  (= 3000 frames/s offered)
```

and the V2.9 acceptance recorded `every FNT1 ends in ACK (committed) - no NAK 3` for the 18 587 B font
(`docs/lcd-node-v2.9-milestone.md:65`). The hard part of that upload was never the session - it was
keeping the byte stream intact: `docs/lcd-node-can-upload-diagnosis.md:36-48` lists the eleven defects
(B1-B11) that had to be fixed first, including the ack-before-NAND rule (B11) and the ack-parser DLC
bug (B1) which is the very bug this audit's `[RX]`/`[DISP]` trace is designed to catch.

### H2. The four things V3.x inserted, and where each one is enforced

| addition | V2.56 | V3.3 | ref |
|---|---|---|---|
| BEGIN needs a confirmed session | none | `if (!session_alive()) { ack(1, NAK_NO_SESSION); return; }` | `proto.c:426-433` |
| DATA needs a live session (CAN only) | checked only "an object is open" | `if (s_srcCan && !session_alive())` → refuse | `proto.c:463-475` |
| END carries the session id | no sid field at all | over CAN `f[6]` must be non-zero and match, else `NAK 11` | `proto.c:648-664` |
| a session exists at all | - | TARGET tag, then all 96 UID bits, at exactly 500 kbit/s | `proto.c:863-1071`, `:908` |

That is the whole difference: the V2.56 host and node agreed on a **stateless** upload, and V3.x made it
**stateful per node**. The V2.x uploader (`tools/lcd-upload.js`) is therefore structurally incomplete
for a V3.3 node: it has no TARGET, no UID_LO/UID_HI and no sid on END.

### H3. What this changes in §F

The historical measurement is strong evidence about the *transport*: **this same dongle, this same pair
and this same node design carried 12-frame DATA bursts at 500 kbit/s with zero NAKs**, thousands of
frames per object. So the wire, the transceiver, the bxCAN receive path and the ring can all carry
back-to-back `0x2A0` frames at rate.

That lowers the prior on §F rank 1 (dongle TX refusal) as a *general* explanation and raises rank 2
(ring full while the main loop is blocked) plus one new candidate specific to V3.x:

* **V3.x makes the answer path more expensive per frame.** `send_frame()` (`proto.c:242-271`) now sends
  CAN first (correct), but still ends with `UART_Send` (bounded TC wait) and `USB_WriteAll(wire, 9, 50)`
  - a **50 ms** budget - executed on the main loop for *every* answer. A TARGET answer therefore spends
  time outside the frame handler, and the halves that follow arrive during it.

This does not change the conclusion of §0 (the halves never reached `handle_frame`); it changes the
odds between the remaining transport candidates, and it adds a measurable question for the §G run:
**how long does the main loop stay inside `send_frame()` per answer on this board?**

---

## Appendix — file:line index

| topic | location |
|---|---|
| carriers converge on one handler | `proto.c:1297-1306` (CAN), `proto.c:1452`, `:1876-1881` (UART/USB) |
| no DLC or opcode filter on `ID_UP` | `proto.c:1297-1306` |
| `ID_UP = 0x2A0`, `ID_DOWN = 0x2A1` | `proto.h:12-14` |
| UID handler and the two silent guards | `proto.c:980-1021` (`:1002`, `:1011`) |
| `uidHave`, `SES_PENDING`, `UID_Matches` | `proto.c:1020-1062` |
| `session_net_ok/alive/touch/drop/tick` | `proto.c:157-234` |
| `SESSION_MS` | `proto.c:75` |
| `PROTO_ServiceSession` | `proto.c:2019-2057`; called from `main.c:593` |
| `PROTO_IsBusy` (mutes the console) | `proto.c:1982-1985`; used `uart.c:82-92` |
| `PROTO_PollCan` drain order | `proto.c:1922-1947` |
| acceptance filter (accept all) | `ican.c:300-311` |
| `fifo_drain`, ring push, `RFOM0` | `ican.c:383-443` |
| FIFO0 ownership / PRIMASK | `ican.c:445-474`, `:488-541` |
| RX interrupt | `ican.c:481-486` |
| `ICAN_Pop` | `ican.c:557-570` |
| `ICAN_LoopbackTest` empties the ring | `ican.c:757-766` |
| `DIAG_TRACE` capture design | `ican.c:11-36` |
| ring overflow policy | `ican_ring.c:13-40`, `ican_ring.h:6-36` |
| `CFG_SetGen` | `config.c:465-494` |
| generation compare rules | `gen.h:15-55` |
| UID source of truth | `uid.c:38-50`, `uid.h:31-33` |
| boot banner and heartbeat | `main.c:275-296`, `:641-660` |
| UART baud of V3.x | `uart.h:25-27` |

**Out of scope, by instruction:** no production file was modified, nothing was built or flashed, no
frame was transmitted, no NAND was written, and no hardware was probed while producing this document.
