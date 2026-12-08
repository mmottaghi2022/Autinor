# V3.6 — CAN DATA ACK correlation: audit report

| field | value |
|---|---|
| document | `work/v36/CAN_DATA_ACK_CORRELATION_REPORT.md` |
| audit | `work/v36/host/can-data-ack-correlation-audit.md` |
| engine | `work/v36/host/can-data-diagnostic.js` (**corrected**) |
| tests | `work/v36/host/can-data-diagnostic.test.js` (**extended**: 82 → **117** assertions) |
| hardware | **none** — no COM port, no TCP, no CAN/UART frame, no flash, no NAND, no upload |
| production uploader / firmware | **byte-identical** (§5) |
| verdict | **CORRELATION PARTIALLY VERIFIED — AMBIGUITY REMAINS** (§7) |

---

## 1. Firmware ACK behaviour (source references)

| item | behaviour | source |
|---|---|---|
| first DATA frame | runs `STORE_Begin()`; on success produces **no acknowledgement** | `proto.c:510-526`, `:597`, `:613-619` |
| periodic interval | after every **16th accepted** DATA frame (`s_dataCount >= 16`, then reset) | `proto.c:614-618` |
| status / detail | status **0**, detail = `s_seqExpect = (STORE_Uploaded()/6) & 0xFF` = next expected sequence = 1-based frame index mod 256 | `proto.c:613`, `:618` |
| ordering | emitted **after** `STORE_Data()`; the pre-store ack was removed in V3.3 | `proto.c:597-607` (comment `:600-603`) |
| counter resets | `s_dataCount = 0` at BEGIN, BEGIN-failure, END, session expiry, ABORT | `:468`, `:544`, `:713`, `:248`, `:852` |
| other status-0 on 0x2A1 | BEGIN/BEGIN2/ABORT `ack(0,0)`; END `ack(0,0)`; **duplicate frame** `ack(0, want)` | `:471`, `:649`, `:853`, `:714`, `:591` |
| failure acks | Begin rc 2/9 (`:547`); Data rc 6 after `STORE_Abort()` (`:604-605`); later DATA `ack(1,7)` (`:553`); END rc 7 (`:699`) | see audit §1.4 |
| transmit | three mailboxes, bounded spin, **drop without retry** | `ican.c:679-701`, `:705-721` |

Full derivation, including the mod-256 wrap and the 48-frame period of the boundary/ACK phase, is in
`work/v36/host/can-data-ack-correlation-audit.md` §1-§2.

---

## 2. Defects found in the correlation logic

| id | defect | consequence | severity |
|---|---|---|---|
| **D1** | progress ACK accepted on `progressDue` alone; `detail` never checked | an ACK naming a different sequence counted as successful progress | **high** — violates the explicit requirement |
| **D3** | any status-0 in the END window accepted as the END ack | a late 16-frame progress ACK during the END window would be reported as a **commit** | **high** — false `COMMITTED` |
| **D2** | no "burst could not have been transmitted yet" guard for ACKs | an ACK 1 ms into a 3.6 ms burst credited to that burst | medium |
| **D5** | duplicate progress ACK counted twice | two answers to one point looked like two confirmed points | low |
| **D4** | any status-0 in the BEGIN window accepted | mostly benign (detail 0 is shared) but a non-zero detail was accepted too | low |

**Why the 82-assertion suite missed them:** every existing ACK case placed a status-0 where an answer was
genuinely due, or asserted something that did not depend on `detail`. The suite proved the *timing* rules
but never the *identity* rules.

---

## 3. Boundary cadence versus ACK cadence

* Boundaries: frame 0 alone, then 12-frame bursts, then the partial tail → 24 DATA windows for 271 frames.
* ACK points: frames 16, 32, 48 … 256 → **16 ACKs**, the last with `detail = 0` (`256 & 0xFF`).
* `16 mod 12 = 4` → the ACK's offset inside its window cycles **3, 7, 11** every three windows
  (`lcm(12,16) = 48`).
* Each window holds **at most one** ACK point and every ACK point falls in **exactly one** window, so a
  deterministic mapping is valid for a clean transfer — but only `detail` proves *which* point an arriving
  ACK belongs to, which is exactly what D1 ignored.
* The tail window `[265..270]` has **no** ACK point (`s_dataCount` is 15 after frame 271).

---

## 4. New and changed test cases

`node work/v36/host/can-data-diagnostic.test.js` → **all 117 assertions passed**, exit 0, 0.17 s.

| # | case | assertions | result |
|---|---|---|---|
| 1 | *(changed)* normal BEGIN ACK; the progress ack now carries detail 16 | 6 | PASS |
| 26 | ACKs at frames 16, 32 … 256 credited to the boundary whose point they name; frame 16 not credited to the first-DATA boundary | 4 | PASS |
| 27 | ACK whose detail (99) is not this boundary's point → `AMBIGUOUS_RESPONSE`; the point stays unconfirmed | 3 | PASS |
| 28 | ACK arriving in the next window → `DELAYED_RESPONSE`, naming the boundary it belongs to | 3 | PASS |
| 29 | ACK at +399 ms → `EXPECTED_ACK` | 1 | PASS |
| 30 | ACK at +401 ms → owner reports `NO_RESPONSE`; retained as `DELAYED_RESPONSE` naming frame 16 | 2 | PASS |
| 31 | ACK two windows late (900 ms) → still `DELAYED`; no later DATA boundary claims it | 2 | PASS |
| 32 | duplicate ACK for the same point → one `EXPECTED_ACK`, the other `AMBIGUOUS` (duplicate) | 2 | PASS |
| 33 | stale ACK from a previous object → `STALE_RESPONSE`, does not satisfy BEGIN | 2 | PASS |
| 34 | NAK at a 16-frame boundary → `EXPECTED_NAK`, point unconfirmed, cause `STORE_Data() rc 6` | 3 | PASS |
| 35 | storage failure then NAK 7 in the same window → cause identified, NAK 7 a consequence, no END | 3 | PASS |
| 36 | tail has no ACK point; detail 0 attributed to the outstanding frame-256 point | 3 | PASS |
| 36b | once frame 256 is acknowledged, the same status-0 in the tail is `AMBIGUOUS` | 2 | PASS |
| 37 | late progress ACK during the END window is **not** the END ack → `DELAYED`, verdict `INCONCLUSIVE_NO_END_ANSWER` | 3 | PASS |
| 38 | status-0 whose detail matches nothing → `AMBIGUOUS_RESPONSE`, never progress | 2 | PASS |

All 82 pre-existing assertions still pass; the only one that had to change was case 1, whose fixture had
to carry a realistic progress detail once the rule became strict — i.e. that test was previously weaker
than the requirement it stood in for.

### 4.1 Required verification run

| suite | exit | elapsed | result |
|---|---|---|---|
| `can-data-diagnostic.test.js` | 0 | 0.17 s | all 117 assertions passed |
| `uid-core.test.js` | 0 | 0.07 s | 54 passed, 0 failed |
| `ident.test.js` | 0 | 0.29 s | 59 passed, 0 failed |
| `dataack.test.js` | 0 | 0.07 s | all checks passed |
| `store_repair.test.js` | 0 | 0.67 s | all checks passed |
| `store_preflash.test.js` | 0 | 0.15 s | all checks passed |

`node --check` on both changed files: **rc 0**.

---

## 5. Hashes — before and after

| file | before | after |
|---|---|---|
| `work/v36/host/can-data-diagnostic.js` | `DD3E289C3BD9C077FAEE047AE552884673D00401D2DA20A8EFBAAC6762B72FDF` (32,811 B) | **`4D51EE926BD6A68D886A099ADC97B24CB2190AAF1265F08BBCDDBE48B485EAA7`** (37,149 B) |
| `work/v36/host/can-data-diagnostic.test.js` | `CAD38B45FAA564CA782C752B12710E52C1B1DCE2ED8B88DA67C52187372CC177` (22,928 B) | **`BD6155954EBA5D7AFCFD0E80B8D0B01A541F52065AABF43A52B59B27C085FE4F`** (33,774 B) |
| `work/v36/host/can-data-ack-correlation-audit.md` | — | new |
| `work/v36/CAN_DATA_ACK_CORRELATION_REPORT.md` | — | new (this file) |

**Production files — verified unchanged after the audit:**

```
tools/lcd-can-v36-upload.js                        UNCHANGED  F1C2B02C…61407
tools/uid-core.js                                  UNCHANGED  EDCA92E4…A7DAC
work/v36/host/lcd-can-v36-upload-firstdata.diff    UNCHANGED  C8BC386A…D0813
work/v36/host/lcd-can-v36-upload.firstdata.js      UNCHANGED  B5434135…04C9
firmware_4/app/store.c                             UNCHANGED  6F9B5BE4…CC41F8
firmware_4/app/proto.c                             UNCHANGED  370E255E…0E361
firmware_4/app/ican.c                              UNCHANGED  6C9CFC2C…94D55
```

No transport was added: the module still has no `net`/`tls`/`dgram`/`http`/`child_process`/`serialport`/
`fs`/`path` require, no `.connect(`, no `.listen(`, and `createDiagnostic()` still throws without a
caller-supplied bus. The hardware booby-traps in the suite were armed for the whole run and never tripped.

---

## 6. Proven correlation versus unresolved ambiguity

**Proven offline (deterministic, tested):**

1. A periodic ACK is credited **only** to the boundary whose 16-frame point its `detail` names.
2. An ACK naming a different sequence is `AMBIGUOUS_RESPONSE` and never counts as progress.
3. A progress ACK that misses its window is retained as `DELAYED_RESPONSE` and still confirms its own
   point; it is never credited to the window it lands in.
4. A duplicate ACK is recorded but only one is accepted; a stale ACK is never an answer.
5. A status-0 during the END window with a progress detail is **not** the END ack — this removes the false
   `COMMITTED` of D3.
6. A silent boundary is `NO_RESPONSE`; nothing is ever converted into an ACK.
7. `NAK 7` is never reported as a root cause (`ABORT_SYMPTOM_ONLY`), and a NAK at a 16-frame boundary keeps
   that point unconfirmed.

**Still ambiguous (protocol-inherent, not resolvable on the host):**

| ambiguity | why |
|---|---|
| progress ACK vs duplicate-frame ACK | both encode `ack(0, next-expected)` (`proto.c:618` / `:591`); the semantic ("stored up to N") is identical, the cause is not knowable |
| ACK cadence after a duplicated frame on the wire | a duplicate does not advance `s_dataCount`, so later ACKs shift by one frame — the engine reports `NO_RESPONSE` + `DELAYED`, never a false ack |
| `detail = 0` shared by the frame-256 point and every control/END ack | separated by boundary kind; inside a DATA boundary only the 256 point can produce it |
| the two `NAK 7` producers | byte-identical responses (`proto.c:553` / `:699`) |
| transmit completion / dongle loss | no counter exists past "queued into a mailbox" |

---

## 7. Verdict

**CORRELATION PARTIALLY VERIFIED — AMBIGUITY REMAINS**

The 16-frame ACK cadence is now correlated deterministically through the next-expected sequence, and the
four defects that could produce a false success or a false commit are fixed and covered by tests. What
remains ambiguous is inherent to the V3.6 wire format — a duplicate-frame ack and a progress ack are the
same eight bytes, and a duplicated frame shifts the cadence — and the engine reports those cases as
`AMBIGUOUS_RESPONSE` / `DELAYED_RESPONSE` rather than asserting certainty.

This verdict establishes **offline correlation correctness only**. It is not a claim of hardware
readiness, and no hardware adapter was written in this task.
