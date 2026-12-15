# LCD node identity & provisioning over CAN — milestone (proposal)

Status: **proposal, nothing implemented**. Applies to firmware **V2.46+** and the GUI at `/candoctor` +
`/lcdui`. Scope: identify every node on the dedicated programming bus by its **factory UID**, provision floor
and name from the GUI, upload the graphics pack **per UID**, drive each node's **menu over CAN**, and diagnose
each node from one screen.

## 0. The two facts this design rests on

| fact | consequence |
|---|---|
| The STM32F103 **unique device ID** (`0x1FFFF7E8`, 96 bits) is **read-only ROM** — wafer X/Y, lot, serial | the UID identifies a board **for ever**, but nothing (name, floor) can be *stored* in it |
| The **config page** `0x0800FC00` (1 KB, `config.c CFG_BASE`) already holds floor/orientation/scene and survives pack uploads | that is where the *name* and the *floor* live, keyed by the UID |

So: **UID = who you are** (never written). **Config record = what we called you** (`name`) and **where you
are** (`floor`). The floor stays the runtime address (`0x040+floor` calls, `0x7E0` doctor answer), so nothing in
the existing bus contract changes.

## 1. The identity record (config page)

```
record 'LID1'  (one, next to the settings and scene records; CRC over the whole record)
    magic   4   'LID1'
    uid     12  the 96-bit UID, copied from 0x1FFFF7E8 at first boot (so a reader never has to trust it)
    name    12  operator text, e.g. "CAB-H-L3"   (0xFF = unset)
    floor    1  mirror of the settings record (0 = not provisioned)
    crc32    4
```

Boot prints one line: `id: name=CAB-H-L3 uid=1A2B3C4D floor=3` — the bench answer to "which board is this?"
without any tool.

## 2. Protocol additions

All on the addresses the doctor already owns (`0x7E0`, request and answer on the same id, V2.43) and on the
upload channel (`0x2A0` command / `0x2A1` answer). Nothing in the iCan range is touched, so the controller
ignores it.

| id | dir | payload | meaning |
|---|---|---|---|
| `0x7E0` | host → node | `d0=0, d2 bit0=1, d3=floor` | existing "who is alive" (floor 0 = all) |
| `0x7E0` | node → host | `d0='N', d1..d7` | existing answer (floor, version, flags, uptime, TEC, REC) |
| `0x7E0` | host → node | `d0='I', d1=0` | **identity request** (every node answers) |
| `0x7E0` | node → host | `d0='I', d1=part, d2..d7` | identity answer, 2 parts: uid[0..5] then uid[6..11]+floor+name |
| `0x7E0` | host → node | `d0='M', d1=1` | arm **identify-by-button** |
| `0x7E0` | node → host | `d0='H', d1..d4=uid` | "I am here" — sent when the panel button is pressed while armed |
| `0x2A0` | host → node | `d0=0x06, d1=floor, d2..d5=uid tag` | **SET ADDRESS** (only the matching node accepts) |
| `0x2A0` | host → node | `d0=0x07/0x08, uid tag + name` | **SET NAME** (two frames, 12 chars) |
| `0x2A0` | host → node | `d0=0x09, d1=key` | **virtual key** (1 K1 short, 2 K1 long, 3/4 K2) |
| `0x2A0` | host → node | `d0=0x0A` | **menu state request** → page/row/value in the answer |
| `0x2A1` | node → host | `d0=0x8n, …` | answers, **slotted by floor** (`floor × 40 ms`) so N nodes never collide |

`uid tag` = low 32 bits of the UID — enough to separate the boards on one bench; the full UID is in the identity
answer. The slot mechanism is the same one the broadcast upload needs (§5).

## 3. Operator workflow (exactly the process you described)

1. **Connect**: dongle on the dedicated programming bus, nodes powered, pack optional.
2. **Identify**: `/candoctor` → *identify all* → one broadcast. Every node answers with **full UID, floor
   (0 = blank), name, version, status** → one row per board, sorted by UID. Blank boards appear from the moment
   they are powered, with no floor and no pack.
3. **Pick the board by touching it**: arm *identify by button*, then the operator **presses the button on one
   node**; that node reports "I am here" with its UID and the GUI **highlights that row**.
4. **Provision**: type floor (1…N) and a name → the GUI sends **SET ADDRESS** + **SET NAME** targeted at that UID
   → the node acks with its new floor, repaints, and the row goes from `floor 0` to `floor 3 / "CAB-H-L3"`.
   Repeat for the other boards: no unplugging, no menu, no pack needed.
5. **Upload**: one row (targeted by UID) or *all* (§5), with a verdict per board (committed / NAK / silent).
6. **Menu, remotely**: *open menu* on a row → virtual keys + the node's menu state mirrored in the GUI, so floor,
   rate and orientation can be changed as if standing at the panel.
7. **Diagnose**: per row — version, flags (ready/pictures/OOS/can≠rate), TEC/REC, uptime, NAND id, store state,
   pack inventory, last call + lamp echo, bus rate, and a "why is this node silent" verdict.

## 4. Menu over CAN — the two prerequisites

1. **The menu must render without a pack.** Today `menu.c` draws every string through font slot 0 and returns
   silently when it is invalid, so a virgin board shows a black menu. A built-in 8×8 glyph fallback (~700 B
   flash) fixes that, and it is also what makes the K1 floor entry possible at all before any pack exists.
2. **A menu-state read-back.** `MENU_Run()` is a blocking loop; expose `MENU_State(page,row,value)` and service
   the virtual-key/state commands from `PROTO_PollCan()` — which that loop already calls — so navigation and the
   mirrored screen work while the menu is open.

**Safety:** virtual keys and SET ADDRESS are honoured **only** when a "programming mode" config bit is set (set by
the GUI over the dedicated bus, cleared on leaving). A remote key press must never be able to change a setting on
a node that is in service on a lift.

## 5. Pack upload, per UID

- `OP_BEGIN` gains `d7` = **target**: `0xFF` = every node, else the `uid tag` (or the floor once provisioned).
- **Broadcast transfer** (`d1 = 0xB5` in `OP_BEGIN`): nodes **do not ack the 6-byte DATA frames** (the data is
  identical for everybody); they ack BEGIN and END, **END in slots of `floor × 40 ms`**. One pass fills five
  boards instead of five passes, and the host still gets one verdict per UID.
- Retry is per UID: `OP_BEGIN target=<uid>` re-sends only the board that missed.
- A **blank (floor 0) board must not join a broadcast** — it cannot be slotted and cannot be named in the result;
  provision first (§3.4).

## 6. Phases

| # | deliverable | touches | risk |
|---|---|---|---|
| P1 | identity record + boot line; UID in the `0x7E0` answer (`d0='I'`) | `config.c`, `proto.c`, `main.c` | low |
| P2 | `SET ADDRESS` / `SET NAME` by uid tag + slotted answers | `proto.c`, `config.c` | low |
| P3 | identify-by-button (arm + "I am here") | `uio.c`, `proto.c` | low |
| P4 | font fallback + menu state read-back + virtual keys (guarded) | `font.c`, `menu.c`, `proto.c` | medium |
| P5 | targeted / broadcast upload with slotted END acks | `proto.c`, `store.c`, `lcd-upload.js` | medium |
| P6 | GUI: identity table (uid/name/floor/status), provisioning, per-UID upload, menu window, diagnostics | `Lcd_node_gui`, `icangui-web.ps1` | medium |

## 7. Acceptance criteria

1. Five blank boards on the bus → *identify all* lists **5 distinct UIDs**, each `floor 0`, no pack.
2. Pressing the button on a board highlights **exactly that row** (its UID matches the one on its console line).
3. Assigning floor 3 + name `CAB-H-L3` makes the board answer `floor 3`, and it keeps it across a power cycle and
   across a pack upload.
4. A pack sent to one UID commits on that board only; a broadcast commits on all addressed boards, one verdict
   per UID, no NAK storm.
5. With no pack, *open menu* on `/candoctor` shows the same page the panel shows and can change the floor.
6. Diagnostics show TEC/REC/uptime/NAND/store/pack inventory per UID and name the reason when a board is silent.
7. No new traffic in the iCan address range; a node not in programming mode refuses virtual keys and SET ADDRESS.

## 8. Open items / risks

- **The dongle's `P` command is the link diagnostic nobody used** (our own firmware, `firmware/can_dongle`,
  `slcan.c`): `P<state><TEC><REC><arb_lost><bus_err><tx_failed 4><rx_missed 4><rx_overrun 4>`, state
  0 = running, 1 = bus-off, 2 = recovering, 3 = stopped. Measured 2026-11-24 at **both** 100 and 500 kbit/s
  with the node booted and pinned: `P 0 80 00 00 29 BC …` → **TEC 0x80 = 128 (error passive)**, `tx_failed`
  climbing, `REC 0`, `rx_missed 0`. A flood of 440 valid `0x7E0` requests produced **297 BEL** (SLCAN = the
  transmit was rejected) and **0 answers**. So the dongle drives the pair and nothing acknowledges it, while
  the node's own doctor answer reports **REC ≈ 115–121** — it hears a bus it cannot decode.
- **Read a BEL as a fact, not noise**: `out_bel()` is emitted for a malformed frame *and* for a rejected
  transmit. A hand-written SLCAN literal that is one hex digit short produced 6 BELs and was believed for
  hours: `t<id3><dlc1><data 2*dlc>` must be **21 characters** for an 8-byte frame. Build these strings from
  parts and assert the length (the canlab PING had exactly this bug).
- **The 100 kbit/s path is the known-good one**: the same pair moved 5.4 KB/s and committed an object with
  REC 0. Before trusting 500 kbit/s, the pair must show `TEC 0 / REC 0 / tx_failed 0` after a burst; anything
  else is termination (the dongle carries **no** 120 ohm resistor), lead length/stubs, or a transceiver.
- **One bus, one rate, one owner**: four modules used to open the dongle's single SLCAN channel with three
  different defaults (server `S3` hard-coded, doctor 100, uploader 100, link tool 500). The rate is now one
  fact in `tools/out/can-kbps.txt`, written by `/api/canrate` and read by every tool; the server closes its
  socket and sets `CanBusyUntil` when a doctor window or an upload takes the channel.
- **Budget**: V2.49 is at 68 % of the 64 KB flash. The font fallback plus the identity ops need ~1.5–2 KB; the
  identity record must fit beside the settings/scene records in the 1 KB config page (check the layout first).
- **Ack collisions** were the reason five nodes could not be served at once; the slotted answer is the fix and
  must be proven with five real boards.
- **Remote menu safety** is a hard requirement, not a nicety (config bit + dedicated bus only).
- The **500 kbit/s vs 100 kbit/s** decision per board is one-way: a 500 kbit/s node is deaf on the iCan bus. The
  recommended end state is a **100 kbit/s dedicated pair** for programming, keeping the nodes on the field build.
