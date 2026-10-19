# tools — iCAN / VisuPC protocol workbench

Purpose: talk to an Autinor **iCAN** controller over RS-232 without VisuPC, and turn its
`.vpc` definition files into a machine-readable parameter model for a new interface.

All scripts are plain PowerShell 5.1 + `System.IO.Ports`, no external modules.
Outputs land in `tools\out\`. See `..\docs\ican-serial-protocol.md`,
`..\docs\ican-parameter-map.md` and `..\docs\ican-firmware.md` for the findings.

Every command below is relative to the **repo root** (`D:\Projects\Autinor`). From a shell
that sits elsewhere (`cmd.exe` in `C:\Users\User`, say) do `cd /d D:\Projects\Autinor`
first, or call the script by full path — `tools\...` resolves nowhere else.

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

## Scripts

| Script | Purpose |
|---|---|
| `parse_vpc.ps1` | `.vpc` → `*-defs.csv`, `*-defs.json`, `*-enums.csv`, `*-blocks.csv` |
| `readpage.ps1` | capture a page to `.bin` (+ hex log), with retries |
| `decode_vpc.ps1` | join definitions with dumps → `ican-decode.md` |
| `peek.ps1` | probe individual 16-byte blocks (`-Addrs '08000,0FF00'`) |
| `vpcflash.ps1` | audit devices: flash form (`TFFlash`), declared pages |
| `inspect_image.ps1` | firmware-dump triage: entropy, strings, MCU signatures |
| `icantalk.ps1` | send raw ASCII frames, print hex+ascii replies |
| `dump.ps1` | simple 16-byte stepping hex dump (`-Start -Count`) |
| `serial.ps1` | baud/framing discovery (`-Hex -Bauds`) |
| `strings.ps1` | ASCII strings from a binary (`.vpc`/`.sim`/dump) |
| `check-docs.ps1` | every relative markdown link must resolve to a **tracked** file (CI) |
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
