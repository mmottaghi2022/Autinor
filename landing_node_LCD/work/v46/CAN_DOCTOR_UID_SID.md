# CAN doctor — nodes by UID, short id (SID) over the field bus (2026-12-26)

Bench: 100 kbit/s iCan bus, WiFi dongle 192.168.1.52:8090 (SLCAN `S3`), **four nodes** — three V4.6
(`39FF6B063139583344501243`, `50FF6C067587545010401867`, `56FF70067586534959411167`, all `floor_base = 0`)
and one **V2.44** (`floor 1`).

## 1. What was wrong

The doctor keyed its table by **floor** ("nodes alive (0x7E0 answer, one per floor)"). The `0x4E` answer is
`['N', floor, ver., ver., flags, uptime/5, TEC, REC]` — **no UID** — so the three V4.6 nodes (all floor 0)
collapsed into one row, and their `0x4E` answers collide on the wire anyway (same id, different uptime →
lowest data wins arbitration, the others lose and do not retransmit: `NART`).

The only identity frame is the `'I'` discovery (`0x81` uid[0..5], `0x82` uid[6..9]+floor+flags, `0x83`
uid[6..11], sent 3 ms apart by each node). This is what the operator meant by "three packets with an
uncertain id": measured on this bus, **the dongle delivers all nine frames of three nodes inside ~17 ms**
(`11:09:48.003 … .020`), so a host that clusters by time (~20 ms) can pair uid[0..5] of one node with
uid[6..11] of another — `lcd-can-identify.js` reported 4 nodes where there are 3 (`NODE
56FF7006758653495941`, a 20-hex phantom of 56FF7006…11167).

## 2. What does NOT work on 100 kbit/s (measured 11:07, /api/agent/can)

| probe | result |
|---|---|
| broadcast `OP_PING` (`0x2A0 01 00 00 00 00 00 00 00`) | **2 answers only**: one V4.6 (`02 00 01 06 03 07 04 00`) and the V2.44 (`02 00 01 2C 03 1F 04 00`). The three V4.6 nodes answer with identical bytes → the bus shows **one** frame. |
| targeted `OP_PING` (tag = uid[0..3] LE in d1..d4) | works per node (only the matching V4.6 node answers, node checks `tgt != UID_Tag()`), **but the answer carries no UID/SID** (status 2 IDENT = model, minor, fonts, masks, mapcount, mode). The V2.44 ignores the tag and answers every PING. |
| `OP_BATCH` (`0x2A0 11 01 01 34 12 00 00 00`) | V4.6 nodes **ignore** it at 100 kbit/s (`proto.c:1768`: `if (!s_srcCan \|\| !s_rtSidValid \|\| ICAN_Rate() != 500) return;`); the V2.44 answers `NAK 1` (bad opcode). So the SID cannot be read with PING or OP_BATCH at the field rate. |

## 3. What DOES work at 100 kbit/s: the `'S'` channel gives the short id **and** proves the UID

`11:07:59 – 11:08:01`, one `'S'` trio per node at 100 kbit/s:

    -> 0x7E0 53 01 39FF6B063139      (SID_LO  uid[0..5])
    -> 0x7E0 53 02 583344501243      (SID_HI  uid[6..11])
    -> 0x7E0 53 03 0100000000        (SID_SET sid 1)
    <- 0x7E0 53 83 0100 39FF6B06    SID_ACK: sid 1 + uid[0..3]  → verified
    ... SID 2 for 56FF70067586534959411167, SID 3 for 50FF6C067587545010401867 (both ACKed)

A node accepts `SID_SET` **only when all twelve UID bytes are its own** and echoes uid[0..3] in the ack
(`proto.c` `sid_request()`), so a SID_ACK with the expected tag can only come from a node that really owns
that 24-hex UID. That is the content-based check the time cluster cannot give. (SID is RAM only — cleared by
boot, OP_APPLY, session expiry — and harmless on the field bus: it only re-times the node's upload answers.)

## 4. What was changed

`tools/lcd-can-doctor.js` (watch mode, `--watch N`):
* one `'I'` discovery round per second next to the 700 ms `0x4E` alive broadcast;
* candidates are paired by **order** (0x81 → 0x82 → 0x83) with the uid[6..9] check between 0x82 and 0x83;
  a 20-hex candidate that is the prefix of a known 24-hex one is not a second node;
* every 24-hex candidate gets a SID (`--no-sid` disables), sorted by UID so numbers are stable;
* **phantoms are dropped**: a candidate without SID_ACK whose uid[0..5] and uid[6..11] each belong to a
  *verified* node is a mis-pair → removed, and the SIDs are renumbered 1..N;
* `0x4E` data (ver, TEC, REC, uptime) is attached only where it is unambiguous (one node and one answer for
  that floor); a node that answers no discovery at all (V2.44) still gets its own row with `uid: ''`;
* JSON `nodes[]`: `{ uid, uid10, sid, sidOk, verified, floor, flags, ver, up, tec, rec, at }`, plus
  `alive[]`, `sidTried`, `sidOk`, `phantoms`.

`Lcd_node_gui/can-doctor.html`:
* table columns **uid | SID | floor | firmware | content | TEC | REC | uptime | seen at | menu**;
* rows are keyed by **UID** (`nodesNow[uid]`), floor only as the key for a row without a UID;
* the node menu popup shows uid / SID / floor / firmware and still writes `APPLY_FLOOR`;
* FIND (`/api/canlab/alive`, floor-only) does not duplicate a floor that a UID row already covers.

## 5. Live result (11:12 – 11:13, `/panel/lcd/watch?secs=6..10&kbps=100`)

    39FF6B063139583344501243   sid 1  verified  floor 0  flags 1
    50FF6C067587545010401867   sid 2  verified  floor 0  flags 1
    56FF70067586534959411167   sid 3  verified  floor 0  flags 1
    (no UID)                   -      -         floor 1  v2.44  flags 7 (ready+pictures+OOS)

10 s window: `phantoms=2 sidTried=3 sidOk=3` → the two mis-paired candidates were dropped and the three
real nodes kept SID 1..3.  The 0x4E answers on this bus also show the V4.6 nodes with `flags 5`
(ready+OOS) — they did take the controller's code 50 — and a climbing TEC (collisions on `0x4E`).

Not changed: `D:\Projects\Autinor\tools\icangui-web.ps1` (`/panel/lcd/watch` forwards the tool's JSON as it
is, so the new fields reach the page without touching it).

## 6. Follow-ups the same day

* **FIND nodes** (`can-doctor.html` `findNodes()`) used `/api/canlab/alive`, which only broadcasts the `0x4E`
  alive request — its answer carries FLOOR, never a UID, so FIND could not name a node (pressing it with four
  nodes gave two rows "(no UID)").  It now runs a 4 s identity scan through `/panel/lcd/watch?secs=4` (the
  same discovery + SID path) and merges the UID rows.  Button label: "FIND nodes (UID + SID)".
* **firmware column** for the V4.6 nodes: the `0x4E` answer cannot be attributed at floor 0 (three nodes
  collide), so a verified node is asked with a targeted `OP_PING` (tag = uid[0..3]) and the IDENT minor is
  shown (`4.6`).  The V2.44 node ignores the tag and answers every PING with minor 44 — only a minor < 40 is
  taken as the targeted node's own answer.
* `assignSid()` retries once (a node busy with a collided `0x4E` answer can miss the SET); 300 ms per try.
* Measured again after these: `secs=4` → 3 verified nodes SID 1..3, `ver 4.6`, 1 phantom dropped, the V2.44
  row without UID (`ver 2.44`, floor 1).
* **Pre-existing off-by-one fixed in passing**: `v46-batch.js` read the IDENT minor from `bytes[1]` (the
  detail byte) while the firmware's `send_frame(2, 0, ident)` puts it at `d3` (`d2` = model) — `uid-core.js`
  already read `b[3]`.  The test model `v46-batch.test.js` emitted the same wrong layout; both were
  corrected and `v46-batch` still passes 75.  Effect before the fix: the `sidprobe` failure text always said
  "IDENT minor 0 ... older than V4.6: no SID channel" instead of naming minor 4/5/6.

