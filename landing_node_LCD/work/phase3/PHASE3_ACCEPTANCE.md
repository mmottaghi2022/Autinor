# Phase 3 — acceptance review: transport tests repaired, production edits audited

Status: **green and audited.** Tests 22–31 execute against a compiled fake wire and pass 10/10; Phase 2 still
passes 21/21; the smoke test still passes 17/17. The nine edits to `tools/icangui-web.ps1` are unchanged by
this review and are audited below. No hardware, firmware, NAND or protocol change was made. Phase 4 is not
started.

---

## 1. What was done to make the tests executable

The previous suite could not run: it stood in for the SLCAN socket with PowerShell scripted hooks stored on the
state object, and invoking those failed with *"Argument types do not match"* before the hook body executed.

The repair replaces the fake with **`FakeDongle`, a compiled .NET class** (`Add-Type`, in the test file) that
the module talks to exactly as it talks to a `NetworkStream`:

| member | real .NET behaviour |
|---|---|
| `int Available { get; }` | number of bytes waiting; throws when the link is declared dead |
| `int Read(byte[], int, int)` | copies out the queued bytes, drains them |
| `void Write(byte[], int, int)` | records the SLCAN line and feeds the node model |
| `void Close()` | marks the socket closed, or throws when `FailClose` is set |

Nothing scripted is invoked on the wire. The only remaining hook is the **opener** (`$script:Maint.OpenHook`),
which takes no arguments — the one form that demonstrably worked before. Behind the wire the class models the
V3.3 rules Phase 2 verified against `firmware_2/app/proto.c`: TARGET tag/generation, UID halves → ACCEPT, BEGIN
needs SES_OPEN, END needs the sid, DATA acked every 16 frames, APPLY after commit. No assertion was weakened or
removed; the eight original cases are all still there, three more were added.

---

## 2. Tests 22–31 — actual results

```
PASS  22 acquire: transport-open failure releases the lease and restores background
PASS  23 acquire: transport-verification failure closes, releases and restores
PASS  24 acquire and release: verified transport, closure before lease release
PASS  25 an unverified transport refuses session, upload and apply
PASS  26 transport lost mid-transfer: fenced, closed, no reconnect attempted
PASS  27 release refuses when the closure cannot be confirmed
PASS  28 no hold, no byte; suspension closed during and reopened after
PASS  29 cancellation during a transfer aborts, closes and releases
PASS  30 batch of two nodes completes and releases everything
PASS  31 server interruption mid-transfer: old owner fenced, new owner continues

RESULT: 10 passed, 0 failed
```

| # | required case | what the assertions pin down |
|---|---|---|
| 22 | transport-open failure | refused with *"SLCAN connection refused"*; **lease file gone**; hold cleared; `CanBusyUntil` back to `MinValue`; state `Normal`; **0 lines written** |
| 23 | transport-verification failure | refused with *"transport not usable"*; lease released; background restored; **not** verified; socket **closed** |
| 24 | successful acquire and release | `MaintReady`; hold set; switch closed; lease held; **exactly one PING**; release reports `transport=closed`; socket closed; `leaseReleased=true`; lease gone; switch reopened; `Normal` |
| 25 | unverified transport | session, upload, apply refuse with *"never verified"*; **0 TARGET, 0 BEGIN, 0 APPLY** on the wire |
| 26 | transport loss during transfer | upload fails; **fenced**; state `Failed`; transport closed; `Lost` matches the write failure; next session refused; **open count unchanged — no reconnect** |
| 27 | failed closure retains the lease | release **refused** (*"closure not confirmed"*); hold kept; **lease kept**; socket genuinely still open |
| 28 | suspension / restoration | a write without the hold throws and **0 bytes move**; `Suspend` closes the switch, `Restore` reopens it; `Test-MaintActive` tracks it |
| 29 | cancellation during transfer | one object committed first; abort acknowledged; **exactly 1 ABORT**; socket closed; lease released; background restored; `Normal` |
| 30 | *(added)* batch | 2 nodes × 2 objects → **4 commits, 2 sessions, 2 APPLYs**; closed; restored; released; every node `completed` |
| 31 | *(added)* interruption | a **live** owner is not evicted (`held`); a **dead** owner is taken over; token differs; connection re-opened; old manager **fenced**, **0 bytes** after the takeover |

Coverage of the nine cases the review listed: acquire+release (24), open failure (22), verification failure (23),
loss during transfer (26), failed closure retaining the lease (27), closure preceding release (24 + 27 prove the
guard), cancellation (29), server interruption (31), suspension/restoration (28).

---

## 3. Defects the tests found — and the fixes

The suite earned its keep: three real defects in `work/phase3/maint-server.ps1` (the Phase 3 file — **not** the
production integration points) surfaced while making it run.

| # | defect | found by | fix |
|---|---|---|---|
| D1 | A **fenced** manager could not give its lease back: fencing clears `Lease`/`Token` by design, so `End-CanMaintenance` released nothing and the lease file kept naming a *live* pid — no other server could take over, so maintenance stayed stuck until the process exited. | 23 | The token is captured at acquire (`$script:Maint.Token`); `Invoke-MaintLeaseRelease` releases **by token**, which `Release-CANLease` verifies — safe when superseded (it refuses), correct when not. Used on both acquire-failure paths and on release when fenced. |
| D2 | Transport loss **dropped the socket without closing it**, so the OS handle — and the dongle's single client slot — stayed open until GC finalised it. | 23, 26 | `Set-MaintTransportLost` calls `Close()` **before** dropping the reference, and clears `$script:CanStream`/`CanClient`. |
| D3 | Cancelling a transfer sent **ABORT twice** (once on cancel, once inside the release). | 29 | After the cancel ABORT the state moves to `Aborting`, so the release does not repeat it. One cancel, one ABORT. |

Two non-defects worth recording:

* **`@(<pscustomobject>.listProperty).Count` raises "Argument types do not match" in this host.** That is the
  same oddity that made the old harness unusable, and it was hiding in `Invoke-MaintUpload`, `Start-MaintBatch`
  and in the `history` field of `/api/maint/state`. Replaced by `Get-MaintCount` and by returning the `List`
  directly (`ConvertTo-Json` already serialises it as an array). This was a **runtime bug on the real server**,
  not a test-only one: upload and the state route would have thrown.
* Test 31 first snapshotted the byte counter *before* the restart; the restarted server's own verification PING
  is legitimate, so the snapshot moved after the takeover. The test was wrong; the product was right.

---

## 4. Phase 2 regression

Run after the repair, unchanged files, same command as always:

```
PASS 1 … PASS 21
RESULT: 21 passed, 0 failed
```

Phase 3 smoke: `RESULT: smoke passed` (17/17). Both files still parse
(`Parser::ParseFile` → no errors). Phase 2's lease/fence semantics are untouched; D1–D3 live only in the Phase 3
wrapper and use the Phase 2 API exactly as published.

---

## 5. Audit of the nine edits to `tools/icangui-web.ps1`

Every edit is either a dot-source, a single dispatch line, or a guard that returns immediately when
`$script:Maint.Hold` is false. **When no maintenance session is running, `$script:Maint.Hold` is `$false`, and
each guard costs one boolean test that falls through to the original code unchanged.** That is the whole
argument for "normal operation is unchanged", and test 28 plus the smoke test's "doctor is enabled at rest"
check it from both sides.

### Edit 1 — dot-source of the maintenance module (lines 168–177)

* **Original:** nothing between `$script:MenuI18n = @{} …` and the `# definitions + decoding` banner.
* **New:** a comment block plus `. (Join-Path $script:NodeDir 'work\phase3\maint-server.ps1')`.
* **Why:** the routes, the manager and the suspension state must live in **this** script's scope, so they share
  `$script:CanStream`/`$script:CanClient` with the polling paths. A separate module scope would be a second
  owner of a socket the dongle grants once.
* **Affected:** nothing at load; the module only defines functions and one `[pscustomobject]` state holder.
* **Necessary because:** without it `Invoke-MaintRoute` does not exist and no maintenance path can be reached.
* **Normal operation:** the dot-source assigns variables and defines functions. No bus access, no I/O, no
  network, at load time.

### Edit 2 — route hook in `Invoke-Route` (lines 2521–2523)

* **Original:**
  ```powershell
  if ($qi -ge 0) { $query = $path.Substring($qi + 1); $path = $path.Substring(0, $qi) }

  if ($path -eq '/favicon.ico') { Send-Text $stream '204 No Content' 'text/plain' ''; return }
  ```
* **New:** the same lines with
  ```powershell
  if (Invoke-MaintRoute $stream $path $query) { return }
  ```
  inserted between them.
* **Why:** one hook instead of ten `switch` cases, so the production dispatcher is not restructured.
* **Affected:** `/maint/single`, `/maint/batch`, `/api/maint/*` — and only those. Everything else falls through.
* **Necessary because:** the routes must be served.
* **Normal operation:** `Invoke-MaintRoute` returns `$false` for any path that does not start with `/api/maint/`
  and is not one of the two pages. The first thing it does is a string comparison; the `switch` and every
  existing route behave exactly as before (smoke: *"leaves /api/monitor alone"*, *"leaves /api/cantrace alone"*).

### Edit 3 — `Send-CanFrame` guard (lines 1028–1031)

* **Original:**
  ```powershell
  function Send-CanFrame([int]$id, [string]$dataHex) {
      if (-not $script:CanStream) { Drain-Can | Out-Null }     # opens the 8090 SLCAN socket on demand
  ```
* **New:** the same, preceded by
  ```powershell
  if ($script:Maint.Hold) { return $false }
  ```
* **Why:** this is the **panel's manual transmitter** (`/panel/arm`, `/panel/send`). A frame injected during a
  maintenance upload corrupts the transfer.
* **Affected:** the manual send path only.
* **Necessary because:** the bus must have exactly one transmitter; the lease does not stop this function,
  which writes straight to `$script:CanStream`.
* **Normal operation:** `Hold` is false → one boolean test → unchanged. The existing "no link" contract is
  `$false`, which callers already handle, so the guard does not introduce a new failure mode for them.

### Edit 4 — `Watch-CanBus` early return (lines 1149–1156)

* **Original:** `function Watch-CanBus([int]$secs = 10) { function H(...) {...}  Drain-Can | Out-Null …`
* **New:** after the inner `H` helper,
  ```powershell
  if ($script:Maint.Hold) {
      return [pscustomobject]@{ ok = $false; mode = 'watch'; via = 'native'; secs = 0; pings = 0
          started = ''; finished = ''; link = 'maintenance'
          error = 'bus watching is suspended while maintenance holds the SLCAN connection'
          nodes = @(); calls = @(); lamps = @(); ids = @() }
  }
  ```
* **Why:** the watcher sends `0x7E0` asks and *consumes* answers — both forbidden mid-session. Gating only
  `Drain-Can` would still let it run its full `secs` loop and report an empty bus as if nothing were wrong.
* **Affected:** the native bus-watch report.
* **Necessary because:** suspension must be *visible* ("link = maintenance"), not silently produce a false
  negative report.
* **Normal operation:** identical; the object returned has the **same shape** as the success path (the page
  reads `ok`, `link`, `nodes`, `calls`, `lamps`, `ids`), so a page that polls it keeps rendering.

### Edit 5 — `Send-DoctorAsk` guard (lines 1239–1241)

* **Original:**
  ```powershell
  function Send-DoctorAsk([int]$floor) {
      $data = '000001' + ('{0:X2}' -f ($floor -band 0x3F)) + '00000000'
  ```
* **New:** the same, preceded by
  ```powershell
  if ($script:Maint.Hold) { return $false }
  ```
* **Why:** this is where doctor **polling** and discovery actually transmit, and it has a **USB fallback that
  writes the frame raw** (`$script:DongleSp.Write(...)`) — bypassing `Send-CanFrame` entirely.
* **Affected:** doctor polling, "scan nodes", the canlab controller strip.
* **Necessary because:** gating only `Send-CanFrame` would leave that raw fallback open.
* **Normal operation:** unchanged (`Hold` false → same two lines as before).

### Edit 6 — `Invoke-DoctorScan` early return (lines 1271–1277)

* **Original:** `function Invoke-DoctorScan(...) { $rows = @(); $asked = 0; … if (-not $script:CanStream …`
* **New:** between those two statements,
  ```powershell
  if ($script:Maint.Hold) {
      return [pscustomobject]@{ ok = $false; via = 'server'; link = 'maintenance'; asked = 0; answered = 0
                                missing = @(); rows = @()
                                error = 'discovery is suspended while maintenance holds the SLCAN connection' }
  }
  ```
* **Why:** discovery walks floors one by one, transmitting and reading — the most intrusive competing activity
  there is.
* **Affected:** the "scan nodes" button / discovery route.
* **Necessary because:** it must refuse *and say why*, rather than walk 16 floors finding nothing.
* **Normal operation:** unchanged; same shape as the existing "no link" return, which the page already renders.

### Edit 7 — `Open-CanLink`: one new switch and a guard (lines 1328–1339)

* **Original:**
  ```powershell
  function Open-CanLink {
      # Opens the dongle's single SLCAN client at $script:CanKbps. …
      if ($script:CanStream) { return $null }
  ```
* **New:**
  ```powershell
  function Open-CanLink {
      param([switch]$Maintenance)      # set only by the Phase 3 maintenance manager
      …
      if ($script:Maint.Hold -and -not $Maintenance) {
          return 'the SLCAN connection is owned by a maintenance session'
      }
      if ($script:CanStream) { return $null }
  ```
* **Why:** this is the **only** door that opens the socket. During maintenance it must stay shut for everyone
  except the manager, or a polling route could open its own client and fight for the dongle's single slot.
* **Affected:** opening the SLCAN link. **Signature verified safe:** the function has exactly three call sites —
  `Drain-Can` (`Open-CanLink`), `Lab-Ping` (`$openErr = Open-CanLink`) and the manager
  (`Open-CanLink -Maintenance`). None passes a positional argument, so adding a switch cannot break them.
* **Necessary because:** without the `-Maintenance` escape the manager could not open the socket at all; without
  the guard the polling paths could.
* **Normal operation:** `Hold` false → the guard is skipped, `$Maintenance` is unused, behaviour identical.

### Edit 8 — `Drain-Can` guard (lines 1377–1379)

* **Original:**
  ```powershell
  function Drain-Can([int]$max = 120) {
      # V2.47: … see $script:CanBusyUntil. …
      if ((Get-Date) -lt $script:CanBusyUntil) { return @() }
  ```
* **New:** one line inserted **before** the `CanBusyUntil` test:
  ```powershell
  if ($script:Maint.Hold) { return @() }
  ```
* **Why:** `Drain-Can` is what `/api/monitor`, `/api/cantrace`, the CAN tab and canlab's list all call to
  **consume** bytes. During maintenance those bytes belong to the session; consuming them breaks it.
* **Affected:** every polling consumer.
* **Necessary because:** the suspension must cover *reading*, not just writing — the review said so explicitly.
* **Normal operation:** unchanged; `Hold` false → falls through to the V2.47 `CanBusyUntil` logic exactly as
  before (which is also why the existing upload window behaviour is preserved).
* **Note:** `Suspend-BackgroundCan` *also* sets `$script:CanBusyUntil = MaxValue`, so the V2.47 mechanism and this
  guard agree; the guard is there so a future caller that ignores `CanBusyUntil` is still stopped.

### Edit 9 — `Lab-Ping` guard (lines 1562–1567)

* **Original:**
  ```powershell
  function Lab-Ping([int]$ms = 1800) {
      # Open the channel here instead of waiting for a poll route  …
      $openErr = Open-CanLink
  ```
* **New:** the guard inserted first:
  ```powershell
  if ($script:Maint.Hold) {
      return [pscustomobject]@{ ok = $false
          error = 'canlab is suspended while maintenance holds the SLCAN connection' }
  }
  ```
* **Why:** the canlab PING composes `t2A0 8 01 …` and writes it **straight to the stream**, bypassing
  `Send-CanFrame`. It is a competing transmitter in its own right.
* **Affected:** the canlab "PING" button only. (`Lab-Drain`/the frame list go through the gated `Drain-Can`.)
* **Necessary because:** `0x2A0` is precisely the maintenance channel — an operator PING mid-upload corrupts it.
* **Normal operation:** unchanged; the returned object keeps the `ok`/`error` shape the page's `ping` handler
  already uses.

### 5.10 The six areas the review asked about

**Existing V2.56 operation.** V2.56 is the native CAN feature set (panel, CAN tab, watch, doctor, canlab). Its
*protocol* code is untouched: no ID, no payload, no timing, no decode table changed. What changed is the
transport door: `Send-CanFrame`, `Drain-Can`, `Lab-Ping`, `Send-DoctorAsk`, `Open-CanLink`. All five fall
through when `Hold` is false, which is the state V2.56 always finds them in.

**Existing V3.3 operation.** V3.3 is the UID-session upload path (`0x2A0`/`0x2A1`). Byte layouts, opcodes,
generation windows and NAK meanings are exactly as before — Phase 3 reuses the Phase 2 manager, which Phase 2
verified against `proto.c`, and the new fake node transcribes the same rules. The only new fact is *who* may
transmit: one owner, holding one socket.

**Monitor and Doctor polling.** `/api/monitor` and `/api/cantrace` go through `Drain-Can` → `@()` while held.
Doctor polling goes through `Send-DoctorAsk` → `$false`, and "scan nodes" through `Invoke-DoctorScan` → a
well-formed "suspended" result. At rest all three behave exactly as before; the smoke test asserts the doctor is
enabled at rest and Phase 2 test 13/14 assert the `0x7E0` suppression rule is still intact.

**CAN trace and canlab.** The trace list is fed by `Drain-Can` (gated). canlab: the list is `Lab-Drain` →
`Drain-Can` (gated), and the PING is `Lab-Ping` (gated). Both return the shapes their page already understands.

**Normal connection and disconnection.** `Close-Board`, `Get-BoardLink`, `Enter-DongleBridge` and the
`/api/connect` / `/api/disconnect` routes are **untouched**. One interaction is worth stating plainly: an
operator pressing "disconnect" *while* a maintenance session is running closes the very socket the session
holds. The manager does not hide that — its next write throws, `Set-MaintTransportLost` fires, the socket is
closed and the manager is **fenced**, so the session fails loudly instead of silently continuing on a dead link.
That is deliberate (fail-closed) and is a limitation of the current UI, not a defect: see section 7, item 3.

**Error and shutdown handling.** No `try`/`catch` was removed from any edited function; the guards are additive.
Two lifecycle facts are now proven rather than assumed: on a failed acquire the lease is released and the
background restored (22, 23), and when the server dies mid-transfer the lease names a dead pid, so a restarted
server takes over while the old owner is fenced and cannot transmit (31). Socket loss never reconnects (26).

---

## 6. Boundaries preserved

| boundary | evidence |
|---|---|
| no physical CAN connection or transmission | the suite runs entirely against `FakeDongle`; no dongle was opened and no real socket was created. The only "wire" is the compiled object. |
| no firmware change or flashing | `firmware*/` untouched (no edit this phase); no flasher was invoked. |
| no NAND operation | no NAND/erase/write path exists in Phase 3; objects are session-committed only. |
| no protocol or session semantics change | the fake node implements the same rules as `work/phase2/tests/mock-can.ps1`; Phase 2 test 15 ("no firmware or out-of-protocol frames") still passes. |
| no new features | only the ten tests, three defect fixes (D1–D3) and the `@()` workaround were added to the Phase 3 file. |

Files touched in this review: `work/phase3/maint-server.ps1` (D1, D2, D3, `Get-MaintCount`),
`work/phase3/tests/run-phase3.ps1` (rewritten harness + tests 22–31), `work/phase3/PHASE3_ACCEPTANCE.md` (new).
**`tools/icangui-web.ps1` was not modified in this review** — the nine edits audited above are the ones delivered
with Phase 3, unchanged. `work/phase2/*` is unchanged.

---

## 7. Remaining limitations

1. **Hardware is still unverified.** The V3.3 CAN UID-session failure remains the acceptance blocker
   (`work/CAN_UID_SESSION_FAILURE_AUDIT.md`). Everything above is mock-only; a node that will not complete the
   UID half cannot be written to, whatever the server does around it.
2. **The fake node is a model, not the firmware.** It transcribes the rules Phase 2 verified, but it cannot
   prove timing on a real bus (arbitration loss, dongle buffering, back-pressure).
3. **`/api/disconnect` during a maintenance session kills the session** (fail-closed, see 5.10). The UI should
   eventually refuse it or warn; no change is proposed without approval.
4. **`GET /api/maint/state` is also the batch pump**, so a closed browser tab pauses a batch (documented in
   PHASE3_REPORT.md).
5. **Single-node upload is synchronous**; one node is sent inside the request.
6. **`identify` is floor-based**, because the node never reports its UID outside the session.
7. **ABORT timing on cancellation**: the cancel is acknowledged within 1 s against the model; on hardware it
   depends on the node's response, which remains unverified.

---

## 8. Awaiting approval

Nothing further will be changed — not the integration points, not the Phase 3 file, and Phase 4 is not started —
until this review is approved.

Reproduce everything with:

```
powershell -NoProfile -ExecutionPolicy Bypass -File work\phase3\tests\run-phase3.ps1   # 10 / 10
powershell -NoProfile -ExecutionPolicy Bypass -File work\phase3\tests\smoke.ps1        # 17 / 17
powershell -NoProfile -ExecutionPolicy Bypass -File work\phase2\tests\run-tests.ps1    # 21 / 21
```




