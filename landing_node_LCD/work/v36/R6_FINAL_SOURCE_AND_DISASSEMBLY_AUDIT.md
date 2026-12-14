# R6 — final source and disassembly audit

> **AMENDMENT (C1).** The iteration budgets quoted in this document (2 340 at 500 kbit/s, 11 700 at
> 100 kbit/s) are the ones that were *committed and audited*; they were derived from an 8-cycle
> assumption that §3 of this very document disproves. C1 corrected the constant to 26 cycles, so the
> budgets are now **720 / 1 440 / 3 600** at 500 / 250 / 100 kbit/s and the wait is the intended
> **0.26 / 0.52 / 1.30 ms**. Everything else below — the 13-instruction loop, the 23-26 cycle cost, the
> `0x008ed280` constant, the no-retry argument and the TX-semantics table — stands unchanged.
> See `R6_C1_TX_BUDGET_CORRECTION.md`.


Read-only. Nothing in `firmware_4` was modified; no build, flash, COM5, CAN or NAND operation.
ELF audited: `app/out/lcdnode.elf`, 627,988 B, sha256 `67504242B6836357…`, built 2026-12-08 15:12.

## 1. State (verified first)

| | |
|---|---|
| branch | `fix/v36-nand-can-flow-control` |
| HEAD | `8c4f667c055b2d4215d59319064be4cb7fe431e9` |
| parent | `992d9b16558f07184714087081274c3808de6c37` |
| main / origin/main | `cc758bd` (ancestor of HEAD ✓), not pushed |
| firmware_4 source + tests | **clean** (only `out/` artifacts and `obj/` untracked) |
| investigation documents | `CAN_RX_CACHE_*.md` ×3 present, untouched |

## 2. Audit A — the committed diff

`git diff --stat HEAD^..HEAD` = **11 files, +924/−14**, all expected: `ican.c` +79, `ican.h` +4,
`store.c` +152, `store.h` +10, `proto.c` +24, `prep_model.js` (new), `run-tests.ps1` +2/−2 and the
four `work/v36` documents. `firmware_2/`, `firmware_3/`, GUI, host tools, linker script and build
script are **not** in it.

| # | check | result |
|---|---|---|
| 1 | R5 intact | **yes** — `proto.c:201-204` still the pure predicate, no state write |
| 2 | no unrelated change | **yes** |
| 3 | one protocol-loop call site | **yes** — `proto.c:2029`. The only other call is `store.c:1141` inside `STORE_MapSave` |
| 4 | `STORE_MapSave` prepares independently | **yes** — `store.c:1139-1148` loops `STORE_Tick()` then aborts on failure. Its object is `uint8_t buf[1024]` (`store.c:991`) = 1 page = **exactly one block**, the same cost this path had before R6 |
| 5 | no multi-block erase in the DATA handler | **yes** — `STORE_Begin` (`store.c:600-645`) contains no NAND call; no block loop survives (only the comment at `:124` quoting the old code) |
| 6 | no alternate path erases several blocks synchronously | **yes for multi-block.** One **single-block** erase does remain in a handler: `dir_commit()` → `NAND_EraseBlock` at `store.c:436`, from `STORE_End` (`proto.c:696`). One block, and the host is not streaming while it waits for END, so the ring is not at risk — listed, not omitted. `disk.c:123`/`:289` erase one block each from USB, never from CAN; `nand.c:186` is the boot self-test |
| 7 | `STORE_End` refuses before `UP_READY` | **yes** — `store.c:764-774`, returns 6 and closes the upload |
| 8 | abort resets preparation, no NAND command | **yes** — `store.c:855-866` clears five fields; no NAND call in the function |
| 9 | commit / recovery unchanged | **yes** — `dir_commit` (`store.c:386-446`) and the R1 generation sets are absent from the diff |
| 10 | final ACK after verified commit | **yes** — `proto.c:711-714` only after `STORE_End()==0`, which requires exact length, CRC, the tail program and `dir_commit` with read-back |

## 3. Audit B — `ican_tx()` in machine code

`nm`: `ican_tx` is a real function at `0x08009564` (0xA8 B, `t`), **not inlined**; `ICAN_Send`
calls it with `bl 0x8009564` and tests `r0` (`0x8009616 cbnz`).

### 3.1 The spin loop, verbatim

```
8009582  ldr  r0, [r1, #8]      ; CAN1->TSR (r1 = 0x40006400)
8009584  lsls r0, r0, #5        ; bit 26 TME0
8009586  bmi.n 80095b8          ; mailbox 0 free
8009588  ldr  r0, [r1, #8]
800958a  lsls r4, r0, #4        ; bit 27 TME1
800958c  bmi.n 80095f8
800958e  ldr  r0, [r1, #8]
8009590  lsls r0, r0, #3        ; bit 28 TME2
8009592  bmi.n 80095fc
8009594  cmp  r3, r2            ; spent vs budget
8009596  bne.n 80095b4
80095b4  adds r3, #1
80095b6  b.n  8009582
```

**13 instructions, with three APB1 reads of the same register** (the compiler did not fold them —
each test sees the latest state). No call inside the loop.

### 3.2 Cost per iteration

| part | cycles |
|---|---|
| 3 × `ldr` from APB1 (0x40006408; APB1 = HCLK/2, peripheral latency ≥2) | **9-12** |
| 3 × `lsls` | 3 |
| 3 × `bmi` not taken | 3 |
| `cmp` | 1 |
| `bne` taken (refill) | 3 |
| `adds` | 1 |
| `b` taken | 3 |
| **total** | **23-26** |

The 8 cycles/iteration assumed in the R6 documents is **wrong by a factor of ≈3**.

### 3.3 Budget verified, wait 3× larger than reported

`ican_tx_budget()` was inlined into `ican_tx` and compiles as intended: `0x800956c bl ICAN_Rate`,
`0x8009570 subs r3,r0,#0` / `it eq` / `moveq r3,#100` (zero guard present), `lsls r3,r3,#3`,
`udiv r2, 9_360_000, r3`. The literal `0x008ED280` = **9 360 000** = 130 × 72 000 ✓ → budget
**2 340** at 500 kbit/s, **11 700** at 100 kbit/s, as documented.

| rate | iterations | ×23 | ×26 | wall clock, no ISR | documented |
|---|---|---|---|---|---|
| 500 kbit/s | 2 340 | 53 820 | 60 840 | **0.75-0.85 ms** | 0.26 ms |
| 100 kbit/s | 11 700 | 269 100 | 304 200 | **3.74-4.23 ms** | 1.30 ms |

Interrupts only extend it (RX0 priority 1 and the 1 kHz tick run during the spin), so a **strict**
wall-clock bound cannot be given from source alone; the CPU-cycle bound above is the one to use.
`ICAN_Rate` is a 3-instruction table lookup over rodata at `0x0800e684` with no reachable zero
entry, and the `udiv` cannot overflow (24-bit constant, divisor ≥800).

### 3.4 Versus the old code

Old spin: 40 000 × ~8 cycles (a 4-instruction body) = 320 000 = **4.44 ms** — the R6 document's
4.4 ms is right. New: **0.75-0.85 ms**. The improvement is **≈5×, not 17×**, and the absolute wait
is 3× the reported 0.26 ms.

## 4. TX semantics — what a drop costs, per frame class

`ican_tx` is called by `ICAN_Send` (all answers), `ICAN_SendButton`, `ICAN_TestAck` and the doctor
reply. Every CAN answer goes `send_frame()` → `ICAN_Send` (`proto.c:277`).

| dropped frame | consequence | recovered by |
|---|---|---|
| progress ack `ack(0,seq)` | the host ignores status 0 during DATA (host audit §1) — **no consequence** | n/a |
| NAK (any code) | host retries the **whole object** (`upload.js:414`) | safe, wasteful |
| IDENT / PING answer | host re-sends the request | safe |
| discovery halves (`0x7E0`) | host re-seeds a round | safe |
| session answers (`0x8B` …) | host times that step out and retries the session | safe |
| **final END ack** | object is **already committed**, host does not know, re-uploads the object; COW allocates a fresh run, so the previous generation stays recoverable until the new commit | `upload.js:422-428` waits 10 × 400 ms |

No caller tests `ICAN_Send`'s return (it is `void`) and none assumes the frame left.

**Unresolved protocol consequence:** a lost final ack after a successful commit is recovered only
by a full object re-upload — the protocol has no "already committed" answer. Pre-existing, not
introduced by R6, and not fixable without a protocol change (forbidden this round).

## 5. Summary of audit-B findings

| finding | severity |
|---|---|
| **F-B1** the per-iteration cost is 23-26 cycles, so the TX wait is 0.75-0.85 ms at 500 kbit/s, not 0.26 ms; two answers cost 1.5-1.7 ms | **material** — the combined timing margin in the R6 report is optimistic (see the timing audit) |
| F-B2 the budget constant itself is correct (9 360 000 / (kbps×8)) and the zero guard is compiled in | none |
| F-B3 `ican_tx` is not inlined; one function, one behaviour | none |
| F-B4 `ICAN_Rate` cannot return 0 | none |
| F-B5 no retry means a lost END ack costs a whole re-upload | low, pre-existing |
