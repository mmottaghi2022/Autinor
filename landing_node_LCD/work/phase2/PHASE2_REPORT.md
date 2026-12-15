# Phase 2 report — host-side maintenance architecture

**Scope delivered:** host-side implementation + mock-based automated tests only.
**No firmware was modified, nothing was flashed, no NAND was touched, and no CAN frame was transmitted.**

---

## 1. Files created (all new; no existing file was edited)

| file | purpose |
|---|---|
| `work/phase2/can-lease.ps1` | atomic dongle lease, stale recovery, owner-only refresh/release |
| `work/phase2/can-com.ps1` | the one communication manager: transmit policy, append-only RX with cursors, session state machine, BEGIN/BEGIN2 + DATA + END, APPLY, ABORT, CRC-32, host-owned generation |
| `work/phase2/pack-select.ps1` | PK01/PK02 reader and per-object selection (kinds verified in `store.h`) |
| `work/phase2/tests/mock-can.ps1` | scripted V3.3 node (tag/gen/uid/sid rules) with injectable duplicates, latency, drops and NAKs |
| `work/phase2/tests/run-tests.ps1` | 15 automated tests + assertions, all against the mock |
| `work/phase2/maint-single.html` | single-node workflow UI |
| `work/phase2/maint-batch.html` | batch workflow UI |
| `work/phase2/PHASE2_REPORT.md` | this report |
| `work/GUI_MAINTENANCE_ARCHITECTURE.md` | the §8/§10 investigation report (previous step) |

**Not touched:** `icangui-web.ps1`, any `Lcd_node_gui/*.html`, any file under `firmware/` or `firmware_2/`,
any tool under `tools/`. Route wiring into the server is Phase 3, by design.

---

## 2. State machine (implemented, enforced, tested)

```
Normal/Doctor --acquire--> Acquiring --ok--> MaintReady
MaintReady --session start--> Identifying --accepted--> Session
Session --BEGIN ack--> Uploading --END ack--> Verifying --APPLY ack--> Applying --> Completed
   any failure --> Failed        any cancel --> Aborting --> Releasing --> Normal
```

Illegal transitions are **refused, not silently allowed** (`Set-CanState` checks `$CAN_TRANSITIONS`). That
is what makes "never advance to another node while the previous one is uncertain" a property of the code
rather than of the UI: `Open-CanSession()` can only start from `MaintReady`, `Failed` or `Completed`, so a
node left in `Uploading` cannot be abandoned for the next one.

Verified transitions observed in the passing tests: `Normal→Acquiring→MaintReady→Identifying→Session→
Uploading→Verifying→Applying→Completed→Releasing→Normal`, plus `Identifying→Failed`, `Session→Failed`,
`Uploading→Failed` (APPLY refused) and `Failed→Identifying` (retry).

---

## 3. Lease behaviour

| property | implementation | test |
|---|---|---|
| atomic acquisition | `[System.IO.File]::Open(..., FileMode::CreateNew, Write, None)` — the create *is* the lock; there is no test-then-write window | 12 |
| exclusivity | a live owner blocks a second acquirer, and the error names its pid+instance | 12 |
| nothing transmitted without it | the second manager emitted **zero** frames (`Sent.Count = 0`) | 12 |
| stale recovery | a lease is stale when the pid is gone **or** the heartbeat is older than the TTL **or** the file is unreadable/corrupt; the stale record is re-read and compared, and only a byte-identical (same instance) record is deleted — a lease that changed hands in between is left alone | 12 |
| owner-only mutate | `Update-CANLease` and `Release-CANLease` both require the instance id; a non-owner release returns false and deletes nothing | 12 |
| release restores the bench | after release the file is gone, `Get-CANLeaseOwner` is null and Doctor is allowed again | 1, 14 |

---

## 4. Transmit policy — one door to the transport

Every frame goes through `Send-CanFrame`, which consults **one** predicate:

```powershell
if ($null -eq $cc.Lease)             { return ($Id -ne 0x2A0) }   # normal mode: no uploads at all
if ($cc.Lease.mode -eq 'maint')      { return ($Id -eq 0x2A0) }   # maintenance: 0x2A0 ONLY
```

Refusals are **recorded** in `$cc.Blocked` (id, payload, reason) instead of being dropped silently, so the
UI can show "the doctor was suppressed N times". Tests 13/14/15 prove: no `0x7E0` frame can reach the
transport while a maintenance lease is held, `0x2A0` cannot be emitted outside one, and the complete happy
path contains only protocol opcodes.

---

## 5. Receive discipline

* `$cc.Rx` is **append-only**, each frame carrying a monotonic index, a timestamp and the raw hex. Nothing is
  ever cleared — not before a request, not after one.
* `Set-CanMark` takes a watermark *before* the request leaves; `Wait-CanMatch` scans **forward only** from
  `max(cursor, mark)`. Frames older than the watermark are moved to `$cc.Unsolicited` with reason
  `older-than-request`; nothing is re-used for a later transaction.
* Matching uses protocol fields only. One split turned out to be essential:

  | wait | predicate accepts | because |
  |---|---|---|
  | TARGET | `8B` with detail **1..6** | V3.3 never answers ACCEPT to TARGET |
  | 96-bit confirm | `8B` with detail **0, 2, 4, 6** | an ACCEPT is the only success; a **duplicated SES_UID must never be read as "session open"** |

  Test 8 (mock duplicates every answer) failed against my first predicate and passes now — the bench's real
  duplication would have produced exactly that mis-binding.

---

## 6. Protocol facts verified against the V3.3 source before coding

| fact | source | consequence in the code |
|---|---|---|
| DATA ack window is **16 frames**, and the ack's `detail` is the next expected sequence | `proto.c:596-602` | acks are read as progress (`lastAck`), never as a commit signal |
| `NAK 9` = gap (resumable), `NAK 7` = transfer not open, `NAK 10` = no session, `NAK 11` = bad sid | `proto.c:555-565`, `:481-489`, `:426-433`, `:648-664` | each maps to a distinct error and a bounded action |
| over CAN, `END` **must** carry the sid in `f[6]`; zero is refused | `proto.c:648-664` | `END` is built as `04 0 0 0 0 0 sid 0` |
| object index travels in `payload[4]` of the first DATA frame, only for FNT1/LYT1/ARR1/BGD1 | `proto.c:495-506` | `Get-ObjectIndex` mirrors it; MAP1/SET1 forced to 0 |
| kinds are `1 FNT1, 2 LYT1, 3 MAP1, 4 SET1, 5 ARR1, 6 BGD1` | `store.h:17-22` | **corrected**: my earlier note had 5/6 swapped; the UI labels follow `store.h` |
| generation window `d = (n-o) & 0xFFFF`, accepted when `1 ≤ d < 0x8000`, `0` reserved | `gen.h:15-55` | host generation persisted in `gen.txt`, `+1` on `SES_STALE_GEN`, never 0 |
| a session dies after `SESSION_MS = 5000` without an in-session frame | `proto.c:75`, `:217-234` | per-object pacing must stay inside it; the manager never sleeps longer than a wait that carries a frame |

---

## 7. Test results — 15 / 15 passed

```
PASS  1 single-node full graphic update
PASS  2 single-node picture-only (kind 6)
PASS  3 single-node font-only (kind 1)
PASS  4 single-node multiple objects, one session
PASS  5 batch of three nodes is sequential
PASS  6 middle node fails, records stay independent
PASS  7 retry re-runs the failed node only
PASS  8 duplicate responses are preserved, applied once
PASS  9 late responses are logged, never applied
PASS 10 stale generation rejected then bumped
PASS 11 session timeout never proceeds to BEGIN/DATA/APPLY
PASS 12 exclusive ownership and stale-lease recovery
PASS 13 maintenance suppresses 0x7E0, normal mode suppresses 0x2A0
PASS 14 doctor restored after maintenance ends
PASS 15 no firmware or out-of-protocol frames

RESULT: 15 passed, 0 failed
```

Run it with:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File work\phase2\tests\run-tests.ps1
```

Two of the failures during development were **real defects in my own code**, found by the tests and fixed:

1. `Open-CanSession` allowed a duplicated `SES_UID` to satisfy the ACCEPT wait (fixed by the
   `PredTarget`/`PredAccept` split above);
2. the batch flow could start a new node's session from `Uploading`, which the state machine now refuses —
   each node must reach `Completed` (commit **and** APPLY) first, exactly as the workflow requires.

---

## 8. Unresolved assumptions and limitations

1. **Hardware acceptance is NOT claimed and cannot be claimed from these results.** The V3.3 CAN UID-session
   path still fails on the bench (`work/CAN_UID_SESSION_FAILURE_AUDIT.md`): `TARGET` is answered and `0x7E0`
   works, but the two UID halves never produce an answer while the dongle reports TEC 0 / txfail 0. Until that
   is closed, a real CAN session cannot be observed to open and **no mock result should be read as hardware
   readiness**.
2. **Late/duplicated answer delivery on this dongle** (measured: one request late, duplicated) is *tolerated*
   by the cursor design but its root cause is unresolved (node FIFO0 double-read vs dongle RX duplication).
   Default waits (TARGET 900 ms, ACCEPT 8 s, END 4 s) may need raising once the real latency is known.
3. `SES_GEN_FAIL` handling assumes the node behaves as `config.c:465-494` describes; the mock models it, the
   real flash-failure path was never exercised.
4. **BEGIN2 (objects > 65 535 B)** is implemented (32-bit length in `0x08`, CRC deferred to `END` with
   `f[5]=1`) but never exercised on hardware — and the 1.2 MB pictures need exactly that path.
5. Session `op` bit (`sid | op<<7`) is always sent as `op = 0` (graphics). V3.3 answered such a TARGET on the
   bench, but the `op` semantics are defined only loosely in the firmware comments; firmware update (`op` 2)
   is out of scope and is never generated — test 15 asserts no firmware opcode can appear.
6. The UI pages are shells: they call `/api/maint/*`, which does not exist until Phase 3. They cannot drive
   the bench today, and they were not tested in a browser against a live server.

---

## 9. What Phase 3 has to add (not done here)

* the seven `/api/maint/*` routes in `icangui-web.ps1`, holding **one** `CanCom` instance per server;
* suspension of `/api/monitor`, `/api/cantrace`, the canlab poller and the doctor poll while a lease is held
  (they must answer `409 maintenance`), and their restoration on release;
* the SLCAN transport adapter (`SendFrame`/`ReceiveFrames` over the dongle socket) so `CanCom` can be driven
  for real — the interface is defined and the mock proves everything above it;
* serving the two pages and wiring "identify" to the doctor **before** the lease is taken.

No flashing, no NAND writes and no CAN transmission were performed, and none will be without explicit
authorisation.

---

## 10. Lease-safety review (blocking item) — findings, fix, evidence

### 10.1 The failure scenario — it was real, and there were **two** bugs

**Bug 1 (the one the review named).** `Test-CANLeaseStale()` treated *heartbeat expiry* as stale even when
the recorded PID was alive. A suspended, debugger-paused or GC-stalled owner could therefore have its lease
deleted and re-issued to another process. On resume the old owner still held `$cc.Lease` in memory, and
`Send-CanFrame()` only consulted that in-memory record — so **two processes would transmit under what each
believed was valid maintenance ownership**. Separately, "PID alive" alone was unsound because Windows reuses
PIDs: a crashed owner's PID can belong to an unrelated process, which both blocked recovery and made "alive"
meaningless.

**Bug 2 (found by new test 18, not in the review).** Even after the stale rule was fixed, the takeover path
deleted the lease file and then re-created it. A racing acquirer could verify the dead record, and the
winner's `CreateNew` landed in the gap between the other racer's `Delete` and its own create — the delete
then removed a **live** lease and the second racer also acquired. The first run of the new suite failed
exactly that way (`expected '1', got '2'`): two winners, the state that must be impossible.

### 10.2 Revised ownership / fencing design

| layer | mechanism | guarantee |
|---|---|---|
| liveness | `pid` **and** process start time (`pidStart`, ±2 s) | a live owner is never evicted; a reused PID cannot impersonate a dead owner |
| stale definition | *only*: no file, unreadable record, PID gone, or same PID with a different start time | **the heartbeat plays no part in any takeover decision** (`Test-CANLeaseSuspect()` still reports a stalled-looking owner, for the UI only) |
| acquisition | `FileMode::CreateNew` | one winner per create, atomically |
| takeover | open with `FileAccess.ReadWrite` + **`FileShare::None`**, judge under that handle, then **supersede in place** (`SetLength(0)` + write) | the file never disappears, so no racer can slip a create into a gap, and nobody can judge it stale while it is being replaced |
| fencing token | `token = max(UtcNow.Ticks, highest token seen in this call + 1)`, stored in the record | strictly increasing across takeovers; a takeover cannot be replayed; a backwards clock cannot reuse a token |
| transmit gate | `Send-CanFrame()` calls `Test-CANLeaseOwned(dir, instance, token)` — a **file read** — before every transport write | a superseded owner cannot put a byte on the bus, whatever its memory says |
| latching | a failed gate calls `Set-CanFenced()`: `Fenced = true` permanently, lease/token cleared, state → `Failed` | no transient "try again later" path back onto the bus without a fresh acquisition |
| refresh / release | both require instance **and** token | a superseded owner can neither extend nor delete the new owner's lease |
| operator override | `-ForceTakeover -ForceReason` on a live lease, recorded in the record itself | the only way to break a genuinely wedged owner; the old owner self-fences on resume |

### 10.3 Why an old owner cannot transmit after a takeover

1. The takeover writes a **new token** into the lease file. Every `Send-CanFrame` re-reads that file and
   compares the token, so `Test-CANLeaseOwned` returns false for the old value: the write is refused and the
   manager is latched off. There is no code path that transmits on an in-memory belief alone.
2. Even if a frame were attempted, `Test-CanEmit` still enforces the mode rule (maintenance = `0x2A0` only),
   so nothing outside the protocol can escape either.
3. **The physical layer closes the remaining instant.** The dongle accepts exactly **one** SLCAN client: a
   paused owner still holds that socket, so the new owner cannot even connect; and once the old owner's socket
   is gone it has no transport to write to. Phase 3 must preserve this (one `CanCom` per server, one socket,
   claimed at acquire, closed at release) — that is a fence no log file can replace.
4. The only residual window is a `-ForceTakeover` issued while the old owner is *alive and sending*: it can
   emit at most the frame already past its check before the next check fences it, and per point 3 the new
   owner cannot be connected to the bus at that moment, so two transmitters still cannot coexist.
   `-ForceTakeover` is an operator action for a provably wedged owner and is recorded in the lease (`forced`).

### 10.4 Files modified in this review

| file | change |
|---|---|
| `work/phase2/can-lease.ps1` | liveness by PID+start time; stale rule without heartbeat; fencing token; exclusive-handle in-place takeover; token-verified refresh/release; `Test-CANLeaseOwned`, `Test-CANLeaseSuspect`; `-ForceTakeover` |
| `work/phase2/can-com.ps1` | `Token`/`Fenced`/`FenceReason`; fence check as the **first** action of `Send-CanFrame`; `Set-CanFenced()` latch; `Update-CanOwnership()`; token-aware `Begin`/`End-CanMaintenance` |
| `work/phase2/tests/run-tests.ps1` | tests 16–21 added |
| `work/phase2/tests/lease-race.ps1` | **new** — one racer in a separate process, so two real processes contend |
| `work/phase2/PHASE2_REPORT.md` | this section |

No protocol format, firmware, NAND behaviour, session semantics or resource selection was touched.

### 10.5 New tests and results — suite is now 21 / 21

| # | test | result |
|---|---|---|
| 16 | owner alive, heartbeat expired → takeover refused (`held`, owner named) | PASS |
| 17 | owner paused (heartbeat frozen) then resumed → still owns it, refreshes, transmits, not fenced | PASS |
| 18 | two **real processes** race for a stale lease → exactly one wins, tokens differ, file holds the winner | PASS |
| 19 | old owner transmits after takeover → refused, **zero frames reached the transport**, fenced, state `Failed` | PASS |
| 20 | old owner refresh/release after takeover → refused at the lease layer *and* through the manager; the new lease untouched | PASS |
| 21 | server interruption mid-transaction (dead-PID record, restart takes over) → old manager fenced on its first attempt, new one completes session + object + APPLY | PASS |

```
RESULT: 21 passed, 0 failed
```

Two of these caught defects in my own implementation, which is the point of writing them: bug 2 above
(two winners) and, earlier, a duplicated `SES_UID` being accepted as an ACCEPT.

A **third** failure of test 18, after the in-place-supersede fix, was a flaw in the *test* rather than the
product: the racer exited as soon as it had acquired, so its lease recorded a **dead PID** and the second
racer's takeover was legitimate — the assertion was measuring sequential ownership, not concurrent
ownership. `tests/lease-race.ps1` now **holds** the lease for 3 s while staying alive, which is what makes
the "exactly one winner" assertion meaningful. With that, test 18 passes repeatedly.

### 10.6 Remaining limitations (unchanged, and honest)

* Hardware readiness is still **not** claimed: the V3.3 CAN UID-session failure is the acceptance blocker,
  and every result here is mock-only.
* Phase 3 must implement the physical half of the fence: a single claimed socket per server, claimed at
  acquire and closed at release, with the ownership check inside the transport write.
* `pidStart` comparison uses a ±2 s tolerance; if the start time cannot be read the code falls back to "alive"
  (fail safe — no takeover).