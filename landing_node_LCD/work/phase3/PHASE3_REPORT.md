# Phase 3 — GUI server integration

Status: **implemented and integrated; not hardware-verified.** The transport ownership rules of the
authorisation are in the code, and the server loads and refuses correctly at rest (17/17 smoke checks). The
transport-level test bodies exist but their PowerShell harness does not run yet — section 7 says exactly what
that does and does not mean. The V3.3 CAN UID-session failure is still the acceptance blocker.

---

## 1. What was delivered

| item | where | note |
|---|---|---|
| one `CanCom` for the whole server | `work/phase3/maint-server.ps1` (`$script:Maint.Com`) | every maintenance path drives this object; there is no second manager |
| SLCAN transport adapter | `New-MaintTransportObject` → `Maint-Write` / `Maint-Read` | implements the `SendFrame(int,byte[])` / `ReceiveFrames()` contract the Phase 2 manager already uses |
| the maintenance routes | `Invoke-MaintRoute` / `Invoke-MaintApi` | `/api/maint/*`, `/maint/single`, `/maint/batch` |
| background suspension | `Suspend-BackgroundCan` / `Restore-BackgroundCan` + five gates in the server | /api/monitor, /api/cantrace, canlab, doctor polling, discovery |
| page integration | `work/phase2/maint-single.html`, `maint-batch.html` served by the server | unchanged files, now reachable as `/maint/single` and `/maint/batch` |
| server hook | one line in `tools/icangui-web.ps1` before its route switch | `if (Invoke-MaintRoute $stream $path $query) { return }` |

Nothing in `firmware*/` was touched, no CAN frame was transmitted, no hardware operation was performed, and no
protocol format, NAND behaviour or session semantic was changed.

---

## 2. The ownership lifecycle as implemented (authorisation section 2)

`Invoke-MaintAcquire` runs these steps in this order and refuses at the first one that fails:

| # | step | code | on failure |
|---|---|---|---|
| 0 | suspend background activity **before** touching the socket | `Suspend-BackgroundCan` | — |
| — | the previous connection must be demonstrably closed | `Close-MaintSocket` | stop, restore background, refuse |
| 1 | acquire the logical lease | `Begin-CanMaintenance` | restore, refuse, report the owning pid/instance |
| 2 | establish the exclusive SLCAN connection | `Open-MaintSocket` → `Open-CanLink -Maintenance` | close, release, restore, refuse |
| 3 | verify the transport is usable | `Confirm-MaintTransport` | **close, then release** (never the other way), restore, refuse |
| 4 | only now may maintenance transmit | `Test-MaintReady` gates every operation | refuse with the reason |

`Invoke-MaintRelease` is the mirror image, and its ordering is the point:

1. stop transmitting — an open transfer is ABORTed while we still own the socket;
2. close the connection and **confirm** it (`Close-MaintSocket` returns `$true` only when the close succeeded);
3. **only then** release the lease (`End-CanMaintenance`);
4. restore background activity.

If step 2 does not confirm, the release is **refused**: the hold and the lease are both kept and the reason is
logged. Handing a live socket to the next owner is the exact failure Phase 3 exists to prevent.

**Socket loss is terminal, not transient.** A write or read error calls `Set-MaintTransportLost`, which clears
the connection, records the reason and fences the manager (`Set-CanFenced` → state `Failed`). Nothing
reconnects: the next operation returns `manager is fenced: slcan transport lost: …` until an operator acquires
again. That is the "must not silently reconnect and continue an existing session" rule.

**A new manager cannot transmit before the old transport is gone**, for two independent reasons: acquire closes
before it opens, and the dongle grants one client — the physical socket is the fence a lease token cannot
provide. The token is still checked inside the transport write (first `$script:Maint.Hold`, then
`Test-CANLeaseOwned`), so both halves are enforced on the same line.

---

## 3. Background activity (authorisation section 3)

Everything the server does on the bus goes through four doors. While `$script:Maint.Hold` is set all four are
shut, and `$script:CanBusyUntil` is set to `[datetime]::MaxValue` as well, so any path added later inherits the
suspension without knowing about maintenance:

| door | function | while maintenance holds |
|---|---|---|
| `Open-CanLink` | icangui-web.ps1 | returns *"the SLCAN connection is owned by a maintenance session"* (the manager passes `-Maintenance`) |
| `Drain-Can` | icangui-web.ps1 | returns an empty list — **nothing is consumed**; those are the session's bytes |
| `Send-CanFrame` | icangui-web.ps1 | returns `$false` — the panel cannot inject a frame |
| `Lab-Ping` | icangui-web.ps1 | refuses (it writes `0x2A0` straight to the stream) |

The composite paths get their own early return with a well-formed empty result, so the pages that poll them keep
working instead of breaking:

| path | function | returns |
|---|---|---|
| `/api/monitor`, `/api/cantrace`, canlab list | `Drain-Can` | `@()` |
| `Watch-CanBus` (native bus watch) | early return | `ok=false`, `link='maintenance'`, empty arrays |
| `Invoke-DoctorScan` (discovery, "scan nodes") | early return | `ok=false`, `link='maintenance'`, empty rows |
| `Send-DoctorAsk` (polling + USB fallback) | early return | `$false` |
| `/api/maint/identify` | `Invoke-MaintIdentify` | refuses while held — discovery is not allowed mid-session |

Restoration is the exact inverse (`Restore-BackgroundCan`), and it runs on every exit path including refusal and
abort, so a failed acquire cannot leave the server blind.

---

## 4. Routes

| method | path | body | answer |
|---|---|---|---|
| POST | `/api/maint/acquire` | — | `{ok, state, lease, transport}` or `{ok:false, error, owner}` |
| GET | `/api/maint/state` | — | state, fenced, fenceReason, lease, transport, history, log tail, batch summary |
| POST | `/api/maint/identify` | `{uid, floor?}` | `{ok, floor, node, uidVerifiable:false}` |
| POST | `/api/maint/session` | `{uid, sid}` | `{ok, state, uid, sid, generation, error}` |
| POST | `/api/maint/upload` | `{objects:[{kind,index}]}` | `{ok, results:[{kind,index,name,len,committed,error}], missing}` |
| POST | `/api/maint/apply` | `{mode}` | `{ok, mode, state}` |
| POST | `/api/maint/release` | — | `{ok, state:'Normal', transport:'closed', aborted, leaseReleased}` |
| POST | `/api/maint/abort` | — | `{ok, aborted, released}`, then a full release |
| POST | `/api/maint/batch/start` | `{nodes:[{uid}], objects:[…], policy}` | `{ok, batchId, count, objects}` |
| GET | `/api/maint/batch/state` | `?batchId=` | the batch summary; **this call advances the batch** |
| POST | `/api/maint/batch/retry` | `{batchId}` | re-runs failed/skipped nodes, keeps committed objects |
| GET | `/maint/single`, `/maint/batch` | — | the two Phase 2 pages |

Two operational notes:

* **The batch is a pump, not a thread.** The server is single-threaded, and a background thread would own a
  second manager. Each `/api/maint/batch/state` poll executes one bounded slice (`Invoke-MaintPump`, ≤1.4 s), so
  a 13-node batch progresses without blocking `/api/maint/state`. A finished batch closes the transport and
  releases the lease by itself.
* **`identify` cannot resolve a UID to a floor, and says so.** The doctor answers per floor (`0x7E0` →
  `'N' floor ver flags …`); nothing in V3.3 puts the UID on the bus — the UID only exists inside the session the
  node refuses (`work/CAN_UID_SESSION_FAILURE_AUDIT.md`). Identify asks the floor the operator typed and returns
  `uidVerifiable:false` rather than inventing an answer.

---

## 5. Files changed or created

| file | change |
|---|---|
| `work/phase3/maint-server.ps1` | **new** — the manager binding, the transport adapter, the lifecycle, the routes, the batch pump, the suspension |
| `work/phase3/tests/smoke.ps1` | **new** — the smoke test that is actually green (17 checks) |
| `work/phase3/tests/run-phase3.ps1` | **new, not green** — the transport-level test bodies (22–29) and their harness; see section 7 |
| `work/phase3/PHASE3_REPORT.md` | **new** — this file |
| `tools/icangui-web.ps1` | dot-source of the module (1 line) + route hook (1 line) + five suspension gates (`Open-CanLink`, `Drain-Can`, `Send-CanFrame`, `Lab-Ping`, `Send-DoctorAsk`) + two early returns (`Watch-CanBus`, `Invoke-DoctorScan`) |

`tools/icangui-web.ps1` still parses (`Parser::ParseFile` → no errors), and `work/phase3/maint-server.ps1`
parses too. The Phase 2 suite is untouched and still 21/21.

---

## 6. Why the socket is part of the fence, in one paragraph

A lease file can only say who *should* transmit; it cannot stop a process that is already holding the dongle.
The dongle accepts exactly one SLCAN client, so the connection itself is the strongest lock available: whoever
holds it is the only one who can put a byte on the wire. Phase 3 therefore treats the socket as the primary
resource and the lease as the second lock on the same door — acquired in that order, released in the reverse
order, with the release of the second refused unless the first is confirmed closed. A manager that loses the
socket is fenced, not restarted, because a silent reconnect mid-session would recreate exactly the two-owner
situation Phase 2 spent its time eliminating.

---

## 7. What is verified, and what is not

**Verified (green, repeatable):** `work/phase3/tests/smoke.ps1` — 17/17.

```
PASS  module loads                                  PASS  session refuses without a lease
PASS  one manager API available                     PASS  upload refuses without a lease
PASS  lease API available                           PASS  apply refuses without a lease
PASS  pack reader available                         PASS  identify demands a floor
PASS  transport exposes SendFrame/ReceiveFrames     PASS  pack resolves the exact pair (selected=1)
PASS  idle state is Normal                          PASS  pack reports a missing pair
PASS  nothing is held at rest                        PASS  pack missing file is named
PASS  doctor is enabled at rest                      PASS  claims /api/maint/*
                                                     PASS  leaves /api/monitor alone
                                                     PASS  leaves /api/cantrace alone
RESULT: smoke passed
```

**Not verified, and I am not claiming it:**

* **The acquire → verify → transmit → close → release ordering under a live socket.** The test bodies for it
  exist (`run-phase3.ps1`, tests 22–29) but their harness does not run in this host: invoking the pluggable
  hooks stored in the state object fails with `Argument types do not match` before the hook body executes. The
  same message comes from `'string' + [bool]` here, which is how I know it is the harness's use of PowerShell
  and not the module — but *knowing* that is not the same as *testing* the ordering, and I am not going to call
  it covered. Fix: replace the hook indirection with a fake socket whose `Read`/`Write` are real .NET methods
  (a compiled type), so nothing scripted has to be invoked.
* **Anything against the real dongle.** No CAN frame was transmitted in this phase and no hardware was touched.
* **The batch against real nodes.** It is exercised only by the above harness, so: not verified.

The V3.3 CAN UID-session failure remains the acceptance blocker for all of it
(`work/CAN_UID_SESSION_FAILURE_AUDIT.md`): a node that will not complete the UID half of the session cannot be
written to, whatever the server does around it.

---

## 8. Known limitations and what Phase 4 should pick up

1. **Finish the transport-level suite** (the harness fix above). Until then the ordering rules are reviewed,
   not tested.
2. **`GET /api/maint/state` is also the batch pump.** It is honest and it is documented, but it means a closed
   browser tab pauses a batch. A server-side timer or a dedicated `POST /api/maint/batch/pump` would remove that
   coupling.
3. **Single-node upload is synchronous.** One node's objects are sent inside the `upload` request. For the test
   pack that is seconds; for a full 13-node benchmark it would be a long POST. Batch mode is the answer, and
   single mode should eventually use the same pump.
4. **`identify` is floor-based, not UID-based**, for the reason in section 4. If the node ever reports its UID
   outside the session, this becomes a real lookup.
5. **The lease directory** is `work/phase2/state` and the pack defaults to `work/phase2/pack/maint.pack`; both
   are overridable (`?pack=`), but there is no operator UI for either yet.


