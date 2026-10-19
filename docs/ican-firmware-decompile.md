# iCAN firmware — decompiled map (`VERJEN 4.23\iCan.hex`)

Status: **image decoded, serial stack identified, parameter↔code cross-reference built.**
This is the firmware that was previously believed unreachable (`docs\ican-firmware.md`);
it was sitting in the project all along as an Intel-HEX file.

| | |
|---|---|
| Source | `VERJEN 4.23\iCan.hex` (498 414 B, 11 073 records) |
| Image | **262 144 B** (0x40000), flat binary `tools\out\ican-fw.bin` |
| Core | ARM **Cortex-M**, Thumb-2 (initial SP `0x20005340`, reset vector `0x101`) |
| Entry | `0x0000010D` (hex record type 05) |
| Build banner (inside image) | `ICAN-V4.23 190130` and `ECAN-V4.23 190130` |
| Board under test | reports `ICAN-V4.29 191025` → **same firmware family, later build** |

> Everything marked **[verified]** was read directly out of the disassembly of this image.
> Items marked *[inferred]* are structural guesses that the code supports but that were not
> single-stepped.

---

## 1. What the two files in `VERJEN 4.23` actually are

| File | Reality |
|---|---|
| `iCan.hex` | **the firmware**: Intel-HEX, Cortex-M, this document |
| `iCan.lg` | *not* a compiler listing / map file. It is the **language resource blob** (all UI strings in FR/EN/DE/NL/IT/ES/PT/RO/TR, plus the parameter help texts). The firmware itself contains the literal string `@ican.lg` (0x1F077) and `ican.hex` (0x1F053): VisuPC writes/reads these names when updating a board, and the device uses `.lg` for the texts it sends to the PC. |

### Image layout (from the HEX record coverage)

| Range | Size | Content |
|---|---|---|
| `0x00000–0x000FF` | 256 B | vector table (64 entries; unused ones point at `0x107`) |
| `0x00100–0x1FFFF` | ~128 KB | **code** (entropy 6.2–7.0, 53 093 instructions) |
| `0x1F000–0x1F0A0` | – | string/response pool used by the serial layer |
| `0x20000–0x25FFF` | 24 KB | data tables (low entropy), incl. response frames |
| `0x26000–0x2727B` | – | string tables (`0123456789ABCDEF`, version frames, …) |
| `0x37C00–0x3BA3F` | 15.9 KB | `.lg`-style text/offset table (16-bit string offsets at `0x37C00`) |
| `0x3FC00–0x3FF27` | 808 B | secondary code block |
| `0x3FFE0–0x3FFFF` | 32 B | boot tail (`10 B5 00 28 …`) |

The large `0xFF` gap `0x2727C–0x37BFF` and the empty `0x3BA40–0x3FBFF` are simply not programmed.

---

## 2. Target hardware [verified]

Peripheral literals found in the code identify a **TI Stellaris/Tiva (Cortex-M)**

| Address | Peripheral | Refs |
|---|---|---|
| `0x400FE000` | SYSCTL | 3 |
| `0x40004000 … 0x40008000` | GPIO A…E | 33 |
| `0x40024000 / 0x40025000 / 0x40026000 / 0x40027000` | GPIO E/F/G/H | 24 |
| `0x4000D000` | **UART1** | 3 |
| `0x4000E000` | **UART2** | 3 |
| `0x40030000` | Timer0 | 10 |
| `0x40038000` | ADC | 2 |
| `0x40040000 / 0x40041000` | CAN0 / CAN1 | 14 |
| `0x40008000` | SSI0 | 17 |

The two serial ports are therefore **UART1 (`0x4000D000`) and UART2 (`0x4000E000`)** —
both are polled by the same task; only one is normally wired to the DB9.

**9600 8N1 is hard-coded** [verified] in the port setup at `0x1F51A` / `0x1F546`:

```asm
1F516:  movs r3, #0x60        ; divider   (96)
1F518:  mov  r2, #0x2580      ; 9600 baud
1F51A:  ldr  r0, [pc]         ; = 0x4000D000   (UART1)
1F51C:  bl   0x208B2          ; uart_setup(base, baud, divider)
...
1F544:  mov  r2, #0x2580      ; 9600
1F546:  ldr  r0, [pc]         ; = 0x4000E000   (UART2)
1F548:  bl   0x208B2
```


---

## 3. The serial stack — function by function

All addresses below are **file offsets = flash addresses** (image is linked at 0).
They are also listed in `tools\out\ican-fw.named.csv` for machine use.

```
main loop
  └─ 0x15124  serial_task()                     poll both UARTs, run/answer one command per pass
       ├─ 0x149A4  helper, called first each pass (not yet identified)
       ├─ 0x148FC  serial_rx_poll_ports()        byte state machine, STX/ETX framing
       │     ├─ 0x1490C  uart1_read_wrap()   ldr r0,=0x4000D000 ; bl 0x15412
       │     ├─ 0x14942  uart2_read_wrap()   ldr r0,=0x4000E000 ; bl 0x15412
       │     └─ 0x15412  uart_read_byte(port,&c) -> bool
       └─ 0x14C02  ican_exec_command(buf, lenPtr*, internalFlag)   <-- THE DISPATCHER
             ├─ 0x14A04  hex_to_bin(src,dst,n)     '0'-'9','A'-'F' only, returns 1 on bad char
             ├─ 0x14A62  bin_to_hex(src,dst,n)     table 0x26462 = "0123456789ABCDEF"
             ├─ 0x14A8E  mem_fill(dst,n)           NOT a memset - packs 16 status bytes from ~20 globals
             ├─ 0x14BEC  bcd2_to_byte(p)           (p[0]-'0')*10 + (p[1]-'0')
             ├─ 0x14D62  cmd_read_copy16
             ├─ 0x14D8A  cmd_read_hex16
             ├─ 0x14DD8  cmd_write_packed32
             ├─ 0x14EAC  cmd_read_block          (misnomer: this is the '8' single-byte write)
             ├─ 0x14FB8  cmd_read_history
             └─ 0x150FE  cmd_ack
```

### 3.1 RX framing — `0x148FC` [verified]

```c
for (port = UART1, UART2) {
  if (!(port->flag & 1)) {                       // 0x20000A69 / 0x20000A71
    if (uart_read_byte(port->base, &c)) {
      if (c == 0x02) { ... }                     // STX : (re)start, pointer reset
      else if (c == 0x03) { ... }                // ETX : end of frame -> set "ready" bit
      else { *port->wrPtr++ = c; }               // otherwise append
    }
  }
}
```
Buffers live **inside the parameter/variable RAM**:
`0x20001D8F` (port 1) and `0x20001E5C` (port 2), i.e. serial addresses `0x1D8F` / `0x1E5C`.
Write pointers are `0x20000A6C` / `0x20000A74`, flags `0x20000A69` / `0x20000A71`.

### 3.2 Dispatcher — `0x14C02` [verified]

```c
u8 *ican_exec_command(u8 *buf, u8 *lenOut, int internal)
{
    u8 cmd = internal ? "0123456789ABCDEF"[buf[0] >> 4] : buf[1];   // 0x14C0E..0x14C1C
    u32 addr = 0;                                                   // sp+0x18
    switch (cmd) {
    case '0': goto ack;      // 0x150FE
    case '1': goto h1;       // 0x14C86
    case '2': case '3': goto read;     // 0x14CB0
    case '4': goto write32;  // 0x14DD8
    case '5': goto identify; // 0x14C66
    case '8': goto write8;   // 0x14EAC  single-byte write, 8-bit checksum
    case 'B': goto history;  // 0x14FB8
    }
    if (lenOut) *lenOut = 0;
    return NULL;
}
```

The hex digit is taken from `buf[1]`, and **`buf[0]` is the received STX (0x02)** — the reply
reuses that byte, so a reply is `STX … ETX` with no other prologue.
`lenOut` (when non-NULL) receives the **total reply length including both framing bytes**.

Divider 96 with 16× oversampling gives 96 × 16 × 9600 = **14.7456 MHz** UART clock,
the classic 14.7456 MHz crystal — consistent with a Stellaris part.


### 3.3 `serial_secondary_task` (`0x152DA`) is a CAN telegram builder, not a serial task [verified]

Despite the name it never touches a UART. It packs a status frame out of a queue:

```c
*dlc = 0;
if ((flag & 0x40) && ((flag & 0x8) >> 3) == port) {   /* port gate */
    buf[0] = (flag & 4) << 5 | (flag >> 4);           /* bit7 = event, low nibble = state */
    flag &= ~4;
    if (flag & 1)   buf[0] |= 0x20;                   /* "data pending" */
    if (drain < 3)  drain++;                          /* up to 3 drain rounds */
    buf[1] = counter;                                 /* 8-bit rolling counter */
    while (n < 6 && len) { buf[2 + n] = queue[head++]; n++; len--; }
    if (!len) { buf[0] |= 0x40; flag &= ~2; }         /* "transfer complete" */
    *dlc = n + 2;                                     /* 2 header bytes + payload */
    *id  = port ? (id_base - 1) | 0x280 : 0xF8;       /* 0xF8 = this node */
}
```

So the `0x28x` status frames are built here (2 header bytes + up to 6 payload bytes) and `0xF8` is
the first node's own identifier. The queue lives at `0x20001DC0`.

---

## 4. Command set as implemented by this build

| Char | Handler | Behaviour | Reply (from `lenOut`) |
|---|---|---|---|
| `'0'` | `0x150FE` | handshake / "are you there" | writes `02 '0' '0' 03`, len `4` [verified] |
| `'1'` | `0x14C86` | **read the 16-byte status record**: `0x14A8E` fills `sp+0x..` from ~20 globals, then `bin_to_hex(record, buf+1, 16)` + ETX | **`0x22` = 34** [verified in decompiled C] |
| `'2'` | `0x14CB0` | same entry as `'3'` but the count is forced to **2** | **`0x06` = 6** [verified in decompiled C] |
| `'3'` | `0x14CB0` | **read 16 bytes** of `0x20000000+addr`, hex-encode to 32 chars, append ETX | **`0x22` = 34** = STX+32+ETX [verified] |
| `'4'` | `0x14DD8` | **write packed 32-bit** value to `0x200008EC`, one byte to `0x200008F0`; 6 BCD pairs packed at bit 20 / 16 / 11 / 6 / 0 | `02 '0' 03` [verified in decompiled C] |
| `'5'` | `0x14C66` | **identify**: returns pointer `*(u32*)0x20000A58`, sets flag `*(u8*)0x2000111C = 3` | **`0x13` = 19** = STX+17+ETX [verified] |
| `'8'` | `0x14EAC` | **write one byte**: addr hi/lo + data + additive checksum → `param_page_dirty()` | `02 '1' 03` / `02 '2' 03` [verified in decompiled C] |
| `'B'` | `0x14FB8` | **read record history**: 7 × 21-byte records selected by a bitmask, optional 19-byte hex block | variable |

`'4'` and `'8'` are now **proven** — the full arithmetic is in `tools\out\ghidra\iCan.decompiled.c`
and is reproduced in §4.3. `'B'` is decoded structurally (record size 21 = `0x15`, bitmask-driven
selection, optional 19-byte `bin_to_hex` block) but not yet exercised against the PC tool.

### 4.1 Address parsing (why the PC sends 5 hex digits) [verified]

```asm
14D8A:  movs r2,#1
14D8C:  adds r1,r1,#1        ; &addr.hi
14D8E:  adds r0,r4,#3        ; buf+3
14D90:  bl   0x14A04         ; hex_to_bin(buf+3, &addr.hi, 1)   -> 2 chars -> 1 byte
14D9A:  movs r2,#1
14D9C:  adds r1,sp,#0x18     ; &addr.lo
14D9E:  adds r0,r4,#5        ; buf+5
14DA0:  bl   0x14A04         ; hex_to_bin(buf+5, &addr.lo, 1)
```

So the frame is `STX '3' d a b c d ETX` where only **4** digits are actually decoded
(`buf[3..6]`); the leading digit at `buf[2]` is ignored, which is why VisuPC always sends a
leading `0` (`"00800"` → address `0x0800`). A new interface must keep that leading `0`.

`hex_to_bin` accepts **only uppercase** `A`–`F` (`sub #0x41`, `cmp #5` at `0x14A18`).
Sending lowercase silently fails the address decode → **always transmit uppercase hex**.

### 4.2 The read path end-to-end [verified]

```c
// 0x14D8A, command '3'
hex_to_bin(buf+3, &addr_hi, 1);
hex_to_bin(buf+5, &addr_lo, 1);
if (buf[1] == '2') { ... }                    // 0x14DAA / 0x14DD0
p = bin_to_hex((u8*)(0x20000000 + addr), buf+1, 16);   // 32 chars written at buf[1]
*p = 0x03;                                    // ETX at buf[33]   (0x14DBC: strh sl,[r0])
*lenOut = 0x22;                               // 34 bytes total   (0x14DC8)
return buf;                                   // buf[0] still holds the received STX
```

That is precisely the 32-hex-char answer captured from the live board.

### 4.3 The two write commands, decoded [verified]

Both bodies were read out of `tools\out\ghidra\iCan.decompiled.c`. The frame offsets are relative
to the receive buffer, whose `buf[0]` is the received `STX`.

`'8'` — **single byte, additive checksum** (`0x14EAC`, request direction):

```c
hex_to_bin(&buf[3], &addrHi, 1);        /* 2 hex chars each */
hex_to_bin(&buf[5], &addrLo, 1);
hex_to_bin(&buf[7], &data,   1);
hex_to_bin(&buf[9], &cksum,  1);
if (((addrHi + addrLo + data) & 0xFF) != cksum) return NULL;   /* no reply at all */
*(u8 *)(0x20000000 + (addrHi << 8 | addrLo)) = data;
param_page_dirty(ptr, 1, 0);            /* 0x1B9DA -> page bitmap, schedules the commit */
```

`02 38 3x AH AL DH CS 03` — the byte at `buf[2]` is skipped exactly like the leading address digit
of `'3'`, so it must stay `0`. Success ⇒ `02 '1' 03`, refusal (address outside `0x000–0x7FF`, or the
write-enable bit 6 tested at `0x1B9DA` is clear) ⇒ `02 '2' 03`.

`'4'` — **packed 32-bit record** (`0x14DD8`; the request arm first checks `buf[0x14] == 3`):

```c
u32 v = (bcd(&buf[5]) + 100 * bcd(&buf[3])) << 20    /* 12 bits, four-digit BCD */
      |  bcd(&buf[7])  << 16                         /*  4 */
      |  bcd(&buf[9])  << 11                         /*  5 */
      |  bcd(&buf[0xB]) << 6                         /*  5 */
      |  bcd(&buf[0xD]);                             /*  6 */
*(u32 *)0x200008EC = v;
*(u8  *)0x200008F0 = bcd(&buf[0xF]);
```

12 + 4 + 5 + 5 + 6 = 32 bits, i.e. **six BCD pairs + one raw byte** per frame. Reply `02 '0' 03`.
The 4-digit top field is the only one wide enough for a date/time or a plain setpoint; the four
small fields are enumerations (0–15, 0–31, 0–31, 0–63).

### 4.4 `'B'` — history records [structural]

The handler clears an `0x80ff` mask cell, then walks bits 0..6 of it: for each set bit it appends the
channel byte and copies **21 bytes** (`0x15`) from `base + channel * 0x15 + index`. If bit 7 of the
mask is set it additionally appends **19 bytes**, hex-encoded with `bin_to_hex(..., 0x13)`, from a
second buffer. The reply starts with `'F'` and carries a status digit.

---

## 4A. The CAN stack (dual bus) [verified]

Located after the serial layer; full description in `docs\ican-can-buses.md`.

| Addr | Name | Role |
|---|---|---|
| `0x1FBAC` | `can_init(base)` | `CTL=INIT`, wait `IF1CRQ.BUSY`, clear objects 1..32 |
| `0x1FB74` | `can_enable(base)` | enable NVIC line, `CTL &= ~INIT` |
| `0x1FAD8` | `can_bitrate_set(base, clock, bitrate)` | writes `CANBIT`/`BRPE`, 19-TQ table at `0x26604` |
| `0x1FDFE` | `can_message_set(base, obj, msg, flags)` | IF2 path, `IF2CRQ = obj` |
| `0x1FC46` | `can_message_get(base, obj, msg, release)` | IF2 path |
| `0x20018` | `can_status_get(base, sel)` | `CTL`/`STS`/`ERR`/`BIT` |
| `0x1FFB0` | `can_reg_read(base+off)` | maps base -> NVIC IRQ 55/56/57, returns the register |
| `0x18A26` | `can_v_task` | CAN0 (vertical) poll: `ERR` handling, `CAN1..23` walk |
| `0x182F2` | `can_v_dispatch(id, len, data)` | V frames `0x13`..`0x19`, `0x280`, `0x290` |
| `0x199F0` | `can_h_task` | CAN1 (horizontal) poll, node addressing |
| `0x199F0`/`0x19F30` | `can_h_dispatch` | class switch on `id & 0xFF0` (incl. `0x40..0x7F -> 0x3A0` alias) |
| `0x19084` | `can_bus1_bus2_service` | queues `0x101`/`0x102` and `0x201`/`0x202` |
| `0x1A474` | `can_bus_task` | calls `can_v_task` + the CAN-H task, builds the 0x300/0x310/0x380 frames |

Init happens in `sub_1F25E` at `0x1F5F8..0x1F702`: both controllers, 100 kbit/s (`0x186A0`),
23 message objects each. Node records are 106 bytes (`0x35*2`) in the bus image at
`0x20001434`.

---

## 5. Address space, as seen by the firmware [verified]

* `serial address A` ⇒ RAM `0x20000000 + A` (`ldr r5,=0x20000000 ; add r0,r5` at `0x14D66`).
* `%Parametres` `0x000–0x7FF` — page-granular "dirty" bookkeeping exists for this range only:
  `0x1B9DA` computes `offset = ptr - 0x20000000`, rejects `offset >= 0x800`, then sets bits in a
  page bitmap at `0x200011DA+4` (`page = offset >> 8`). So **the first 2 KB are the persisted
  parameter area** (2 × 8 pages).
* `%Variables` `0x800–0x1BFF` — plain RAM, no persistence bitmap.
* `0x1C00–0x1FFF` — internal RAM also reachable over the wire: command buffers at `0x1D8F` /
  `0x1E5C`, history base `0x1CE9`.
* Reading above `0x1FFF` still "works" on the wire (the handler does no bounds check) but returns
  whatever RAM happens to hold — that is the high-entropy junk documented in
  `ican-serial-protocol.md` §6. **Do not use it.**

### 5.1 How a written parameter reaches EEPROM [verified in decompiled C]

`param_page_dirty` (`0x1B9DA`) is the gate, `param_change_hook` (`0x1BA58`) is the engine:

```c
/* 0x1B9DA  param_page_dirty(ptr, len, mode) -> 0 = refused, 1 = queued
   `state` is the 0x200011DA block used by the commit engine                    */
off = (u32)ptr - 0x20000000;
if (off >= 0x800) return 0;                       // only %Parametres is persisted
if (!(*write_enable & 0x40)) return 0;            // bit 6 = "writes enabled"
for (page = off >> 8; page <= (off + len - 1) >> 8; page++)
    state->bitmap |= 1 << page;                   // ushort at state+4 (0x200011DE)
state->delay = mode ? 0 : 2;                      // state+2
state->tick  = 10;                                // state+3, restarted per page
```

```c
/* 0x1BA58  param_change_hook(), called from the slow task */
if ((*0x20000800 & 0x7F) == 99 && state != 99) {  // "reset/reload" command
    sub_1BA26();  config_apply(0);
}
state = *0x20000800 & 0x7F;
if (bitmap != 0 && !busy) {
    page = first set bit;                          // lowest dirty page
    ok = sub_1B958(page * 0x100, 0x100, 0x20000000 + page * 0x100, 0);  // program + verify
    if (!ok) { error(99); }                        // retried
    else { bitmap &= ~(1 << page); timeout = 10; } // 10 ticks of settle time per page
}
```

So writes are **batched**: `'8'` and `'4'` only set page bits, a background state machine programs
one 0x100-byte page at a time and retries on failure. That is why a parameter change is visible on
the wire immediately but survives power-off only a few hundred ms later.

---


## 6. Where the identity string comes from [verified]

The 4.23 build stores a **complete, pre-framed reply** in flash:

```
0x26FEF: 00 00
0x26FF1: 02 "ICAN-V4.23 190130" 03        <- 19 bytes, already STX…ETX
0x27005: 02 "ECAN-V4.23 190130" 03
```

and a pointer to it lives in a data cell:

```
0x25FF8: .word 0x00026FF1
```

which is loaded by the identify code (`ldr r?,[pc]` → `0x00025FF8` at `0x8C54, 0x8DDA, 0x8DFE,
0x8E4C, 0x8E86`). Command `'5'` returns `*(u32*)0x20000A58` with length 19 — 19 = 2 + 17, i.e.
**length includes STX and ETX**, which confirms the `0x22` = 34 for the 32-char read reply.

A second, *template* frame exists at `0x1F034`:

```
0x1F034: 02 "ICAN-V#.## ******" 03
```

used when the banner is patched at run time (the `#` characters are digits). Your board answers
`ICAN-V4.29 191025`, so it was built from this template with 4.29 / 191025.

> Note on string cross-references: almost no string in this image is referenced **directly** by
> code. Strings are indexed through pointer tables (`0x25FF8` → banner, `0x37C00` → 16-bit offset
> table for the language blob), which is why `ican-fw.xref.txt` has only three entries while
> `ican-fw.strings.txt` lists 585 strings.


---

## 7. Parameter ↔ firmware function map

`tools\disasm\map_params.js` walks all 427 parameters of `ican-defs.csv`, looks for
`0x20000000 + address` **and** for base-register-relative accesses (`ldr r4,=0x20000000+base`
followed by `[r4,#off]`), and resolves the hitting code address to a function.
Result: **`tools\out\ican-fw-param-xref.csv`**

```
params: 427   RAM literal refs: 3538   matched refs: 1723
params with firmware refs: 125
```

| Addr | Name | Refs | Functions that touch it |
|---|---|---|---|
| `00800` | `DEFAUT` (current fault) | 73 | `sub_003B2 sub_00A50 sub_018CA sub_021C8 sub_02318 sub_0289A sub_02EAC sub_03A04 sub_04266 sub_048AA …` (33 functions) |
| `00814` | `SELECT` | 79 | `sub_00A50 sub_018CA sub_02318 sub_0289A sub_0A160 sub_0B572 sub_0E506 sub_170E8 sub_18A26 sub_1AA2C …` |
| `00826` | `MODE` | 73 | `sub_003B2 sub_00A50 sub_018CA sub_021C8 sub_02318 sub_0E506 sub_170E8 sub_19084 …` |
| `00069` | `NIVSUP` (top level) | 74 | `sub_00A50 sub_01294 sub_018CA sub_0289A …` |
| `00068` | `NIVINF` | 61 | same family as `NIVSUP` |
| `00004` | `PASBANDE` | 6 | `sub_089BA sub_092E6 sub_0AC92` |
| `00002` | `NIVPRIN` | 30 | `sub_02DD2 sub_04266 sub_048AA sub_05EC8 sub_08068 sub_089BA …` |
| `0000B` | `TPV` | 6 | `sub_05066 sub_0564E sub_09BFA sub_0B626` |
| `00828` | `DATE` | 1 | `sub_1AFD0` |

Useful derived facts:

* `0x800` (`DEFAUT`) is read by 33 functions — it is the global fault latch, exactly as the
  64-fault table decoded earlier implies.
* `0x69`/`0x68` (`NIVSUP`/`NIVINF`) are read by the same code that handles `DEFAUT`/`MODE`:
  the motion supervisor (`sub_00A50`, `sub_018CA`, `sub_02318`) is the central consumer.
* `sub_089BA` touches `PASBANDE`/`NIVPRIN` and is called from the `'0'` handshake handler
  (`0x15104`) and from the parameter-change hook at `0x1BA8C` → it is the **"apply/recompute
  configuration"** routine.
* Only 125 of 427 parameters get a *static* hit. The rest are reached through **computed
  pointers** (per-floor arrays such as `MONTEES11` at `0x848` + 16·floor, `ORDRES21` at `0x860`,
  and the `0x1CE9` 21-byte history records). That is a limit of static analysis, not of the map:
  the wire protocol still exposes them at their fixed addresses.

### 7.1 The firmware's own name table [verified structure]

The 125 above is a *static-pointer* count. Independently of VisuPC, the image carries its own
190-entry descriptor table — names at `0x26710`, records at `0x212D4` (name → RAM address →
width → bit offset → decimals → limit → unit), id index at `0x22D8C`, read by the getter
`sub_1E87E(id, elem)`. The whole map collapses to one rule:

```text
RAM address = 0x20000000 + <the 5-digit address used everywhere in this document>
```

so a `0x2000xxxx` literal in `iCan.readable.c` can be named even where the function map above
has no hit. `docs\ican-parameter-map.md` §8 gives the record layout, the accessor and the join
with `iCan.vpc` (61 exact, 25 bit-level, 6 conflicting, 11 firmware-only); the decoded table is
`tools\out\ican-fw-nametable.csv`, rebuilt by `tools\fw-nametable.ps1`. That join is now applied
to the decompile: `name-ram-symbols.ps1` prints 42 of the RAM cells the export touches under the
name the firmware uses (`RAM_00000002` → `NIVPRIN`, `RAM_00000000` → `NBNIV`), and only leaves
`RAM_xxxxxxxx` where the byte is split between several records (§8.5).

---

## 8. Reproducing this

```powershell
# 1. Intel-HEX -> flat image + segment report
powershell -File tools\hex2bin.ps1 -Path "VERJEN 4.23\iCan.hex" `
    -OutBin tools\out\ican-fw.bin -OutReport tools\out\ican-fw-hex2bin.txt

# 2. Function recovery + annotated listing (capstone-wasm)
cd tools\disasm ; node ican.js        # -> ican-fw.dis, ican-fw.functions.csv, ican-fw.calls.txt
node findlit.js                       # -> ican-fw.literals.csv (4567 PC-relative loads)
node linear.js 100 20000              # -> ican-fw.linear.dis (53093 insns, whole code area)

# 3. Parameter cross-reference
node map_params2.js                   # -> ican-fw-regxref.csv
node map_params.js                    # -> ican-fw-param-xref.csv

# 4. Look at a single function / address
powershell -File tools\show_dis.ps1 -Addr 14C3E -Before 70 -After 120 `
    -Dis tools\out\ican-fw.linear.dis
```

`tools\disasm\install.cmd` reinstalls `capstone-wasm` (needs network once).

### Ghidra project with the recovered names

The same 37 names can be applied to a real Ghidra database, so the automatic analysis
(and the decompiler) uses them. Ghidra **12.1.4** plus a JDK 21 is installed portably by
`tools\ghidra\install-ghidra.ps1` (no admin, no PATH change):

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\install-ghidra.ps1
powershell -ExecutionPolicy Bypass -File tools\ghidra\run-headless.ps1 -KeepProject
powershell -ExecutionPolicy Bypass -File tools\ghidra\run-headless.ps1 `
    -Process iCan.hex -NoAnalysis -ScriptName IcanVerifyNames.java
```

Result on this image (import `Intel Hex` loader, language `ARM:LE:32:Cortex`, 77 s analysis):

```text
iCan: created 32 KB RAM block at 0x20000000
iCan: 37 names -> 26 function(s) renamed, 11 label(s), 0 problem(s)
iCan: verify 37/37 ok, 0 mismatch, 0 missing
```

The 11 entries that became labels rather than functions are the sub-entry points that
Ghidra's analysis folded into an enclosing function body — exactly the cases
`ican-fw.named.csv` documents as "inside a larger block":

| Address | Name | Enclosing construct |
|---|---|---|
| `0x1490C` / `0x14942` | `uart1_read_wrap` / `uart2_read_wrap` | inside `serial_rx_poll_ports` (`0x148FC`) |
| `0x14D62` … `0x150FE` | `cmd_read_copy16`, `cmd_read_hex16`, `cmd_write_packed32`, `cmd_read_block`, `cmd_read_history`, `cmd_ack` | `switch` arms of `ican_exec_command` (`0x14C02`) |
| `0x151FC` | `serial_task_cont` | second half of `serial_task` (`0x15124`) |
| `0x19084` | `can_bus_service_v` | called block inside the CAN-V task |
| `0x1A474` | `can_bus_task` | inside the function that starts at `0x1A450` |

The project is kept at `D:\tools\ghidra_projects\iCan` (`iCan.gpr`, open it with
`ghidraRun.bat`), logs in `tools\out\ghidra\`. Re-generate the scripts after editing the
CSV with `node tools\ghidra\gen_scripts.js`; `tools\ghidra\check-compile.ps1` compiles
them against the installed Ghidra jars in about a second.

The project is reproducible: if it is lost — or the image changes — `export-decomp.ps1
-Reimport` rebuilds it from `iCan.hex` + the CSV (import, analysis, naming, export) in
about two minutes. A CSV edit alone does **not** need a rebuild; re-applying the names to
the existing database takes ~40 s. Both paths, plus the "do not close the terminal
mid-run" warning, are in `tools\ghidra\README.md` → *Rebuilding the project*.

### Decompiler output (real C)

`tools\ghidra\export-decomp.ps1` runs `IcanExportDecomp.java` on that project and writes
Ghidra's decompiler output to **`tools\out\ghidra\iCan.decompiled.c`** (~140 KB):

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\export-decomp.ps1
#   -Out <path>    write elsewhere
#   -Reimport      rebuild the Ghidra project first
```

```text
iCan: ok      00014c02 ican_exec_command
iCan: skip    0x151FC serial_task_cont (no function)
iCan: wrote ...\tools\out\ghidra\iCan.decompiled.c  (27 decompiled, 0 failed, 1 address(es) with no function)
```

27 of the 37 names are function entry points and decompile cleanly; the file is grouped by
enclosing function with the CSV address/name/confidence/evidence above each body, and the
recovered names appear inside the code too (`ican_exec_command` calls `bcd2_to_byte`,
`hex_to_bin`, `bin_to_hex`, …). `0x151FC serial_task_cont` is the only address with no C:
it is a label outside every recovered function body (`serial_task`'s body stops before it).
Everything else that ended up a label shows up as comments inside its enclosing function.

The export is **not** directly readable, and that is not damage: every RAM access is written as
`*DAT_0000xxxx`, where `xxxx` is the address of a **literal-pool slot** rather than of the
variable. `tools\ghidra\name-ram-symbols.ps1` resolves all 355 placeholders through
`ican-fw.literals.csv` (351 hit) and writes **`tools\out\ghidra\iCan.readable.c`**, in which the
same two lines read `RAM_000011DA` and `NBNIV` (`RAM_xxxxxxxx` is the address `0x20000000 +
0xXXXXXXXX`; the `*` in front reads it, and a name stands for that address just the same).
Where the firmware's own descriptor table names that cell as a whole byte, the identifier is the
one the ROM uses — 42 cells in this export (`NIVPRIN`, `NBNIV`, `Pos`, `Def`, `TPV`, …) — and
`RAM_xxxxxxxx` remains only for unnamed cells and for bytes split into bit-fields:

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\name-ram-symbols.ps1
```

The decoder, the RAM map, the call graph that survives the import, and the algorithms in
reimplementable form are in **[`ican-core-structure.md`](ican-core-structure.md)**.

### Deliverables

| File | Content |
|---|---|
| `tools\out\ican-fw.bin` | 256 KB flat image |
| `tools\out\ican-fw.dis` | 359 recovered functions, annotated (string refs, calls, pool values) |
| `tools\out\ican-fw.linear.dis` | 53 093 instructions, whole code area, no filtering |
| `tools\out\ican-fw.functions.csv` | function table (name, range, size, insns, string refs, origin) |
| `tools\out\ican-fw.calls.txt` | call graph |
| `tools\out\ican-fw.literals.csv` | every `ldr [pc]` / `adr` with resolved value |
| `tools\out\ican-fw.strings.txt` | 585 strings with addresses |
| `tools\out\ican-fw.xref.txt` | direct string → function refs (only 3: most strings are reached through pointer tables such as `0x25FF8`) |
| `tools\out\ican-fw-param-xref.csv` | **parameter → firmware functions** |
| `tools\out\ican-fw.named.csv` | hand-verified names for the serial stack |
| `tools\out\ican-serial.pseudo.c` | pseudo-C reconstruction of the whole serial stack |
| `tools\out\ghidra\iCan.decompiled.c` | **Ghidra decompiler output** for the 27 recovered functions (real C, names applied) |
| `tools\out\ghidra\iCan.readable.c` | the same C with every `DAT_` pool indirection resolved, and the 42 whole-byte cells printed under the firmware's own name (`NIVPRIN`, `NBNIV`, `Pos`, …) instead of `RAM_xxxxxxxx` (see `ican-core-structure.md`) |
| `tools\out\ghidra\iCan.readable.c.symbols.csv` | pool slot → value → replacement → use count for all 355 placeholders; renamed cells read `RAM (named: NIVPRIN)`, packed bytes `RAM (bitfields: MINUTE 0..5, …)` |

---

## 9. Caveats

1. This is a **4.23 (190130)** build; the board runs **4.29 (191025)**. Addresses will have moved —
   re-run the tooling on a 4.29 image before hard-coding any address.
2. Function names are *ours*, derived from behaviour. Only the entries in `ican-fw.named.csv`
   marked `verified` are grounded in read code; the rest are `sub_XXXXX` placeholders.
3. 359 functions were recovered; the linear listing covers 53 093 instructions, so some code is
   only in `ican-fw.linear.dis` (reached indirectly or entered mid-function).
4. `'4'` and `'8'` are decoded from the decompiled C (§4.3) and `'B'` structurally (§4.4),
   but none of the three has been exercised against the PC tool yet.
5. **No write was performed on the hardware** at any point.
