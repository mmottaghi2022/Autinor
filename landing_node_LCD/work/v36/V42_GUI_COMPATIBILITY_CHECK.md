# V4.2 GUI / host compatibility check

| | |
|---|---|
| **Date** | 2026-12-15 |
| **Question** | is the designer / GUI and its upload paths compatible with the **V4.2** firmware (`firmware_4/out/lcdnode-full-v4.2.bin`, `19F2212A…93B860`)? |
| **Mode** | static trace of the host side + one simulation run (real uploader against a mock node emitting 64-frame acks). No firmware or host file was changed for this check; no bus/serial traffic. |
| **Verdict** | **Compatible — no change required.** Every GUI/upload path works with the V4.2 image as it is. Four *cosmetic* stale texts/quirks were found (listed in §6); none affects behaviour. |

What V4.2 changed on the wire / console (see `work/v36/V42_RELEASE_REPORT.md`):

| # | change | visible to the host as |
|---|---|---|
| 1 | `DATA_ACK_EVERY 64u` — periodic DATA progress ack every 64 accepted frames (was 16) | 4× fewer status-0 `0x2A1` frames during a DATA stream; same `detail` semantics |
| 2 | `DATA_NAK_EVERY 64u` + `data_nak_due()` — a persistently refused DATA stream is answered once, then 1 per 64 refused frames (CAN only) | the **first** NAK of a refusal is unchanged; the per-frame NAK flood after it is gone |
| 3 | console key `I` (one counter line on demand) | new manual console key; no host tool sends it |
| 4 | version bump 4.1 → 4.2 | IDENT `d3 = 0x02` (the answer's 4th byte, minor), doctor `04 02`, banner `LCD node V4.2 alive` |

---

## 1. Designer page — `Lcd_node_gui/index.html`

| interaction | code | V4.2 compatibility |
|---|---|---|
| CAN upload window (V3.6, UID session) — `0 · detect`, `1 · check session`, `2 · send`, `■ cancel` | posts `/identify`, `/probe`, `/upload` on `127.0.0.1:8092`; follows `/log?from=` | **compatible** — the window parses no CAN frames itself; it reads the server's JSON + the uploader's stdout lines (`IDENT10 …`, `session OPEN (8B 00)`, `RESULT: N committed …`), all unchanged by V4.2 |
| `detect` → UID autofill | `0x7E0 'I'` identity answer (`IDENT10 <20 hex>`) | **compatible** — the discovery answer (`0x7E0` halves) is untouched by V4.2 |
| serial path (`send to node`, via = UART) | `POST /panel/lcd?via=uart` → `tools/lcd-upload-uart.ps1` | **compatible** (and *better aligned*: see §3) |
| CAN-V path (`send to node`, via = VCAN) | `POST /panel/lcd?via=can` → `tools/lcd-upload.js` (V2.56 uploader, no UID session) | **unchanged by V4.2**; it already cannot open a transfer on any V3+ node (BEGIN → NAK 10) — by design the designer's V3.6 window is the CAN path for V4.x. Pre-existing, not a V4.2 issue |
| `verify` (`/panel/lcd/verify`) and `describeIdent()` | `Get-LcdIdent` over the PROGRAM lead → `{objects, maps, mode, version}` | **compatible** — uses `ok/objects/maps/mode`; `version` is display-only (see the nibble-format quirk, §6) |
| v36 window status line / busy banner | reads `/status` on 8092 | **compatible** — host-side only |
| progress bar / live status | fed by the uploader's own `PROGRESS idx/total …` stdout line, emitted on a 600 ms wall-clock timer inside the send loop (`lcd-can-v36-upload.js:471-474`) | **compatible** — nothing in the bar depends on how many acks the node sends |
| static help text `Needs the V3 firmware (IDENT d3 = 0x06)` | `index.html:2542` | **cosmetic staleness** (text only; no code checks `d3`; it was already stale at V4.0/V4.1 — §6) |

No place in `index.html` compares the firmware version or counts acks; the only version use is printing it.

---

## 2. The two servers

### 2.1 `tools/lcd-v36-upload-server.ps1` (port 8092, the V3.6 CAN upload window)

- It never parses a CAN frame. It starts the uploader (`lcd-can-v36-upload.js`) with `--uid --sid --host
  --port --kbps [--gen] [--raw] [--only-index|--only-list] [--settle]` (`:536-554`) and classifies the run from
  the uploader's **stdout** (`:201-218`): `8B 00 SES_ACCEPT` / `session open` → accepted, `NAK 10` →
  no-session, `RESULT: (\d+) committed, (\d+) failed` → committed. None of those strings changes in V4.2.
- It does **not** forward `--burst`/`--gap` (`:543-554`) — the uploader's defaults (12 / 6 ms) apply. V4.2 does
  not change the uploader defaults, so the server needs no change. (Forwarding those is the open host item of
  the audit, unrelated to compatibility.)
- `/identify` (`:414-448`) runs the uploader's `--identify` (0x7E0 `'I'`, two answer halves) and reads
  `IDENT10 <20 hex>` (`:448`) — untouched by V4.2.
- `/status`, `/log?from=`, `/cancel`, the upload lock: host-side only, nothing about the firmware's ack cadence.

### 2.2 `D:\Projects\Autinor\tools\icangui-web.ps1` (GUI backend, port 8088)

| feature | how it talks to the node | V4.2 |
|---|---|---|
| `/panel/lcd?via=uart` | spawns `tools/lcd-upload-uart.ps1`, then `Get-LcdIdent` over the PROGRAM lead | compatible (see §3.2) |
| `/panel/lcd/verify`, `/panel/lcd/doctor` | UART `PING` (0xA5+8) → IDENT frame; 0x7E0 doctor over CAN | compatible |
| `/canlab` PING | 0x2A0 PING over the dongle's SLCAN; parses the `0x2A1` status-2 answer | compatible |
| CAN upload (via = can) | spawns `tools/lcd-upload.js` (V2.56) | pre-existing limitation for any V3+ node (BEGIN → NAK 10), unchanged by V4.2 |

It does **not** send console keys to the node (no `K`, `Q`, `I` …): its diagnostics are PING/0x7E0 frames on the
bus and the UART/console **log text**. So the new `I` key cannot disturb it.

---

## 3. The host uploaders

### 3.1 `tools/lcd-can-v36-upload.js` (the V3.6 CAN uploader — used by the designer's window)

Grep of the whole file for "16" / "ack" logic shows **no code** that depends on the progress-ack interval; the
only status it acts on during DATA is `1` (NAK):

| logic | code | V4.2 |
|---|---|---|
| DATA loop | `:455-476` — prime PING + 25 ms every 12 frames, send 12 frames with `sock.write`, `sleep(gap)`, scan for `0x2A1` status **1** only (`:465-467`) | unchanged: with acks at 64 the scan just sees fewer status-0 frames it was ignoring anyway |
| BEGIN window | `:402-434` — takes the **last** status 0/1 frame in the window; requires status 0 **and detail 0** | unchanged; a stale progress ack in the window is 4× rarer, so the guard is easier to satisfy, not harder |
| END window | `:494-505` — polls 500 ms until the stream is quiet for 2 polls; takes the **last** status 0/1 frame; success = status 0 AND detail 0 | unchanged; the `detail == 0` wrap still occurs every 256 accepted frames at any interval — the quiet-window rule is still needed and still there |
| APPLY | `:642-646` — last status 0/1 frame; status 2 (IDENT) and non-zero detail ignored | unchanged |
| `ask()` (PING/TARGET/UID) | `:273-286` — matches an answer by predicate within `waitMs` | unchanged (IDENT status 2, session status 0x8B) |
| `prime()` | `:205` — `PING + sleep(25)` | unchanged |
| `--identify` | `:545-571` — 0x7E0 identity halves → `IDENT10` | unchanged |

Comments only: `:15` ("ACK every 16 frames") and `:412` ("the 16-frame DATA progress ack") describe the V4.1
cadence; the logic does not read them (see §6).

### 3.2 `tools/lcd-upload-uart.ps1` (the PROGRAM-lead sender — `send to node` via UART)

This one **is** built on the 64-frame interval and is the reason 64 is the right value:

- `:300-304` — "64 frames = 576 B per block, **matching proto.c's ack every 64 data frames**. WAITING FOR THAT
  ACK IS THE FLOW CONTROL … `$block = 576`"; `:305-316` writes each block and calls `Receive-Ack $AckMs`
  (default 120 ms) when the block is full.
- With V4.2 the node emits **exactly one** progress ack per 64-frame block (it arrives as the 63rd frame of the
  block is stored, i.e. inside the block's ~50 ms wire time at 115 200 baud, well inside the 120 ms wait).
  Every `Receive-Ack` consumes it; nothing stale is left in the buffer.
- That is an **improvement over V4.1**: at the old 16-frame interval each block produced four acks, three of
  which stayed queued in `$rx` and made the following `Receive-Ack` calls return immediately (flow control
  lost). V4.2 restores the 1:1 handshake the script was written for.
- `Drain` / `BEGIN` / `END` / `APPLY` handling (`:254-334`), `Receive-Ack`'s own parsing (`:137-159`) and the
  serial IDENT check after the upload (`:356-386`) are untouched by V4.2.
- The node's refusal rate limit applies to **CAN only** (`!s_srcCan || data_nak_due()` in `proto.c`), so the
  serial path still answers every refused frame.

### 3.3 `tools/lcd-upload.js` (the V2.56 CAN uploader — designer `via=can`)

- Fire-and-forget DATA in bursts; acks are drained, only NAKs matter (`:247-300`); its own comment at `:254`
  already says "the firmware now acks every 64" → the cadence matches V4.2 exactly.
- BEGIN/END/APPLY wait for `waitAck` status 0 → unchanged by V4.2's cadence.
- Against **any** V3+ node its BEGIN (no UID session) is answered NAK 10 and it stops: pre-existing, same for
  V3.6 / V4.0 / V4.1 / V4.2. The designer's V3.6 window is the CAN path for these firmwares.

---

## 4. The new console key `I` and the console paths

- **No host program sends a bare `I` to the node console.** The only `'I'` on the host side is the CAN
  discovery character in `0x7E0` frames (uploader `--identify`, doctor, `lcd-can-ident.js`) — a CAN payload
  byte, not a console byte. The GUI and both servers send no console letters at all: their diagnostics are
  `PING` / `0x7E0` frames and the read-only UART/console *log*.
- The `K` / `Q` console keys are manual (terminal) tools and keep their meaning; `I` was free in the
  production letter set (`D E I M P` were free *before* V4.2; `I` is now taken).
- The production mute (`UART_Debug*` returns while `PROTO_IsBusy()`) still applies to `I`, so `I` is a
  "press it before/after the transfer" key — nothing the GUI does automatically.

---

## 5. The version byte (4.1 → 4.2)

| place | how the version is read | with V4.2 |
|---|---|---|
| `tools/lcd-can-v36-upload.js:295-297` | prints `version byte 0x02` and the label `ident.bytes[3] < 16 ? '(V3 line)' : '(V2 line)'` | `0x02 < 16` → same `(V3 line)` label as 0x01 (V4.1) and 0x06 (V3.6). A label, not a check — the tool never refuses on it |
| doctor / `0x7E0` tools (`lcd-can-doctor.js:155`, `:190`) | `d[2] + '.' + d[3]` (major.minor) | prints **4.2** (correct) |
| `Lcd_node_gui/index.html:2542` | static text `Needs the V3 firmware (IDENT d3 = 0x06)` | text only, no check; stale since V4.0 (§6) |
| `icangui-web.ps1`, `lcd-upload-uart.ps1`, `lcd-ping.ps1`, `lcd-can-ping.ps1` | IDENT over UART, then **nibble formatting** of the minor byte (§6) | shows `0.2` (V4.1 showed `0.1`, V4.0 `0.0`, V3.6 `0.6`) — cosmetic, pre-existing |

No programmatic comparison against the version byte exists in any host component: `grep` for `version`,
`bytes[3]`, `d3` comparisons found only print statements.

---

## 6. Stale texts and pre-existing quirks found (none affects behaviour)

| # | where | what | verdict |
|---|---|---|---|
| 1 | `tools/lcd-can-v36-upload.js:15` ("ACK every 16 frames") and `:412` ("the 16-frame DATA progress ack of an EARLIER object") | comments describe the V4.1 cadence; V4.2 sends the progress ack every 64 frames | comment-only; the code does not use the number (only mentions "detail not 0" logic) |
| 2 | `work/v36/host/mock-node.js:9` and `:91` (`(buf.length / 6) % 16 === 0`) | the test mock node still models the 16-frame cadence | test fixture only; §7 runs the same tests with `% 64` and they pass |
| 3 | `Lcd_node_gui/index.html:2542` ("Needs the V3 firmware (IDENT `d3 = 0x06`)") | static help text for the V3.6 upload window; no code checks `d3` | stale since V4.0 (minor 0), V4.1 (1), V4.2 (2) — cosmetic |
| 4 | `D:\Projects\Autinor\tools\icangui-web.ps1:477` and `:1734`, `tools/lcd-upload-uart.ps1:366`, `tools/lcd-ping.ps1:99`, `tools/lcd-can-ping.ps1:113` | the IDENT `d3` byte (minor) is formatted as nibbles: `floor(v/16).v%16` → V4.2 prints `0.2` (V4.1 printed `0.1`, V4.0 `0.0`, V3.6 `0.6`) | pre-existing display bug; nothing compares on the string. The doctor's `0x7E0` answer (major + minor) prints `4.2` correctly |

None of these was touched in this check (host files are outside the V4.2 release and the change set stays as
reported). Suggested follow-up if wanted: the two comments and the mock cadence (1 and 2) are one-line edits;
the GUI text (3) can say "V3 or newer (V4.x: IDENT `d3` = the minor version)"; for (4) the serial path cannot
know the major version from IDENT at all (IDENT carries only the minor) — either show `fw 0x02` or read the
banner (`LCD node V4.2 alive`) / ask the doctor's `0x7E0` answer.

---

## 7. Simulation — the real uploader against a 64-frame mock node (scratch copy, outside the repo)

Method: `work\v36\host\mock-node.js`, `v36-upload.test.js`, `tools\lcd-can-v36-upload.js` and
`tools\uid-core.js` were copied to `C:\Temp\v42_hostsim\` (the repo copies were not touched); the mock's
progress-ack line `(st.xfer.buf.length / 6) % 16 === 0` (`mock-node.js:91`) was changed to `% 64` so the mock
behaves like V4.2. The tool is the real one.

| run | cadence | result |
|---|---|---|
| `v36-upload.test.js` (control) | mock acks every 16 (V4.1) | **33 passed, 0 failed** |
| `v36-upload.test.js` | mock acks every 64 (V4.2) | **33 passed, 0 failed** |
| one 900 B object (150 DATA frames, crosses both 64-frame ack points; `--gen 2000`) | mock acks every 64 | `exit=0 objects=1 bytesIntact=true committed=true applied=1 naks=0` — `900 B committed (END ACK)`, `RESULT: 1 committed, 0 failed, 1 in the pack   tx lines 182   rx frames 32` |

Note on the unit tests: their objects (SET1 10 B = 2 frames, ARR1 13 B = 3 frames) are below both ack
intervals, so the 16↔64 change does not surface there — the third run is the one that exercises it (two
progress acks, detail 64 and 128, arrive during DATA and are ignored as intended; the END window still
resolves to `ack(0,0)`). The `MOCK_BEGIN_STALE` / `MOCK_END_STALE` / `MOCK_END_WRAP` modes (stale progress
acks with detail 0xA0 / 0x60 / a wrapped 0) already cover the "progress ack in an answer window" cases, and all
pass in both variants.

Not simulated: the UART path (`lcd-upload-uart.ps1` needs a COM port and the node) — its compatibility is the
static argument of §3.2; the rate-limited NAK path is not modelled by the mock (the mock only sends the
single-frame BEGIN/DATA NAKs); and the designer page itself was reviewed statically (§1) rather than driven
in a browser.

---

## 8. Verdict

| component | V4.2 compatible? | basis |
|---|---|---|
| `Lcd_node_gui/index.html` (designer; both upload windows, detect, verify, progress bar) | **yes** | §1 — no version/ack logic; JSON + stdout text unchanged |
| `tools/lcd-v36-upload-server.ps1` | **yes** | §2.1 |
| `tools/icangui-web.ps1` | **yes** | §2.2 |
| `tools/lcd-can-v36-upload.js` | **yes** | §3.1 + §7 simulation |
| `tools/lcd-upload-uart.ps1` | **yes** (better aligned than V4.1) | §3.2 |
| `tools/lcd-upload.js` (`via=can`) | **unchanged** — pre-existing V2-path limitation on any V3+ node | §3.3 |
| doctor / `0x7E0` tools (`lcd-can-doctor.js`, `lcd-can-ident.js`, `lcd-ping.ps1`, `lcd-can-ping.ps1`) | **yes** (doctor prints 4.2; serial IDENT version string shows `0.2` — pre-existing quirk, §6) | §5 |
| new console key `I` | **no collision** with any host tool | §4 |

No host change is needed before flashing V4.2. The four cosmetic items in §6 can be fixed at leisure.




