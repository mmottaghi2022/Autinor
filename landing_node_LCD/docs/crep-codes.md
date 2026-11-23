# CREP codes — decimal / hex, and where the mapping really lives

Written 2026-11-21 because "the CREP table file" keeps being looked for. **There is no vendor label table in
this project** — `docs/lcd-node-protocol.md` §4.5 says it outright: *"whatever the controller sends as a CREP
code, the node looks it up in the pack's MAP1"*. So the code→text mapping is data **you** own, in the designer,
not a table in the firmware.

## 1. What a code is

* arrived as a **count of short pulse pairs** on PA0 (`firmware/app/crep.c`): a 50–200 ms framing pair starts a
  frame, then N short pairs (3–20 ms) count the steps — `s_code = N`, and `CREP_NewCode()` returns `N + 1`
  (0 means "nothing new"), so codes run **1 … 60** on the wire, `state ≥ 60` is rejected;
* over CAN it is the payload of the lift's status frame (`proto.c`), 6 bits → **0 … 63**;
* the controller side parameter is `NIVEAUX_CREP`, iCan address **0x00100 = 256**, 8 bits, range 0…80
  (`tools/out/ican-fw-nametable.csv`, `tools/out/ican-menu.md`).

| decimal | hex | binary (6 bits) | meaning on this node |
|---:|---|---|---|
| 0 | `0x00` | `000000` | never sent (means "nothing new" internally) |
| 1…49 | `0x01`…`0x31` | — | an ordinary floor; text = MAP1 row for that code |
| **50** | `0x32` | `110010` | **out of service** → paints `ET_OOS` (type 10) |
| 51 | `0x33` | `110011` | ordinary floor (unmapped → shows the code itself) |
| **52** | `0x34` | `110100` | **out of service – F** → paints `ET_OOSF` (type 11) |
| **52 + (3<<6) = 244 → wire 52** | — | arrows = 3 | vendor `NOSIGNAL_FLOOR`; same box as 50/52 (`g_scene.oos = 2`) |
| 53…63 | `0x35`…`0x3F` | — | ordinary floor, text from MAP1 |

The 50/52 rule is from `docs/lcd-node-v2.8-milestone.md` and `v2.9`: 50 → `ET_OOS`, 52 → `ET_OOSF`,
52 with both arrows (the vendor's `NOSIGNAL_FLOOR`) → the same no-signal state.

## 2. Where the code→text mapping lives

| what | where |
|---|---|
| the labels you type | designer **CREP map** panel → `MAP` in `Lcd_node_gui/index.html` (`{ crep: 37, label: 'GF' }`, `1`, `2`, `3` …) |
| on the node | the pack's **MAP1** object: `"MAP1"`, row count, then per row `u8 crep`, `u8 design`, `u8 len`, text |
| lookup | `firmware/app/map.c` → `MAP_FloorText()` / `MAP_Design()`; an unmapped code draws **the code itself** |
| the designer's own view | `tools/out/mapui.txt`, the iCan parameter tables `tools/out/ican-fw-nametable.csv` / `ican-menu.md` |

If a code arrives that has no MAP row, the panel shows the number (e.g. `50`, `5`) — that is the documented
fallback, not an error.

## 3. Files that exist for CREP (for the next search)

```
firmware/app/crep.c, crep.h                     the decoder (TIM2 capture on PA0)
firmware/app/map.c                              MAP1 lookup: code -> label, code -> design
Lcd_node_gui/index.html                         the CREP map editor (MAP) and the pack's MAP1 writer
docs/lcd-node-protocol.md §4.5                  what a CREP code switches, and what it does not
docs/lcd-node-v2.8-milestone.md, v2.9           the 50 / 52 / NOSIGNAL rule
5inch display ips/…/crep.c                      the vendor's original decoder, for reference
MNUAL PDF/CREP DECODDER/P324…, P327…            the vendor decoder manuals (PDF only)
tools/out/ican-fw-nametable.csv, ican-menu.md   iCan parameters incl. NIVEAUX_CREP @ 0x00100
tools/out/crep-check.ps1                        a bench check of the panel's own CREP panel
```

There is **no** `crep-table.csv` / `crep-codes.md` anywhere else in the tree — this file is now that table.
