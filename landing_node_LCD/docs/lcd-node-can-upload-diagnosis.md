# CAN: canlab / candoctor / uploader / firmware — comparative diagnosis

Measured 2026-11-24 on the bench pair (WiFi dongle `192.168.1.52:8090`, node on the `PROGRAM` lead at COM5).
Read this before touching any of the four pieces: it lists what each one sends, what it waits for, and **every
place where the four disagree** — the disagreements were the bugs.

## 1. The four paths, side by side

| | canlab (`/canlab`) | candoctor (`/candoctor`) | uploader (`tools/lcd-upload.js`) | firmware (`proto.c`) |
|---|---|---|---|---|
| who owns the dongle | the **server's** socket (`Open-CanLink`) | the server, handed to `lcd-can-doctor.js` for the window | the tool, alone (server stopped, `CanBusyUntil`) | — |
| rate it opens with | `$script:CanKbps` | `--kbps` else `tools/out/can-kbps.txt` | `--kbps` else the same file | build-time: `CAN_RATE_KBPS`, else 100 |
| PING | `0x2A0` d0=0x01, DLC 8 | *does not PING* | `0x2A0` d0=0x01, DLC 8 | `OP_PING` → IDENT on `0x2A1` |
| "who is alive" | `0x7E0` d0=0, d2 bit0=1, d3=floor | same, every 700 ms | not used | `0x7E0` branch → answer on `0x7E0` |
| waits for | any `0x2A1` (1.8 s) | any `0x7E0` starting `'N'` | **any `0x2A1`** (2 × 3 s) | — |
| ack format parsed | `t2A1` + dlc + data | `0x7E0` + 16 hex | `t2A1` + dlc + status + detail | `send_frame(status, detail, 8 bytes)` |

Both host tools send the same 21-character line shape — `t<id3><dlc1><data 2*dlc>` — and that shape was itself a
bug source (B2).

## 2. The two PING answer forms (the confusion to kill)

`OP_PING` has **two answers**, and both mean "a node is here":

| node state | answer on `0x2A1` | how the host must treat it |
|---|---|---|
| has a pack (fonts/layouts/floor) | status **2** = IDENT: D2 model, D3 version byte, D4 slots, D5 objects, D6 maps, D7 mode | read the graphics/firmware inventory |
| **no pack yet** (blank board) | the identity/UID report (`docs/lcd-node-identity-milestone.md` §3, `d0='I'`) — a status that is **not** 2 | "the node is there, it has no content" — **never** "no answer" |
| neither | silence | the run must stop |

The uploader required `status === 2`, so a blank board was reported as *"node: no answer to PING"* and the pack
was never sent (B10). A board waiting for its first pack is the normal state on a fresh bench.

## 3. Bugs found, in the order they were found

| # | where | symptom it produced | fixed in |
|---|---|---|---|
| B1 | `lcd-upload.js` ack parser | `/^t2A1(..)(..)/` read the **DLC** as the status, so no PING looked like IDENT, no BEGIN was "acked" and every object ended `END -> no reply` | V2.48 (regex + dlc field) |
| B2 | `Lab-Ping` (server) + every probe script | PING literal one hex digit short → dongle answers **BEL** ("malformed") → page says *"PING failed"*, node never saw a frame | V2.49 (built from parts, length asserted) |
| B3 | `icangui-web.ps1` `Drain-Can` | opened the dongle at a hard-coded **`S3`** (100 kbit/s), so every polling route was deaf to a 500 kbit/s node while the doctor tool (which takes `--kbps`) saw it | V2.48 (`$script:CanKbps`) |
| B4 | four modules, three defaults | server `S3`, doctor 100, uploader 100, link tool 500 → whoever opened last set the rate | V2.49 (`tools/out/can-kbps.txt` is the only source) |
| B5 | `/api/canlab/alive` | no try/catch: an exception aborted the response, browser showed *"connection closed unexpectedly"* | V2.48 |
| B6 | `lcd-upload.js` NAK branch | `return` out of the socket handler: the run stopped silently and kept the dongle | V2.49 (bounded 3 attempts) |
| B7 | `lcd-upload.js` ack queue | a late END-ack was consumed as the next BEGIN-ack → NAK 7 ("transfer not open") half an object later | V2.49 (drain before BEGIN) |
| B8 | `proto.c` `OP_PING` | answered **after** a clock/panel/USB/store/NAND report **and a live NAND self-test**; on a busy board the IDENT never appeared and the main loop sat inside the handler (console went silent too) | **V2.50** (answer first; self-report moved to console `Q`) |
| B9 | `proto.c` `OP_PING` | `uint8_t ident[6]` passed to `send_frame()`, which copies 8 bytes → 2 bytes read past the array | **V2.50** (`ident[8]`, tail zeroed) |
| B10 | `lcd-upload.js` PING gate | required `status === 2`; a blank board's identity-only answer was read as "no answer" | **V2.50** ("any `0x2A1` = alive") |
| B11 | `proto.c` `OP_DATA` | acked **after** `STORE_Data()`, which programs a 2 KB NAND page inline (~80 ms of wire at 500 kbit/s) → 32-deep RX queue overflow → BEGIN lost → NAK 7 | V2.49 (ack first, 16-frame cadence) |

## 4. The measurement that separated B8 from "the wire is broken"

An unknown opcode on the **same id** the uploader uses, at the same rate:

```
tx 0x2A0 d0=0xEE  ->  rx t2A1 8 01 01 00 00 00 00 00 00     (NAK: bad opcode)
tx 0x2A0 d0=0xEE  ->  rx t2A1 8 01 01 00 00 00 00 00 00
tx 0x2A0 d0=0x01  ->  nothing          (PING)
tx 0x2A0 d0=0x01  ->  nothing
P after the burst ->  P 0 00 00 00 00 0000 0000 0000        (RUNNING, TEC 0, REC 0, tx_failed 0)
```

The pair, the rate and the dongle were **fine**: `0x2A0` reached `handle_frame()` and the node answered on
`0x2A1` within a millisecond. Only `OP_PING` failed — because of what it did before its answer. Every earlier
"the dongle is deaf / the node does not answer" reading was a consequence of B8, plus B1/B2/B10 on the host.

## 5. Acceptance tests, in this order

```powershell
# 1. link + rate, no GUI involved (exit 0 only if a node answers)
node tools\lcd-can-link.js --kbps 500

# 2. the dongle's own counters after a burst:
#    P <state><TEC><REC><arb><bus_err><tx_failed4><rx_missed4><rx_overrun4>
node tools\lcd-can-doctor.js --host 192.168.1.52 --kbps 500 --watch 6

# 3. the pack (one rate for everything)
node tools\lcd-upload.js "<pack>.bin" --host 192.168.1.52 --port 8090 --kbps=500

# 4. the node's own view
powershell -File tools\com-listen.ps1 -Port COM5 -Baud 921600 -Sec 10
#    expect: content: ok    pack: fonts 9/9  layouts 4/4
#    'Q' now prints the clock/panel/USB/store/NAND report that OP_PING used to print
```

Healthy bench: `lcd-can-link` prints `0x2A1` answers, the doctor lists one node with `ver 2.50`, the upload ends
`RESULT: n object(s) committed, 0 failed`.

## 6. Rules this bench earned

1. **Nothing that touches the NAND may sit between a received frame and its answer** (B8, B11). Diagnostics go
   on a console key (`Q`), never on the ACK path.
2. **One dongle, one rate, one owner.** The rate lives in `tools/out/can-kbps.txt`; the server closes its socket
   and sets `CanBusyUntil` while a doctor window or an upload owns the channel (B3, B4).
3. **Any `0x2A1` frame is an answer.** Two PING forms, both valid (B10).
4. **Build SLCAN lines from parts and assert 21 characters** for an 8-byte frame; a BEL is data, not noise (B2).
5. **A blank board is the normal first state**, not a fault: it answers with identity only and stays silent for
   calls (floor 0) by design.

## 7. Flashing: only ONE kind of file may be written at 0x08000000

`firmware/app/linker.ld` links the **application at `0x08002000`** (`FLASH (rx) : ORIGIN = 0x08002000`), the first
8 KB being the bootloader region. Therefore:

| file | size | first words | flashable at 0x08000000? |
|---|---|---|---|
| `lcdnode-full-v<ver>.bin/.hex` (merged, what `build.ps1` writes) | ~52 KB | SP `0x20005000`, PC `0x08000559` | **yes** — bootloader vectors at 0x08000000, app at 0x08002000 |
| `out/lcdnode.bin` + any copy of it (app only) | ~44 KB | SP `0x20005000`, PC `0x0800B331` | **no** — the PC lands mid-image, the app can never start, and the bootloader is overwritten |

Symptom of the wrong one: `stm32flash` says *"FLASH OK"* but *"THE APPLICATION IS SILENT"*, no console output and
no CAN answer even after a power cycle — a boot procedure cannot fix a misplaced image.

## 9. What actually made the complete pack work (V2.52)

Measured 2026-11-24, complete designer pack (`lcd-pack-134026.bin`, **2 703 052 B / 22 objects**, incl. two
1 229 770 B backgrounds), over the UART lead at 921600:

| firmware | transport | result | throughput |
|---|---|---|---|
| V2.51 | UART, AckMs 400 | stalled on object 2: `BEGIN not acked (try 1..6)` for a 107 769 B font | — |
| V2.51 | CAN 500 kbit/s | `14 committed, 4 failed` (31 849 B font never got through) | ~5 KB/s |
| **V2.52** | **UART 921600, AckMs 400, no reset** | **all 22 committed, `done … OK`** | **32.6 KB/s** |

The V2.52 change: `OP_END` no longer calls `FONT_Load(0..2)` + `LAYOUT_LoadAll()` before `ack(0,0)` — the reload
is a flag that the main loop consumes when the bus is quiet (`PROTO_TakeReload()`). Those reloads read the object
that was just committed back out of NAND, so the next object's BEGIN was arriving mid-reload and was never
answered. That single change took the same pack from "cannot finish object 2" to "22/22 in 83 s".

Verified on the node afterwards (`Q`):

```
STORE dir A=Y(55) B=Y(54) live=B cnt=22 cm=0 seq=78 next=2627 lim=32768 map=4 ready=1
IDENT: fonts=3 objects=0x1F map=4 rows   pictures=0x3   bg[0] 854x480   bg[1] 480x854
```

Two side notes from the same report: `usb: on (STORM-OFF, retrying) cfg=0` means the CDC is not enumerated
(no USB host), which is why the old PING self-report could block for so long; and `Q` now prints its report in
v2.52 instead of hanging (the NAND scratch test moved to `R`).

### The rule, one last time, now measured three ways

**Nothing may sit between a received frame and its answer** — not a NAND page program (V2.49), not a diagnostic
dump (V2.50), not a content reload (V2.52). Each of the three cost the same symptom (an object that "never
arrives") and each was worth 5–9× throughput once removed.


Sequence: a 42 KB pack was uploaded and the tool reported **`15 object(s) committed, 3 failed`** (MAP1 and two
others were lost to link errors at 500 kbit/s, `REC 86`). The node ran fine and answered the doctor. Then, to
force a directory reload, `OP_APPLY(APPLY_RESET=3)` was sent over CAN. The node **never came back**: no `0x7E0`
answer, no `0x2A1`, for over a minute — i.e. it now hangs (or boot-loops) at boot.

Most probable cause: at boot `FONT_LoadAll()` / `LAYOUT_LoadAll()` (`FONT_Load(0..2)`, `LAYOUT_LoadAll`) read the
directory and load the objects; with a **partial** pack (a font/layout object missing, or an object whose END
never committed) one of those loads reads a bad length/CRC and either loops or faults, so the boot never reaches
the main loop. Before the reset the node was running on the *old* in-RAM content, which is why it looked healthy.

Consequences:

- **Never soft-reset a node whose pack is incomplete.** Finish the pack first (the uploader retries per object;
  a second run commits the missing ones), or send `APPLY_SETTINGS` (2) instead of `APPLY_RESET` (3).
- **Firmware TODO (boot safety, not yet in V2.50):** every loader must validate what it loads — magic, length
  and CRC — and *skip* a bad object with a console line, instead of trusting the directory. A partial or corrupt
  pack must degrade (missing glyph/layout → the renderer's fallback) and never stop the boot. This is the same
  rule as V2.46 ("the boot can no longer be stopped by a dead CAN"), applied to the storage path.
- Recovery on the bench: power-cycle; if it still does not answer, blank/reflash and re-send a complete pack.


```powershell
$b = [IO.File]::ReadAllBytes($img); 'SP=0x{0:X8} PC=0x{1:X8}' -f ([BitConverter]::ToUInt32($b,0)), ([BitConverter]::ToUInt32($b,4))
# PC < 0x08002000 -> flashable;  PC >= 0x08002000 -> app-only, do NOT flash it at 0x08000000
```


## 10. V2.55 / V2.56 — the protocol change that makes a CAN write possible

Pacing could not fix this, and the arithmetic says so. A DATA frame carries 6 bytes. The biggest object in the
designer pack is a background: **1 229 770 B = 204 962 frames**. At the best CAN rate measured on this bench
(6.2 KB/s, 0 NAK, 0 resent) that is 3.3 minutes of *continuous* frames, and the probability of not losing a
single one over that span is effectively zero on a link that already shows `REC 86`. One loss shifts the byte
stream; nothing notices until `OP_END`, whose CRC then fails with NAK 5 — and the whole object is thrown away.
That is exactly what the runs showed: 15/18 and 14/18 "committed", always the same large objects.

Two changes were needed, and the second one is the one that matters:

**V2.55 — `OP_PROGRESS` (`0x09`)** on `0x2A0`, answered on **`0x2A1`**: `status 5`, `detail 0`, `D2..D5` = bytes
accepted (little-endian), `D6` = 1 while a transfer is open. The number is `STORE_Uploaded()` =
`s_upWritten + s_upFill`, i.e. exactly the bytes the running CRC has covered.

**V2.56 — the gap gate.** Asking "how many bytes do you have" is not enough on its own, and this is the subtle
part: after a lost frame the *following* frames land **6 bytes early**, so the count the node reports is a count
of *shifted* bytes. Resuming from it keeps the hole and the CRC can still never match. So the node now refuses
to store a frame that is not next. The store's accepted count is authoritative and both senders number DATA
frames `(offset / 6) & 0xFF`, so the expected number is derivable:

```c
uint8_t want = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);
if (seq != want) { s_seqExpect = seq; ack(1, 9); return; }   /* 9 = gap: not stored, ask OP_PROGRESS */
```

Because the frame is rejected *before* it reaches NAND, the accepted prefix stays contiguous — nothing is
shifted and nothing ever has to be un-written from a programmed page. The host then resends exactly the frame
that was lost. A loss costs one frame, not the object:

The gate is armed by **`OP_ARM` (`0x0A`)**, which the new sender sends right after `BEGIN` and before its first
DATA frame. That indirection exists for one reason: a sender that cannot resume must not be refused frames. The
old UART path and every older tool never send `OP_ARM`, so they keep the V2.13 resync behaviour byte for byte,
which is why this change cannot regress the upload that already works.

| | before | after |
|---|---|---|
| how the host knows the offset | it does not — it assumes the stream arrived intact | it asks; `OP_PROGRESS` returns the accepted byte count |
| what a lost frame does | shifts the stream, CRC fails at END, whole object discarded | is refused (NAK 9), resent, transfer continues |
| cost of one loss | the object | one frame |
| largest object deliverable | untestable in practice | any size the store allows |

The sender's loop, per object:

```
BEGIN (retry until acked)
  repeat:  send a 24-frame window from <off>  ->  ask OP_PROGRESS  ->  off = accepted
  until off == len
END (+CRC for objects over 64 KB)  ->  ACK = committed; NAK = one retry at half the rate
```

Nothing existing was touched to build this. Three new, self-contained files:

| file | what it is |
|---|---|
| `Lcd_node_gui/can-upload.html` | the page: dongle IP/port, kbit/s, window, gap, wipe, file picker, live log |
| `tools/lcd-can-upload-server.ps1` | its own TcpListener on **8091** — not `icangui-web.ps1`, so the designer / canlab / doctor / flash pages are untouched |
| `tools/lcd-can-upload.js` | the resumable sender (SLCAN over TCP 8090, `OP_PROGRESS` driver) |

```powershell
powershell -ExecutionPolicy Bypass -File tools\lcd-can-upload-server.ps1     # then open http://127.0.0.1:8091/
# or straight from the command line, no page:
node tools\lcd-can-upload.js pack.bin --kbps 500 --window 24 --gap 4 [--wipe]
```

The page and the sender are verified against the running server (HTTP 200, pack parsed, dongle contacted,
`ABORT: no answer to PING` when the node is not on the bus). Per-object lines now also print
`[N gap(s) repaired]` — that number is the mechanism working, and it is the thing to watch on the first real run.

Acceptance for the CAN write, in this order:

1. Flash **`FLASH-ME-v2.56-bench-500k-full.bin`** (bench, 500 kbit/s, 53 220 B, PC `0x08000559`). Confirm
   `IDENT` reports version 2.56 — if the sender prints `ABORT: v2.5x cannot report upload progress reliably`,
   an older image is still in the flash.
2. Upload a **small pack first** (the 42 KB one). Every object must print `END -> ACK (committed)` and the run
   must end `RESULT: N object(s) committed, 0 failed`. A `[N gap(s) repaired]` count above zero is the gap gate
   doing its job — that is not an error.
3. Then the full 2.7 MB pack. Watch a big object's progress line: it must advance monotonically and never
   restart, and the run must finish `0 failed`. This is the case that was impossible before V2.56.
4. Verify on the node: console `Q` must report `cnt=22`, `ready=1`, and the panel must draw the backgrounds.

**Afterwards the node has to live on the normal 100 kbit/s iCAN bus.** The bench image pins CAN1 to 500 and must
not stay installed: flash **`FLASH-ME-v2.56-field-100k-full.bin`** (52 996 B, PC `0x08000559`) — the plain build,
no rate define, so `ican.c` keeps the iCan default and the controller (100 kbit/s) is the bus master again. The
two images are distinguishable in the binary itself: the bench one contains the string
`dedicated-bus build`, the field one does not. Both carry the same V2.56 protocol, so the upload also works at
100 kbit/s — just six times slower, which the resume makes survivable rather than fatal.

