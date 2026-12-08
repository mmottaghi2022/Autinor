# V3.6 R6 — incremental NAND erase: implementation

Branch `fix/v36-nand-can-flow-control` · files `app/store.c`, `app/store.h`, `app/proto.c`

## 1. Before / after call graph

```
BEFORE (V3.5)                                    AFTER (R6)
-----------------------------------------------  ----------------------------------------------
RX ISR -> ring (31 slots)                        RX ISR -> ring (31 slots)
  PROTO_PollCan()                                  PROTO_PollCan()
    session_tick()                                   session_tick()
    ICAN_Service(); drain 31 frames                  ICAN_Service(); drain 31 frames
      handle_frame(OP_DATA, first)                     handle_frame(OP_DATA, first)
        STORE_Begin()                                    STORE_Begin()
          alloc_run()                                      alloc_run()
          for b in blocks: NAND_EraseBlock()  <-26 ms      record plan, UP_PREP  (NO NAND)
                                                       STORE_Tick()           <- NEW
                                                         erase ONE block; UP_READY when done
    PROTO_ServiceSession()                           PROTO_ServiceSession()
```

## 2. State machine

```
       STORE_Begin()  (validate + alloc_run)        STORE_Tick()  one block per call
UP_IDLE -------------------------------> UP_PREP ---------------------------------> UP_READY
   ^                                        |                                          |
   |                                        | erase failed -> 9, s_upOn = 0             |
   +---- STORE_End (commit or refusal), STORE_Abort, or any failure --------------------+
```

| transition | condition | source |
|---|---|---|
| IDLE → PREP | `STORE_Begin` accepted the object, `alloc_run` found a run | `store.c:639-641` |
| PREP → PREP | one `NAND_EraseBlock` succeeded, `s_upErased++` | `store.c:683-686` |
| PREP → READY | `s_upErased == s_upBlocks` | `store.c:685` |
| PREP → IDLE | erase returned `NAND_FAIL`: upload abandoned, return 9 | `store.c:668-681` |
| any → IDLE | `STORE_End` (success or refusal) or `STORE_Abort` | `store.c:802`, `:855-866` |

`STORE_Tick()` has exactly **one** call site — `proto.c:2029`, after the drain and before
`PROTO_ServiceSession()`. Because `PROTO_PollCan()` is reached from `PROTO_Poll()` (`main.c:508`),
`MENU_Run()` (`menu.c:239`) and `MENU_Demo()` (`menu.c:326`), every loop that can receive a frame
advances the plan, and no second owner can erase a block twice.

Returns: `1` one block erased, `0` nothing to do, `9` failure with the upload abandoned.
`proto.c` ignores the value on purpose: a `9` has already set `s_upOn = 0`, so the next DATA frame
is refused by the existing `STORE_Busy()` gate (`proto.c:551`) with NAK 7.

## 3. First DATA payload — preserved exactly once

`STORE_Begin()` is called from the first DATA frame (`proto.c:525`) and now returns before any NAND
work, so the next statement in `handle_frame` (`proto.c:597`) copies the 6 payload bytes into the
2 KB buffer and folds them into the CRC exactly as before. The accept path did not change; the
erase now happens *underneath* the buffer instead of before it.

**Runway recalculated from the code:** `2048 / 6 = 341` DATA frames × 222 µs = **75.7 ms** at
500 kbit/s. A ten-block object needs ten passes; even with the ring full at every pass (186 B per
pass) the buffer cannot overflow before pass eleven. The plan ends at pass ten — one pass of
margin — and **11 blocks (1.44 MB) is the hard limit** for which the §4 guard is provably
unreachable. The largest object the product sends is the 1.2 MB background = 10 blocks. Asserted
in `tests/model/prep_model.js` (`t_guard_unreachable_for_real_objects`).

## 4. The one new refusal — not a protocol change

`STORE_Data()`, **before copying** (`store.c:719-720`):

```c
if ((uint32_t)(s_upFill + len) > NAND_PAGE_SIZE && s_upState != UP_READY)
    return 6;
```

* Returns the **existing** code 6, which `proto.c:604-607` already turns into `ack(1,6)`. No new
  NAK, no new status, no capability bit, no format change.
* Placed before the copy, so a refused frame consumes nothing, does not touch the CRC and does not
  advance `want` — the host may simply re-send it.
* **Unreachable for every object up to 11 blocks** (i.e. everything the product sends, including
  the 1.2 MB background).
* If it ever fires, the host does a whole-object retry: wasteful, never corrupting. Recorded here
  rather than hidden, as the brief requires. **Recommendation: keep the documented 1.44 MB limit;
  do not add a preparation NAK unless an object above it is ever required.**

`STORE_End()` refuses the same way if the plan is incomplete (`store.c:764-774`) — that is what
guarantees criterion 7: an unprepared run can never be committed, so the final ACK cannot precede
a verified commit.

## 5. Abort, session expiry, ownership

* `STORE_Abort()` (`store.c:855-866`) clears the state and the plan and issues **no NAND command**.
* `STORE_Tick()` runs only from the main loop, so abort and expiry (`proto.c:272`) always land
  **between** two erase steps — the property the R5 fix relies on, preserved.
* A partly erased run is unreferenced by both directory generations: abandoning it is harmless,
  `alloc_run()` may reuse it, and erasing an erased block is idempotent.
* Carrier ownership, TARGET/UID rules, sequence and duplicate handling: **no line of `proto.c`'s
  frame guards changed.**

## 6. Cost (measured, not estimated)

| item | before | after |
|---|---|---|
| new state | — | 9 B (`s_upState` 1 + `s_upBlocks` 4 + `s_upErased` 4) |
| image RAM | 17,712 B (86.48 %) | **17,720 B (86.52 %)** |
| image flash | 50,780 B (90.16 %) | **51,136 B (90.80 %)** |
| spare RAM margin | 2,768 B | **2,760 B** (2,048 B stack reserve intact) |
