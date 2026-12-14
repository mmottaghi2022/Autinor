# Pending: source that exists only in the working tree (NOT known-good)

Two trees contain **uncommitted source**. Neither is a validated release; both would be lost by
`git clean -xdf`, `git checkout .`, `git stash`, or a careless `git worktree remove --force`. This file
exists so that the loss is a decision instead of an accident.

Nothing in this file has been executed. No commit was made.

---

## 1. `landing_node_LCD/firmware` — three edits on top of V2.56

```
 M firmware/app/disk.c      7 +      0 -     console lines in meta_save/DISK_Init ("V2.45" comments)
 M firmware/app/ican.c     85 +     14 -     TX/wait path of the V2 line
 M firmware/app/main.c     22 +      0 -     boot-step tracing AND the V2.52 post-commit reload moved
                                             out of OP_END into the main loop (functional, not cosmetic)
```

The reload change is a real behaviour change: `FONT_Load/LAYOUT_LoadAll` repaint from NAND after a commit
used to run inside the END handler, which starved the next object's BEGIN. Committing these edits
therefore changes the V2.56 release; they must be committed as a **new version** (for example V2.57)
under the preservation policy, not folded into "V2.56".

Suggested preservation, for review:

```
git add -- landing_node_LCD/firmware/app/disk.c \
           landing_node_LCD/firmware/app/ican.c \
           landing_node_LCD/firmware/app/main.c
git commit -m "V2.57: boot-step tracing and the post-commit reload in the main loop"
```

Before committing, confirm the version macro was bumped; if it is still `APP_VERSION_MINOR 56`, the
commit would silently change what "V2.56" means — which is exactly the failure the policy forbids.

## 2. `landing_node_LCD/firmware_2` — the V3.3 working tree

Committed state is V3.2 (`54daf2c`, tree `0edf95a35d73f5965752868b9a88a9975fb02c55`).
The working tree says `APP_VERSION_MINOR 3`.

```
 M app/app.h          33 +   1 -
 M app/build.ps1       1 +   1 -
 M app/ican.c        585 + 119 -
 M app/ican.h         25 +   5 -
 M app/main.c         18 +   3 -
 M app/proto.c       610 +  84 -
 M app/proto.h         3 +   0 -
?? app/ican_ring.c          1658 B   (new)
?? app/ican_ring.h          3757 B   (new)
?? docs/stage3-uid-confirm-diagnosis.md   24966 B   (new)
?? tests/                             2 files  (new)
```

≈1 275 inserted lines across seven files plus four new paths: this is a whole release's worth of work
that exists in exactly one place. `ican_ring.c/.h` appear to be the ring that later became
`firmware_4/app/ican_ring.c`; the two are **not** the same files (different directories, different
histories) and must not be assumed interchangeable.

Suggested preservation, for review — as a commit on its own branch, because V3.3 is not validated:

```
git switch -c v33-work-in-progress
git add -- landing_node_LCD/firmware_2/app/app.h \
           landing_node_LCD/firmware_2/app/build.ps1 \
           landing_node_LCD/firmware_2/app/ican.c \
           landing_node_LCD/firmware_2/app/ican.h \
           landing_node_LCD/firmware_2/app/main.c \
           landing_node_LCD/firmware_2/app/proto.c \
           landing_node_LCD/firmware_2/app/proto.h \
           landing_node_LCD/firmware_2/app/ican_ring.c \
           landing_node_LCD/firmware_2/app/ican_ring.h \
           landing_node_LCD/firmware_2/docs/stage3-uid-confirm-diagnosis.md \
           landing_node_LCD/firmware_2/tests
git commit -m "firmware_2: V3.3 work in progress (unvalidated)"
```

Label it "work in progress", never "known-good": there is no flash record, no bench record and no
version read-back for V3.3 anywhere in this repository.

---

## Why not snapshot them into `archive/` instead

Because a copy inside an uncommitted `archive/` directory is exactly as fragile as the original, and it
creates a second file that will drift. The only durable fix is a commit; the preservation policy allows
a snapshot only for source that has no other home.
