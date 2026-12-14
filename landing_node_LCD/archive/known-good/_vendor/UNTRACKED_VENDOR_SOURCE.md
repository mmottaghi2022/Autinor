# Untracked vendor / reference firmware

Four directories under this repository contain firmware source that **Git does not track**. They are
listed because the repository must not lose them silently, not because they are known-good releases of
the LCD node.

None of them was copied, moved or modified by this task. Hashes below are recorded in the two
`*_SOURCE_SHA256.txt` files beside this document.

## 1. `can IO landing node/Firmware-1403-12-09 (V2.3)/` — **CanIO32 board, not the LCD node**

- 16 source files (`arm_cpuid.c`, `config.c`, `ican.c`, `keypad.c`, `main.c`, `SegTable.c`,
  `uart.c`, `uio.c` + headers), Keil µVision project `CanIO.uvprojx`, no `linker.ld`, no `build.ps1`.
- Has `ican.c` but **no** `lcd.c`, `nand.c`, `store.c`, `font.c`, `map.c`, `proto.c` — it is a keypad
  and I/O board, a different product from the panel node.
- **The "V2.3" in its folder name is that board's version, not the LCD node's V2.3.** Two different
  firmware families in this repository both reached a version numbered 2.3; the LCD node's V2.3 is
  documented in `docs/lcd-node-v2.3-milestone.md` and was built from `landing_node_LCD/firmware`.
  This is precisely the confusion the preservation policy exists to prevent.
- Status: **untracked, source only on disk**. Not a node release, but the only copy of that board's
  firmware in this repository.

## 2. `landing_node_LCD/5inch display ips/Display5inch-Firmware 1398-11-08/` — display panel vendor firmware

- 147 source files, ~99 MB tree (includes vendor documentation and build outputs).
- This is the upstream reference the node's `lcd.c`, `font.c` and `crep.c` were derived from: same file
  names (`board.h`, `config.c`, `crep.c`), same CMSIS lineage (the `vendor-cmsis` junction in every
  firmware tree points *into* this directory).
- **The node builds depend on part of it.** `firmware*/vendor-cmsis` is a junction whose target lives
  under `Libraries/CMSIS` here. The 42 CMSIS files are tracked inside each firmware tree, so a clean
  checkout still builds — verified when `firmware_4` was rebuilt from a detached worktree — but the
  junction itself, and everything else in this tree, is untracked.
- Status: **untracked**. Recommended: record it (or at least its `Libraries/CMSIS` subtree) rather than
  rely on one machine holding it.

## 3. `landing_node_LCD/5inch display ips/…/Programmer 1400-08-20/` — vendor programming tool

- One artefact, untracked. Tool, not firmware. Recorded for completeness.

## 4. `firmware_4_src/firmware_4/` (repository root) — duplicate of the current tree

- 88 source files, 10.6 MB; contains `app/app.c`, `app/board.h`, `app/config.c` — the same shape as
  `landing_node_LCD/firmware_4`.
- **Provenance unknown.** It matches neither a tagged release nor a recorded build. It is *not* a source
  of truth and must never be edited or used to "restore" `firmware_4`.
- Status: **untracked duplicate**. Recommendation: confirm it is redundant, then delete it — a second
  unlabelled copy of the current tree is a trap, not a backup.

## What to do with these

Per policy rule 3, reference source needed to rebuild a release must be in Git. Practical choices:

| tree | recommendation |
|---|---|
| CanIO32 V2.3 | commit as-is (16 files, small) if that board is still supported; otherwise record here and discard |
| display firmware | commit `Libraries/CMSIS` at minimum; the full 99 MB tree may stay out of Git with its hash list committed |
| Programmer tool | commit if it is needed to flash a factory board |
| `firmware_4_src/` | delete after confirming it is redundant |

No action was taken: committing is outside this task, and deleting is never safe to do unasked.
