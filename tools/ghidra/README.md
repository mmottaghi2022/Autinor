# tools\ghidra — apply the recovered iCAN names in Ghidra

The 37 function names recovered in `..\out\ican-fw.named.csv` (`ican_exec_command`,
`serial_task`, `can_bus_task`, …) can be applied to the disassembled firmware with one
script run, so the Ghidra listing matches `docs\ican-firmware-decompile.md`.

```text
tools\ghidra\
  gen_scripts.js         regenerates the four scripts below from tools\out\ican-fw.named.csv
  IcanApplyNames.java    GhidraScript (Java) -- the universal path, works on 10.x / 11.x / 12.x
  IcanVerifyNames.java   reports function/label/mismatch for all 37 addresses
  IcanExportDecomp.java  writes the decompiler's C for every recovered function
  ican_apply_names.py    Jython twin -- only for builds that still bundle Jython (<= 11.2)
  install-ghidra.ps1     portable Ghidra + JDK download/unpack (no admin, no PATH change)
  run-headless.ps1       import the image + run a script from the command line
  export-decomp.ps1      one-shot: decompile the named functions -> tools\out\ghidra\iCan.decompiled.c
  name-ram-symbols.ps1   make that C readable: resolve every DAT_ pool slot + apply the ROM's own parameter names -> iCan.readable.c
  check-compile.ps1      javac the scripts against the installed Ghidra jars (~1 s)
  tests\                 fixture + self-check run by CI (no Ghidra, no firmware needed)
```

All commands below are relative to the **repo root** (`D:\Projects\Autinor`). From another
directory — including a plain `cmd.exe` prompt in `C:\Users\User` — do `cd /d
D:\Projects\Autinor` first, or spell the script out as
`D:\Projects\Autinor\tools\ghidra\run-headless.ps1`; `tools\...` does not resolve
anywhere else, and PowerShell's line-continuation backtick does not work in `cmd`.

All scripts embed the whole name table, so they can be copied into any script
directory. Editing the CSV and re-running the generator is the only supported way to
change them:

```powershell
cd tools\ghidra
node gen_scripts.js                 # rewrites all four scripts
powershell -ExecutionPolicy Bypass -File check-compile.ps1
```

## CI and Codespaces

`.github\workflows\ci.yml` runs on every push to `main`, on pull requests and on demand, on
`ubuntu-latest` with the runner's preinstalled `pwsh` and `node` -- nothing is installed:

| step | command | proves |
|---|---|---|
| naming pass + syntax + CSV inputs | `pwsh -File tools\ghidra\tests\run-tests.ps1` | 63 checks: the three pool-slot classes, comment-insensitive use counts, `-NoNames`, round trip, every `tools\*.ps1` parses, the three CSV headers |
| doc links | `pwsh -File tools\check-docs.ps1` | every relative markdown link resolves to a file git actually tracks |
| generated scripts | `node tools\ghidra\gen_scripts.js` then `git diff --exit-code` | the four generated scripts still match the CSV |

`tests\run-tests.ps1` is also the quickest local smoke test (~2 s, PowerShell 5.1 or 7). It
runs `name-ram-symbols.ps1` over `tests\fixture.decompiled.c`, whose four `DAT_` slots are
real pool entries of the 4.23 image, so the expected output is fixed by the firmware and not
by the fixture:

```text
0x14D58 -> 0x20000000  whole byte, unique            NBNIV
0x14D34 -> 0x20000800  whole byte, unique            Def
0x151B8 -> 0x200008EC  DATEHEURE/MINUTE/.../ANNEE    RAM_000008EC (annotated only)
0x00140 -> 0x00026FEC  plain constant                0x00026FEC
```

Ghidra and the vendor image are **deliberately not** part of CI: `VERJEN 4.23\` is not
redistributable, so the import -> decompile -> export half of the pipeline stays local. What
CI can guarantee without them is that the tracked inputs still produce the tracked scripts
and that the naming rules behave as documented.

`.devcontainer\devcontainer.json` gives a Codespace the same two toolchains (Node 22 +
PowerShell 7) and runs both checks from `postCreateCommand`, so a fresh Codespace is green
before Ghidra is installed.

`gen_scripts.js` reads `tools\out\ican-fw.named.csv`, which is tracked for exactly this
reason (see `.gitignore`): generators and their inputs can then never drift apart unnoticed.

## Status: verified on Ghidra 12.1.4

Imported `VERJEN 4.23\iCan.hex` (Intel-HEX loader, `ARM:LE:32:Cortex`, 77 s analysis) and
ran end to end; no manual step was needed:

```text
iCan: created 32 KB RAM block at 0x20000000
iCan: 37 names -> 26 function(s) renamed, 11 label(s), 0 problem(s)
iCan: verify 37/37 ok, 0 mismatch, 0 missing
```

What the script does per row: rename the function whose entry point is that address
(creating and disassembling it first if auto-analysis missed it), fall back to a
non-primary label when the address sits *inside* a larger recovered function (e.g.
`uart1_read_wrap` inside `serial_rx_poll_ports`), and store `iCAN 4.23 [confidence]`
plus the evidence text as a plate comment. It also creates a 32 KB uninitialized `RAM`
block at `0x20000000` when the import has none, so the decompiler can resolve the
`0x2000xxxx` parameter pointers. Problems (name collisions, unparsable bytes) are
reported per address and never abort the run.

## Install Ghidra + JDK (portable)

Ghidra 12.1.4 is the current release and declares `application.java.min=21`
(`Ghidra/application.properties`), so a JDK 21 is required.

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\install-ghidra.ps1
```

It downloads `ghidra_12.1.4_PUBLIC_20260921.zip` (GitHub releases,
`NationalSecurityAgency/ghidra`) and Temurin JDK 21 (`adoptium/temurin21-binaries`),
unpacks both with `tar.exe` and prints the two paths — by default:

```text
D:\tools\ghidra_12.1.4_PUBLIC     Ghidra   (GUI: ghidraRun.bat)
D:\tools\jdk21\jdk-21.0.12.1+1    JDK      (JAVA_HOME)
```

Nothing is installed system-wide and PATH is not modified; `run-headless.ps1` sets
`JAVA_HOME`/`PATH` for its own process only. Use `-Root <dir>` to install elsewhere and
`-KeepZips` to keep the ~740 MB of archives.

If you already have a Ghidra install, skip this and pass `-Ghidra <path> -Jdk <path>`
to the runner.

## Headless (recommended, reproducible)

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\run-headless.ps1
```

which is equivalent to:

```powershell
$env:JAVA_HOME = 'D:\tools\jdk21\jdk-21.0.12.1+1'
& 'D:\tools\ghidra_12.1.4_PUBLIC\support\analyzeHeadless.bat' `
    'D:\tools\ghidra_projects' iCan `
    -import 'D:\Projects\Autinor\VERJEN 4.23\iCan.hex' `
    -processor ARM:LE:32:Cortex `
    -scriptPath 'D:\Projects\Autinor\tools\ghidra' `
    -postScript IcanApplyNames.java `
    -log '…\tools\out\ghidra\headless.log' `
    -scriptlog '…\tools\out\ghidra\headless.script.log'
```

Useful switches of `run-headless.ps1`: `-Image` (default the 4.23 HEX; pass
`-Image tools\out\ican-fw.bin` for the flat image), `-NoAnalysis`, `-KeepProject` (keep
`D:\tools\ghidra_projects\iCan` for the GUI), `-ScriptName`, `-Process <program>`
(re-run a script on a program already in the project), `-ProjectDir`, `-ProjectName`,
`-Ghidra`, `-Jdk`.

Check an existing project without re-importing (≈15 s):

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\run-headless.ps1 `
    -Process iCan.hex -NoAnalysis -ScriptName IcanVerifyNames.java
```

```text
iCan: ok      0x14C02 ican_exec_command  [function]
iCan: ok      0x1490C uart1_read_wrap  [label]
iCan: verify 37/37 ok, 0 mismatch, 0 missing
```

The 11 `[label]` rows are addresses that Ghidra folded into an enclosing function
(`uart1_read_wrap` inside `serial_rx_poll_ports`, the `cmd_*` switch arms inside
`ican_exec_command`, …); they still carry the recovered name as a symbol.

The per-address `problems` line only appears for genuine conflicts (a pre-existing
symbol with that name, bytes that do not decode).

## Decompiled C export

This is how you read the code without opening the GUI:

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\export-decomp.ps1
```

→ `tools\out\ghidra\iCan.decompiled.c` (≈140 KB, plain UTF-8 text). It runs
`IcanExportDecomp.java` on the existing project, so it needs
`run-headless.ps1 -KeepProject` once; `-Reimport` rebuilds the project first if there is
none. `-Out <path>` writes somewhere else.

```text
iCan: ok      00014c02 ican_exec_command
iCan: skip    0x151FC serial_task_cont (no function)
iCan: wrote D:\Projects\Autinor\tools\out\ghidra\iCan.decompiled.c  (27 decompiled, 0 failed, 1 address(es) with no function)
```

Each block carries the CSV address/name/confidence/evidence and the `iCAN 4.23 [...]`
plate comment; the function body is Ghidra's decompiler output, so the recovered names
already appear inside it (`ican_exec_command`, `bcd2_to_byte`, …). The one skipped
address, `0x151FC serial_task_cont`, is a label that lies outside every recovered
function body, so there is no C to decompile for it — it still exists as a symbol in the
database.

Switch order in `run-headless.ps1` matters here: `-postScript` and its arguments must be
the last tokens on the `analyzeHeadless` command line (`-ScriptArgs <out.c>`), which the
wrapper already does.

Logs land in `tools\out\ghidra\` (`headless.log`, `headless.script.log`) and the project
is deleted at the end unless `-KeepProject` is given.

## Rebuilding the project: when you have to, when you don't

The project at `D:\tools\ghidra_projects\iCan` is a **cache of the import + analysis +
naming**, not a source of truth. Anything you can regenerate from `iCan.hex` plus the CSV
does not belong in it, and dropping it costs about two minutes. Three cases:

| Situation | What to run | Cost |
|---|---|---|
| You edited `tools\out\ican-fw.named.csv` (name or evidence text) | in-place re-apply: `run-headless.ps1 -Process iCan.hex -NoAnalysis -ScriptName IcanApplyNames.java`, then `export-decomp.ps1` | ~40 s |
| Project missing, corrupt, Ghidra was upgraded, or the image changed | `export-decomp.ps1 -Reimport` (import + analysis + names + export) | ~2 min |
| You only want the project for the GUI | `run-headless.ps1 -KeepProject` | ~90 s |

Only the first row is the routine one: `-NoAnalysis` opens the stored program, so the
decompiler output picks up the new names/plates without re-disassembling anything. A
rebuild is the answer when the *database* is suspect, not when the *names* are.

Full rebuild, from scratch:

```powershell
Remove-Item D:\tools\ghidra_projects\iCan.gpr, D:\tools\ghidra_projects\iCan.rep -Recurse -Force
powershell -ExecutionPolicy Bypass -File tools\ghidra\export-decomp.ps1 -Reimport
```

`-Reimport` also rebuilds on its own when `iCan.gpr` is absent, so deleting the two entries
is optional — it is what guarantees no half-written database is reused. Expect in
`headless.log`:

```text
INFO  IMPORTING: Loaded 0 additional files
INFO  ANALYZING all memory and code: .../iCan.hex
iCan: created 32 KB RAM block at 0x20000000
iCan: 37 names -> 26 function(s) renamed, 11 label(s), 0 problem(s)
iCan: wrote ...\iCan.decompiled.c  (27 decompiled, 0 failed, 1 address(es) with no function)
analyzeHeadless exit code: 0
```

Then prove it, without re-importing (~15 s):

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\run-headless.ps1 -Process iCan.hex -NoAnalysis -ScriptName IcanVerifyNames.java
#   iCan: verify 37/37 ok, 0 mismatch, 0 missing
```

**Do not close the terminal while a headless run is going.** Killing the JVM during the
export leaves a truncated `iCan.decompiled.c` (the file is written block by block) and an
unsaved project; killing it during the import leaves a database that can only be deleted.
If the run has to outlive the shell, start it detached and poll the log:

```powershell
Start-Process powershell -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',
  'D:\Projects\Autinor\tools\ghidra\export-decomp.ps1','-Reimport' `
  -RedirectStandardOutput tools\out\_bg.txt -RedirectStandardError tools\out\_bgerr.txt -WindowStyle Hidden
```

A truncated `.c` is recognisable by its last line not being `}` and by `(Get-Content …).Count`
being far below 4398; `FAILED` blocks or an `exit code` other than 0 mean the run did not
finish either.

## Making the decompiler output readable (post-process, ~2 s)

`iCan.decompiled.c` is correct but unreadable: Ghidra could not fold the Cortex-M literal-pool
loads, so every RAM access is printed as `*DAT_0000xxxx` where `xxxx` is the address of the
**pool slot**, not of the variable. Example, from `param_page_dirty`:

```c
iVar1 = DAT_0001bdcc;             /* the word at 0x1BDCC is 0x200011DA */
uVar4 = param_1 - DAT_0001bdc4;   /* the word at 0x1BDC4 is 0x20000000 */
```

`name-ram-symbols.ps1` looks every placeholder up in `..\out\ican-fw.literals.csv` and rewrites
the file, so the same two lines become `iVar1 = RAM_000011DA;` and `uVar4 = param_1 - NBNIV;`.
`RAM_xxxxxxxx` is the **address** `0x20000000 + 0xXXXXXXXX` — the `*` the decompiler already printed
is what reads it — and a pool word that is a plain constant is substituted by its value:

```powershell
powershell -ExecutionPolicy Bypass -File tools\ghidra\name-ram-symbols.ps1
#   symbols  : 355 distinct, 351 resolved
#   named    : 63 ROM names available, 42 RAM cell(s) renamed, 73 bit-field address(es) annotated
#   rewrote  : 684 occurrences, 7 left as DAT_ (unresolved)
#   output   : ...\tools\out\ghidra\iCan.readable.c
#   table    : ...\iCan.readable.c.symbols.csv
```

The same run applies the firmware's own parameter names as a **second** step: the decoded
descriptor table (`..\out\ican-fw-nametable.csv`, layout in `docs\ican-parameter-map.md` §8)
names a RAM cell, so `RAM_00000002` is printed as `NIVPRIN` and `RAM_00000800` as `Def`
(`pbVar8 = NBNIV;`, `*NIVPRIN`). The rule is deliberately narrow — a cell is renamed only when
its record is the *whole* byte (`Width = 8`, `BitOffset = 0`) and no other record claims the same
address, so the 11 packed bytes such as `0x200008EC` (`DATEHEURE`/`MINUTE`/`HEURE`/`JOUR`/`MOIS`/
`ANNEE` tiled into one word) keep `RAM_xxxxxxxx` and are merely described in the symbols table —
naming a byte after one of its fields would be a lie. Case is preserved as the ROM stores it — the
table holds `Fault` (32-bit) and `Porte1` (4 bits) mixed-case just like the whole-byte `Def` and
`Pos` — names that collide with an identifier already present in the code or with a C keyword /
Ghidra type are skipped, and `-NoNames` gives the plain `RAM_xxxxxxxx` output.

The substitution is exactly the pool value plus a lookup of that value in the ROM table, so the
result can be regenerated at any time and diffed; reverting the 42 names in the output reproduces
the previous file byte for byte. The 4 unresolved placeholders stay as `DAT_` and are listed in
`iCan.readable.c.symbols.csv` (`BehavesAs = unresolved`); renamed cells show
`BehavesAs = RAM (named: NIVPRIN)`, packed ones `RAM (bitfields: MINUTE 0..5, HEURE 6..10, ...)`.
What the resulting addresses *mean* is in `D:\Projects\Autinor\docs\ican-core-structure.md`.


## GUI

1. `D:\tools\ghidra_12.1.4_PUBLIC\ghidraRun.bat`.
2. **File → Import File** → `VERJEN 4.23\iCan.hex`. The Intel-HEX loader picks the
   addresses itself; set the language to `ARM:LE:32:Cortex` (Cortex-M, little endian,
   Thumb) and accept the automatic analysis.
3. **Window → Script Manager → Script Directories (⚙ / +)** → add
   `D:\Projects\Autinor\tools\ghidra`, then **Refresh**. `IcanApplyNames` and
   `IcanVerifyNames` show up under the `iCan` category (from the `//@category iCan` tag).
4. Select the program, run the script (green ▶). Output goes to the console window.

`-KeepProject` leaves a ready-to-open project at `D:\tools\ghidra_projects\iCan`
(**File → Open Project** → `iCan.gpr`) with all 37 names already applied.

To keep the result, save the project (**File → Save Project**) — headless runs with
`-deleteProject` throw it away.

## Caveats

* Addresses are from the **4.23** image. The board under test reports `ICAN-V4.29
  191025`, so a handful of functions may have shifted; whenever the bytes at an address
  do not look like the expected prologue the script still names it (it trusts the CSV)
  — check `iCAN 4.23 [...]` plate comments against the code when in doubt.
* Name collisions with existing symbols abort only that row; re-running is safe
  (already-correct names are re-set with the same `SourceType.IMPORTED`).
* `ican_apply_names.py` needs a Ghidra that still ships Jython (9.x – 11.2); Ghidra 12
  ships PyGhidra instead, so use the Java scripts there.
* The Java scripts use only `Listing#setComment(Address, CommentType, String)` and the
  `FlatProgramAPI` helpers that still exist in 12.x — `getListing()` and
  `CommentType#getCommentTypeID()` were removed, which is what `check-compile.ps1`
  catches without a full import.
* The `RAM` block is uninitialized by design; it exists for pointer resolution only.
