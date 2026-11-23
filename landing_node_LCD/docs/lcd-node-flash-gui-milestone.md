# Milestone — LCD node **flash GUI** (jumper-free programming through the vendor method)

## 0. The constraint that shapes everything

This board has **no BOOT0 jumper and no reset button**. The only way to arm the processor is the
**`PROGRAM` header**, pin 4 = `BOOT0` and pin 5 = `RESET`, driven by the FTDI adapter's two handshake
lines. That is exactly why the vendor's own programmer works the way it does, and it is the method this
GUI adopts — no manual arming step, ever.

Traced from `Display.SchDoc` (see `lcd-node-usb-and-boot-trace.md`): `BOOT0` = U1 pin 60 through `R23`
with `C19` to GND; `RESET` = U1 pin 7 through `R26`; `PA9/PA10` = USART1, the ROM loader's channel;
`PB2/BOOT1` is an off-sheet port that must be **0** for the loader.

Decompiled vendor behaviour (milestone §11), which is the reference we implement:

```
SetDTR(true)              -> the application boots        ("unarmed")
SetDTR(false)             -> the ROM loader boots         ("armed")
RTS low 20 ms             -> the reset pulse that makes either one happen
then 0x92 unprotect, 0x31 write, 0x21 go, and it re-enables RDP afterwards
```

Note the honest caveat: *which* handshake line reaches `BOOT0` depends on the adapter's cable, not only on
the schematic — on this bench the working pair was `BOOT0 = RTS`, `RESET = DTR`. The GUI therefore never
hardcodes a polarity: it sweeps and remembers.

## 1. What already exists (do not rebuild)

| piece | state |
|---|---|
| `/flash` page in `tools\icangui-web.ps1` | upload a `.hex`/`.bin`, pick a port, start, follow the log |
| `/api/flash/{ports,images,upload,start,log}` | image flattening (`.hex` → `.bin` at `0x08000000`), child process, tail follow |
| `landing_node_LCD\tools\ftdi-flash.ps1` | D2XX + AN3155 client: `0x7F` sync, polarity sweep, `0x92` unprotect with resync, `0x43` erase variants, `0x31` write, `0x21` go |
| `lcd-flash-romloader.ps1`, `lcd-rom-unprotect.ps1`, `rom-probe.ps1`, `ftdi-arm-now.ps1` | bench harness around the same loader |
| `stm32flash` | **cannot program this chip** (loader NAKs `0x43` and `0x44`) — diagnostic only |

## 2. Milestones

### M1 — arming is a solved problem (no hands on the board)
Arm, disarm and reset from the GUI alone; the winning polarity is discovered once and reused.

* acceptance: **10 consecutive arm/reset cycles** reach `0x7F ACK` without touching the board;
* the discovered map (`BOOT0 = RTS|DTR`, `RESET = …`) is printed once and cached in
  `tools\out\flash-arm.json` for the next run;
* an explicit **Disarm & run** action always ends with the node's console answering (`PING` → IDENT), i.e.
  the application really started.

### M2 — our loader is the default (this is the change started today)
`stm32flash` was preferred *regardless of the requested mode*, which is why the GUI looked broken: the
chosen backend refused the erase and never wrote a byte.

* `/api/flash/start` now defaults to `mode=d2xx` → `ftdi-flash.ps1`, and `stm32flash` runs only when
  `mode=stm32flash` is asked for explicitly;
* acceptance: a 33 KB image is written at `0x08000000` end-to-end from the page, the node boots, and the
  boot banner appears; the log contains one `RESULT: FLASH OK` line and no NAK in the write phase.

### M3 — read-out protection handled explicitly, never silently
A chip that came out of the vendor programmer is RDP-protected, and every erase NAKs until `0x92`.

* `0x92` is offered only after `0x43` NAKs *and* only when the page ticked **“clear protection (erases
  everything)”**; the log says loudly that the flash is being mass-erased;
* acceptance: protected chip → unprotect path taken and reported; unprotected chip → no `0x92` is sent
  (verified in the log), content survives.

### M4 — verification and recovery
* read back `0x11`/`0x12` over the written range and compare a CRC32 (not a byte-by-byte GUI slog);
* **Recover** action: arm → `0x92` → program → disarm, for a node whose application is dead;
* acceptance: deliberately truncate an image, flash, and the page reports mismatch instead of "OK".

### M5 — the page itself
* one primary button with the four phases visible (`arm → erase → write → verify → run`), a progress bar
  driven by the loader's own byte counter, and the raw log below it;
* a **Keep RDP off** checkbox (default on) so a node flashed from this GUI stays re-flashable — the vendor
  tool re-enables protection, which is why every vendor-flashed chip needs a mass erase;
* acceptance: a technician can flash a node without reading any document.

### M6 (later, optional) — jumper-free DFU
Add a `BOOT` command to the application that jumps to the ROM loader at `0x1FFFF000`, so firmware can be
updated over the Mini-USB without the FTDI lead at all. Kept last: it needs the app to be healthy, which is
precisely the case the PROGRAM header covers.


## 3. Test matrix (each row is one acceptance run)

| # | start state | action on the page | expected |
|---|---|---|---|
| 1 | node running our app, cable on `PROGRAM` | Flash | arm, write, verify, run; console banner afterwards |
| 2 | node in the ROM loader already | Flash | no arming needed, `0x7F` resync, writes |
| 3 | vendor-flashed node (RDP on) | Flash **+ clear protection** | `0x43` NAK → `0x92` → mass erase flagged in the log → write succeeds |
| 4 | vendor-flashed node (RDP on) | Flash, protection **not** ticked | fails fast with an explicit "loader is read-protected" message, no erase |
| 5 | app hung (no console, no CAN) | **Recover** | mass erase + program + run |
| 6 | wrong image (`.hex` for the boot area, or truncated) | Flash | verify step reports a mismatch, node still reachable |
| 7 | cable swapped (BOOT0/RESET on the other handshake line) | Flash | polarity sweep finds it and caches it; second run arms on the first try |

## 4. Risks and the answer to each

* **No reset button** → the only "reset" is the RTS/DTR pulse; if the loader is hung, the page must be able
  to retry the arm sequence (arm → `0x7F` ×N with backoff) before declaring failure. A hand power cycle is
  the fallback, and the document says so instead of pretending otherwise.
* **No jumper** → `BOOT0` cannot be forced by hand; without the FTDI adapter a node can only be updated
  through the application (CAN pack for content, M6 for firmware). That is a hardware limitation, not a
  software one.
* **Polarity is cable-dependent** → never hardcode; sweep, cache, print what was found.
* **`stm32flash` present on the machine** → it must never be selected implicitly again (M2).
* **RDP re-enabled by the vendor tool** → M3 refuses to erase silently; M5 defaults to leaving protection
  off so our nodes stay serviceable.

## 5. File map

| file | role after this milestone |
|---|---|
| `tools\icangui-web.ps1` | `/flash` page + `/api/flash/*`; picks the backend per mode (**M2 done**) |
| `landing_node_LCD\tools\ftdi-flash.ps1` | the loader: arming sweep, `0x92`, erase, `0x31`, `0x21`, verification (M1/M3/M4) |
| `landing_node_LCD\tools\lcd-flash-romloader.ps1` | plain-USB-TTL fallback (`mode=com`) |
| `landing_node_LCD\tools\lcd-flash-stm32flash.ps1` | diagnostic only |
| `tools\icangui-web.ps1` → `Get-FlashPage` | page UX (M5) |
| `docs\lcd-node-flash-gui-milestone.md` | this document |
