# The node menu — what the vendor does, and what ours must do

The board has **two buttons** (`K1`, `K2` — the two 6×6 tack switches on the PCB) and no other
input. Everything an installer needs to set is therefore a **two-key menu on the panel**, exactly
like the vendor's. This file describes the vendor behaviour verbatim (so nothing is lost) and the
extended menu for the new firmware.

---

## 1. Vendor behaviour [verified: `main.c`, `config.c`]

Entered from the main loop: **K1 pressed** → `ican_floor = 0` → `ShowSetting()`.

`ShowSetting()` is a **4-step wizard**, drawn twice (once per orientation, `menu_items[2][4]`):

| step | caption | values | shown as |
|---|---|---|---|
| 0 | `Floor Number` | 0…63 (`floor_base`) | `%2u`, then `ican_floor = 0x40 + floor_base` |
| 1 | `Orientation` | `PORTRAIT` / `LANDSCAPE` / `PORTRATE*` / `LANDSCAPE*` | applied live (`LCD_Orientation`), screen repainted |
| 2 | **`Protocol`** | **`AUTO` / `CREP1` / `CREP2` / `CAN`** | the input source |
| 3 | `Beep On Arrival` | `OFF` / `T 1` / `T 2` / `T 3` | 0…3 |

Keys and rules:

* **K1 = next step** (`step++`); after step 3 it leaves the menu.
* **K2 = change the value** of the current step (`(v+1) % 4`, or `% 64` for the floor).
* The row being edited is drawn in **red** (`color_sel`), the others in light grey (`color_val`).
* **12 s with no key → the wizard aborts** (`return 1`) and the board shows the demo screen instead.
* Leaving normally returns `(nothing changed)`; if **anything changed → `CONFIG_Save()`** into the
  config page, otherwise `CONFIG_Load()` (re-reads flash, so an aborted edit is discarded) and then
  **`ShowDemo()`**.

`ShowDemo()`: cycles the floor 0…63 with **K2**, changes the arrow every 5 s, **sends that floor on
CAN** (`ICAN_SendFloor`), and overlays the code in hex in a yellow box plus a `DEMO` tag.
**K1 or 60 s idle → back to operation.**

### Input protocol semantics [verified: main loop]

| `protocol` | meaning |
|---|---|
| 0 | **AUTO** — first source that speaks wins: CAN sets it to 3, the CREP wire sets 1 or 2 |
| 1 | **CREP1** (first wire format, `crep.c` `CREP1_Loop`) |
| 2 | **CREP2** (second wire format, `CREP2_Loop`) |
| 3 | **CAN** (`0x010` D1 + D4 arrows) |

A forced value (`1..3`) ignores the other sources; on AUTO, whichever arrives first latches.

### No-signal behaviour [verified]

`NOSIGNAL_TIMEOUT = 10 000 ms`: if nothing arrives for 10 s the display starts **blinking `--`**
(`NOSIGNAL_FLOOR = 0x34` with arrow bits, alternating with `0x3F` = blank) at a 100 ms cycle. That is
the "no controller" indication an installer recognises.

---

## 2. Our menu — same keys, same spirit, plus the CREP map

The important addition: **the input is the CREP code and the mapping lives in the node**, so the
menu must be able to show and edit *that*, not just the floor address.

| page | caption | K2 changes | why |
|---|---|---|---|
| 1 | `Node floor` | 0…63 | the node's own address (button id `0x40+n`, LED bit) — as before |
| 2 | `Input` | `AUTO` / `CREP1` / `CREP2` / `CAN` | as before |
| 3 | **`Rotate`** | `0 DEG` / `180 DEG` | V2.19: the **design** decides the geometry (0/2 landscape 854×480, 1/3 portrait 480×854), so the only orientation left to set by hand is the 180° flip of an upside-down mount. It takes effect immediately; abandoning the menu (12 s) puts it back |
| 4 | `Beep` | `OFF` / `T1` / `T2` / `T3` | as before |
| 5 | **`CREP map`** | walks the map rows (K1 = next row) / K2 = change **which design** that row uses (0/1/2) | the installer decides what a code looks like |
| 6 | **`Live code`** | K2 = "assign this row to the code arriving now" | walk the lift, stop at a floor, press K2 → the row you were on is bound to that CREP code |
| 7 | `Info` | — | firmware version, font cell sizes, map rows, active design, last error. Read-only |

Page 6 is the one that makes commissioning practical: instead of guessing which CREP code a floor
sends, you stand there, watch `in: 0x25` appear and press K2 to bind it to the row showing that
floor's text.

Rules kept from the vendor firmware (deliberately, so installers are not re-trained):

* K1 = next page, K2 = change value, selected row in red;
* **V2.20: K1 short wraps** (last page → first page) and **K1 long leaves the menu** — the same long press
  that opens it. Before this the last page dropped out of the loop and left the menu screen on the glass,
  because the repaint waited for a quiet bus that never is quiet on a live line;
* **12 s of no key → abandon** and return to operation without saving;
* changed → save to the config page; unchanged → discard;
* after the menu the design is repainted **fully** (`LAYOUT_Invalidate()` + a synchronous render), so the
  panel never keeps a mix of menu text and design;
* after the menu: `ShowDemo()` (K2 walks the floors, K1 or 60 s exits) — useful to check a panel
  before the controller is connected;
* no signal for 10 s → blinking `--`.

Rules that change because the map now lives in the node:

* page 5/6 edit the **map** (which is uploaded by the designer); they do not upload fonts. Saving the
  map from the menu writes the *active* slot's map area only, so a later `MAP1` upload still wins;
* `Info` shows what was last uploaded (`FNT1` slot sizes, `MAP1` row count, `SET1` active design), so
  a mismatch between the design tool and the node is visible without a laptop.

## 3. Where it lives in the code

| file | contents |
|---|---|
| `app/menu.c` | the page table, the two-key state machine, 12 s timeout, save/discard, demo mode |
| `app/menu.h` | `MenuItem` (caption, value getter/setter, formatter) and the page list |
| vendor `keypad.c` | **not** reused: that belongs to the CAN-IO board (4×4 matrix + LCD), the display node has exactly two keys driven by the `key1/2_pressed` flags in `uio.c`/`TIM4` |
