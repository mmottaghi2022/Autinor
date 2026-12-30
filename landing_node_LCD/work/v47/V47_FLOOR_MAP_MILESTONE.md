# V4.7 — node settings by SID: floor + CREP map rows from the host (additive, wire change)

**Status:** milestone specification (draft) — 2026-12-26.
**Basis:** the source as it stands today (V4.6c): `firmware_4/app/{proto.c,proto.h,store.c,store.h,map.c,menu.c,app.h}`,
the host libraries `tools/v46-core.js`, `tools/v44-core.js`, `tools/lcd-can-doctor.js`, and the panel page
(`/panel`, `Floor labels (CREP)` box in `tools/icangui-web.ps1`).
**Parent:** V4.6 (`work/v46/V46_SHORT_ID_HANDSHAKE_MILESTONE.md`).

## 0. What the operator asked for

| # | request | example |
|---|---|---|
| 1 | set a node's **floor** from the PC, addressed by UID/SID (not by a 100 kbit/s broadcast) | node at floor 0 → floor 11 |
| 2 | set one **CREP map row** from the PC: which text a CREP code shows | code 1 shows `1` now → later `GF` |
| 3 | floor font carries **0-9, A-Z, a-z, `-`** so any label can be typed later | upload once, write any label |

## 1. Gap analysis (what already works, what is missing)

### 1.1 Floor by SID — the firmware already does it, only the host is missing

| piece | where | state |
|---|---|---|
| SID assignment `'S'` (UID → SID 1..64, `SID_ACK`) | `proto.c` `sid_request()` (V4.6 §3) | **exists** |
| one-frame session by SID `OP_TARGET_SID 0x10` (500 kbit/s, session id ≠ 0, generation newer, persisted, `SES_ACCEPT`) | `proto.c:1694-1754` + `PROTO_ServiceSession()` `:3119` | **exists** |
| `OP_APPLY` gate on CAN: live session **and** `f[7] == s_ses.id` | `proto.c:1180-1192` | **exists** |
| `APPLY_FLOOR` (`cmd 5`): `floor_base = arg & 0x3F; CFG_Save();` | `proto.c:649-652` | **exists** |
| `APPLY` clears the SID and returns the node to 100 kbit/s | `proto.c:1202-1217` | **exists** |
| host builders `buildTargetSid(sid,ses,gen)`, `buildApply(APPLY.FLOOR, floor, ses)`, `nextGen()`, `SES 3` gen-doubling retry | `v46-core.js:84`, `v44-core.js:82`, `v46-batch.js:349-366` | **exists** |

**So feature 1 needs NO firmware change.** The only reason "set floor" does nothing today is the host:
`/panel/lcd/floor` → `Set-LcdFloorCan()` sends a bare `05 05 <floor> 00 00 00 00 00` (**d7 = 0, no session**)
→ V4.6 refuses on CAN with `NAK_BAD_SESSION` (`proto.c:1180-1186`).

**Sequence (host), per node — the shape of a batch, without the upload:**

1. 100 kbit/s: `'S'` trio → SID for that UID (`lcd-can-doctor.js` already does discovery + SID).
2. wake **that node only**: `0x7E0` `'P'` + its tag → the node switches to 500 kbit/s.
3. 500 kbit/s: `OP_TARGET_SID(sid, ses, gen)` → wait `0x8B` `SES 0` (ACCEPT); on `SES 3` retry with the
   doubled generation (`v46-batch.js` rule).
4. `OP_APPLY(APPLY_FLOOR, floor, f[7]=ses)` → ACK 0 → node sets `floor_base`, `CFG_Save()`, drops the SID,
   returns to 100 kbit/s by itself.
5. host back to 100 kbit/s; repeat for the next node (never two nodes awake: a node left at 500 error-flags
   the field bus).

### 1.2 CREP map row from the host — one new opcode (this is the real firmware work)

Today the code → label table is the **MAP1 object of the pack** (`store.c map_load()`, `MAP_ROWS_MAX 64`,
`MAP_TEXT_MAX 8`, rows `{crep, design, label}`). Changing one row therefore means re-uploading the whole pack
(map + fonts + layouts + background). Nothing on the wire can touch it: `STORE_MapSet()` exists (RAM only,
`row < s_mapCount`) and `STORE_MapSave()` folds it back into MAP1, but only the **panel menu** (page 5,
design only) calls them.

What already works in our favour:

- `MAP_FloorText()` (`map.c:14-52`) is evaluated at **paint time**: a code with no row prints the code in
  decimal (`code>=10 → tens digit + units`), so "code 1 shows 1" is the built-in fallback and needs no row;
- after the map changes only `g_scene.dirty = 1` + `LAYOUT_Invalidate()` is needed to repaint — no upload;
- `OP_READ` with **kind 3 = `STORE_MAP`** (`store.h:19`) reads the MAP1 object back, so the host can verify
  what the node holds.

### 1.3 Full alphabet on the node — designer only

`Lcd_node_gui/index.html` builds a floor element's charset from **digits + the labels currently in the MAP**
(`charsFor()` `:422`, `charset()` `:1626-1629`), and the label box upper-cases what is typed (`:1184`).
A label with a character the slot lacks is not lost, it **falls back to slot 0** (8×16 ASCII, ×8 max =
128 px) — wrong size rather than wrong text. See §4.

## 2. Wire: `OP_MAP 0x12` (V4.7)

Same gate as `OP_APPLY`: on CAN it needs a **live session and a matching session id**; 500 kbit/s only
(`session_net_ok()`). A node with no session stays silent (V4.3 S1 rule).

```
request  : [0x12, code, design | len<<2 | more<<7, c0, c1, c2, c3, ses]
answer   : the standard ACK/NAK (status 0/1) with the V4.3 identity block (d2 = 0x12)
```

| field | rule |
|---|---|
| `code`   | 0..63; **50 and 52 refused** (the fixed out-of-service boxes, `proto.c:2176-2183`) |
| `design` | 0..3 (the row's design — the fallback `MAP_Design()` uses when the DESIGN menu's layout is missing) |
| `len`    | 0..8 characters of the label (`MAP_TEXT_MAX`) |
| `more`   | 1 = another frame follows (chars 4..7), 0 = last frame → commit |
| `c0..c3` | characters 0..3 (or 4..7) of the label, ASCII, padded with 0 |
| `ses`    | session id (same gate as `OP_APPLY`) |

- Labels ≤ 4 characters: **one** frame. 5..8 characters: two frames (the node stages the first half in an
  8-byte RAM buffer keyed by `code`, like `SID_LO`/`SID_HI`; another code or a timeout drops the stage).
- The node stores into RAM with a new `STORE_MapPut(code, design, text)` in `store.c`: **update** the row
  whose `crep == code`, else **append** it when `s_mapCount < MAP_ROWS_MAX` (the existing `STORE_MapSet()`
  only updates, `row < s_mapCount`). Table full and code unknown → NAK.
- **Persistence and repaint are deferred to the main loop**: `STORE_MapSave()` is a synchronous NAND write
  (`STORE_Begin/Data/End`, `store.c:1109-1155`) and must not run inside a frame handler. The handler sets
  `s_mapSavePending`; the main loop (next to `PROTO_TakeReload()`) calls `STORE_MapSave()` +
  `LAYOUT_Invalidate()` + `g_scene.dirty = 1`. The ACK means "accepted into RAM", as for every other opcode.
- The write is **permanent** (MAP1 is rewritten). A later full pack upload replaces the map again — the GUI
  must say so.
- One session can carry many rows (`TARGET_SID` once, N × `OP_MAP`), then `OP_APPLY(APPLY_SETTINGS, 0, ses)`
  re-reads config/fonts/layouts and drops the SID (also returns the node to 100 kbit/s).

## 3. Host / GUI

- `tools/v47-map.js` (or additions to `v46-core.js`): `buildMapSet(code, design, label, ses)` → 1 or 2 frames;
  `mapRowsFrom(buf)` to decode the `OP_READ` kind-3 answer for verification.
- one shared helper for both features: `openSidSession(sid, gen, ses)` (wake → `TARGET_SID` → wait ACCEPT),
  then either `buildApply(APPLY.FLOOR, floor, ses)` or N × `buildMapSet(...)`.
- the panel's `Floor labels (CREP)` box gets a second button: **send to node** (writes the MAP row over CAN
  for the selected node) next to today's **set** (writes `CREP_n` in the controller).
- the GUI's `/panel/lcd/floor` route is rewritten onto the SID session (today it sends the legacy frame).

## 4. Font: full alphabet for floor elements

- `index.html`: for `e.type === 'floor'` add `A-Z` (65..90), `a-z` (97..122) and `-` (45) to `charsFor()`
  and `charset()` — 63 glyphs + space, inside `FONT_CODES_MAX 128`.
- stop upper-casing the map label input (`:1184`) if lowercase labels are wanted.
- **cost**: one 400 px glyph (240×400) = 12 000 B → 63 glyphs ≈ **756 KB**; at a 100 px cell (60×100)
  = 750 B → 63 glyphs ≈ **47 KB** (the node scales ×4: same on-glass size, blocky). The 400 px full-alphabet
  pack is ~18× today's 42 KB pack — say so in the GUI, or keep the floor font to the glyphs actually used.
- `MAP1` must keep **at least one row**: `STORE_IsReady()` requires `s_mapCount` (`store.c:1053`) and the node
  prints `content: none` with 0 rows (`main.c:352`). "No predefined map" = one dummy row, or a firmware change
  to accept `mapCount == 0`.

## 5. Fixes that ride along

| item | where | fix |
|---|---|---|
| node menu's CREP MAP page uses `% 3` for the design (display `des % 3`, change `(des + 1) % 3`) → design 3 (LAND V) shows as `d0` and a keypress turns it into 1 | `menu.c:114`, `:206` | `% 4` |
| `STORE_MapSet()` cannot append a row | `store.c:1080` | `STORE_MapPut()` (§2) |

## 6. Allocation, compatibility, tests

- `OP_MAP 0x12` is free (0x01..0x11 used); `APP_VERSION_MINOR 7`, IDENT `d3 = 0x07`, doctor `04 07`.
- An old host never sends 0x12 → unchanged. A V4.6 node answers `NAK 1` only if it holds a session.
- Tests (`proto_v47_test.c`, QEMU): session gate (no session / wrong id / wrong rate → silent or NAK), 1-frame
  (≤4) and 2-frame (5..8) rows, append vs update, table full, codes 50/52 refused, `s_mapSavePending` set,
  `OP_APPLY` still clears the SID and returns to the field rate, the V4.6 SID suite unchanged.
- Host tests: frame packing for 1/4/5/8-char labels; a decoded `OP_READ` kind-3 answer.

## 7. Not in this milestone

- writing the other node-menu settings over CAN (INPUT / ROTATE / BEEP): `APPLY_MODE` and `APPLY_SETTINGS`
  already cover DESIGN and the reload; the rest would be another `APPLY` argument (separate decision).
- removing rows / re-ordering the map (a row is updated or appended).
- changing the design a row paints at runtime (still `MAP_Design()`: the DESIGN menu wins, the row is the
  fallback).

## 8. Bench acceptance

1. 3 nodes at 100 kbit/s: `/panel` → *send to node* sets `code 1 = GF` on node A only (SID) → node A's glass
   shows `GF` within one repaint (~0.1 s), nodes B/C unchanged.
2. power-cycle node A → still `GF` (MAP1 rewritten), `OP_READ` kind 3 returns the row.
3. node B: `OP_APPLY(APPLY_FLOOR, 11, ses)` → NODE FLOOR page shows 11, `CFG_Save`, node back at 100 kbit/s.
4. a code with no row still prints the number (fallback `map.c:34-37`).

## 9. Answers in one line each

- **SID → set floor:** possible **today**, firmware already accepts `OP_TARGET_SID` + `OP_APPLY(APPLY_FLOOR)`;
  only the host tool/GUI route is missing.
- **SID → write the CREP map:** possible with one new opcode (`OP_MAP 0x12`) + `STORE_MapPut()` + a deferred
  `STORE_MapSave()`; the label is read at paint time, so the glass follows on the next repaint.
- **0-9 / A-Z / a-z / `-` in the font:** possible (63 glyphs < `FONT_CODES_MAX 128`), but it is a
  **designer** change and it costs upload size (≈ 47 KB at a 100 px cell, ≈ 756 KB at 400 px).

## 10. V4.7 GUI: what was actually built (2026-12-27)

**`OP_MAP 0x12` is NOT needed for the map upload.** The CREP map is the pack's `STORE_MAP` (kind 3) object
(`"MAP1" + count + {crep, design, len, text[len]}`), so the existing atomic `BEGIN/DATA/END` path carries
it. `STORE_End` → `store_refresh()` → `map_load()` re-reads the table, `s_reloadPending` repaints the scene
at the next idle loop (`main.c:620-626`). One object, one broadcast DATA stream, no firmware change.

| piece | file | what |
|---|---|---|
| map-only pack | `Lcd_node_gui/index.html` `packOfObjects()` + `uploadMapOnly()` | builds a **PK02 with one object, kind 3, MAP1** from the map table and hands it to the V4.6 batch (no designs / fonts / pictures sent) |
| "upload CREP map to nodes" button | "CREP to floor design" card (`#mapup`) | calls `window.v46UploadPack(pack, label)` (defined by the V4.6 script) → `/v46/batch` with the ticked nodes; unticked nodes travel as `others` (SID cleared) |
| per-row design select removed | `buildMap()` | the row's design byte is only a `MAP_Design()` fallback; the DESIGN setting of the node wins. One map for all four designs (`fmt = 0`) |
| object list + selection | `#v46objs`, `packObjects()`, `v46RenderObjs()`, `v46PackFrom()` | after "build the pack from this design" the operator sees every object (FNT2/LYT2/MAP1/SET1/ARR1/BGD1) with a tick box |
| three upload buttons | `#v46start` / `#v46bg` / `#v46sel` | same `/v46/batch` call with a filtered pack: all-but-BGD1 (graphic pack), BGD1 only (backgrounds), or the ticked objects |
| set floor via SID | `tools/lcd-can-v46-floor.js` + `GET /v46/floor?uid=&floor=` (`tools/lcd-v36-upload-server.ps1`) | 100 kbit/s: SID_LO/SID_HI/SID_SET → SID_ACK → **broadcast** wake `'P'` (tag 0: every node leaves 100 kbit/s, else the others error-flag the 500 kbit/s frames) → 500 kbit/s → `TARGET_SID` (SES 3 → gen +1/+2/+4) → `OP_APPLY(APPLY_FLOOR, n, ses)` → ACK; the node saves, drops its SID and returns to 100 kbit/s; the tool then waits out `PROG_IDLE_MS` (32 s) for the other woken nodes and proves the clean bus with a PING at 100 kbit/s (≈ 45 s per node) |
| "set floor" button | per-node row (`data-setfloor`) | calls `/v46/floor` for that UID (the legacy broadcast `APPLY` the CAN doctor sends has no session and a V4.6 node answers `NAK_BAD_SESSION` over CAN) |

Verification done: both `<script>` blocks pass `node --check`; the 8092 server parses clean; a page-style
MAP1-only PK02 (29 B, 1 object) goes through `tools/v46-batch-plan.js` and `lcd-can-v46-upload.js --dry`
(1 node, 1 `other`, 1 object); `/v46/floor` validates `uid` (24 hex) and `floor` (0..63); 12 host test suites
pass (v46-batch 75, v46-core 27, v46-journal 17, v46-others 12, v44-core 56, v44-attempt 44, uid-core 54+16,
ident 59, dataack 27, store 104+69).

**Not bench-verified yet:** at the time of the change the dongle on 192.168.1.52 did not answer TCP 8090
(`/identify?kbps=100` → "FOUND 0 node(s) … the dongle never answered"), so neither the MAP1-only batch nor
`/v46/floor` has run against a node. First bench step: power-cycle the dongle, `/identify` must list the
nodes again, then `upload CREP map to nodes` on one node (change one label) and one `set floor` with the
floor the node already has.
