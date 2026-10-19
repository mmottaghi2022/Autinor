# iCAN core structure — reading the decompiled firmware

`docs\ican-firmware-decompile.md` says *what* the firmware does. This file is about the two
questions that document does not answer: **how do you read the C that Ghidra produced**, and
**how is the program actually put together**. It exists because the export is not damaged — it
is *indirect*, and without the decoder below it cannot be read at all.

| | |
|---|---|
| Input | `tools\out\ghidra\iCan.decompiled.c` — 27 functions, 4 398 lines, 140 696 B |
| Provenance | `IcanExportDecomp.java` on Ghidra 12.1.4, project `D:\tools\ghidra_projects\iCan` |
| Decoder | `tools\ghidra\name-ram-symbols.ps1` → `tools\out\ghidra\iCan.readable.c` |
| Evidence base | `tools\out\ican-fw.literals.csv` (2 500+ pool words), `ican-fw.dis`, `ican-fw.named.csv` |

Marking: **[verified]** = read line by line in the code; **[inferred]** = the code supports it
but it was not single-stepped; **[gap]** = not present in the recovered set at all.

---

## 1. The file is not corrupt — it is indirect

### 1.1 First, rule out encoding (done)

```
bytes            140 696
non-ASCII bytes        0
UTF-8 strict decode  OK, no BOM, no NUL
```

If an editor shows mojibake here, the editor guessed the encoding wrong (PowerShell 5.1 writes
`Out-File` as UTF-16 and `Get-Content` without `-Encoding` reads UTF-8 as ANSI); the file itself
is pure ASCII.

### 1.2 `DAT_0000xxxx` is a *literal-pool slot*, not the variable

This is the single reason the export is unreadable. Ghidra could not fold the
`ldr rX,[pc,#n]` load into a symbol, so it printed the address of the **pool word** — and then
dereferenced it, so every RAM access looks like `*DAT_00008edc` where the actual byte lives at
`0x2000009E`.

Proof, straight from `param_page_dirty` (0x1B9DA), whose job is `ptr - 0x20000000`:

```c
iVar1 = DAT_0001bdcc;             /* pool word = 0x200011DA  -> the commit state block */
uVar4 = param_1 - DAT_0001bdc4;   /* pool word = 0x20000000  -> the RAM base           */
if (uVar4 < 0x800) {
  if (-1 < (int)((uint)*DAT_0001bdc8 << 0x19)) return 0;   /* pool word = 0x2000081A */
```

The same function after the substitution:

```c
iVar1 = RAM_000011DA;
uVar4 = param_1 - NBNIV;                  /* NBNIV sits at 0x20000000, so this is ptr - base */
if (uVar4 < 0x800) {
  if (-1 < (int)((uint)*RAM_0000081A << 0x19)) return 0;
```

`RAM_xxxxxxxx` is the **address** `0x20000000 + 0xXXXXXXXX`, and the `*` the decompiler already
printed is what reads the cell, so `*DAT_00008edc` (pool word `0x2000009E`) becomes
`*RAM_0000009E`; a bare `0xXXXXXXXX` means the pool word was a plain constant, not a pointer.
Where the firmware's own name table covers the cell, the name replaces the address — `*NIVPRIN` is
the byte at `0x20000002` — and a name used *without* the star is that address, which is why
`param_1 - NBNIV` is an offset into the parameter area (its base address is `&NBNIV`).
Nothing else is renamed: the substitution *is* the pool value plus a lookup of that value in the
ROM table, which is why the result can be trusted and regenerated.

### 1.3 The other three artefacts

* `param_1`, `param_2` — arguments. Return types are lost (`undefined4` = "4 unknown bytes").
* `uVar3`, `iVar8`, `bVar20`, `pbVar9`, `puVar12` — register-typed temporaries, i.e. *the
  decompiler telling you the register width it inferred*, not names.
* `extraout_r3`, `extraout_r3_00..03` — **a register the decompiler lost in mid-expression.**
  The `'4'` ASCII arm is written entirely in these (see §4.3); never trust that arm's shape.
* `switch` cases in `config_apply` have no `break`, so they fall through. Whether that is
  genuine fall-through or jump-table reconstruction, the C cannot tell you — read it as
  "reached, then continues into the next case".

### 1.4 Fix it mechanically

```powershell
cd D:\Projects\Autinor
powershell -ExecutionPolicy Bypass -File tools\ghidra\name-ram-symbols.ps1
#   symbols  : 355 distinct, 351 resolved
#   named    : 63 ROM names available, 42 RAM cell(s) renamed, 73 bit-field address(es) annotated
#   rewrote  : 684 occurrences, 7 left as DAT_ (unresolved)
#   output   : ...\tools\out\ghidra\iCan.readable.c
#   table    : ...\iCan.readable.c.symbols.csv
```

The 4 that do not resolve stay as `DAT_` (`DAT_00000144`, `DAT_00002710`, `DAT_00018bc8`,
`DAT_0100002c` — 7 occurrences in total): they are read through a register, not a pool word, so
the table cannot see them. Everything else — every RAM access in all 27 functions — is now an
explicit address. (One of the four is explained in §6.3: `DAT_00000144` is a *table header word*,
not a pointer at all.)

### 1.5 `code *UNRECOVERED_JUMPTABLE;` — the decompiler admitting it lost a branch

It occurs exactly twice, and only in the boot code (`0x106` and its `0x114` twin, see §3.1). It is
**not a symbol from the firmware**: it is a local variable the decompiler invents when it meets an
indirect branch it cannot resolve. The two `WARNING` comments above it name the step that failed:

```c
code *UNRECOVERED_JUMPTABLE;        /* invented: "the target of 0x13E bx r3"        */
...
/* the decompiler rebuilt the table walk out of the constants 0x26FEC / 0x2702C, so the
   "+0x14c" below is its own bookkeeping — you will not find that instruction in the .dis */
UNRECOVERED_JUMPTABLE = *(code **)(iVar1 + 0x14c);
if (((uint)UNRECOVERED_JUMPTABLE & 1) != 0) {
    UNRECOVERED_JUMPTABLE = (code *)(iVar2 - (int)UNRECOVERED_JUMPTABLE);
}
/* WARNING: Could not recover jumptable at 0x0000013e. Too many branches */
/* WARNING: Treating indirect jump as call */
(*UNRECOVERED_JUMPTABLE)(*puVar3, ...);
```

* **jumptable recovery** is the pass that enumerates `switch` targets. For `bx rN`, the target must
  be forward-propagated from a finite set of constants; here it is fetched from a record the code is
  walking, so the pass gives up with *Too many branches* and keeps the branch unresolved.
* **Treating indirect jump as call** — a `bx` shaped like a tail call is printed as `(*fn)(args)`
  instead of a computed `goto`. **The arguments are fiction**: they are whatever `r0`,`r1`,`r2`
  happened to hold, and the declared return value is invented.
* **The code after it is not modelled.** The containing loop looks like it ends at the call, and the
  `return;` that follows is not in the binary.

In this image the instruction is `0x13E: bx r3` — the tail of the boot image loader (§3.1). Out of
**33 register-indirect branches** in the listing (`bx rN` / `blx rN`, `bx lr` excluded), this is the
only one inside the 27 recovered functions; the rest are in library code — vtable-style
`ldr r2,[r0,#0x3c] ; blx r2` at `0x3FC2C`–`0x3FEC6` (26 of them) plus six at `0x0DCE8`, `0x0DCFA`,
`0x153AE`, `0x153BC`, `0x1ABBA`, `0x1ABC8`. So when you look for the missing caller of
`can_bus_task` (§3.4), the *recovered* code offers no computed-branch candidate at all.

---

## 2. The RAM map you actually need

### 2.1 Regions

From `ican-firmware-decompile.md` §5, unchanged:

| Range | Contents |
|---|---|
| `0x20000000`–`0x200007FF` | `%Parametres`, the only range with persistence bookkeeping |
| `0x20000800`–`0x20001BFF` | `%Variables`, plain RAM, live state |
| `0x20001C00`–`0x20001FFF` | internal RAM, also reachable over the wire |

The boot loader (§3.1) is more precise about what actually gets initialised: four arenas —
`0x20000000` (0xE8 B), `0x20000800` (0x290 B), `0x20001000` (0x238 B) and `0x20001238` (0x4108 B,
ending at `0x20005340`). So there is at least 21 KB of RAM; the third arena carries the persistence
state block (`0x200011DA`) and the fourth carries the history records (`0x20001CE9`) — none of which
is persisted.

### 2.2 The cells that carry the structure [verified]

| Cell | Name | Evidence |
|---|---|---|
| `0x20000000` | RAM base / parameter area — the ROM table calls the byte `NBNIV` (number of levels), so the base *is* `&NBNIV` | every `param_1 - NBNIV` (0x1B9DA, 0x14C02) |
| `0x20000800` | parameter-change index, `& 0x7F`; `99` = reload (ROM table: `Def`) | `param_change_hook` compares it with 99 |
| `0x2000081A` | mode mask (see below): **bit 6** writes enabled, **bit 4** serial timeout ticks, **bit 3** settle delay ticks, **bit 1** busy-timeout ticks | tested by 5 functions, as `<<0x19`, `<<0x1b`, `<<0x1c`, `<<0x1e`, `*0x40000000` |
| `0x20000935` | countdown/watchdog reload, always `10` | `param_page_dirty`, `param_change_hook` |
| `0x200011DA` | commit state: `+0` last index, `+1` page in flight, `+2` settle delay, `+3` busy timeout, `+4` *u16 page bitmap* | `param_page_dirty`, `param_change_hook` |
| `0x200008EC` | `'4'` packed date/time: minute bits 0–5, hour 6–10, day 11–15, month 16–19, year 20–31 (ROM table `0x008EC`, `docs\ican-parameter-map.md` §8.5) | `ican_exec_command` |
| `0x200008F0` | `'4'` trailing byte field | `ican_exec_command` |
| `0x20000A69` / `0x20000A6C` | UART1 flag byte (bit 0 = frame waiting, bit 1 = reply ready) / reply pointer | `serial_task` 0x1512E–0x1514E |
| `0x20000A71` / `0x20000A74` | the same pair for UART2 | `serial_task` 0x15154–0x15174 |
| `0x20001D8F` / `0x20001E5C` | 48-byte command buffers, one per UART | `serial_rx_poll_ports`, `serial_task` |
| `0x2000111C` | timeout counter, decremented in `serial_task` while bit 4 of `0x2000081A` is set | 0x1517A–0x1518C |
| `0x20001DC0` | secondary frame buffer (CAN telegram) | `serial_secondary_task` |
| `0x20001CE9` | history record base, 21-byte records | `ican_exec_command` `'B'` |
| `0x200008F2` | history channel mask — **sticky**, refreshed only when `0x2000111C` is set (see §4.7) | `ican_exec_command` `'B'` |
| `0x20001120` | commit gate: the persistence engine only starts a page while this is `0` | `param_change_hook` |

The buffer geometry is worth remembering: `0x1DBF - 0x1D8F = 0x1E8C - 0x1E5C = 0x30`. Both
receive buffers are **48 bytes**, and both handlers index them as `base + i` against that limit.

The `0x2000081A` tests deserve a note: one byte carries four unrelated permissions, distinguished
only by which bit the caller shifts out. Get them wrong and the failure is silent — with bits 1
and 3 clear the commit queue never advances, and with bit 6 clear nothing is ever written at all:

```c
if (-1 < (int)((uint)*RAM_0000081A << 0x19)) return 0;  /* bit 6: clear -> write refused   */
if ((int)((uint)*RAM_0000081A * 0x40000000) < 0)        /* bit 1: busy timeout ticks       */
if ((int)((uint)*RAM_0000081A << 0x1d) < 0)             /* bit 3: settle delay ticks       */
if ((int)((uint)*RAM_0000081A << 0x1b) < 0)             /* bit 4: serial timeout ticks     */
```

`x << 25` puts bit 6 in the sign position, `<< 26` bit 5, `<< 29` bit 3, `<< 27` bit 4, and
`* 0x40000000` is `<< 30`, i.e. bit 1. That is the whole "flag language" of this firmware: single
bits of one byte, read with shifts, because the target has no bit-test-and-branch-store pattern.
Bits 1 and 3 are read by *two* subsystems — `param_change_hook` (as permission to tick its
counters) and `FUN_00019cfc` (the CAN-H task) — so clearing them stalls persistence **and** the
horizontal bus at the same time.

### 2.3 Any other cell

1. `iCan.readable.c.symbols.csv` — slot, pool value, replacement, use count.
2. `ican-fw.literals.csv` — every `ldr`/`adr` in the image with its code address and pool word;
   this is how a cell gets tied to the instruction that touches it.
3. `ican-fw-param-xref.csv` — which function mentions a given `%Parametres` offset.
4. `ican-fw-nametable.csv` — the firmware's own 190-entry name → RAM address table, joined with
   `iCan.vpc` (`docs\ican-parameter-map.md` §8). Use it for any `0x2000xxxx` literal that the
   three lists above do not name.



---

## 3. How the program is put together

### 3.1 Boot chain [verified]

```text
reset vector 0x101  ->  0x100  b.w 0x10C      (HEX entry point is 0x10D = 0x10C, so both agree)
                        0x10C  bl ram_image_load(0x114)   -- decompresses 4 arenas into RAM
                        0x110  bl main(0x1E4)

                        0x104  b 0x104        Panic_Stub — spins forever
                        0x106  mov r0,sp ; bl SystemInit(0x15390)
                               and falls through to 0x10C
```

`0x114` is **not** a C-runtime constructor array: it is the **RAM image loader**, and it is worth
reading properly because it is where the firmware's default data comes from.

```asm
0x114  adr r0,#0x28             ; r0 = 0x140 — an in-code header, not a pointer
0x116  ldm.w r0,{sl,fp}         ; sl = [0x140] = 0x00026FEC ; fp = [0x144] = 0x0002702C
0x11A  add sl,r0 / add fp,r0    ; both are offsets from 0x140 -> sl = 0x2712C, fp = 0x2716C
0x11E  sub.w r7,sl,#1           ; r7 = 0x2712B — base for the relative form below
0x122  cmp sl,fp / bne 0x12A    ; empty table -> bl main(0x1E4) at 0x126
0x12A  subw lr,pc,#9            ; return address 0x12E-9 = 0x125, i.e. back to the test at 0x124
0x12E  ldm.w sl!,{r0,r1,r2,r3}  ; one 16-byte record per iteration
0x132  tst r3,#1 / it ne
0x138  subne r3,r7,r3           ; odd word = relative form: r3 = 0x2712B - word
0x13A  orr r3,r3,#1             ; -> Thumb pointer
0x13E  bx r3                    ; <- the UNRECOVERED_JUMPTABLE of §1.5
```

So a record is `(arg0, arg1, arg2, fn)` and the table holds four of them. Read out of the image at
`0x2712C` [verified]:

| # | arg0 | arg1 | arg2 (bytes out) | fn | routine |
|---|---|---|---|---|---|
| 1 | `0x2716C` | `0x20000000` | `0x00E8` | `0x1A4` | plain copy [inferred] |
| 2 | `0x27254` | `0x20000800` | `0x0290` | `0x148` | decompress |
| 3 | `0x2725C` | `0x20001000` | `0x0238` | `0x148` | decompress |
| 4 | `0x2727C` | `0x20001238` | `0x4108` | `0x1C0` | plain copy [inferred] |

The sources chain exactly, which is what proves the field meanings: `0x2716C + 0xE8 = 0x27254`,
`0x27254 + 0x08 = 0x2725C`, `0x2725C + 0x20 = 0x2727C`. So record 1 stores 0xE8 bytes for 0xE8 bytes
of output, while records 2 and 3 store **8** and **0x20** bytes for 0x290 and 0x238 — those two go
through the decompressor at `0x148`:

```asm
0x148  add r2,r1                ; r2 = dst + len  (end pointer)
0x14A  mov.w ip,#0              ; fill byte = 0
0x14E  ldrb r3,[r0],#1          ; token
0x150  ands r4,r3,#7            ; literal run length - 1, escape byte if 0
0x15C  asrs r5,r3,#4            ; match/fill length, escape byte if 0
0x164  ...                      ; copy r4 literal bytes
0x174  tst r3,#8                ; bit 3 set -> copy r5 bytes from (dst - d)
0x184  ...                      ; bit 3 clear -> write r5 zero bytes
0x19C  cmp r1,r2 / blo 0x14E    ; until dst == end
```

A token byte therefore means: low 3 bits = literal count−1, high nibble = match/fill length, bit 3 =
back-reference vs zero-fill, with an extra byte whenever either count is 0. `fn` `0x1A4` and `0x1C0`
sit in the listing hole (`0x1A2`–`0x1DB`, §6.1), so which is `memcpy` and which is the other variant
is a [gap].

Why it matters: the parameter defaults are **not** compiled constants — they are the 0xE8-byte blob
at `0x2716C`, decompressed into `%Parametres` at every boot. A reimplementation has to reproduce
these four arenas to behave identically from a cold start.

Finally, note the fall-through: `0x110 bl main` is the last instruction of `rt_entry_stub`, so when
and if `main` returns, execution runs the loader *again* — the code has no terminator there. In
practice `main` ends in a counted loop on the return value of its last call (`0x1F9BC`) and never
gets back, so this path is unexercised or a deliberate restart.


Note the layout: `SystemInit` is **not** on the reset path. It sits at `0x106`, i.e. the entry used
by the fault vectors, and only after it returns does execution fall through to `0x10C`. So a fault
performs a *full re-initialisation* of the board from `main` rather than a panic.

The vector table holds only five live entries, and that is the first structural surprise:

| Vector | Handler | Meaning |
|---|---|---|
| 1 (reset) | `0x101` | `rt_entry_stub` |
| 2 (NMI) | `0x105` | `Panic_Stub` (infinite loop) |
| 3–6 (HardFault, MemManage, BusFault, UsageFault) | `0x107` | → `0x106`, i.e. SystemInit then a full restart |
| 15 (SysTick) | `0x1789F` | the only time base |
| 19 (IRQ3) | `0x178A3` | unnamed |
| 58 (IRQ42) | `0x1AF2B` | unnamed |

Every other entry is unused (`0x00000000`). **No CAN and no UART interrupt is enabled** — the
serial link and both buses are polled. That is why every task in this firmware is a function
called from a loop, not a handler.

### 3.2 `main` calls four real functions and two helpers — none of them a task [verified]

```c
void main(void) {
    uVar1 = FUN_0001f95c();          /* 0x1E4 */
    FUN_000001dc(uVar1, ...);        /* 0x1E8 — helper directly before main */
    FUN_0001aa2c();                  /* 0x1EE — calls config_apply at 0x1AAB4 */
    uVar3 = FUN_0001f9a6();          /* 0x1F2 */
    FUN_000001e0();                  /* 0x1F8 */
    iVar2 = FUN_0001f9bc(...);       /* 0x1FE */
    do { iVar2 = iVar2 - 1; } while (iVar2 != 0);   /* counted delay, then return */
}
```

Not one of `serial_task`, `can_v_task`, `can_h_task`, `can_bus_task` appears here — and `main`
ends in a delay, it does not spin a scheduler. All four callees (`0x1F95C`, `0x1AA2C`, `0x1F9A6`,
`0x1F9BC`) are **[gap]**: they are not among the 27 recovered functions, so what they do is only
visible as the side effects they leave in RAM.

### 3.3 `can_bus_task` is the loop body [verified]

`0x1A474` is where the work happens. Every call site below was read out of the listing:

| Call site | Target | Role |
|---|---|---|
| `0x1A240` | `0x089BA` `config_apply` | recompute everything from `%Parametres` |
| `0x1A7F0` | `0x152DA` `serial_secondary_task` | build a CAN telegram |
| `0x1A8EE` | `0x15124` `serial_task` | UART1 + UART2 service |
| `0x1A914` | `0x18A26` `can_v_task` | CAN-V poll |
| `0x1A918` | `0x19CFC` | CAN-H slow path (bit 1 / bit 3 of `0x2000081A`) |
| `0x1A91C` | `0x15124` `serial_task` | second service pass |
| `0x1A95A` | `0x1BA58` `param_change_hook` | persistence engine + `config_apply` |

So one iteration is: *apply config → build telegram → poll both UARTs → poll CAN-V → CAN-H slow
path → poll UARTs again → commit dirty parameter pages*. Nothing is preempted; every "task" is
a function that must return.

### 3.4 The one link that is still open [gap — do not guess]

`can_bus_task` has exactly **one** reference in the whole image:

```asm
19FF8:  b #0x1A474        ; tail branch -> can_bus_task
```

and that branch sits in a block that also calls `can_h_task` at `0x19B5E`. Read as a whole, that
block is "service CAN-H, then *become* the main loop" — a tail call, not a call.

Above it there is nothing: no `bl` to `0x199F0` anywhere else in the listing, no 32-bit word
anywhere in the image equal to `0x199F1` (so it is not a function pointer), and none of the five
live vectors points into the region. The "computed branch" escape is now discounted too: the only
register-indirect branch inside the 27 recovered functions is `0x13E bx r3` in the boot loader
(§1.5 / §3.1), and the other 32 are library vtable calls. So the caller sits in code the listing
does not cover — most plausibly inside one of `main`'s four [gap] callees (§3.2), one of which must
eventually reach `0x199F0` and tail-branch into `can_bus_task`. **This is the only gap in the
control flow** — and it is why "the core structure" feels missing when you read the file: the
recovered set contains the *body* of the loop and its leaves, not the thing that starts it.

### 3.5 The structure is carried by data, not by call edges

Because the tasks are polled and the scheduler is missing, the honest way to read this firmware
is by the flags that sequence it:

| Flag | Meaning | Set by | Read by |
|---|---|---|---|
| `0x20000A69` bit 0 / bit 1 | UART1: frame in buffer / reply ready | `serial_rx_poll_ports` / `serial_task` | `serial_task` |
| `0x20000A71` bit 0 / bit 1 | UART2: same | same | same |
| `0x20000800` `& 0x7F` | parameter-change index, `99` = reload | command handlers | `param_change_hook` |
| `0x200011DA + 4` | u16 bitmap of dirty 0x100-byte pages | `param_page_dirty` | `param_change_hook` |
| `0x20000935` | commit countdown (`10`) | `param_page_dirty` | `param_change_hook` |
| `0x2000081A` bits 1/3/4/6 | ticks for the two persistence counters, the serial timeout, and the write permission | — | 5 functions |

Follow those six cells and the program reads as a single loop; follow the call graph alone and
you get islands.


---

## 4. The algorithms, in a form you can reimplement

### 4.1 One dispatcher, two encodings [verified]

```c
byte *ican_exec_command(byte *buf, char *lenOut, int binary)   /* 0x14C02 */
```

* `buf[0]` is a **descriptor, not just STX**: bit 0 becomes the `binary` argument (`and r2,r0,#1`
  at 0x15286 derives it) and the high nibble is a length class (§4.2). On the UART path `buf[0]`
  is the received `0x02`, so both are 0 — and `serial_task` passes `r2 = 0` outright
  (`movs r2,#0` at 0x1513C / 0x15162).
* `buf[1]` is the command. The handlers that exist are `'0' 0x30, '1' 0x31, '2' 0x32, '3' 0x33,
  '4' 0x34, '5' 0x35, '8' 0x38, 'B' 0x42`; anything else reaches no case in the recovered code and
  is dropped without a reply.
* `buf[2]` is **ignored by every handler** — it is the leading `0` of the 5-digit address.
* It returns the reply buffer (the same buffer, rewritten) or `NULL` when the frame is rejected.
  `NULL` means *nothing is transmitted*, which is why a bad checksum looks like a dead link.

### 4.2 `'3'` — read 16 bytes [verified]

```c
hex_to_bin(&buf[3], &addrHi, 1);          /* two chars each, uppercase only */
hex_to_bin(&buf[5], &addrLo, 1);
p = (u8 *)(0x20000000 + (addrHi << 8 | addrLo));
if (!binary) { p = bin_to_hex(p, buf + 1, 16); *p = 0x03; *lenOut = 0x22; }  /* 32 chars + ETX */
else {
    n = ((buf[0] >> 4) == 2) ? 2 : 16;   /* length class from the descriptor byte */
    memcpy(buf, p, n);  *lenOut = n;      /* raw bytes, no ASCII */
}
```

There is no bounds check on `addr` — that is exactly how the junk above `0x20002000` in
`ican-serial-protocol.md` §6 is produced.

### 4.3 `'4'` — packed 32-bit record [verified, binary arm]

```c
/* binary arm — requires *lenOut == '\n' (10) */
u32 v =   buf[10]
      | ((buf[2] + buf[0] * 100) << 20)    /* 12 bits — unguarded, see below */
      |  (buf[4] << 16)                    /*  4 */
      |  (buf[6] << 11)                    /*  5 */
      |  (buf[8] <<  6);                   /*  5 */
*(u32 *)0x200008EC = v;
*(u8  *)0x200008F0 = buf[0xC];
reply = 02 '0' 03, len 3;
```

The ASCII arm takes the same six fields as **BCD pairs** (`bcd2_to_byte(&buf[3..0xF])`, and it
first insists on `buf[0x14] == 3`), so the two encodings describe one record: four decimal digits
in the top field plus four small enumerations.

Two warnings:

* The top field is shifted by 20 **without masking**. `buf[0] * 100 + buf[2]` must stay
  `<= 4095`, or the value silently wraps out of the 32-bit store. `2026` fits; `4100` does not.
* The ASCII arm in the export is a chain of `*extraout_r3_0x |= …` (a lost register). Read its
  layout from the binary arm above, not from that C.

The ROM name table splits this very word into named fields (`docs\ican-parameter-map.md` §8.5),
which confirms the boundaries and supplies the ranges: `MINUTE` bits 0–5 (limit 59), `HEURE`
6–10 (23), `JOUR` 11–15 (31), `MOIS` 16–19 (12), `ANNEE` 20–31 (2099). No field is masked on
the way in, so an out-of-range value bleeds into its neighbour before the 32-bit store can
overflow — `buf[10] = 64` shows up as hour 1, minute 0, not as an error.

### 4.4 `'8'` — one byte, additive checksum [verified]

```c
hex_to_bin(&buf[3], &ahi, 1); hex_to_bin(&buf[5], &alo, 1);
hex_to_bin(&buf[7], &data, 1); hex_to_bin(&buf[9], &cks, 1);
if (((ahi + alo + data) & 0xFF) != cks) return NULL;      /* no reply at all */
p = (u8 *)(0x20000000 + (ahi << 8 | alo));
*p = data;
ok = param_page_dirty(p, 1, 0);                           /* 0 = refused, 1 = queued */
reply = ok ? 02 '1' 03 : 02 '2' 03;
```

### 4.5 `'1'` — the status telegram [verified structure]

```c
u8 t[16];
mem_fill(t, 0x10);                 /* 0x14A8E — NOT a memset: packs 16 live values */
p = bin_to_hex(t, buf + 1, 16);    /* 32 chars */
*p = 0x03;  *lenOut = 0x22;        /* ETX, 34-byte reply */
```

`mem_fill` reads ~20 globals (`0x20000800`, `0x20000826`, `0x20000840`, `0x20000848`,
`0x20000985`, `0x20000988`, `0x2000098A`, `0x2000101B`, …) and packs them into the 16 bytes, so
this single command is a full snapshot of the controller. It is the cheapest way to observe the
machine, and the field layout is in `ican-serial-protocol.md`.

### 4.6 `'0'` — reload parameters [verified]

```c
config_apply(0);                   /* re-derive every working variable from %Parametres */
reply = 02 '0' '0' 03;             /* 0x03303002 — the only 4-byte reply in the set */
```

`config_apply` (0x089BA, 5 352 bytes) is a hub: it has **12 call sites** in the image
(`0x3FF4`, `0x401A`, `0xD60A`, `0x10D34`, `0x11330`, `0x1136A`, `0x11370`, `0x11938`, `0x1A240`,
`0x1AAB4`, `0x1BA8C`, `0x1BD72`) and touches 108 distinct RAM cells, almost all in
`0x20000000`–`0x200000D5`. That is the parameter→behaviour mapping in code form.

### 4.7 `'B'` — history records [structural]

```c
if (!binary) { if (hex_to_bin(&buf[3], &chan, 1)) return NULL; }  /* channel from ASCII */
else           chan = buf[0];                                     /* or from the descriptor */
if (*0x2000111C) *0x200008F2 = 0x80FF;      /* refresh the channel mask — else it stays sticky */
FUN_0000db7e();                             /* 0x0DB7E — fills the record area */
for (i = 0; i < 8; i++)
    if (0x200008F2 & (1 << i)) {
        *r++ = binary ? i : "0123456789ABCDEF"[i];       /* table 0x26462 */
        /* then 21 bytes (0x15) of record for that channel, and 19 hex chars for bit 7 */
    }
reply = 'F' + status digit;
```

Two things to watch, both read out of the code: the mask at `0x200008F2` is only **refreshed** when
`0x2000111C` is non-zero — otherwise the previous mask is reused, so the reply depends on history;
and the record stride `0x15` (with base `0x20001CE9`) comes from the parent document's reading, not
from this handler's own bytes.

### 4.8 The persistence engine [verified]

Two functions, and the whole write path goes through them:

```c
/* 0x1B9DA param_page_dirty(ptr, len, mode) -> 0 refused / 1 queued */
off = (u32)ptr - 0x20000000;
if (off >= 0x800) return 0;                      /* only %Parametres is persisted     */
if (!(*0x2000081A & 0x40)) return 0;             /* bit 6 clear = writes disabled     */
for (page = off >> 8; page <= (off + len - 1) >> 8; page++)
    *(u16 *)(0x200011DA + 4) |= 1 << page;       /* 8 pages of 0x100 bytes            */
*(u8 *)(0x200011DA + 2) = mode ? 0 : 2;          /* settle delay: 2 ticks             */
*0x20000935 = 10;                                /* watchdog/countdown reload         */
```

```c
/* 0x1BA58 param_change_hook(reload) — once per loop, from can_bus_task.
   state[] is the 0x200011DA block: [0] last index, [1] page in flight,
   [2] settle delay, [3] busy timeout, [4..5] u16 page bitmap              */
if ((*0x20000800 & 0x7F) == 99 && state[0] != 99) { sub_1BA26(); config_apply(0); }
state[0] = *0x20000800 & 0x7F;

if (state[3] != 0) {                             /* a page is being programmed      */
    if (eeprom_ready() == 0) {                   /* 0x1B628                        */
        state[3] = 0;
        ok = program_page(state[1] * 0x100, 0x100, 0x20000000 + state[1] * 0x100);
        if (!ok)                 FUN_00010608(99);          /* reported as error 99 */
        else if (state[0] == 99) FUN_00010738();            /* reload aftermath     */
        finish(); return;                        /* 0x1B9C6                        */
    }
    if (*0x2000081A & 0x02) {                    /* bit 1 ticks the busy timeout    */
        *0x20000935 = 10;
        if (--state[3] != 0) return;
        FUN_00010608(99); if (bitmap != 0) return; finish(); return;
    }
}
if ((*0x2000081A & 0x04) && state[2]) state[2]--;          /* bit 3: settle delay  */
if (!state[2] && !state[3] && bitmap && !*0x20001120) {
    page = lowest set bit of bitmap;             /* bit-scan loop in this body      */
    state[1] = page;  *0x20000935 = 10;
    thunk_FUN_0001b6c4();                        /* unknown; runs before every write */
    ok = program_page(page * 0x100, 0x100, 0x20000000 + page * 0x100);  /* 0x1B958 */
    if (!ok) { FUN_00010608(99); bitmap = 0; finish(); }
    else     { bitmap &= ~(1 << page); state[3] = 10; }     /* busy timeout        */
}
if (*0x20000001 != 'U' && *0x20000800 == 0) {    /* one-time stamp, see below       */
    *0x20000001 = 'U';  param_page_dirty((u8 *)0x20000001, 1, 0);
}
```

Read the two `bit` tests carefully — they are *permission* bits, not status: with bit 1 or bit 3
clear, the corresponding counter never moves and the queue stalls forever. And note the last
block: the firmware stamps the byte `'U'` into `%Parametres[0x001]` once (`0x20000001`) and marks
it dirty. That is a one-time initialisation marker, and the only place in the recovered code that
writes a parameter on its own initiative.

Consequence for a new interface: a write is *visible on the wire immediately* (it has already
landed in RAM) but reaches EEPROM only when this state machine picks that page — up to a settle
delay plus a 0x100-byte program-and-verify, done one page at a time. Cutting power before the
page is programmed loses the write, and nothing anywhere reports it.

### 4.9 CAN bit timing [verified]

```c
uint can_bitrate_set(uint *base, uint clock, uint bitrate)   /* 0x1FAD8 */
{
    uint d = clock / bitrate;
    if (bitrate < clock / d) d++;                 /* round the divisor up */
    for (;;) {
        if (d > 0x4C00) return 0;                 /* unreachable timing */
        for (uint tq = 19; tq > 3; tq--) {        /* 19 TQ per bit, down to 4 */
            uint presc = d / tq;
            if (presc * tq != d) continue;        /* exact prescaler only */
            uint ctl = can_reg_read(base);
            ctl |= 0x41;                                          /* CTL: INIT + CCE */
            base[0] = ctl;
            base[3] = tq_table[tq] | ((presc - 1) & 0x3F);        /* CANBIT  (+0x0C) */
            base[6] = ((presc - 1) & 0x3FF) >> 6;                 /* CANBRPE (+0x18) */
            base[0] = ctl & ~0x41;                                /* release both    */
            return clock / (presc * tq);          /* achieved rate, not the requested one */
        }
        d++;
    }
}
```

`tq_table` is `u16[20]` at `0x26604` (indexed by `tq`), i.e. the per-segment timing for each TQ
count. Note what this means: the routine **searches** rather than computes, and it returns the
rate it actually achieved — at 100 kbit/s from the documented clock the division is exact, but a
requested rate that does not factor will be off by a fraction of a percent.

Message objects use the IF1/IF2 handshake of the LPC/SJA1000 family: write the object's
registers, then `IF2CRQ = obj` and poll `IF2CRQ.BUSY` (`can_message_set` 0x1FDFE,
`can_message_get` 0x1FC46, `can_init` 0x1FBAC clearing objects 1..32).



---

## 5. How to answer a new question

| You have | Do this |
|---|---|
| a behaviour ("the counter resets on reload") | find the constant in `iCan.readable.c`, then the RAM cells it writes, then §3.3 for who calls it |
| a RAM cell from `ican-serial-protocol.md` | `Select-String 'RAM_0000XXXX' iCan.readable.c` — the hits show which functions touch it |
| a bare address | look it up in the plate index at the top of the `.c`; if it is not there it is not one of the 27 recovered functions |
| a hex string / magic word | `Select-String` the `.c` for the `0x` constant — the decoder in §1.2 has already substituted pool constants with their values |
| doubt about a decode | `ican-fw.literals.csv` gives the exact instruction *and* pool word; `ican-fw.dis` gives the bytes |
| a name that should exist | add the row to `tools\out\ican-fw.named.csv`, regenerate, re-apply — see `tools\ghidra\README.md` |
| `UNRECOVERED_JUMPTABLE` in the C | the decompiler lost an indirect branch — §1.5. The arguments next to it are fiction; the truth is in the `.dis` at that address |
| something the C does not contain at all | check the two listing holes in §6.1 before concluding it is absent |

Two habits that save time on this image:

1. **Never trust `param_N`.** The decompiler's argument order is a guess; the disassembly at the
   call site (`r0`, `r1`, `r2` before the `bl`) is the truth. `param_page_dirty` looks like
   `(ptr, len, mode)` and does take three arguments, but `mode` is only ever 0 or 1.
2. **Cite the address, not the line number.** `iCan.readable.c` is regenerated; addresses survive.

---

## 6. What is still open

### 6.1 The listing has two holes, the decompile does not

`tools\out\ican-fw.dis` contains **no block for `0x148FC`–`0x15120`**: it jumps from the end of
`0x148FA` straight to `sub_15124`. That window is exactly the serial command layer —
`serial_rx_poll_ports`, `hex_to_bin`, `bin_to_hex`, `mem_fill`, `bcd2_to_byte`,
`ican_exec_command` and its seven entries. They are referenced (`; sub_14C02` appears as a branch
comment) but never disassembled in that file.

Practical rule: **for anything in that window, `iCan.decompiled.c` is the only listing.**
Grepping the `.dis` and concluding "there is no code there" is the trap that makes the command
set look undocumented when it is actually fully decoded.

There is a second, smaller hole: **`0x1A2`–`0x1DB`**. That is where the two block-copy routines the
boot loader calls live (`0x1A4` and `0x1C0`, §3.1). Their sibling `0x148`–`0x1A0` (the decompressor)
*is* listed, so it is only those two that are missing.

### 6.2 The loop entry (§3.4)

No `bl`, no vector, no pointer word, and (as of §1.5) no computed branch inside the recovered code.
Until the caller is found the scheduler cannot be named — everything else about the loop body is
verified.

### 6.3 Four placeholders the pool table cannot resolve

`DAT_00000144`, `DAT_00002710`, `DAT_00018bc8`, `DAT_0100002c` (7 occurrences). They stay as `DAT_`
in the readable file, and none of them is a RAM pointer — which is exactly why `literals.csv`, built
from pool words, has nothing for them:

| Placeholder | What it actually is |
|---|---|
| `DAT_00000144` | the **second word of the boot-loader header** at `0x140` (`0x0002702C`), fetched by `ldm.w r0,{sl,fp}` — an *offset*, not an address (§3.1). The decompiler printed the word's address as if it were a symbol. |
| `DAT_00002710` | an address constant: compared with `*(0x20000024)`, and stored into it if smaller (`iCan.readable.c` ~line 908) — a heap/stack-limit style init inside a library routine |
| `DAT_00018bc8` | the constant **`3`**, read once into a stack word beside `0xC0300C03` in `can_v_task` (~line 2718). It sits in a literal pool Ghidra typed as data rather than as a load. |
| `DAT_0100002c` | dereferenced as *an array of code pointers* (`*_DAT_0100002c`, `_DAT_0100002c[2]`) — outside RAM entirely, so almost certainly a mis-typed literal rather than a real table |

They are honest unknowns, not noise: treat them as values, and do not go looking for a RAM cell at
those addresses.

### 6.4 Claims that are one step weaker than the rest

* `'4'` top-field overflow (§4.3) — derived from the shifts, not observed on a board.
* `'B'` history (§4.7) — stride and sizes are right, the *meaning* of the 21 bytes is not known.
* The boot table's `arg2` = *output* size (§3.1) rests on the four sources chaining contiguously.
  That consistency is strong but it is still an inference, and which of `0x1A4` / `0x1C0` is
  `memcpy` cannot be decided while they sit in the listing hole.
* `0x2000081A` bits 1 / 3 / 4 — the *code paths* are verified, the engineering meaning is not.
* `0x200008E8` and `0x20000A58` are read by three functions each and are not yet named.
* Nothing here has been checked against VisuPC's own behaviour; it is all read out of the image.

### 6.5 Not covered here

The CAN frame catalogues are in `ican-can-buses.md`; the parameter table and scaling in
`ican-parameter-map.md`; the wire protocol and its junk regions in `ican-serial-protocol.md`.
This file deliberately stops at "how the code is built and how to read it".
