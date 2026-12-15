# versions/ -- per-version uncompiled source snapshots

Rule (2026-12-15, owner request): **whenever a new firmware version is created, first archive the
uncompiled sources of the version it replaces here**, in `versions/<version>/`, then change the source.

| folder | what it is | source commit |
|---|---|---|
| `v3.6/` | the V3.6 PRODUCTION baseline (what the node is running: 500 kbit/s build, sha256 A8673ACA...) | c0463b3 (tree 430924db) |

* A snapshot is the **real source files** (`app/*.c|*.h`, `boot/*`, `shared/`, build scripts, linker scripts,
  `VERSION.md`) copied before they are touched - not a compiled image. The `.bin`/`.hex` images live in
  `firmware_4/out/` (100 kbit/s build) and, for the 500 kbit/s production image, in `firmware/uploads/`.
* Every snapshot carries a `MANIFEST.txt` with the git HEAD / tree object and the SHA-256 of each file.
* `versions/` is the plain-language handout copy; the authoritative copy is still the git tree at the
  recorded commit (`archive/known-good/` records those).
* Status of `v3.7/`: **does not exist** - V3.7 was NOT created; the duplicate-PING investigation did not
  establish a cause, so no release change was justified (see `firmware_4/work/v37/V37_RELEASE_REPORT.md`).
