# R6 — hardware validation procedure (to be executed later, NOT by this audit)

Nothing here was executed. No flash, no COM5, no CAN, no NAND, no upload was performed by the
audit that produced this document.

## 0. Preconditions and rules

| item | value |
|---|---|
| image | `app/out/lcdnode.elf` → `out/lcdnode-full-v3.6.bin`, sha256 to be recorded **per run** |
| NAND part | must be identified at step 0 (console `n` prints id/status). K9F2G08U and W29N01HVSINA do **not** share timings; record which one is fitted |
| bus | 500 kbit/s, 120 Ω terminated pair, node + one other CAN node (the second node is what makes a mailbox free promptly — without it `ican_tx` cannot be evaluated) |
| host | `tools/lcd-can-v36-upload.js`, default burst/gap; record the exact command line |
| counters | `eraseMaxUs`, `drainMaxUs`, `ringHighWater`, `lostData`, `lostControl`, `overwrote`, `s_fifoOverruns`, `s_txNoMailbox`, `ICAN_TxWaitMax()`, `dataAcc`/`dataRej` |
| **no numeric baseline exists** | every "expected" value below is either a **bound** from the audit or marked **[ESTABLISH]** = record the first observed value, then treat it as the baseline for repeats |
| abort rule | any `lostData > 0`, any `lostControl > 0`, or a commit failure ⇒ **stop, do not retry blindly**, capture counters and console |

Log for every step: counters before, counters after, protocol transcript, console capture.

## Test 1 — normal preparation (one erase per tick)

**Initial state:** node booted with a pack present, no transfer in progress, counters read.
**Procedure:**
1. upload a small object (1 625 B FNT1);
2. upload a multi-block object (≈400 KB, 3 blocks);
3. upload the largest supported object (1.2 MB raw-24-bit background, 10 blocks);
4. after each, read the counters and `IDENT`.

**Expected counters:** `eraseN` == 1 / 3 / 10 respectively; `eraseMaxUs` ≤ 3 750 (audit bound);
`lostData == 0`; `dataRej == 0` (NAK 6 must never appear); `s_txNoMailbox` grows by 0.
**Expected protocol:** one BEGIN ack, DATA progress acks every 16 frames, one END ack per object;
`RESULT: 1 committed`.
**Pass:** the three counts are exact, the objects appear on the glass, `lostData == 0`.
**Fail:** `eraseN` ≠ block count (a tick erased two blocks or none), or `dataRej > 0`.
**Recovery:** power-cycle; the previous generation must still paint. Report `eraseN`, `eraseMaxUs`.

## Test 2 — receive pressure

**Initial state:** as Test 1, one 1.2 MB upload about to start.
**Procedure:** during the upload, sample `ringHighWater`, `lostData`, `lostControl`, `overwrote`,
FOVR0; afterwards, replay the workspace transcript and check `PROGRESS`/`RESULT` for sequence gaps.
**Expected:** `ringHighWater` ≤ 16 [ESTABLISH the real peak]; `lostData == 0`; `lostControl == 0`;
FOVR0 == 0; no NAK 9 in the transcript.
**Pass:** zero losses of every class and a committed object.
**Fail:** any non-zero loss counter — the pass budget is exceeded and the audit's worst case is real.
**Recovery:** record counters, do not repeat the same object until the cause is known.

## Test 3 — TX mailbox pressure

**Initial state:** as Test 1. Second CAN node **powered down** (this is what leaves mailboxes
stuck), then repeated with it powered up.
**Procedure:** start a 1.2 MB upload with the second node off; observe `ICAN_TxWaitMax()` and
`s_txNoMailbox`; then repeat with it on.
**Expected:** `ICAN_TxWaitMax()` ≤ **2 340 + small margin** (the compiled budget, audit §3.3;
the *time* it represents is ~0.75-0.85 ms at 500 kbit/s, not the 0.26 ms the R6 report claimed);
`s_loss` only rises on the second run; `INIT`/`PING` answers reappear within one host retry.
**Pass:** the wait never exceeds the budget, no node lock-up, and a lost answer is recovered by the
host's own retry.
**Fail:** a wait above the budget, or the node stops answering thereafter.
**Recovery:** power-cycle; if `s_txNoMailbox` is high with the second node on, the bus or the
termination is at fault, not the firmware.

## Test 4 — abort and session expiry

**Initial state:** as Test 1, pack present.
**Procedure:**
1. start a 10-block upload and send ABORT during the first second (preparation in progress);
2. repeat, but disable the host mid-object so the 5 s session deadline expires instead;
3. after each, upload a small object to prove the store still works.

**Expected:** exactly one cleanup (`abortN` +1, not +2); no NAND command from the abort itself
(no new `eraseMaxUs` record attributable to it); the previously committed object still paints;
the following small upload commits.
**Pass:** one cleanup, previous generation readable, store still usable.
**Fail:** the pack disappears, `abortN` jumps by more than the number of aborts, or the next
upload fails with NAK 9/6.
**Recovery:** power-cycle; if the pack is gone, capture `STORE_DbgPrint` before anything else.

## Test 5 — complete transaction and reboot

**Initial state:** as Test 1.
**Procedure:** upload a representative graphics object (the 1.2 MB background), verify length and
CRC at the host, `IDENT` the node, power-cycle, `IDENT` again, read the object back and confirm the
panel paints it.
**Expected:** `RESULT: 1 committed`; the directory read-back reports the new entry; after reboot
`IDENT` reports the same object mask and the panel shows the new picture; `commitFailN` unchanged.
**Pass:** committed, painted, and still valid after a reboot.
**Fail:** any of those three.
**Recovery:** the previous generation must remain selectable; if the panel is blank, capture
`STORE_PackCheck` and `dir_load` diagnostics before re-uploading.

## Ordering and stop conditions

Run 1 → 2 → 5 first (happy path), then 3, then 4. Stop the series on the first failure of Test 2
or Test 5: a `lostData > 0` or a commit failure invalidates every later result.
