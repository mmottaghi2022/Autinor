# iCAN "Info & Visu." → history log (2026-12-29)

Stage 3 of the identification work.  The vendor **VisuPC "Info"** page shows **exactly three items**
for a board, and this GUI shows the same three — nothing else — read straight from the iCAN
**parameter registers** (no LCD menu walk), appended to a **history log on every connect**, opened
as a **popup window** with one button per item per row.

## The three items and their registers (`iCan.vpc` / `tools\out\ican-defs.csv`)

**1. Starts counter** — `NBDEM`, `0x3F0`, 32 bit (firmware name `NBDEMARRAGES`), unit —.
Bench board: `0` (never ran in service; the counter lives in EEPROM and only the real board counts).

**2. Default history** — the last ten fault records `D0…D9` at `0x300 + 0x0C·n`, **always ten rows**:

| offset | field | bits | type | meaning |
|---|---|---|---|---|
| `+0x00` | `DnCODE` | 7 | D `@DEFAUT` bitmap | fault code(s) of that slot (`no fault` when empty) |
| `+0x01` | `DnPOSITION` | 6 | D | level where it happened |
| `+0x02` | `DnINFO` | 16 | B | bit list `DIX,HUIT,SIX,ZAR,ZPV,ZPO,GV,MO,MVT,PARBANDE` |
| `+0x04` | `DnDATEHEURE` | 32 | H | packed date/time (min 0-5, hour 6-10, day 11-15, month 16-19, year 20-31) |
| `+0x08` | `DnALTITUDE` | 32 | D `###.###m` | car altitude |

Bench board (13:34): D0 = `008 SUSPENSION DEPART. | 016 FIN DE COURSE EN REVISION (FREV)` @
**2026-12-29 08:39**, D1 @ 2026-12-28 10:24, D2/D3 @ 2026-12-28 08:57, … all ten slots filled.

**3. Tape diagnostic** — the memorised tape record, in the parameter page right above the counters:

| register | addr | bits | type | bench value (13:35) |
|---|---|---|---|---|
| `MBANDE` | `0x3D0` | 32 | D `###.###m` | `6.002 m` (`0x00001772`) |
| `MECRANS` | `0x3D4` | 16 | D | `176` (`0x00B0`) |
| `MINSC` | `0x3D6` | 8 | D | `0` (minutes) |
| `MSECONDES` | `0x3D7` | 8 | D | `41` (seconds) |
| `MDATEHEHRE` | `0x3D8` | 32 | H packed | `0x7EACEA27` = **2026-12-29 08:39** (same instant as D0) |

Blocks read (`$script:InfoBlocks`): `0x300,0x310,…,0x370` (the ten defaults), `0x3D0` (tape
diagnostic), `0x3F0` (NBDEM / NBHEURES / VERSION) — **10 blocks**, ~1–2 s, once per connect.
`Read-Block` + `Format-Value` / `Get-FaultWords` / `Format-PackedDateTime` are the existing helpers,
so the wording matches the Parameters / Variables tabs.
Dropped after the first cut of this page (they are **not** "Info & Visu."): `VISU1..4` (0x830..),
`ORDRES/MONTEES/DESCENTES` (0x840..0x874), `DEFAUT`/`DEF1` active words, `NBHEURES` (kept in the row
data only).  The `0x380–0x3CF` zone stays all-zero — read live, so the tape record really is the
`0x3D0` block.

## Database (`tools\ican-ident-db.py`, table `board_info`, append-only)

```
id | serial | ts | version | starts | hours | fault | visu1..visu4 | ordres | montees | descentes | data
```
`data` = the snapshot JSON: `{when, identity, version, starts, hours, defaults[10], tape{bande,
bande_raw, ecrans, minutes, seconds, when, when_raw}, bad}`.  Promoted: `starts` and `fault`
(= the D0 text); the `visu*/ordres/montees/descentes` columns stay empty now (schema kept so an
older file opens unchanged).  Commands: `info_save` (stdin JSON, insert only), `info_list <serial>
[limit]` (newest first, default 200), `info_delete` (stdin `{serial,id}` — the only delete path).

## Server (`tools\icangui-web.ps1`)

* `Get-InfoVisuSnapshot` — reads the 10 blocks, returns `{when, identity, version, starts, hours,
  defaults[10 × {slot, fault, position, info, when, altitude}], tape{…}, bad}`; `$null` when
  nothing answered on the board link.
* `Save-InfoVisuSnapshot` — appends the row (`info_save`) under a valid serial.
* **`/api/connect`** — after the serial is read: snapshot + save, and the answer now carries
  `info_saved` (true/false).  This is the "upon connect" record; a reconnect appends a new row.
* `GET /api/infovisu` — live snapshot (no record); `?record=1` appends it and answers `{ok, saved, id, snapshot}`.
* `GET /api/infovisu/history?serial=C09948` — the log of that board: `{ok, serial, total, rows[]}`.
* `POST /api/infovisu/delete` — `{serial, id}` (admin only; the automatic flow never deletes).
* `GET /infovisu` — the popup page (`$script:InfoVisuHtml`).

## The popup

`/infovisu` — a standalone dark page (badges: board serial, `n of total row(s)`, Refresh; 30 s
auto-refresh).  **One row per connect**, columns **# | When (PC) | Version | Starts counter |
Default history | Tape diagnostic** — each of the last three is a **button**; pressing it shows that
row's data in the panel below:

* **Starts counter** → the big number (`NBDEM 0x3F0`).
* **Default history** → a table of the **ten** slots `D0…D9` (Fault code, Level, Info, Date / hour,
  Altitude) — red when a code is present, green `no fault`; an empty slot still shows its row.
* **Tape diagnostic** → MBANDE (tape position, m + raw), MECRANS, MINSC, MSECONDES, MDATEHEHRE
  (decoded + raw).

Links that open it with `window.open(..., 'infovisu', 'width=1280,height=720,...')`:

* `/ident` header — **Info & Visu log ↗** (passes `?serial=<the loaded board>`),
* main page nav — **Info & Visu log ↗**.

## Measured (13:12-13:14, then the three-item rework at 13:40)

* First cut (17 blocks) recorded `visu1..4` + the calls/sends counters — **removed**: not
  "Info & Visu.".  Its 4 test rows (ids 1-4) were deleted so the log starts on the three-item shape.
* `GET /api/connect?via=auto` → `{"ok":true,"serial":"C09948","serial_valid":true,"serial_known":true,
  "needs_identification":false,"info_saved":true}` — one row per connect.
* `GET /api/infovisu` (no record) → `ok:true`: `starts 0`, `defaults` **10** entries
  (D0 `008 SUSPENSION DEPART. | 016 FIN DE COURSE EN REVISION (FREV)` @ 2026-12-29 08:39,
  D1 @ 2026-12-28 10:24, D2/D3 @ 2026-12-28 08:57, …), `tape` = `6.002 m / 0x00001772`, ecrans
  `176`, minutes `0`, seconds `41`, when `2026-12-29 08:39` (`0x7EACEA27`).
* `GET /api/infovisu/history?serial=C09948` → the row(s) with `starts`, `fault` (D0 text) and the
  JSON in `data`; `POST /api/infovisu/delete {"serial":"C09948","id":999999}` → `{"ok":true,"deleted":0}`.
* `/ident` page carries the popup link, the main page nav carries `Info & Visu log ↗`.
* **node registry guard added** (same session): a scan report with 0 nodes *and* 0 frames / alive /
  calls / lamps (or `ok:false`) no longer flips every node to "not available" — one unlucky scan at
  13:08:51 had done that; the 13:14:20 scan found all three nodes again (`sidOk 3`, `phantoms 1`).

