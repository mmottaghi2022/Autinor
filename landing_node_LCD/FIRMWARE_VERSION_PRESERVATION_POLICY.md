# Firmware version preservation policy

Applies to every firmware tree under `landing_node_LCD/` (and to any firmware added later under other
paths). It exists because a real loss has already happened: the V2.3 milestone records the validated
image as `firmware\out\lcdnode-full-v2.3.bin`, 40 388 B — the file that carries that name today is
47 960 B (and a second copy, 42 868 B, sits in `firmware\uploads\`). The release was silently rebuilt
in place. Source for V2.0–V2.35 was never committed at all: the first node commit is `20f8f37`
("v2.24-v2.38 firmware"), whose tree is V2.36.

The rules below are mandatory for anyone changing firmware in this repository.

## 1. A known-good release is immutable

A release that has been validated (on a bench or in the field) is closed. Its source directory, its
build inputs and its artefacts are not edited afterwards. A defect found later is fixed in a new
version with a new number — never by rebuilding the old one under the old name. If a rebuild of an old
version is genuinely required (toolchain gone, board to recover), it is published as a **new**
identifier (`v2.56-rebuild-1`) with the original artefacts left untouched beside it.

## 2. New development happens in a separate directory or branch

Work that changes behaviour starts either in a new firmware directory (`firmware_5/…`) copied from the
version it is based on, or on a branch that does not rewrite the release's history. `firmware_4` is the
current development line; `firmware/`, `firmware_2/`, `firmware_3/` are baselines and are not edited
except to correct a defect in the release they represent.

## 3. A validated release's complete source must remain retrievable in Git

"Complete" means: sources, headers, startup and linker scripts, build scripts, the project-specific
vendor dependencies the build actually consumes, and the documentation needed to rebuild it. A release
is not considered preserved because a binary exists, and not because the source happens to sit on one
developer's disk.

Tracked source is preserved by its commit and its tree object; the tree object is the identity to
record (one hash covers every file):

```
git rev-parse <commit>:landing_node_LCD/firmware_4      # -> the tree object of that release
```

## 4. Compiled binaries are not substitutes for source preservation

A `.bin`/`.hex`/`.elf` can restore a board, it cannot restore a project. Binaries are kept for
recovery, for evidence and for hashes — never in place of the source tree. Conversely, source on disk
without a commit is not preservation either: `git clean -xdf` deletes it and no history remembers it.

## 5. Every release must record its source commit, build configuration, toolchain and artefact hashes

Each release gets an entry under `landing_node_LCD/archive/known-good/<release-id>/` containing at
minimum: source commit (full hash) and tree object, version macros, build configuration (defines,
flags, linker script), toolchain identity (compiler and linker versions), artefact names with sizes
and SHA-256, and the evidence that the release was validated. When no toolchain or artefact is
available, the record says so explicitly rather than leaving the field blank.

## 6. A release must never be silently overwritten by a newer build

Build output is written to a path that identifies the build, never over an existing release artefact.
`build.ps1` currently names the merged image from the version macros only
(`lcdnode-full-v3.6.bin`), so two different builds of "V3.6" collide by design. Until the build is
changed to include the source commit or a build id in the name, an operator must copy each released
artefact out of `out\` into its archive entry **and record its hash there** before building again.

## 7. Experimental firmware must never be labelled known-good without validation evidence

A successful compile is not validation. "Works" requires a recorded observation: a flash with a
verified read-back, a bench session with the node answering and rendering, a field run — with date,
hardware, firmware version read back from the device, and what was checked. Diagnostic builds
(`-Define DIAG_TRACE=1`, `-SafeClock`, `STAGE1_NAND_SELFTEST`, or any name containing `diag`) are
never release candidates and are never archived as known-good.

## 8. Verify history and source are recoverable before restructuring a directory

Before moving, renaming, splitting or deleting a firmware directory, establish all three:

1. `git ls-files <dir>` is non-empty and the tree object at the release commit is recorded;
2. `git status --porcelain -- <dir>` shows **no** uncommitted source (build output only, and that is
   known to be regenerable);
3. a checkout of the release commit has been made and its tree object compared
   (`git rev-parse HEAD:<dir>`).

If any of the three fails, commit the missing work first, or take a snapshot, before touching the
directory. A directory whose source is untracked has no history to protect and must be committed or
archived before it is renamed.

## Implementation notes

- Index and status table: `landing_node_LCD/archive/known-good/README.md`.
- Per-release manifests: `landing_node_LCD/archive/known-good/<release-id>/SOURCE_MANIFEST.txt`.
- Binary-only inventory with hashes: `.../_binary-only-v2-line/BINARY_INVENTORY.txt` and
  `.../_binary-only-v3-line/BINARY_INVENTORY.txt`.
- Untracked vendor sources: `.../_vendor/UNTRACKED_VENDOR_SOURCE.md`.
- Work that is not yet committed and therefore not yet protected:
  `landing_node_LCD/archive/pending/PENDING_UNCOMMITTED_SOURCE.md`.
- A manifest records the source commit as a **tree object**; it is deliberately not a copy of the
  files. Duplicating tracked source into `archive/` is what this policy forbids, because two copies
  drift and only one of them is under history.
- Adding a release is a three-step operation: build once from a clean worktree at the commit, copy the
  artefacts into `archive/known-good/<release-id>/`, write the manifest with the commit, tree object,
  toolchain and hashes, then commit that directory on its own.
