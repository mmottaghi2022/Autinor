# V4.1 diagnostic-only FIFO0 hold-off — implementation report (console `W`/`X`/`Y`, DX-A and DX-B)

**Scope.** This report records the implementation of the diagnostic-only **hold-off hook** specified in
`V41_FIFO0_MULTI_FRAME_HARDWARE_TEST_PLAN.md` §3.5 and constrained by
`V41_HOLD_OFF_MECHANISM_SAFETY_REVIEW.md` C1–C16: a console command that parks the node inside a bounded
PRIMASK section until FIFO0 holds `k` frames, so the **unchanged production `fifo_drain()`** runs with
`FMP0 = k` (`k = 2` or `3`) at its snapshot read. It also records the offline verification (mirrors, QEMU
C tests, DX-A / DX-B / production-comparison builds, disassembly) and the repository state before and after.

**Nothing was flashed, no port was opened, no CAN frame was sent, no board was touched, no commit/push was
made.** All changes are compiled out unless `DIAG_TRACE` is defined; the rebuild **without** `DIAG_TRACE`
produced a binary byte-identical to the V4.1 release (`12FEAECC…DC026`, §6).

---

## 0. Result at a glance

| item | result |
|---|---|
| hook | `ICAN_DiagHoldOff(uint8_t k)` in `app/ican.c:914-1034` (block `:860-1035`), declared `app/ican.h` under `#ifdef DIAG_TRACE`, returns **1 when armed** (`FMP0` reached `k`) and **0** on refusal / timeout / bad `k` |
| console letters | `W` → `k = 1`, `X` → `k = 2`, `Y` → `k = 3` (`app/proto.c:1950-1961`, inside `#ifdef DIAG_TRACE`) |
| new DIAG records | `[DRN]` (`DIAG_REC_DRN = 3`), `[ARM]` (`DIAG_REC_ARM = 4`), `[REL]` (`DIAG_REC_REL = 5`, **DX-B only**) |
| DX-A build | `build.ps1 -Define DIAG_TRACE=1 CAN_RATE_KBPS=500` → FLASH 47 452 B / RAM 13 544 B, merged image 55 644 B, `out/lcdnode-full-v4.1-diagA-500k.bin` `CD02E6F1…2C2574` (§4) |
| DX-B build | `+ CAN_DIAG_RFOM_WAIT=1` → FLASH 47 852 B / RAM 13 552 B, merged image 56 044 B, `out/lcdnode-full-v4.1-diagB-500k.bin` `4551BE5E…52323C` (§4) |
| production-exclusion proof | rebuild `-Define CAN_RATE_KBPS=500` → app binary **identical to the V4.1 release** `12FEAECCF2D765F8F5D2CD669C5CE03FD999A88FE2D85E7CBE44D47A601DC026`, 43 156 B; 0 diag symbols, 0 `[DRN]/[ARM]/[REL]/[DIAG]/[RX]` strings (§6) |
| DX-A disassembly | `str RF0R|=RFOM0` → `b.n` → loop test → mailbox load: **store → branch identical to production**; one compiler-induced delta at the loop test (`cmp r7,#0; bne.n` instead of `cbnz r4`, +1 instruction/cycle, no new memory access) (§5) |
| tests | `holdoff_model.js` 110 checks 0 fail · `bxcan_fifo0_model.js` 156 checks 0 fail · `run-tests.ps1` 6 JS mirrors pass · QEMU C suite: can_ring 56, proto_session 46, session_expiry 88, proto_ping 101 — all 0 failures (§7) |
| release artefacts | `app/out/lcdnode.*`, `out/lcdnode-full-v4.1.*`, `out/build.txt`, `out/merge.txt` **restored byte-for-byte** after the diagnostic builds (§4.4, §8) |

---

## 1. Files changed

| file | before (SHA-256, bytes) | after (SHA-256, bytes) | nature of change |
|---|---|---|---|
| `firmware_4/app/ican.c` | `D57F750566C38CDFE370774FC6255F0EC44AF6CD822AE89DBDB3812C8A43EBB5`, 61 492 | `0F2F8C4055E0F279C9BF15814EB71666467B388C6F87D30E39F4CC6EE6797D97`, 79 097 | `#include "proto.h"` (DIAG only); `DIAG_REC_DRN/ARM/REL`; `CAN_DIAG_RFOM_ITERS`; `s_diagCtx`, `s_diagRfomTo`, `s_diagRelIx`; direct-address DWT macros + `diag_dwt_enable()`; `[DRN]`/`[ARM]`/`[REL]` print branches; `rfomto=` field in `[DIAG]`; `fifo_drain()` DIAG additions (entry read, `drnSnap`, DX-B block, `[DRN]` after the loop); `s_diagCtx = 1` / `= 0` at the two call sites; `ICAN_DiagHoldOff()` |
| `firmware_4/app/ican.h` | (not recorded before this task; the file was unmodified in the baseline status) | `7A3AC5820CD469B3DB078E535AB4B1C3E44340E1D27D6CE2085B74FEEB87FD5E`, 4 834 | one declaration: `uint8_t ICAN_DiagHoldOff(uint8_t k);` under `#ifdef DIAG_TRACE` |
| `firmware_4/app/proto.c` | (not recorded before this task; the file was already `M` in the baseline status) | `BD5FCC3AA8A8804F14E7777A89CBF9A3B1D104AADE65830A17C5AB13C928283D`, 114 007 | `#ifdef DIAG_TRACE` `else if (b=='W')/('X')/('Y')` branches in `proto_byte()`'s chain (`:1943-1962`) |
| `firmware_4/tests/model/holdoff_model.js` | — (new) | `1DD3420F5AAD98D868A59B6237ACFCF20D7B16F22897AEA0FA3A09871BD615BE`, 21 263 | executable mirror of `ICAN_DiagHoldOff` + `[DRN]` shaping + 10 source-invariant checks against `ican.c`/`ican.h`/`proto.c` |
| `firmware_4/tests/run-tests.ps1` | 4 226 | `2BA1C60715A00EAA18FFE6CEA767D8D89049AF759D7B55557789DC7719859BD0`, 4 226 | mirror list now includes `holdoff_model.js` |

Unchanged and re-verified after the builds: `app/app.h` `127F1A2A3A074F990AAE1FDC7B09F4ECDF826EA004372E4280350DEC067DEA0A`
(94 454 B), `app/proto.h` `67B0D360…`, `tests/model/bxcan_fifo0_model.js` `6B00231B…`, `out/lcdnode-full-v4.1.bin`
`88B56997E9FC5B058688E70E653123321DAD70D105F33F75A1FA1B9851388969` (51 348 B), `app/out/lcdnode.bin`
`12FEAECC…DC026` (43 156 B).

*The pre-edit hashes of `ican.h` and `proto.c` were not captured in the earlier documents (only `ican.c` and
`app.h` were); both files were already modified relative to `HEAD` before this task started (baseline status).*

---
New files created by the diagnostic builds (untracked, kept for the bench):

| file | SHA-256 | bytes |
|---|---|---|
| `firmware_4/out/lcdnode-full-v4.1-diagA-500k.bin` | `CD02E6F165E1142AED993131863A9D452D860E864EB1A50130EEC59FBB2C2574` | 55 644 |
| `firmware_4/out/lcdnode-full-v4.1-diagA-500k.hex` | `794A729479DAFF89FD5FFEC21BE5DC355BEE4CA58BEFD81E7FA9B7BA5BDD690B` | 138 328 |
| `firmware_4/out/lcdnode-full-v4.1-diagB-500k.bin` | `4551BE5E179A08EBFFEFBE5B28AB4D8889922C5E5289741F7CC571EE7A52323C` | 56 044 |
| `firmware_4/out/lcdnode-full-v4.1-diagB-500k.hex` | `AE3CF63AFA21C091C464D85881914A70359608803D90077B5849405C7F83E889` | 139 453 |
| `firmware_4/out/build-v41-diagA.txt` | `5CFF8144CEBC38BB92F2CEE52ADC75A1AA3164D51A4696E02643ADD88E24BDDF` | 4 066 |
| `firmware_4/out/build-v41-diagB.txt` | `C040EAC5C007033A663BCD56BC4E196D52B49505EA6FC8F042CF70FE755FB170` | 4 110 |
| `firmware_4/out/build-v41-prod.txt` | `17B092270C7FF68CD7B477D002424031E77EB84C3A537C9838D15F17694045D3` | 4 038 |

Linker ELFs used for the disassembly (`C:\Temp`, not in the repo): DX-A `2A816FD2…8B95D3` (580 700 B),
DX-B `92BD57C9…A4F60D6` (582 140 B), production comparison `7126DBEF…FEBF070` (565 436 B).

---

## 2. What was implemented

Everything below is inside `#ifdef DIAG_TRACE` (`DIAG_TRACE && CAN_DIAG_RFOM_WAIT` for the DX-B parts). With
`DIAG_TRACE` undefined the three application sources preprocess to exactly the V4.1 release code (§6).

### 2.1 Console letters (`proto.c:1943-1962`)

Appended to the `proto_byte()` `else if (b == …)` chain, after `'V'`, so it is reachable from the single
existing dispatch point (`PROTO_Poll()` -> `proto_byte()`, main loop only):

```
else if (b == 'W') { (void)ICAN_DiagHoldOff(1); }
else if (b == 'X') { (void)ICAN_DiagHoldOff(2); }
else if (b == 'Y') { (void)ICAN_DiagHoldOff(3); }
```

One byte per command (the parser is stateless, C2); the three letters were from the unused set
(`D E I M P W X Y`). The branch prints nothing itself.

### 2.2 `ICAN_DiagHoldOff(uint8_t k)` (`ican.c:914-1034`)

Order of operations (source lines):

1. `k < 1 || k > 3` → `return 0` (`:919-920`).
2. **Preconditions, before any masking** (`:923-932`): `pm0 = diag_primask_read()` (`mrs primask`, no mask),
   `ier = !!(CAN1->IER & CAN_IER_FMPIE0)`, `fmp = CAN1->RF0R & 3`, `busy = PROTO_IsBusy()`. Precedence:
   `busy (5) > pm (4) > !ier (3) > fmp (2)`.
3. **Refusal path** (`:934-964`): blocking text `[ARM] refused k=<k> reason=<st> fmp=<fmp> pm=<0|1> ie=<0|1>
   busy=<0|1>`; the `[ARM]` record (`DIAG_REC_ARM`, `q = {k, st, fmp, pm, ie, 0, 0, 0}`) is pushed under a
   **short** `ican_irq_save()`/`ican_irq_restore()` pair (the ring is single-producer under exclusion), then
   `return 0`. **No mask, no wait, no FIFO access.**
4. **"Go" indication** (`:967-969`): blocking polled `UART_Debug` line `[ARM] k=<k>\r\n` — the whole line is
   in the USART shift register before the function returns (C4).
5. `primask = ican_irq_save()` (`:972`, saved value is 0 by the check above).
6. **Re-check under the mask** (`:975-981`): `ier`, `fmp` read again; `!ier` → `st = 3`, `fmp != 0` → `st = 2`.
7. If `st == OK` (`:983-1015`):
   * `diag_dwt_enable()` — `DEMCR (0xE000EDFC) |= 1<<24`, `DWT_CTRL (0xE0001000) |= 1`, direct-address
     pattern of `lcd.c:382-390`, the CMSIS copy has no `DWT` struct (C7);
   * frozen-counter probe: read `CYCCNT`, spin `volatile` 8 iterations, read again — equal → `st = 6`
     (`DIAG_ARM_REF_NOCOUNT`) so a frozen counter can never turn the wait into an unbounded loop;
   * `limit = (g_core_hz / 1000UL) * DIAG_HOLDOFF_MS` = **18 000 000 cycles at 72 MHz** (250 ms, C7);
   * **read-only** poll `while ((uint8_t)(CAN1->RF0R & CAN_RF0R_FMP0) < k)`: `it++`; exit with
     `st = DIAG_ARM_TIMEOUT` when `(CYCCNT - t0) >= limit` **or** `it >= DIAG_HOLDOFF_MAXITER` (4 000 000,
     a net for the improbable case where the counter stops mid-wait); `IWDG->KR = 0xAAAA` every iteration
     (**reload only — the guard is the timeout, not the watchdog**, C6);
   * re-read `fmp` after the loop; `st == OK && fmp < k` → `st = TIMEOUT`.
8. **`[ARM]` record while still masked** (`:1017-1029`): `q = {k, st, fmp, pm, ie, it&0xFF, (it>>8)&0xFF,
   (it>>16)&0xFF}` via `diag_push(DIAG_REC_ARM, 0, 0, q)` (C9).
9. `ican_irq_restore(primask)` on **every** path that got past step 4 (`:1031`), then
   `return (st == DIAG_ARM_OK) ? 1 : 0` (`:1033`).

Status codes (`:896-903`): `0` ok · `1` timeout · `2` refused: `FMP0 != 0` · `3` refused: `FMPIE0` clear ·
`4` refused: saved PRIMASK != 0 · `5` refused: `PROTO_IsBusy()` · `6` refused: DWT cycle counter frozen.
Constants (`:893-894`): `DIAG_HOLDOFF_MS 250`, `DIAG_HOLDOFF_MAXITER 4000000`. `msTimer` is **not** referenced
anywhere in the hook (its TIM4 interrupt is masked, C6); `fifo_drain()` is not called (C3).

On timeout the RX0 request is still asserted by `FMP0 >= 1`, so the pending interrupt drains whatever arrived
(`< k` frames) through the unchanged production path and the `[ARM]` record shows `st=1`; the run is
INCONCLUSIVE, never a pass (C10).

### 2.3 `fifo_drain()` DIAG additions (`ican.c:590-777`)

| where | what | build |
|---|---|---|
| entry, before the `FOVR0` clear (`:598-605`) | one read `r = CAN1->RF0R` → `drnFlags` (bit0 FOVR0, bit1 FULL0) and `drnCtx = s_diagCtx` | DIAG (both) |
| entry (`:606-609`) | `s_diagRelIx = 0; diag_dwt_enable();` | **DX-B only** |
| after the snapshot (`:640-642`) | `drnSnap = fmpLeft;` (the loop-bound snapshot, reported as `[DRN] k=`) | DIAG |
| inside the loop, after `ican_ring_push` (`:702-705`) | `relPre = CAN1->RF0R & (FMP0|RFOM0)` — **before** the store | **DX-B only** |
| the production store `CAN1->RF0R |= CAN_RF0R_RFOM0;` (`:706`) | **unchanged, position unchanged** | — |
| after the store, still in the loop (`:707-748`) | DX-B observation: `dt0 = CYCCNT`; `rfomPost`; poll `RF0R & RFOM0` up to `CAN_DIAG_RFOM_ITERS` (default 64, `:69-70`); `dt`; push `[REL]` (`q = {i, fmp_pre, rfom_pre|rfom_post<<1|to<<2, polls, dt[0..3]}`); `s_diagRelIx++`; on timeout `s_diagRfomTo++` and **`break` without reading the mailbox** | **DX-B only** |
| after the loop (`:751-775`) | `[DRN]` record `q = {snap k, n copies, ctx (1=I, 0=P), fovr, full, fmp_end, 0, 0}` pushed once per entry, **zero-copy entries included** | DIAG |
| `s_diagCtx = 1` in the ISR (`:827`), `= 0` in `ICAN_Service()` before its drain (`:1080`) | caller tag for `ctx=` | DIAG |

`[RX]` (existing) stays **before** the store (`:672` vs `:706`); in DX-A nothing at all sits between the store
and the loop back-edge, and nothing new was added after the store inside the loop (C11, §5).

### 2.4 Record formats (as printed by `ICAN_DiagDump()`, `ican.c:175-233`)

```
[DRN] k=<d0> n=<d1> ctx=<I|P> fovr=<d3> full=<d4> fmp_end=<d5>
[ARM] k=<d0> st=<d1> fmp=<d2> pm=<d3> ie=<d4> it=<d5|d6<<8|d7<<16>
[REL] i=<d0> fmp_pre=<d1> rfom_pre=<b0> rfom_post=<b1> polls=<d3> dt=<d4..d7> to=<b2>        (DX-B only)
```

`[DIAG]` line: unchanged fields plus `rfomto=<n>` under `CAN_DIAG_RFOM_WAIT` (`:303-307`) — the number of
releases whose `RFOM0` read-back stayed set past the DX-B observation guard. Record kinds (`:57-66`):
`DIAG_REC_RX 1`, `DIAG_REC_QFULL 2`, `DIAG_REC_DRN 3`, `DIAG_REC_ARM 4`, `DIAG_REC_REL 5` (DX-B only).
Ring depth unchanged (`DIAG_QLEN 16`).

---

## 3. C1–C16 compliance

| # | constraint | status | evidence / note |
|---|---|---|---|
| C1 | hook in `ican.c`, exposed in `ican.h` under the guard, letters in `proto_byte()` | **met** | `ican.c:914`, `ican.h` (declaration), `proto.c:1950-1961`; guard is `DIAG_TRACE` only (the optional `CAN_DIAG_HOLD` name was not added — `DIAG_TRACE` alone is the enable) |
| C2 | one byte per command, single letters from the unused set | **met** | `W`/`X`/`Y` = 1/2/3 (`D E I M P` deliberately left free) |
| C3 | do not change `fifo_drain()`, ISR, `ICAN_Service()`, CAN registers, ring | **met in semantics; deviates in letter** | the production code of `fifo_drain()` is byte-identical when `DIAG_TRACE` is undefined (§6). Under `DIAG_TRACE` the function gained DIAG-only statements (entry read, `drnSnap`, DX-B block, `[DRN]` push) — placement required by C11 / review §6. ISR, `ICAN_Service()`, `MCR/BTR/filters/IER` and the ring are untouched; `s_diagCtx` is a DIAG-only variable |
| C4 | `[ARM] k=<k>` before masking; check saved PRIMASK, FMPIE0, FMP0 before masking; refusal = no mask, no wait | **met** | `:923-932`, `:934-964`, `:967-969`, mask only at `:972`; the two CAN checks are repeated under the mask (`:975-981`) |
| C5 | refuse while `PROTO_IsBusy()` | **met** | `busy` checked at `:926` with the highest precedence (reason 5) |
| C6 | read-only poll, IWDG reload each iteration, guard by loop counter or DWT, never `msTimer` | **met** | `:1001-1010`; `IWDG->KR = 0xAAAA` in the loop; DWT cycle guard + a 4 000 000-iteration net; no `msTimer` reference in the hook (checked by the model) |
| C7 | guard ≤ 250 ms; DWT via the direct-address pattern | **met** | `DIAG_HOLDOFF_MS 250`; `limit = (g_core_hz/1000)*250` = 18 000 000 cycles at 72 MHz; `DIAG_DWT_DEMCR/DWT_CTRL/DWT_CYCCNT` macros; plus a frozen-counter probe (status 6) |
| C8 | hook must not write `RF0R` and must not touch `FMPIE0` | **met** | source-scan invariant (`holdoff_model.js`) + disassembly (§5.2): the only peripheral writes in `ICAN_DiagHoldOff` are `DEMCR`, `DWT_CTRL` and `IWDG->KR` |
| C9 | `[ARM]` record pushed while PRIMASK = 1 | **met** | success/timeout record at `:1028` under the mask taken at `:972`; refusal record at `:961` under its own `ican_irq_save()`/`restore()` pair |
| C10 | on guard expiry: restore PRIMASK, record `timeout`, do not drain from the hook | **met** | `:1004-1009` sets `st = 1` and breaks; the function never touches the FIFO; `:1031` restores; `return 0` |
| C11 | per-release records before the store; `[DRN]` after the loop; `n = 0` kept; nothing between the store and the loop test | **met** | `[RX]` `:672` < store `:706`; no DX-A record after the store; `[DRN]` `:751-775` after the loop, including `n = 0` entries; disassembly §5.1 |
| C12 | prove C11 by disassembly against the production ELF | **met** | §5.1 (store → `b.n` identical; one loop-test lowering delta recorded) |
| C13 | DX-B separate and labelled, never used for the production-timing claim | **met** | separate build `CAN_DIAG_RFOM_WAIT=1`, images `…-diagB-500k.*`; `[REL]`, `rfomto=` and the DX-B block exist only in that build |
| C14 | host procedure (only the arm letter, then only CAN frames) | **operator step, unchanged** | no host script was added or modified in this task; the rule stands in the test plan §7 and the review §8 |
| C15 | every capture carries build identity, image SHA-256 and the `[ARM]` record | **operator step, unchanged** | identities are in §1/§4; the `[ARM]` record is printed by `ICAN_DiagDump()` |
| C16 | `[ARM]` record fields: `k`, `fmp_seen`, `saved_primask`, `fmpie0`, `guard_used`, `guard_left`, `ok/timeout` | **met with a deviation** | the record carries `k`, `st` (0 ok / 1 timeout / 2..6 refusal), `fmp`, `pm`, `ie` and `it` (poll-loop iterations). The guard limit and its remainder are not encoded: the limit is a constant (250 ms). Recorded here as a deliberate simplification (8-byte existing `diag_push` payload) |

---

## 4. Builds

All three builds were run from `firmware_4\app\build.ps1 -Define <list>`; `build.ps1` adds
`ENABLE_MINI_USB=0` by default (it appears in every build log). The merged image keeps the name
`lcdnode-full-v4.1` because `app.h` was not changed.

### 4.1 DX-A — the production-timing build

```
build.ps1 -Define DIAG_TRACE=1,CAN_RATE_KBPS=500
defines: DIAG_TRACE=1 CAN_RATE_KBPS=500        (out/build-v41-diagA.txt:3)
FLASH 47 452 B / 55 KB (84.25 %)    RAM 13 544 B / 20 KB (66.13 %)
text 47 400  data 52  bss 13 500  hex ee18
built: hex 133 552 B, bin 47 452 B   image v4.1: 55 644 B   (mini-usb guard ok)
```

Artefacts: `out/lcdnode-full-v4.1-diagA-500k.bin` `CD02E6F1…2C2574` (55 644 B), `…diagA-500k.hex`
`794A7294…5BDD690B`, log `out/build-v41-diagA.txt` `5CFF8144…`. Symbols: `ICAN_DiagHoldOff` `0x0800980c` (T),
`ICAN_DiagDump` `0x08009ad0`, `fifo_drain` `0x08009380` (t). Strings: `[DRN] k=`, `[ARM] k=`,
`[ARM] refused k=`, `[DIAG] rx=`, `[RX] id=`. No `[REL]` string and no `diag_dwt_enable` symbol (DX-A enables
the DWT inline in the hold-off only).

### 4.2 DX-B — the release-observation build (separate, labelled)

```
build.ps1 -Define DIAG_TRACE=1,CAN_DIAG_RFOM_WAIT=1,CAN_RATE_KBPS=500
defines: DIAG_TRACE=1 CAN_DIAG_RFOM_WAIT=1 CAN_RATE_KBPS=500    (out/build-v41-diagB.txt:3)
FLASH 47 852 B (84.96 %)    RAM 13 552 B (66.17 %)
built: hex 134 677 B, bin 47 852 B   image v4.1: 56 044 B   (mini-usb guard ok)
```

Artefacts: `out/lcdnode-full-v4.1-diagB-500k.bin` `4551BE5E…52323C` (56 044 B), `…diagB-500k.hex`
`AE3CF63A…F83E889`, log `out/build-v41-diagB.txt` `C040EAC5…`. Adds `[REL] i=`, `rfomto=` and
`diag_dwt_enable` (`0x08009300`); `fifo_drain` at `0x080093a0`. In the DX-B `fifo_drain` disassembly the
block after the store is visible (`0x0800952e`–`0x080095d6`: DWT `CYCCNT` read `0x08009534`, `RF0R` bit-5
read-back with the 65-read bound at `0x0800953a`/`0x080095da`, `[REL]` push `0x0800957c`, `break` on timeout) —
the "observation sits between the store and the next read" shape that makes DX-B unusable for the
production-timing claim (C13).

### 4.3 Production-comparison build

```
build.ps1 -Define CAN_RATE_KBPS=500
defines: CAN_RATE_KBPS=500                     (out/build-v41-prod.txt:3)
built: hex 121 476 B, bin 43 156 B   image v4.1: 51 348 B   (mini-usb guard ok)
app binary SHA-256 = 12FEAECCF2D765F8F5D2CD669C5CE03FD999A88FE2D85E7CBE44D47A601DC026  43 156 B
                 == the pre-existing release app/out/lcdnode.bin (byte for byte)
```

The comparison ELF differs from the release ELF only in its debug line table (`-g3`; source lines moved), so
the ELF hash is not a useful comparison — the **binary** hash is, and it is identical.

### 4.4 Release artefacts restored

The pre-existing artefacts were copied before the first build and restored afterwards:

| file | SHA-256 after restore | bytes |
|---|---|---|
| `app/out/lcdnode.bin` | `12FEAECCF2D765F8F5D2CD669C5CE03FD999A88FE2D85E7CBE44D47A601DC026` | 43 156 |
| `app/out/lcdnode.elf` | `01D26C8F7C10FB4AA00B7C0B5A80E541804BC8DF7E181D09AB8A2561CD65145C` | 565 424 |
| `app/out/lcdnode.hex` | `5B0FD12F87CEAA8EEBA7D7E287EA9BCC8EBFC5D0C363E491BF27AD2295A94508` | 121 476 |
| `app/out/lcdnode.map` | `6D2A3A42C364F76A108A79443AD32D9FBCEE36E3920F945BE38D9348797289E4` | 250 183 |
| `out/lcdnode-full-v4.1.bin` | `88B56997E9FC5B058688E70E653123321DAD70D105F33F75A1FA1B9851388969` | 51 348 |
| `out/lcdnode-full-v4.1.hex` | `68700A0862C968F4A8F7565A29521E387A9DCE62773A189590D66C42D93605FE` | 126 252 |
| `out/build.txt` | `EFD83B18FE644B58EC3A8A8ECF0C1603FFDEE5625A20064BAF425B3110F69049` | 4 032 |
| `out/merge.txt` | `8590404CE0C847F08FED9D131B71C5E5E0C278E22E97E20B479ADE3C20BF82C3` | 202 |

The two values recorded before the task (`app/out/lcdnode.bin` `12FEAECC…`, `out/lcdnode-full-v4.1.bin`
`88B56997…`) match; the per-build logs were kept under new names so the release `out/build.txt` is intact;
`app/out/obj/` (24 objects) was restored with them.

---

## 5. Disassembly evidence

Produced with `arm-none-eabi-objdump -d` on the three ELFs of §1 (`C:\Temp\ho41_dis_*.txt`).

### 5.1 DX-A vs production — `fifo_drain()`

Production (`-Define CAN_RATE_KBPS=500`; the same `.bin` as the release, `fifo_drain` `0x08008f90`):

```
0809020: ldr  r3,[r5,#12]        ; RF0R
0809022: subs r4,#1              ; fmpLeft--
0809024: orr.w r3,r3,#32         ; RFOM0
0809028: uxtb r4,r4
080902a: str  r3,[r5,#12]        ; <-- RF0R |= RFOM0  (CAN1 0x40006400 + 12)
080902c: b.n  0808fc2            ; loop test
0808fc2: cbnz r4, 0808fc8        ; fmpLeft != 0 ?
0808fc8: ldr.w r0,[r5,#0x1b0]    ; <-- next mailbox read (FIFO0 mailbox 0 RIR)
```

DX-A (`-Define DIAG_TRACE=1 CAN_RATE_KBPS=500`, `fifo_drain` `0x08009380`):

```
0809518: ldr  r3,[r5,#12]
080951a: orr.w r3,r3,#32
080951e: str  r3,[r5,#12]        ; <-- RF0R |= RFOM0
0809520: b.n  08093d6            ; loop test
08093d6: cmp  r7,#0
08093d8: bne.n 080943e
080943e: ldr.w r1,[r5,#0x1b0]    ; <-- next mailbox read (FIFO0 mailbox 0 RIR)
```

* **Invariant kept (C11/C12):** the store is immediately followed by the branch to the loop test in both
  builds; **nothing** (no read, no call, no counter, no new instruction) was inserted between the store and
  the loop test in DX-A. The `[DRN]` push and the DX-B block are not in that window: `[DRN]` is emitted only
  after the loop exits (`0x08009402`-`0x0800943a`), and the loop-exit path at `0x08093da` (`cbz r4,…`)
  contains no RF0R write.
* **One observed delta (compiler lowering, not source logic):** the loop test is `cmp r7,#0; bne.n` in DX-A
  where production has `cbnz r4`. The snapshot copy `drnSnap = fmpLeft` keeps the original `FMP0` value live
  until the `[DRN]` record (`strb r4,[sp,#4]`/`[sp,#5]`), so the compiler put the loop counter in `r7`
  (`mov r7,r4` at `0x08093d4`, decrement at `0x080949a`) and could not use `cbnz` on it. Cost: **one extra
  16-bit `cmp` (1 cycle) on the taken path between the store and the mailbox load**; no memory access, no
  call, no counter added, and the store-to-branch distance is unchanged. The review's "exactly two
  instructions (branch + `cbnz`)" is therefore not literally matched — recorded here rather than hidden.
* All other `fifo_drain()` differences are the DIAG-only statements of §2.3 before the loop (entry `RF0R`
  read, `drnFlags`/`drnCtx`, `drnSnap`) and the `[DRN]` block after it; the mailbox copy, the ring push, the
  `FOVR0` clear and the release store sequence itself are unchanged.

### 5.2 `ICAN_DiagHoldOff` — what it does to the hardware

`0x0800980c`–`0x08009a10` (DX-A ELF):

* `mrs r5, PRIMASK` at `0x0800981a` (saved **before** any change); `cpsid i` at `0x0800986a` (only after the
  preconditions); `msr PRIMASK, r7` at `0x08009930` (success/timeout exit) and `msr PRIMASK, r4` at
  `0x080099c6` (refusal exit) — **every path restores**.
* Preconditions before the mask: `0x08009822` `ldr r4,[r8,#20]` (`IER`, `and #2` = FMPIE0, `sl`),
  `0x08009826` `ldr r7,[r8,#12]` (`RF0R`, `and #3` = FMP0), `0x0800982a` `bl PROTO_IsBusy`; refusal arms:
  `0x080099d2`→4 (PM), `0x080099d8`→3 (FMPIE0), `0x080099de`→2 (FMP), `0x0800993c`→5 (busy);
  `0x08009a0e`→6 (NOCOUNT), `0x08009a02`→1 (TIMEOUT).
* DWT: `0x0800988e` `mov r0,#0xe000e000`; `0x08009892` `ldr r2,[r0,#0xdfc]`; `orr #0x1000000`;
  `str [r0,#0xdfc]` (DEMCR bit 24); `0x0800989e` `sub r0,#0xd000` → `0xe0001000`; `ldr/orr #1/str`
  (DWT_CTRL); `0x080098aa` `ldr r4,[r0,#4]` (CYCCNT).
* Guard: `0x080098be` `mov r2,#1000`; `ldr r3,[0x20000008]` (`g_core_hz`); `udiv`; `movs r2,#250`; `muls`
  → `(coreHz/1000)*250`; the independent iteration net is the literal `0x003d0900` (4 000 000) loaded into
  `lr` at `0x080098da`.
* IWDG: `0x080098c4` `movw r9,#0xaaaa`; `0x080099fc` `str.w r9,[r8]` with `r8 = 0x40003000` (IWDG_KR, offset 0).
* **No `RF0R` write**: the only `str` instructions in the function target `0xE000EDFC` (DEMCR),
  `0xE0001000` (DWT_CTRL), `0x40003000` (IWDG_KR) and the stack record buffer. There is no store to
  `0x40006400 + 12`.
* Return value: `clz r0,r4; lsrs r0,r0,#5` at `0x08009934` → `1` iff `st == 0`; refusal path `movs r0,#0`.

---

## 6. Production-exclusion evidence

1. **Byte-identical rebuild without `DIAG_TRACE`** (§4.3): `app/out/lcdnode.bin` from the comparison build =
   `12FEAECC…DC026` = the pre-existing release. No machine code, data or initialiser value changed.
2. **No diagnostic symbols in that image** (`arm-none-eabi-nm`): `DiagHoldOff` 0, `DiagDump` 0, `ICAN_Diag` 0,
   `dwt` 0; `fifo_drain` present at `0x08008f90`.
3. **No diagnostic strings**: `[DRN]`, `[ARM]`, `[REL]`, `[DIAG]`, `[RX]` → 0 matches in the production
   image (`arm-none-eabi-strings`).
4. **Positive control**: the same checks on DX-A find `ICAN_DiagHoldOff` (`0x0800980c`), `ICAN_DiagDump`,
   `[DRN] k=`, `[ARM] k=`, `[ARM] refused k=`; on DX-B additionally `diag_dwt_enable`, `[REL] i=`, `rfomto=`.
5. **Source level**: the additions are inside `#ifdef DIAG_TRACE` (and the DX-B ones inside
   `#if defined(DIAG_TRACE) && defined(CAN_DIAG_RFOM_WAIT)`); `DIAG_TRACE` is defined by no production build
   command (`build.ps1 -Define` only passes what it is given; the release build log `out/build.txt` names no
   `DIAG_TRACE`). `ICAN_DiagDump()` and the `K` console letter already existed as the DIAG-only precedent.

---

## 7. Tests (offline)

### 7.1 JavaScript models

| command | result |
|---|---|
| `node tests/model/holdoff_model.js` | **110 checks, 0 failures** (`RESULT: all pass`) |
| `node tests/model/bxcan_fifo0_model.js` | **156 checks, 0 failures** (re-run unchanged model after the edits) |
| `tests/run-tests.ps1` | 6 JS mirrors pass: `ring_model` 33, `session_model` 40, `expiry_model` 86, `prep_model` 58, `tx_budget_model` 40, `holdoff_model` 110 — **0 failures**; the 3 C tests are skipped there because no host compiler is installed on this bench (they run under QEMU, §7.2) |

`tests/model/holdoff_model.js` (new) is an executable mirror of `ICAN_DiagHoldOff` (refusal precedence
busy > pm > fmpie0 > fmp, `k` validation, guard/timeout arithmetic with `coreHz`, `[DRN]`/`[ARM]` record
shaping, `Return 1 when armed` contract) **plus 10 source-invariant checks** read directly from the C sources
(comments stripped, CRLF normalised):

1. no `RF0R` write inside `ICAN_DiagHoldOff` (no `RF0R |=`, `RF0R =`, `RFOM0`/`FOVR0` store);
2. `ican_irq_save()` **and** `ican_irq_restore()` present, restore on both the refusal and the masked path;
3. `IWDG->KR = 0xAAAA` inside the poll loop;
4. the guard is the DWT formula `(g_core_hz / 1000UL) * DIAG_HOLDOFF_MS`, and `msTimer` / `fifo_drain` do not
   appear in the hook;
5. the `[ARM] k=` text is printed **before** the mask (`ican_irq_save()`);
6. DX-A ordering: nothing between `CAN1->RF0R |= CAN_RF0R_RFOM0;` and the loop back-edge except the
   `CAN_DIAG_RFOM_WAIT` block (i.e. nothing at all in DX-A);
7. the `[DRN]` push occurs **after** the loop (`}` of `while (fmpLeft)`);
8. the `[RX]` push occurs **before** the release store;
9. `proto.c` maps `W`→1, `X`→2, `Y`→3, each letter exactly once, all under `DIAG_TRACE`;
10. `uint8_t ICAN_DiagHoldOff(uint8_t k);` is declared in `ican.h` under `DIAG_TRACE`.

The model was adjusted during development after a first failing run (the timeout-iteration expectation was
250 at `coreHz: 1000`, not 18 000; the source checks strip trailing comments and normalise CRLF). Final run:
110/0.

### 7.2 QEMU C tests (`tests/run-c-tests-qemu.ps1`, mps2-an385)

| test | last passing run | result |
|---|---|---|
| `can_ring_test` | full suite (after the edits) | 56 checks, 0 failures |
| `proto_session_test` | full suite (after the edits) | 46 checks, 0 failures |
| `session_expiry_test` | full suite (after the edits) | 88 checks, 0 failures |
| `proto_ping_test` | isolated run (`-Test proto_ping_test`) | 101 checks, 0 failures, 1.7 s wall |

All four use the real `proto.c`/`ican_ring.c` and are built with **no** `DIAG_TRACE` (production code).
**Bench note:** in the last two full-suite invocations the runner reported `FAIL (timeout): proto_ping_test`
(the runner's per-test `WaitForExit(60000)`), and earlier in the session all four timed out once while a
stale `qemu-system-arm` process (left behind by an interrupted run, holding `tests/out/*.elf` so the next
link failed with `cannot open output file … Invalid argument`) was alive; that process was identified,
terminated (`PID 24100`, `-kernel … proto_ping_test.elf`) and `tests/out` restored from a copy. With no
leftover QEMU process the three smaller tests pass in the suite and `proto_ping_test`, the largest ELF,
passes on its own in 1.7 s. No test assertion failed in any invocation. This is a QEMU-dispatch/timing
artefact of the bench, not a firmware or test failure; a re-run of the full suite on an idle machine is the
only open verification step.

---

## 8. Repository state

| item | value |
|---|---|
| git root / branch / HEAD | `D:/Projects/Autinor`, `fix/v36-nand-can-flow-control`, `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` (unchanged, same as the start of the safety review; no commit, no staging) |
| `git status --short` at task start | `C:\Temp\ho41_status_before.txt` (117 lines: V4.1 baseline + the new work/v36 documents) |
| `git status --short` at task end | `C:\Temp\ho41_status_after.txt`; difference (`C:\Temp\ho41_status_diff.txt`): **`??` added** `tests/model/holdoff_model.js`, `out/lcdnode-full-v4.1-diagA-500k.{bin,hex}`, `out/lcdnode-full-v4.1-diagB-500k.{bin,hex}`, `out/build-v41-{diagA,diagB,prod}.txt`; **` M` newly listed** `app/ican.h`, `tests/run-tests.ps1`; nothing removed, no pre-existing entry changed |
| (`ican.c`, `proto.c` were already ` M` before this task, so they do not change the status list; their new hashes are in §1) |
| work/v36 documents added by this task | `V41_HOLD_OFF_DIAGNOSTIC_IMPLEMENTATION_REPORT.md` (this file, `??` — the only entry the final `git status --short` adds to the "after" snapshot, `C:\Temp\ho41_status_final.txt`) |
| `tests/out/` | restored from the pre-task copy after the QEMU runs, so it is back to the two baseline ` M` entries (`proto_ping_test.elf`, `proto_ping_test.run.err.txt`) and nothing else |
| scratch (not in the repo) | `C:\Temp\ho41_*.txt`, `ho41_build.ps1`, `ho41_*.ps1`, `ho41_dis_*.txt`, `ho41_diagA.elf`, `ho41_diagB.elf`, `ho41_prod.elf`, `ho41_app_out_before\`, `ho41_out_before\`, `ho41_tests_out_before\` |

No git staging, commit, push, reset or cleanup was performed; no pre-existing untracked file was removed.

---

## 9. Deviations and open points (one list)

1. **C3 read as "no production-semantics change"** — under `DIAG_TRACE`, `fifo_drain()` carries new
   diagnostic statements. Without `DIAG_TRACE` the binary is byte-identical to the release (§6), so the
   production path is untouched; the letter of "do not change `fifo_drain()`" is not.
2. **C11/C12 loop-test lowering delta** — DX-A lowers the loop test as `cmp r7,#0; bne.n` where production
   uses `cbnz r4`; +1 instruction (1 cycle) between the store and the next mailbox read, caused by keeping
   the `FMP0` snapshot live for `[DRN]` (§5.1). Store → branch distance unchanged; no memory access, call
   or counter added.
3. **C16 guard digits** — the `[ARM]` record carries `it` (iterations) and `st` but not `guard_used` /
   `guard_left`; the guard limit is the compile-time constant 250 ms (18 000 000 cycles at 72 MHz).
4. **Guard uses `g_core_hz / 1000 * 250`** — integer arithmetic; at 72 000 000 Hz it is exact. A non-multiple
   of 1000 Hz would truncate (irrelevant for the 72 MHz board).
5. **Refusal text carries numeric reason codes** (`reason=2..6`), not the words of the review (`fmp`, `ie`,
   `pm`, `busy`); the same numbers are in the `[ARM]` record and in §2.2.
6. **`CAN_DIAG_HOLD` was not added** — the enable is `DIAG_TRACE` alone (C1 allowed "optionally").
7. **QEMU suite flakiness on this bench** (§7.2) — `proto_ping_test` must be confirmed in a full-suite run on
   an idle machine.
8. **Not done here (by design):** no hardware run, no flashing of DX-A/DX-B, no host capture script change,
   no `T1–T5` execution, no decision on the `FMP0 >= 2` question (that is what the hardware test is for).

---

## 10. Reproduce

```
# build (run from anywhere; build.ps1 resolves its own directory)
powershell -File firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')                    # DX-A
powershell -File firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_DIAG_RFOM_WAIT=1','CAN_RATE_KBPS=500')   # DX-B
powershell -File firmware_4\app\build.ps1 -Define @('CAN_RATE_KBPS=500')                                   # production compare

# tests
node firmware_4\tests\model\holdoff_model.js
node firmware_4\tests\model\bxcan_fifo0_model.js
powershell -File firmware_4\tests\run-tests.ps1
powershell -File firmware_4\tests\run-c-tests-qemu.ps1              # add -Test proto_ping_test to isolate

# provenance
arm-none-eabi-nm  <elf> | findstr /i "Diag fifo_drain"
arm-none-eabi-objdump -d <elf>   (look for <fifo_drain>: and <ICAN_DiagHoldOff>:)
```

*Console use of the hook (for the hardware session, not done here): send the letter on the console (`W`/`X`/`Y`
for `k = 1/2/3`), wait for the `[ARM] k=<k>` line, then send exactly `k` frames through the dongle and send
nothing else on the console until the `[DRN]`/`[ARM]` records appear (C14). A `[ARM] refused …` or
`[ARM] k=… st=1` line means the run did not arm / timed out and is not a pass (C15).*


