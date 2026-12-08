# V3.6 — Root-cause audit: BEGIN state, ACK correlation and CAN TX mailboxes

**Mode:** source-only. No port, no socket, no CAN/UART frame, no device command, no flash, no rebuild, no
uploader run, no production file modified.
**Date:** 2026-12-07

---

## 1. Executive conclusion

The question was why object #1 can get `NAK 7` on its first DATA frame when the host reports BEGIN acked. The
audit found that **`NAK 7` on a DATA frame has exactly two possible sources**, and that a third mechanism (a NAK
that exists but never reaches the host) is what makes the log *look* like a BEGIN problem.

1. **`s_pendOn` is always 1 when BEGIN's ACK goes out.** The only `ack(0,0)` in that case is `proto.c:471`,
   four statements after `s_pendOn = 1` (`:462`), and every earlier exit acks a NAK (`:445` NAK 10,
   `:456` NAK 7). **"BEGIN acked but nothing pending" cannot be produced by BEGIN itself.**
2. **Nothing clears `s_pendOn` while keeping the session alive, except `OP_ABORT`** (`:848-854`). The other
   clear-sites kill the session too (`session_tick` `:243`; TARGET pre-emption `:968` + `s_ses.state = SES_NONE`
   at `:980`), and those make the next DATA answer **NAK 10**, not 7. **"The firmware silently cleared pending
   state before DATA" is DISPROVED as an explanation for a `NAK 7` log.**
3. **`ack(1,7)` from a DATA frame therefore means `s_pendOn == 0` when that frame arrived *and* no store upload
   is open** (`:551-555`). Given (1), `s_pendOn == 0` at the *first* DATA means **this node never accepted the
   current BEGIN** — i.e. **the host's "BEGIN acked" was satisfied by a different status-0 frame**. That is the
   live hypothesis for the first DATA frame (Task B).
4. A **second, independent** path produces the same `NAK 7` flood *after* a perfectly good BEGIN:
   `STORE_Data()` failing mid-stream calls `STORE_Abort()` (`:604`), after which every remaining DATA frame is
   answered `ack(1,7)` (`:551-555`) and `STORE_End()` returns 7 (`store.c:662-663`). **This path needs no BEGIN
   defect at all**, and it explains why the detail is 7 everywhere instead of 9 (Task A, Q10).
5. **`ican_tx()` silently drops a frame when all three mailboxes are busy** — `return 0` at `ican.c:684-691`,
   counted in `s_txNoMailbox`/`s_txFail` (`:709-713`). Whether *this* run hit it cannot be proven from source,
   **but that counter is printed by the image already on the node** (Task C, Task F).
6. Net answers: **the host can report BEGIN success without this node having accepted that BEGIN** (any
   status-0 frame satisfies `:372`); **the firmware cannot clear `s_pendOn` behind a live session except via
   `OP_ABORT`**; **`ican_tx()` can drop an ACK silently**. All three are real; (1)+(3) or (4)+(5) are the
   coherent combinations that reproduce the log.

---

## 2. Task A — complete pending/transfer state lifecycle

Declarations: `proto.c:59` (`s_pendKind`, `s_pendOn`), `:60` (`s_pendLen`, `s_pendCrc`), `:61` (`s_seqExpect`),
`:62` (`s_gapGate`), `:218-220` (`s_xferOn`, `s_xferCan`, `s_dataCount`). All are **file-static, non-volatile and
touched only from the main-loop frame handler** (see Q8).

| Location | Function | Condition | Can happen between BEGIN and first DATA? | Consequence |
|---|---|---|---|---|
| `proto.c:59-62`, `:218-220` | declaration | — | n/a | all zero at reset |
| `proto.c:1457` | `PROTO_Init` | boot only | no | `s_pendOn = 0` |
| **`proto.c:460-469`** | **`OP_BEGIN`** | session alive, owner ok | is the BEGIN | `s_xferCan = s_srcCan; s_xferOn = 1; s_pendOn = 1; s_pendKind/Len/Crc; s_seqExpect = 0; s_dataCount = 0; s_gapGate = 0` |
| `proto.c:470` | `OP_BEGIN` | always | is the BEGIN | `STORE_Abort()` - kills any previous store upload (`s_upOn = 0`) |
| `proto.c:471` | `OP_BEGIN` | always | is the BEGIN | `ack(0,0)` - **the only `ack(0,…)` in this case, always after `:462`** |
| `proto.c:445` | `OP_BEGIN` | `!session_alive()` | is the BEGIN | `ack(1,10)` NAK_NO_SESSION, **no state written** |
| `proto.c:456` | `OP_BEGIN` | `s_xferOn && !xfer_owner_ok()` | is the BEGIN | `ack(1,7)`, **no state written** |
| `proto.c:637-649` | `OP_BEGIN2` | same gates | is the BEGIN (large objects) | same as BEGIN; `s_pendCrc = 0` (CRC arrives in END); `ack(0,0)` at `:649` |
| **`proto.c:525-526`** | `OP_DATA` | `s_pendOn == 1` | **no - it *is* the first DATA** | `STORE_Begin()` runs here; `s_pendOn = 0` unconditionally |
| `proto.c:527-549` | `OP_DATA` | `STORE_Begin()` returned non-zero | **no - the first DATA** | clears `s_xferOn/s_xferCan/s_dataCount/s_gapGate/s_seqExpect`; `ack(1, rc)` with rc = 2 or 9 |
| **`proto.c:597-607`** | `OP_DATA` | `STORE_Data()` returned non-zero, any frame | **yes - frames 1..N** | `STORE_Abort()` (`:604`) → `s_upOn = 0`; `ack(1, rc)` (`:605`), rc = 6 (program failure) or 7 (`!s_upOn`) |
| **`proto.c:551-555`** | `OP_DATA` | `s_pendOn == 0` **and** `!STORE_Busy()` | yes | **`ack(1,7)` and return - the flood seen in the log** |
| `proto.c:243-249` | `session_tick` (main loop) | deadline expired (`SESSION_MS` 5000, `:75`) **and** `s_xferOn && s_xferCan` | **yes** | `STORE_Abort()`, `s_pendOn = 0`, `s_xferOn = 0`, `s_xferCan = 0`, `s_dataCount = 0`, **`session_drop()` → SES_NONE** ⇒ next DATA answers **NAK 10** |
| `proto.c:848-854` | **`OP_ABORT`** | live session, `f[1] == s_ses.id` | **yes** | `STORE_Abort()`, `s_pendOn = 0`, `s_xferOn = 0`, `s_xferCan = 0`, `s_dataCount = 0`, **`ack(0,0)`** - note the status-0 answer |
| `proto.c:965-974` | `OP_TARGET` pre-emption | `s_pendOn \|\| STORE_UploadOpen()` | **yes** | clears pend/xfer/dataCount; then `:980` sets `s_ses.state = SES_NONE`, `uidHave = 0` ⇒ next DATA **NAK 10**, next BEGIN **NAK 10** |
| `proto.c:460-469` again | second `OP_BEGIN` while `s_pendOn == 1` | session alive, owner ok | yes | **overwrites the pending object** and re-acks 0 - no error |
| `proto.c:510` | `OP_DATA` gate | read only | — | decides whether `STORE_Begin()` runs |
| `proto.c:2087` | `PROTO_IsBusy` | read only | — | `STORE_Busy() \|\| s_pendOn` |

### Answers, proved one by one

1. **Does BEGIN always set `s_pendOn = 1` before acking?** **Yes** - `:462` precedes `:471`; the two early exits
   ack NAKs (`:445`, `:456`).
2. **Can BEGIN ack 0 without leaving `s_pendOn = 1`?** **No** - one `ack(0,0)` site per BEGIN variant
   (`:471`, `:649`), both after the set.
3. **Can another CAN frame clear pending state before the first DATA?** **Only `OP_ABORT`** (`:848-854`), which
   keeps the session alive. TARGET clears it *and* the session (`:968`+`:980`); expiry clears it *and* the
   session (`:243-250`). The uploader never sends an ABORT opcode, so this route is not emitted in practice.
4. **Can a timeout clear pending state?** Yes, `session_tick` (`:233-251`, deadline 5 s) - but it also drops the
   session, so the following DATA gets **NAK 10**, never 7.
5. **Can a malformed, duplicate or unrelated frame clear it?** *Malformed*: no - only a complete 8-byte frame of
   a known opcode reaches the handler. *Duplicate BEGIN*: it does not clear, it **overwrites** (`:460-469`), and
   is harmless for the same object. *Unrelated TARGET*: yes - and it also kills the session (`:965-980`).
6. **Can a second BEGIN overwrite the first pending object?** **Yes**, silently: `:460-469` rewrites
   `s_pendKind/Len/Crc` and re-acks 0.
7. **Can a delayed frame from a previous object change pending state?** A delayed **TARGET** does (and kills the
   session); a delayed **DATA/END** does not touch `s_pendOn` (DATA reads it, END never writes it); a delayed
   **ABORT** does.
8. **Is pending state protected from interrupts?** It is **not** volatile and has **no critical section**, but
   the CAN ISR never touches it: the ISR only queues frames (`ican.c:560-565` → `USB_IrqHandler()` +
   `fifo_drain()`), and the handler runs in the main loop (`PROTO_PollCan` → `PROTO_OnFrame` → `handle_frame`).
   Single-threaded, so there is no race.
9. **Can the main loop process another request between BEGIN and DATA?** **Yes** - every queued frame is
   dispatched in order, so any TARGET/ABORT/BEGIN2 arriving in that window is handled first.
10. **What exactly causes `ack(1,7)` before `STORE_Begin()`?** Only the ownership gate `:502-506`
    (`s_xferOn && s_srcCan != s_xferCan`), which **cannot fire for CAN→CAN** because BEGIN set
    `s_xferCan = s_srcCan` (`:460`). The other `ack(1,7)` (`:551-555`) comes *after* the pend block and fires
    when `s_pendOn == 0 && !STORE_Busy()` - i.e. this node never accepted a BEGIN for this object, or the store
    was aborted mid-stream (`:604`).

---

## 3. Task B — host BEGIN acknowledgement correlation

| # | question | answer (with line references) |
|---|---|---|
| 1 | **When is the watermark captured?** | `c = cursor()` at `:367`, inside the 6-try loop of `putObject()`. |
| 2 | **Before or after sending BEGIN?** | **Before** - `:367` precedes `prime()` (`:368`) and `send(0x2A0, beg)` (`:369`). The window therefore also covers the priming PING's answer. |
| 3 | **Which frames are eligible?** | `frames.filter(f => f.seq > c && f.id === 0x2A1)` (`:371`) - **any** answer frame on the down-id after the watermark, whatever it was asked by. |
| 4 | **Status 0 only, or also detail 0?** | **Status only**: `a.some(f => f.bytes[0] === 0)` (`:372`). `detail` is never checked, so `ack(0, want)` (the 16-frame progress ACK, `proto.c:618`) and `ack(0,0)` (`:714`, `:853`) are indistinguishable. |
| 5 | **Must the answer arrive after the current request?** | It must arrive after the **watermark**, which is **before** the request. A frame still in flight from an earlier command qualifies. |
| 6 | **Can the previous object's DATA/END/other answer satisfy BEGIN?** | **Yes, three sources**: the periodic `ack(0, want)` of a previous object's DATA (`proto.c:615-619`), its `ack(0,0)` at END (`:714`), and the `ack(0,0)` of an ABORT (`:853`). A PING answer cannot (status 2). |
| 7 | **Are responses consumed or reused?** | **Never consumed** - `frames[]` only grows (`:167`); the watermarks are the only reuse mechanism, and each phase takes a fresh one. |
| 8 | **Monotonic sequence or wall clock?** | **Monotonic receive sequence** (`seq: ++seq` at `:167`); `at: Date.now()` is recorded but never used for matching. |
| 9 | **Can a delayed ACK be attributed to the wrong object?** | **Yes** - see the timeline in §3.1. |
| 10 | **Do retries make it worse?** | **Yes**: every try re-captures `c` (`:367`), so a straggler arriving between try *n* and try *n+1* is inside try *n+1*'s window. Success is reported identically in both cases, and `BEGIN refused` is only printed when a NAK is seen (`:375`). |

### 3.1 Timeline: a stale ACK produces exactly the observed log

```
 t-?      object #k-1: node answers ack(0, want) every 16 DATA frames (proto.c:615-619)
          and ack(0,0) for its END (:714). One of those frames is delayed on the lead.
 t0       object #k starts: c = cursor()                    lcd-can-v36-upload.js:367
 t0+25    prime() -> PING -> IDENT (status 2, not eligible)
 t0+25    BEGIN sent                                        :369
 t0+?     the delayed status-0 frame lands (> c)  ->  a.some(bytes[0]===0) == true  ->  begun = true, no message
 t0+725   first DATA sent                                   :405
          node: s_pendOn == 0 (this BEGIN never arrived) -> :551-555 -> ack(1,7)
 ...
 t+..     END -> STORE_End() -> !s_upOn -> 7 (:662-663) -> ack(1,7)
```

**This timeline is possible** - the code permits it - **but it is not available to object #1 of this run.** For the
first object of a freshly opened session the only frames already on the wire are session answers
(`0x8B …`, status 0x8B) and IDENT (status 2); **no status-0 frame exists yet in that session**, so
`a.some(bytes[0] === 0)` can only be satisfied by the node's genuine BEGIN ACK. Therefore, for object #1:

> **the node did accept that BEGIN, `s_pendOn` was 1 when the first DATA arrived, and `STORE_Begin()` did run.**

The stale-ACK mechanism remains live for **later** objects in a pack (after the first `ack(0,…)` of that session
exists), and it should be fixed regardless - but it cannot explain object #1.

---

## 4. Task C — CAN TX mailbox analysis

### 4.1 `ican_tx()` in detail (`ican.c:679-701`)

```c
static uint8_t ican_tx(uint16_t id, uint8_t dlc, const uint8_t data[8])
{
    uint32_t t = 40000UL;
    for (;;) {
        if (CAN1->TSR & CAN_TSR_TME0) { mb = 0; break; }
        if (CAN1->TSR & CAN_TSR_TME1) { mb = 1; break; }
        if (CAN1->TSR & CAN_TSR_TME2) { mb = 2; break; }
        if (!t--) return 0;              /* every mailbox busy: report, do not block */
    }
    ... TIR/TDTR/TDLR/TDHR ... TIR |= TXRQ;
    return 1;
}
```

| # | question | answer |
|---|---|---|
| 1 | **When does it return without submitting?** | Only after the 40000-iteration budget expires with all of `TME0/TME1/TME2` clear (`:684-690`). |
| 2 | **What happens when all three are busy?** | It **spins** for the budget, then **returns 0**. The frame is **not queued anywhere** and is lost. |
| 3 | **Can auto-retransmit keep mailboxes occupied?** | Not by error-retransmission: `CAN_MCR_NART` is set by default (`ican.c:222-223`, `:359-361`, `CAN_ONE_SHOT_TX 1`). A frame that **loses arbitration** is still retried by hardware and holds its mailbox until it wins, so occupancy is bounded by bus arbitration, not by an unacknowledged peer. |
| 4 | **Wait, retry, queue or drop?** | **Wait on a bounded spin, then drop.** No queue, no application retry. |
| 5 | **How is `s_txNoMailbox` incremented?** | In `ICAN_Send()` (`ican.c:703-724`): on a failed `ican_tx()` it increments `s_txNoMailbox` (`:709-710`) **and** `s_txFail` (`:712-713`), both saturating at `0xFFFF`; success increments `s_txOk` (`:723-724`). |
| 6 | **Is the counter reset anywhere?** | No - only the static initialisation to 0 (`ican.c:44`). It is cumulative since reset. |
| 7 | **Is it visible in this image?** | **Yes.** `ICAN_RingStats()` exports it (`:659-667`, `txNoMailbox` at `:666`), and `ICAN_DiagDump()` prints it as `txnom=` together with `txfail=`, `txok=`, `rx=`, `qfull=`, `ldata=`, `lctl=`, `over=`, `fovr=` (`:141-172`). `ICAN_DiagDump()` **is called in this build**: `proto.c:1950-1953`, inside `#ifdef DIAG_TRACE`, which the flashed image enables (`-DDIAG_TRACE=1`). Caveat: the stats line is printed only when the block has records to print (`if (printed)`), i.e. together with `[RX]` lines. |
| 8 | **Is a dropped ACK retried by application code?** | **No.** `send_frame()` calls `ICAN_Send()` once (`proto.c:277`) and never checks a result (it returns `void`). |
| 9 | **Do TX completion interrupts free mailboxes?** | No TX interrupt is used at all: `ican_tx()` **polls** `TSR` for `TME0/1/2` (`:686-688`). Mailboxes are freed by the hardware as the frame leaves. |
| 10 | **Can burst DATA traffic cause response loss?** | **Yes, structurally.** The node answers one frame per received frame, and the receive ring is drained in a single main-loop pass, so a burst of *n* queued DATA frames produces *n* `ICAN_Send()` calls in microseconds while the bus needs ≈230 µs per 8-byte frame at 500 kbit/s. Three mailboxes absorb three frames; the rest hit `return 0`. The burst size is what matters, not the bit rate alone. |

### 4.2 Frame-level path, and what the counters can distinguish

```
 proto.c answer  ->  send_frame() (:259-288)  ->  ICAN_Send() (:703)  ->  ican_tx() (:679)
   ->  bxCAN mailbox (TIR/TDTR/TDLR/TDHR + TXRQ)  ->  CAN1 TX  ->  transceiver  ->  bus  ->  dongle  ->  host
```

| state | observable on the node | distinguishable? |
|---|---|---|
| **never submitted to bxCAN** (all mailboxes busy) | `txnom`/`txfail` increment (`ican.c:709-713`) | **yes** - the only counter for it |
| submitted, not yet transmitted (waiting for the bus / arbitration) | `TME` bit clear for that mailbox; no counter | **no** (only visible by polling, which nothing does) |
| automatically retransmitted after losing arbitration | no counter; mailbox stays busy | **no** |
| transmitted, not received by the host (dongle/host side) | nothing on the node | **no** - needs the host or the dongle |
| error-retransmitted | not applicable with `NART` | — |

So the node can prove "I dropped it" (`txnom`) but can never prove "I sent it and the host lost it". That
asymmetry matters for Task F: `txnom` going up during the run is *positive* proof of mailbox loss; `txnom`
staying at 0 while the host sees nothing puts the loss downstream of the transceiver.

---

## 5. Task D — combined failure scenarios

| # | Scenario | BEGIN ACK observed? | `s_pendOn` at first DATA | First DATA response | END response | Verdict for object #1 in this log | Evidence needed |
|---|---|---|---|---|---|---|---|
| 1 | Genuine BEGIN ACK, pending stays set, first DATA reaches `STORE_Begin()` | yes | **1** | none, if Begin succeeds (no ack before 16 frames, `proto.c:615`) - or **`01 09`** if it refuses | **ACK 0** if all frames land, else **7** | **possible**; with END = 7 it means Begin refused (rc 9, `:527-549`) | first-DATA rc (host patch) |
| 2 | Genuine ACK, pending **cleared** before DATA | yes | 0 | `01 07` (`:551-555`) | 7 | **excluded**: only `OP_ABORT` (`:848-854`) clears it while keeping the session; expiry (`:243`) and TARGET (`:968`) also drop the session ⇒ next DATA would be **NAK 10** | — (proved by the state machine) |
| 3 | **Stale ACK** accepted; node never accepted this BEGIN | yes (wrong frame) | 0 | `01 07` | 7 | **excluded for #1** (§3.1: no status-0 frame exists yet in a fresh session); **live for later objects** | host: `--raw` dump / patched probe printing `rc=7` |
| 4 | Genuine ACK **dropped on CAN**, stale ACK accepted instead | yes (wrong frame) | 0 | `01 07` | 7 | same as 3 - excluded for #1, live later | same as 3 + `txnom` |
| 5 | **DATA NAK generated but dropped** (mailbox exhaustion) | yes | 1 | `01 09` or `01 06` **never arrives** | 7 (arrives on a quiet bus) | **possible and not contradicted** - this is the mechanism that hides the one informative frame | `txnom`/`txfail` delta from the console |
| 6 | END gate reports a **delayed DATA NAK** | yes | 1 | none printed | "7" that never came from END | **possible** (model S3c); indistinguishable in this log | timestamped frame dump, or the patched probe |
| 7 | Combination: 1 (Begin refused or mid-stream abort) **+** 5 **+** 6 | yes | 1 | informative frame lost | "7" | **the most economical explanation of the log** | as 5 + 2 |

No probabilities are assigned: none of these can be separated without the counters named in the last column.

---

## 6. Task E — assessment of the prepared host patch

Files assessed (unmodified): `work/v36/host/lcd-can-v36-upload-firstdata.diff`,
`…firstdata.js`, `work/v36/host/dataack_model.js`, `dataack.test.js`,
`work/v36/DATA_ACK_SAMPLING_ANALYSIS.md`.

| # | question | verdict |
|---|---|---|
| 1 | **Reliably identifies the first DATA response?** | **Partially.** It captures the window correctly (watermark before DATA#0) and prints the first NAK in it, but the ACK frame carries **no object index and no sequence** (`proto.c:259-293`), so "the answer to DATA#0" is an inference from position and timing, not an identification. |
| 2 | **Distinguishes NAK 7 from NAK 9?** | **Yes** - it prints `bytes[1]` and labels it `STORE_Begin rc=`. `rc=9` ⇒ the allocator/erase refused; `rc=7` ⇒ no transfer was open, so `STORE_Begin()` never ran. This is the patch's main value. |
| 3 | **Distinguishes a real first-DATA response from a delayed one?** | **Only for frames delivered before `fr0Mark`.** A straggler that arrives *inside* the 120 ms window is indistinguishable (test S3b). |
| 4 | **Can it misattribute an unrelated in-phase NAK to DATA#0?** | **Yes** (S3b). Accepted as a documented limit: the consequence is the same retry, with 1 frame sent instead of 24. |
| 5 | **Is the response timeout justified?** | **No - this is the patch's weakest point.** 120 ms is a compromise with no measurement behind it. The production tool allows **400 ms per poll, up to 10 polls** for END (`:423-428`), and the dongle is documented as delaying answers by *hundreds of milliseconds* (`:382-387`). 120 ms can therefore yield a false "no answer". **Recommendation: use 400 ms (matching the existing END window) or make it an option** before this is used as evidence. |
| 6 | **Can it leave an unexpected pending state or open transfer?** | **No.** After a confirmed NAK it `break`s to the existing `continue`, which starts a fresh attempt; a new BEGIN runs `STORE_Abort()` first (`proto.c:470`), and `STORE_Begin()` itself aborts an open upload (`store.c:538-539`). Neither `s_pendOn` nor `s_upOn` can be left stranded. |
| 7 | **Suppresses END after a confirmed first-DATA NAK?** | **Yes** (`break` before the END block at `:416-431`). |
| 8 | **Preserves successful transfers?** | **Yes** - the probe fires only on `bytes[0] === 1`; an ACK path is untouched (test S5). |

**Additional limitation, important for this audit:** the probe only inspects the answer to DATA#0. A
**mid-stream** `STORE_Data()` failure (§2, `proto.c:597-607`) puts its `rc` on a *later* frame, so the patch stays
silent in exactly the case that §1(4) identifies. Silence from the patched tool therefore means "no answer to
DATA#0", which is compatible with three different worlds - it must be read together with the console.

---

## 7. Task F — the minimum decisive experiment

**One run, one object, one passive capture.** No firmware change, no rebuild, no new protocol traffic. The
console of the flashed image already carries every number needed (§4.1 Q7):

```
[RX] id=2A0 dlc=8 d=02 …            BEGIN arriving at the node
[RX] id=2A0 dlc=8 d=03 …            DATA arriving
[DIAG] rx=… qfull=… txok=… txfail=… ldata=… lctl=… over=… fovr=… txnom=…
store: no free run of N block(s) - the stored pack is untouched      (allocator refused)
boot: IWDG|power|pin …              the node reset
```

| step | action | needs |
|---|---|---|
| **F1** | console `Q` (passive) -> record `cnt / cm / seq / next / A= / B=` as baseline | **separate authorization** (opens COM5) |
| **F2** | start a capture on COM5 at **921600** (DTR asserted, RTS de-asserted, no `-Send` - see `READ_ONLY_DIAG_PREPARATION.md` §3.5) | **separate authorization** |
| **F3** | `--only-index 1` (one object, 1 625 B) | **separate authorization** (CAN + possible NAND write) |
| **F4** | keep the capture through the object and 10 s beyond, then `Q` again | **separate authorization** |
| **F5** | read the numbers: `txnom`/`txfail` **delta**, `[RX]` DATA count, any `store:`/`boot:` line, `cm`, `next` | none |

### 7.1 The decision table (this is the whole point)

| observation in F3/F4 | conclusion | scenario (§5) |
|---|---|---|
| `store: no free run of N block(s)` printed | allocation refused - and the pack untouched (the patch's guarantee) | 1 |
| `txnom`/`txfail` **increases** during the object | frames were dropped inside the node (all mailboxes busy); the informative NAK is plausibly among them | 5 |
| `txnom` flat, every DATA `[RX]` present, no `store:` line | the node submitted every answer; the loss is **downstream** (dongle/host) | 5 (host side) |
| `txnom` flat, **no** DATA `[RX]` after BEGIN | the DATA frames never reached the node | host/dongle TX |
| a `boot:` banner mid-run | the node reset | outside §5 |
| `next` and `cm` unchanged | nothing was committed - `STORE_Begin()` never succeeded, or END never committed | 1 |

F1-F5 answer the mailbox question positively or negatively, and separate "node dropped it" from "node never got
it" - which no host-side change can do.

### 7.2 If F1-F5 is inconclusive (it should not be)

Minimum instrumentation: **three numbers appended to the existing `[DIAG]` line**, no protocol change, no new
frame, no new wire field:

```
pend=<s_pendOn>  up=<s_upOn>  drc=<last STORE_Data return code>
```

That line separates §5 scenario 1 (`pend=1, up=0, drc=0/9`) from scenario 5 (`pend=1, up=0, drc=6`) and from
scenario 3 (`pend=0`). **Not implemented, not built** - it needs a flash, so it is step F6 with its own
authorization, and it is unnecessary if F3 yields a `store:` line or a `txnom` delta.

---

## 8. Paths, references and unresolved questions

### 8.1 Source cited by this audit

```
firmware_4/app/proto.c:59-62        s_pendKind/s_pendOn/s_pendLen/s_pendCrc/s_seqExpect/s_gapGate
firmware_4/app/proto.c:75          SESSION_MS 5000
firmware_4/app/proto.c:178-200     session_alive / session_touch / session_drop
firmware_4/app/proto.c:218-226     s_xferOn / s_xferCan / s_dataCount / xfer_owner_ok
firmware_4/app/proto.c:233-251     session_tick - the only timer that clears pending state (and drops the session)
firmware_4/app/proto.c:259-293     send_frame / ack - byte0 status, byte1 detail, no index, no seq
firmware_4/app/proto.c:414-437     OP_PING -> IDENT (status 2)
firmware_4/app/proto.c:439-472     OP_BEGIN: gates, state set, STORE_Abort, ack(0,0)
firmware_4/app/proto.c:474-506     OP_DATA gates (session, ownership)
firmware_4/app/proto.c:510-549     first DATA: STORE_Begin, s_pendOn=0, failure -> ack(1,rc)
firmware_4/app/proto.c:551-555     !STORE_Busy() -> ack(1,7)         <-- the flood
firmware_4/app/proto.c:596-620     STORE_Data, failure -> STORE_Abort + ack(1,rc); 16-frame ack(0,want)
firmware_4/app/proto.c:623-650     OP_BEGIN2 (same state, CRC deferred)
firmware_4/app/proto.c:652-663     OP_END: ownership gate, ack(1,7)
firmware_4/app/proto.c:674-714     END session check, STORE_End, ack(0,0), s_reloadPending
firmware_4/app/proto.c:836-854     OP_ABORT: clears pending state, ack(0,0)
firmware_4/app/proto.c:961-982     TARGET pre-emption: clears pending state AND the session
firmware_4/app/proto.c:1453-1457   PROTO_Init: s_pendOn = 0
firmware_4/app/proto.c:1950-1953   ICAN_DiagDump() called from the main loop under DIAG_TRACE
firmware_4/app/store.c:536-541     STORE_Begin: kind/len -> 2
firmware_4/app/store.c:583-589     alloc_run refused -> 9 (with a console message)
firmware_4/app/store.c:595-599     erase refused -> 9 (SILENT)
firmware_4/app/store.c:609-619     STORE_Data: page programming, s_needWrap on failure
firmware_4/app/store.c:662-663     STORE_End: !s_upOn -> 7
firmware_4/app/ican.c:44           s_txNoMailbox
firmware_4/app/ican.c:141-172      ICAN_DiagDump stats line (txnom/txfail/txok/rx/qfull/...)
firmware_4/app/ican.c:222-223      CAN_ONE_SHOT_TX default 1
firmware_4/app/ican.c:359-361      CAN1->MCR = INRQ | ABOM | NART
firmware_4/app/ican.c:560-565      USB_LP_CAN1_RX0_IRQHandler (queues only; no proto, no store)
firmware_4/app/ican.c:659-667      ICAN_RingStats
firmware_4/app/ican.c:679-701      ican_tx: 3 mailboxes, bounded spin, drop
firmware_4/app/ican.c:703-724      ICAN_Send: counters (txnom, txfail, txok)
tools/lcd-can-v36-upload.js:150-171  frame reader, monotonic seq
tools/lcd-can-v36-upload.js:359-398  BEGIN send + "any status 0 = begun" + retries
tools/lcd-can-v36-upload.js:400-431  DATA bursts, 12-frame NAK sampling, END gate
tools/uid-core.js:118-139          classifyAnswer (10/11/12/13 named only)
```

### 8.2 Unresolved, and what would resolve each

1. **Did the node drop the burst answers (mailboxes), or did they leave and get lost later?** → `txnom` delta in
   F3 (§7.1). Source cannot decide it.
2. **Did `STORE_Begin()` run for object #1?** Proved that it *should* have (§3.1), not observed. → the patched
   probe's `rc=` value, or F6's `pend=`/`up=`/`drc=`.
3. **If it ran, did it refuse (rc 9) or succeed and abort mid-stream (rc 6)?** → the same two, plus any `store:`
   console line.
4. **Did the node reset during the object?** → the `boot:` banner in F2's capture.
5. **Was the last `NAK 7` really END's answer?** → the patched probe (it removes the guess by aborting before
   END) or a timestamped `--raw` dump.
6. **Does the same happen for `--only-index 2`?** Unknown - it committed in the 14:20 run, which suggests the
   mechanism is per-attempt, not per-node.

### 8.3 Nothing was changed

No production file was modified; the prepared patch was inspected, not applied; nothing was built, flashed or
contacted. Read only: `firmware_4/app/{proto.c,ican.c,store.c,store.h,main.c,uart.h}`,
`tools/{lcd-can-v36-upload.js,uid-core.js,com-listen.ps1,capture-boot.ps1,lcd-flash-stm32flash.ps1,ftdi-boot.ps1}`,
`work/can-upload-com.ps1`, `work/v35/V35_FIRMWARE_AUDIT.md`, `docs/lcd-node-usb-and-boot-trace.md`, and the two
run logs in `tools/out/`.






