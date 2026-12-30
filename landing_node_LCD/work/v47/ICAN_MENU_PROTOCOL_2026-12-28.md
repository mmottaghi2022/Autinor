# iCAN menu protocol — first capture through the dongle's UART bridge (2026-12-28)

**Goal of this note:** how the vendor iCAN tool gets the menu it displays from the iCAN controller.
**Result:** the controller **pushes** it — the screen is a stream of ASCII frames on the 9600 8N1 UART.
Nothing was sent to the iCAN to receive it (see §2). Raw logs: `work/v47/ican-menu-2026-12-28/`.

Everything below was measured on the bench on 2026-12-28 with COM4 (dongle) →
`# bridge open 9600 8N1 on GPIO13/14`. Claims marked *(open)* are not yet proven.

---

## 1. How to reach the iCAN UART (reproducible recipe)

COM4 is the dongle's USB-CDC (ESP32-S3 USB-Serial/JTAG). The dongle has a transparent
USB ↔ UART bridge on GPIO13 (TX) / GPIO14 (RX), 9600 8N1 by default
(`D:\Projects\Autinor\firmware\can_dongle_v2\main\dongle_config.h:58-68`,
`…\main\slcan.c:708-735` — the dongle source is in the sister repo, not in this workspace root).

```
open COM4, DtrEnable = false, RtsEnable = false      (never toggle DTR/RTS: download-mode accident 12-28)
read 2.5 s            -> "\r\niCAN USB-CAN dongle (SLCAN) v1015\r\ntwai tx=GPIO10 rx=GPIO9  100000 bit/s\r\n…"
send "C\r"            -> "\r"                         (close the CAN bus)
send "B9600\r"        -> "# bridge open 9600 8N1 on GPIO13/14 - ESC b to leave\r\n"
   … now every byte written to COM4 goes out on GPIO13, and GPIO14 comes back on COM4 …
send 1B 62            -> "\r\n# bridge closed - SLCAN again\r\n"   (ESC 'b' leaves the bridge)
```

**Why the earlier attempt got nothing: the command must be CR-terminated.** The SLCAN parser only
runs a command when it sees `\r` or `\n` (`can_dongle_v2\main\slcan.c:770-780`), so the bare `'B'`
that `tools/com-sniff-dongle.ps1` used to send was never executed. Fixed in that script — it now
sends `B9600` + CR. `B` alone keeps the stored rate; `B<rate>` sets it for the session.

The Wi-Fi bridge on TCP 8089 is a different transport (`dongle_bridge_take`, single owner) — not
used here, and not needed.

---

## 2. What the iCAN board sends (unsolicited)

Framing is the one already documented in `D:\Projects\Autinor\docs\ican-serial-protocol.md` §2:
`02 <ASCII payload> 03` (STX … ETX), 9600 8N1, payload printable. **No request is needed** — with the
bridge open and nothing written, the board streams continuously.

| payload | length | rate (measured) | what it is |
|---|---|---|---|
| `F1` | 2 | 804 frames in 45 s (~18/s) | short status/heartbeat frame |
| `0` + rows + `F1` | 195 | ~1/s while the screen changes | **full screen**: rows 0…6 + the row-7 field |
| rows only | 112 / 173 | on change | partial screen: a subset of rows |
| `7` + 38 hex + `F1` | 41 | on change | row 7 only |

### Screen frame layout (verified against the captured bytes)

A full screen frame is 195 chars — seven 22-char rows (0…6), then a 39-char row 7, then the `F1` trailer:

```
row 0   "0  11:57  28/12/2026  "     or  "0Levels               "   (title / clock line)
row 1   "1Mode: Fault          "     or  "1 Top level         12"
row 2   "2Level ?       0,00m/s"     or  "2 Bottom level       0"
row 3   "3Safeties: 1 6 8 10   "     or  "3 Main               0"
row 4   "4Door: No connected   "     or  "4 Callback            "
row 5   "5D61 Prog levels      "     or  "5.Out of service      "
row 6   "6                 Menu"     or  "6Return          Enter"
row 7   "7" + 38 hex chars (39)      a 152-bit state/attribute field  (open)
trailer "F1" (2)
```

* Every row **starts with its own row number**, so a partial frame is self-describing: the first char
  tells which row the frame begins with, and the rows follow in 22-char steps.
* Observed partial frames: 41 = row 7 only; 112 = rows 1..5; 151 = rows 1..5 + row 7;
  173 = rows 0..5 + row 7.
* Right-hand fields are right-aligned in the 22-char row (`…         12`, `…       Menu`,
  `…          Enter`).
* A `.` in column 1 of a row (`5.Out of service`) appears on the row that is currently selected
  *(open — seen on the Levels page only)*.

### Screens captured

Status page (11:57, 2026-12-28):

```
  11:57  28/12/2026
1Mode: Fault
2Level ?       0,00m/s
3Safeties: 1 6 8 10
4Door: No connected
5D61 Prog levels
6                 Menu
7 0000000000000000000000000000E0000000000
```

Menu page "Levels":

```
Levels
 Top level         12
 Bottom level       0
 Main               0
 Callback
.Out of service
Return          Enter
7 0000C07F000000000000000000000000000000
```

Other pages seen while the menu was being operated (`ican-watch2.txt`):

```
0CREP codes  1.Level 2  2 Level 3  3 Level 4  4 Level 5  5.Level 6  6Return  Enter
1.Level 1    2 Level 2  3 Level 3  4 Level 4  5.Level 5
0Level 0     1. 17      2  18      3  19      4  -0       5. -1       6Cancel  Enter
```

---

## 3. Answer: how the tool gets the menu

**The controller pushes the screen; the tool only renders it.** No handshake and no "give me the menu"
request is needed — a receiver that opens the UART at 9600 8N1 and decodes `02 … 03` frames sees the
same text the tool shows. The menu labels, the item numbers and the right-hand values all live in the
row text; only the row-7 hex field is still unexplained.

This also explains why a passive tap of an idle line sees nothing (§15 of the protocol note): the
board only talks while it has something to say, and the PC-side tool does not poll for the screen.

---

## 4. Request/response ops, verified through the same bridge

| sent | answer |
|---|---|
| `02 35 30 03` (identify `50`) | `02 "ICAN-V4.29 191025" 03` |
| `02 33 30 30 38 30 30 03` (read 16 B @ 0x00800) | `02 "BD25000000001C000000000000000000" 03` |

The read reply matches `docs/ican-serial-protocol.md` §6 (0x0800 = `DEFAUT` bit field, 0x0806 =
`MOUVE1`), i.e. the byte layout is unchanged and this path still works. **No write opcode (`8`, `4`)
was sent.**

---

## 5. Open

1. **The other direction (tool → board).** The key / navigation commands are not captured yet: the
   dongle's RX sits on the board's TX line, so only the board's speech is visible. To get the tool's
   frames the dongle's RX must also see the tool's TX (tool connected in parallel, dongle listening
   only), or the tool's frames must be captured on a PC-side port.
2. **Row 7** — 38 hex chars (152 bits), changing with the cursor/selection and while items are edited
   (`00000000000F8020…`, `000000000000000005F0…`, `0000C07F0…`). Meaning unknown.
3. **`F1`** — 2 chars, ~18/s, constant in every capture so far; unknown.
4. During the 13:22 capture the menu was **being operated** (values scrolling 19→…→2, pages changing)
   while nothing was sent from this side — whoever/whatever was driving it must be identified before
   the tool→board capture is planned.

---

## 6. Files

| file | content |
|---|---|
| `ican-menu-2026-12-28/ican-capture.txt` | first run: banner, `V`, `G` (pin sense), `B9600`, passive, identify, read, `ESC b` |
| `ican-menu-2026-12-28/ican-watch.txt` | 45 s passive watch: `F1` × 804, status page → Levels page |
| `ican-menu-2026-12-28/ican-watch2.txt` | 30 s passive watch, every frame with a timestamp: live menu navigation |
| `ican-menu-2026-12-28/ican-probe2.txt` | handshake replies + first 200 bytes of the Levels page |
| `ican-menu-2026-12-28/ican-frames2.txt`, `ican-cols.txt` | the frame texts with row/column offsets |

---

## 7. The identify (`50`) is what turns the full-screen stream on (measured, same day)

With the bridge open and **nothing** sent, the board sends only the rows that change
(row 5 + row 7 → 63-char frames) plus the `F1` heartbeats. After the `50` identify it streams the
**whole** 195-char screen:

```
ican-probe3.txt
  BEFORE identify (6 s) : full=0  partial=6  F1=95
  AFTER  identify (6 s) : full=8  partial=4  F1=58  other=1   (the "ICAN-V4.29 191025" reply)
```

So a receiver sends `02 35 30 03` after opening the bridge (read-only opcode, the tool sends it at
connect) and re-sends it when no full frame has arrived for ~8 s.

## 8. The GUI page: `tools\ican-lcd-server.ps1` (port 8080)

`powershell -NoProfile -ExecutionPolicy Bypass -File tools\ican-lcd-server.ps1` (or `tools\ican-lcd.cmd`)
→ **http://127.0.0.1:8080/**

* opens the ESP32 dongle (USB VID_303A, `-Port COMx` to force one), DTR/RTS **never** touched;
* leaves a stale bridge (`ESC b` + CR — a killed server never sends `ESC b`, and then `B9600` would go
  to the iCAN instead of the SLCAN parser), `C`, `B9600`;
* sends the identify, decodes `02 … 03`, keeps rows 0..6 and row 7, re-identifies when no full frame
  arrived for 8 s;
* `GET /` the LCD page (7 rows × 22 chars, dark, row number dimmed, row-7 hex below, counters + age);
  `GET /api/screen` the same as JSON; `POST /api/key?k=up|down|ok|back|home|end|pgup|pgdn` → **501**:
  the key is captured and shown, but sending it needs the tool → board protocol (open item 1);
* Windows-standard keys in the page: `↑` `↓` move, `Enter` confirm, `Esc` back.

**The server owns COM4 while it runs** — the iCAN GUI (8088) opens the same port for its board link, so
stop one before using the other. Merging `/api/screen` into the GUI server is the next step if wanted.

Verified 2026-12-28 13:41: `GET /` 200, `/api/screen` `ok=true`, frames 36, row 0 =
`0  12:21  28/12/2026  `, row 7 = `000000000000000000000000000E0000000000`; `/api/key` 501.

## 9. Requirements the user set for this page (2026-12-28)

* the page must show **exactly** the tool's LCD (same 7 rows × 22 chars, same wording);
* **no on-screen up/down/home/back/confirm buttons**: the navigation is the *platform's* own —
  Windows keyboard here (`↑` `↓` `Enter` `Esc`), and an Android app (later) will use its own way.
  The eventual Android app will talk to the dongle the same way this page does;
* the old "Menu (LCD)" tab of the iCAN GUI (the one rebuilt offline by `tools\fw-menu.ps1`) is
  **useless** and may be removed; the Farsi wording added there must be kept — it lives in
  `D:\Projects\Autinor\tools\out\ican-menu-fr-en-fa.csv` + `tools\menu-i18n.ps1` (sister repo),
  which nothing here touches, so it can be re-attached to the new page later;
* the user will press the vendor tool's buttons **on request only** (for a sniff).

Still open before keys can be sent: the tool → board key frames. The dongle's RX sees only the board's
TX; the tool's TX is not on that wire (the 13:22 capture, while the user was pressing the tool's
buttons, contained only board frames: 459 frames = 47 screen + 412 `F1`, no unexplained frame). To
capture the keys the dongle's RX must also be put on the tool's TX line (or on the board's RX line).

## 11. THE SCREEN IS A REPLY TO 'B' — it is polled, not pushed (measured 15:13 over Wi-Fi)

With the vendor tool disconnected the line is silent: 10 s idle = **0 bytes**; identify still answers
(19 B), so the link is fine. The screen appears only when someone polls:

```
send  02 42 03        ('B')
reply 02 "0  13:54  28/12/2026  F1" 03   one row that CHANGED (row 0 here) + trailer
reply 02 "F1" 03                          nothing changed
```

30 polls: `F1` most of the time, one `0  13:54  28/12/2026  F1` when the clock ticked. That is why the
13:16 capture showed `F1` ~18/s + rows — the **vendor tool was polling `B`** (so the tool was connected
then; with nobody polling there is nothing to see). Also measured on the same fresh socket:
`0` -> `00`, `1` -> 32 hex, `2 0800` -> 4 hex, `3 0800` -> 32 hex (all the documented reads).

So the receiver must poll `B` (the tool does ~18/s). Everything else in §2 stands: the reply payload
is the same 22-char rows / `7`+38 hex layout, `F<n>` trailer.

**Implemented** in `icangui-web.ps1` `/api/screen`: two `B` polls per call (the page calls it every
300 ms), replies decoded by the same decoder. Measured after the fix: `polls` 80→106, `rx` 304→404,
`f1` 77→102, `frames` 1, **row 0 = `0  14:01  28/12/2026  `**. Rows 1..6 and row 7 fill in as the
board marks them dirty (a redraw / screen change / key press).


## 10. Two things the 14:22 check found (both fixed in the server)

* **The trailer is not always `F1`.** The status page at 12:59 ended `…0000E0000000000` + **`F0`**, and
  the server (which only stripped `F1`) counted 15 085 good screen frames as "other". Now any
  `F<hex>` trailer is accepted and reported as `tail` in `/api/screen`.
* **A frozen screen looked live.** The dongle was unplugged (COM4 and the `VID_303A` device both
  disappeared from Windows); the page kept showing the last screen with `ok=true`. Now 10 s without
  any byte (the `F1` heartbeat runs ~18/s) marks the link lost, the page shows the error in red, and
  the server keeps listening so it reconnects by itself when the dongle is plugged back (no restart).

## 12. THE KEY IS INSIDE THE 'B' FRAME — sniffed 16:31 on the tool's TX line

Everything in §11 still holds, but the `B` command is not a bare opcode: **it carries the key**.
The vendor tool polls `B` + 3 hex digits ~20/s; with no button pressed it sends `B000`, and while
a button is held it sends that button's bit for ~150 ms (3 polls), then `B000` again.

Raw capture (dongle RX on the tool's TX line, `work/v47/ican-menu-recordings/sniff-20261228-163123.txt`,
85 non-`B000` frames in 41 s, values `001 002 004 008 010` only):

```
  29437 ms  |B004|     <- pressed on the "Menu" key (it is really Enter/OK - see below)
  32408 ms  |B002| .. 32722 ms |B002|     <- Down
  35750 ms  |B001| .. 36046 ms |B001|     <- Up
  38258 ms  |B010|     <- pressed on the "Enter" key (it is really Menu - see below)
  41027 ms  |B008|     <- Esc
```

The user pressed Menu / Down / Up / Enter / Esc one at a time, ~3 s apart, so the mapping is:

| key | frame | bytes on the wire |
|---|---|---|
| Up     | `B001` | `02 42 30 30 31 03` |
| Down   | `B002` | `02 42 30 30 32 03` |
| Enter  | `B004` | `02 42 30 30 34 03` |
| Esc    | `B008` | `02 42 30 30 38 03` |
| Menu   | `B010` | `02 42 30 30 31 30 03` |
| (none) | `B000` | `02 42 30 30 30 03`  <- the plain screen poll |

**Enter and Menu were swapped at first** (the sniff only gives the press ORDER, not what each button
does).  Measured on the board 08:51 by sending each frame from a known screen:

```
B004 from the status page       -> 0Menu 1 Site configuration ...   (opens the menu)
B004 again, on the Menu page    -> 0Site configuration 1 Levels ...  (ENTERS the highlighted item)
B004 again, on that page        -> 0Levels 1 Top level 12 ...        (enters Levels)
B008 (Esc)                      -> back one level (Site configuration)
B010                            -> the status page; B010 again -> back into the menu
```

So `B004` is Enter/OK (it descends into the highlighted item) and `B010` is the Menu key, which only
toggles between the status screen and the menu.  With `B010` mapped to Enter, "Enter" jumped back to
the status/menu page - reported 08:50 as "Enter does not work correctly".

`B00...` / `B01...` are 3 hex digits of **bit flags** (0x001, 0x002, 0x004, 0x008, 0x010), i.e. one
bit per button, so a combination is possible in principle (`B003` = up+down - not tried).

How it was found: bare `B` (what §11 measured) works too, so the old probe missed the argument.
The tool's `50` identify loop is 2 bytes `50` every ~400 ms; the key never appears as its own
opcode - it rides on the poll frame.

**Do NOT send a bare `B`.**  Once the key argument was known, the bare poll turned out to be a bug:
the board takes the bytes that follow the short frame as the 3-hex key, so *every poll acted like a
key press* - the screen flipped `Levels` <-> `Top level` by itself about twice a second while only
`/api/screen` was polling (measured 08:43).  `/api/screen` now always sends `B000`
(`02 42 30 30 30 03`), exactly what the vendor tool sends when no button is pressed.

**Implemented** in `tools\icangui-web.ps1`: `/api/key` maps `up/down/menu/back/ok` to those strings
and sends them with `Send-Frame`; the `/menu` page and the LCD tab both forward the Windows keys
(`↑` `↓` `Enter` `Esc`, `Tab` or `Home` = menu) to `/api/key`, and both have a row of buttons
(↑ ↓ Menu Enter Esc) under the screen.  Measured on the board 16:36: `B002` moved the selection,
`B008` went back to the status page.

## 13. The highlighted item is row 7 (see ICAN_LCD_MENU_MAP)

Pressing `↓` changes **only** row 7 (the text does not change): the 38 hex = a 152-bit bitmap with
`bit = row*21 + (col-1)` (rows 0..6, cols 1..21; col 0 is the row number).  The set bits are exactly
the highlighted word - `Site configuration` 18, `Commands` 8, `Info & Visu.` 12,
`Board configuration` 19, `Top level` 9, `D61` 3.  Both pages render it as a filled bar
(`<span class="hl">`).  Full table in `ICAN_LCD_MENU_MAP.md`.


## 14. The keys do NOT exist on CAN (checked 09:00, image 4.23)

Question asked 09:00: can the controller take the navigation buttons over CAN instead of the UART?

Checked in `tools/out/ghidra/iCan.readable.c` (the 4.23 image; the board is 4.29 - same family):

* The key byte is **`RAM_00001028`**.  It is written in exactly **one** place: inside
  `ican_exec_command` (`0x14C02`, the serial command dispatcher) in the `'B'` case -
  `hex_to_bin(buf+3, 0x1028, 1)` (line 1924) and the internal path `*0x1028 = *buf` (line 1930).
  The whole file has no other write to it.
* Right after that the handler calls `FUN_0000db7e()` (line 1936) - the only call in the image -
  i.e. the menu/key step is reached only from the `'B'` command.
* `ican_exec_command` itself is called only from `serial_task` (the two UART buffers
  `0x20001D8F` / `0x20001E5C`, lines 2051/2060).  No CAN path calls it.
* The CAN dispatchers (`can_v_dispatch` `0x182F2`, `can_h_task` `0x199F0`, `can_bus_task` `0x1A474`)
  never touch `0x1028`: CAN-V handles `0x13..0x19`, `0x26`, `0x280`, `0x290`; CAN-H switches on
  `id & 0xFF0` (status / command / aux / node reports / registration).
* The documented frame catalogue (`docs/ican-can-buses.md`, `docs/ican-can-h-map.md`) has no
  key/menu frame: CAN-V `0x13..0x19` (device slots), `0x101/0x102`, `0x201/0x202` (service),
  `0x280/0x290`; CAN-H `0x300..0x30F` `H_STATUS7`, `0x310..0x31F` `H_CMD5` (call bitmap),
  `0x380..0x38F` `H_AUX5`, `0x320..0x39x` node reports, `0x3A0..` `H_SERVICE`, `0x170..0x19F` `H_REG`
  - call bits, door/light/gong commands, node management (ping/identify/address/store/reset/param),
  never a keypad.

So the menu is serial-only: the keys ride on the `B` poll frame (§12) and nothing else.
Caveat: the decompile is 4.23, the board reports 4.29; a CAN key path added later cannot be
excluded from the static image alone (a CAN capture taken while pressing the keys would show it
if it were mirrored, but it cannot prove the absence of an *inbound* path).




