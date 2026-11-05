# iCAN parameter → serial map (complete spec)

Everything needed to talk to an **iCAN** controller (`ICAN-V4.29`) from a new program,
without VisuPC.

Source of truth: `Visupc verjen4\iCan.vpc` (18 074 B, byte-identical to
`micro source file\iCan.vpc`). Enum/fault texts additionally come from the master
`visupc.vpc` (`[@Defaut]`, …), because the device file references tables it does not define.

## 1. Address space actually implemented

| Range | Content | Access | Blocks of 16 B |
|---|---|---|---|
| `0x00000`–`0x003FF` | `%Parametres` — configuration | R/W | 64 |
| `0x00400`–`0x007FF` | *not declared* (see §6) | – | 64 |
| `0x00800`–`0x01BFF` | `%Variables` — live state | R/W | 320 |
| `0x01C00`–`0x05FFF` | answers with all `00` | – | – |
| `0x06000`–`0x0FFFF` | answers with constant high-entropy junk | – | – |

Addresses are **bytes** (5 hex digits, `00000`–`0FFFF`), not words. Overlapping
definitions prove it: `00004` is a 16-bit field (`PASBANDE`), `00005` is unused, while
`00006`/`00007`/`00008` are independent bytes.

## 2. Reading a field — algorithm

1. `addr & ~0xF` → block start. Send `STX '3' <5 hex> ETX` → `STX <32 hex> ETX`.
2. Bytes in the reply are **little-endian**: a 32-bit field at `0x00010` is
   `b[0] + b[1]<<8 + b[2]<<16 + b[3]<<24`.
3. If a field crosses a 16-byte boundary (`addr % 16 + size/8 > 16`), fetch the next
   block too. `tools\readpage.ps1` does that by dumping whole pages.
4. Apply the **scale from the format mask** (§3) — the raw value is an integer.

The 16-byte size is fixed (`visupc.vpc` `[Modbus] Maxl=16`); every field of this device
is 1/2/4 bytes, so one block always suffices.

## 3. Definition grammar (`[Variables]` / `[Parametres]`)

```
ADDR = NAME , BITS , TYPE ( FORMAT )
```

| Type | Meaning | Example | Interpretation |
|---|---|---|---|
| `D` | decimal | `00004=PASBANDE,16,D(##.##mm)` | 191 → **1.91 mm** |
| `H` | hex / BCD, laid out over `#` | `00828=DATE,32,H(####/##/##)` | 0x20261018 → **2026/10/18** |
| `B` | bit list, **LSB first** | `00806=MOUVE1,16,B(FM,FD,DE,MO,…)` | 0x1C → `DE+MO` |
| `@T` | enum table reference | `00006=CAPTEUR,8,D(@CAPTEUR)` | 3 → `BANDE` |
| `ADDR.BIT` | single bit | `00828.5=…` | bit 5 of the byte |

`D`/`H` masks: digits after `.` are the **decimal places** (scale = `10^-n`), trailing
letters are the **unit**. `#.##s` → n=2, unit `s`; `##.###m` → `m`; `#####us` → µs;
`#####Hz` → Hz. A leading `/` in the mask is a date separator, not a unit.

`H` masks are positional: print the value as hex, one digit per `#`, and insert the other
mask characters verbatim (`##:##:##` → `11:26:09`; `####/##/##` → `2026/10/18`).

### Enum / fault semantics — important

An `@TABLE` field with `BITS = n` is a **bitmap** indexed by **bit weight**, not by bit
index:

```
DEFAUT, 7 bits, raw 0xC0 → mask to 7 bits → 0x40 → bit 6 → weight 64 → code "064"
   → "@Defaut 064 = INSPECTION ET MANOEUVRE DE RAPPEL SIMULTANNE."
```

That is why the VisuPC status bar says *Fault 64* while the byte reads `C0`. A new
interface must (a) mask to `BITS` and (b) list **every** set bit (several faults can be
active at once). Small non-bitmap enums (`CAPTEUR`, `TRACTION`, `PROCEDURE`, …) are plain
3-digit decimal codes (`003` = `BANDE`).

The two bitmap fields are `DEFAUT` (`0x00800`) and `DEF1` (`0x00822`), both 7 bits; a real
board reading `0x18` on both means codes **008** (`SUSPENSION DEPART.`) **and 016**
(`FIN DE COURSE EN REVISION (FREV)`). `tools\icangui-web.ps1` (`Get-FaultWords`) and the
**Menu (LCD)** tab decode them this way, one row per active code.

**Where the words come from matters.** `iCan.vpc` *references* `@DEFAUT` but **defines no
such table**; the only complete fault wording in this repo is the master
`visupc.vpc [@Defaut]` — **101 French entries**, which is what `out\visupc-enums.csv`
holds. The **English** sentences for the same codes live only inside the firmware image
(`out\ican-fw-menutext.csv`, pool `0x03A481`/`0x03AE76`) and are not mapped to codes yet.
`LANGUE` (`0x0003D`) selects which table the board itself shows.

### 3.1 The last ten faults: `D0…D9` at `0x00300 + 12·n`

The parameter page carries a **fault history**, ten entries of five fields each:

| offset | field | bits | notes |
|---|---|---|---|
| `+0` | `DnCODE` | 7 | same `@DEFAUT` bitmap as `DEFAUT` |
| `+1` | `DnPOSITION` | 6 | level at which it happened |
| `+2` | `DnINFO` | 16 | bit list (`DIX,HUIT,SIX,ZAR,ZPV,ZPO,GV,MO,MVT,PARBANDE`) |
| `+4` | `DnDATEHEURTE` | 32 | packed: min 0-5, hour 6-10, day 11-15, month 16-19, year 20-31 |
| `+8` | `DnALTITUDE` | 32 | `###.###m` |

Cross-checked against a real dump (`board_param\ICAN\…\seydani 1door.par`): `D0DATEHEURE =
7DF762CA` decodes to **2015-07-12 11:10**, and the same dump stores the codes as plain
decimals when several bits are set (`024` = 8+16) and as the decoded sentence when only one
is. `tools\icangui-web.ps1` (`Get-FaultLog`) shows the ten entries with wording in FR, EN or
FA.

Scope of the table: `[@Defaut]` holds **101 entries, `001`–`108`**. Only weights ≤ `064` are
reachable from the 7-bit `DEFAUT` / `DEF1` fields; the higher codes must belong to another
fault word — the 32-bit `Fault` at `0x008C8` (reads `0x7FFF0003`). That mapping is **not yet
confirmed**; treat codes > 64 as "table known, field unknown".

## 4. Generated artefacts (regenerate any time)

| File | Content |
|---|---|
| `tools\out\ican-defs.csv` | **427** rows: Device, Region, AddrHex, AddrDec, BitIndex, Bits, Type, Format, Decimals, Unit, EnumTable, Name, BitNames |
| `tools\out\ican-defs.json` | same, JSON — direct consumption by a new UI |
| `tools\out\ican-enums.csv` | **115** rows (device tables: `CAPTEUR`, `TRACTION`, `BOUPAL`, `SPG`, `EPG`, `DDRIVE`, `PROCEDURE`, `BLOCAGE`, …) |
| `tools\out\visupc-enums.csv` | **101** rows of master tables, incl. the full `[@Defaut]` fault list |
| `tools\out\ican-blocks.csv` | the **384** 16-byte requests covering both pages |
| `tools\out\ican-params.bin` | 1 024 B snapshot of `0x00000`–`0x003FF` |
| `tools\out\ican-vars.bin` | 5 120 B snapshot of `0x00800`–`0x01BFF` |
| `tools\out\ican-decode.md` | both snapshots decoded to engineering units (446 rows) |
| `tools\out\ican-fw-nametable.csv` | the firmware's **own** 190-entry descriptor table, joined with `ican-defs.csv` (see §8) |
| `tools\out\ican-fw-nametable.md` | the same join as a readable table |

```powershell
powershell -File tools\parse_vpc.ps1                 # iCan.vpc -> csv/json/blocks
powershell -File tools\parse_vpc.ps1 -Filter visupc -OutPrefix visupc
powershell -File tools\readpage.ps1 -Start 0 -End 0x3FF -OutBin ican-params.bin
powershell -File tools\readpage.ps1 -Start 0x800 -End 0x1BFF -OutBin ican-vars.bin
powershell -File tools\decode_vpc.ps1                # bins + defs -> ican-decode.md
```

The parser is device-agnostic: `-Filter 'A191' -OutPrefix a191` yields the full map of any
other Autinor board from its `.vpc`.

## 5. Parameter file format used by VisuPC itself

`PcCan2.par` shows the app's own save/restore format — a good model for import/export:

```
;PCCAN-V02 150224 (Parametres)
0300    |+OPTION     |                              |B8
0308    |AMSR        |FFAA                          |H16
0310    |ID0         |0010                          |H16
```

`ADDR |NAME |VALUE |TYPE`, fixed-width columns, `;` header
(`;<DEVICE>-V<xx> <YYMMDD> (Parametres)`), types `B8/D8/H8/H16/H32`. Values are the raw
integers (scaling lives in the `.vpc`, not the file), so a round-trip is loss-less.

## 6. Undeclared region `0x00400`–`0x007FF`

The device answers reads there with **stable, high-entropy bytes**
(`docs\ican-firmware.md` §3). It is not a documented page: `iCan.vpc` declares only
`%Parametres` and `%Variables`, and VisuPC never reads it. Treat it as "do not use".

## 7. Worked examples (live board, 2026-10-18)

| Addr | Field | Request | Raw | Meaning |
|---|---|---|---|---|
| `00000` | `NBNIV` | `3`+`00000` | `04` | 4 levels |
| `00004` | `PASBANDE` | `3`+`00000` | `BF 00` | 1.91 mm |
| `00010` | `ZARMO` | `3`+`00010` | `40` | 0.064 m |
| `003F8` | (build date) | `3`+`003F0` | `0A 25 10 19` | 2019-10-25 (BCD, matches `191025`) |
| `003FC` | `VERSION` | `3`+`003F0` | `FF F7 F7 FF` | 0xFFF7F7FF |
| `00800` | `DEFAUT` | `3`+`00800` | `C0` | fault 64 only (7-bit field) |
| `00812` | `CPUFREQ` | `3`+`00810` | `B8 1A` | 6 840 Hz (GUI 06.869) |
| `0081B` | `PILE` | `3`+`00810` | `64` | 100 % |
| `0081C` | `VALIM` | `3`+`00810` | `E8 00` | 23.2 V |
| `00828` | `DATE` | `3`+`00820` | `18 10 26 20` | 2026/10/18 |
| `0082C` | `HEURE` | `3`+`00820` | `09 26 11` | 11:26:09 |


---

## 8. The firmware carries its own copy of this map [verified structure]

The `.vpc` is not the only description of these addresses. `iCan.hex` contains a
**190-entry descriptor table plus the name strings themselves**, so most `0x2000xxxx`
literals in the decompile can be named instead of guessed. This is the firmware's own
answer to "what lives at this address", and it includes the bit-level names that the
`.vpc` keeps folded inside `B(...)`.

### 8.1 Where it lives

| Item | Address | Size |
|---|---|---|
| descriptor records | `0x212D4` | 190 × `0x24` = `0x1AB8`, last one ends `0x22D8C` |
| id index, `uint32` → record | `0x22D8C` | 190 × 4 = `0x2F8`, last word ends `0x23083` |
| name strings, NUL-terminated | `0x26710`–`0x26F8E` | `NIVINF NIVSUP NIVPRIN … BUSH ETB EMAK` |
| unit strings, shared | `0x2674B` `"m"`, `0x26F4D` `""`, `0x26F29` `"m/s"` | pointed at by `+0x20` |

Names are stored back-to-back with no padding (`0x26710` `NIVINF\0`, `0x26717` `NIVSUP\0`,
…), which is why `strings(1)` shows them as one long run. The same block also holds the
display labels (`Fault`, `Pos`, `Vitesse`) and the logger file names (`F0.log`…`F9.log`).

### 8.2 One record, 9 words

| Off | Type | Meaning | `PASBANDE` |
|---|---|---|---|
| `+0x00` | `char *` | name | → `"PASBANDE"` |
| `+0x04` | `uint32` | RAM address = **`0x20000000` + the address used in §1** | `0x20000004` |
| `+0x08` | `uint32` | kind: `0` plain (50), `2` bit/enum (111), `5` scaled time (21), `4` date, `6` (4), `7` (2), `1` (`Fault` only) | `0` |
| `+0x0C` | `uint32` | code list for kind `2`, else `0` | `0` |
| `+0x10` | `uint32` | flag word; `0x80000000` only on the live values (`Fault`, `Pos`, `Vitesse`, `DefPrec`, …) | `0` |
| `+0x14` | `uint32` | limit — `500` = 5.00 for `PASBANDE`, `240` = 240 s for `PORTES_TRCAME`, `59`/`23`/`31`/`12`/`2099` for the date fields, `2` for a two-state bit | `500` |
| `+0x18` | byte | width in bits | `0x10` |
| `+0x19` | byte | bit offset inside the word | `0` |
| `+0x1A` | byte | decimal places | `2` |
| `+0x1B` | byte | further flags, not decoded | `0` |
| `+0x1C` | `uint32` | element bit width — the stride of an array field (`0x20` for the `NIVEAUX*` bits) | `0` |
| `+0x20` | `char *` | unit string, `""` when none | → `""` |

`PASBANDE` therefore reads `0x20000004`, keeps bits `0..15`, and scales by `10^-2` — the
same rule as §2/§3, with the numbers taken from ROM instead of the `.vpc`.


### 8.3 The accessor, `sub_1E87E` [verified]

```c
uint32_t param_get(int id, int elem)          /* id is 1-based, 1..190 */
{
    rec = *(REC **)(0x22D8C + 4 * (id - 1));
    p   = (uint8_t *)rec->ram;
    if (elem) p += elem * (rec->elem_bits >> 3);
    v = *(uint32_t *)p;
    if (rec->bit_offset) v >>= rec->bit_offset;
    if (rec->width < 32) v &= (1u << rec->width) - 1;
    return v;
}
```

That is the whole of §2 and of the `.vpc` grammar implemented once, with the numbers read
from the table instead of from VisuPC. The body at `0x1E8AC` (absent from
`ican-fw.functions.csv`, so the linear sweep never registered it) is the reverse lookup: it
walks ids `1..0xBE` — the `cmp r1,#0xbe` in the code is the 190 bound — and returns
`(id, element)` for a given RAM address. The only other references to the index area are
`0x11280` and `0x11944`, and they load the word **after** the last index entry
(`0x23084`, a one-byte constant `0xD6`) as an opaque tag: it is not a 191st entry.

### 8.4 Match against `iCan.vpc`

`tools\fw-nametable.ps1` decodes the table and joins it with `ican-defs.csv`
(`tools\out\ican-fw-nametable.csv`, `.md`).

| Bucket | Count |
|---|---|
| records in the ROM table | **190** |
| name **and** address agree with `iCan.vpc` | 61 |
| name is a `B(...)` bit of the field at that address | 25 |
| address is declared by `iCan.vpc` under another name | 87 |
| name matches, address differs | 6 |
| firmware only (no `iCan.vpc` row) | 11 |
| `iCan.vpc` fields with no ROM record | 280 of 405 |

What the buckets mean:

* **`bit-match` (25)** — the firmware flattens `field` + `_` + `bit` into one identifier:
  `PORTES` bit 0 `DSERVSEL` becomes `PORTES_OPTION_DSERVSEL`, `OPTIONS1` bit `PRESENTE`
  becomes `PORTE1_OPTIONS_PRESENTE`, `CABINE1` becomes `PORTE1_CABINE`. Verified against
  the `BitNames` column of `ican-defs.csv` at the same bit offset.
* **`addr-only` (87)** — the address exists in `iCan.vpc` but under a different name, so the
  ROM row does **not** override the `.vpc`: it tells you what the firmware calls that cell
  (`PORTES_TRCAME` vs `TRCAME`, `PORTE2_*`, `SDRIVE_*`, `IBOUTON_*`). Those names come from
  the other boards of the family that share the first 1 024 bytes.
* **`addr-mismatch` (6)** — all in the live-value tail, all shifted:
  `Fault` `0x8D0` (vpc `0x8C8`), `Ercanv`/`Ercanh` `0x8E0`/`0x8E1` (`0x8D8`/`0x8D9`),
  `HEURE` `0x8EC` (`0x82C`), `Vitesse` `0x808`, `NSIMPLEX` `0xD4` (`0x76`). The table is a
  different vintage for this group: **use the `.vpc` for the wire map**.
* **`fw-only` (11)** — `DATEHEURE`, `MINUTE`, `JOUR`, `MOIS`, `ANNEE` (all at `0x8EC`, §8.5),
  `ZINTV1`, `SDRIVE_ISO`, `IBOUTON_BUZZER_FRE/NIV`, `Foptions_Progibb`, `TPARKING`.
* **`vpc-only` (280)** — fields whose address the table never names.

The two maps overlap like this: the table names **136 distinct addresses** (190 records,
because a field and its bits share one), and **85** of those also appear in the static xref of
`docs\ican-firmware-decompile.md` §7. **51** have a record but no literal anywhere in the code —
the whole `PORTE1_*`/`PORTE2_*` block, `VISU3`/`VISU4` (only `VISU1`/`VISU2` have literals), the
date fields at `0x8EC`: this build never touches them by fixed address. **40** are touched by
code but absent from the table — `00803` `POSPV`, `00804` `SECU`, `003FC` `VERSION` — status and
identity cells rather than operator parameters.

### 8.5 Bonus: the `'4'` record is a packed date/time [verified]

The five field records at `0x008EC` (plus the group record `DATEHEURE`) tile one 32-bit word,
and their limits are calendar ranges:

| Bits | Field | Limit |
|---|---|---|
| 0–5 | `MINUTE` | 59 |
| 6–10 | `HEURE` | 23 |
| 11–15 | `JOUR` | 31 |
| 16–19 | `MOIS` | 12 |
| 20–31 | `ANNEE` | 2099 |

That is exactly the `'4'` payload decoded in `docs\ican-core-structure.md` §4.3
(`min | hour<<6 | day<<11 | month<<16 | year<<20`), so the table confirms the field
boundaries and supplies the ranges. Neither store masks its input, so an out-of-range value
bleeds into the neighbouring field before the 32-bit store itself can overflow. The byte at
`0x200008F0` (also written by `'4'`) has no table entry.

### 8.6 Using it when reading the decompile

1. take the 5-digit address from `iCan.vpc` and add `0x20000000` — that is the literal the
   code loads, for `%Variables` as well (`00830` → `0x20000830`).
2. look that address up in `ican-fw-nametable.csv` (name, width, bit, decimals, unit);
   `ican-fw-param-xref.csv` and `ican-fw.literals.csv` then give the code addresses.
3. when the table and the `.vpc` disagree, the `.vpc` owns the wire protocol and the table
   owns the firmware's internal naming.
4. `tools\ghidra\name-ram-symbols.ps1` already does 1–2 for the decompile: of the 194 RAM cells
   the export touches, **42** are printed under the ROM name (`NIVPRIN`, `NBNIV`, `Pos`, `Def`,
   `TPV`, …) in `tools\out\ghidra\iCan.readable.c`. The byte at `0x200008EC` and the other
   **11** bytes that pack several records keep `RAM_xxxxxxxx` on purpose — naming a byte after
   one of its fields would mislead — and are described instead in
   `iCan.readable.c.symbols.csv` (`BehavesAs = RAM (bitfields: MINUTE 0..5, HEURE 6..10, …)`).

```powershell
powershell -File tools\fw-nametable.ps1     # -> ican-fw-nametable.csv / .md
```

The script only needs `tools\out\ican-fw.bin` (§4 / `tools\hex2bin.ps1`) and
`tools\out\ican-defs.csv`; the table base, stride and count are constants in it.

