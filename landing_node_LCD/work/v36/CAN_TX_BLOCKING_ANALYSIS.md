# V3.6 R6 — CAN transmit blocking analysis

Branch `fix/v36-nand-can-flow-control` · source `app/ican.c` · **no hardware measurement**

## 1. What the old code did

```c
uint32_t t = 40000UL;
for (;;)
{
    if (CAN1->TSR & CAN_TSR_TME0) { mb = 0; break; }
    if (CAN1->TSR & CAN_TSR_TME1) { mb = 1; break; }
    if (CAN1->TSR & CAN_TSR_TME2) { mb = 2; break; }
    if (!t--) return 0;                       /* every mailbox busy: drop */
}
```

40 000 iterations of one APB read plus three tests ≈ 8 cycles → **4.4 ms** at 72 MHz (the
earlier audit's 3.3 ms assumed 6 cycles). Either way that is **13-17× one CAN frame at
500 kbit/s (0.26 ms)**, paid inside the handler that owes the answer.

## 2. The eight required questions

| # | question | answer, from source |
|---|---|---|
| 1 | all mailboxes occupied? | spin, then `ican_tx` returns 0; `ICAN_Send` drops and increments `s_txNoMailbox` (`ican.c:753-756`) |
| 2 | can a mailbox free during the spin? | **yes** — `TME0/1/2` are set by hardware when arbitration+transmission finishes; whether it happens depends only on the bus |
| 3 | is the spin affected by interrupts? | only extended: the RX0 ISR (`ican.c:467-498`) and the 1 kHz tick run during it and steal cycles, so the true worst case is worse than the arithmetic |
| 4 | existing TX retry mechanism? | **none** — no TX queue, no deferred answers; `ICAN_Send` is fire-and-forget (`ican.c:753`) |
| 5 | which messages use the path? | every answer: ack(0), NAK(1), IDENT(2), READ-data(3), session(4), PROGRESS(5), all via `send_frame()` → `ICAN_Send` (`proto.c:289-293`) |
| 6 | can a failed TX be retried without duplicating? | **not safely** — §4 |
| 7 | can a retry deliver a stale answer? | **yes** — that is the argument against retrying (§4) |
| 8 | does a caller depend on the blocking? | no: `ICAN_Send` returns `void` (`ican.h:28`) and nothing observes whether the frame left |

## 3. The bound that replaced 40 000

> **AMENDMENT (C1).** The budgets in this section (2 340 / 11 700 iterations) were derived from a
> loop cost of ~8 cycles. Disassembly later showed the compiled loop costs 23-26 cycles, so those
> budgets waited 3× longer than the 0.26 / 1.30 ms they claim. **C1 corrected the constant to 26**;
> the budgets are now 720 / 1 440 / 3 600 and the 0.26 / 0.52 / 1.30 ms figures in the table below
> are the values actually delivered. The reasoning, the no-retry argument and the TX-semantics
> analysis are unaffected. See `R6_C1_TX_BUDGET_CORRECTION.md`.


The longest a mailbox can legitimately be busy **while the bus is alive** is one frame — it
wins the bus and is acknowledged. From that:

```
iterations = (130 bits x 72 000 000) / (kbps x 8)
```

| rate | worst frame | budget | cost if exhausted |
|---|---|---|---|
| 500 kbit/s | 260 µs | **2 340** | 0.26 ms |
| 250 kbit/s | 520 µs | 4 680 | 0.52 ms |
| 100 kbit/s | 1.30 ms | **11 700** | 1.30 ms |

`ican_tx_budget()` (`ican.c:703-710`) derives it from `ICAN_Rate()` per call, so the bound
follows the programmed rate: a 100 kbit/s field node keeps its full 1.3 ms (no upload ring to
protect), while a 500 kbit/s upload node — the only rate a session may use — waits at most
0.26 ms per answer.

**Effect on the receive budget at 500 kbit/s:** two answers in one pass cost **0.52 ms**
instead of 8.8 ms; with one bounded erase the worst pass is ≈4.4 ms against a 6.9 ms nominal
window (`NAND_CAN_COMBINED_TIMING.md`).

## 4. Why there is deliberately no retry

1. **Is the answer still true?** A progress ack is `(STORE_Uploaded()/6)&0xFF`, a NAK a failure
   code — both snapshots of a transfer that may since have been aborted, expired or replaced.
   Re-sending a snapshot later is a stale answer (acceptance criterion 9).
2. **Is it wanted?** The host treats **any** NAK as "retry the whole object"
   (`tools/lcd-can-v36-upload.js:409-414`): a duplicated ack is harmless, a duplicated NAK
   costs a full object re-send.
3. **What order?** `END`'s `ack(0,0)` must not overtake a progress ack of the same object; a
   second queue cannot guarantee that once a frame has been dropped.

The protocol already survives a lost answer (host re-sends the frame or object; END has its
own 10 × 400 ms window), and the state that exhausts the budget is a bus that is not draining
mailboxes at all — where a retry would fail again. So the frame is counted and dropped exactly
as before; only the blocking changed.

## 5. New diagnostic

`s_txWaitMax` (`ican.c:45-48`) read via `ICAN_TxWaitMax()` (`ican.c:673-678`, `ican.h:43-46`):
the longest mailbox wait ever observed, in poll iterations, saturating, no I/O. On the bench it
decides whether the derived budget is realistic — a reading near the budget means answers are
being **dropped**, not merely delayed.

## 6. Test status

`ican_tx()` reads `CAN1->TSR`, so it cannot run off-target and there is no executed unit test
for it. The brief's cases map as follows: mailbox full / stays occupied → the drop+count path
(`ican.c:753-756`, unchanged, code review); mailbox frees during the spin → hardware; ACK/NAK
delayed by pressure and "multiple ACKs pending" → bounded to 0.26/0.52 ms by construction;
session expiry with a pending response and "new transaction before a retry" → **impossible by
design**, because no response is ever deferred; TX counter increments → unchanged code.

**Classification: NOT RUN on hardware.** These are source and arithmetic arguments; the bench
procedure in `NAND_CAN_IMPLEMENTATION_REPORT.md` §5 is what makes them measurements.
