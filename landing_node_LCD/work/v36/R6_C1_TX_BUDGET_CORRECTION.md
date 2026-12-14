# R6 — C1: CAN TX budget correction

Narrow correction of `ican_tx_budget()`. No other behaviour changed.

| | |
|---|---|
| branch | `fix/v36-nand-can-flow-control` |
| starting HEAD | `8c4f667c055b2d4215d59319064be4cb7fe431e9` (verified equal before any edit) |
| after this work | **same HEAD** — working tree modified, **no commit created** (as instructed) |
| source changed | `app/ican.c` only (one function + its comment) |
| tests added | `tests/model/tx_budget_model.js`, registered in `tests/run-tests.ps1` |

## 1. The error being corrected

The R6 implementation derived the mailbox wait from

```
iterations = 130 x (72e6 / 1000) / (kbps x 8)          -- the "8" was an assumed loop cost
```

The final audit disassembled the compiled loop and found **13 instructions with three separate
APB1 reads of `CAN1->TSR`**, costing **23-26 cycles** per iteration. With the 8-cycle assumption the
budget bought **≈3× the intended wait**:

| rate | budget | intended | actually waited (23-26 c/iter) |
|---|---:|---:|---:|
| 500 kbit/s | 2 340 | 0.26 ms | **0.75-0.85 ms** |
| 100 kbit/s | 11 700 | 1.30 ms | **3.74-4.23 ms** |

## 2. Disassembly evidence for the loop cost

```
08009582  ldr  r0, [r1, #8]   ; CAN1->TSR, r1 = 0x40006400          APB1 read
08009584  lsls r0, r0, #5     ; TME0                               1 cycle
08009586  bmi.n 80095b8       ; not taken                          1
08009588  ldr  r0, [r1, #8]   ; TSR again                          APB1 read
0800958a  lsls r4, r0, #4     ; TME1                               1
0800958c  bmi.n 80095f8       ; not taken                          1
0800958e  ldr  r0, [r1, #8]   ; TSR again                          APB1 read
08009590  lsls r0, r0, #3     ; TME2                               1
08009592  bmi.n 80095fc       ; not taken                          1
08009594  cmp  r3, r2         ; spent vs budget                    1
08009596  bne.n 80095b4       ; taken                              3
080095b4  adds r3, #1         ; spent++                            1
080095b6  b.n  8009582        ; loop                               3
```

**13 instructions.** Three APB1 peripheral reads at ≥2 AHB cycles each (APB1 = HCLK/2) plus two
taken branches (3 cycles each) dominate:

| part | cycles |
|---|---|
| 3 × `ldr` (APB1) | 9-12 |
| 3 × `lsls` | 3 |
| 3 × `bmi` not taken | 3 |
| `cmp` | 1 |
| `bne` taken | 3 |
| `adds` | 1 |
| `b` taken | 3 |
| **total per iteration** | **23-26** |

Setup and exit are *outside* the loop and do not scale with the budget: `push`, three `mov`,
`bl ICAN_Rate`, the zero guard, `muls`, `udiv` (2-12 cycles) and the `s_txWaitMax` update.

## 3. The corrected formula

```c
#define ICAN_TX_FRAME_BITS        130UL   /* 111-bit 8-byte frame + 19 stuff bits, worst case */
#define ICAN_TX_CYCLES_PER_ITER    26UL   /* measured 23-26 on the compiled loop; take the top  */

return (uint32_t)((ICAN_TX_FRAME_BITS * (SYSCLK_HZ / 1000UL)) /
                  ((uint32_t)kbps * ICAN_TX_CYCLES_PER_ITER));
```

**26 is the top of the measured band on purpose:** the budget then buys *at most* one worst-case
frame. At the fast end (23 cycles) the same budget waits 0.23 ms instead of 0.26 ms — always the
conservative direction, never longer than intended.

| property | check |
|---|---|
| divide-by-zero | `if (!kbps) kbps = 100;` retained; `s_rates[]` (`ican.c:1016-1020`) has entries 100 / 250 / 500 only — **no reachable zero**, so the guard is defensive |
| overflow | dividend `130 × 72 000 = 9 360 000` (fits uint32); divisor ≤ `65535 × 26 = 1 703 910` (fits uint32) |
| rounding | truncating division, so the result can only be short, never long (asserted in the test) |
| zero budget | smallest possible quotient is `9 360 000 / 1 703 910 = 5` → never 0 |
| unsupported rates | formula is defined for every 1..65535 kbit/s; only 100/250/500 are reachable |
| 130-bit target | **unchanged** |

## 4. Budgets before and after

| rate | old budget | new budget | wait @26 c/iter | wait @23 c/iter |
|---|---:|---:|---:|---:|
| 500 kbit/s | 2 340 | **720** | **0.260 ms** | 0.230 ms |
| 250 kbit/s | 4 680 | **1 440** | **0.520 ms** | 0.460 ms |
| 100 kbit/s | 11 700 | **3 600** | **1.300 ms** | 1.150 ms |

The new wait **never exceeds the previous implementation's** (0.26 < 0.85 ms at 500 kbit/s), which
is the direction the brief required.

## 5. Compiled verification

Rebuilt with the production toolchain; both images rc 0. The new `ican_tx` disassembly shows the
constant took effect and the loop is untouched:

```
08009572  mov.w r2, #26          ; ICAN_TX_CYCLES_PER_ITER   (was: lsls r3,r3,#3  -> x8)
0800957a  muls  r3, r2           ; kbps x 26
0800957c  ldr   r2, [pc,#132]    ; 0x008ed280 = 9 360 000
08009580  udiv  r2, r2, r3       ; budget = 9 360 000 / (kbps x 26)
08009584  movs  r3, #0           ; spent = 0
08009586  ldr   r0, [r1, #8]     ; ---- loop body unchanged, same 13 instructions ----
```

Both the `it eq / moveq r3,#100` zero guard and the `0x008ed280` constant are present, exactly as
intended. **CPU-cycle bound, not a measurement** — interrupts (RX0 priority 1, the 1 kHz tick) can
only extend the wall-clock time, so the values above are a bound on the CPU work, not on the clock.

## 6. Recalculated receive-service interval

Same path as the audits — `session_tick → discovery_tick → read_tick → ICAN_Service → drain(≤31) →
STORE_Tick → PROTO_ServiceSession` — with the corrected TX term:

| component | 500 kbit/s | 100 kbit/s | basis |
|---|---|---|---|
| drain ≤31 frames, handler 3-10 µs | 0.10-0.31 ms | 0.10-0.31 ms | [C] |
| **≤2 answers × corrected budget** | **0.46-0.52 ms** | 2.30-2.60 ms | [D]+[C] |
| one `STORE_Tick` erase (30 000 × 8-9 c) | 3.33-3.75 ms | 3.33-3.75 ms | [D] |
| session / discovery / ring bookkeeping | <0.05 ms | <0.05 ms | [S] |
| `read_tick`, only if armed before the upload | ≤0.60 ms | ≤0.60 ms | [C] |
| `USB_Poll` + `UIO_Poll` | ≈0.20 ms | ≈0.20 ms | [E] |
| ISR steals (≈16 frames × 10 µs) | ≈0.16 ms | ≈0.16 ms | [E] |
| **worst pass, no read armed** | **4.5-5.0 ms** | 6.3-7.4 ms | [C] |
| **worst pass, read armed earlier** | **5.1-5.6 ms** | 6.9-7.7 ms | [C] |

| rate | worst pass | ring window (31 slots) | margin | frames arriving (worst) | frame margin | safety factor |
|---|---|---|---|---|---|---|
| **500 kbit/s** | 5.6 ms | 6.89 ms nominal / 8.06 ms worst | **1.3-1.8 ms (19-26 %)** | **25.2 of 31** | **5.8 frames (19 %)** | **1.23** (nominal) / 1.44 (worst frame) |
| 100 kbit/s | 7.7 ms | 34.4 / 40.3 ms | 26.7 ms (78 %) | 6.9 of 31 | 24 frames | 4.5 / 5.2 |

**The correction restores the margin the R6 report claimed.** Before C1 the two-answer term was
1.5-1.7 ms and the pessimistic pass reached 6.8 ms (≈1 % margin). It is now 5.6 ms with 19 % margin.

Ring capacity is unchanged and not double counted: **31 usable slots** (32 allocated, one reserved),
plus an unclassified 3-deep FIFO0 held as reserve.

## 7. Flash / RAM impact

| | before C1 | after C1 | delta |
|---|---:|---:|---:|
| `.text` | 42 588 B | **42 592 B** | **+4 B** |
| `.rodata` | 8 216 B | 8 216 B | 0 |
| `.data` | 48 B | 48 B | 0 |
| `.bss` | 15 624 B | 15 624 B | 0 |
| `._user_heap_stack` | 2 048 B | 2 048 B | 0 |
| **RAM used** | 17 720 B | **17 720 B** | **0** |
| **FLASH image** | 51 136 B | **51 140 B** | **+4 B** (90.80 % → 90.80 %) |

No new buffer, no new state, no stack change. The 2 048 B stack reserve and the 2 760 B margin are
untouched.

## 8. Tests

| suite | executed? | result |
|---|---|---|
| `tests/model/tx_budget_model.js` (**new**) | **yes** | **PASS — 40 checks** |
| `ring_model.js` / `session_model.js` / `expiry_model.js` / `prep_model.js` | yes | **PASS** 33 / 40 / 86 / 58 |
| full suite (`tests/run-tests.ps1`) | yes | **PASS** — "all 5 JavaScript mirror program(s) pass; the 3 C program(s) were NOT run (no host compiler)", rc 0 → **257 checks total** |
| `can_ring_test.c`, `proto_session_test.c`, `session_expiry_test.c` | **no** | **NOT RUN** (no x86 compiler) |
| production `store.c` + `nand_stub.c` under QEMU | **no** | **NOT RUN** (`qemu-system-arm` exits `0xC0000135`) |

What the new test covers: the three reachable rates (720 / 1 440 / 3 600), the zero-rate fallback,
truncation direction, the 1 kbit/s and 65 535 kbit/s boundaries (360 000 / 5, never 0), the 32-bit
safety of both operands, monotonicity, the "wait never exceeds one worst-case frame at 26 cycles"
identity, and that the corrected budget is strictly smaller than the old one at every rate.

**Test defect found and fixed during this work:** the first version of `waitUs()` divided by
`SYSCLK_KHZ × 1000` instead of `SYSCLK_KHZ / 1000`, i.e. it was 1000× short and six equality checks
failed. The arithmetic mirror was wrong, not the firmware — corrected and re-run to 40/40.

The test is a **JavaScript transcription** of the expression; it proves the arithmetic, not that the
compiler emits it (that was verified with `objdump`) and not any wall-clock timing.

## 9. Remaining uncertainties

1. The 23-26 cycles/iteration is **derived** from the instruction mix and the assumption that an
   APB1 read costs ≥2 AHB cycles. It is not measured. If the true cost is higher than 26, the wait
   is proportionally longer than 0.26 ms — the budget would need the same treatment again.
2. ISR execution during the spin is unquantified; the values above are CPU-cycle bounds.
3. `ICAN_TX_CYCLES_PER_ITER` is a property of *this* compilation. A different optimisation level or
   compiler version must re-check the loop (the constant is the contract).
4. The erase term (3.33-3.75 ms) is still a blind-delay derivation; the fitted NAND part is
   unidentified.
5. No hardware measurement of anything in this document exists.
