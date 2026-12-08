# Autinor V3.6 — CAN graphic transfer: DATA-path root-cause diagnosis

| field | value |
|---|---|
| document | `work/v36/CAN_DATA_PATH_ROOT_CAUSE_DIAGNOSIS.md` |
| phase | source audit only — **no hardware touched, no COM opened, no CAN frame sent, nothing flashed** |
| firmware audited | `firmware_4/app` (store.c `6F9B5BE4…CC41F8`, proto.c `370E255E…0E361`, ican.c `6C9CFC2C…94D55`) |
| host audited | `tools/lcd-can-v36-upload.js` `F1C2B02C…61407`, `tools/uid-core.js` |
| storage repair status | validated separately (19/19 under QEMU 11.1.93, `V3.6_STORAGE_QEMU_VALIDATION.md`) |

---

## 1. Executive conclusion

**The transfer is not failing because of NAND geometry, the allocator, the dongle or the host's
framing. It is failing because the node's answer to the DATA frame that opens an object is emitted
*inside* a 12-frame burst, on a bus the host is saturating, through a transmitter with three
mailboxes that **drops** the frame when all three are busy — and the host then prints a *later
consequence* of that failure as if it were the cause.**

Four facts, each verified in source, carry the conclusion:

1. **BEGIN cannot fail the way the log suggests.** `OP_BEGIN` answers `ack(0,0)` at `proto.c:471`
   *after* setting `s_pendOn = 1` at `:462`; there is no path that acks BEGIN with nothing pending.
   `STORE_Begin()` is **not called by BEGIN at all** — it runs on the **first DATA frame**
   (`proto.c:525`).
2. **The first failure can only be observed on the first DATA frame.** Its return code is acked on
   that same frame (`proto.c:547`), after which the transfer is closed (`:542-546`), so **every later
   DATA frame is answered `ack(1,7)`** by the `!STORE_Busy()` guard (`:551-555`). `NAK 7` is a
   *symptom*, not a cause — and it is the answer the host actually prints.
3. **A response can be lost after it is generated.** `ican_tx()` (`ican.c:679-701`) spins 40 000
   iterations for a free mailbox then returns 0; `ICAN_Send()` (`:705-721`) increments
   `s_txNoMailbox` (`:709-710`) and **does not retry**; `send_frame()` (`proto.c:277`) ignores the
   result. There is no queue between protocol and peripheral.
4. **The host cannot tell which frame an answer belongs to.** It samples only at burst boundaries and
   takes the **first** NAK in the window (`lcd-can-v36-upload.js:407-412`); at END it takes the
   **last** status-0/1 frame in a 4 s window (`:423-428`). A stale `NAK 7` can therefore be printed as
   `END: NAK 7`, and a stale `ACK 0` from the previous object can satisfy the next BEGIN
   (`:371-372`).

**Earliest possible failure points, ranked:**

| rank | failure | where | what the host sees |
|---|---|---|---|
| 1 | `STORE_Begin()` returns 2 / 9 on the first DATA | `proto.c:525,547` | nothing, if that single answer is dropped in the burst → then `NAK 7` flood → `END: NAK 7` |
| 2 | `STORE_Data()` returns 6 mid-stream (page program refused) | `proto.c:597-606` | at best one `NAK 6` at a burst boundary, then `NAK 7` |
| 3 | response generated but never submitted (mailboxes full) | `ican.c:705-721` | silence where an answer was owed |
| 4 | response transmitted but lost by dongle/host | outside the node | silence, `txnom` unchanged |

Nothing in the existing evidence yet separates rank 1 from rank 2. That is precisely what the
single-object experiment (§8) is designed to settle.

---

## 2. Firmware DATA-path trace

### 2.1 The chain, with exact locations

```
CAN1 RX0 interrupt  ->  ican.c            (record into a 16-slot ring + 31-slot frame ring; no protocol work)
main loop           ->  proto.c:1945      PROTO_PollCan()
                          :1953  ICAN_DiagDump()      (DIAG build only)
                          :1966  ICAN_Service()       (also drains FIFO0 in main-loop context)
                          :1968  while (ICAN_Pop(...)) PROTO_OnFrame() -> handle_frame()
                                   case OP_BEGIN / OP_DATA / OP_END ...
                          -> send_frame()  proto.c:259  ->  ICAN_Send()  ican.c:703  ->  ican_tx()  ican.c:679
```

`send_frame()` puts the bus answer **first** (`proto.c:277`) and only then touches the console and
USB, so a stalled console cannot delay a CAN answer — but nothing protects the answer from a full
mailbox set.

### 2.2 State-transition table (CAN carrier, `s_srcCan == 1`)

| # | source | trigger | pre-condition | action | state after | response | droppable? |
|---|---|---|---|---|---|---|---|
| 1 | `proto.c:439-450` | `OP_BEGIN` | `!session_alive()` | none | unchanged | `ack(1,10)` (`:445`) | yes |
| 2 | `proto.c:454-458` | `OP_BEGIN` | transfer open, owned by the other carrier | none | unchanged | `ack(1,7)` (`:456`) | yes |
| 3 | `proto.c:459-471` | `OP_BEGIN` | session alive, owner ok | `session_touch`, `s_xferOn=1`, **`s_pendOn=1`** (`:462`), kind/len/crc stored, `s_seqExpect=0`, `s_dataCount=0`, `s_gapGate=0`, `STORE_Abort()` (`:470`) | pending transfer, **no NAND work yet** | `ack(0,0)` (`:471`) | yes |
| 4 | `proto.c:492-496` | `OP_DATA` | `!session_alive()` | none | transfer variables **left set** | `ack(1,10)` (`:494`) | yes |
| 5 | `proto.c:502-506` | `OP_DATA` | not the owner | none | unchanged | `ack(1,7)` (`:504`) | yes |
| 6 | `proto.c:510-526` | **first DATA** (`s_pendOn`) | index from `payload[4]`, forced 0 for MAP/SET (`:520-523`) | **`STORE_Begin(kind,idx,len,crc)`** (`:525`), `s_pendOn=0` (`:526`) | store open or refused | see §3 | **yes — the critical one** |
| 7 | `proto.c:527-549` | first DATA, rc != 0 | — | clears `s_xferOn`,`s_xferCan`,`s_dataCount`,`s_gapGate`,`s_seqExpect` (`:542-546`) | **no transfer, store closed** | `ack(1,rc)` (`:547`) | yes |
| 8 | `proto.c:551-555` | any DATA, `!STORE_Busy()` | store closed (after a §3 failure or an abort) | none | unchanged | **`ack(1,7)`** (`:553`) | yes |
| 9 | `proto.c:569-582` | DATA, `seq != want`, `s_gapGate` | resumable sender | expectation deliberately not moved | unchanged | `ack(1,9)` (`:580`) | yes |
| 10 | `proto.c:589-593` | DATA, duplicate (`seq == want-1`) | something already accepted | none | unchanged | `ack(0, want)` (`:591`) | yes |
| 11 | `proto.c:596` | DATA in sequence | `SES_OPEN` | `session_touch()` | deadline extended | — | — |
| 12 | `proto.c:597-607` | DATA in sequence | store open | **`STORE_Data(payload,6)`** | on failure `STORE_Abort()` (`:604`): store closed, **transfer variables left set** | `ack(1,rc)` (`:605`) | yes |
| 13 | `proto.c:613-619` | DATA stored | — | `s_seqExpect` mirror, `s_dataCount++`; every 16th frame → progress ack (`:619`) | unchanged | `ack(0, s_seqExpect)` | yes |
| 14 | `proto.c:659-663` | `OP_END` | not the owner | none | unchanged | `ack(1,7)` (`:661`) | yes |
| 15 | `proto.c:674-686` | `OP_END` | over CAN: `!session_alive()`, sid 0, or sid mismatch | none | unchanged | `ack(1,11)` (`:678`) | yes |
| 16 | `proto.c:691-695` | `OP_END`, `f[5]==1` | — | `STORE_SetExpectedCrc` | unchanged | — | — |
| 17 | `proto.c:696-700` | `OP_END` | — | **`STORE_End()`** | store closed either way | `ack(1,rc)` on failure (`:699`) | yes |
| 18 | `proto.c:707-715` | `OP_END` success | — | `s_reloadPending=1`, `g_lastCommitMs=msTimer`, transfer closed (`:711-713`) | committed | `ack(0,0)` (`:714`) | yes |

**First DATA frame.** Row 6: the object index comes from `payload[4]` of that very frame,
`STORE_Begin()` runs *before* any of its six bytes are stored, `s_pendOn` is cleared unconditionally,
and the verdict is reported on the same frame. This is the **only** frame on which the store's
opening verdict can be seen — which is why the host patch in §6 targets it.

**A failed DATA does leave programmed bytes.** `STORE_Data()` writes each 2 048-byte page as it
fills (`store.c:631-641`); the blocks were already erased in `STORE_Begin()` (`store.c:595-600`). A
mid-stream failure therefore leaves a partially written object in pages that **no directory entry
names** — unreachable, and reclaimed by a later upload, but physically programmed.

---

## 3. `STORE_Begin()` and `STORE_Data()` failure mapping

### 3.1 `STORE_Begin()` — `store.c:536-604`

| rc | source | condition | wire answer (first DATA) | NAND effect |
|---|---|---|---|---|
| 0 | `store.c:603` | run found and erased, `s_upOn = 1` | none (success is silent; the transfer continues) | the run's blocks are **erased** |
| 2 | `store.c:540-541` | `len == 0`, or `kind` outside `STORE_FONT..STORE_BG` | `ack(1,2)` | none |
| 9 | `store.c:583-590` | `alloc_run()` found no block-aligned run unreferenced by either recoverable generation | `ack(1,9)` | none - console prints "store: no free run of N block(s) - the stored pack is untouched" (`:586-588`) |
| 9 | `store.c:595-600` | `NAND_EraseBlock()` refused on one of the blocks | `ack(1,9)` | none committed; the erase itself may be partial |

Note: **`STORE_Begin()` does not validate `index`** against the kind's range; `dir_validate()`
(`store.c:275-276`) does, at the *next* load, and rejects the **whole copy** if an entry is out of
range. For a well-formed pack this cannot happen (the index byte is the object header's own slot
field, `payload[4]`), but a foreign or truncated pack that puts a large value there would commit an
entry the next boot discards - a latent hazard, unrelated to the current symptom.

### 3.2 `STORE_Data()` — `store.c:606-644`

| rc | source | condition | wire answer (that DATA frame) | NAND effect |
|---|---|---|---|---|
| 0 | `store.c:643` | bytes buffered (or a full page written) | none (success is silent; a progress ack every 16th frame, `proto.c:615-619`) | page programmed as the buffer fills |
| 7 | `store.c:611-612` | `!s_upOn` | **unreachable here** - `proto.c:551-555` already answered `ack(1,7)` and returned | none |
| 6 | `store.c:634-638` | `NAND_WritePage()` refused a full 2 048-byte page | `ack(1,6)` (`proto.c:605`), after `STORE_Abort()` (`:604`) | pages already written stay written; `s_needWrap = 1` (`store.c:636`) makes the next upload restart at the first data block |

### 3.3 `STORE_End()` — `store.c:654-741` (the END outcome)

| rc | source | condition | wire answer |
|---|---|---|---|
| 7 | `store.c:662-663` | `!s_upOn` (the DATA failure already aborted it) | `ack(1,7)` at `proto.c:699` |
| 5 | `store.c:664-668` | received length != announced length | `ack(1,5)` |
| 5 | `store.c:669-673` | running CRC != announced CRC | `ack(1,5)` |
| 6 | `store.c:674-679` | the final partial page could not be programmed | `ack(1,6)` |
| 6 | `store.c:707-727` | directory commit failed (erase/write/read-back) | `ack(1,6)`, RAM directory rolled back (`:714-725`) |
| 8 | `store.c:704-705` | directory full (`ENT_MAX`) | `ack(1,8)` |
| 0 | `store.c:740` | committed; `s_reloadPending` set, transfer closed (`proto.c:707-715`) | `ack(0,0)` |

---

## 4. `STORE_Abort()` and the subsequent `NAK 7`

`STORE_Abort()` is trivial (`store.c:743-747`): `s_upOn = 0; s_upFill = 0;`. It does **not** touch
`s_pendOn`, `s_xferOn` or `s_xferCan`. It is called from exactly four places:

| call site | when | effect on protocol state |
|---|---|---|
| `proto.c:470` | `OP_BEGIN`, every accepted BEGIN | clears a half-open store from a previous transfer, *before* `ack(0,0)` |
| **`proto.c:604`** | a **`STORE_Data()` failure** | closes the store, then `ack(1,rc)` - **`s_xferOn`/`s_xferCan` stay set** |
| `proto.c:848-850` | `OP_ABORT` | closes store and clears `s_pendOn`, `s_xferOn` |
| `proto.c:242-243` | session expiry in `session_tick()` | closes store, clears `s_pendOn`, prints "session expired - the CAN transfer it owned was aborted" |

**The NAK 7 flood, step by step** - the mechanism the field log shows:

1. First DATA: `STORE_Begin()` returns 9 (say) -> `ack(1,9)` on that frame; the transfer is closed
   (`proto.c:542-546`).
2. The host is inside a 12-frame burst. That single `NAK 9` competes with 11 more DATA frames for
   the bus and for a free mailbox. **If it is dropped (`ican.c:689-690`) the host never sees it.**
3. DATA 2..N: session still alive, ownership still valid, `s_pendOn == 0` so no store call, and
   `!STORE_Busy()` -> **`ack(1,7)` at `proto.c:553`** - one answer per frame, all identical, none
   correlated with a sequence number.
4. The host samples only at the end of each burst, takes `a[0]`
   (`lcd-can-v36-upload.js:409-411`) and prints `DATA: NAK 7 ... retrying the object`.
5. If it reaches END (the last partial burst is never sampled, see §6), `STORE_End()` returns **7**
   (`store.c:662-663`) -> `ack(1,7)` at `proto.c:699` - **the same bytes on the wire as step 3.**

A mid-stream `STORE_Data()` failure produces the identical picture from that point: `ack(1,6)` once
(droppable), then `NAK 7` for ever.

**Two distinct `NAK 7` producers are indistinguishable on the wire:** `proto.c:553` (DATA, no store
open) and `proto.c:699` (END -> `store.c:662-663`). Neither carries a sequence number or object
index; the answer frame has only `status` and `detail` (`proto.c:259-268`).

---

## 5. bxCAN mailbox audit (Task B)

### 5.1 The ten questions

| # | question | answer | source |
|---|---|---|---|
| 1 | mailbox availability check | `CAN1->TSR` tested for `TME0`, then `TME1`, then `TME2`; the first free one is used | `ican.c:686-688` |
| 2 | bounded spin | `t = 40000` and `if (!t--) return 0;` — bounded retry loop, no delay, no yield | `ican.c:681,689-690` |
| 3 | failed submission increments `s_txNoMailbox`? | **yes**, saturating at `0xFFFF`, in **every** build | `ican.c:709-710` |
| 4 | does `s_txFail` include mailbox failures? | **yes — and in the DIAG build it is redundant**: `s_txFail` increments on exactly the same path, only under `#ifdef DIAG_TRACE` | `ican.c:711-713` |
| 5 | does the application retry a failed response? | **no.** `ICAN_Send()` returns `void`; `send_frame()` ignores it (`proto.c:277`). No queue, no second attempt | `proto.c:259-288` |
| 6 | do TX-completion interrupts free mailboxes? | **no TX interrupt exists** — only `FMPIE0` is enabled (`ican.c:379-381`); the hardware frees a mailbox when the frame leaves | `ican.c:379` |
| 7 | NART enabled? | **yes** — `CAN_ONE_SHOT_TX` defaults to 1 (`ican.c:222-224`), `CAN_MCR_NART` written at `:359-363`. Arbitration loss is still retried by hardware; NART governs retransmission after an *error* | `ican.c:222-224,359-363` |
| 8 | can burst reception outpace transmission? | **yes, after a failure.** Healthy: at most one answer per 16 DATA frames (`proto.c:615-619`) — easily drained. After a failure: **one NAK per DATA frame** (`proto.c:553`), ~12 per 3 ms burst, each needing ≈230 µs of bus at 500 kbit/s | `proto.c:553,615-619` |
| 9 | does the DIAG image print the counters? | **yes**, one line: `[DIAG] rx=… qfull=… qmax=… txok=… txfail=… ldata=… lctl=… over=… fovr=… txnom=…` | `ican.c:143-171` |
| 10 | where/when does `ICAN_DiagDump()` run? | first statement of `PROTO_PollCan()` (`proto.c:1953`) — every main-loop and menu pass, DIAG builds only. Pops the 16-slot ring, prints `[RX] …` per record, then the `[DIAG]` line | `proto.c:1945-1955` |

### 5.2 The five distinguishable states of an answer

| state | evidence on the node | evidence at the host |
|---|---|---|
| **never submitted** (all mailboxes busy) | `s_txNoMailbox++` (`:709-710`); in DIAG also `s_txFail++` and `[TX] DROP id=… all mailboxes busy` (`:711-718`) | nothing |
| **queued in a mailbox** | `s_txOk++`, `[TX] queued id=… b0=…` (`:722-729`) | nothing yet |
| **transmitted** | `TSR.TXOKx` (not counted anywhere); TEC/ESR via console `K` | appears in a dongle trace |
| **retransmitted** | **cannot happen** with NART after an error; only arbitration loss is retried by hardware | — |
| **received by the host** | nothing on the node | the uploader's `frames[]` with `seq` |

The gap between `txok` and "the host saw it" is where the dongle lives, and the node has no counter
for it.

### 5.3 A caveat that limits every observation above

`UART_Debug()` / `UART_DebugNum()` — and therefore **every** `[RX]`, `[TX]` and `[DIAG]` line — is
suppressed while `PROTO_IsBusy()` (`uart.c:82-92,94-102`), and
`PROTO_IsBusy() = STORE_Busy() || s_pendOn` (`proto.c:2085-2088`).

**While a transfer is open the console is silent by design.** The `[TX] DROP` line that would prove a
mailbox drop *during* the burst is exactly the line that cannot be printed then. Only records still in
the ring when the transfer closes can be flushed — 16 slots for a 271-frame object — and the rest are
counted (`s_dLost`, printed as `[DIAG] capture lost N record(s)`, `ican.c:132-138`). The `[DIAG]`
counter line itself is printed only when at least one record was flushed (`printed` flag, `:141`).

---

## 6. Host uploader correlation audit (Task C)

### 6.1 What the tool does, and where correlation is missing

| phase | code | correlation actually used | weakness |
|---|---|---|---|
| session open | `:252-355` | `ask()` matches a byte predicate plus a sequence watermark | sound for TARGET/UID; not the issue here |
| **BEGIN** | `:366-379` | after each try: **any** frame with `bytes[0] === 0` and `seq > c` counts as the BEGIN ack (`:371-372`) | a delayed `ACK 0` belonging to the **previous object's END** satisfies BEGIN; the node may never have received this BEGIN |
| DATA send | `:400-413` | bursts of `opt.burst` (default 12); `prime()` before each burst absorbs the dongle's dropped first frame (`:402`) | no per-frame acknowledgement is awaited |
| **DATA sampling** | `:407-412` | only at a burst boundary: `bytes[0] === 1`, takes `a[0]` (the **first** NAK in the window) | (a) a NAK emitted mid-burst is seen only at the next boundary; (b) `a[0]` may belong to an earlier frame; (c) **the final partial burst is never sampled** — 1625 B = 271 frames, 271 mod 12 = 7, so frames 265-271 are sent and never checked |
| **END** | `:417-430` | 10 × 400 ms; takes the **last** frame with `bytes[0] === 0 or 1` (`:426-427`) | a late `NAK 7` from the unsampled tail is indistinguishable from END's own answer; if END's own ack is dropped, the stale NAK becomes "the" answer |
| retry | `:414`, `:430-431` | the whole object, up to `opt.tries` (3) | blind: re-sent without learning why |
| `prime()` | `:402,418` | a PING to occupy the dongle's "first frame after a gap" | extra bus traffic + an IDENT that must be filtered out of the END window (it is, `:425`) |

### 6.2 Answers to the Task C questions

1. **Can BEGIN accept an unrelated status-0 response?** **Yes** (`:371-372`) — any `ACK 0` after the
   watermark, including the previous object's END ack or a progress ack, ends the BEGIN wait.
2. **Are DATA responses correctly associated with the current transfer?** No per-frame association
   exists; only a watermark, taking the first NAK in each burst window.
3. **Can a delayed response from an earlier object be attributed to the current one?** **Yes** — for
   BEGIN (status 0) and for END (status 0/1).
4. **Does the host detect an early DATA NAK?** Only if it lands before a burst boundary and is the
   first NAK in that window. A NAK on the last 7 frames of a 1625-byte object is never seen as a DATA
   NAK.
5. **Does the host continue after a storage failure?** Yes — up to 11 more frames of the current burst
   (it only looks at boundaries), then it retries the whole object.
6. **Can END misclassify a delayed DATA response?** **Yes** — that is how `END: NAK 7` can be printed
   even though `STORE_End()` was never reached with an open store.
7. **Bounded timeout per phase?** Yes: BEGIN ~15 s (`:366`), END 10 × 400 ms (`:423`), TARGET 4 × 900 ms;
   DATA has no timeout, only burst sampling.
8. **Can the host report success without a commit?** For DATA, yes (no acks required). For the object,
   `putObject()` returns true only on `END ACK 0` (`:429`) — but that `ACK 0` can be a **stale** ack
   from the previous object, so a false success is possible in principle.

### 6.3 The prepared, unapplied first-DATA patch

`work/v36/host/lcd-can-v36-upload-firstdata.diff` (+22/−1, against `:398-414`) takes a watermark
`fr0Mark` **before** frame 0, waits 120 ms after sending it, and if a status-1 frame arrived prints
`DATA#0 <- <id> <bytes> rx#<seq> +<ms>ms <text> STORE_Begin rc=<detail>`, then aborts the object.

**Assessment.** It targets the right frame — the only one that can carry `STORE_Begin()`'s verdict
(§2.2 row 6) — and the pause deliberately lets that single answer arrive on a quiet bus. It is **not
sufficient on its own**:

* 120 ms is arbitrary; the production END window is 10 × 400 ms and the dongle is known to delay
  answers by hundreds of ms, so a later `STORE_Begin` answer is missed and the object proceeds as if
  BEGIN had succeeded;
* it observes **only** frame 0, so a `STORE_Data()` failure at frame 4 or frame 260 still ends as an
  unexplained `NAK 7`;
* it is silent by construction when `a0` is empty (the case that matters most if the answer was
  dropped by a full mailbox).

**Better:** keep it, but (a) use a 400 ms window to match END, and (b) record, for **every** sampled
boundary, `<frame#, +ms, raw 8 bytes, classifyAnswer>` instead of only the text — then the first
failure is identifiable wherever it occurs. Host-only change; no firmware involved.

---

## 7. Existing DIAG visibility (Task D)

### 7.1 What the image can report, and how to obtain it

| diagnostic | source | printed as | how to obtain | proves | cannot prove |
|---|---|---|---|---|---|
| `rx` | `s_rxFrames` (`ican.c:60`) | `[DIAG] rx=N` (`:143-144`) | passive capture (line appears once records flush) | frames that reached the ring since reset | nothing about *which* frames, nor about frames lost in hardware (`fovr`) |
| `qfull` | `s_qDrops` (`:60`) | `[DIAG] qfull=N` (`:145-146`) | passive, as above | 0x2A0/0x7E0 frames dropped because the 31-slot software ring was full | whether the frame was DATA or control (that is `ldata`/`lctl`) |
| `qmax` | `s_qHigh` (`:61`) | `[DIAG] qmax=N` (`:147-148`) | passive | how close the receive path came to overflow | anything about timing |
| `txok` | `s_txOk` (`:60`) | `[DIAG] txok=N` (`:149-150`) | passive | answers **queued** into a mailbox (`ican.c:723-724`) | whether the frame left the wire |
| `txfail` | `s_txFail` (`:60`) | `[DIAG] txfail=N` (`:151-152`) | passive | answers refused a mailbox — **the same event as `txnom`; the two are equal by construction** (`:712-713`) | nothing extra |
| `txnom` | `s_txNoMailbox` (`:44`) | `[DIAG] txnom=N` (`:168-169`) | passive; **always compiled in**, release included | an answer was generated and **never submitted** (`:709-710`) | whether it would have mattered |
| `ldata` / `lctl` | `ican_ring_lost_data/control` (`:662-663`) | `[DIAG] ldata= lctl=` | passive | classified software-ring losses; `lctl` non-zero means *session* frames were thrown away | — |
| `over` | ring overwrites (`:664`) | `[DIAG] over=N` | passive | a frame was replaced in the ring | — |
| `fovr` | `s_fifoOverruns` (`:43`) | `[DIAG] fovr=N` (`:166-167`) | passive; always compiled in | a **hardware** FIFO0 overrun: the cell acknowledged a frame nobody read, and hardware never retries | — |
| `[RX] id=… dlc=… d=…` | record ring (`:117-128`) | one line per record | passive, **but only for records still in the ring after the transfer closed** (§5.3) | which frames arrived, with their bytes | frames received while the console was muted |
| `[TX] queued / [TX] DROP` | `ICAN_Send` (`:714-729`) | console line | **passive in principle, impossible in practice**: both are `UART_Debug`, muted by `PROTO_IsBusy()` during the transfer | — | — |
| storage: `store: no free run of N block(s)` | `store.c:586-588` | console line | passive — printed *after* `s_upOn = 0` (`:585`) and `s_pendOn = 0` (`proto.c:526`), so **not** muted | **`STORE_Begin()` returned 9 for lack of a run** | why the run was unavailable (needs `Q`) |
| storage: directory state | `STORE_DbgPrint()` | `A=…/B=… seq=… count=… nextPage=… up=… old=… cm=…` | **requires `Q`** (console key; also printed once at boot, `main.c:444`) | which copy is live, entry count, next page, last commit code | which pages a failed upload wrote |
| session/transfer | `[BEGIN] REJECTED_STATE` (`proto.c:447`), `session expired - …` (`:244`) | console lines | passive (printed when not busy) | a BEGIN refused for lack of session, or a transfer killed by session expiry | — |
| reset cause | `main.c:429-440` | `boot: power / pin / IWDG / WWDG / soft / lowpower` | passive, **one line per boot** | whether the node was reset mid-transfer (IWDG vs power) | — |

**Read this before planning any capture:** the `[DIAG]` counter line is emitted only when at least
one record was flushed (`ican.c:141`), and nothing is emitted at all while a transfer is open
(§5.3). There is therefore **no way to read the counters "at rest"** without generating at least one
received frame — and generating a frame is a CAN transmission (a separate authorisation, §9).

### 7.2 Can the existing image distinguish A–E?

| case | discriminating evidence | available today? |
|---|---|---|
| **A** host sent DATA, node never received it | `rx` delta ≈ 0 while the host log says 271 frames sent; `fovr`/`qfull`/`ldata` explain partial loss | **partly** — the counters exist, but a *delta* requires a before/after read, and the "before" read needs a frame to flush (§7.1) |
| **B** node received DATA, storage rejected it | NAK detail 2/5/6/9 in the host log; `store: no free run …` on the console for rc 9; `Q` → `cm=` code for END failures | **yes for rc 9 and END failures**; **no for a mid-stream rc 6** unless its NAK survived |
| **C** node accepted DATA, response never submitted | `txnom` (== `txfail`) delta > 0 with `rx` delta matching | **yes, numerically**; the per-frame attribution is lost (the `[TX] DROP` line is muted) |
| **D** response transmitted but the dongle lost it | `txok` delta > 0, `txnom` unchanged, host saw nothing | **no** — the node has no counter past "queued"; requires a dongle-side trace |
| **E** host misattributed a delayed response | host log timestamps vs node `rx`/`txok`; a `NAK 7` with `txnom` == 0 and `rx` == 0 (nothing was received to answer) | **partly** — inferable, not directly observable |

**Bottom line for Task D:** the image can prove B and C, can partly bound A and E, and **cannot**
prove D. It also cannot attribute a `NAK 7` to a frame sequence number, because the answer format has
no room for one.

---

## 8. Single-object experiment design (Task E) — **not executed**

**Object under test:** object #1 of the pack, `FNT1` index 1, **1 625 bytes** → 271 DATA frames
(270 × 6 + 5). Runs with the existing V3.6 DIAG image. One run, no retries, no batch.

### 8.1 What the run must establish, and by which observation

| # | question | observation that answers it |
|---|---|---|
| 1 | session accepted | host log `UID confirm: 8B 00 SES_ACCEPT - session open` |
| 2 | BEGIN accepted | host log `BEGIN` success line; console shows no `[BEGIN] REJECTED_STATE` |
| 3 | first DATA received | `rx` counter delta ≥ 1 at the post-run `[DIAG]` line; post-failure `[RX]` lines carry `d0=03` |
| 4 | first storage operation | either the console line `store: no free run of N block(s)…` (rc 9) or the host's `DATA#0 … STORE_Begin rc=N` (patch) |
| 5 | subsequent DATA received | `[RX]` lines with `d0=03` and increasing `d1` after the failure; `rx` delta continues to grow |
| 6 | first failure | the first non-zero `detail` in the host log **and** the first store line on the console, whichever is earlier |
| 7 | was the answer submitted? | `txnom` (== `txfail`) delta at the post-run `[DIAG]` line |
| 8 | END outcome | host log `END: …` line (and its `detail`) |
| 9 | final directory state | `Q` → `STORE_DbgPrint` line (`A=…/B=… seq=… count=… nextPage=… up=… old=… cm=…`) |

### 8.2 Why a "before" counter reading is possible without extra traffic

The counters are readable **only when a record flushes** (§7.1), and nothing prints while
`PROTO_IsBusy()`. But the session phase (PING/TARGET/UID) happens with **no transfer and no store
open**, so those frames flush normally and print a `[DIAG]` line. **That is the baseline.** Once
`OP_BEGIN` sets `s_pendOn = 1` the console goes silent until the first store failure clears it, at
which point the ring tail and a fresh `[DIAG]` line appear. No synthetic frame is needed.

### 8.3 Synchronised timeline to record

| t | event | what to capture |
|---|---|---|
| T− | capture started | COM5 capture start time (host clock) |
| T0 | uploader starts | host log first line, its wall-clock |
| T1 | PING/TARGET/UID | `[RX]` lines + the **first `[DIAG]` line = baseline B0** (`rx qfull qmax txok txfail ldata lctl over fovr txnom`) |
| T2 | BEGIN ack | host log line +ms from T0 |
| T3 | first DATA (frame 0) | host log (with patch: `DATA#0 … rc=…`), +ms |
| T4 | **first failure** | first console line after the silence, +ms; host log first NAK |
| T5 | transfer closed | `[DIAG]` line **B1**; `[DIAG] capture lost N record(s)` if present |
| T6 | END sent / answered | host log `END: …` +ms |
| T7 | run finished | host exit code |
| T8 | `Q` (separate authorisation) | `STORE_DbgPrint` line: `A/B` valid, `seq`, `count`, `nextPage`, `up`, `old`, `cm` |

**Deltas to compute afterwards:** `Δrx = B1.rx − B0.rx` (expected 271 if every frame arrived),
`Δtxnom`, `Δtxok`, `Δqfull`, `Δldata`, `Δlctl`, `Δfovr`.

### 8.4 Decision table — the five outcomes

| observation | conclusion |
|---|---|
| `Δrx ≈ 0` while the host sent 271 | **A** — DATA never reached the node (transport/dongle/bitrate), storage not involved |
| `Δrx ≈ 271`, `store: no free run …` on the console, or `DATA#0 rc=9/2` | **B** — storage refused the object; rc identifies allocation vs erase vs bad kind/len |
| `Δrx ≈ 271`, no store line, `Δtxnom ≥ 9` | **C** — answers were generated and dropped inside the node (mailbox exhaustion), first-cause answer likely lost in the burst |
| `Δtxnom == 0`, `Δtxok ≈ Δrx`, host saw nothing | **D** — the node queued every answer; loss is downstream (dongle/host), needs a dongle trace |
| `NAK 7` reported with `Δrx ≈ 0` **and** `Δtxnom == 0` | **E** — the host attributed a stale response (or printed a stale NAK from the END window) |

### 8.5 Visibility that does **not** exist — do not design around it

* **No sequence number in any answer** (`proto.c:259-268`): a NAK cannot be tied to a frame.
* **No transmit-completion counter**: nothing on the node proves a frame left the wire.
* **Console muted while busy** (`uart.c:85`), 16-record ring: the frames of the object itself are
  mostly not printable.
* **No node-side timestamps** on console lines: correlation to the host log is by order and by the
  host's own `+ms`, not by a shared clock.
* **No simultaneous dongle trace**: the uploader holds the dongle's single TCP client for the whole
  run, so a second owner connection is not available during the test. Unless the dongle firmware
  already mirrors frames on another interface (not established — **requires verification**), the
  dongle/host side of case **D** cannot be observed in this run.

---

## 9. Hardware procedure and authorisation gates (Task F) — **nothing here is authorised yet**

### 9.1 Physical preconditions (verify before asking for anything)

| # | check | why it matters |
|---|---|---|
| P1 | the **controller is physically disconnected** from the maintenance CAN bus | the iCan controller answers 0x010/0x02C and ACKs frames, which would hide "is the node's own TX working"; the dongle must be the only other node |
| P2 | remaining landing nodes and dongle topology known | several nodes on 0x2A0 would answer the same PING and pollute every window |
| P3 | CAN termination correct (120 Ω at both physical ends, ≈60 Ω measured, bus unpowered) | a missing terminator gives ACK errors and intermittent silence that looks exactly like case **A** |
| P4 | bitrate confirmed **500 kbit/s** on both ends | `session_net_ok()` (`proto.c:173-176`) refuses a session unless `ICAN_Rate() == 500`; the node boots at 100 kbit/s (`ican.c:364-367`) |
| P5 | no second SLCAN owner | the dongle serves one TCP client; a second connection wedges it |
| P6 | GUI ownership / `?hold=` lease state understood | an open GUI lease may hold the socket or re-send frames |

### 9.2 COM5 preconditions

| # | check | detail |
|---|---|---|
| C1 | physical **PROGRAM** cable identity confirmed | it is the node's USART1 console, not the dongle's |
| C2 | COM5 present in Device Manager and is that lead | if the number moved, stop and re-identify |
| C3 | DTR/RTS wiring checked against **this** cable | on this bench DTR = BOOT0 (asserted = LOW = run application), RTS = RESET (de-asserted = no reset pulse); another cable inverts one of them |
| C4 | DTR/RTS states established **before** opening | **opening the port may toggle DTR and release an asserted reset or drop the node into the bootloader** — that would invalidate the run |
| C5 | 921 600 8N1 **if** confirmed for the DIAG application console | `com-listen.ps1` / `capture-boot.ps1` default to 115 200 and must not be used as-is |
| C6 | no `-Send`, no keystroke option | the capture must be passive: no `Q`, no synthetic frames |
| C7 | accept that opening COM5 may perturb the node | if it does, the run is invalid and must be repeated with the port already open |

### 9.3 Test restrictions

* exactly **one** object (`--only-index 1`, FNT1/1, 1 625 B);
* `--tries 1` — **no retry**: the first failure ends the run;
* no `Z` (wipe), no `APPLY`, no firmware flash, no NAND modification;
* no automatic continuation into the rest of the pack;
* stop immediately on the first failure — do not "just try again";
* the bitrate is not changed during the test.

### 9.4 Authorisations this procedure needs — **each one separate**

| # | authorisation | what it enables | hazard |
|---|---|---|---|
| **A1** | **open COM5 for passive capture only** | reading the node console | opening the port can toggle DTR/RTS and reset the node |
| **A2** | **run the single-object CAN transfer** | the only step that transmits on the bus | the object may be written or refused; pack state may change |
| **A3** | **execute `Q` after the run** | directory state (`STORE_DbgPrint`); without it §8 item 9 is unavailable | writes to the console only, but is a deliberate command |
| **A4** | **any dongle power cycle or hardware reset** | recovering a wedged dongle between attempts | resets the bus and drops the node's session |
| **A5** | **any firmware modification or flash** | needed only for the 3-line erase-refusal diagnostic and the `pend=/up=/drc=` console fields proposed earlier | changes what is being measured and voids the "existing DIAG image" premise |

A1 does not imply A2; A2 does not imply A3; none of them implies A4 or A5. **Nothing in this document
authorises any of them.**

---

## 10. Source references and unresolved questions

### 10.1 Files read for this audit

| file | SHA-256 | regions used |
|---|---|---|
| `firmware_4/app/proto.c` | `370E255E…0E361` | 170-252, 259-293, 430-720, 818-850, 1900-1970, 2085 |
| `firmware_4/app/ican.c` | `6C9CFC2C…94D55` | 30-232, 280-400, 630-760 |
| `firmware_4/app/ican.h` | (tracked, unchanged) | 1-63 |
| `firmware_4/app/store.c` | `6F9B5BE4…CC41F8` | 268-300, 536-800 |
| `firmware_4/app/uart.c` | (tracked, unchanged) | 82-102 |
| `firmware_4/app/main.c` | (tracked, unchanged) | 424-450, 560-600 |
| `tools/lcd-can-v36-upload.js` | `F1C2B02C…61407` | 1-120, 240-480 |
| `work/v36/host/lcd-can-v36-upload-firstdata.diff` | (unapplied) | whole |

### 10.2 Unresolved / requiring verification

1. **The rc of the first `STORE_Begin()` in the failed field run is unknown.** Neither
   `tools/out/v36-upload.log` nor `v36-run.log` contains a single `DATA:` line (0 occurrences each),
   which is consistent with the NAK being lost in the burst and with the tail of the object never
   being sampled — but it does **not** prove which rc it was.
2. **`s_rxFrames` / `s_qDrops` increment sites** were not read in this pass (their meaning is
   documented at `ican.c:30-33` and `firmware_4/docs/stage3-uid-confirm-diagnosis.md:169`). Confirm
   before quoting an exact `Δrx` expectation.
3. **Whether the flashed image really is the DIAG build** (`DIAG_TRACE=1`, `DBG_UART=1`) must come
   from the image/build record, not assumption: a release build prints no `[RX]`/`[DIAG]` lines and
   has no `s_txFail`, although `txnom` and `fovr` still exist and still count.
4. **The dongle's own visibility** (a trace that does not require a second owner connection) is not
   established. Case **D** stays unobservable until it is.
5. **The GUI lease / `?hold=` semantics** were not inspected here; confirm operationally (P6).
6. **`SES_NET` requires 500 kbit/s** (`proto.c:173-176`) while the node boots at 100 kbit/s
   (`ican.c:364-367`). Confirm how this bench reaches 500 kbit/s before the session, otherwise the
   session is refused and nothing about DATA is being tested at all.

---

## 11. One-paragraph answer to "why does a graphic object fail after BEGIN was acknowledged?"

BEGIN is acknowledged by the protocol layer alone (`proto.c:471`), before any NAND work exists, so
"BEGIN ok" carries no information about storage. The storage decision is made on the **first DATA
frame** (`proto.c:525`) and reported on that frame only (`:547`); the transfer is then closed
(`:542-546`), so every following DATA frame — and the END — is answered `NAK 7` by two different code
paths that produce identical bytes (`:553` and `:699`). Both the failure answer and the flood are
ordinary CAN frames sent through a transmitter that spins 40 000 times for one of three mailboxes and
then **drops the frame without retrying** (`ican.c:681-690`, `:705-721`), while the host is
saturating the bus with back-to-back DATA and only looks at answers every twelfth frame — never at
the last seven of a 1 625-byte object. The observable therefore drifts: the true cause (a store rc of
2, 6 or 9) is emitted once, inside a burst, and is very likely dropped; what the operator sees is the
consequence, `NAK 7` at END, which cannot be told apart from a host misattribution. Fixing the
storage code cannot fix that; only a measurement on the **first DATA frame on a quiet bus**, plus the
`txnom` delta, can say which of the four failure ranks applies (§1).
