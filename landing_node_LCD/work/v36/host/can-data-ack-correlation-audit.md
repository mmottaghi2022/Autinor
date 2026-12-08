# V3.6 — CAN DATA ACK correlation audit (offline)

| field | value |
|---|---|
| scope | does `work/v36/host/can-data-diagnostic.js` classify the firmware's periodic DATA acknowledgements correctly when its observation boundaries are 12 frames and the firmware acks every 16? |
| hardware | **none** — no COM, no TCP, no CAN/UART frame, no flash, no NAND |
| firmware read | `proto.c` (`370E255E…0E361`), `ican.c` (`6C9CFC2C…94D55`), `proto.h`, `store.c` |
| outcome | one real defect found and fixed (plus three related ones); **correlation is deterministic for a clean transfer**, residual ambiguity is protocol-inherent |

---

## 1. The firmware's DATA acknowledgement behaviour, from source

### 1.1 First DATA frame — no success acknowledgement

`OP_DATA` (`proto.c:474`): the first frame has `s_pendOn == 1`, so `STORE_Begin()` runs there
(`:525`), `s_pendOn` is cleared unconditionally (`:526`) and a failure answers `ack(1, rc)` (`:547`).
On **success** the handler falls through to `STORE_Data()` (`:597`) and then:

```c
613:        s_seqExpect = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);
614:        s_dataCount++;
615:        if (s_dataCount >= 16)
616:        {
617:            s_dataCount = 0;
618:            ack(0, s_seqExpect);
619:        }
```

`s_dataCount` is 1 after the first frame, so **frame 1 produces no acknowledgement at all**. A silent
first boundary is the normal case, not a fault.

### 1.2 The periodic interval and the meaning of `detail`

* The ack fires on the **16th, 32nd, 48th … ACCEPTED** frame (`:615`), and `s_dataCount` is reset at
  `:617`.
* `detail` is `s_seqExpect = (STORE_Uploaded() / 6) & 0xFF` (`:613`) — the **next expected sequence**,
  which for full 6-byte frames is the **1-based index of the frame just stored, mod 256**.
* The ack is emitted **after** the store (`:597-607`; the comment at `:600-603` records that the
  pre-store ack was removed in V3.3 precisely because it could answer `0` for a frame that then failed).
* Status is **0**; the frame is `ack(0, s_seqExpect)` on id `0x2A1` (`send_frame`, `proto.c:259-293`).

`s_dataCount` is zeroed at BEGIN (`:468`), on a BEGIN-failure path (`:544`), at END (`:713`), by session
expiry (`:248`) and by `OP_ABORT` (`:852`). During a clean single-object transfer none of those fire
between frames, so the cadence is exactly "every 16 accepted frames".

### 1.3 Every other producer of a status‑0 frame on 0x2A1

| source | bytes | when |
|---|---|---|
| `ack(0,0)` at `proto.c:471` (BEGIN) / `:649` (BEGIN2) / `:853` (ABORT) | detail **0** | control operations |
| `ack(0,0)` at `proto.c:714` (END) | detail **0** | after a successful commit |
| `ack(0, s_seqExpect)` at `proto.c:618` | detail = next expected | every 16th accepted DATA frame |
| `ack(0, want)` at `proto.c:591` | detail = next expected | a **duplicate** DATA frame (resync path) |

So detail 0 is overloaded (control/END and the *frame 256* progress point, because `256 & 0xFF == 0`),
and a duplicate-frame ack is **byte-identical in form** to a progress ack for the same point.

### 1.4 Failure acknowledgements (for contrast)

| event | answer | source |
|---|---|---|
| `STORE_Begin()` refused | `ack(1, rc)`, rc 2 or 9 | `:527-549` |
| `STORE_Data()` refused | `STORE_Abort()` then `ack(1, 6)` | `:597-607` |
| any later DATA while no store is open | `ack(1, 7)` | `:551-555` |
| END with nothing open | `ack(1, 7)` (from `store.c:662-663`) | `:696-700` |
| END length/CRC mismatch | `ack(1, 5)` | `:696-700` |

Statuses 2 (IDENT), 3 (READ) and 5 (PROGRESS) are never produced during a DATA transfer that this
engine drives (OP_READ is refused while an upload is open, `proto.c:754-755`), and 0x8B belongs to the
session phase.

---

## 2. The 12-frame boundary versus the 16-frame cadence

The engine observes: **frame 0 alone**, then **12-frame bursts**, then the final partial burst. With
271 frames the windows are `DATA0`, `[1..12]`, `[13..24]`, … `[253..264]`, `[265..270]`.

Because `16 mod 12 = 4`, the progress point drifts through the window: its offset inside the boundary
cycles **3, 7, 11** with a period of three boundaries (`lcm(12,16) = 48`).

| progress frame (1-based) | 0-based index | boundary (0-based range) | offset in boundary | `detail` |
|---|---|---|---|---|
| 16 | 15 | `[13..24]` | 3 | 16 |
| 32 | 31 | `[25..36]` | 7 | 32 |
| 48 | 47 | `[37..48]` | 11 (last frame) | 48 |
| 64 | 63 | `[61..72]` | 3 | 64 |
| 80 | 79 | `[73..84]` | 7 | 80 |
| 96 | 95 | `[85..96]` | 11 | 96 |
| … | | | | |
| 256 | 255 | `[253..264]` | 3 | **0** (`256 & 0xFF`) |
| 271 (tail) | 270 | `[265..270]` | — | **no ack** (`s_dataCount` = 15) |

Consequences that matter for the audit:

1. **Each 12-frame window contains at most one** 16-frame point, and every one of the 16 points of a
   271-frame object falls inside exactly one window — so a fixed mapping is sound for a clean transfer.
2. **The tail window has none**, so a status-0 there is never progress.
3. **Frame 48 (and 96, 144, 192, 240) sits on the last frame of its window** — one duplicated frame on
   the wire would push its ack into the next window.
4. The 16th point has `detail = 0`, colliding with every control ack in *value* (separated only by the
   boundary kind the frame arrives in).

---

## 3. What the engine did before this audit (defects)

The engine already distinguished: *boundary* (host window), *frame sequence* (the DATA byte at `[1]`),
*receive watermark*, *arrival time*, *delayed* vs *stale*, and "cannot be attributed". What it did **not**
model was the firmware's **cumulative next-expected sequence** — the only identifying information the
ack actually carries.

| id | defect | where | consequence |
|---|---|---|---|
| **D1** | `EXPECTED_ACK` granted on `boundary.progressDue` **alone** — `detail` never examined | old `:185-189` | any status-0 inside a progress window was counted as progress, including one naming a completely different sequence. Violates "an unexpected sequence is never treated as successful progress". |
| **D2** | no "could not have been transmitted yet" guard for ACKs (it existed for NAKs only) | old `:169-189` | a status-0 arriving 1 ms into a 3.6 ms burst was credited to that burst |
| **D3** | **any** status-0 during the END window accepted as the END ack | old `:175-179` | a late 16-frame progress ack (detail 16) arriving during the END window would be reported as a commit. The most serious of the four: a false `COMMITTED`. |
| **D4** | any status-0 during a BEGIN window accepted as the BEGIN ack | old `:180-184` | lesser: detail 0 is shared, so this one is mostly benign, but a non-zero detail was also accepted |
| **D5** | a duplicate progress ack counted twice | old `:185-189` | two answers to one point looked like two confirmed points |

Defects D1-D5 were **not** caught by the 82-assertion suite because every existing ACK test used a
progress ack only where one was genuinely due and always with `detail` irrelevant to the assertion.

---

## 4. What the engine does now

1. `runGroup()` records the boundary's progress point: `progressDue`, `progressSeq` (the frame index
   mod 256) and `progressFrame` (the 1-based frame).
2. `closeBoundary()` passes two extra facts to `classifyFrame()`: the list of **unconfirmed progress
   points of earlier boundaries**, and whether this boundary's own point has already been answered.
3. `classifyFrame()` for a status-0 in a DATA boundary:
   * `detail === progressSeq` → `EXPECTED_ACK` (and only then), unless
     * it arrived before the burst could have been transmitted → `AMBIGUOUS_RESPONSE`, or
     * the boundary's point was already answered → `AMBIGUOUS_RESPONSE` (duplicate);
   * `detail` names an unconfirmed earlier point → `DELAYED_RESPONSE`, with that boundary and frame
     named in the reason;
   * otherwise → `AMBIGUOUS_RESPONSE`.
4. END requires `detail === 0` (`proto.c:714`); a status-0 with a progress detail during the END window is
   `DELAYED_RESPONSE` (or `AMBIGUOUS`), never the END ack. BEGIN likewise requires detail 0.
5. A progress point is marked `progressConfirmed` when a status-0 naming it arrives, early or late, so a
   second copy can never be credited later.

No timing constant was invented: the only new number is the 0.3 ms/frame burst bound that already
existed for NAKs (an 8-byte standard frame is ≈0.22-0.27 ms at 500 kbit/s; 0.3 is a stated upper bound).

---

## 5. What remains ambiguous, and why it cannot be fixed host-side

| ambiguity | why | how the engine behaves |
|---|---|---|
| **progress ack vs duplicate-frame ack** | both are `ack(0, next-expected)` (`proto.c:618` and `:591`) and a duplicate does **not** advance `s_dataCount` | the ack is accepted as progress (semantically true: the node has stored up to `detail`), but the *cause* is not claimed; documented |
| **cadence shift after a duplicate** | a duplicated DATA frame makes the next ack fire one frame later, which can move it from offset 11 to the next window | at the expected window: `NO_RESPONSE`; where it actually lands: `DELAYED_RESPONSE`. Never a false ack. |
| **detail 0 is overloaded** | frame 256's progress detail is 0, as is every control/END ack | separated by boundary kind; within a DATA boundary it is attributed to the outstanding frame-256 point (test 36), which is the only producer of a status-0 there |
| **two NAK 7 producers** | `proto.c:553` and `:699` are byte-identical | unchanged: `AMBIGUOUS` / `ABORT_SYMPTOM_ONLY`, never a root cause |

---

## 6. Conclusion of the audit

For a clean transfer (no duplicated frames, no gap-gate armed, no retransmission — which is exactly what
this engine produces) the 16-frame ACK cadence is **fully determined** by the next-expected sequence in
`detail`, and the engine now uses it. Correlation is therefore **verified for that case and only for
that case**; the residual cases are protocol-inherent and are reported as ambiguity rather than guessed.
