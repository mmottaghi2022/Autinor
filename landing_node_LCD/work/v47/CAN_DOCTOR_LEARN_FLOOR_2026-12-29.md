# CAN doctor — set a node's floor from its own call (2026-12-29)

Feature asked for on the CAN doctor page (`/candoctor`, `Lcd_node_gui\can-doctor.html`), in the
**"calls on the bus (0x040 + floor, what the nodes write)"** section.

## What it does

1. Type the floor the node must have (0..63) and press **Arm - next call sets this floor**.
2. Press the call button **on that node**.  The node writes `0x040 + <its current floor>` (DLC 1,
   1 up / 2 down / 3 both) - the call the section already lists.
3. The page takes the first call seen **after** the arm, looks up the node that issued it
   (the node table row whose *floor* is that call's floor - that is the only identity a call
   frame carries) and writes the armed floor to it with **the same APPLY_FLOOR the node popup's
   Submit uses**: `GET /panel/lcd/floor?floor=N`.

One shot: the arm is cleared by the first call (a call older than the arm - `at` HH:MM:SS more than
4 s before the arm - is ignored, so the in-flight watch window cannot fire it).

## Two write paths (why)

`/panel/lcd/floor?floor=N` alone is the **session-less broadcast** (`05 05 <floor> …` on 0x2A0,
`Set-LcdFloorCan`).  A **V4.6** node ignores it on CAN: `op_needs_session()` (firmware_4
`proto.c:698-710`) makes a node without a live session stay silent on `OP_APPLY`.  So:

* node firmware **< 4.6** → the existing broadcast, as before (ack on 0x2A1 = `ok`);
* node firmware **>= 4.6** (or the broadcast got no ack and the node has a UID) → the page calls the
  same route with **`&uid=<24 hex>`**, and the server runs
  `tools\lcd-can-v46-floor.js --uid … --floor … --host …` (`Set-LcdFloorV46`):
  `'S'` trio → SID_ACK at 100 kbit/s → broadcast wake → `TARGET_SID` session at 500 kbit/s →
  `OP_APPLY APPLY_FLOOR` with the session id → ACK (floor saved, SID dropped, node back at
  100 kbit/s) → 32 s wait for the other woken nodes to fall back → targeted PING = bus clean.
  **≈ 45 s a node.**

`Set-LcdFloorV46` closes the server's own CAN stream and sets `CanBusyUntil = now + 75 s` so no page
poll grabs the dongle while the sequence runs; the doctor's watch loop is paused (`learnBusy`) and
is re-armed 300 ms after the answer, so the bus is not shared.

## Answer shapes

| route | answer |
|---|---|
| `GET /panel/lcd/floor?floor=N` | `{ok, via:'can', floor, ack}` or `{ok:false, error:'APPLY_FLOOR was sent on 0x2A0 but the node did not ack on 0x2A1 …'}` |
| `GET /panel/lcd/floor?floor=N&uid=<24hex>` | `{ok, via:'can-v46', uid, floor, exit, log}` or `{ok:false, …, error:'V4.6 floor write failed (exit N): …'}` |

## Page state (`learn`, `learnBusy`)

* `armLearn()` — validates 0..63, stores `{floor, atSec, armed:true}`, shows **Re-arm** + **cancel**.
* `learnFromCall(c)` — called from both report handlers (`runWatch` and FIND); resolves the node,
  picks the UID row when several share the floor (logs `N nodes sit on floor X - using …`),
  writes the floor, then `pick.floor = f; render()` so the node table shows the new floor.
* the message line under the box says what happened (`call from <uid> SID n v4.6 … → writing floor
  F`, then `floor F written … - V4.6 session sequence acknowledged` or the error).

## Phantom UID (20 hex) in the node table — fixed 15:05

After the learn flow worked (`15:01:31 learn: floor 5 -> ACK (39FF6B… SID 1 v4.6) … DONE … floor 5`)
the node table showed a **fourth row**:

```
50FF6C06758758334450   -   5   -   ready+pictures   - - -  15:01:49
```

That is a **crossed discovery pairing**: node 2's `uid[0..5]` (`50FF6C067587`) + node 1's `uid[6..9]`
(`58334450`, from `39FF6B063139 58334450 1243`) — a **20-hex (uid[0..9]) candidate**, the form a round
takes when its `0x83` frame is lost, with no `ver` and no SID (`verified:false`).  Two causes:

* `tools\lcd-can-doctor.js` dropped phantoms only when `uid.length === 24` (the halves set had 12-hex
  keys only), so the 20-hex phantom survived as a node (`phantoms` counted the 24-hex ones only).
  Now `isPhantom()` handles both: `L = uid[0..12]` must be a verified node's low half, and
  `uid[12..24]` (24 hex) or `uid[12..20]` (20 hex) a verified node's high part.
* the page kept the row for ever: `nodesNow` is keyed by UID and was only ever added to.
  `pruneNodes(ns)` now runs after every watch/FIND report: an **unverified** candidate the report no
  longer lists is dropped at once, a **verified** node is kept (it may be quiet this run) and dropped
  after 5 runs without it.  (Skipped when a report has 0 nodes — a failed run proves nothing.)

Verified 15:06: `node --check` OK on doctor.js and the page script; watch report =
`nodes 3, phantoms 1, sidOk 3` with only `39FF6B…` (floor 10 by then), `50FF6C…` (2), `56FF70…` (2)
— the 20-hex phantom was dropped.  (`run 2/3` of that probe: `socket: 192.168.1.52:8090 did not answer
within 4 s` — the page's own watch loop was holding the dongle's single SLCAN client.)

The "strange log that keeps running" is the **keep watching** loop: one line per run is written on
purpose (a quiet run must not leave an older line standing); untick *keep watching* to stop it.  With
the phantom gone the line says `nodes 3` instead of `nodes 4`.

## Verified (2026-12-29 14:33-14:40, bench C09948, nodes v4.6 on the bus)

* page: `can-doctor.html` 30 283 chars, its `<script>` 22 804 chars → `node --check` OK; the box, the
  three functions and both hooks (`runWatch`, FIND) are in the page and the server serves it from
  disk (`/candoctor` reads `Lcd_node_gui\can-doctor.html` on every request - no restart needed for
  page edits).  PS parse of `icangui-web.ps1`: 0 errors.
* **legacy path** (`/panel/lcd/floor?floor=3`, no uid): `{"ok":false,"via":"can","floor":3,
  "error":"no CAN link: the WiFi SLCAN dongle is not reachable (see the WiFi tab)."}` - the server's
  own CAN stream was closed after the restart; the page's `learnFromCall` falls through to the V4.6
  call whenever `ok` is false **and** the node has a UID, so this is the expected branch.
* **V4.6 path** (`/panel/lcd/floor?floor=3&uid=39FF6B063139583344501243`): the tool ran
  (`tools\out\doctor-floor.out`): `LINK 100 kbit/s … rate confirmed` → `SID 1 assigned (SID_ACK)`
  → `broadcast wake sent` → `waiting 6 s` (dongle served a client 0 s ago) → `LINK 500 kbit/s …
  rate confirmed` → `TARGET_SID gen 1613…1618: no answer` → `ERROR: no session ACCEPT` (exit 7).
  Firmware check: a session is only opened at 500 kbit/s (`CAN_PROG_KBPS 500u`, `SES_NET` at
  `proto.c:1447-1463`, `OP_TARGET_SID` at 1694-1748), so the rate switch in the tool is required,
  not a mistake.  Right after that run the dongle's **SLCAN 8090 stopped accepting TCP**
  (`tcp connect: False` twice, 14:36:57) while its UART bridge 8089 kept working - the known dongle
  wedge (work\v47\DONGLE_GATEWAY_2026-12-29.md): **a dongle power cycle** clears it, and the V4.6
  write has to be re-tested then.
* **fix 1 (14:49) - why the 14:48 test did nothing**: the "call is older than the arm" test had its
  sign inverted (`(arm - call) % 86400 > 4`), so the call that came **21 s after** the arm
  (arm 14:48:03, call 14:48:24) was dropped before any write.  Now `rel = (call - arm + 86400) % 86400`
  and only a value near 86400 (> 85600, i.e. a call older than the arm) is ignored - and that case
  is logged ("learn: ignoring the call at floor N (hh:mm:ss) - it is older than the arm").
* **fix 2 (14:53) - APPLY retried**: the node's session only opened on the **6th** `TARGET_SID`
  attempt (gens 1619..1623 silent, 1624 SES_ACCEPT) and the single `OP_APPLY` got no ACK - the
  bench's dongle link drops single frames.  `tools\lcd-can-v46-floor.js` now sends `APPLY_FLOOR`
  up to **3 times** (900 ms each; a repeat cannot apply twice - after APPLY the node drops the
  session and ignores the extra frame, `op_needs_session`), a NAK still stops at once.
* **works end to end (14:56)**: `GET /panel/lcd/floor?floor=14&uid=39FF6B063139583344501243` →
  `{"ok":true,"via":"can-v46","floor":14,"log":"bus clean: the node answers a PING at 100 kbit/s
  again | DONE uid 39FF6B063139583344501243 floor 14"}` - tool log: LINK 100 kbit/s (rate confirmed)
  → SID 1 assigned (SID_ACK) → broadcast wake → 6 s dongle wait → LINK 500 kbit/s (rate confirmed)
  → TARGET_SID gens 1625..1628 silent, **1629 SES_ACCEPT** → **APPLY_FLOOR 14 acknowledged** →
  32 s → LINK 100 kbit/s, bus clean → DONE.
* **node floors at 14:55** (doctor watch): `39FF6B…` **floor 14** (it was 3 at 14:48 - a write did
  land in between), `50FF6C…` floor 2, `56FF70…` floor 2.  Careful: the project node list in SQLite
  (`board_nodes.floor`) is the *label* stored at registration time, not live - it still says 3.
* **bug found earlier in that run**: the route answered `ok:true` for the failed sequence because
  `$p.ExitCode` stays 0 for a `Start-Process -PassThru` child with redirected stdout.  First fix
  (wait with `Wait-Child` instead of `WaitForExit(ms)`) did **not** help - the second run
  (14:39, dongle down, tool exit 1 `cannot reach the CAN dongle`) still read `exit:0`.
  Final rule: `ok` is made of the tool's own proof line - it prints `DONE uid <UID> floor <N>` only
  after the node acknowledged (`lcd-can-v46-floor.js:286`) - so a failure is now
  `{ok:false, exit:0, error:'V4.6 floor write failed …: ERROR: cannot reach the CAN dongle …'}`.
  (`exit` is kept in the answer as information only.)

