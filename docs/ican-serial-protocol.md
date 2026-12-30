# iCAN ↔ VisuPC serial protocol (recovered from live hardware)

Status: **link, framing, read command and data model proven against a real controller**
Controller: `ICAN-V4.29 191025` (Autinor ICAN), connected on **COM1**
Host tool: `gVisupc32.exe` 0.30 ("Visupc Explorer")

All statements below were verified by talking to the board directly, not inferred.

---

## 1. Physical layer

| Item | Value | Evidence |
|---|---|---|
| Port | COM1 (ACPI 16550, `ACPI\PNP0501`) | only port present; exclusive open by VisuPC |
| Baud | **9600** | 4-byte probe answered at 9600 only; 4800/2400/1200/19200 silent |
| Format | **8 data bits, no parity, 1 stop bit**, no flow control | reply decoded cleanly |
| Duplex | half-duplex request/response, master = PC | no unsolicited traffic observed |

VisuPC keeps COM1 open for the whole session (`Access to the port 'COM1' is denied` while it runs).

## 2. Framing

```
request : 02 <ASCII payload> 03        (STX … ETX)
reply   : 02 <ASCII payload> 03
```

* Payload is always printable ASCII; no binary bytes inside a frame.
* **No checksum/CRC observed** on any frame (identify, reads, or the app's own polling frames).
* End of reply is signalled by `03`; the master waits for ETX rather than counting bytes.
* A read reply carries a fixed-size payload: **32 hex characters = 16 bytes**.

## 3. Commands observed / proven

| Payload | Meaning | Reply |
|---|---|---|
| `50` | Identify | `ICAN-V4.29 191025` |
| `3` + `AAAAA` (5 hex digits) | **Read 16 bytes** at address `AAAAA` | 32 hex chars = the 16 bytes, high nibble first |
| `300810` | (what VisuPC polls for live values) | see §6 |

Frame on the wire for identify: `02 35 30 03`.
Frame for "read 16 bytes at 0x00810": `02 33 30 30 38 31 30 03`.

Addressing is **byte-based** (proved by overlap): reading `0x00800`, `0x00801`, `0x00810`
returns overlapping windows — `0x00801` yields bytes 1…16 of the same stream, and its
last byte equals the first byte returned by `0x00810`.


## 4. Memory map (from the controller's own definition file)

`Visupc verjen4\iCan.vpc` (identical to `micro source file\iCan.vpc`) is an INI that VisuPC
loads once it has identified the controller:

```
[Visupc]
ID=iCAN
Texte=AscenseuriCAN
EcrAdr16=1              ; addresses are 16-bit
Reinit=1
Defaut=0800             ; fault register address
[Pages]
%Variables=0800,01BFF,R+W
%Parametres=0000,03FF,R+W
```

| Region | Frame address range | Notes |
|---|---|---|
| Parameters | `0x00000 – 0x003FF` | R+W, configuration |
| Variables | `0x00800 – 0x01BFF` | R+W, live state (fault, position, I/O) |

The GUI's address column shows the variables page with a `+0x7800` bias, i.e. frame
`0x00810` is displayed as `0x8010`. Parameters are displayed unchanged (`0x0004` → `0x0004`).

`visupc.vpc` (master file) maps controller IDs to definition files and holds global settings:

```
[Fichiers]   A191=A191.vpc   ALGI=Algi1.vpc   AC02=AC02.vpc   …  (ID → .vpc)
[Modbus]     Rtu=1  Maxl=16  Slave=2  Bauds=9600  Enable=0
[@Defaut]    000=PAS DE DEFAUT   001=DEFAUT DE MASSE   002=TEMPO DE PETITE VITESSE …
```

`Maxl=16` is why a read returns exactly one 16-byte block.

## 5. Definition grammar (`.vpc` `[Variables]` section)

```
ADDRESS=NAME,BITS,TYPE( format )
ADDRESS.BIT=NAME,BITS,TYPE        ; bit sub-field (e.g. 0128.6=OUNSIM_10,1,D)
```

* `BITS` — 1..32, field width starting at `ADDRESS`.
* `TYPE` — `D` decimal, `H` hex, `B` bit-field list.
* `( format )` — display format: `#` per digit, `.` decimal point, unit suffix.
  Digits after `.` give the scale (value / 10^n), e.g. `##.##mm` => 191 shows `01.91mm`.
* `(@TABLE)` — indirect: the value is an index into section `[@TABLE]` (e.g. `@DEFAUT`, `@CAPTEUR`).
* `B(...,name,...)` — bit list, **LSB first**; empty slots are unused bits.

Live variable block (verbatim from `iCan.vpc`):

```
0800=DEFAUT,7,D(@DEFAUT)
0802=POS,8,D
0803=POSPV,8,D
0804=SECU,8,B(DIXF,HUITF,SIXF,UNF,DIX,HUIT,SIX,UN)
0806=MOUVE1,16,B(FM,FD,DE,MO,,A3,VARAPPEL,ISO,,CAME,DEPART,CL,CP,CC,OD,OM)
0808=MOUVE,8,B(,,,,MV,GV,MO,MVT)
0809=VITESSE,8,D(#.##m/s)
080A=ECRANS,16,D
080C=BANDE,32,D(-####.###m)
0810=CPUMAX,16,D(#####us)
0812=CPUFREQ,16,D(#####Hz)
```

All multi-byte fields are **little-endian**.


## 6. Verified decoding (live board, 2026-10-18 12:41)

Request `300800` -> `02` `C025000000001C000000000000000000` `03`

| Addr | Field | Raw | Decoded | Cross-check |
|---|---|---|---|---|
| 0x0800 | `DEFAUT,7,D(@DEFAUT)` | `C0` = bits 6,7 | fault code **64** | status bar: *Fault 64 : CAR INSPECTION AND MACHINE ROOM INSPECTION SWITCHED ON AT THE SAME TIME* |
| 0x0806 | `MOUVE1,16,B` | `1C 00` | bits 2,3,4 = `DE`,`MO` | — |
| 0x0809 | `VITESSE,8,D(#.##m/s)` | `00` | `0.00 m/s` | lift at rest |
| 0x0810 | `CPUMAX,16,D(#####us)` | `A3 01` | `419 us` | GUI showed `0.00280s` (CPU load varies) |
| 0x0812 | `CPUFREQ,16,D(#####Hz)` | `B9 1A` | `6841 Hz` | GUI showed `06.869Hz` — matches |

Request `300000` -> `02` `04550002BF0003000400001E14000100` `03`

| Addr | Field | Raw | Decoded | Cross-check |
|---|---|---|---|---|
| 0x0000 | `NBNIV,8,D` | `04` | 4 levels | GUI `004` |
| 0x0003 | `NIVREC,8,D` | `02` | 2 | GUI `002` |
| 0x0004 | `PASBANDE,16,D(##.##mm)` | `BF 00` = 191 | `1.91 mm` | GUI `01.91mm` |
| 0x000B | `TPV,8,D(###s)` | `1E` = 30 | `30 s` | — |
| 0x0010 | `ZARMO,32,D(##.###m)` | `40 00 00 00` = 64 | `0.064 m` | — |
| 0x0014 | `ZARDE,32,D(##.###m)` | `2B 00 00 00` = 43 | `0.043 m` | GUI `00.04m` |

Full raw dumps: `tools\out\dump-params.txt`, `tools\out\dump-vars.txt`.

## 7. VisuPC behaviour (as a client)

1. Opens `COMx` (the device combo has **no pre-selection** by default; `/Device:COM1` on the
   command line connects at start-up) and sends `50` until the identity string comes back,
   then titles the grid window `ICAN-V4.29 191025`.
2. Loads `visupc.vpc` -> `[Fichiers]` -> `iCan.vpc` -> builds the Parameters / Variables grids
   from `[Pages]` + `[Variables]`.
3. Polls `3`+address continuously for the live page (`300810` was observed). Writes are used by
   `File -> Download`. The menu also exposes `Complete Upload` / `Fast Upload`,
   `Mettre a l'heure` (clock) and `Edit system file`; their frame grammar is still unknown.
   There is **no program-memory read-out** of any kind — see `docs\ican-firmware.md`.

> **The client build matters.** Any identity string that `[Fichiers]` cannot map prints
> message #1 `Identification "%s" unknown !` — the firmware is not at fault. The
> `VISUPC for Windows [0.11.0.20].msi` is a 2003 program whose `visupc.vpc` has only 41
> mappings, **no `ICAN` key**, and it does not ship `iCan.vpc` at all, so it can never
> identify an iCAN board; copying `iCan.vpc` next to it is not enough, and **re-running
> that MSI restores the 2003 `visupc.vpc`**, silently undoing a manual fix. The 0.30.0.62
> build (85 mappings, `ICAN=iCan.Vpc`) identifies `ICAN-V4.29 191025` on COM1/9600
> (verified 2026-10-21, both from `Visupc verjen4\gVisupc32.exe` and from
> `C:\Program Files (x86)\Autinor\Visupc\visupc32.exe` after installing it with
> `tools\install-visupc-030.ps1`, which backs the old files up to
> `C:\ProgramData\Visupc-backup-*`). Note the 2003 exe cannot even be relocated to
> another folder — it dies with `EOleSysError ... Error accessing the OLE registry`.

## 9. Tooling left in the repo

| Script | Purpose |
|---|---|
| `tools\icantalk.ps1 -Cmds '50;300810'` | send ASCII frames (auto STX/ETX), print hex+ascii replies |
| `tools\dump.ps1 -Start 0x800 -Count 12` | hex-dump any address range in 16-byte steps |
| `tools\readpage.ps1 -Start 0 -End 0x3FF -OutBin x.bin` | robust whole-page capture (retries, binary + hex log) |
| `tools\peek.ps1 -Addrs '08000,0FF00'` | ad-hoc block probes, used to test whether code space is reachable |
| `tools\parse_vpc.ps1` | parse any `.vpc` into `*-defs.csv/.json`, `*-enums.csv`, `*-blocks.csv` |
| `tools\decode_vpc.ps1` | join definitions + dumps into an engineering-unit report |
| `tools\vpcflash.ps1` | which devices are flashable (`TFFlash`) / their declared pages |
| `tools\inspect_image.ps1` | firmware-dump triage: entropy, strings, MCU family signatures |
| `tools\serial.ps1 -Hex '02 35 30 03' -Bauds '9600,4800'` | baud / framing discovery |
| `tools\strings.ps1 -Path <file>` | extract the INI text from the binary `.vpc` / `.sim` streams |
| `tools\install-visupc-030.ps1` | **run once, needs UAC**: copies the iCAN-capable 0.30.0.62 exe + `visupc.vpc` + `iCan.vpc` into `C:\Program Files (x86)\Autinor\Visupc` (backup in `C:\ProgramData\Visupc-backup-*`, result in `C:\ProgramData\Visupc-install-result.txt`) |
| `tools\snap-window.ps1 -ProcName visupc32` | `PrintWindow` capture of VisuPC's top-level windows into `tools\out\snap-*.png`, readable even when the window is covered (shows the identity node + `COM1 9600b`) |
| `tools\SerTap.cs` / `SerTap.exe` | **not recommended**: x86 debugger placing hardware breakpoints on `WriteFile`/`ReadFile`. It does capture TX (`02 33 30 30 38 31 30 03`), but attaching disturbs VisuPC's poll timing and drives it into an error loop. Kept as a last resort. |

## 10. Complete parameter map

The full field-by-field specification (all 427 definitions, 384 read requests, scaling
rules, fault-table semantics, live worked examples) is in
[`ican-parameter-map.md`](ican-parameter-map.md), with machine-readable output in
`tools\out\ican-defs.{csv,json}`.

## 11. Firmware read-out

Not possible over this link; evidence and the three hardware routes are in
[`ican-firmware.md`](ican-firmware.md).

## 12. Still unknown / next steps

* **Write / download** command (payload grammar for `File -> Download`), `Complete Upload` /
  `Fast Upload`, `Mettre a l'heure` (clock), flash transfer.
  Method: send candidate frames with a *same-value* write (no functional change) and compare
  replies, or disassemble the frame builder in `gVisupc32.exe`. **Deliberately not probed
  yet** — the write grammar is the one remaining piece of the link.
* **Curves** (`TFGraph`, "Trace des courbes") and the supervisor polling cadence.
* Whether the 16-byte read size can be changed (`Maxl=16` suggests not).
* Fault table `[@Defaut]`: **done** — extracted to `tools\out\visupc-enums.csv`
  (codes are bit weights, see `ican-parameter-map.md` §3).
* `Complete Upload` / `Fast Upload` semantics: parameter block transfer vs program block

---

## 13. Confirmed from the firmware itself (2026-10-18)

`docs\ican-firmware-decompile.md` decodes the shipped `VERJEN 4.23\iCan.hex`. Everything below
is now *read out of the target's own code* instead of inferred from the PC side.

| Question | Answer (from firmware) |
|---|---|
| Baud/format | `uart_setup(base, 0x2580, 0x60)` at `0x1F51A`/`0x1F546` → **9600**, divider 96 (14.7456 MHz clock) |
| Ports | UART1 `0x4000D000` and UART2 `0x4000E000`, both polled |
| Framing | RX state machine at `0x148FC`: `0x02` starts, `0x03` ends, anything else is payload |
| Hex case | `hex_to_bin` (`0x14A04`) accepts **only `A`–`F`** — lowercase silently fails |
| Address width | only `buf[3..6]` are decoded; `buf[2]` is an ignored leading digit → keep `"0xxxx"` |
| Address mapping | `serial A` → RAM `0x20000000 + A` (`0x14D66`) |
| Reply length | returned in `*lenOut` and **includes STX and ETX**: `0x22` = 34 for a 32-char read, `0x13` = 19 for the 17-char banner |
| Valid RAM range | `0x000–0x7FF` parameters (page-persisted), `0x800–0x1BFF` variables, `0x1C00–0x1FFF` internal buffers |

### Command opcodes actually implemented

| Opcode | Meaning | Handler | Reply |
|---|---|---|---|
| `'0'` | handshake / status — runs `config_apply(0)` first | `0x150FE` | `02 '0' '0' 03`, len `4` |
| `'1'` | **read the 16-byte device status record** built by `0x14A8E` | `0x14C86` | 32 hex chars + ETX, len `0x22` |
| `'2'` | **read 2 bytes** | `0x14CB0` | 4 hex chars + ETX, len `0x06` |
| `'3'` | **read 16 bytes** → 32 hex chars | `0x14CB0` → `0x14D8A` | 32 hex chars + ETX, len `0x22` |
| `'4'` | **write** 6 BCD pairs packed into `0x200008EC` + 1 byte to `0x200008F0` | `0x14DD8` | `02 '0' 03`, len `3` |
| `'5'` | **identify** → `STX "ICAN-V4.29 191025" ETX` (19 bytes) | `0x14C66` | len `0x13` |
| `'8'` | **write one byte**, 8-bit checksum → `param_page_dirty()` | `0x14EAC` | `02 '0' 03` ok, **no reply** if rejected (§14.1) |
| `'B'` | **read history**: 7 × 21-byte records chosen by a bitmask (+ optional 19-byte block) | `0x14FB8` | `'F'` + status digit + ETX |

The earlier guess that `'8'` was a block **read** is wrong — it is the single-byte **write**, and
`'4'` is the packed-record write. Both are now confirmed in `tools\out\ghidra\iCan.decompiled.c`
(see `ican-firmware-decompile.md` §4.3 for the decoded bodies). `'B'` remains the fault/history
read.

---

## 14. Write commands, decoded from the binary (2026-10-18)

Two opcodes write. Neither had a confirmed byte layout before; both are now read straight out of
`tools\out\ghidra\iCan.decompiled.c` (`ican_exec_command`, `0x14C02`).

### 14.1 `'8'` — single byte, additive checksum

```c
/* 0x14EDE, request direction (the `internal` argument is 0) */
/* VERIFIED on ICAN-V4.29 191025 (2026-11-03): this layout is accepted, the
 * earlier reading had one surplus "filler" digit which shifted every field
 * and made the board drop the frame without a reply. */
hex_to_bin(&buf[2], &addrHi, 1);
hex_to_bin(&buf[4], &addrLo, 1);
hex_to_bin(&buf[6], &data,   1);
hex_to_bin(&buf[8], &cksum,  1);
if ((((addrHi << 8) | addrLo) + data) & 0xFF != cksum) return NULL;  /* silent, no reply */
if (!(*(u8 *)0x200008E8 & 1)) {                                   /* write enabled? */
    *(u8 *)(0x20000000 + (addrHi << 8 | addrLo)) = data;
    param_page_dirty(ptr, 1, 0);                                  /* 0x1B9DA */
}
```

Frame (hex, uppercase only):

```
02 38 30 AH AL DH CS 03        38 = '8', 30 = '0' (mode digit, must be '0')
```

* **Checksum = `(addrHi + addrLo + data) & 0xFF`** — a plain 8-bit sum, no complement.
  The two address bytes are added **separately**: `((addr16 >> 8) + (addr16 & 0xFF) + data) & 0xFF`
  (the 4.23 handler at `0x14F00`-ish does `local_28 + (local_28 >> 8) + data`, line 1894 of
  `tools\out\ghidra\iCan.readable.c`).  For addresses below `0x100` the high byte is 0, which is
  why `(addr + data) & 0xFF` looked right for `LCDContrast` (`0x000E1`); above `0x0FF` the high
  byte must be included or the frame is dropped **silently** - measured 2026-12-29:
  `8003E04121` (hi missing) was ignored, `8003E04124` was accepted.
* A bad checksum, a bad hex digit or an address outside `0x000–0x7FF` produces **no reply at all**.
  Inside the parameter area the byte is written and the 0x100-byte page is marked dirty
  (`param_page_dirty` → bitmap at `0x200011DA+4`), which is what schedules the EEPROM commit
  (`param_change_hook`, `0x1BA58`).
* Reply on success: `02 '0' 03`; **no reply means the frame was rejected** (bad hex digit,
  bad checksum, or the write-enable bit at `0x200008E8` set). There is no negative ack.
* Proven on the board (`tmp\writecand.ps1`): `8000E15A3B` sets `LCDContrast` (`0x000E1`) to
  `0x5A`; the doc's old 11-character layout `83000E15A3B` is dropped silently.
* **Spare area can be used to store a serial** (measured 2026-12-29 09:37): `0x3E0..0x3E7` read
  all zeros and accepted `41 42 43 44 45 46 47 48` with `8003E04124` … `8003E74832`; the block then
  read back `4142434445464748` and identify / other reads kept working.  Zero (unused) zones in the
  parameter page: `0x250–0x2FF`, `0x380–0x3CF`, `0x3E0–0x3EF`, `0x0F0–0x0FF`.  Do **not** treat the
  gaps of `iCan.vpc` as free: `0x110–0x1FF` is a 64-entry level table and `0x300–0x377` the fault
  history.  Addresses `>= 0x3F0` take a separate branch in the handler, keep clear of them.
  The GUI exposes the block as **`/api/serial`** (`GET` reads it, `?v=123456` writes up to 8
  characters, zero padded); writing `123456` reads back hex `3132333435360000`.  A single write can
  be lost if it is the first frame on a freshly opened socket (measured: byte 0 kept the old value
  once) - write, read back, repeat if needed.
  **Survives a power cycle (verified 2026-12-29 10:00):** after the board was powered off and on,
  `/api/serial` still read `hex 3132333435360000` / `serial 123456`, so the page really went to
  EEPROM through `param_change_hook`.

### 14.1b A parameter change is invisible on CAN

The obvious experiment, change a parameter over serial while sniffing CAN with the SLCAN
dongle, was run on 2026-11-03 (`tmp\sertrace2.ps1`, log `tmp\sertrace2.txt`):

| phase | frames seen |
|---|---|
| 3 s before the write | 19 frames, 8 identifiers |
| `LCDContrast` 0x45 -> 0x5A, 6 s after | 37 frames, same identifiers, **same payloads** |
| written back to 0x45, 2 s | 18 frames, same identifiers, same payloads |

The bus carries a fixed periodic status stream (the same ID+payload cycle every ~2 s, plus a
counter in `0x03D`). No frame carries the written value and no new identifier appears, so the
parameter image is **not** mirrored on CAN. Any CAN access to parameters has to be a
request/response exchange (the `0xF0..0xFF` transfer engine), never passive sniffing.

### 14.2 `'4'` — packed 32-bit record

```c
/* 0x14DD8; the request arm first requires buf[0x14] == 3 */
u32 v = (bcd(&buf[5]) + 100 * bcd(&buf[3])) << 20   /* 12 bits, 4-digit BCD */
      |  bcd(&buf[7])  << 16                        /*  4 bits */
      |  bcd(&buf[9])  << 11                        /*  5 bits */
      |  bcd(&buf[0xB]) << 6                        /*  5 bits */
      |  bcd(&buf[0xD]);                            /*  6 bits */
*(u32 *)0x200008EC = v;
*(u8  *)0x200008F0 = bcd(&buf[0xF]);
```

Exactly 32 bits (12+4+5+5+6), so `'4'` carries **six BCD pairs plus one raw byte**; the fields at
`buf[3]`/`buf[5]` are combined as `hi*100 + lo`, i.e. a four-digit BCD number (date/time or a
setpoint). Reply: `02 '0' 03`.

### 14.3 The other "filler" opcodes are real reads

* `'1'` is **not** a scratch/probe frame: `0x14A8E` (`mem_fill`) packs 16 bytes out of ~20 globals
  (mode, node address, flags, counters, analogue values) and `'1'` hex-encodes that record. It is
  the "read the device state block" command.
* `'2'` is `'3'` restricted to **2 bytes** (`0x14DD0` forces the length to 2), hence len `0x06`.

Both were previously described as "variant / scratch"; the decompiler settles them.


---

## 15. The second serial port (UART2) and how to tap either one

The board runs **two** polled UARTs, both 9600 8N1 with the framing of §2
(`0x1F51A` / `0x1F546`): UART1 `0x4000D000` is the link documented above, UART2 `0x4000E000`
is only served by `serial_rx_poll_ports` (`0x148FC`) and nothing in the vendor files says
what is wired to it. A physical tool with its own display, if it talks to the controller at
all, talks there — or on CAN, which cannot carry wording (§14.1b).

`tools\ican-tap.ps1` listens on a port and **never transmits**, so it cannot change a
parameter or disturb a tool that is already talking:

```powershell
powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Port COM2 -Seconds 300
powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Replay tools\out\ican-tap.log
powershell -ExecutionPolicy Bypass -File tools\ican-tap.ps1 -Selftest
```

Each frame is decoded with the opcode table of §13 (`'0'` ack, `'1'` status record, `'2'` read
2 B, `'3'` read 16 B, `'4'` packed record, `'5'` identify, `'8'` write byte, `'B'` history)
and the summary answers the question directly:

| summary line | meaning |
|---|---|
| `frames 0` + `PORT SILENT` | nothing is transmitted on that pair: wrong port, the partner only answers when polled, or the tap sits on the pair the PC already drives |
| `TEXT ON THIS PORT: n` | printable text crosses that port — the only way wording can reach a display, so the menu labels/descriptions are capturable there |
| `ABOVE 0x01FFF: …` | the other side is asking for an address the firmware does not serve as RAM; a protocol variant, not a read §3 implements |

Measured on this bench (2026-11-05): a tap on **COM1** with the board powered but idle
returns **0 bytes** (`tools\out\ican-tap-com1.log`), which is exactly what §1 predicts — the
link is strictly request/response and no master was driving it. A tap is only informative
while VisuPC, the GUI or the tool is actually using the line: start the capture first, then
operate the display.

The decoder itself is covered without hardware: `tools\out\tap-synthetic.log` (fixture) and
`tap-replay.txt` (expected decode) exercise every opcode plus the text detector via
`-Replay`. Start long captures from a normal terminal window — a background job launched from
an automation shell can be reaped mid-run.

