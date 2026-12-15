# Milestone — car write debug (BTN jack, landing calls, arrow input)

Status: 2026-11-22. Firmware **V2.41**. This file exists so the trace of the *write* side of the node — the
landing call buttons, their lamps and the arrow input — does not get lost again behind the display work.

---

## 1. What the node writes on CAN (the contract)

From `docs/lcd-node-protocol.md` §2 and the vendor firmware (`ican.c: ICAN_SendButtonE`):

| frame | direction | meaning |
|---|---|---|
| **`0x040 + n`** | node → controller | **landing call button**, DLC 1, data `1` = up, `2` = down, `3` = both. `n` is the node's floor ("node address" in the menu, `config.h: floor_base`, 0..63) |
| `0x02C` | controller → node | **landing call lamp — UP**, DLC 8, bit `n` = floor `n` (byte `n/8`, bit `n%8`) |
| `0x02D` | controller → node | **landing call lamp — DOWN**, same bitmap |
| `0x2A2` | controller → node | assigned-stops bitmask (the NEXT box) |
| `0x010` | controller → node | the floor/CREP frame the display paints |
| `0x7E0` / `0x7E1` | doctor → node / node → doctor | V2.40 CAN doctor request/answer (floor, version, flags, TEC/REC) |

The echo is what lights the button: `proto.c` sets `g_scene.callUp` / `callDn` from `0x02C` / `0x02D`, and
`main.c` drives the lamp outputs from those two flags.

## 2. The hardware (docs\hw\pinout-hardware-vs-firmware.md)

`BTN` = 4-pin terminal (`TERM 4R`):

| pin | net | function |
|---|---|---|
| 1 | `BTN1` | UP call wire — read through opto `U9` (PC817), lamp sunk by `Q1` |
| 2 | `BTN2` | DOWN call wire — read through opto `U10`, lamp sunk by `Q3` |
| 3 | `VHH` | raw 24 V (bridge output, not regulated) |
| 4 | `0` | supply reference of the button/lamp circuit |

| MCU | net | note |
|---|---|---|
| PA6 | `BTN1I` | UP read (idle **high**, pulled by `R9` 4.7 K; low while the contact is closed) |
| PA3 | `BTN2I` | DOWN read (same, `R17`) |
| PA5 | `BTN1O` | UP **lamp drive** → `R11` 2.2 K → `Q1` base |
| PA2 | `BTN2O` | DOWN **lamp drive** → `R18` 2.2 K → `Q3` base |
| PA0 | `CREPI` | CREP input from the PROGRAM jack (`U8`, `R6` 47 K↑), TIM2_CH1 capture |

`Earth` is **not** `GND` (isolated CREP return). Bridging a call wire to `0` closes the loop through the
opto's LED, which is why "U with 0" reads low on PA6.

## 3. The bug that made it dead (fixed in V2.41)

`ican.c: ICAN_SendButton()` built the identifier as `TIR = floor_base << 21`, i.e. **StdId = the bare floor**
(`0x003` for floor 3), while the controller listens on **`0x040 + n`**. Consequences, all of them observed
from the outside as "the BTN jack does not work":

* the call frame left the node on an identifier nobody reads → **no call registered**;
* therefore **no echo** (`0x02C`/`0x02D`) → `g_scene.callUp/callDn` never set → **the button lamp never lit**;
* nothing in the log said so, because the frame really was transmitted (TXOK set).

Fixed:

```c
CAN1->sTxMailBox[0].TIR = ((uint32_t)(0x40U + (floor_base & 0x3FU)) << 21);
```

Two further traps, documented rather than "fixed":

* `ICAN_SendButton()` returns early when `floor_base == 0`: a node whose **node address was never set in the
  menu sends nothing at all**. The CAN doctor (V2.40) now reports that floor as `0`, so an unconfigured node
  is visible from the bus instead of silent.
* **The dedicated-bus build must never be installed where iCAN lives.** `-Define CAN_RATE_KBPS=500` pins CAN1
  to 500 kbit/s for bench uploads; the call feature needs the controller, which runs the bus at 100 kbit/s.
  The field image is the plain build (no define); the bench build prints `can: pinned to 500 kbit/s` on the
  console so the two cannot be confused.

## 4. How to test it

* **Without a button**: console key **`J`** (V2.41) sends the call by hand —
  `call: floor 3 -> id 0x43 mask 3` — and the frame can be watched on the pair with the dongle
  (`tools\lcd-can-doctor.js` or any trace). With `floor_base = 0` the same key says so and sends nothing.
* **With the real jack**: bridge `BTN1`↔`0` → up call; `BTN2`↔`0` → down call. Debounce is
  `CALL_DEBOUNCE_MS` in `uio.c` (a level must hold; V2.23 replaced a 6-poll counter that fired on a bouncy
  contact inside the menu's tight loop). One frame per *change* of the mask, so holding the button does not
  flood the bus.
* **With the controller connected**: after the call registers, iCAN echoes `0x02C`/`0x02D`; the node prints
  `can 02C: call lamp UP on` and PA5/PA2 drive `Q1`/`Q3`. If the call registers but the lamp stays dark, the
  echo parse (byte `n/8`, bit `n%8`) or the lamp drive is the suspect, not the button.
* **Shaft-wide**: `node tools\lcd-can-doctor.js --floors 16` lists every node with its floor, version,
  content flags, uptime and TEC/REC, and names the floors that stayed silent — so a dead node or a broken
  segment is distinguishable from a node that simply has no floor set.

## 5. Open items (kept on purpose, so the trace is not lost)

1. **Arrow input.** Two of the BTN-jack wires double as an **analogue arrow input when the CREP signal is
   present on the PROGRAM jack** (U = up arrow, D = down arrow, 24 V reference). The firmware has the CREP
   hook (`PA0` = TIM2_CH1 capture) but the analogue path needs the ADC channel that those pins feed on the
   second jack variant. Not implemented here: the ADC channel mapping per variant must be confirmed against
   the schematic first — writing it from assumption would break the 24 V isolation.
2. **Vendor comparison.** `ICAN_SendButtonE` in the vendor decompile should be compared line by line with
   `ican.c: ICAN_SendButton()`: identifier, DLC, whether it re-sends while the contact is held, and whether
   it sends a *release* frame with data 0. Ours sends only on change; if the controller expects a release
   frame the call may latch.
3. **Lamp polarity measured, not yet proven on a board with a lamp**: `UIO_Led()` drives the pin high to sink
   the lamp through `Q1`/`Q3` (per the schematic).

## 6. Tooling V2.43: one port, and a doctor page that shows the button

* **One port.** Every page is served by `tools\icangui-web.ps1` on **8088**: `/` (parameters),
  `/panel` (lift schematic + buttons), `/lcdui` (designer), `/flash`, `/canlab`, `/candoctor`.
  The lift panel used to get its own **8087** socket; the two listeners always shared one thread and
  one route table, so the split only divided the pages across origins — a link, a fetch or a bookmark
  made on one port then missed the routes on the other (that is how "the doctor page says it has no
  `/panel/lcd/watch` route" happens). `-PanelPort 8087` still opens the old socket as an alias.
  `start-gui.cmd` / `start-gui.ps1` open all of them (`-Open -OpenPanel -OpenLcd -OpenFlash
  -OpenCanlab -OpenDoctor`) unless `-NoOpen` is given — `/canlab` and `/candoctor` never opened before
  because those two switches were missing from `start-gui.ps1`.
* **`/candoctor`** (`Lcd_node_gui\can-doctor.html`) is the shaft view, and it answers the question
  "does this BTN jack work?" in three lists:
  - **nodes alive** — every `0x7E1` answer to a `0x7E0` broadcast: floor, version, content flags
    (`ready`, `pictures`, `OOS`, `can!=100k`), TEC/REC, uptime.
  - **call buttons seen** — every `0x040+floor` frame: `UP` (data 1), `DOWN` (2), `UP+DOWN` (3),
    `released` (0). No row at all means the contact never closed, or the node has `floor_base = 0`.
  - **lamp echoes** — every `0x02C`/`0x02D` bitmap the controller sent back, i.e. the call was
    registered and the lamp should be lit. Call without echo = the controller did not take it;
    echo without light = the lamp drive.
  "keep watching" re-runs the window back to back, so a button press appears within one window
  instead of needing a correctly timed single shot.
* **`/panel/lcd/watch?secs=N`** backs that page: it first runs `tools\lcd-can-doctor.js --watch N
  --json` (the WiFi SLCAN path, which can also walk floors), and when that tools reports nothing —
  no dongle address, or TCP 8090 unreachable — it falls back to `Watch-CanBus` inside the server,
  which reads the *server's own* CAN link, exactly what the CAN tab reads. The report says which
  path answered (`via: tool|native`, `link: wifi-serial|usb-dongle|usb-serial|none`, `pings`), and
  the page prints it in the status line.

## 7. The doctor's dedicated address: 0x7E0, request **and** answer (V2.43)

`0x7E0` is not an iCan address, so the controller ignores everything sent or received there — that is what
makes it usable as a bench channel on a live bus. The contract is now one address for the whole function:

```
request  0x7E0  DLC 8   d0 = 0, d2 bit0 = 1 ("NODE ALIVE"), d3 = floor to ask (0 = every node)
answer   0x7E0  DLC 8   d0 'N', d1 floor (menu "node address"), d2/d3 version,
                        d4 flags (1 ready, 2 pictures, 4 OOS, 8 CAN != 100 kbit/s),
                        d5 uptime/5 s, d6 TEC, d7 REC
```

A request is therefore **"a 0x7E0 frame whose d0 is not 'N'"**, and the firmware applies exactly that test
(`proto.c: PROTO_OnFrame`, `ican.c: ICAN_IsAliveFrame`). It is not cosmetic: `d2` of an answer is the
version **major**, whose bit0 is set for an odd major, so without the test a node would read another node's
answer as a request and two nodes on one bench would echo each other forever. Before V2.43 the answer went
out on `0x7E1`; the host tools still accept `0x7E1` so an older node in a shaft is not reported as silent.

**One broadcast is not enough.** The first live log was `scan: answered 0/16  SILENT: 0…15` while the same
window showed `0x7E1x1` twice in eight runs: the node *was* answering, but a single request plus a 180 ms
window mostly missed it. So:

* `/panel/lcd/watch` (and the tool's `--watch`) broadcasts `0x7E0` **every 700 ms** for the whole window,
  and the page's node table therefore fills in by itself — the **scan button is gone**, it is not needed.
* `/panel/lcd/scan` still exists (one floor per request, `repeat`/`ms`), for a script that wants a floor
  named without a broadcast.
* Every row on `/candoctor` carries a **wall-clock time** (`at`, `HH:mm:ss.fff` from the bus trace, or the
  node tool's own arrival time) and the log lines are prefixed with the local time, so "when did this
  update?" is answered by looking at it.

### V2.46 — a dead CAN pair could stop the boot (this was the "no heartbeat, cannot load graphics")

`ICAN_Init()` waited for the CAN cell to leave initialisation mode with an **unbounded** loop:

```c
CAN1->MCR &= ~CAN_MCR_INRQ;
while (CAN1->MSR & CAN_MSR_INAK) { }        /* F1: leaves init after 11 recessive bits on RX */
```

The cell only leaves init once it has seen 11 recessive bits on RX. With the pair unplugged, RX shorted
dominant, the transceiver unpowered/absent — or, as on a board converted from vendor firmware, a CAN side that
was never wired on the bench — `INAK` never clears and the firmware **spins there for ever**. The visible
result is exactly what was reported: stages 1..5 print, `disk: ok` prints, then silence — no `stage` beyond,
no heartbeat, no protocol loop, so no IDENT and therefore **no pack can be loaded**. Chicken and egg, and it
looked like "the store/graphics block the boot".

Instrumented proof (V2.45, silence right after `disk: ok`):

```
[7271] stage 5 ok: nand+store
boot: next=disk / disk: meta A / disk: meta B / disk: ok
                                     <-- stopped here, inside ICAN_Init()
```

Same board, V2.46 (all eleven INAK waits bounded, 20 ms to enter / 200 ms to leave):

```
disk: ok
can: ok            <-- ICAN_Init returns
uio: ok
boot: power pin
nand id=0x9500F1EF rb=0 st=0x60
nand test e=0 w=0 r=0 d=00 want=A5B48796 got=A5B48796
```

and a failure now says so instead of hanging: `can: still in init mode after 200 ms - RX stuck dominant (pair
shorted, transceiver unpowered or absent)`. The rule that comes out of this: **the boot must never depend on
the bus** — the PROGRAM lead does not, and it is the only way to deliver the pack that brings a node up.

Image: `firmware\out\lcdnode-full-v2.46.bin`, 52 584 B.

### V2.44 — the RX queue keeps the newest frame (why the doctor answered 1 in 14)

`ican.c` dropped the frame that had just arrived when the 32-slot queue was full:

```c
if (next != s_qTail) { s_q[s_qHead] = f; s_qHead = next; }   /* drop when full */
```

While a 24-bit background paints, the main loop does not drain, ~50 controller frames/s fill the queue, and
the `0x7E0` doctor request was one of the discarded frames — which is exactly the "one answer in eight 10 s
windows" the bench log showed (`0x7E0x1`, `nodes 1`). V2.44 overwrites the **newest** slot instead:

```c
else { s_q[s_qHead] = f; }   /* full: replace the newest, keep the oldest in order */
```

Head and tail are untouched (only the ISR writes the head, so no race with `ICAN_Pop`), the frames the display
still needs keep their order, and the frame that just arrived — doctor request, call release, `0x02C` lamp
echo — is the one that survives. Image: `firmware\out\lcdnode-full-v2.44.bin`, 52 196 B, FLASH 78.1 %,
RAM 84.8 % (unchanged).

REC 0` — which is the V2.41 image still in flash (the answer on `0x7E1` is that build). `firmware\app\build.ps1`
builds V2.43 (`lcdnode-full-v2.43.bin`, 52 120 B, FLASH 78 %, RAM 84.8 %); flashing it moves that node onto
`0x7E0` for both directions.

### What `/candoctor` shows, and what it deliberately does not

* **nodes alive** — the newest 0x7E0 answer per floor: firmware version, content flags, TEC/REC, uptime,
  and the wall-clock time the answer was seen.
* **calls on the bus** — *only* what the nodes write: `0x040 + floor`, DLC 1, with **time, floor, button,
  node version** ("floor 1 / UP / 13:20:41 / v2.41"). The last **20** are kept, and a **reset list** button
  clears them, so a single press can be watched instead of a growing table.
* The **lamp echoes (0x02C / 0x02D) are gone from the page on purpose**: they answered "did the controller
  register it", which the CAN-lab and the designer already show, and they buried the one line that matters
  here — which node pressed which button, and when.
* A **clock** (date + time, ticking) and a **controller strip** (`/api/monitor`: floor code, direction, door
  flags, last 0x010 payload and its time, frame count) sit above the tables. The clock is the PC's, because
  that is what the server stamps every trace line with and the controller does not publish its RTC on the
  bus; a node publishes its firmware version and its uptime, which is all a board can tell us over CAN.
  Set the PC to the cabin's time and the log matches the iCan clock line for line.

## 8. Flash map, and why "the node went silent after flashing" was a real bug (V2.43)

The node is a **single 64 KB flash** with three fixed regions — a 500 kbit/s build and a 100 kbit/s build are
the *same* image in the *same* place, they differ only in a compiled constant:

```
0x08000000 - 0x08001FFF   8 KB   bootloader        (never part of an app-only build)
0x08002000 - 0x0800FBFF   55 KB  application       (firmware\out\lcdnode.elf, v2.43 = 43 928 B)
0x0800FC00 - 0x0800FFFF   1 KB   settings + scene  (config.c CFG_BASE: node address/floor, orientation)
```

`build.ps1 -Define CAN_RATE_KBPS=500` changes nothing about that layout, so v2.39 (500k, 51 920 B) and v2.43
(100k, 52 120 B) overwrite each other. What used to go wrong:

1. **The erase was conditional** — `ftdi-flash.ps1` read 16 bytes at 0x08000000 and, if they were `FF`,
   printed "BLANK, no erase needed" and skipped it. After a flash that died halfway the first page can be
   blank while later pages still hold the old image; NOR flash can only clear bits, so programming on top of
   stale bytes yields `(old AND new)`. The node then booted nowhere, the console was silent at **921600**
   (the real console baud, not 115200), and the bus showed nothing — indistinguishable from broken hardware.
2. **The verify was 16 bytes** at 0x08000000, so a corrupted or short write passed as "matches the image".
3. **A mass erase also wipes 0x0800FC00** — the operator's node address (floor) and orientation. A node with
   `floor_base = 0` stays silent on purpose (`ICAN_SendButton` returns immediately), which is the other half
   of "the flash broke my node".

Fixed in `tools\ftdi-flash.ps1`:

* the **erase is unconditional** (0x43 `FF 00`, fallbacks: 128-page erase, then 0x73 option-byte rewrite),
  and it is only accepted when a read-back shows the pages are `FF`;
* after programming, **every 256-byte block of the image is read back and compared** (204 blocks for v2.43);
* the **1 KB settings page is read before the erase and written back + verified afterwards**, so a flash no
  longer costs the node its address;
* the log now says which of those three happened, so "did it really erase" is answerable from the log.

Practical consequence for the bench: flash **v2.43** with this tool, and the node keeps its floor *and* comes
up running. `-SkipErase` still exists, but it is now explicitly "the caller accepts stale bytes".



* Floor-by-floor scanning (`scan nodes`) still uses the tool, because it needs per-floor requests;
  the watch broadcast is what tells "who is on the bus" without a working tool path.

