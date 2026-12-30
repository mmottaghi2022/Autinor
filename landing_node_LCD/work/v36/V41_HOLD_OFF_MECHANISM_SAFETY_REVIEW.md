# V4.1 hold-off mechanism - focused safety review (design only; nothing implemented)

**Scope.** Review of the diagnostic-only **hold-off hook** proposed in
`V41_FIFO0_MULTI_FRAME_HARDWARE_TEST_PLAN.md` §3.5 (the mechanism that must place 2 or 3 frames in FIFO0 before
the drain runs). Six questions were asked; each is answered below against the current source (source-verified,
file:line) with the constraints the implementation must satisfy. **No code was changed, nothing was built,
nothing was flashed, no port was opened.** Repository state: §10.

**The mechanism as proposed:** a console command (main loop) prints `[ARM] k=<k>`, masks interrupts with
`ican_irq_save()` (PRIMASK), spins on `CAN1->RF0R & CAN_RF0R_FMP0` until it is `>= k` (feeding the IWDG,
bounded by a loop/DWT guard), records the result in the DIAG ring, restores PRIMASK with `ican_irq_restore()` ->
the pending RX0 interrupt runs the **unchanged production `fifo_drain()`** with `FMP0 = k` at its snapshot read.

---

## 0. Verdicts at a glance

| # | question | verdict | decisive conditions |
|---|---|---|---|
| 1 | Can the console command safely enter the hold-off state? | **YES, with constraints** | console parser is main-loop-only; `[ARM]` line is sent by the blocking polled UART TX *before* masking; require `FMP0 == 0`, `FMPIE0 == 1`, saved `PRIMASK == 0`; no console bytes during the hold-off (USART1 RX IRQ is masked too); three single-letter commands (the parser is stateless, one byte per command) |
| 2 | Can the IWDG be serviced without creating another timing problem? | **YES, with constraints** | `iwdg_init()`: PR=3 (/32), RLR=1250 -> nominal 1 s; with the datasheet's f_LSI = 30..60 kHz the period is **0.667 s .. 1.33 s** (`DS5319 Rev 20`, Table 25, p.55) -> guard far below 0.667 s; reload inside the spin loop (existing precedent `config.c:240`, `:289`); never time the guard with `msTimer` (frozen while masked) |
| 3 | Can FIFO0 reach exactly 2 or 3 pending frames without overflow? | **YES** | FMP0 = 1, 2, 3 are legal states with no overrun; `FOVR0` is set only by a message arriving while the FIFO is full (`FMP0 = 3`, RM0008 p.663-664); the hook sends nothing to the CAN cell, reads `RF0R` only, and the host sends exactly k frames on a quiet bus |
| 4 | Can the RX interrupt be guaranteed to run immediately after PRIMASK is restored? | **YES**, given FMPIE0 set and saved PRIMASK 0 | the request is the level `FMP0 != 0` with FMPIE0 (`ican.c:410`); RX0 has NVIC priority 1 (`ican.c:412`) vs USART1 2 (`uart.c:36`) and TIM4 3 (`main.c:158`); the core takes it at the next instruction boundary after `msr primask`; no other pending exception precedes it (TIM2 is also priority 1 but is a higher IRQ number) |
| 5 | Can the instrumentation avoid changing the release-to-next-read spacing? | **YES for DX-A** (must be proven by disassembly) | record pushes stay *before* the `RFOM0` store and the end-of-drain record after the loop; nothing (no read, no call) between the store and the loop test; a pre-release `FMP0` read also sits before the store; DX-B is a separate, labelled build |
| 6 | Can a second drain caller race the intended experiment? | **NO race exists** | `fifo_drain()` has exactly two call sites: the RX0 ISR (`ican.c:643`) and `ICAN_Service()` (`ican.c:713`); `ICAN_Service()` is called only from `PROTO_PollCan()` (`proto.c:2013`); the console handler runs only inside `PROTO_Poll()` (`proto.c:2145`), i.e. in the main loop; PRIMASK excludes both while armed; after unmask the ISR drains and the same-pass `ICAN_Service()` sees `FMP0 == 0` and returns at `ican.c:693-694` |

**Overall:** the mechanism is **sound and implementable as designed**, provided the constraints C1-C16 of §8 are
part of the implementation. The residual risk is not a race or a deadlock; it is the fixed duration of the
masked window (bounded by the guard and the IWDG) and the fact that `msTimer` stops while masked.

---

## 1. Code facts the answers rest on

| fact | evidence |
|---|---|
| main loop: watchdog reload, then `PROTO_Poll()` | `main.c:515-525` (`IWDG->KR = 0xAAAA;` at `:521`, `PROTO_Poll();` at `:524`) |
| the console handler runs in the main loop, one byte at a time | `proto.c:2131-2157` `PROTO_Poll()` -> `while (UART_Available()) proto_byte(UART_ReadByte());` (`:2144-2145`) -> `PROTO_PollCan()` (`:2156`); parser `proto_byte()` at `proto.c:1518` (big `else if (b == 'X')` chain) |
| `proto_byte` is called nowhere else | only `proto.c:2145` (USART1) and `:2151` (Mini-USB, compiled out with `ENABLE_MINI_USB=0`) |
| console letters already taken | `U L T S N A F R Z Q B J K O C G H V` (18); free: `D E I M P W X Y`; unknown bytes fall through with no action |
| USART1 RX is interrupt-driven, ring 1024 B, TX is polled/blocking | `uart.c:34-36` (`RXNEIE`, NVIC priority 2), `:39-55` ISR (ring + `ORE` clear), `:57-61` `UART_SendByte` waits `TXE`, `:78-82` `UART_SendStr`, `uart.h:34` `UART_RX_SIZE 1024` |
| `UART_Debug` is not muted in the DIAG build | `uart.c:84-101` (`#ifdef DIAG_TRACE` skips the `PROTO_IsBusy()` gate) |
| `msTimer` is incremented by the TIM4 interrupt, priority 3 | `main.c:150-167` (`msTimer++` at `:166`), `main.c:158` priority 3 |
| NVIC priorities in use | CAN RX0 = 1 (`ican.c:412`), TIM2 (crep) = 1 (`crep.c:34`), USART1 = 2 (`uart.c:36`), TIM4 = 3 (`main.c:158`); no priority-grouping call exists (reset default: all preemption bits) |
| CAN RX0 enable + `FMPIE0` | `ican.c:410-412` (`IER |= FMPIE0`, NVIC enable + priority); re-armed at `ican.c:688-689` and `proto.c:1844`; nothing in the tree clears `FMPIE0` |
| `fifo_drain()` call sites | exactly two: ISR `ican.c:643`, `ICAN_Service()` `ican.c:713` |
| `ICAN_Service()` call sites | only `proto.c:2013` (`PROTO_PollCan`); `PROTO_PollCan` is called from `PROTO_Poll()` (`proto.c:2156`), `menu.c:239` and `menu.c:326` |
| the polling drain's early-out | `ican.c:693-694`: `if (!(CAN1->RF0R & CAN_RF0R_FMP0)) return;` (outside the mask) |
| PRIMASK helpers are file-static in `ican.c` | `ican.c:659-671` (`ican_irq_save`/`ican_irq_restore`, `mrs`+`cpsid i` / `msr`) -> the hook belongs in `ican.c`, called from `proto.c` |
| the DIAG record ring is written only under exclusion | by the ISR, or by the polling drain inside PRIMASK (`ican.c:708-715`); `diag_push()` at `ican.c:82-99`, 16 slots (`DIAG_QLEN 16`, `:53`) |
| `IWDG`: PR=3 (/32), RLR=1250, started after boot | `main.c:170-176`, started at `main.c:512`; reload inside `__disable_irq()` exists at `config.c:240` and `:289`, in busy loops at `lcd.c:103` and `proto.c:1720`, `:1800` |
| f_LSI range 30 / 40 / 60 kHz | `DS5319 Rev 20` (STM32F103x8/B datasheet), Table 25, p.55 |
| FIFO states and overrun rule | RM0008 Rev 21 p.663-664: pending_1/2/3 (FMP = 01b/10b/11b); "once the FIFO is in pending_3 state (i.e. the three mailboxes are full) the next valid message reception will lead to an overrun" |
| `RFOM0`/`FMPIE0` semantics | RM0008 Rev 21 p.679 (RFOM0), p.680 (FMP0), p.682 (FMPIE0: interrupt when FMP not 00b) |

---

## 2. Q1 - Can the console command safely enter the hold-off state?

**Answer: yes, with the constraints of §8.**

The console command is executed by `proto_byte()` from `PROTO_Poll()` (`proto.c:2144-2145`), which is called only
from the main loop (`main.c:524`). At that point interrupts are enabled and no lock is held (nothing in the
console parser uses PRIMASK; the only masking helpers in the tree are the `ican_irq_save/restore` pair used by
`ICAN_Service` and the `config.c` flash sections). The node is in the same thread that later calls
`PROTO_PollCan()` -> `ICAN_Service()`, so no polling drain can run while the hook spins (see §7). The only
concurrent activity is the interrupt set (RX0, TIM2, USART1, TIM4) - all blocked once PRIMASK is set.

Hazards, each with its mitigation (constraints C1-C7 in §8):

1. **The host must know when to send the frames.** `[ARM] k=<k>` is printed with `UART_Debug()`, a **blocking
   polled transmitter** (`uart.c:57-61` waits for `TXE` per byte, ~11 µs/char at 921600): the whole line is on the
   wire before the function returns, there is no TX ring to flush, and the last byte drains from the shift
   register regardless of PRIMASK. The DIAG build does not mute `UART_Debug` (`uart.c:90-93`).
2. **UART RX is also an interrupt.** USART1 has NVIC priority 2 (`uart.c:36`) and its 1024-byte ring is filled by
   `USART1_IRQHandler`. During the hold-off that ISR cannot run: any console byte the host sends is lost (`ORE`
   is cleared by the ISR after unmask; at most one byte in `DR`). The host must send **only** the arm command on
   COM5 and then only CAN frames through the dongle - nothing else on COM5 until the records appear.
3. **`msTimer` freezes.** It is incremented by TIM4 (priority 3, `main.c:150-167`); while PRIMASK = 1 the tick
   stops. The hook must not wait on `msTimer`; the guard must be a loop count or a DWT cycle count. Side effect:
   for the few ms of the hold-off all time-based logic (session deadlines, discovery slots, `PROTO_CanAge`) is
   paused - harmless for this test, and one more reason to keep the guard short.
4. **Preconditions must be checked and recorded, not assumed:**
   * the *saved* PRIMASK returned by `ican_irq_save()` must be 0 - if a caller ever armed with interrupts already
     masked, the restore would leave them masked and the RX0 interrupt would never be taken at unmask;
   * `CAN1->IER & CAN_IER_FMPIE0` must be non-zero (it is: `ican.c:410`, `:688-689`; nothing clears it) - if it
     were 0 the request would not exist and nothing would drain. Read and record it at arm time;
   * `CAN1->RF0R & FMP0` must be 0 at arm time; a leftover frame would otherwise satisfy `FMP0 >= k` with the
     wrong payload. Refuse with `[ARM] busy fmp=<n>`, do not mask.
5. **The parser is stateless (one byte per command).** `proto_byte()` compares single bytes in an `else if`
   chain; a two-character command (`X` + digit) would need new parser state, and the trailing byte would be
   interpreted as the next command. Recommended: **three single-letter commands** for k = 1, 2, 3 from the unused
   letters `D E I M P W X Y` (the 18 letters already used are listed in §1). Unknown bytes are ignored, so a
   trailing `\r` is harmless.
6. **No partial 0xA5 frame must be in progress.** If the host had started an `A5` frame on the UART, the arm
   letter would be consumed as frame data (`proto_byte` branches on `s_inFrame`). The host sends the command on
   an idle console; in this test the only host->node UART traffic is that one byte anyway.

No other side effect of entering the state was found: the hook touches no shared state before the mask, and what
it does under the mask is a read-only poll of `RF0R`, a watchdog reload, a DIAG-ring push and the PRIMASK restore.

---

## 3. Q2 - Can the IWDG be serviced without creating another timing problem?

**Answer: yes.** The watchdog is an independent peripheral; reloading it from the masked spin loop is the
pattern the firmware already uses inside its `__disable_irq()` flash sections (`config.c:240`, `:289`) and in
its busy-wait loops (`lcd.c:103`, `proto.c:1720`, `:1800`). What must be respected is the arithmetic and the
guard:

* **Configuration** (`main.c:170-176`): `PR = 3` -> /32, `RLR = 1250`, started with `0xCCCC` after boot
  (`main.c:512`). The IWDG is clocked by the LSI.
* **Period**: 1250 x 32 / f_LSI. Per `DS5319 Rev 20`, Table 25, p.55, f_LSI = 30 kHz min / 40 kHz typ /
  **60 kHz max**. So the real timeout is **0.667 s (fast LSI) to 1.33 s (slow LSI)**, nominal 1.0 s. The shortest
  possible period is therefore **0.667 s** - the guard must stay far below that (the proposed "a few hundred
  ms" is too close; recommend **<= 250 ms of loop time**, i.e. under half the worst-case period, with the loop
  reloading the watchdog throughout).
* **Reload inside the loop**: `IWDG->KR = 0xAAAA` is a write to an APB1 register; it cannot be blocked by PRIMASK
  (the IWDG is not clocked from the core). Doing it on every iteration adds ~2 APB cycles (~55 ns) per
  iteration to the `RF0R` poll - irrelevant, because the loop's job is waiting, not measuring; the frame time is
  222 µs (DLC 8) / 94 µs (DLC 0) at 500 kbit/s. Feeding every N iterations (e.g. every 1024) is equally fine, as
  long as N iterations stay well inside 1 ms. A reload becomes effective after it crosses into the LSI domain,
  so the counter must never be allowed to run close to expiry before a reload is issued - reloading from the
  first iteration and repeatedly satisfies this.
* **What the reload does *not* fix**: it does not shorten the masked window. The window is bounded by the
  **guard**, not by the watchdog; the watchdog only guarantees that a bug in the guard cannot hang the node for
  ever (it would reset it, and the next boot banner would show `IWDG`, `main.c:440-448`). The two bounds are
  independent and both are required.
* **No timing problem is created for the experiment itself**: the IWDG key write is not a CAN operation and does
  not touch `RF0R`, `FMP0` or the FIFO. It does not depend on interrupts (the LSI runs regardless), so servicing
  it with PRIMASK = 1 is the intended use.
* **After unmask**: the main loop resumes at `main.c:521` on the next pass and feeds the watchdog normally; the
  spin's last reload is at most the guard duration old.

---

## 4. Q3 - Can FIFO0 reach exactly two or three pending frames without overflow?

**Answer: yes - provided the host sends exactly k <= 3 frames on a quiet bus and the hook only reads `RF0R`.**

* **Capacity and overrun rule (documented).** RM0008 Rev 21 p.663-664: the FIFO has three mailboxes; pending_1,
  pending_2, pending_3 are normal states (FMP = 01b, 10b, 11b); *"Once the FIFO is in pending_3 state (i.e. the
  three mailboxes are full) the next valid message reception will lead to an overrun"*, which sets `FOVR0`.
  So reaching `FMP0 = 2` or `FMP0 = 3` by storing 2 or 3 frames is **by definition** not an overrun. Sending a
  4th frame before a release is what would set `FOVR0` - and the plan never sends more than k.
* **The hook's condition must be `FMP0 >= k`, read-only.** Reading `RF0R` has no side effect on `FMP0`/`FULL0`
  (both read-only), `FOVR0` (read in the register, cleared only by writing 1) and `RFOM0` (read returns the
  bit). The hook must **not** write `RF0R` at all (no FOVR clear, no release) - if it did, it would compete with
  `fifo_drain()`.
* **Timing of the check.** While masked the host's k frames arrive one at a time (>= 94 µs apart). The poll loop
  sees `FMP0` change within one iteration (~0.1-0.2 µs) of the k-th frame being stored, i.e. at least two
  orders of magnitude before the next frame could arrive. So the hook leaves at `FMP0 == k` and the next frame
  (if the host is sending a k+1-th, as in T4a) completes only ~222 µs later - after the ISR has already run.
* **A frame in flight does not disturb the count.** The FMP0 increment happens when the frame is stored at the
  end of a valid reception; a frame being received is invisible to `FMP0`. In T4a that is exactly what makes
  the "late frame is not in the snapshot" case deterministic.
* **No other writer.** While masked, the only code that could decrement `FMP0` is `fifo_drain()` (a release),
  and it is not running (interrupts masked, main loop is inside the hook). So `FMP0` cannot fall between the
  hook's read and the ISR's snapshot read.
* **Two ways the attempt can be spoiled, both visible, neither an overflow:**
  1. the host sends fewer than k frames (lost line, `BEL`, bus error, stop script) -> the guard expires; the
     hook restores PRIMASK and drains whatever arrived (the pending IRQ fires with `FMP0 < k`) -> the records
     show fewer frames, the attempt is INCONCLUSIVE, nothing is lost;
  2. a dongle retransmission or a stray frame adds an extra message -> `FMP0` reaches k with the wrong content
     (markers/batch numbers in the payload reveal it) or reaches k+1 before the hook reads -> the `[DRN] k=`
     record and the `[RX]` payloads show it -> FAIL/INCONCLUSIVE, never silently accepted.
* **Leftover `FOVR0` from earlier** cannot mislead: `fifo_drain()` clears `FOVR0` at every entry
  (`ican.c:493-498`), so after any completed previous drain it is 0; the `[DRN] fovr=` field records what the
  drain saw.
* **`FULL0`** (RM0008 p.679: set by hardware when three messages are stored) may be read as a cross-check for
  k = 3; it is read-only in the observation, never cleared by the hook.

---

## 5. Q4 - Can the RX interrupt be guaranteed to run immediately after PRIMASK is restored?

**Answer: yes, given FMPIE0 is set and the saved PRIMASK was 0 (both checked at arm time).**

* **The request exists.** The RX0 interrupt line is the bxCAN request `FMP0 != 0` gated by `FMPIE0` (RM0008
  p.682). `FMPIE0` is set at init (`ican.c:410`), re-armed by `ICAN_Service()` every pass (`ican.c:688-689`) and
  after the `K` test (`proto.c:1844`); nothing clears it. The NVIC line `USB_LP_CAN1_RX0_IRQn` is enabled
  (`ican.c:411`). With `FMP0 >= k >= 1` at restore time the request is asserted.
* **Priority.** `NVIC_SetPriority(USB_LP_CAN1_RX0_IRQn, 1)` (`ican.c:412`) -> priority 1. USART1 is 2
  (`uart.c:36`), TIM4 is 3 (`main.c:158`). No priority-grouping call exists in the firmware, so the reset default
  applies and every implemented priority bit is a preemption level: RX0 outranks USART1 and TIM4, which cannot
  delay it. TIM2 (crep, priority 1, `crep.c:34`) is the only other priority-1 source; it is the two-wire CREP
  input (not wired on the bench) and even if pending the lower exception number wins: `USB_LP_CAN1_RX0_IRQn` is
  IRQ 20, `TIM2_IRQn` is IRQ 28.
* **What "immediately" means.** After `msr primask, r0` with r0 = 0 the core takes the pending exception at the
  next instruction boundary (12-cycle entry latency, no other code in between). The ISR then reads `FMP0` for its
  DIAG sample and `fifo_drain()` reads the snapshot - tens of cycles after the restore, well inside the
  94-222 µs in which no new frame can complete (the host stopped after k frames; in T4a the next frame is still
  on the wire).
* **What must be true for that to hold:**
  1. the saved PRIMASK is 0 (otherwise the restore leaves the mask set and nothing runs until some later
     unmask) - check and record it at arm time (C4);
  2. `FMPIE0` is 1 - check and record (C4);
  3. the hook does **not** clear `FMPIE0` and does not enter CAN init mode or touch the filter/BTR (it only reads
     `RF0R`, feeds the IWDG and pushes one DIAG record);
  4. the request is not masked in the NVIC (no `NVIC_DisableIRQ` anywhere; the cell's NVIC enable is set at init
     and never cleared).
* **Order in `PROTO_Poll()`.** The ISR preempts the main loop the moment PRIMASK is cleared, i.e. *inside*
  `proto_byte()` before it returns; `PROTO_Poll()` then continues with any remaining UART bytes and finally
  calls `PROTO_PollCan()` (`proto.c:2156`). By then the ISR has already drained.
* **Fallback if the ISR somehow does not run** (e.g. a future change cleared `FMPIE0`): the very next
  `ICAN_Service()` in the same `PROTO_Poll()` pass has its own masked drain (`ican.c:708-715`) and would drain
  with the same snapshot - recorded with `ctx=P` instead of `ctx=I`, which the `[DRN]` record and the `drnl`
  delta make visible. Even then no frame is lost and no double copy occurs; the analysis must reject the run.
* **One more entry can follow.** If the release's completion is not yet visible when the ISR returns, the
  request line can be re-asserted briefly and the NVIC can latch a second entry (the diag4 arithmetic
  `drni = 2 x drmulti - 1` suggested this for the old loop). With the snapshot loop that second entry reads
  `FMP0 = 0` and copies nothing (`n = 0`). Benign; the `[DRN]` record for `n = 0` should be kept (or the entry
  counted) so `drni` deltas are explainable.

---

## 6. Q5 - Can the instrumentation avoid changing the release-to-next-read instruction spacing?

**Answer: yes for the production-timing build (DX-A), and it must be proven by disassembly after the build.**

* **The interval that matters** is between the `RFOM0` store (`ican.c:578`; production disassembly `0x0800902a`
  `str r3,[r5,#12]`) and the next mailbox load (`0x08008fc8` `ldr.w r0,[r5,#432]`, reached via `0x0800902c`
  `b.n 0x8008fc2` -> `0x08008fc2` `cbnz r4,0x8008fc8`): exactly two instructions (branch + `cbnz`) plus the four
  register loads. In DX-A that distance must stay exactly the same.
* **Placement rules that keep it:**
  * every new record push (`[RX]` already exists, `[DRN]`/`[ARM]`/`[REL]` are new) is emitted **before** the
    `RFOM0` store - as `[RX]` is today (`ican.c:542-548` push, `:578` store) - so nothing new sits between the
    store and the loop test;
  * the end-of-drain `[DRN]` record is emitted **after** the loop has exited (no mailbox read follows it);
  * if a per-release `FMP0` value is recorded in DX-A (the "`FMP0` before each `RFOM0`" field), the read that
    obtains it goes before the store (the RMW already reads `RF0R`; its value can be kept), never after;
  * the hook runs before `fifo_drain()` is entered and cannot affect the loop body.
* **What the compiler can still change** (must be checked, not assumed): adding a `diag_push()` call inside the
  loop changes register allocation; the loop may reload the snapshot or the ring pointer from the stack, and the
  instruction count *before* the store changes. That changes the total drain duration (copy -> store) but not the
  store -> next-load distance, as long as the code after the store is still `b`/`cbnz` into the mailbox loads.
  The build's provenance check (test plan §8 item 4) compares the `fifo_drain()` disassembly against the V4.1
  production ELF: the only allowed differences are the `#ifdef DIAG_TRACE` instructions, and the store ->
  loop-test -> mailbox-load sequence must be identical.
* **DX-B must remain a separate image.** There the `RF0R` read-back (and the poll until `RFOM0 == 0`) sits
  *between* the store and the next mailbox load by design. A DX-B capture can never support the
  production-timing claim (the V4.1 `FMP0 >= 2` question); it answers only "does waiting for `RFOM0 == 0` make the
  next read correct, and how long does the release take". Every capture must be labelled with its build.
* **Caveat about the pre-existing `[RX]` record.** Even in today's DIAG build the record push lengthens the time
  between the mailbox *copy* and the *release request*. Harmless for the question asked (the hardware is only
  asked to release once, after the copy), and already true in diag4/diag6. It does mean the DIAG drain is longer
  than the production drain, slightly widening the window for a late frame to arrive during the drain (relevant
  to the T4 narrative, not to the snapshot bound).

---

## 7. Q6 - Can a second drain caller race the intended experiment?

**Answer: no. The call graph leaves exactly one possible drain at unmask - the RX0 interrupt.**

* **Two call sites only.** `fifo_drain()` is called from the RX0 ISR (`ican.c:643`) and from `ICAN_Service()`
  (`ican.c:713`), nothing else (`grep` of `firmware_4/app`).
* **`ICAN_Service()` has one call site:** `PROTO_PollCan()` (`proto.c:2013`).
* **`PROTO_PollCan()` is called from three places:** `PROTO_Poll()` (`proto.c:2156`), `MENU_Run()` (`menu.c:239`)
  and `MENU_Demo()` (`menu.c:326`). `PROTO_Poll()` is called only from the main loop (`main.c:524`); the menu
  functions are only reachable from `MENU_Run()` in the main loop too (button-triggered) and do **not** run
  `proto_byte()` - the menu loops call `PROTO_PollCan()` directly and never read the console.
* **The console handler is main-loop-only:** `proto_byte()` is called from `PROTO_Poll()`'s UART drain
  (`proto.c:2145`) only (the Mini-USB branch at `:2151` is compiled out). So the hook executes in the main loop
  thread, in the middle of `PROTO_Poll()`, before `PROTO_PollCan()` of the same pass.
* **While armed:** the hook holds PRIMASK, so the ISR cannot run and the main loop is inside the hook (no
  `ICAN_Service()` call can occur). The only code touching `FMP0`/`RF0R` is the hook's read.
* **At unmask:** the pending RX0 interrupt is taken immediately (§5) and runs `fifo_drain()` with the snapshot
  from `ican.c:518`. When it returns, `proto_byte()` returns, `PROTO_Poll()` finishes its UART loop and calls
  `PROTO_PollCan()` -> `ICAN_Service()`; `FMP0` is now 0, so `ican.c:693-694` returns before the mask and before
  `fifo_drain()`. No second drain, no double copy.
* **What could still drain in the same window, and why it does not matter:**
  1. *The polling drain taking over if the ISR did not run* (§5 fallback): still one drain, snapshot k, recorded
     as `ctx=P`; the analysis must reject the run (not a race, a visible mis-attribution).
  2. *A new frame arriving after the ISR's drain* (T4a's C, or normal traffic): a separate single-frame drain in
     the next ISR entry - expected behaviour, covered by the test's counters.
  3. *Button/menu or other console commands during the test*: procedural exclusion (§9 of the test plan) - the
     operator does not touch the panel, the host sends only the arm letter, and the test script does not send
     `K`/`B`/`N`/`A`/`O` (which call `ICAN_Pop`/`PROTO_OnFrame`/`ICAN_SetBitrate` themselves and are not part of
     this experiment).
* **The proof is in the records:** the `[DRN]` record's `ctx=` field (`I` = ISR, `P` = polling), the `drni` /
  `drnl` deltas and the `[ARM]` record together show which caller drained and with which snapshot. If `ctx` is
  not `I` for the armed drain, the run is INCONCLUSIVE, not PASS.

---

## 8. Mandatory constraints for the implementation (C1-C16)

These are the conditions under which the answers of §2-§7 hold; they refine the test plan's §3.5.

| # | constraint | why |
|---|---|---|
| **C1** | Put the hook in `ican.c` (behind `#ifdef DIAG_TRACE`, optionally `CAN_DIAG_HOLD=1`), expose it in `ican.h` under the same guard, and add the console letter(s) in `proto.c`'s `proto_byte()` chain | `ican_irq_save/restore` are file-static (`ican.c:659-671`); mirrors the existing `ICAN_DiagDump()` pattern |
| **C2** | One byte per command: **single letters**, e.g. three unused letters for k = 1, 2, 3 (unused: `D E I M P W X Y`); no two-character command unless a parser state is added | the parser is a stateless `else if (b == 'X')` chain (`proto.c:1518`) |
| **C3** | Do not change `fifo_drain()`, the ISR, `ICAN_Service()`, `CAN_MCR`/`BTR`/filters/`IER`, or the ring; the hook only reads `RF0R`, feeds the IWDG, pushes a DIAG record, masks/unmasks | the only change is the test harness; the drain must stay the production code |
| **C4** | Print `[ARM] k=<k>` (blocking `UART_Debug`) **before** masking; check and record before masking: saved `PRIMASK == 0`, `(CAN1->IER & CAN_IER_FMPIE0) != 0`, `(CAN1->RF0R & FMP0) == 0`. Any failed check -> `[ARM] refused reason=..`, no mask, no wait | §2 hazard 4, §5 preconditions |
| **C5** | Refuse to arm while `PROTO_IsBusy()` (upload open) or a session is pending | the masked window would freeze the transfer's timers and mix uncontrolled traffic |
| **C6** | Under the mask: **read-only** poll `while ((CAN1->RF0R & 3) < k && guard_ok)`, reload the IWDG each iteration (or every N iterations with N well inside 1 ms), bound the spin by a loop counter or by DWT `CYCCNT` - **never by `msTimer`** (frozen while masked) | §3; STM32F1 IWDG worst case 0.667 s; `msTimer` is the TIM4 IRQ (priority 3) |
| **C7** | Guard bound **<= 250 ms** of loop time (half the worst-case IWDG period of 0.667 s), recorded. If DWT is used: enable by the direct-address pattern of `lcd.c:382-390` (`DEMCR 0xE000EDFC |= 1<<24`, `DWT_CTRL 0xE0001000 |= 1`, `DWT_CYCCNT 0xE0001004`) - the CMSIS copy here has no `DWT` struct, the precedent already exists in `lcd.c:380-406` | §3; the bound follows from DS5319 Rev 20 Table 25 (f_LSI max 60 kHz), no arbitrary number |
| **C8** | The hook must not write `RF0R` (no FOVR clear, no release) and must not touch `FMPIE0` | §4, §5 |
| **C9** | The `[ARM]` DIAG record is pushed **while PRIMASK = 1** (the ring is single-producer under exclusion: ISR or masked drain) | §2, §7 |
| **C10** | On guard expiry: restore PRIMASK, record `timeout`, do not drain from the hook; the pending IRQ drains whatever arrived (`FMP0 < k`); the run is INCONCLUSIVE, never a pass | §2, §4 |
| **C11** | DX-A records: per-copy `[RX]` (existing) and any new per-release field pushed **before** the `RFOM0` store; end-of-drain `[DRN]` after the loop; keep a record for `n = 0` drains; nothing between the store and the loop test | §6 |
| **C12** | Prove C11 after the build by disassembly: the `fifo_drain()` store -> `b` -> `cbnz` -> mailbox-load sequence must match the V4.1 production ELF; record the comparison in the image manifest | §6 |
| **C13** | DX-B (`[REL]`, read-back, poll, DWT timing) is a **separate build**, labelled; never used for the production-timing claim | §6 |
| **C14** | The host script sends only the arm letter on COM5, then only CAN frames over the dongle; no console bytes until the records appear; no `K`/`B`/`N`/`A`/`O` commands, no buttons, no upload | §2 hazard 2, §7 item 3 |
| **C15** | Every capture carries the build identity (DX-A or DX-B), the image SHA-256 and the `[ARM]` record; a run whose `[DRN] ctx=` is not `I` is INCONCLUSIVE | §7 |
| **C16** | Record in the `[ARM]` record: `k`, `fmp_seen`, `saved_primask`, `fmpie0`, `guard_used`, `guard_left`, `ok/timeout`; print and record formats fixed in the plan §7.3 | reproducibility and the exact reason of any refusal/timeout |

---

## 9. Residual risks and open points

1. **Duration of the masked window.** Bounded by C6/C7 to <= 250 ms, but that is still up to a quarter second
   during which no interrupt runs (no CAN ISR, no UART ISR, no TIM4 tick, no TIM2 crep edge). For this bench
   test with a quiescent bus it is acceptable; it is *not* a production design and the whole hook is compiled out
   of production. Keep the guard as low as the host's reaction time allows (the host needs a few ms to see
   `[ARM]` and send the frames; ~100-250 ms leaves ample margin).
2. **`msTimer` pause.** For the guard duration the node's millisecond time base does not advance. No test relies
   on it; debug lines printed after unmask with a `msTimer` value will be a few ms "behind" wall clock.
3. **`[ARM]` text vs `[ARM]` record ordering.** The text line is printed before masking; the record is printed
   later, by the next `ICAN_DiagDump()` pass, together with `[RX]`/`[DRN]`. A log parser must not expect the two
   `[ARM]` lines to be adjacent: the record's purpose is ordering *with the drain records*, the text's purpose is
   telling the host "go".
4. **Spurious second ISR entry.** After the k-copy drain an extra zero-copy entry can occur if the stale `FMP0`
   request is latched again (as the diag4 arithmetic suggested for the old loop). Benign (`n = 0`); the `n = 0`
   `[DRN]` record (C11) and `drni` make it visible. If it appears the expected `drni` delta is +2 instead of +1 -
   the T2/T3 expected table must accept that and the analysis must explain it, not fail the batch for it.
5. **A frame arriving between the hook's `FMP0` check and the ISR's snapshot read.** Not possible in the
   designed sequence (host stops after k; frames >= 94 µs apart, the window is ~30 cycles). If it ever happens,
   the `[DRN] k=` value differs from `[ARM] k=` - a visible and harmless mismatch; the analysis must compare the
   recorded snapshot, not the requested k, and treat the run as a valid observation of the recorded k (or discard
   it if > 3).
6. **T4b stays unexecutable** (arrival inside the release window needs a GPIO trigger + a second node). T4a is
   the executable variant; this review does not change that.
7. **No new risk was found in the drain itself**: V4.1 `fifo_drain()` is not modified; the hook only decides the
   `FMP0` value the drain sees at entry. Whether the drain then handles `k = 2/3` correctly is exactly the
   question the test exists to answer - the mechanism does not presuppose the answer.

**Conclusion:** the six questions are answerable "yes" with C1-C16. The mechanism is deterministic and safe for
a diagnostic-only build; no race, deadlock, overflow path or production-path change was found. The diagnostic
implementation may be authorised under those constraints.

---

## 10. Identity and confirmation

| item | value |
|---|---|
| repository / branch / HEAD | `D:/Projects/Autinor`, `fix/v36-nand-can-flow-control`, `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` |
| `git status --short` at start | 117 lines (`C:\Temp\mp41_status_before.txt`: the 115 entries of the V4.1 baseline + the two `??` work/v36 documents) |
| `ican.c` / `app.h` (unchanged) | `D57F750566C38CDFE370774FC6255F0EC44AF6CD822AE89DBDB3812C8A43EBB5` / `127F1A2A3A074F990AAE1FDC7B09F4ECDF826EA004372E4280350DEC067DEA0A` |
| `out/lcdnode-full-v4.1.bin` (unchanged) | `88B56997E9FC5B058688E70E653123321DAD70D105F33F75A1FA1B9851388969` |

* Only this document was created: `landing_node_LCD/work/v36/V41_HOLD_OFF_MECHANISM_SAFETY_REVIEW.md`.
* No firmware source, header, test, model, build script or binary was changed; no build, no flash, no port, no
  CAN frame, no reset, no NAND, no lift-controller access; no git staging/commit/push/reset/cleanup.
* Reading aids only, in `C:\Temp`: `ds5319.pdf` (STM32F103x8/B datasheet, for f_LSI) and the `mp41_*.txt` grep
  extracts; `pypdf` was already present from the earlier investigation task.
