# tools — iCAN / VisuPC protocol workbench

Purpose: talk to an Autinor **iCAN** controller over RS-232 without VisuPC, and turn its
`.vpc` definition files into a machine-readable parameter model for a new interface.

All scripts are plain PowerShell 5.1 + `System.IO.Ports`, no external modules.
Outputs land in `tools\out\`. See `..\docs\ican-serial-protocol.md`,
`..\docs\ican-parameter-map.md` and `..\docs\ican-firmware.md` for the findings.

Every command below is relative to the **repo root** (`D:\Projects\Autinor`). From a shell
that sits elsewhere (`cmd.exe` in `C:\Users\User`, say) do `cd /d D:\Projects\Autinor`
first, or call the script by full path — `tools\...` resolves nowhere else.

## Start / health

```powershell
powershell -File start-visupc.ps1                 # installed 0.30 build, waits for TFPrincipale
powershell -File start-visupc.ps1 -Device COM1    # same, plus the /Device:COM1 switch
powershell -File health.ps1                       # windows + memo of the running app
powershell -File diag-visupc.ps1                  # which exe, which version, ICAN mapping
```

* The **installed** build runs as `visupc32.exe`, the repo copy as `gVisupc32.exe`.
  The tools accept both names now; a check that only looked for `gVisupc32` said
  "app not running" while the installed VisuPC was up.
* VisuPC keeps COM1 open while it runs, so `COM1 busy: Access to the port is denied`
  from a probe is the normal answer, not a fault.

## Link

* COM port 9600 8N1, no flow control. Master = PC (half duplex).
* Request `STX <ascii> ETX` (`02 … 03`), no checksum, reply ends at `ETX`.
* `50` → identity string (`ICAN-V4.29 191025`).
* `3` + 5 hex address → `STX` + 32 hex chars (16 bytes, little-endian) + `ETX`.

## Pipeline

```powershell
# 1. definition model  (iCan.vpc -> csv/json/blocks)
powershell -File parse_vpc.ps1
powershell -File parse_vpc.ps1 -Filter visupc -OutPrefix visupc     # master enum tables

# 2. live snapshots
powershell -File readpage.ps1 -Start 0 -End 0x3FF -OutBin ican-params.bin
powershell -File readpage.ps1 -Start 0x800 -End 0x1BFF -OutBin ican-vars.bin

# 3. decode snapshots to engineering units
powershell -File decode_vpc.ps1
```

## GUI — VisuPC replacement (`icangui.ps1`)

A self-contained replacement for VisuPC: it finds the board, reads both pages over the
proven RS-232 protocol and decodes every definition (little-endian fields, bit sub-fields,
scaling, units, enum tables, bit-name lists). WinForms, no install, no build.

```powershell
powershell -ExecutionPolicy Bypass -File tools\icangui.ps1            # opens the window
powershell -ExecutionPolicy Bypass -File tools\icangui.ps1 -Port COM1  # connect straight away
powershell -ExecutionPolicy Bypass -File tools\icangui.ps1 -SelfTest   # headless check, exits
```

| Tab | What it shows |
|---|---|
| **Parameters** `0x00000–0x003FF` | all parameter definitions with raw and decoded values (369 rows on `iCan.vpc`) |
| **Variables** `0x00800–0x01BFF` | the live page, same decoding |
| **Live** | polls `0x00800` + `0x00810` every 700 ms: `DEFAUT` (spelled out from `@DEFAUT`), `POS`, `MOVE1`, `VITESSE`, `CPUMAX`, `CPUFREQ` |
| **CAN bus (dongle)** | drives the ESP32‑S3 dongle over SLCAN (`C`, `S3`, `O`) and shows the frames — bus and board side by side |
| **Menu (LCD)** | the board's parameter menu rebuilt from the firmware image: sections in the firmware's own table order, each item with its address, live value, a **LCD text / manual description** column (manual text where `tools\manual-desc.ps1` found the name, else the firmware wording candidate, else the engineering limit), and the enum options / bit flags; a searchable catalogue of the 640 LCD strings sits under it. Built by `tools\fw-menu.ps1` → `out\ican-menu.json`, served as `/api/menu`. The wording is **not** read from the board (the serial link only exposes RAM) and the `wording?` entries are candidates, not a decoded mapping. The tab also decodes the active faults of `DEFAUT` (0x00800) and `DEF1` (0x00822) — both are 7-bit **bitmaps**, so each set bit is a code (live `0x18` → codes `008` + `016`) — and the ten stored faults `D0…D9` at `0x00300 + 12·n` |
| **Log** | detection, block counts, failures |

**Language** — the header shows `board language: …` and two buttons, `FR` / `EN`, which write
`LANGUE` (`0x0003D`, `000` = FRANCAIS … `008` = ROUMAIN) through the normal write path; the
board redraws its own display in that language immediately. Next to them, `wording FR|EN|FA`
picks the language of the **fault words shown in this page** and does not touch the board:
FR is the vendor table (`visupc.vpc [@Defaut]`, 101 codes — `iCan.vpc` defines none), while
EN and FA are our translations in `tools\i18n\ican-faults.csv`, published by
`tools\faults-i18n.ps1`. **Farsi is GUI-only** — the board's `[@LANGUE]` table has no Persian
entry, so the LCD cannot show it.

The same `wording FR|EN|FA` choice also translates the **whole menu table** — section names,
item labels, option words and the current value — from `tools\i18n\ican-menu-fa.csv`
(`Kind,Key,FR,EN,FA`), validated and published by `tools\menu-i18n.ps1`. Edit that CSV to
correct a translation, then run:

```powershell
powershell -File tools\menu-i18n.ps1 -Publish     # rewrites out\ican-menu-fr-en-fa.csv
```

Deep links: `/`, `/#menu`, `/#menu-fa`, `/#menu-en`, `/#menu-fr`.

The **Menu (LCD)** tab also decodes the fault history: `D0…D9` at `0x00300 + 12·n`
(code bitmap, level, packed date/time, altitude), ten entries with their wording in the
selected language.

**Browser version** — same views without WinForms, served locally:

```powershell
powershell -ExecutionPolicy Bypass -File tools\icangui-web.ps1 -Open   # http://127.0.0.1:8088/
```

It owns the serial ports itself (plain `TcpListener`, no Node/Python/plugins) and exposes
`/api/status`, `/api/params`, `/api/vars`, `/api/live`, `/api/can`, `/api/menu`, `/api/health`
as JSON, so the page and any other tool can use the same data. `-NoDongle` skips the CAN port,
`-HttpPort` changes the port.

**`/canlab` — the LCD node's CAN bench: a map of every node on the bus** (no command line, no Node.js):

| what | where |
|---|---|
| the page | `http://127.0.0.1:8088/canlab` — controller panel, node table, live list, `PING node` button |
| poll | `GET /api/canlab` → `{ ok, ip, total, calls, answers, floor{code,arrows,raw,when,changes}, ids[{id,dec,dlc,count,changes,last,seen,role}], lampsUp[], lampsDown[], landing[], lines[{t,id,dlc,data,kind}] }` |
| ping | `GET /api/canlab/ping` → `0x2A0` PING over SLCAN, waits 1.8 s for the node's `0x2A1`: `{ ok, ident, model, version, fonts, objects, map, mode, raw }` or `{ ok:false, error }` |

**Who is who** (`Lab-Class`, sources: `docs\ican-can-live.md`, `docs\ican-canio-node.md` §1, `docs\lcd-node-protocol.md` §1):

| id | role |
|---|---|
| `0x010` | controller: **CREP code + arrows** every landing display shows (`code = (d1&0x3F) \| ((d4&0x30)<<2)`) |
| `0x01F` `0x023` | floor echo, door/step flags |
| `0x02C` `0x02D` | landing **call lamps** UP / DOWN as a floor bitmap (the page expands the bits) |
| `0x031`–`0x037` | panel / lamp maps, landing and car calls |
| `0x03D` `0x0B0` `0x0E0` | handshake+node mask, idle landing beacon, controller beacon |
| **DLC 1, `0x040`–`0x07F`** | **a landing node emitting a call** — StdId = its address, D0 = mask (bit0 up, bit1 down) |
| `0x300`–`0x3CF` | CAN-H nodes (`id = 0x2FF + n`, 1-based) |
| `0x170`–`0x19F` | node registration window |
| `0x2A0` / `0x2A1` | this repo's LCD node: upload/command and its answer (IDENT) |

`kind` in `lines` is `frame`, **`call`** (DLC 1) or **`answer`** (`0x2A1`); the page highlights both. It drains
the same SLCAN socket as the CAN tab, so it never takes the dongle's single client away from it. A call is
only transmitted when the mask *changes*, and only at all when the node's floor address is non-zero
(`ICAN_SendButton` returns when it is 0).

`-WebMode` (auto-detected from `X-Forwarded-*` / `CF-Connecting-IP` / `CF-Ray`) adapts the
server and the page to being reached through a tunnel or the cPanel proxy: answers over 2 KB
are gzipped (`/api/menu` leaves the PC as 16 685 bytes instead of 90 240), the page retries
12× instead of 6×, and it pings `/api/health` every 6 s so the tunnel stream never goes idle.
`/api/health` answers in ~1 ms, needs no serial traffic, and reports `web`/`gzip`, which is how
you tell "the proxy reached the server" from "the tunnel is down".

`Detect boards` probes every COM port at 9600 with frame `02 35 30 03` and keeps the ones
answering `ICAN…`; the dongle port (default `COM4`) is separate, so both links can run at
once. `Export CSV` writes whatever grid is in front of you to `tools\out\`.

Headless check on the bench (2026‑11‑03): `427` fields, `23` enum tables, identity
`ICAN-V4.29 191025` on COM1, parameters `64/64` blocks, and `BOUPAL` decoded as `BUS 2B`,
`BOUCAB` as `BUS`, `PASBANDE` as `1.91 mm`.

> The board's parameter protocol is its RS‑232 link. The CAN pair carries a different
> protocol (`docs\ican-can-h-map.md` §5.2), so the CAN tab monitors; to reach the board's
> serial *through* the dongle, the dongle firmware needs a USB↔UART bridge mode (its ESP32‑S3
> reaches the board's serial pair on the module's own UART pins).

## Writing parameters — `icanwrite.ps1`

The board's write opcode is now proven on hardware (2026‑11‑03), so parameters can be set
from the command line:

```powershell
powershell -File icanwrite.ps1 -Name LCDContrast -Value 0x5A     # raw value
powershell -File icanwrite.ps1 -Name ZARDE -Value 0.018          # scaled by the field's decimals
powershell -File icanwrite.ps1 -Name ZARDE -Value 0.018 -DryRun  # print the frames only
powershell -File icanwrite.ps1 -List -Filter ZAR                 # find a parameter
```

Wire format (`docs\ican-serial-protocol.md` §14.1, verified): `02 '8' '0' AH AL D CS 03` with
`CS = (addr + data) & 0xFF`; reply `02 '0' 03` means stored, **no reply means rejected**. A
multi-byte field is written low byte first, one frame per byte, each verified. The tool reads
the field before and after and exits non‑zero on any rejection or mismatch. Fields narrower
than a byte are refused unless `-Force`, because a byte write rewrites the whole byte.

Two things that cost an evening, both now documented: the vendor layout in older notes had a
surplus "filler" digit (the board then drops the frame silently), and **a parameter change is
invisible on CAN** — sniffing the bus across a verified write shows byte-identical traffic
(`tmp\sertrace2.txt`). The parameters are only reachable over the serial link, or through the
`0xF0..0xFF` CAN request channel, which still has to be cracked.

## Scripts

| Script | Purpose |
|---|---|
| `start-visupc.ps1` | launch the installed 0.30 build, wait for its `TFPrincipale` window |
| `parse_vpc.ps1` | `.vpc` → `*-defs.csv`, `*-defs.json`, `*-enums.csv`, `*-blocks.csv` |
| `readpage.ps1` | capture a page to `.bin` (+ hex log), with retries |
| `decode_vpc.ps1` | join definitions with dumps → `ican-decode.md` |
| `peek.ps1` | probe individual 16-byte blocks (`-Addrs '08000,0FF00'`) |
| `vpcflash.ps1` | audit devices: flash form (`TFFlash`), declared pages |
| `inspect_image.ps1` | firmware-dump triage: entropy, strings, MCU signatures |
| `icantalk.ps1` | send raw ASCII frames, print hex+ascii replies |
| `ican-tap.ps1` | **passive tap** on an iCAN RS-232 line (UART1, or the board's second port UART2): STX/ETX framing, opcode decode (`'0'`…`'B'`), text-frame detector, `-Replay` / `-Selftest`; never transmits |
| `icangui.ps1` | **WinForms GUI**: detects the board, reads both pages, decodes all 427 fields, live fault in words, CAN monitor via the dongle, CSV export; `-SelfTest` = headless check |
| `param_desc.ps1` | joins `iCan.vpc` names/groups/enum tables into `out\ican-param-desc.{csv,md}` — the closest thing to parameter descriptions the vendor files have |
| `fw-menutext.ps1` | extracts the **LCD menu labels + help texts** from the firmware image (`0x0389C8`–`0x03BFFF`) → `out\ican-fw-menutext.{csv,md}`; this text is *not* readable over the serial link |
| `pdftext2.ps1` | text out of a **modern** PDF: inflates object streams, parses `beginbfchar`/`beginbfrange` CMaps and decodes literal *and* hex strings (font programs skipped); `pdftext.ps1` returns nothing on current Autinor manuals, this one returns readable text |
| `manual-desc.ps1` | harvests the manual's `NAME: short description` lines (its I/O and signal glossary) → `out\ican-manual-desc.csv`, used by the GUI's **LCD text / manual description** column |
| `menu-i18n.ps1` | validates/publishes the **whole-menu** translation table `tools\i18n\ican-menu-fa.csv` (kinds: section, label, option, ui × FR/EN/FA) against `out\ican-menu.json` → `out\ican-menu-fr-en-fa.csv`; with `-Skeleton` it re-creates a complete empty table when a new key appears |
| `faults-i18n.ps1` | validates `tools\i18n\ican-faults.csv` (FR from the vendor table, EN + FA ours) against `visupc.vpc [@Defaut]` and publishes `out\ican-faults-fr-en-fa.{csv,md}`; exits 1 on any gap or drift |
| `fw-menu.ps1` | joins the firmware parameter table (order, limits, units) with `iCan.vpc` (address, enum options, bit names) and the wording pool → `out\ican-menu.json`, which the web GUI serves as `/api/menu` (the **Menu (LCD)** tab) |
| `icanwrite.ps1` | **write one parameter** over the serial link (`-Name -Value`, `-DryRun`, `-List -Filter`), verified frame `8 0 AH AL D CS` |
| `pdftext.ps1` | extract text from a vendor PDF with no external tools (inflates FlateDecode streams, collects the text show operators); used for the VisuPC manual → `out\visupc-manual.txt` |
| `dump.ps1` | simple 16-byte stepping hex dump (`-Start -Count`) |
| `serial.ps1` | baud/framing discovery (`-Hex -Bauds`) |
| `strings.ps1` | ASCII strings from a binary (`.vpc`/`.sim`/dump) |
| `check-docs.ps1` | every relative markdown link must resolve to a **tracked** file (CI) |
| `check-tools.ps1` | every script parses, and every embedded C# helper compiles and exposes the methods it is called with (CI) |
| `SerTap.cs/.exe` | **do not use**: debugger hook on WriteFile/ReadFile; perturbs VisuPC |

## Firmware analysis (new)

`iCan.hex` in `VERJEN 4.23` is the actual firmware image (Cortex-M / Thumb-2). The toolchain
below turns it into readable code and maps it back onto the serial parameters.

```powershell
# hex -> flat image
powershell -File hex2bin.ps1 -Path "..\VERJEN 4.23\iCan.hex" -OutBin out\ican-fw.bin `
    -OutReport out\ican-fw-hex2bin.txt

# disassembly (Node 22 + capstone-wasm, install once with disasm\install.cmd)
cd disasm
node ican.js                     # out\ican-fw.dis, ican-fw.functions.csv, ican-fw.calls.txt
node findlit.js                  # out\ican-fw.literals.csv (all PC-relative loads)
node linear.js 100 20000         # out\ican-fw.linear.dis (whole code area, 53093 insns)
node map_params2.js              # out\ican-fw-regxref.csv (base-register dataflow)
node map_params.js               # out\ican-fw-param-xref.csv (parameter -> functions)

# LCD menu labels + parameter help texts (NOT reachable over the serial link)
powershell -File fw-menutext.ps1  # out\ican-fw-menutext.csv / .md

# look at one address (works on either listing)
powershell -File ..\show_dis.ps1 -Addr 14C3E -Before 70 -After 120 -Dis ..\out\ican-fw.linear.dis
```

| File | Purpose |
|---|---|
| `hex2bin.ps1` | Intel-HEX → flat binary + segment/vector report |
| `disasm\ican.js` | recursive-descent function recovery + annotated listing + call graph |
| `disasm\linear.js` | unfiltered linear listing of a range (grep-friendly) |
| `disasm\findlit.js` | index of every `ldr [pc]` / `adr` with its resolved value |
| `disasm\at.js` | disassemble from explicit entry addresses (skips inline literal pools) |
| `disasm\survey.js` | block entropy / printable ratio / code-pointer runs / hexdumps |
| `disasm\map_params.js` | parameter ↔ code cross-reference (main output) |
| `disasm\map_params2.js` | base-register dataflow pass feeding the above |
| `show_dis.ps1` | print ±N lines around an address in a listing |
| `out\ican-fw.named.csv` | verified names for the serial stack (`ican_exec_command`, …) |

### Ghidra symbol import

Ghidra 12.1.4 + JDK 21 can be installed portably (no admin, no PATH change) and the
37 recovered names applied in one run — see `ghidra\README.md`.

```powershell
powershell -ExecutionPolicy Bypass -File ghidra\install-ghidra.ps1   # once, ~740 MB
powershell -ExecutionPolicy Bypass -File ghidra\run-headless.ps1 -KeepProject
powershell -ExecutionPolicy Bypass -File ghidra\run-headless.ps1 `
    -Process iCan.hex -NoAnalysis -ScriptName IcanVerifyNames.java     # 37/37 ok

# decompiled C of the 27 recovered functions (~5 s once the project exists)
powershell -ExecutionPolicy Bypass -File ghidra\export-decomp.ps1
#   -> out\ghidra\iCan.decompiled.c   (140 KB; 27 decompiled, 0 failed,
#      0x151FC serial_task_cont is a label outside every function body)
```

| File | Purpose |
|---|---|
| `ghidra\gen_scripts.js` | regenerate the scripts below from `out\ican-fw.named.csv` |
| `ghidra\IcanApplyNames.java` | GhidraScript (Java) — works on 10.x/11.x/12.x |
| `ghidra\IcanVerifyNames.java` | reports function/label/mismatch per address |
| `ghidra\IcanExportDecomp.java` | decompiles every recovered function to C |
| `ghidra\ican_apply_names.py` | Jython twin (needs a Ghidra ≤ 11.2 that still bundles Jython) |
| `ghidra\install-ghidra.ps1` | portable Ghidra 12.1.4 + Temurin JDK 21 download/unpack |
| `ghidra\run-headless.ps1` | `analyzeHeadless` import + `-postScript`, or `-Process` to re-check |
| `ghidra\export-decomp.ps1` | one-shot decompile run → `out\ghidra\iCan.decompiled.c` |
| `ghidra\check-compile.ps1` | `javac` the scripts against the Ghidra jars (API-drift guard) |


## Dual CAN bus (new)

The board is a **gateway**: RS-232 on one side, **two** CAN channels on the other
(`CAN0 0x40040000` = CAN-V vertical, `CAN1 0x40041000` = CAN-H horizontal, IRQ 55/56,
100 kbit/s, 23 message objects each). See `..\docs\ican-can-buses.md`.

```powershell
node can\ican-can.js --selftest                 # frame codec round-trips
node can\ican-can.js --ids                      # identifier map (class + node)
node can\ican-can.js --export                   # out\ican-can-ids.csv
node can\ican-can.js --decode 300 05 02 00 34 12 0A 00
```

| File | Purpose |
|---|---|
| `can\ican-can.js` | frame codec + identifier map for both buses (plain Node) |
| `out\ican-can-ids.csv` | generated identifier table |
| `disasm\can_survey.js` | finds every CAN0/CAN1 literal + context in the image |
| `disasm\range.js <lo> <hi>` | print a raw address range of `ican-fw.linear.dis` |
| `disasm\fn_dump.js <addr>...` | dump the whole recovered function(s) containing an address |
| `disasm\ids.js <dump>...` | list the large immediates of a dump (identifier hunting) |
| `disasm\bittiming.js` | decodes the 19-TQ CAN bit-timing table at `0x26604` |

### Capturing CAN-H (the PC side)

The board side is documented; the capture side is these two files. Any SLCAN adapter
(CANable / CANable 2.0 in slcan mode / LAWICEL / a CDC-ACM "USB-CAN" dongle) works with
no driver SDK and no npm package:

```powershell
powershell -ExecutionPolicy Bypass -File tools\can\cansniff.ps1 -Selftest
powershell -ExecutionPolicy Bypass -File tools\can\cansniff.ps1 -Port COM3 -Seconds 60 -OutName can-h-idle.log
powershell -ExecutionPolicy Bypass -File tools\can\cansniff.ps1 -NetHost auto -Seconds 600 -OutName lift-can.log
node tools\can\can-capture.js report tools\out\can-h-idle.log
node tools\can\can-capture.js diff tools\out\can-h-idle.log tools\out\can-h-landing.log
powershell -ExecutionPolicy Bypass -File tools\can\can-trace.ps1 -Minutes 5 -OutName lift-trace.log
```

| File | Purpose |
|---|---|
| `can\cansniff.ps1` | live capture over an SLCAN COM port **or over TCP** (`-NetHost <ip>` or `-NetHost auto`, the dongle's WiFi SLCAN) → `out\<name>.log` (candump shape, absolute timestamps, `.raw` keep the untouched adapter bytes); `-Selftest`, `-Replay <raw>` |
| `can\dongle-ip.ps1` | **finds the WiFi dongle** — no address is stored in any script: `-Ip`/`$env:ICAN_DONGLE_IP`, else the cached `out\ican-wifi.txt` re-tested, else mDNS, else a chunked TCP sweep of *this PC's* own subnets; caches the answer. Passes `-Ip` straight through when the caller knows it |
| `can\can-capture.js` | trace → data map: per identifier rate/DLC/byte roles/payloads/change timeline, CAN-H node matrix, unclassified ids; `out\can-map.md` + `out\can-map.csv`; `diff` for before/after |
| `can\can-trace.ps1` | follow the bus **through the running web GUI** (`/api/cantrace`), so no client has to be dropped: every payload change with wall-clock time, a heartbeat every 30 s; a raw capture is still the tool for a full candump |
| `can\slcan-probe.ps1` | does the adapter answer, which bit rate carries traffic, and which GPIO is the transceiver on (`-PinScan`); `out\slcan-probe.log` |
| `can\flash-dongle.ps1` | build + flash the ESP-IDF dongle firmware with `-TxPin` / `-RxPin` / `-Bitrate` |

Only one client can hold the dongle's SLCAN port, so either stop the GUI first
(`tools\stop-gui.ps1`) or use `can-trace.ps1`; `tools\out\can-step.ps1` is the one-step-at-a-time
variant used while labelling buttons (it prints only what changed since the previous call and keeps
a floor/calls/state picture). What the live lift actually carries is in `docs\ican-can-live.md`.

Wiring: `CANH` → horizontal H, `CANL` → horizontal L, adapter `GND` → bus `GND`, 120 Ω
terminator at both physical ends of the pair, 100 kbit/s (`S3`), 11-bit identifiers.
`cansniff.ps1` sends `C`, `S3`, `O` on open and `C` on close; `-Passive` only listens on an
adapter that someone else already opened.

No CANable at hand: `firmware\can_dongle` is an ESP-IDF firmware that makes the ESP32-S3
dongle an SLCAN adapter of exactly this kind (TWAI + the chip's own USB-Serial/JTAG, so
`idf.py flash` and auto-reset keep working). It is flashed with
`powershell -File tools\can\flash-dongle.ps1 -Port COM4 -TxPin <n> -RxPin <n>`, and its `A`
command sweeps the safe S3 GPIOs in listen-only mode to find the transceiver RX pin when the
board wiring is not known — `slcan-probe.ps1 -PinScan` drives that. Keep DTR/RTS deasserted
on a native-USB adapter: on the S3 those two CDC lines are the reset/boot straps.

Capture set that answers "what passes between the two boards":

| capture | do this | expect to see |
|---|---|---|
| `can-h-idle` | power up, no call, 30 s | the periodic beacons only: `0x300+n` (DLC 7), `0x310+n` / `0x380+n` (DLC 5) |
| `can-h-landing` | press one landing call, wait 10 s | the call bitmap changing in the command class, and the node that answers |
| `can-h-car` | one car call, doors stay shut | whether the call is broadcast or sent node by node |
| `can-h-doors` | full open/close cycle | the door/arrival flags in the status frame |
| `can-h-travel` | one floor | `value` / `status` fields in `H_STATUS7` (position or speed) |
| `can-h-powerup` | start the second board last | the registration window `0x170..0x19F` and which node numbers it takes |

`can-capture.js` reads candump, candump `-L`, SLCAN text and `ts,id,dlc,bytes` CSV, so a
PCAN/Kvaser trace works too once it is in one of those shapes (`python-can`'s `can.logger`
writes candump `-L`).

Two identifiers that only ever appear in one board's capture, or any `0x4xx` / `0x5xx` /
`0xFxx` id, are the lead for the inter-controller / group traffic (see
`..\docs\ican-can-buses.md` §7.5). The rig checklist and the frame set it verifies live in
`..\docs\ican-can-h-map.md`.


Recovered CAN facts worth remembering:

* Node addressing is **1-based**: `id = class_base - 1 + node`, so node 1 = `0x300` and
  node 16 = `0x30F` (same for `0x310`, `0x380`).
* `0x2FF+n` (status) is sent with **DLC 7**; `0x30F+n` and `0x37F+n` with **DLC 5**.
* IDs `0x40..0x7F` are aliased to `0x3A0` on receive (`(id >> 6) == 1`).
* `0x170..0x19F` is a separate 3x16 node registration window.

Conventions to remember when working on the image:

* Capstone prints branch targets **without** the Thumb bit — compare `target & ~1`.
* Literal pools sit inline inside function bodies; a gap in the listing is usually a pool,
  not the end of the function (`disasm\at.js` resumes past them).
* Address `0x20000` upward is **data**, not code: entropy drops to ~2.8 and the "instructions"
  are table bytes.

## Conventions learned the hard way

* Fields are **byte addressed**, little-endian, max 4 bytes here; one 16-byte block always
  covers a field, but a field may cross a block boundary — dump whole pages instead of
  single blocks when decoding.
* `@TABLE` fields are **bitmaps indexed by bit weight**, and the field must be masked to its
  declared bit count first (`DEFAUT` is 7 bits → `0xC0` is fault 64, not 192/128).
* Reads outside the declared pages return junk that is *stable* — never mistake it for code.
* Do not attach `SerTap` while VisuPC is polling: it breaks the poll timing.
* `SendMessage` returns `IntPtr`; a bare `(int)` cast throws `OverflowException` when the
  window returns `-1` (`0xFFFFFFFF`, e.g. `CB_GETCURSEL` on an unselected combo). The
  helpers therefore use `unchecked((int)SendMessageW(...).ToInt64())`.
