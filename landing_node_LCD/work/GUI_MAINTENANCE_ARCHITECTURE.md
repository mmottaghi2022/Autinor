# GUI maintenance architecture — report before implementation

**Phase:** §8 (investigate) + §10 (report before coding). **No file outside `work/` was changed, nothing
was built, flashed or transmitted.** Firmware is untouched and stays untouched.

Sources inspected: `Lcd_node_gui/index.html`, `Lcd_node_gui/can-doctor.html`,
`Lcd_node_gui/can-upload.html`, `d:/Projects/Autinor/tools/icangui-web.ps1`,
`tools/lcd-upload.js`, `tools/lcd-can-upload.js`, `tools/lcd-can-doctor.js`,
`firmware_2/app/{proto.c,proto.h,ican.c,ican_ring.c}`, `docs/lcd-node-can-upload-diagnosis.md`,
`work/GRAPHIC_UPDATE_RATE_WINDOW_DESIGN.md`.

---

## 1. What exists today

### 1.1 GUI entry points and upload screens

| page | served by | what it does today |
|---|---|---|
| `/lcdui` (`index.html`) | `icangui-web.ps1` | designer + pack builder (PK01/PK02) + canlab (ping / FIND / alive) + the CAN doctor scan (`scanShutter()`, `index.html:2291`) + a node serial port field defaulting to `COM5` (`nodePortName()`, `:2275`) |
| `/candoctor` (`can-doctor.html`) | idem | doctor table; decodes the `0x7E0` answer and raises the **red alarm** on flag bit 3 (`:90`, `:146`) |
| `/flash` | idem, `:2140-2230` | **firmware flashing** (stm32flash / D2XX / COM). Exists already; **out of scope here and must not be extended** |
| `can-upload.html` | *unclear* | resumable pack sender UI: POSTs the pack to `/api/upload`, polls `/api/log` |

**Important finding:** `can-upload.html` depends on `/api/upload` and `/api/log`, and **neither endpoint
exists in `icangui-web.ps1`** (no `api/upload`, `api/log`, or `can-upload` string in that file). So either a
second server serves it, or the page is stale. *Verify in phase 2 before reusing it* — this is exactly the
kind of "looks like an existing upload screen" that must not be assumed working.

### 1.2 CAN transport as implemented

| aspect | today | evidence |
|---|---|---|
| transport | **TCP SLCAN to the dongle**, port 8090; frames written as `t<id3><dlc1><hex>` | `icangui-web.ps1:106,115`; `tools/lcd-can-upload.js` |
| socket objects | one `$script:CanStream` / `$script:CanClient` | `:106`, `:115` |
| open sequence | `C`, `S<rate>`, `O`, 150 ms apart, **no replies parsed** | `Open-CanLink` `:1295-1329` |
| rate | one global, `tools/out/can-kbps.txt`; `/api/canrate?kbps=N` sets it and closes the stream | `:121-128`, `:3206-3223` |
| receive | `Drain-Can` appends to `$script:CanLines`, and to `$script:CanTrace` **only on payload change**, with a monotonic watermark `$script:CanTraceN` (cap 5000) | `:146-150` |
| one-client guard | `$script:CanBusyUntil` deadline: while set, polling routes do not touch the socket | `:107-114` |
| request/response pattern | `Set-LcdModeCan` `:603-628`, `Set-LcdFloorCan` `:630-654`: send `0501<mode>` / `0505<floor>` on `0x2A0`, then poll `Drain-Can` for a **new** `2A1` whose data starts `00`, 900 ms budget | idem |

The `CanTraceN` watermark in those two helpers is the **only** correct "bind this answer to this request"
mechanism in the codebase, and it is precisely the pattern §4 of the spec demands for the whole uploader.

### 1.3 Dongle connection lifecycle

* Port discovery runs **once at server start** (`Find-DonglePort`, `:92`); `-Dongle COM4` pins it. A server
  started without the port never recovers.
* The USB-serial dongle path (`$script:DongleSp`, `:875`) is a **different** transport (SLCAN over COM, plus
  the UART bridge mode) — not the upload path.
* **No ownership arbitration** beyond `CanBusyUntil`: no lock file, no PID/instance check. Two servers or a
  server plus a CLI tool silently interleave on the dongle's single client slot. Measured on this bench
  today: answers duplicated and delivered one request late when two hosts shared it.

### 1.4 Doctor and discovery as they exist

| emitter | when | form |
|---|---|---|
| `/candoctor` page | while its window is open, **~700 ms** poll | `0x7E0`, `d0=0`, `d2 bit0=1`, `d3=floor` |
| canlab "alive" button | on click | idem, `d3=0` (broadcast) |
| `tools/lcd-can-doctor.js` | one request **per floor**, sequential | idem |
| polling routes `/api/monitor` (3 s), `/api/cantrace` | continuously while a page is open | drain the bus |

Discovery (`0x7E0 d0='I'` + seed/round/mask, answers `d1=0x81/0x82`) exists **only in firmware and in my bench
scripts** — no GUI code implements it, so nothing in the GUI can target a node today.

### 1.5 Session and UID handling

**There is none, anywhere in the GUI or in any tool the GUI can run.** Both reachable senders are V2.x hosts:

* `tools/lcd-upload.js` — `PING` → `BEGIN` → `DATA` → `END` (no TARGET, no UID, `END` with a zero id byte);
* `tools/lcd-can-upload.js` — same, plus `OP_PROGRESS` resumability (`--window`, `--burst`, `--gap`, `--wipe`).

Against a **V3.3** node this cannot work at all: `BEGIN` is refused with `NAK 10` (`NAK_NO_SESSION`,
`proto.c:426-433`) unless `TARGET 0x0B` + `UID_LO 0x0C` + `UID_HI 0x0D` established a session first, and over
CAN `END` must carry the session id in `f[6]` (`proto.c:648-664`). So the session work is **new code**, not a
refactor.

### 1.6 Resource selection and object indexing

* The pack builder emits **PK02**; the last real pack has 18 objects: kind 1 ×5 (fonts), 2 ×4 (layouts),
  3 ×1 (map), 4 ×1 (settings), 5 ×3 (pictures), 6 ×4 (arrows).
* Index rules (firmware `proto.c:181-193`): **FNT1 / LYT1 / ARR1 / BGD1** take their index from `payload[4]`
  of the first DATA frame; **MAP1 / SET1** are always index 0.
* **No selective transfer exists**: both senders take a whole `.bin` pack and stream every object in it.

### 1.7 Progress and result handling

* The GUI scrapes the sender's **stdout** through `/api/log` and classifies lines with regexes
  (`can-upload.html:67`). Fragile, and it cannot distinguish "bytes sent" from "committed".
* Exit codes are coarse: `lcd-upload.js` 0 committed / 1 link died / 3 no node / 4 some object failed;
  `lcd-can-upload.js` 0 / 1 / 2 / 3.
* Nothing verifies `APPLY`, nothing records per-object structured results, nothing separates storage commit
  from transmission.

### 1.8 Batch behaviour

**None.** No node list, no sequencing, no per-node result record, no retry policy.

---

## 2. Gap analysis against the required architecture

| requirement | today | verdict |
|---|---|---|
| one shared comms manager | transport spread over `Open-CanLink`, `Drain-Can`, `CanBusyUntil`, two APPLY helpers, plus a *separate process* per upload | **new** |
| exclusive dongle ownership | `CanBusyUntil` only, no cross-process guard | **new** (lock + instance check) |
| maintenance silence (no doctor, no discovery, no polling routes) | polling routes run on their own timers | **modify** (a maintenance lease must suspend them) |
| continuous receive, no per-request queue clearing | `CanTrace` is watermark-based but **payload-change only**, and the senders reset state per request | **modify** |
| associate answers by op/sid/index/seq/status, never "next frame" | exists only inside `Set-LcdModeCan`/`Set-LcdFloorCan` via `CanTraceN` | **generalise** |
| session TARGET/UID_LO/UID_HI, sid on END, APPLY after commit | absent | **new** |
| selective object transfer | absent (whole pack only) | **new** |
| batch, per-node results, bounded retries, no silent success | absent | **new** |
| GUI maintenance states + controller-disconnected warning | absent | **new** |
| firmware update | **already implemented at `/flash`** | **leave untouched** |

---

## 3. Reuse / modify / new — component by component

| component | decision | why |
|---|---|---|
| `icangui-web.ps1` route table & static pages | **modify** (additive only) | add maintenance routes; existing ones unchanged |
| `Open-CanLink` (`:1295-1329`) | **reuse**, make it report failure | it sends `C`,`S`,`O` and parses nothing, so "opened" is a guess |
| `Drain-Can` + `$CanTrace/$CanTraceN` | **modify** | must record **every** frame with a monotonic index, not only payload changes |
| `CanBusyUntil` (`:107-114`) | **replace** | a deadline is not ownership; needs a lease + a cross-process lock |
| `Set-LcdModeCan` / `Set-LcdFloorCan` (`:603-654`) | **reuse as the pattern** | watermark answer-binding is what the manager generalises |
| `tools/lcd-upload.js`, `tools/lcd-can-upload.js` | **keep for CLI, do not drive from the new GUI path** | §4 requires one manager; both also lack sessions |
| pack builder in `index.html` | **modify** | builds a whole PK02; needs per-object selection (kind+index), format unchanged |
| `can-doctor.html` | **modify** | show "Doctor disabled — maintenance active" and refuse to poll under a lease |
| `/flash` page and routes | **untouched** | firmware update is out of scope |
| firmware, wire formats, `0x2A0`/`0x2A1`/`0x7E0` semantics | **untouched** | spec §7 |

---

## 4. Proposed design

### 4.1 Ownership and the maintenance lease

One file plus one in-memory flag is the single source of truth for "may anything emit?":

```
tools/out/can-lease.json   { "pid": 1234, "since": "<iso>", "mode": "maint|doctor", "instance": "<guid>" }
```

* `POST /api/maint/acquire` — atomic create; refuses if present and the pid is alive, and returns the current
  owner so the UI can name it. Refreshed by a heartbeat, expired on timeout.
* Under a `maint` lease: **doctor polling, discovery, `/api/monitor`, `/api/cantrace` and canlab ping are all
  suspended**; those routes answer `409 maintenance` instead of touching the socket.
* Enforced by one predicate that every send passes through, not by discipline:

```powershell
function Test-CanEmit([int]$id) {
    if (-not $script:Lease)            { return ($id -ne 0x2A0) }            # normal: no uploads
    if ($script:Lease.mode -eq 'maint'){ return ($id -eq 0x2A0) }            # maintenance: 0x2A0 only
    return $true
}
```

* `POST /api/maint/release` — close the SLCAN stream, restore doctor, delete the file. Also on shutdown and
  on expiry, so a crashed tab cannot leave the bus deaf.

### 4.2 One communication manager

```
CanCom {
  Connect()                 # SLCAN open, C / S<rate> / O, verify with PING
  Begin(mode) / End()       # lease acquire / release
  Send(frame)               # serialised writer, consults Test-CanEmit
  Await(match, timeoutMs)   # forward-only scan of the receive log
}
```

Single state enum, single owner, used by both workflows:

```
Normal/Doctor --acquire--> Acquiring --ok--> MaintReady
MaintReady --identify--> Identifying --ok--> Session
Session --accepted--> Uploading --END ack--> Verifying --> Applying --> Completed
                                  \-- any failure --> Failed --> Retry
Any state --cancel--> Aborting --> Releasing --> Normal/Doctor
```

### 4.3 Receive discipline — the part the bench proved matters

* Every frame is appended to an ordered log; **nothing is ever cleared**:

```
rx[i] = { i, t_ms, id, dlc, data }
```

* `Await(predicate, timeoutMs)` starts at `rxCursor`, walks **forward only**, returns the first matching frame
  newer than the cursor and advances past it. Older frames are never revisited.
* Matching uses real protocol fields only: `0x2A1` → `op = data[0]`, status, detail, session id, object index,
  `seq`; `0x7E0` → `data[0] ∈ {'N', 0x81, 0x82}` plus floor/uid fields.
* Anything unmatched goes to `unsolicited[]` and is **shown in the GUI log**, never silently dropped.
* Not theoretical: on this dongle I measured answers arriving **duplicated and one request late** (`0xEE` sent
  in round 1, NAKed in round 2; PING IDENT twice). A "next frame is the answer" host mis-binds every
  transaction; a cursor + predicate host survives it.

### 4.4 Session handling (exactly as the firmware defines it)

| step | frame on `0x2A0` | answer on `0x2A1` |
|---|---|---|
| TARGET | `0B tag[4] sid\|op<<7 gen[2]` | `8B d`: 0 accept, 1 send UID, 2 wrong UID, 3 stale gen, 4 not the 500k bus, 5 bad sid, 6 gen not persistable |
| UID_LO | `0C uid[0..5] sid` | — |
| UID_HI | `0D uid[6..11] sid` | `8B 00` accept, sent only after the generation is persisted |
| BEGIN | `02 kind len16 crc32` | `00 00` accepted, else NAK |
| DATA | `03 seq` + 6 payload bytes | periodic ack / NAK |
| END | `04 0 0 0 0 0 sid 0` | `00 00` = **committed** |
| APPLY | `05 01 mode 0 0 0 0 0` | `00 00` |

Enforced by the manager: no `BEGIN` without `SES_OPEN`; no `DATA` after a failed or expired session; no `APPLY`
before a successful `END`; **the generation is host-owned and strictly increasing** (persist the last used
value in `tools/out/last-gen.txt`, `+1` on `SES_STALE_GEN`, bounded retries). Guessing it costs whole runs, as
this bench showed.

### 4.5 Selective object transfer

* Parse PK02 into `(kind, index, len, crc, bytes)`, with the index following the firmware rule: the first DATA
  frame's `payload[4]` for FNT1/LYT1/ARR1/BGD1, always 0 for MAP1/SET1 (`proto.c:181-193`).
* The operator ticks objects; the manager streams **only** those, each with its own BEGIN/END.
* A picture-only update therefore never touches fonts and vice versa. Lengths, CRCs, kinds and indexing are
  byte-identical to what the whole-pack sender would have sent.

### 4.6 Batch orchestration

```
for each selected node (sequential, never concurrent):
    Acquire (once per batch) -> Identify -> Session -> per selected object: BEGIN/DATA/END -> APPLY
    record { uid, floor, objects:[{kind,index,result,crc}], verdict }  then release the session
```

* A failed node gets its own `Failed` record and **cannot affect another node's record**.
* Policy chosen before start: *continue on failure* (default) or *stop at first failure*.
* Retry re-runs **only** failed nodes and, inside them, only objects not already committed.
* No automatic whole-batch restart after a communication failure.

### 4.7 GUI states, warnings, operator view

* A state banner always shows the §4.2 enum plus `Doctor: disabled (maintenance)`.
* A red banner, acknowledged once, states **"the iCAN controller must be physically disconnected"** and why
  (`docs/ican-can-buses.md` §1.5 / design §1.9: an unacknowledged node pushes the controller into a channel
  re-init that drops all sixteen landings).
* Batch table: floor + UID per node, per-object rows, verdict, elapsed, per-node retry.
* Success = END-ack **and** APPLY-ack. "Bytes sent" is shown as `Uploading`, never as done.

### 4.8 Error taxonomy → action

| error | detected by | action |
|---|---|---|
| dongle owned by another client | lease file / connect failure | refuse to start, name the owner |
| dongle disconnected | write or connect error | `Failed`, offer reconnect, keep the record |
| node not found | no `IDENT`/no session answer after N tries | `Failed` for that node |
| UID mismatch | `8B 02` | `Failed`, no blind retry |
| stale generation | `8B 03` | generation `+1`, retry (bounded, e.g. 5) |
| session rejected / absent | `8B 04/05`, `BEGIN → NAK 10` | re-run TARGET+UID, bounded |
| session timeout | no answer within `SESSION_MS` (5 s) | re-establish; never continue DATA |
| DATA NAK | `01 xx` | stop the object, re-BEGIN it; never continue a shifted stream |
| transfer timeout | `Await` expiry | query state first (`OP_PROGRESS` 0x09), do not advance blindly |
| CRC mismatch | END NAK | re-send that object only |
| storage failure | END NAK 5/6 | `Failed`; `APPLY_WIPE` (0x05 06) is manual recovery only |
| APPLY failure | no `00 00` after `05 01` | `Failed`, node not complete |
| duplicate / late response | cursor + predicate mismatch | logged to `unsolicited[]`, never applied |

### 4.9 Explicit non-goals

No firmware update (exists at `/flash`, untouched), no CAN master or token polling, no change to normal
`0x010`/`0x2A2` traffic, no change to identifiers, payloads, the six-byte DATA rule, indexing or NAND.

---

## 5. Test plan — mocked transport, no physical frames

A mock `CanCom` replaces the socket, scripts node behaviour per UID and can inject late, duplicated and missing
answers while recording every frame the GUI emitted.

| # | test | assertion |
|---|---|---|
| 1 | single-node full pack | END-ack + APPLY-ack, one session |
| 2 | picture-only | only kind-5 BEGINs emitted |
| 3 | font-only | only kind-1 BEGINs emitted |
| 4 | multi-object | one session, N objects, per-object results |
| 5 | batch of 3 nodes | strictly sequential, 3 records, no time overlap |
| 6 | middle node fails | 1 and 3 succeed, 2 `Failed`, records independent |
| 7 | retry failed node | only that node, only uncommitted objects |
| 8 | duplicate response | accepted once, second logged unsolicited |
| 9 | late response | transaction times out cleanly, late frame logged not applied |
| 10 | stale generation | one `+1` then success |
| 11 | session timeout | no DATA/APPLY after it |
| 12 | dongle ownership conflict | second acquire refused, zero frames emitted |
| 13 | doctor suppressed | zero `0x7E0` while the lease is held |
| 14 | doctor restored | polling resumes after release |
| 15 | no firmware commands | frame log has no flash/boot opcode |

---

## 6. Limitations and risks found during the investigation

1. **Session support is missing on the whole host side.** Both senders are V2.x; §4.4 is entirely new code and
   is the largest single piece of work.
2. **The CAN session path is unproven on hardware.** In this bench session a UART session opened cleanly
   (`8B 00`, then BEGIN ACK), but over CAN the UID halves never produced an answer while `TARGET` was answered
   and `0x7E0` worked, with dongle TEC/txfail at 0 — an **open defect**, see
   `work/CAN_UID_SESSION_FAILURE_AUDIT.md`. The CAN batch workflow can be built and unit-tested now, but not
   accepted on hardware until that is closed.
3. **Answer delivery on this dongle is duplicated and late** (measured). §4.3 is mandatory, not style.
4. `can-upload.html` looks like **dead UI**: its `/api/upload` and `/api/log` endpoints are not in the running
   server. Do not build on it.
5. DATA ack cadence is quoted as 16 in one place and 64 in another — **read `proto.c` `s_dataCount` before
   choosing a window**; the window is an optimisation, not a guarantee.
6. Over CAN, `END` **must** carry the sid; a zero id is refused (`proto.c:659`). Any reused snippet sending
   `04 00…` is wrong for V3.x.

---

## 7. Decisions needed before coding

| # | question | recommendation |
|---|---|---|
| 1 | where the new UI lives | new pages `maint-batch.html` + `maint-single.html` served by the same server, linked from `/lcdui` |
| 2 | manager in PowerShell (server) or Node child | **server-side PowerShell** — one owner, no second process, matches `Set-LcdModeCan` |
| 3 | default batch failure policy | continue-on-failure, with an explicit "stop at first failure" option |
| 4 | how the batch node list is built | doctor (`0x7E0`, `d3=floor`) **before** the lease to list candidates, then UID confirm inside maintenance |
| 5 | UART fallback | not in scope: the task is CAN-only, and mixing carriers changes the ownership story |

**Phase 2 on approval:** lease + `CanCom` + session machine first (tests 10-15), then the single-node screen
(2-4), then batch (5-7), then the doctor-suppression UI (13-14). No flashing, no NAND writes, no CAN
transmission without explicit authorisation.
