# Known-good firmware archive — index

**Status: prepared for review, NOT committed.** Nothing in this directory protects anything until it
is committed; until then these are ordinary untracked files. Nothing below was built, flashed or
changed; no firmware source, binary or build script was modified, moved or deleted.

Policy: [`../../FIRMWARE_VERSION_PRESERVATION_POLICY.md`](../../FIRMWARE_VERSION_PRESERVATION_POLICY.md)

## What this directory is, and is not

It records identities, not copies. For every release whose source is already tracked, the manifest gives
the full commit and the **tree object** — one hash covering every file in the tree — plus the blob ids
of the files that define the behaviour. That is stronger than a copy, because a copy can drift and
nothing tells you which one is the release. No tracked source is duplicated here.

The only binaries recorded are hashes; `v3.6-r6-rc/RELEASE_RECORD.txt` explains why its 1.7 MB package
is deliberately left outside Git (reproducible payload + recorded hashes).

## Status codes

| code | meaning |
|---|---|
| **G** | complete source tracked in Git — retrievable by commit, tree object recorded |
| **W** | source exists only in the working tree, **uncommitted** — one `git clean` from gone |
| **B** | source not recoverable; a compiled image exists on disk (hash recorded) |
| **N** | nothing recoverable — neither source nor a matching binary |
| **V** | validation evidence on record (see the evidence column; absence of **V** means no evidence was found) |

## Table — node firmware

| release | source | commit | tree object | binaries on disk | validation evidence |
|---|---|---|---|---|---|
| **V2.0** | **N** | — | — | none found | `docs/lcd-node-v2-milestone.md` (describes completion, not a flash) |
| **V2.1** | **B** | — | — | `lcdnode-full-v2.1.bin` 33000 B, `-v2.1-diag115200.bin`, `uploads\…v2.1.bin` | **V** `docs/lcd-node-v2.1-milestone.md` + `-handout.md` (bench session, COM5) |
| **V2.2** | **B** | — | — | `lcdnode-full-v2.2.bin` 40328 B | — |
| **V2.3** | **B** | — | — | `lcdnode-full-v2.3.bin` 47960 B, `uploads\…v2.3.bin` 42868 B | **V** `docs/lcd-node-v2.3-milestone.md`: "flashed and running V2.3 … 40 388 B" — **that 40 388 B image no longer exists**; both surviving files carry the name but not that size |
| **V2.4, V2.5** | **B** | — | — | present | — |
| **V2.6–V2.9** | **B** | — | — | present | **V** (partial) milestone docs describe fixes "found on a live node" / "after V2.6 was flashed" |
| **V2.10–V2.35** | **B** | — | — | 17 of the 26 versions present (10,12–29,31,34,35) | — |
| **V2.36** | **G** | `20f8f37` | `eaa24d24ff21d4b401416794343f5e23a7c2c51e` | `lcdnode-full-v2.36.bin` 51672 B | — |
| **V2.41** | **G** | `05d6db5` | `ab07e47951f59a829d9f460e99a574820eded788` | `lcdnode-full-v2.41.bin` 52112 B | — (commit subject: "landing call went out on the wrong CAN identifier") |
| **V2.56** | **G + W** | `00f0806` | `b46cfe62da1d9758fadf7aaf9cb48ab3aa7c8e15` (= the current `HEAD` tree of that directory) | `lcdnode-full-v2.56.bin` 52996 B, `FLASH-ME-v2.56-{bench-500k,field-100k}-full.bin` | **V** (weak) `docs/lcd-node-can-upload-diagnosis.md` |
| **V3.0** | **B** | — | — | `firmware_2\out\lcdnode-full-v3.0.bin` 54376 B | — |
| **V3.1** | **G** | `c7a0c60` | `fee8dff603115fd536c6b1ce8a849819df5a920f` | `lcdnode-full-v3.1.bin` 55108 B | — |
| **V3.2** | **G** | `54daf2c` | `0edf95a35d73f5965752868b9a88a9975fb02c55` | `lcdnode-full-v3.2.bin` 58372 B, `FLASH-ME-v3.2-bench-500k-full.bin` | — |
| **V3.3** | **W** | **none** | — | `firmware_2\out\lcdnode-full-v3.3.bin` 57820 B (+ `out\images\`, `uploads\`) | — |
| **V3.4** | **B** | — | — | `lcdnode-full-v3.4.bin` 61068 B (also **tracked** in `firmware_3/out/`) | — |
| **V3.5** | **G** | `cc758bd` | `59b572bf58821d07f2271ad96993331638d01ff3` | `firmware_3\out\lcdnode-full-v3.5.bin` 61304 B (**tracked**) | **V** (build-level) `VERSION.md`: "all three verified by strings/symbols inside the produced binary" — not a hardware observation |
| **V3.6** | **G** | `9c31513` (docs `8c1a15b`) | `8314907838bbca4f5cfd38a968dddeee272ebd3e` | tracked in `firmware_4/`; **plus the verified release candidate** `../v3.6-r6-rc/` | none — no hardware run yet |

## Other firmware in the repository (not node releases)

| tree | device | source | notes |
|---|---|---|---|
| `firmware/can_dongle/` | CAN↔WiFi bridge (ESP-IDF, CMake) | **G** — 12 tracked files, `main/slcan.c`, `wifi_bridge.c` | no version macro and no artefact in Git; validation unknown. Listed here because field traffic passes through it |
| root `firmware_4.rar`, `Display5inch-Firmware …rar` | archives | **G** (binary, in Git) | opaque `.rar`, not extractable proof of source. Not used as an archive entry |
| `can IO landing node/Firmware-1403-12-09 (V2.3)/` | **CanIO32** board — keypad, SegTable, uio; **not the LCD node** | **W/u** — untracked, 16 source files, Keil `CanIO.uvprojx` | see `../_vendor/UNTRACKED_VENDOR_SOURCE.md` |
| `landing_node_LCD/5inch display ips/Display5inch-Firmware 1398-11-08/` | display-panel vendor firmware | **W/u** — untracked, 147 source files, 99 MB tree | upstream reference for `lcd.c`/`font.c`. Same file |
| `landing_node_LCD/5inch display ips/…/Programmer 1400-08-20/` | vendor programming tool | **W/u** — untracked | tool, not firmware |
| `firmware_4_src/firmware_4/` | duplicate of `firmware_4` | **W/u** — untracked, 88 sources, 10.6 MB | provenance unverified; **not** a source of truth. Should be deleted once confirmed, never edited |

## Open source gaps

1. **V2.0–V2.35: source not recoverable.** Git history for the node starts at V2.36 (`20f8f37`), although
   that commit's own message covers "v2.24-v2.38". Nothing before it exists in this repository.
2. **V2.3: the validated image is gone.** The milestone records 40 388 B; the two files carrying the name
   are 47 960 B and 42 868 B. Only the version number survives, not the artefact that was validated.
3. **V3.0 and V3.4: source not recoverable.** Binaries only.
4. **V3.3: source exists only in the working tree** (`firmware_2/`, uncommitted, `APP_VERSION_MINOR 3`).
   See `../pending/PENDING_UNCOMMITTED_SOURCE.md`.
5. **Nothing in the V3 line has recorded hardware validation.** `VERSION.md` for V3.5 documents a
   build-level check ("verified by strings/symbols inside the produced binary"), which is not the same
   thing. The only explicit "flashed and running" statement in the repository is for V2.3.
6. **V2.56 has three uncommitted source edits** (`disk.c`, `ican.c`, `main.c`) including a functional
   change — the V2.52 post-commit reload moved into the main loop. Unprotected today.

## Retrieving a release

```
# exact source tree of a release (writes nothing into the repo)
git worktree add --detach C:\Temp\v256 00f08060573c9738151706f7cfe50b2a3ae9895f
git rev-parse HEAD:landing_node_LCD/firmware      # must equal the tree object in the manifest

# or a tar of just that subtree
git archive 00f0806 landing_node_LCD/firmware -o v2.56-node.tar
```

## Verifying the whole archive

Each `SOURCE_MANIFEST.txt` carries the commit, the tree object, the version macros and the blob ids of
the key files; `git rev-parse HEAD:<dir>` reproduces the tree object in one step. The binary inventories
carry SHA-256 per file so that a later rebuild in place is detectable.
