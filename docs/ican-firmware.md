# iCAN firmware: can it be read out, and how do we decode it?

> **Update (2026-10-18): the firmware was found in the project folder.**
> `VERJEN 4.23\iCan.hex` is the iCAN image (Cortex-M / Thumb-2, build `ICAN-V4.23 190130`).
> It has been converted, disassembled, and cross-referenced against the serial parameters —
> see [`ican-firmware-decompile.md`](ican-firmware-decompile.md). The **two CAN buses**
> (CAN-V vertical / CAN-H horizontal) and their frames are described in
> [`ican-can-buses.md`](ican-can-buses.md). Physical extraction is only still needed if you
> want the **exact 4.29 (191025)** build that is running on the board.

Short answer: **no, not over the RS-232 link.** Everything below is the evidence, then the
three routes that *can* produce an image, then the toolkit that decodes it once you have one.

## 1. The protocol has no read-out command (evidence)

* `VisuPC` only offers flashing for devices whose `.vpc` links the `[TFFlash]` form.
  `tools\out\vpcflash.txt` scans all 57 device files: **`iCan.vpc` has no `TFFlash`**
  (only `AC02TS.vpc`, `Boot.vpc` and the master `visupc.vpc` do). So there is no
  program/download UI for an iCAN at all.
* `Boot.vpc` (124 B) is the flash monitor as a *device*:
  `ID=BOOT`, `Texte=Moniteur flash`, `[Pages] %Variables=0200,02FF,R`. It is entered in
  hardware (`visupc_en` help: *"Connect K5 and switch on the board"*), and the help text
  that mentions it sits in `[TFFlashNec]` — i.e. the NEC-based AC02TS, not the iCAN.
  Its accessible page is 256 bytes of monitor state, not code.
* `tools\out\exestr.txt` / the manual contain no "read program" or "verify/dump"
  operation, and no firmware image ships anywhere:
  a recursive search for `*.hex *.bin *.s19 *.mot *.a43 *.obj *.abs *.elf *.rom` over the
  whole project found only **my own** `ican-params.bin` / `ican-vars.bin`.
  The install (`Visupc verjen4\`) contains no flasher except `PCW16LXsetup.exe`
  (a third-party chip-programmer suite).

## 2. What the `'3'` command can actually reach

The controller answers a `'3' + addr` request for **every** 16-bit address — it never
returns "invalid address". Sweeping outside the declared pages (`tools\out\peek-high.txt`,
`peek-repeat.txt`, `ican-top.bin`) gives:

| Range | Reply | Verdict |
|---|---|---|
| `0x00000`–`0x003FF` | real parameters | documented page |
| `0x00800`–`0x01BFF` | real live variables | documented page |
| `0x01C00`–`0x05FFF` | `00` × 16 | blank |
| `0x00400`–`0x007FF`, `0x06000`–`0x0FFFF` | random-looking, **identical on every re-read** | not code |

`tools\inspect_image.ps1` on the top 4 KiB (`0x0F000`–`0x0FFFF`, where an 8051/HC11/AVR
vector table would sit):

```
entropy = 7.920 bits/byte      (real code is typically 4.5-6.5)
0x00 = 0.1%   0xFF = 0.6%   distinct byte values = 256
runs of >=8 identical bytes: 0
ASCII strings (min 6): 2
```

All 256 values equally likely, no padding runs, no strings, no vector-like words. This is
the signature of an **uninitialised/stale reply buffer** (or a deliberate scramble), not
of program memory. Conclusion: the serial handler exposes **data memory only**; the code
space is unreachable through it, and there is no command to ask for it.

### 2.1 The LCD menu text is in the image, not on the wire

The controller's own display shows the parameters as a menu of labels with a description
line under them. That text ships inside the same image, and it is now extracted:

| what | where (4.23 image) | extracted by |
|---|---|---|
| label pool: menu labels, status words, language names | `0x0389C8` | `tools\fw-menutext.ps1` |
| parameter help texts (`Door open parking time`, `Time OU/FE`, …) | `0x039338`, `0x0399C8` | same |
| operator messages (inspection, SD card, restore point) | `0x03A481` | same |
| CAN menu / fault texts (`Bus 1 bt`, `CAN-V errors`, `CAN bus test`) | `0x03AE76`, `0x03B6CB` | same |
| parameter descriptors: name, RAM address, width, decimals, engineering limit, unit | `0x212D4` (190 x `0x24`) | `tools\fw-nametable.ps1` |

`tools\fw-menutext.ps1` writes `tools\out\ican-fw-menutext.csv` and `.md` — 647 strings,
226 of them multi-word descriptions. The pool is one concatenated char run with no NULs
between labels, so the script cuts it a second time at every lower→UPPER transition; that
recovers the label boundaries ("ModeInspectionMachineroom inspection" -> `Mode` /
`Inspection` / `Machineroom inspection`) but merges a few neighbours, so read it as a
draft, not as the exact table.

None of it is reachable **over the serial link**: the pool holds no absolute pointers
(the whole image contains only 20 words pointing into `0x38000`–`0x3FFFF` and none of them
forms a table), so the firmware reaches a label by base+offset arithmetic, and §2 above
shows the wire stops at `0x01FFF`. Only the *selectors* are on the wire:

| vpc address | field | meaning |
|---|---|---|
| `003D` | `LANGUE,8,D(@LANGUE)` | `000` FRANCAIS, `001` ANGLAIS, `002` ALLEMAND, `003` POLONAIS, `004` NEERLANDAIS, `005` ESPAGNOL, `006` ITALIEN, `007` PORTUGAIS, `008` ROUMAIN |
| `00E0` | `LCDCouleur,8,D` | display colour |
| `00E1` | `LCDContrast,8,D` | display contrast |

So a replacement interface can reproduce the values and the language index, never the
wording. The image is 4.23 while the bench board reports 4.29 — wording may differ; only a
dump of the running chip (§3) settles 4.29 exactly.

`tools\fw-menu.ps1` turns the two halves into one document the GUI can render: the
firmware's parameter table supplies the **section order, labels, bit offsets, decimals,
limits and units**, `iCan.vpc` the **wire address and the exact option words** of every
enumerated field, and the text pool the **candidates** for a description. The web GUI serves
it as `/api/menu` and shows it in the **Menu (LCD)** tab, with live values read from the
parameter/variable snapshots — no extra serial traffic.

## 3. Routes that can produce a firmware image

| Route | What you need | Notes |
|---|---|---|
| **A. Read the ROM/flash chip** | hot-air/socket access + PLCC/TSOP adapter + programmer. `PCW16LXsetup.exe` (4.18 MB) is already in the install folder — a programmer suite for exactly this. | Most reliable. Dump twice and compare; then look for the banner (§4). |
| **B. On-chip debug** | BDM / JTAG / SWIM / SWD header on the PCB, plus the matching pod | Only if the board exposes one. Gives read *and* single-step debugging — ideal for "debug the firmware". |
| **C. Monitor/ISP mode** | a jumper like the K5 used on the NEC boards | VisuPC offers no such mode for iCAN, so it probably does not exist; try only if you find a documented jumper. |

Before ordering any adapter, identify the MCU family from the chip marking on the board —
that decision drives both the programmer and the disassembler.

## 4. Identifying and decoding the dump

```powershell
powershell -File tools\inspect_image.ps1 -Path <dump.bin> -Base 0x0000 -OutName inspect.txt
```

`inspect_image.ps1` reports entropy, fill statistics, ASCII strings, and family
signatures: Cortex-M vector table (initial SP + Thumb reset vector), 8051 `02 xx xx`
(LJMP), 68HC11 `7E xx xx` (JMP), HCS08/PIC 16-bit reset vectors at `FFFE`, AVR
`RJMP/JMP` at word 0.

**Verification that you dumped the right chip** — the board's own banner comes from the
`'50'` command (`ICAN-V4.29 191025`), so a correct image must contain the ASCII
`V4.29`, `191025` and probably `ICAN`. `inspect_image.ps1` lists strings with their
addresses, so a `grep`-style check takes one look.

Then disassemble with the tool for the family:

| Family | Tool |
|---|---|
| 8051 / C500 | Ghidra (8051 plugin), IDA + 8051, `dis51`, `naken_asm -l` |
| 68HC11 / HCS08 | Ghidra CPU plugin, `m6811dis`, `objdump` with `m68hc11` target |
| AVR | `avr-objdump -D -b binary -m avr` |
| Cortex-M | `arm-none-eabi-objdump -D -b binary -marm -Mforce-thumb`, Ghidra |
| PIC | `gpdasm` |

## 5. Why this still helps debugging without the image

The two RAM snapshots plus `ican-decode.md` give a complete, named, scaled view of the
controller's state (446 fields). That is enough to:

* reproduce VisuPC's live display in a new interface (read `0x0800`–`0x0Axx` cyclically);
* diff behaviour before/after an event (fault, door cycle) by re-dumping and diffing
  `ican-vars.bin`;
* correlate any future disassembly with real values (e.g. `CPUFREQ`, `CPUMAX`, `PILE`,
  `DEFAUT` are all visible at known addresses).

## 6. Open items

* Write/download grammar still uncharacterised (deliberately not probed on live
  hardware). The safe probe remains a **same-value write** of a parameter such as
  `PASBANDE=191`, once you are ready.
* Whether `0x00400`–`0x007FF` is a second board page (the IAC03 interface declares
  `%Variables=0200-03FF %Parametres=0400-04FF`) — it would explain the address, but not
  the random content.
