# The `Visupc verjen4` folder — what it actually documents

Status: **inventory + the one structural discovery that changes how the CAN link works**,
found on 2026-11-03 by extracting the vendor manual and reading the two small files that had
never been opened (`PcCan.vpc`, `PcCan2.par`).

Folder: `D:\Projects\Autinor\Visupc verjen4` (112 files, VisuPC 0.11 / 2003–2018).

---

## 1. What the folder contains

| kind | files | what they are |
|---|---|---|
| device definitions | `iCan.vpc`, `visupc.vpc`, `A191.vpc`, `AC03.VPC`, … (57) | the `.vpc` INI files: `[Pages]` address ranges + `[Variables]`/`[Parametres]` field lists + enum tables. The only source of the 427 iCAN field names — already mined into `tools\out\ican-param-desc.{csv,md}` |
| `.sim` files | `iCan.sim`, `NRJ36.sim`, … | **binary** panel/simulation layouts. A string scan of `iCan.sim` yields **zero** printable runs of 5+ chars: no names, no text, nothing to mine |
| VisuPC manual | `visupc_en.pdf` (1.2 MB), `visupc_en.hlp`, `visupc_en.fts` | user manual of VisuPC itself, **not** of the controller. Full text extracted to `tools\out\visupc-manual.txt` |
| catalogue/UI | `visupc.de/en/it/pl/ch`, `historique.fr`, `Algi.dfm` | UI translations and Delphi forms |
| PC↔CAN interface | **`PcCan.vpc`**, **`PcCan2.par`**, `PcBus.vpc` | see §2 — the important pair |
| misc | `Version.txt`, `License.txt`, `LISEZ MOI - Effacement des alarmes.txt`, `PhoneBook.ini`, `PCW16LXsetup.exe` | changelog, licence, setup |

`Version.txt` is a changelog worth reading for context, e.g. *"0.12.0.24 — Diagnostic on
vertical CAN bus (with AC03 and PCCAN software) added. MLift curves capture works. The AC03
must be parametered with PCCAN2.PAR file in the program directory."*

---

## 2. The discovery: VisuPC never talks CAN directly

From the manual (`6.4 Control panel on Legend Horizontal bus`):

> You need a AC03 board with special firmware (**PCCAN2**) to interface can bus to RS232 PC plug.

So the chain is:

```
VisuPC  --RS232 9600 ASCII-->  AC03 board + PCCAN2 firmware  --CAN-->  iCAN / nodes
```

* VisuPC speaks only the **ASCII block protocol** of `docs\ican-serial-protocol.md`
  (`50` identify, `3`+addr read 16 bytes, `8` write) — to the gateway, not to the controller.
* The **gateway** owns the CAN controller; `PcCan2.par` is a saved dump of the gateway's own
  parameter page, restored into the AC03 board.
* Consequence: any "parameters over CAN" path is a **tunnel of those same ASCII frames** —
  which is exactly what the iCAN firmware's chunk engine (`FUN_00015190`, shared by the serial
  port and the `0xF0..0xFF` CAN ids) is: 6 payload bytes per frame.

---

## 3. `PcCan.vpc` — the gateway's register map

```
[Visupc]  ID=PcCan   Texte=Interface PC-CAN   EcrAdr16=1   Reinit=0
[Pages]   Variables=0200,7FF,R+W    Parametres=0300,037F,R+W

300 = OPTION ,8,B(,,,,,,BTR,RESET)      ; bit6 = BTR, bit7 = RESET
301 = SVA    ,8,D(@SVA)
308 = AMSR   ,16,H                      ; hint: "AMSR=5555 pour tout activer"
30A = AMR0   ,16,H      30C = AMR1 ,16,H
30E = BTR    ,16,H
310 = ID0    ,16,H … 31E = ID7 ,16,H    ; eight acceptance-filter base ids
320 = IDREL  ,16,H

[@SVA] 000=Normal 001=SVA 1F8N 002=SVA 1F16N 003=SVA 1F24N 004=SVA 1F32N
       005=SVA 1F40N 006=SVA 1F48N 008=SVA 1F64N 009=SVA 2F8N 010=SVA 2F16N
       011=SVA 2F24N 012=SVA 2F32N
```

`PcCan2.par` is not a mystery blob: it is *this* page, filled in. (Its header even says
`;PCCAN-V02 150224 (Parametres)` — "Parametres", the 0x300 page.)

## 4. `PcCan2.par` decoded

```
OPTION B8   SVA Normal
AMSR   FFAA     AMR0 000F     AMR1 00FF     BTR 5C87     IDREL 05F0
ID0 0010   ID1 0020   ID2 0030   ID3 00F0   ID4 0300   ID5 0400   ID6 0500   ID7 0F00
```

* **BTR** is the *(BTR0, BTR1)* pair of the on-board SJA1000-class controller. Read as
  BRP = 8, SJW = 3, TSEG1 = 13, TSEG2 = 6 → 20 tq → **100 kbit/s with a 16 MHz CAN clock**,
  which is exactly the rate measured on the live vertical pair (`docs\ican-can-buses.md`).
* **ID0..ID7 with AMR0/AMR1** are acceptance-filter *bases*; with a low-nibble mask the
  gateway listens to `0x10..0x1F`, `0x20..0x2F`, `0x30..0x3F`, `0xF0..0xFF`, plus `0x300…`,
  `0x400…`, `0x500…`, `0xF00…`.
  The first three ranges are exactly the identifiers our dongle captured on the vertical pair
  (`0x010`, `0x01F`, `0x023`, `0x031`…`0x03D`), and **`0x0F0..0x0FF` is the service channel**
  the iCAN firmware routes into the chunk engine. `0x300…` is the horizontal class of
  `docs\ican-can-h-map.md` §1 — the same gateway serves both buses.
* `AMSR = 0x5555` means "activate everything" (vendor hint); the working file has `0xFFAA`.

---

## 5. What the manual says that is worth keeping

* *"Parameter writes protection — With 32 & 101 series and motor regulation, the write
  command has not error detection. If an error occur when you want change a parameter,
  another parameter may be accidentally modified."*
  Independent confirmation of the packet capture: the **write path is best-effort** — one
  additive checksum, no read-back, silent rejection (`docs\ican-serial-protocol.md` §14.1).
  Always verify a write by reading the block back.
* Supervisor windows show **`Trames / Sec`** (frame rate) and a bus-quality figure where
  *"a value less than 95% is bad (bad bus connection: check connections and dip settings)"*,
  plus an **`Interfaces`** grid listing every node as ok/error (*"Bus conflicts"*).
  That is what a healthy H segment looks like.
* **`Unlocking parameters`** is a documented operation, matching the write-enable bit the
  firmware checks at `0x200008E8` before storing a parameter byte.
* There is no per-parameter documentation anywhere in the folder: the manual is generic
  VisuPC, and the `.vpc` files carry only names, widths, units, enum tables and bit lists.

---

## 6. What this changes in the CAN work

1. The `0xF0..0xFF` channel is no longer a guess: it is the **PCCAN2 gateway channel**, and the
   iCAN side of it is the shared chunk engine. Our probes failed on the *framing of that
   tunnel*, not on the existence of the channel.
2. The missing piece is **PCCAN2 firmware** (running in the AC03 board), not the iCAN image.
   Nothing in this folder contains it.
3. A PCCAN2 gateway would be the vendor-authentic way to test, but it costs a second board;
   implementing the tunnel from the iCAN side (6 bytes per frame, `data[0]` bit4 = valid,
   bit7 = start, bit6 = commit, `data[1]` = `0xF8` on V or `0x8X` on H) is still cheaper.

