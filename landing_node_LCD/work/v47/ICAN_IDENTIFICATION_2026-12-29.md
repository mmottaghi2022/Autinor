# iCAN identification — serial number on the board + SQLite record (2026-12-29)

The iCAN has no serial number of its own: no UID register is read, no id opcode exists, the
`ICAN-V4.29 191025` identify string is model+version+date only (ICAN_MENU_PROTOCOL §14).  So the GUI
**gives** every board a serial and keeps the project data for it.

## Serial number on the board

* Stored in the spare parameter block **`0x3E0..0x3E7`** (8 ASCII bytes, zero padded), written with
  the `'8'` byte-write (`(addrHi + addrLo + data) & 0xFF` checksum) — the block is committed to the
  board's EEPROM with its page and was **verified across a power cycle** (docs/ican-serial-protocol
  §14.1).
* Format: **one letter + five digits**, e.g. `C09948` (`^[A-Z][0-9]{5}$`).  Anything else in the
  block (the earlier test value `123456` was there) counts as "no serial".
* Read back with the `'3'` block read at `0x3E0`.

## SQLite database

* File: `tools\data\ican-ident.db`
* Helper: `tools\ican-ident-db.py` (Python 3 `sqlite3`; the PowerShell server calls it per request
  and talks JSON on stdin/stdout — `init`, `get <serial>`, `list`, `save` (JSON on stdin),
  `delete <serial>`).
* Table `boards`, keyed by `serial`:

| column | meaning |
|---|---|
| `serial` | primary key, e.g. `C09948` |
| `project` | project name |
| `address` | address |
| `gps` | GPS location ("48.8698,2.3314") |
| `contact` | contact person |
| `phone1` / `phone2` / `phone3` | up to 3 telephone lines |
| `email` | e-mail |
| `inverter_serial` | inverter serial number |
| `door_serial` | door operator serial number |
| `head_serial` | head serial number |
| `created_at` / `updated_at` | timestamps |

### The LCD nodes of a project (`board_nodes`)

A second table holds the LCD nodes that belong to that board/project — one row per node, keyed by
the node's **STM32 96-bit UID** (24 hex, the value it announces on 0x7E0 in the identity scan):

| column | meaning |
|---|---|
| `serial` | the iCAN serial of the project (C09948) |
| `uid` | 24 hex - the node's STM32 unique id |
| `name` | free text ("Car box", "Landing 1", …) |
| `floor` | the floor / position it serves |
| `added_at` | timestamp |

UIDs can be typed in on `/ident` or taken from the CAN: **Find on CAN** runs the same scan the CAN
doctor's FIND does — `GET /panel/lcd/watch?secs=4&kbps=100` (that route runs
`tools\lcd-can-doctor.js --json --watch …`: the UID discovery plus the `'S'` SID proof, so a row
marked *verified* was answered by a node that really owns that 24-hex UID; phantoms are dropped by
the tool).  The page lists `nodes[]` with `uid`, `floor`, `sid`, `verified` and one click adds the
node.  `NODE` rows are 24 hex (V4.5+ firmware, 0x81+0x83) or **20 hex** for old firmware
(0x81+0x82 only, the bus carries 10 of the 12 bytes) — both are accepted.

(/api/canlab/detect is NOT the scan - it only measures the CAN bit rate and returns no UIDs.  An
earlier version of this page called it and showed nothing; the UID it once showed was a test row
`0A1B2C3D4E5F60718293A4B5` that had been inserted while testing the node table - never a node.)

## API (separate from the rest of the GUI)

| route | what it does |
|---|---|
| `GET /ident` | the page (HTML) |
| `GET /api/ident` | serial read from the board (0x3E0) + its record: `{ok, link, serial, valid, known, needs_form, record, db}` |
| `GET /api/ident?serial=C09948` | just that record (the list on the page) |
| `POST /api/ident/save` | JSON body `{serial, project, address, gps, contact, phone1..3, email, inverter_serial, door_serial, head_serial, write_board}` → validates the serial, writes it to the board when `write_board`, stores the record |
| `GET /api/ident/list` | every known board |
| `GET /api/ident/nodes?serial=C09948` | the LCD node UIDs of that project |
| `POST /api/ident/node` | JSON `{serial, uid, name, floor}` → add/update one node UID (24 hex validated), answers the new list |
| `POST /api/ident/node/delete` | JSON `{serial, uid}` → remove one node |
| `GET /api/ident/delete?serial=…` | remove a record |
| `GET /api/serial` / `?v=C09948` | the raw 0x3E0 block (used before the identification feature existed) |

`GET /api/connect` also reports `serial`, `serial_valid`, `serial_known`, `needs_identification` —
every connect reads the board's serial, so an unknown board is always flagged.

## First-time behaviour

`needs_form` is true when the board's serial is missing/invalid **or** the serial has no record in
the database.  The `/ident` page then shows a red "First-time identification required" banner, and
the main page's Reconnect message points at `/ident`.  Saving writes the serial to the board and the
form to SQLite; after that the page shows "Board C09948 identified: <project>".

## Measured (2026-12-29 11:10)

* before: board serial `123456` → `/api/ident` `valid:false, needs_form:true`
* `POST /api/ident/save` with `C09948` + the form + `write_board:true` → serial written to 0x3E0,
  record stored
* after: `/api/ident` `serial:"C09948", valid:true, known:true, needs_form:false`;
  `/api/serial` reads `C09948`; `/api/ident/list` shows the board; `/api/connect` reports
  `needs_identification:false`

## Ident list stuck on "not available" (15:23-15:35) — three causes

1. **The board serial is now D12345.** `/api/serial` → `4431323334350000` ("D12345"); the DB has
   `D12345 / Factory / mehdi mottaghi` (15:26) beside `C09948 / Ascenseur Demo`.  The automatic scan
   registers the nodes under **the serial read from the connected board**, so the three nodes are in
   **D12345** (`first_seen 15:25:46`, `available:1`, `last_seen 15:26:19`).  The **C09948** list the
   page was showing (last_seen 15:06:09) can never change while the board answers D12345.
   The scan itself is fine: `lcd-can-doctor.js --json --watch 4` → 3 verified nodes (floors 10, 2, 2).
2. **A throttled scan answered nothing** (the button could easily fall inside the 15 s window) → the
   page could only say "no scan result (throttled, or no board link)".  Now:
   * `GET /api/ident/nodes?…&scan=1&force=1` bypasses the throttle — **"Scan CAN now" sends force=1**;
   * a skipped scan answers `{scanned:false, why:'…'}` with `throttled | no-board-link | no-report |
     empty-report` and the page prints that reason;
   * if the scan registered under a serial other than the one the page shows, the message says
     `scan done: 3 node(s) answered - registered under D12345 (the serial read from the connected
     board), not C09948`.
3. **A watch run with traffic but no node answer cleared every node** (`available 0`): on this lossy
   SLCAN link the UID discovery misses rounds (15:32: `alive`/`ids` present, `nodes` empty).  Now a
   0-node run never clears at once: `$script:NodesEmptyScans` counts them and only **4 in a row**
   clear availability; a run that saw nothing at all is still ignored.

State at 15:36: the dongle's **SLCAN 8090 accepts TCP but does not answer** (`V` → nothing) while its
UART bridge 8089 still answers — the known wedge, needs a **dongle power cycle** before CAN scans run
again (the `/api/connect` of the 15:34 restart also failed on 8089: "no answer … it serves one
client, is it held by another?").

## Automatic node registry (append-only) — 2026-12-29 12:50

The LCD-node list of a project is filled **by itself** from the CAN:

* **how**: the same scan the CAN doctor's FIND runs — `tools\lcd-can-doctor.js --json --watch 4`
  (UID discovery + the `'S'` SID proof, phantoms dropped).  Triggered by
  `GET /api/ident/nodes?serial=C09948&scan=1` (server throttle 15 s), by every `/panel/lcd/watch`
  (so the CAN doctor's own FIND feeds the registry too) and by the `/ident` page itself
  (`scanNodes()` on load + every 20 s).
* **what happens**: `tools\ican-ident-db.py node_auto` upserts every UID that answered under the
  connected board's serial.  New UID → **inserted** (`type = LCD 5Inch`, `firmware` = the `ver` the
  node reports, `floor`, `first_seen = last_seen = now`, `available = 1`).  Known UID →
  `firmware/floor/last_seen` refreshed, `available = 1`.  A row that did **not** answer this time
  stays and gets `available = 0` → the page shows **not available**.  **A scan never deletes a
  row** (append-only); only the page's *remove* link does.
* **no SID in the table**: the SID is only the tool's proof a UID is real.
* **before the GUI closes**: `tools\stop-gui.ps1` calls `GET /api/ident/offline` first, which sets
  `available = 0` for the project's nodes (rows stay) — a closed GUI never leaves a node looking
  available.
* page columns: UID | **Type** (LCD 5Inch) | **Firmware** (e.g. 4.6) | Floor | **Status**
  (available / not available) | Last seen | Name | remove.  The manual UID input / "add to project"
  row is gone - the scan does it.
* **a scan that produced nothing proves nothing**: when a report has 0 nodes **and** 0 frames
  (`ids`), 0 `alive`, 0 `calls`, 0 `lamps` (busy CAN port, dongle retry, tool error, `ok:false`) the
  registry is left untouched - otherwise one unlucky scan flipped all three nodes to
  "not available" for 20 s (seen 13:08:51, the next scan at 13:14:20 found all three again).

Table `board_nodes` after the migration: `serial, uid, name, floor, type, firmware, first_seen,
last_seen, available, added_at` (an older file gets the new columns via `PRAGMA table_info` +
`ALTER TABLE` on first open, `migrate_nodes()`).

| route | what it does |
|---|---|
| `GET /api/ident/nodes?serial=C09948&scan=1` | scan now (throttled 15 s) + register + `{ok, serial, scanned, seen, nodes}` |
| `GET /api/ident/offline` | all nodes of the connected/last board → `available = 0` (called by stop-gui.ps1) |

Measured 12:36-12:38: the doctor scan found **3** nodes, all verified (`sidOk 3, phantoms 0`):
`39FF6B063139583344501243` (floor 3, fw 4.6), `50FF6C067587545010401867` (floor 2, fw 4.6),
`56FF70067586534959411167` (floor 2, fw 4.6) — the three rows of project `C09948`.

