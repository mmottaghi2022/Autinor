# Project state and Git reconciliation — V3.6 / R6

**Scope.** Establish the real state of the Autinor landing-node project from the files and the Git
history, then commit the verified work that belongs in Git. No firmware was built, flashed, uploaded
or connected to any port; no CAN frame, NAND operation or serial session took place; nothing was
pushed or merged, and no existing commit was amended.

Starting point, verified rather than assumed:

```
branch   fix/v36-nand-can-flow-control
HEAD     9c31513ea56c3d13d53ec101bbc7343103974ea4
subject  fix(can): correct TX wait budget for APB access timing      (confirmed)
result   three commits carrying the reconciled work (68638d4, 243a4a5, 57eb39e), and a fourth
         that adds this report; `git log -1` names it. Later commits to this file only correct
         figures in it and are listed by `git log --oneline -- <this file>`
```


---

## A. Exact project identity

| question | answer | evidence |
|---|---|---|
| Current firmware directory | **`landing_node_LCD/firmware_4`** | it is the only tree with commits after the import: `8c4f667` (R6) and `9c31513` (C1) both touch `firmware_4/app`; `firmware/`, `firmware_2/`, `firmware_3/` have no post-import commit |
| Firmware version actually reported | **V3.6** | `firmware_4/app/app.h:13-14` `APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 6`; these two numbers feed the boot banner, the 1 Hz beacon, `MAP_InfoLine()` and both identification paths, so the version the application reports *is* 3.6 |
| Has the version advanced? | **No.** Still V3.6 | the only version change in this line was 3.5 -> 3.6 at the import; the R5 and R6 work is explicitly "no wire change" |
| Protocol version | **There is no separate protocol-version constant.** The wire identity is derived from `APP_VERSION`: IDENT `d3 = minor` (0x06), doctor answer `03 06` | `app.h` has no `PROTO_VERSION`; `proto.c` derives every identification byte from the two macros; `VERSION.md` states "no id, opcode, status byte or payload moved" |
| What R6 is | a **reliability milestone inside V3.6**, not a version: bounded CAN TX wait, NAND erase moved out of the DATA frame handler into `STORE_Tick()`, plus the C1 arithmetic correction of that bound | `8c4f667`, `9c31513`; `ican.c` and `store.c` comments marked "V3.6 R6" |
| Intended firmware target | **`firmware_4` (V3.6)**, built by `firmware_4/app/build.ps1`, merged to `out/lcdnode-full-v3.6.bin` | `build.ps1` names the merged image from `app.h` |
| Competing trees | `firmware/` (V2.56), `firmware_2/` (V3.3), `firmware_3/` (V3.5) are **historical baselines**; `firmware_3` is what `firmware_4` was copied from and is byte-identical apart from `app/app.h`, `app/build.ps1` and `VERSION.md`. `firmware_4_src/` (untracked, 157 files) is a **duplicate copy** of firmware_4 and is not a source of truth | `VERSION.md` §"What this tree is"; §C.3 |
| Branch with the latest intended development | **`fix/v36-nand-can-flow-control`** | it carries the 5 pre-existing commits, the three work commits of §F and this report; nothing behind `main` |
| Distance from `main` | `main` = `cc758bd` (the import, also `origin/main`); merge-base = `cc758bd`; **9 ahead, 0 behind** at `d72692e`, the commit that first added this report. After further commits `git rev-list --left-right --count main...HEAD` is authoritative | `git rev-list --left-right --count` |

Branch inventory:

```
* fix/v36-nand-can-flow-control           9c31513 -> 57eb39e   (8 ahead of main)
  fix/v36-session-expiry-lifecycle        e3ca2e7              merged into the branch at 539c936
  main                                    cc758bd   [origin/main]
  remotes/origin/fix/v36-session-expiry-cleanup  fa7ff4a      NOT an ancestor of HEAD
```

`origin/fix/v36-session-expiry-cleanup` (`fa7ff4a`, "Fix session expiry cleanup ownership") is an
**unmerged remote branch** that predates the local solution: the local branch solved the same problem
in `e3ca2e7`/`539c936`. It is not part of this branch's history and was not touched.

The four names must not be conflated: the directory is `firmware_4`, the firmware version is 3.6, the
protocol has no separate version, and R6 is a milestone *within* 3.6 delivered by two commits.

---

## B. Git state at the start

```
branch        fix/v36-nand-can-flow-control
HEAD          9c31513ea56c3d13d53ec101bbc7343103974ea4
parent        8c4f667c055b2d4215d59319064be4cb7fe431e9
main HEAD     cc758bd98fddb51e5cd9b845660492c5eec0c6fc   (= origin/main)
merge-base    cc758bd98fddb51e5cd9b845660492c5eec0c6fc
ahead/behind  5 ahead, 0 behind            (8 ahead after this task's three commits)
staged        0 entries
status        146 entries = 44 modified + 2 deleted + 100 untracked, 0 renamed
```

History of this branch (oldest first, `[import]` = the V3.6 baseline):

```
cc758bd  V3.6: add firmware_3 and firmware_4 (sources, docs, tests, build images)   [import]
e3ca2e7  V3.6 R5: make session_alive() a pure predicate; session_tick() owns expiry and cleanup
539c936  Merge branch 'fix/v36-session-expiry-lifecycle' into fix/v36-nand-can-flow-control
992d9b1  V3.6: NAND/CAN timing audit and flow-control design (documents only, no source change)
8c4f667  V3.6 R6: bounded CAN TX wait; NAND erase moved out of the DATA handler
9c31513  fix(can): correct TX wait budget for APB access timing
68638d4  docs(v36): add the R6 verification, hardware-validation and RX-cache reports      <- new
243a4a5  tools(programmer): keep the settings page, verify the whole image, boot after flash <- new
57eb39e  tools(can): fix the SLCAN answer parse and the 96-bit UID session, add the V3.6 uploader <- new
```

### B.1 Are there uncommitted changes newer than the last committed source?

**For `firmware_4` source: no.** Every change under `firmware_4` except the `out/` directories is a
build artifact: `git status --short -- landing_node_LCD/firmware_4` filtered to exclude `/out/`
returns **0** entries. The source in the working tree is exactly the source at `9c31513`, i.e. R5 +
R6 + C1. The dirty files were build output, host tools, other firmware trees, and unrelated workspace
noise — which is why the three commits below are tools + docs and contain no firmware source.

---

## C. Change inventory

Classification: **A** production source · **B** test / test infrastructure · **C** documentation ·
**D** development tool / host uploader · **E** build configuration · **F** generated build artifact ·
**G** diagnostic or investigation artifact · **H** unrelated or uncertain.

### C.1 Committed in this task — 18 files in 3 commits

| # | path | class | purpose | commit |
|---|---|---|---|---|
| 1 | `work/v36/R6_C1_INDEPENDENT_VERIFICATION.md` | C | independent challenge of the C1 26-cycle budget; states what is proven and what is not | `68638d4` |
| 2 | `work/v36/R6_HARDWARE_VALIDATION_PROCEDURE.md` | C | the bench measurements that would settle C1 — procedure only, never executed | `68638d4` |
| 3 | `work/v36/R6_BUILD_ARTIFACT_INTEGRITY_AUDIT.md` | C | proves the committed ELF is stale and a `-DDIAG_TRACE` build; proposes the artifact policy | `68638d4` |
| 4 | `work/v36/CAN_RX_CACHE_RAM_FEASIBILITY.md` | C | RX-cache design study: RAM budget and timing | `68638d4` |
| 5 | `work/v36/CAN_RX_CACHE_ARCHITECTURE_COMPARISON.md` | C | RX-cache design study: four architectures | `68638d4` |
| 6 | `work/v36/CAN_RX_CACHE_IMPLEMENTATION_RECOMMENDATION.md` | C | RX-cache design study: recommendation | `68638d4` |
| 7 | `landing_node_LCD/tools/ftdi-flash.ps1` | D | unconditional-until-proven-blank erase, whole-image verify, settings-page preservation, `-Dump`, `-UnprotectOnly` | `243a4a5` |
| 8 | `landing_node_LCD/tools/lcd-flash-stm32flash.ps1` | D | `-AppBaud` 921600 default, boot-over-COM verification after the write | `243a4a5` |
| 9 | `landing_node_LCD/tools/ftdi-boot.ps1` | D | corrected DTR/BOOT0 polarity documentation (code unchanged) | `243a4a5` |
| 10 | `landing_node_LCD/tools/com-listen.ps1` | D | corrected DTR comment (code unchanged) | `243a4a5` |
| 11 | `landing_node_LCD/tools/lcd-upload.js` | D | SLCAN answer-parse bug fix, both `--kbps` spellings, shared rate, PING abort, per-object retries, `--wipe`, `--sid`, real exit codes | `57eb39e` |
| 12 | `landing_node_LCD/tools/lcd-can-ident.js` | D | 96-bit UID session fix (`--uid`), watermark correlation, `connect` vs `open`, pure `parseArgs` | `57eb39e` |
| 13 | `landing_node_LCD/tools/lcd-can-doctor.js` | D | accepts the 0x7E0 answer, shared rate, `--watch`, 4 s connect timeout | `57eb39e` |
| 14 | `landing_node_LCD/tools/uid-core.js` *(new)* | D | pure UID/session primitives shared by the tool and the offline tests | `57eb39e` |
| 15 | `landing_node_LCD/tools/lcd-can-link.js` *(new)* | D | dongle↔node pair liveness check (V / S6 / F round trip) | `57eb39e` |
| 16 | `landing_node_LCD/tools/lcd-can-v36-upload.js` *(new)* | D | V3 session pack uploader (PING/TARGET/UID halves/BEGIN/DATA/END/APPLY) | `57eb39e` |
| 17 | `landing_node_LCD/tools/lcd-v36-upload-server.ps1` *(new)* | D | HTTP backend for the uploader on its own port, so the V2 GUI route is untouched | `57eb39e` |
| 18 | `landing_node_LCD/tools/stop-v36-upload.ps1` *(new)* | D | stops that backend by command line (HTTP.sys owns the port) | `57eb39e` |

The seven pre-existing modified files under `landing_node_LCD/tools/` — the ones this project has been
carrying deliberately — are **all in commits `243a4a5` and `57eb39e`**, and `git status` now shows
`landing_node_LCD/tools` completely clean. Their changes were read in full before committing and each
is a documented answer to a bench failure (see F.1–F.3).

### C.2 Excluded: the 37 remaining modified files

| path | class | purpose / why it is not in this checkpoint |
|---|---|---|
| `landing_node_LCD/firmware_4/app/out/lcdnode.{bin,elf,hex,map}` | F | generated by the last local build (the C1 image). Committing firmware binaries is explicitly out of scope, and these are unverified as a release |
| `landing_node_LCD/firmware_4/out/{build.txt, build-boot.txt, merge.txt}` | F | build logs: they embed a timestamp and absolute paths, so they are not reproducible (audit §5.2) |
| `landing_node_LCD/firmware_4/out/lcdnode-full-v3.6.{bin,hex}` | F | merged image of the C1 build; no manifest, not verified as a release |
| `landing_node_LCD/firmware/app/{disk,ican,main}.c` | H | the **V2.56** tree; not the current firmware, and the change is not part of this development line |
| `landing_node_LCD/firmware_2/app/{app.h, build.ps1, ican.c, ican.h, main.c, proto.c, proto.h}` | H | the **V3.3** tree; a separate backport effort whose purpose I could not establish from the source alone |
| `landing_node_LCD/Lcd_node_gui/index.html` | H | GUI work (+351 lines), unrelated to the firmware checkpoint |
| `landing_node_LCD/docs/lcd-node-car-write-debug-milestone.md` | C | a V2-era milestone document; accurate as history but not part of V3.6 — I did not verify its claims against the current source |
| `firmware/can_dongle/main/slcan.c` | H | ESP32 dongle firmware (SLCAN); a different product |
| `docs/HANDOFF.md`, `docs/internet-access.md` | H | top-level vendor reverse-engineering workspace notes |
| `tools/README.md`, `tools/build-firmware.cmd`, `tools/decode_vpc.ps1`, `tools/fw-menu.ps1`, `tools/fw-nametable.ps1`, `tools/ican-tap.ps1`, `tools/icangui-web.ps1`, `tools/icangui.ps1`, `tools/run-tunnel.cmd`, `tools/start-all.ps1`, `tools/start-gui.cmd`, `tools/start-gui.ps1`, `tools/start-tunnel.ps1` | H | the **vendor-firmware reverse-engineering / GUI** toolchain at the repository root (`icangui-web.ps1` alone is +1718 lines). Pre-existing work, unrelated to `firmware_4`, and not reviewed here |

All of these are **preserved exactly as they were** — nothing was reverted, cleaned, stashed or
checked out.

### C.3 Excluded: all 89 untracked files

**Large binary and media drops — class G/F, must never be committed (git would take on ~680 MB).**

| path | size | what it is |
|---|---|---|
| `MNUAL PDF/` | 597 MB | scanned manuals |
| `landing_node_LCD.zip` | 47.5 MB | a zip of a tree that is already here |
| `can IO landing node/` | 23.5 MB | vendor CAN-IO material |
| `packs/` | 13 MB | generated graphic packs (build inputs for the GUI, not source) |
| `landing_node_LCD/firmware_4.rar` | 2.5 MB | archive of this same tree |
| `board_param/` | 760 KB | vendor board parameter dumps |

**Downloaded toolchain — must never be committed.**

| path | size | what it is |
|---|---|---|
| `tools/gcc-arm/` | 1.46 GB | the Arm GNU toolchain that `build.ps1` discovers; re-downloadable, and `.gitignore` already excludes `*.exe`/`*.dll` |

**Duplicate or competing source — not a source of truth.**

| path | what it is |
|---|---|
| `firmware_4_src/` | a **second copy** of `firmware_4` (157 files, 11 MB). Competing tree: no commits, no build script provenance, and its state relative to `9c31513` is unknown. Not committed, not deleted |

**Build intermediates — class F.**

| path | what it is |
|---|---|
| `firmware_4/app/out/obj/`, `firmware_4/boot/out/obj/`, `firmware_4/tests/out/` | object files / link inputs of the last local build |
| `firmware_3/app/out/obj/`, `firmware_3/boot/out/obj/` | same for V3.5 |
| `work/v36/build/su/{app,config,crc32,crep,disk,font,ican,ican_ring,layout,lcd,main,map,menu,msc,nand,ota_layout_guard,proto,store,uart,uid,uio,usb}.o` | 22 objects from the size-audit build |
| `work/v36/build/warn/{new_store,orig_store}.o` | 2 objects from the warning comparison |

**Scratch, crash and local-state files — class G.**

`"flash exec .text"`, `hs_err_pid10520.log` (JVM crash dump), `"can prot.txt"`,
`landing_node_LCD/atlas_wifi.txt`, `landing_node_LCD/.vscode/`

**Other products and vendor-reverse-engineering material — class H.**

`docs/ican-can-live.md`, `docs/ican-canio-node.md`, `firmware/can_dongle_v2/`,
`landing_node_LCD/Lcd_node_gui/can-doctor.html`, `landing_node_LCD/docs/lcd-node-identity-milestone.md`,
`landing_node_LCD/firmware_2/app/ican_ring.c`, `landing_node_LCD/firmware_2/app/ican_ring.h`,
`landing_node_LCD/firmware_2/docs/stage3-uid-confirm-diagnosis.md`, `landing_node_LCD/firmware_2/tests/`

The `firmware_2` entries are a V3.3-era backport of the RX ring plus its tests. They belong to a
different tree and their correctness cannot be established from this task, so they stay uncommitted.

**`work/` scratch scripts and models — class G.**

`bench-probe.js`, `bus-liveness.ps1`, `can-upload-com.ps1`, `cap9.ps1`, `dongle-bridge-diag.ps1`,
`dongle-can-probe.ps1`, `dongle-wifi.ps1`, `flush-probe.ps1`, `gui-status.js`, `half-probe.ps1`,
`hybrid-session.ps1`, `nand_generation_model.js`, `nand_generation_model_results.txt`,
`node-uid-com5.ps1`, `phase2/`, `phase3/`, `ps-run.js`, `raw-once.ps1`, `session-hammer.ps1`,
`survey-dongle.js`, `tx-test.ps1`, `uart-session.ps1`, `uid-get.ps1`, `uid-reset.ps1`, `v34/`,
`v35/`, `wifi-scan.js`

**`work/` documents that were not committed — class C, but unverified here.**

`CAN_UID_SESSION_FAILURE_AUDIT.md`, `GRAPHIC_UPDATE_RATE_WINDOW_DESIGN.md`,
`GUI_MAINTENANCE_ARCHITECTURE.md` — plausible, but I did not verify their claims against the current
source, and the first one describes a defect that commit `57eb39e` has now fixed. Committing a report
I have not checked is exactly what the policy forbids, so they stay out.

**Root `tools/` scratch — class G/H.**

`can-floor.ps1`, `disasm/dump_ctx.js`, `disasm/label_scan2.js`, `disasm/label_survey.js`,
`ghidra/ExportAllDecomp.java`, `lcd-grab.ps1`, `serial-cmd.ps1`, `"start-gui - Shortcut.lnk"`

### C.4 Deleted tracked files (2) — class H, preserved as deletions

| path | decision |
|---|---|
| `.devcontainer/Dockerfile` | not committed: the deletion predates this work and removing a dev-container definition is a workspace decision, not a firmware one |
| `.devcontainer/devcontainer.json` | same |

### C.5 Totals

```
at the start   146 entries = 44 modified + 2 deleted + 100 untracked
committed       18 files    (6 docs, 4 programmer tools, 8 CAN tools; 0 firmware source, 0 artifacts)
now            128 entries = 37 modified + 2 deleted +  89 untracked
```

---

## D. R6 implementation status — verified in the source, not from the reports

| item | status in the current source | committed? | how it is covered | what is still unproven |
|---|---|---|---|---|
| **R5 session expiry** | `session_alive()` is a pure predicate; `session_tick()` is the sole owner of expiry and cleanup (`proto.c:186-198` comment, `proto.c:255` implementation, `SESSION_MS 5000` at `proto.c:75`). The state stays `SES_OPEN` until the manager expires it | **yes** — `e3ca2e7` + merge `539c936` | `expiry_model.js`, 86 assertions, **run and passing** | not exercised on a node; no hardware timeout was ever observed |
| **R6 incremental NAND erase** | erasing moved out of the DATA frame handler. `STORE_Tick()` is defined at `store.c:657`, declared at `store.h:45`, and called **once per pass at the top of `PROTO_PollCan`** (`proto.c:2029`), erasing at most one block | **yes** — `8c4f667` | `prep_model.js`, 58 assertions, **run and passing** | one-block-per-pass bound is modelled, not measured on silicon |
| **`STORE_Tick()` scheduling / call location** | exactly one call site in the main loop; never from a frame handler (`store.c:144`, `store.c:863` comments). The synchronous prep path in `STORE_UploadOpen` drains it in a loop (`store.c:1141`) | **yes** | same as above | the `store.c:1141` loop is not covered by any suite I ran |
| **`ican_tx()` bounded wait** | `ican_tx_budget()` at `ican.c:726`; the loop compares `spent >= budget` and returns 0 (`ican.c:752-758`), recording `s_txWaitMax` — no retry, by design (`ican.c:783`) | **yes** — `8c4f667` | `tx_budget_model.js`, 40 assertions, **run and passing** | the wait itself was never observed on a bus |
| **C1 26-cycle TX budget** | `ICAN_TX_FRAME_BITS 130UL` and `ICAN_TX_CYCLES_PER_ITER 26UL` (`ican.c:723-724`), `budget = 130*72000/(kbps*26)` (`ican.c:737-738`) | **yes** — `9c31513` | `tx_budget_model.js` (arithmetic, 720/1440/3600 iterations) | **26 cycles is CONDITIONAL** — derived from counting the compiled loop, never measured. See the note below |
| **RX ring** | `ican_ring.c/.h`, overflow policy classifies control frames (D2), loss counters | **yes** (import + R5/R6 untouched) | `ring_model.js`, 33 assertions, **run and passing** | — |
| **NAND page programming / directory commit** | `STORE_Data` / `STORE_End` in `store.c`; page program through `nand.c:347` and the directory commit path | **yes** | **not covered by the suites run here.** The C tests (`tests/session_expiry_test.c`, `tests/proto_session_test.c`, `tests/can_ring_test.c`) and the QEMU harness (`tests/run-c-tests-qemu.ps1`, `tests/qemu/*`) were **not** run: no host C compiler, and QEMU fails to start on this machine | silicon-level page program and commit ordering |
| **Final ACK/NAK behaviour** | `ack()` / NAK codes in `proto.c` (gap gate `ack(1,9)` at `:610`, NAK 7 gate around `:551`), END/APPLY session-id rules | **yes** | partially in `session_model.js` (40 assertions, passing); **no test asserts the END/APPLY NAK codes directly** | the exact NAK sequence on a real transfer |
| **Failed-upload recovery** | `STORE_Tick()` abandons the upload (`s_upOn = 0`) and the next DATA answers NAK 7, so the host retries the object — documented at `proto.c:2025-2028` | **yes** | not directly asserted by any suite I ran | the recovery path under a real timeout |
| **Host uploader compatibility** | V3 session uploader (`lcd-can-v36-upload.js`, new), V2 sender repaired (`lcd-upload.js`), UID primitives (`uid-core.js`) | **yes** — `57eb39e` | `uid-core.test.js` 54, `ident.test.js` 59, `v36-upload.test.js` 22 — **all run, all passing** | never spoken to a node: offline protocol-level only |

### D.1 Do the existing reports match the source?

**Yes, with one wording nuance worth recording.**

- `R6_C1_INDEPENDENT_VERIFICATION.md` calls the 26 cycles **CONDITIONAL — never measured**. The source
  comment at `ican.c:724` says *"measured 23-26 on the compiled loop"*, which reads as a bench
  measurement. It is not: those figures come from counting the instructions of the compiled loop
  (three APB1 reads of `CAN1->TSR`, `subs`, branch), as the independent verification recomputed.
  **The report's wording is the accurate one**; the comment's word "measured" means "counted in
  disassembly". Nothing else contradicts.
- `R6_BUILD_ARTIFACT_INTEGRITY_AUDIT.md` describes the committed binaries as stale — confirmed and
  unchanged by this task (the artifacts were not touched; see E).
- No report claims a hardware result, and nothing in the source depends on one.

### D.2 What is still unverified

Implemented and committed but **not** executed on hardware, in any task to date: the TX wait bound
under a real busy bus, the one-block-per-pass erase pacing against a real page-program time, the
END/APPLY NAK sequence, the recovery path after an abandoned upload, and NAND page programming with
the directory commit. The C and QEMU suites that would cover the last of these could not run here.

---

## E. Build and release status

Unchanged by this task: **no build was run, no artifact was regenerated, deleted or committed.**

| question | answer |
|---|---|
| Which tracked ELF/BIN/HEX/MAP are stale? | `firmware_4/app/out/lcdnode.{elf,bin,hex,map}` and `out/lcdnode-full-v3.6.{bin,hex}` in **HEAD**. The committed ELF is byte-identical to `work/v36/lcdnode-after-patch.elf`, carries the pre-R6 fixed 40,000-iteration TX wait, has no `STORE_Tick`, and contains `-DDIAG_TRACE`-only string literals. Proved in `R6_BUILD_ARTIFACT_INTEGRITY_AUDIT.md` §3.7; re-confirmed here that those files are still exactly as committed (worktree 628,040 B ELF / 59,332 B merged BIN, unchanged by this task) |
| Can the default flashing script still select a stale image? | **Yes.** `ftdi-flash.ps1` still defaults to the newest `firmware\out\lcdnode-full-v*.bin` (lines 57-62 of the committed file; `243a4a5` did not touch that block). On a fresh clone that glob matches the **stale committed** merged image |
| Are the current working-tree binaries diagnostic builds? | **No.** The worktree ELF is a release build: it contains `mov.w r2,#26` and `STORE_Tick`, and none of the three `DIAG_TRACE` literals. It is the C1 image of the committed source — but it is still unverified as a *release*, because nothing records or hashes it |
| Does a verified production release image exist? | **No.** No manifest, no release directory, no recorded hash anywhere in the tree. The 9 modified artifacts in the worktree are candidates, and nothing more |
| Flashing restriction | **Do not flash from this repository state.** A clone cannot produce a verified image without a build; the committed image is stale *and* diagnostic; the worktree image is unverified. `R6_HARDWARE_VALIDATION_PROCEDURE.md` assumes a build whose hashes are recorded first |
| Safe build status | `build.ps1` still writes into tracked paths (`app/out`, `out/`), so a build dirties 8 tracked files and there is no output-directory parameter. Building becomes safe once the artifact policy is applied — which this task deliberately did not do |

---

## F. Commit record

### F.1 `68638d4` — documentation

```
hash     68638d4b797c20084be76d1c1212b996059bcfcd
parent   9c31513ea56c3d13d53ec101bbc7343103974ea4
subject  docs(v36): add the R6 verification, hardware-validation and RX-cache reports
files    A work/v36/CAN_RX_CACHE_ARCHITECTURE_COMPARISON.md
         A work/v36/CAN_RX_CACHE_IMPLEMENTATION_RECOMMENDATION.md
         A work/v36/CAN_RX_CACHE_RAM_FEASIBILITY.md
         A work/v36/R6_BUILD_ARTIFACT_INTEGRITY_AUDIT.md
         A work/v36/R6_C1_INDEPENDENT_VERIFICATION.md
         A work/v36/R6_HARDWARE_VALIDATION_PROCEDURE.md       6 files, +1661
checks   git diff --cached --check clean (after trimming trailing blank lines at EOF in 4 files)
tests    none applicable (documentation only)
```

### F.2 `243a4a5` — programmer / serial host tools

```
hash     243a4a53a718784d86756bfac5bfbd1849287944
parent   68638d4b797c20084be76d1c1212b996059bcfcd
subject  tools(programmer): keep the settings page, verify the whole image, boot after flash
files    M landing_node_LCD/tools/com-listen.ps1              +6/-2
         M landing_node_LCD/tools/ftdi-boot.ps1              +32/-12
         M landing_node_LCD/tools/ftdi-flash.ps1            +181/-19
         M landing_node_LCD/tools/lcd-flash-stm32flash.ps1    +50/-3
                                                             4 files, +239/-30
checks   artifact guard: no .elf/.bin/.hex/.map/.o, no */out/ path; --check clean
tests    none executable off-hardware (these tools need the board)
```

### F.3 `57eb39e` — CAN host tools and the V3.6 uploader

```
hash     57eb39ec70096572a1078c9752a8f73a057290e4
parent   243a4a53a718784d86756bfac5bfbd1849287944
subject  tools(can): fix the SLCAN answer parse and the 96-bit UID session, add the V3.6 uploader
files    M landing_node_LCD/tools/lcd-can-doctor.js          +110/-7
         M landing_node_LCD/tools/lcd-can-ident.js           +287/-107
         M landing_node_LCD/tools/lcd-upload.js              +232/-40
         A landing_node_LCD/tools/uid-core.js                +245
         A landing_node_LCD/tools/lcd-can-link.js            +163
         A landing_node_LCD/tools/lcd-can-v36-upload.js      +545
         A landing_node_LCD/tools/lcd-v36-upload-server.ps1  +343
         A landing_node_LCD/tools/stop-v36-upload.ps1         +30
                                                             8 files, +1821/-134
checks   artifact guard clean; --check clean (after trimming a trailing blank line in 2 files)
```

This commit was attempted once and **aborted by its own guard** because two new files ended with a
blank line. The whitespace was trimmed and the commit then made; the first attempt created no commit
(`HEAD` was still `243a4a5` afterwards, verified).

### F.4 This report

The fourth commit contains only `work/v36/PROJECT_STATE_AND_GIT_RECONCILIATION.md`. Its hash is
whatever `git log -1` reports; nothing in the repository depends on it.

### F.5 Validation actually executed

```
powershell -NoProfile -ExecutionPolicy Bypass -File firmware_4\tests\run-tests.ps1
  rc = 0
  ring_model.js        33 checks, 0 failures
  session_model.js     40 checks, 0 failures
  expiry_model.js      86 checks, 0 failures
  prep_model.js        58 checks, 0 failures
  tx_budget_model.js   40 checks, 0 failures
  RESULT: all 5 JavaScript mirror program(s) pass;
          the 3 C program(s) were NOT run (no host C compiler)

node work/v36/host/uid-core.test.js      54 passed, 0 failed   rc 0
node work/v36/host/ident.test.js         59 passed, 0 failed   rc 0
node work/v36/host/v36-upload.test.js    22 passed, 0 failed   rc 0
```

**257 firmware-model assertions and 135 host assertions pass.** Not run and not claimed: the three C
test programs, the QEMU harness, any build, and anything requiring the board.

---

## G. Final Git status

```
branch        fix/v36-nand-can-flow-control
main          cc758bd        merge-base cc758bd      9 ahead, 0 behind   (at d72692e)
staged        0 entries
status        128 entries = 37 modified + 2 deleted + 89 untracked
```

The first revision of this section said "8 ahead": that counted the three work commits but not the
report commit itself. The figure is now pinned to `d72692e`, so later commits do not invalidate it.

- **Remaining modified (37)**: 9 `firmware_4` build artifacts and logs (class F, untouched), 7
  `firmware_2` sources and 3 `firmware` V2.56 sources (H), 13 root `tools/` scripts (H), the GUI
  `index.html` (H), 2 top-level `docs/` files (H), and the V2-era milestone document (C, but not part
  of V3.6).
- **Remaining deletions (2)**: `.devcontainer/*`, preserved as deletions.
- **Remaining untracked (89)**: listed in full in C.3 — large drops, the toolchain, the duplicate
  `firmware_4_src/`, build intermediates, `work/` scratch, and three unverified reports.
- **`landing_node_LCD/tools/`**: clean. All seven previously-modified files are committed.
- **Preservation confirmed**: no reset, clean, checkout, stash, rebase or amend was used at any point.
  Every excluded file is as it was; the `firmware_4` binaries in the worktree are untouched (628,040 B
  ELF, 59,332 B merged BIN — the same files as before this task).

---

## H. Recommended next development task

**Publish one verified, manifest-bound build of `firmware_4` — and make flashing refuse anything else.**

Reasoning from the evidence, not from the age of any report:

1. R6 is **complete in source and committed**: `STORE_Tick` is scheduled correctly, the TX wait is
   bounded and C1-corrected, and 257 model assertions cover the arithmetic and the state machines.
   There is no unfinished R6 implementation work in the code.
2. The one thing blocking every hardware step is the **identity of the binary**. A fresh clone cannot
   tell a release image from a diagnostic one, the committed image is both stale and a `-DIAG_TRACE`
   build, and the flash tool's default glob prefers whatever is newest in `out/`. Every measurement in
   `R6_HARDWARE_VALIDATION_PROCEDURE.md` would be worthless if the board runs the wrong image.
3. So the artifact policy (option C in `R6_BUILD_ARTIFACT_INTEGRITY_AUDIT.md` §7) is the smallest
   change that unblocks everything else, and it is already specified there step by step, with a
   manifest schema (§7.3) and an implementation plan (§8).

Concretely: build once with an isolated output path; verify the four markers in the bytes (`#26`
present, `STORE_Tick` present, no `40001`, no `DIAG_TRACE` literals); record the hashes in
`releases/v3.6-<commit7>/MANIFEST.txt`; untrack the 14 build artifacts with `git rm --cached` plus
ignore rules; and make `ftdi-flash.ps1` verify a manifest before writing. Only then does the hardware
validation procedure make sense — and its first measurement is the one that would turn C1's 26 cycles
from **CONDITIONAL** into fact.
