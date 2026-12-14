# R6 — C1 independent verification

Read-only challenge of the C1 correction. Nothing was modified, built, flashed or transmitted.
The only file this task creates is this document.

## 1. Starting state (recorded before reading the diff)

| | |
|---|---|
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `8c4f667c055b2d4215d59319064be4cb7fe431e9` — **matches the expected commit** |
| working tree | the uncommitted C1 change plus pre-existing noise; no reset/stash/checkout performed |
| `landing_node_LCD/tools/` | **7 pre-existing modifications, still 7**, untouched |
| production source touched by C1 | **`app/ican.c` only** (`git diff -- firmware_4/app` shows hunks in that one file; the rest of the diff is `app/out/*` build output) |

## 2. Files inspected

`app/ican.c` (diff, `ican_tx`, `ICAN_Send`, `s_rates`, `ICAN_Rate`), `app/board.h`, `app/main.c`
(clock tree), `firmware_4/system_stm32f10x-.c`, `tests/model/tx_budget_model.js`,
`tests/run-tests.ps1`, the production ELF, and the ELF committed at HEAD (extracted read-only).

## 3. The formula, verbatim

```c
#define ICAN_TX_FRAME_BITS        130UL
#define ICAN_TX_CYCLES_PER_ITER    26UL

static uint32_t ican_tx_budget(void)
{
    uint16_t kbps = ICAN_Rate();
    if (!kbps) kbps = 100;
    return (uint32_t)((ICAN_TX_FRAME_BITS * (SYSCLK_HZ / 1000UL)) /
                      ((uint32_t)kbps * ICAN_TX_CYCLES_PER_ITER));
}
```

Independently recomputed:

| expression | value | check |
|---|---|---|
| `130 × (72 000 000 / 1000)` | **9 360 000** | fits `uint32` ✓ |
| `65535 × 26` (largest divisor) | **1 703 910** | fits `uint32` ✓ |
| 500 kbit/s | 9 360 000 / 13 000 = **720** exact | matches ✓ |
| 250 kbit/s | 9 360 000 / 6 500 = **1 440** exact | matches ✓ |
| 100 kbit/s | 9 360 000 / 2 600 = **3 600** exact | matches ✓ |
| smallest quotient | 9 360 000 / 1 703 910 = 5.49 → **5** | never 0 ✓ |
| zero rate | replaced by 100 before dividing | no divide-by-zero ✓ |
| truncation | floor — the wait can only be short, never long ✓ |

**PASS.** Exact at all three reachable rates; integer bounds hold.

The 130-bit constant also verifies independently: 111 fixed bits + 19 stuff bits, where
19 = floor(98/5) over the stuffable region (SOF…CRC = 1+11+1+1+1+4+64+15 = 98). Figures quoting
"135 bits" use a different accounting; 130 is defensible and is **not** changed by C1. **PASS.**

## 4. Independent cycle count

From the production ELF (`ican_tx` at `0x08009564`), the loop is 13 instructions:
`ldr,lsls,bmi` ×3, then `cmp,bne,adds,b`.

| component | cycles | provenance |
|---|---|---|
| 3 × `lsls` | 3 | 1 each, architectural |
| 3 × `bmi` not taken | 3 | 1 each, architectural |
| `cmp` | 1 | architectural |
| `bne` taken | 3 | pipeline refill |
| `adds` | 1 | architectural |
| `b` taken | 3 | pipeline refill |
| **instruction-only subtotal** | **14** | **exact, not estimated** |
| 3 × `ldr` from APB1 | **6-12** | **bus-dependent (§5)** |
| **total** | **20-26** | 20 at 2 HCLK/read, 23 at 3, **26 at 4** |

The instruction part is exact; the whole uncertainty is the three peripheral reads.

## 5. APB1 timing — the load-bearing assumption

From **production source**:

| fact | value | reference |
|---|---|---|
| HSE / PLL | 8 MHz ×9 → **72 MHz** | `board.h`, `main.c:92` (`PLLMULL9`) |
| AHB | `HPRE_DIV1` → HCLK 72 MHz | `main.c:45,76,89,107,121` |
| **APB1** | **`PPRE1_DIV2` → 36 MHz** | `main.c:89` (comment "APB1 = 36 MHz") and same lines |
| APB2 | `PPRE2_DIV1` → 72 MHz | same |
| flash | **2 wait states, prefetch on** | `main.c:85` (`FLASH_ACR_LATENCY_2 \| FLASH_ACR_PRFTBE`) |
| CAN1 sits on | APB1 (`0x40006400`) | the loop's own literal |

**The bus relationship is real:** APB1 at HCLK/2 means one APB1 clock = two HCLK periods, and a
peripheral access needs at least two APB1 clocks (address + access) = **≥4 HCLK**. That is exactly
the figure which produces 26. So 26 is **not a pessimistic fudge — it is the architectural floor
for a /2-prescaled APB**, which makes it a defensible *minimum of the worst case*.

But: the exact bridge latency is not documented in this repository and was not measured. If the
bridge needs a third APB1 clock, the loop costs 6 HCLK more per read (32 cycles).

**Verdict: CONDITIONAL.** Sourced and directionally conservative, not proven. Flash wait states
cannot be bounded from source either (52-byte loop vs a 16-byte prefetch buffer, two taken
branches per iteration); any residual flash penalty pushes the cost **up**, i.e. toward the
conservative side.

## 6. What the budget delivers

| rate | budget | ×26 cycles | time @72 MHz | intended (130 bits) | if 26 correct | if 23 | if 32 |
|---|---:|---:|---:|---:|---|---:|---:|
| 500 | 720 | 18 720 | **260 µs** | 260 µs | **0 %** | −12 % | +23 % |
| 250 | 1 440 | 37 440 | 520 µs | 520 µs | 0 % | −12 % | +23 % |
| 100 | 3 600 | 93 600 | 1 300 µs | 1 300 µs | 0 % | −12 % | +23 % |

The formula limits the CPU time to the intended 130-bit budget **exactly if 26 is correct**; across
the plausible 23-26 band the delivered wait is 0.23-0.26 ms, and even at a hypothetical 32 cycles it
is 0.32 ms.

The code it replaced (budget 2 340, same 23-26 cycles) waited **0.75-0.85 ms**. C1 is a genuine ~3×
improvement, and **never longer than the previous implementation at any plausible cycle count**.

**Verdict: CONDITIONAL PASS** — direction and magnitude established; the exact constant rests on §5.

## 7. Test model assessment (`tests/model/tx_budget_model.js`)

| check | finding |
|---|---|
| faithful to production arithmetic | **yes** — `FRAME_BITS=130`, `CYCLES=26`, `SYSCLK_KHZ=72000`, `if (k===0) k=100`, `Math.floor` mirroring C's truncating division |
| `waitUs()` dimensionally correct | **yes** — after its own repair it is `(b*cyc)/(SYSCLK_KHZ/1000)` = cycles ÷ 72 cycles-per-µs. Its first version divided by 72 000 000 (1000× short); that defect is documented and gone |
| all supported bitrates covered | **yes** — 100 / 250 / 500 plus the 0 fallback |
| boundary cases meaningful | **yes** — 1 kbit/s → 360 000, 65 535 → 5 (never 0), the 9 360 000 / 1 703 910 integer limits, monotonicity, truncation direction |
| does it merely re-assert the 26 assumption? | **it re-asserts 26 and cannot validate it** — the header says so. What it proves is the arithmetic *around* that constant, against independently written expected values (720/1 440/3 600), not against the implementation's own output |

Registration in `tests/run-tests.ps1` is present. **PASS for the arithmetic; NOT PROVEN for the
constant**, correctly labelled.

## 8. Receive-service interval, reconstructed

| component | 500 kbit/s | 100 kbit/s |
|---|---|---|
| drain ≤31 frames (handler 3-10 µs) | 0.10-0.31 ms | same |
| 2 answers × corrected budget (23-26 c) | **0.46-0.52 ms** | 2.30-2.60 ms |
| one erase (30 000 × 8-9 c from `nand_wait`) | 3.33-3.75 ms | same |
| session / discovery / ring | <0.05 ms | same |
| `read_tick` (only if armed pre-upload) | ≤0.60 ms | same |
| `USB_Poll` + `UIO_Poll` **[E]** | ≈0.20 ms | same |
| ISR steals **[E]** | ≈0.16 ms | same |
| **my worst pass, no read** | **4.30-4.99 ms** | 6.14-7.07 ms |
| **my worst pass, read armed** | **4.90-5.59 ms** | 6.74-7.67 ms |
| claimed in the C1 report | 4.5-5.0 / 5.1-5.6 | 6.3-7.4 / 6.9-7.7 |

**The claimed figures verify** — my reconstruction is within 0.2 ms and, where it differs, the
reported numbers are the *more conservative* ones. **PASS.**

Ring: **31 usable slots** (32 allocated, one reserved), plus a **separate 3-deep FIFO0, not counted**.

| | 500 kbit/s | 100 kbit/s |
|---|---|---|
| nominal window | **6.89 ms** | 34.4 ms |
| worst-frame window | **8.06 ms** | 40.3 ms |
| frames arriving during the worst pass | **25.2** | 6.2 |
| remaining capacity | **5.8 of 31 (18.7 %)** | 24.8 |
| safety factor | **1.23** nominal / 1.44 worst-frame | 4.5 / 5.2 |

**The 500 kbit/s case has adequate calculated margin** (19 % of the ring, 23 % of the window, FIFO
not counted). **PASS**, with the caveat that 25.2 frames assumes the pessimistic 5.59 ms pass; the
ordinary pass (≈3.6 ms) leaves 14 frames.

## 9. Unrelated behaviour — proven, not asserted

C1 build vs R6 build, by symbol address and size:

| symbol | R6 | C1 | verdict |
|---|---|---|---|
| `ican_tx` | `0x08009564` / 0xA8 | `0x08009564` / **0xAC** | same address, +4 B (the `mov.w r2,#26` / `muls`) |
| `ICAN_Send` | `0x0800960c` / 0x28 | **`0x08009610`** / 0x28 | shifted by **exactly +4**, size identical |
| `ICAN_Rate` | `0x0800954c` / 0x18 | `0x0800954c` / 0x18 | identical |
| `STORE_Tick` | `0x08004320` / 0x78 | `0x08004320` / 0x78 | **identical** |
| `STORE_Begin` | `0x080044bc` / 0x1B4 | `0x080044bc` / 0x1B4 | identical |

Nothing **before** `ican_tx` moved; everything **after** is displaced by exactly the 4 bytes it
grew. Conclusive isolation: TX ordering, return semantics, counters, ACK/NAK payloads, session
lifecycle, NAND preparation, incremental erase, host protocol and RX ring are untouched. **PASS.**

### Finding F1 — not a C1 defect, but a hazard

The ELF **committed at HEAD** is **stale**: 638 204 B, `ican_tx` at `0x0800931c` still containing
`movw r3,#40001` (the old 40 000-iteration spin) and **no `STORE_Tick`** — a pre-R6 binary. R6 and
C1 both deliberately left build outputs uncommitted, so this is expected, not a regression.

**Consequence:** `app/out/*` in git must not be flashed or used as an audit baseline; only a locally
built image reflects the source. Recommend committing rebuilt artifacts (or git-ignoring
`app/out/`) before any bench session.

## 10. Remaining uncertainties and verdict

| # | uncertainty | effect if wrong |
|---|---|---|
| 1 | APB1 read latency (4 HCLK assumed) is architectural, not measured | at 6 HCLK/read the loop costs 32 cycles → wait 0.32 ms (+23 %) |
| 2 | flash/prefetch interaction inside a 52-byte loop (16-byte buffer) | can only lengthen the loop, i.e. move the wait toward #1's value, never beyond the old 0.85 ms |
| 3 | ISR execution during the spin | unquantified; all figures are CPU-cycle bounds, not wall-clock guarantees |
| 4 | the erase term (3.33-3.75 ms) is a blind-delay derivation, part unidentified | dominates the worst pass; a slow erase is the real risk, not TX |
| 5 | the committed `app/out/*` images are stale (F1) | wrong image on the bench if used |
| 6 | no hardware measurement of anything in this document exists | every number is CPU-cycle arithmetic |

### Verdict summary

| item | verdict |
|---|---|
| formula arithmetic (720 / 1 440 / 3 600, overflow, truncation, zero-guard) | **PASS** |
| 130-bit target constant (111 + 19, the 19 = floor(98/5)) | **PASS** |
| 72 MHz, APB1 = 36 MHz, 2 flash wait states — from production source | **PASS** |
| 26 cycles per iteration | **CONDITIONAL** — defensible architectural floor (APB1 at HCLK/2 ⇒ ≥4 HCLK per read), never measured |
| budget delivers the intended 130-bit time | **CONDITIONAL** on that constant; exact if 26 is right, 0.23-0.32 ms across the plausible band |
| test model | **PASS** for the arithmetic, **NOT PROVEN** for the constant — and documented as such |
| receive-service interval and 500 kbit/s ring margin | **PASS** — 19 % ring margin; the claimed figures verify and are conservative |
| unrelated behaviour unchanged | **PASS** — proven by symbol address/size: one function, +4 bytes |

**Overall verdict: the C1 correction is justified and ready for the next audit — CONDITIONAL on the
26-cycle constant.** The constant is a plausible architectural floor, not a measurement; it is
conservative relative to the 8 it replaced and strictly shorter than the old implementation at every
plausible cycle count. No change outside `ican_tx_budget()` was found.

**Defect found outside C1's scope: F1, the stale committed firmware image.** Documented only — not
fixed, per the read-only rule.
