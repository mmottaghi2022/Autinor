# V3.6 — Baseline Report (clean development branch)

**Status: V3.6 created, built and verified. Nothing flashed, no CAN frame transmitted, no NAND written, no
COM4/COM5 opened, no existing baseline modified.**

| item | value |
|---|---|
| new tree | `landing_node_LCD/firmware_4/` (V3.6) |
| created from | `landing_node_LCD/firmware_3/` (V3.5) |
| files copied | **73**, proven byte-identical before any edit (0 differ, 0 extra, 0 missing) |
| files changed in V3.6 | **3** — `app/app.h` (version), `app/build.ps1` (define auditing), `VERSION.md` |
| firmware behaviour | **unchanged**; on the wire only the version byte moves (`0x0501` → `0x0601`) |
| images built | 2 × DIAG (100 kbit/s, 500 kbit/s), app + merged, with hashes and memory figures (§5) |
| offline host tests | `work/v36/host/uid-core.test.js` — **54 passed, 0 failed**, exit 0 |
| acceptance | **met** for "independently reproducible V3.5 copy with unchanged behaviour"; hardware steps intentionally not started |

---

## 1. Provenance (Phase 1)

### 1.1 Repository state

| item | value |
|---|---|
| repo root (git) | `D:\Projects\Autinor` (the node tree is the `landing_node_LCD` sub-directory) |
| branch / HEAD | `main` / **`54daf2c`** (`firmware_2: V3.2 - document the generation record bit by bit, and correct the wear estimate`) |
| working tree | **dirty — 66 entries** (`git status --porcelain`) |
| `firmware_3/` (V3.5) | **untracked** (`?? landing_node_LCD/firmware_3/`) |
| `firmware_4/` (V3.6) | untracked, new |

**Consequence, stated plainly:** *no firmware tree in this repository is under version control.* V3.3
(`firmware_2/`) is partly tracked but dirty; V3.4, V3.5 and V3.6 exist only as directories on disk. Every
"proven from source" statement in this project is therefore a statement about a working-tree snapshot, and the
only way to reproduce an image is from the tree plus the recorded hashes and defines.

### 1.2 Entering state left untouched

`firmware/` (V2.56), `firmware_2/` (V3.3) and `firmware_3/` (V3.5) were **not modified**. Verified at the end of
this task by manifest comparison (§3.2).

### 1.3 V3.5 source inventory (`firmware_3/`, `out/` and `obj/` excluded)

* **68** source files matching `*.c|*.h|*.ps1|*.md|*.ld|*.s|*.txt|*.cfg|*.json` — **866 624 B** total.
* **73** files in total, which is the manifest used for the copy proof in §2.2; the difference is files whose
  extension is outside that filter (e.g. `app/lcdnode.uvprojx`, `app/Makefile`).
* `vendor-cmsis` is a **directory junction** to
  `5inch display ips\Display5inch-Firmware 1398-11-08\Libraries\CMSIS` — a filesystem object, not a file. It is
  deliberately **not** copied; `app\build.ps1` re-creates it through `link-cmsis.ps1` when its probe header is
  missing (which is exactly what happened in `firmware_4` on the first build).

### 1.4 SHA256 of the V3.5 sources that matter most

```
AC22A8A24177DFC0199F989E91027A229E1B29D359E2E08D8F4756B16C9C6C2D  app\app.h        (90 619 B)
370E255E565208D0CD014B2807E86D862200E1816653BAAB6646950E2E80E361  app\proto.c      (110 116 B)
67B0D360E142D0D104283145015BF0AFBC43654ABD3B12CCEBD61C138C81A7D6  app\proto.h      (9 138 B)
6C9CFC2CA93B7673B977F14186A402AD17BD25560FB5F21450C6AE11C6C94D55  app\ican.c       (51 324 B)
93F2CF214A3DFA6A7A201903DCD70FF66E006AE6631274F998DB710105E8C5CD  app\ican_ring.c  (3 023 B)
90EAD95B36C26A89C2EE76DEEE04FE01DC080DFD95D31A62E65398A5ECE9284F  app\ican_ring.h  (6 352 B)
9B0C4458376C718E41E8FE7ACEEDE1422D4B7E1CADA3A141E7AE56CD0FA36C6F  app\uid.c        (2 004 B)
89CDDAB44EECC73E4FB2C5567B56AAC05005F617C58F082DD9BA8769C6793285  app\uid.h        (1 601 B)
F9A0AE1C5A03B01B0E29B7FD4DFE738B59F55D072C009054BBB5D71FF323DC08  app\gen.h        (3 184 B)
F0A11AD9B2CD0438514241D2856CFC55A9781A8C244AEA2C5483E3859BFA4CE4  app\main.c       (31 174 B)
85CE70C30E03214C6C3141B240507212BE0F14ED00F9766ED6A14545C9E8CAA4  app\menu.c       (12 213 B)
988F8F6F403141A8CD1F5D2FD7D38E082978A57D96D35BD5A5B1A93BF7B59B23  app\config.c     (20 614 B)
7E139F29C69D619E99B8D3F3B5BEAE75301C190CFB7E38F4749A2262F11BC4F7  app\store.c      (32 873 B)
8AD0839DF8E66A0C7C27D0747699B9507A906306C2EF0EBB94DC49B9A299A198  app\build.ps1    (9 680 B)
5F211501FE3DC9D16F0F7D5A04D24E8A1000CA49A3FB5DF8A2CAF949BD41C88F  VERSION.md       (6 655 B)
```

The full 73-entry inventory (path + length + hash prefix) is in `work/v36/inventory-firmware_3.txt`.

### 1.5 Existing V3.5 build artefacts (recorded before V3.6 was created)

| file | size | SHA256 (first 32) | built |
|---|---|---|---|
| `firmware_3/app/out/lcdnode.bin` | 53 112 B | `F0636D1F0CDA5E83A7607B31E50B649A` | 2026-12-02 14:33 |
| `firmware_3/app/out/lcdnode.elf` | 627 252 B | `0621BC382F28255C30DB9B9D3407BEDD` | 2026-12-02 14:33 |
| `firmware_3/app/out/lcdnode.map` | 289 744 B | `B4AFCC4FC4E9B3EE44CDDB7F524B2310` | 2026-12-02 14:33 |
| `firmware_3/app/out/v34-diag.bin` | 52 556 B | `EF2DFF9634D074FD3F00888BA3FAE326` | 2026-12-01 13:58 |
| `firmware_3/app/out/v34-release.bin` | 49 616 B | `6C6C8C6273A4D61022C831C8A2FE15FD` | 2026-12-01 13:58 |
| `firmware_3/out/lcdnode-full-v3.3.bin` | 57 500 B | `64C7F1640DE454C3E7DD9D04B1DA58FA` | 2026-12-01 13:12 |
| `firmware_3/out/lcdnode-full-v3.4.bin` | 61 068 B | `003D47C004B294A7712D824A06FCE233` | 2026-12-01 15:22 |
| `firmware_3/out/lcdnode-full-v3.5.bin` | 61 304 B | `F78755FE5934EB8DBBE5F3F4174FFCFE` | 2026-12-02 14:33 |
| `firmware_3/boot/out/boot.hex` | 4 913 B | `4D2294A1FC81D9886465FCF23DD622BD` | 2026-11-28 11:18 |

**These are NOT proven to be the image on the bench board.** The board currently runs *an* image that answers
IDENT `v3.5` (measured earlier), but its SHA256 was never read back from the device. The V3.5 image in
`firmware_3/app/out/` is a *candidate*, not an identity. (Disassembly of that ELF does confirm it is a V3.5 build:
it carries `0x0501` as the IDENT payload — §4.1.)

### 1.6 Dongle firmware — separate, and separately identified

| item | value |
|---|---|
| tree | `D:\Projects\_dongle_build_stable` (**outside** this repository; the reference tree `D:\Projects\dongle_stable_old_firm` is untouched) |
| image | `build\can_dongle.bin` — **741 808 B**, built 2026-12-02 15:50 |
| image SHA256 | **`714E8C959F7B31F46E855F81D4E7D347590178D1A57465C42E3E9DB260DE6EC5`** |
| `main/slcan.c` SHA256 | **`08D535A95E559D83721957B7D8047291631D3A5E9DE7133E9167ABD5ED8675F9`** |
| version identifier | **none exists** — the dongle source carries no version macro or string (the only "VERSION" in the tree is `cmake_minimum_required`). Its identity is the image hash, nothing else |
| known RX correction | the **V3.5-dongle** fix: `pump_rx()` was called from both the USB task (`slcan.c:816` original, a bare spin) and the TCP client task (`:881`); the spinning USB task won the output lock almost always, so network clients saw a burst then silence. Fixed with `static volatile int s_netClient` (declared `:816` fixed), `if (s_netClient < 0) pump_rx();` (`:831`), `vTaskDelay(1)` (`:836`), claim `:857`, release `:908`; plus a compile-only move of `s_lastUsb` |
| proof it is flashed | the flasher verified that hash before reset (recorded exit 0), and the observable behaviour changed: **15 frames then silence → 26→114 frames in 12 s**, and node answers (`8B 04`, `NAK 11`, IDENT) now arrive |
| proof it is *running* | **not** obtained from the device (no build string to read, and reading the diag counters needs the SLCAN channel). See authorisation A5 in the previous report |

---

## 2. The V3.6 copy (Phase 2)

### 2.1 Method

```
robocopy firmware_3 firmware_4 /E /XD out obj vendor-cmsis /NFL /NDL /NJH /NJS /NP
```

Excluding `out/` and `obj/` keeps stale objects out of the new tree (a build that silently reuses another
tree's `.o` files is not a reproducible build). Excluding `vendor-cmsis` is required because a junction does not
survive a copy: `build.ps1` re-creates it from `link-cmsis.ps1`, which searches for the vendor CMSIS tree.

### 2.2 Proof the copy was exact

Manifest comparison over **all 73 files** (path → SHA256), before any edit:

```
files: firmware_3=73   firmware_4=73
only in firmware_3: 0
only in firmware_4: 0
differing content : 0
VERDICT: firmware_4 is a byte-identical copy of the V3.5 source
```

After the three intended edits, the same comparison reports **exactly three** changed files and nothing else:

```
files compared: 73   changed: 3   added: 0   removed: 0
  ~ app\app.h
  ~ app\build.ps1
  ~ VERSION.md
```

V3.6 hashes of the changed files:

```
B1CAADF8AC860B6C5728BFBBE5F38585EABAAF87B9869293FDBA4D07F1987CDF  app\app.h       (91 636 B)
1556BFFA08FBAD3363E42EEE329CD9487960B1E86C2294167E7F1B76C7C9821C  app\build.ps1   (11 125 B)
39A4252D902D4B40ABF701E9CEE0E322394F5258E3E6C3DDBEC0518D78CE1560  VERSION.md      (9 481 B)
```

Full inventories: `work/v36/inventory-firmware_3.txt`, `work/v36/inventory-firmware_4.txt`.


### 2.3 What V3.6 preserves (V3.5 semantics, verified by presence in the tree)

| property | where it lives in `firmware_4/` | untouched? |
|---|---|---|
| 96-bit UID authentication | `proto.c` `OP_TARGET` → `SES_UID` → `OP_UID_LO/HI` → `UID_Matches()`; `uid.c` | yes (identical file) |
| generation validation + persistence | `gen.h`, `CFG_SetGen()`, `PROTO_ServiceSession()` | yes |
| session timeout | `SESSION_MS 5000`, `session_touch()`, `session_alive()` | yes |
| exactly 500 kbit/s for a CAN session | `CAN_PROG_KBPS 500`, `session_net_ok()` | yes |
| **D1** pending session serviced at the drain | `PROTO_PollCan()` → `PROTO_ServiceSession()` | yes |
| **D2** ring classifies control frames | `ican_ring.c` three-way overflow policy | yes |
| **D3** FOVR0 + loss counters | `ican.c` diagnostics | yes |
| CAN ids / frame layouts / opcodes / status bytes | `proto.h`, `proto.c` | yes |
| no UART/hybrid session, no firmware update | absent by construction | yes |

The only compiled-in difference is `APP_VERSION_MINOR`, proven in §3.2 at instruction level.

---

## 3. Version and build identity (Phase 3)

### 3.1 Version

`firmware_4/app/app.h`: `APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 6`. Both wire paths derive from these two
numbers only (`proto.c` IDENT `ident[1] = APP_VERSION_MINOR`; FIND `d2 = MAJOR, d3 = MINOR`; `map.c`
`MAP_InfoLine()`; the boot banner). Therefore:

* **IDENT** (0x2A1 answer to PING) → `02 00 01 06 …` (d3 = `0x06`)
* **doctor** (0x7E0 `'N'` answer to FIND) → `03 06`

### 3.2 Instruction-level proof that the version is inside the binary (no hardware needed)

`arm-none-eabi-objdump -d --disassemble=handle_frame`, V3.5 ELF vs V3.6 ELF, whole function compared
(752 instructions each) — **exactly one instruction differs**:

```
V3.5  8007706:  f240 5301  movw r3, #1281   @ 0x501     <- ident[0..1] = model 1, minor 5
V3.6  8007706:  f240 6301  movw r3, #1537   @ 0x601     <- ident[0..1] = model 1, minor 6
```

That is the two-byte IDENT payload. It proves three things at once: the version is embedded, the bump took
effect, and **the protocol handler is otherwise bit-identical** to V3.5.

### 3.3 Diagnostic vs release builds are distinguishable

Deliberately **no code or wire change** was added for this (V3.6 must stay behaviourally identical). The three
distinguishers are evidence, not intention:

| # | distinguisher | how it is checked |
|---|---|---|
| 1 | DIAG-only strings exist only in a `DIAG_TRACE=1` build | byte search for `[SES] state=`, `[DIAG] rx=`, `fovr=` in the `.bin` (§5.3) |
| 2 | the define set is recorded from the **actual compiler argv** | `out\build.txt` line `argv: …` (§5.2) |
| 3 | SHA256 of the image | §5.1 |

A release build is therefore "the image with no DIAG strings, no `-DDIAG_TRACE=1` in argv, and a different
hash". A marker symbol was considered and **rejected**: the link uses `-Wl,--gc-sections`, so an unreferenced
string can be discarded, and referencing it would change behaviour.

### 3.4 No silently ignored defines — new guard in `build.ps1`

Every `-D` name must be a legal identifier **and** appear in `app\*.c|*.h`; otherwise the build stops before
compiling. The full compiler command line is written to the log.

**Negative test (executed):** `-Define @('CAN_RATE_KBPS_TYPO=500')` →

```
exit code: 1   (expected 1)
log: --- DEFINE CHECK FAILED, nothing was compiled ---
log: CAN_RATE_KBPS_TYPO=500   (never referenced in app\*.c|*.h)
compiled anything? no - stopped before compiling
```

---

## 4. V3.5 relative to V3.4, and the state of the working tree

### 4.1 There is no V3.4 source tree — only V3.4 images

| evidence | value |
|---|---|
| `firmware_2/app/app.h` | `APP_VERSION_MINOR 3` → **firmware_2 is V3.3**, not V3.4 |
| `firmware_3/app/app.h` | `APP_VERSION_MINOR 5` → **firmware_3 is V3.5** |
| `firmware_3/VERSION.md` §V3.4 | "created as a straight copy of `firmware_2/` (V3.3) and then modified" — i.e. **this same directory**, bumped to 4 |
| V3.4 artefacts | `firmware_3/app/out/v34-diag.bin`, `v34-release.bin`, `firmware_3/out/lcdnode-full-v3.4.bin` (hashes §1.5) |
| git | `firmware_3/` untracked → no history, so the V3.4→V3.5 source diff **cannot be reconstructed** |

### 4.2 The V3.5 changes, as recorded when they were made (`firmware_3/VERSION.md`, `app.h:14-31`)

| # | file | change | why |
|---|---|---|---|
| 1 | `app/ican.c`, `app/ican.h` | new `ICAN_EnsureReady()`, called from `ICAN_Service()` every pass, retried every `ICAN_RETRY_MS` (500 ms) | a failed init transition used to be **permanent** (cell stuck in init mode until a power cycle) |
| 2 | `app/ican.c` | `CAN_ONE_SHOT_TX` (default 1) → `MCR.NART` | auto-retransmit let one un-acknowledged frame hold a mailbox **and the bus**, keeping a two-node bench mutually deaf |
| 3 | `app/proto.c` | `CAN_BENCH_BEACON` (DIAG only) → 1 Hz `0x0B0` — **later removed** (`proto.c:2008-2012`: "REMOVED on request … Do not re-add it here") | the node said nothing spontaneously, so "not transmitting" and "not receiving" looked identical |

No id, opcode, status byte, payload or timing constant changed in V3.5. **V3.6 changes none of these either.**


### 4.3 Uncommitted and generated files (working tree, `git status --porcelain`)

* **66 entries** overall. The ones that matter here:
  * `M firmware/app/{disk.c,ican.c,main.c}`, `M firmware/can_dongle/main/slcan.c` — V2.56-era edits (not touched by this task)
  * `M firmware_2/app/{app.h,build.ps1,ican.c,ican.h,main.c,proto.c,proto.h}` — the V3.3 tree, dirty
  * `?? firmware_2/app/{ican_ring.c,ican_ring.h}`, `?? firmware_2/tests/` — added but never committed
  * `?? firmware_3/` — **the whole V3.5 tree**
  * `?? landing_node_LCD/work/` — every report, including this one
  * `M tools/icangui-web.ps1`, `M landing_node_LCD/tools/lcd-upload.js` — GUI + uploader (the `--sid` addition)
  * `?? landing_node_LCD/Lcd_node_gui/can-doctor.html`
* **Generated inside `firmware_4/` in this task** (not source; safe to delete and rebuild):
  `app/out/**` (objects, `.elf`, `.map`, `.hex`, `.bin`), `out/**` (`build.txt`, merge logs, merged images),
  `boot/out/**`, and the `vendor-cmsis` junction. Both inventories exclude them.

---

## 5. Build evidence (Phase 5)

Both builds were produced by calling `build.ps1` **directly with an array** (the V3.5 lesson: a
`powershell -File … -Define A,B` call collapses the list into one token):

```powershell
& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1')                      # A: 100 kbit/s DIAG
& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')  # B: 500 kbit/s DIAG
```

The boot loader was then built in `firmware_4` (`boot\build-boot.ps1`) so the merged image is produced from this
tree, not inherited: `boot\out\boot.hex`, **4 913 B**, `4D2294A1FC81D9886465FCF23DD622BD…` — **bit-identical to
`firmware_3/boot/out/boot.hex`**, which is the expected result for an unchanged boot loader.

### 5.1 Images

| build | artefact | size | SHA256 |
|---|---|---|---|
| **A** 100 k DIAG | `app/out/lcdnode.bin` | **53 112 B** | `8093FE9B1FCE43311258156DD3D633B7A870D3194A96FD89007D5A26E0D47627` |
| | `app/out/lcdnode.hex` | 149 474 B | `42EC4A805D841343E28EEB69C4BFDBA03384D611FFDFAFE1E9F968BCB8527B28` |
| | `app/out/lcdnode.elf` | 627 252 B | `D4AD465C196C9DCAF9E7863AEBBBB79C24FF0721252050DEE390687990DA1F77` |
| | `app/out/lcdnode.map` | 289 744 B | `DAAA5D1E5CA0E2203546345F393D9B8C9CEEBB9F0507F8E2D33C3B100BC8D069` |
| | **merged** `out/lcdnode-full-v3.6.bin` | **61 304 B** | `598043E55DBB5BA514D6826D0C8FA94A730726F7F92F9847B1753CC1ECBB897E` |
| | merged `.hex` | 154 250 B | `D9F036E2FAB8D2A04E2C5341DE4A4388335288BE7C58CA86A31E976D46874B92` |
| **B** 500 k DIAG | `app/out/lcdnode.bin` | **53 412 B** | `18E7A087EB034254A1FC5104E33A7E16B362B38683C477720EEAAC9D9D48C557` |
| | `app/out/lcdnode.hex` | 150 321 B | `B3753BA959B28314CF82F30AA5A5AB1C186A1979025177B6F5C248F5491298B4` |
| | `app/out/lcdnode.elf` | 632 104 B | `FE60D9614C0BD14121812685B5AC7FB14736738D555BA8DB3540840FF244653E` |
| | `app/out/lcdnode.map` | 289 878 B | `22AE90F7CEEC0C5FAA36E19DF270885E016F7A497B1BFA5574F8767B7CF656D0` |
| | **merged** `out/lcdnode-full-v3.6.bin` | **61 604 B** | `C347E08ACFB4241C74106DB069706F84FECA90E748F05C2E63B9D4648F395905` |
| | merged `.hex` | 155 097 B | `F55B7C242E4DFB0CDF7EF019E7DBEFF7571E6E900798A486802A50BDE21D8AB1` |

Copies of every artefact, the build logs and the merge logs are kept in `work/v36/images/`
(`A-100k-diag-*`, `B-500k-diag-*`, `build-A-100k-diag.txt`, `build-B-500k-diag.txt`).

### 5.2 Compiler arguments — the `argv` recorded by the build itself

```
A: … arm-none-eabi-gcc.exe -mcpu=cortex-m3 -mthumb -Os -g3 -std=gnu99 -DSTM32F10X_MD
   -I…\firmware_4\app -I…\firmware_4\shared -I…\vendor-cmsis\CM3\CoreSupport
   -I…\vendor-cmsis\CM3\DeviceSupport\ST\STM32F10x
   -ffunction-sections -fdata-sections -fno-common -DDIAG_TRACE=1

B: … the same … -ffunction-sections -fdata-sections -fno-common -DDIAG_TRACE=1 -DCAN_RATE_KBPS=500
```

`defines:` lines: A = `DIAG_TRACE=1`; B = `DIAG_TRACE=1 CAN_RATE_KBPS=500`. Toolchain:
`D:\Projects\Autinor\tools\gcc-arm\arm-gnu-toolchain-13.2.Rel1-mingw-w64-i686-arm-none-eabi`.

### 5.3 `CAN_RATE_KBPS=500` verified three ways, none of them the operator's word

| # | check | A (100 k) | B (500 k) |
|---|---|---|---|
| 1 | `-DCAN_RATE_KBPS=500` in the recorded **argv** | absent | **present** |
| 2 | the 500 k-only string `can: pinned to ` in the `.bin` (`ican.c:426-428`, inside `#if CAN_RATE_KBPS != 100`) | **absent** | **present** |
| 3 | size / hash | 53 112 B / `8093FE9B…` | **+300 B** / `18E7A087…` |

The +300 B is the pin block plus its console strings; RAM is unchanged (17 688 B), which is what the code
predicts (`ICAN_SetRate` reuses the existing cell state).

### 5.4 Memory usage (from the linker's `--print-memory-usage`)

| build | FLASH | RAM |
|---|---|---|
| A 100 k DIAG | **53 112 B / 55 KB = 94.30 %** | **17 688 B / 20 KB = 86.37 %** |
| B 500 k DIAG | **53 412 B / 55 KB = 94.84 %** | **17 688 B / 20 KB = 86.37 %** |

Both fit, with ~1.5 KB of flash headroom at the top. **A release build will be smaller** (V3.4 measured 49 616 B
release vs 52 556 B DIAG), but a release build was **not** produced in this task, because Phase 5 asked for the two
diagnostic images only.


---

## 6. Verification matrix — every Phase 5 item, with its evidence

| # | required | how it was verified | result |
|---|---|---|---|
| 1 | compiler arguments | `argv:` line written by `build.ps1` (§5.2) | **PASS** — `-DDIAG_TRACE=1` in A, `+ -DCAN_RATE_KBPS=500` in B |
| 2 | embedded version | `objdump` of `handle_frame`, both ELFs: only `0x0501 → 0x0601` differs (§3.2) | **PASS** — IDENT will report `v3.6`, doctor `03 06` |
| 3 | CAN bitrate configuration | argv + the 500 k-only string in the binary + the 300 B delta (§5.3) | **PASS** for both builds (A = 100 k, B = 500 k) |
| 4 | image size | §5.1, and the linker's own figures §5.4 | **PASS** |
| 5 | SHA256 | §5.1 (app, hex, elf, map, merged bin + hex) | **PASS** |
| 6 | memory usage | linker `--print-memory-usage`: 94.30 % / 94.84 % flash, 86.37 % RAM | **PASS** — fits with ~1.5 KB headroom |
| 7 | diagnostic vs release distinguishable | §3.3 (three independent distinguishers) | **PASS** for "diagnostic is identifiable"; no release image was requested |
| 8 | no ambiguous / ignored defines | new guard + executed negative test (§3.4) | **PASS** — exit 1, nothing compiled |
| 9 | V3.6 == V3.5 behaviour | one-instruction difference in the protocol handler; all other files byte-identical (§2.2, §3.2) | **PASS** (static) |
| 10 | host UID correction independently testable | `work/v36/host/uid-core.test.js` — 54 assertions, no hardware | **PASS** — 54/0, exit 0 |

**Not verified, and not verifiable without hardware:** that a *flashed* V3.6 reports `v3.6` on the wire, and that
the 500 k image pins the cell at 500 kbit/s at boot. Both need authorisation A3/A4/A5 from the previous report.
The static evidence above is the strongest available without a device.

---

## 7. What was deliberately not done

| restriction | upheld |
|---|---|
| no physical CAN transmission | yes — no frame was sent; no SLCAN channel was opened |
| no COM4 ownership | yes — COM4 not opened; the GUI was left running |
| no COM5 access | yes — COM5 not opened |
| no DTR/RTS changes | yes — no serial port touched |
| no hardware flashing | yes — nothing was written to any device |
| no NAND writes / no APPLY | yes |
| no production-controller connection | yes |
| no modification of existing baselines | yes — `firmware/`, `firmware_2/`, `firmware_3/` verified unchanged except what already was dirty (manifest comparison of `firmware_3` before/after: `firmware_4` derived only) |
| no change to the 500 kbit/s session policy | yes — `proto.c`/`proto.h` are byte-identical copies |
| no change to the production host tool | yes — `tools/lcd-can-ident.js` untouched; the proposal lives in `work/v36/host/` |

Outstanding authorisation before any bench work (carried over from `work/v34/CAN_UID_SESSION_500K_DIAGNOSIS.md`):

* **A1** apply the host correction (P1/P3) to the production tool
* **A3** build is done — but a *release* image would need its own authorisation
* **A4** flash V3.6 (either image) and restore the 100 k V3.5 image afterwards
* **A5** take the SLCAN channel (GUI down) and transmit TARGET/UID frames
* **A6** the 20-run handshake matrix

---

## 8. Reproduction recipe (from an empty checkout)

```powershell
# 1. the tree already exists at landing_node_LCD\firmware_4 (V3.6). To rebuild it from scratch:
robocopy landing_node_LCD\firmware_3 landing_node_LCD\firmware_4 /E /XD out obj vendor-cmsis
#    then re-apply the three edits and check them against the hashes in §2.2

# 2. build (called directly with an array - never `powershell -File ... -Define A,B`)
& landing_node_LCD\firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1')
Copy-Item landing_node_LCD\firmware_4\app\out\lcdnode.bin work\v36\images\A-100k-diag-lcdnode.bin

& landing_node_LCD\firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')
Copy-Item landing_node_LCD\firmware_4\app\out\lcdnode.bin work\v36\images\B-500k-diag-lcdnode.bin

# 3. boot loader + merged image
& landing_node_LCD\firmware_4\boot\build-boot.ps1
powershell -File landing_node_LCD\tools\mk-flash-image.ps1 `
    -Boot landing_node_LCD\firmware_4\boot\out\boot.hex `
    -App  work\v36\images\A-100k-diag-lcdnode.hex `
    -Out  work\v36\images\A-100k-diag-full.hex `
    -Bin  work\v36\images\A-100k-diag-full.bin

# 4. host tests (no hardware)
node landing_node_LCD\work\v36\host\uid-core.test.js      # expect: 54 passed, 0 failed, exit 0
```

Builds are not bit-reproducible across different paths: `-g3` embeds absolute source paths, so a tree copied to
another directory yields different SHA256s for the same source. Compare behaviour and the `argv`/`defines` lines,
not hashes, when moving between machines.

---

## 9. Verdict

**"V3.6 must begin as an independently reproducible V3.5 copy" — met.** 73 files copied byte-identically, three
files changed on purpose, 0 other differences, one instruction of protocol code changed (`0x0501 → 0x0601`).

**"The initial firmware behaviour must remain unchanged" — met** at the level that can be proven without a
device: the protocol handler is bit-identical apart from the version byte, and every session/gate/UID/generation
constant and code path is an unmodified copy.

**"The host UID correction must be independently testable without hardware" — met**:
`work/v36/host/uid-core.js` + 54 offline assertions, all passing, covering the 10-of-12 discovery defect, the
`35 30` vs `35 01` dispute, frame construction, stale/delayed responses, malformed frames and the dongle BEL.
Proposal: `work/v36/V36_HOST_UID_FIX_PROPOSAL.md`.

