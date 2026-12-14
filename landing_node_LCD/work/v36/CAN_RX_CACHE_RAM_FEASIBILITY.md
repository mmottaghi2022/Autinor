# V3.6 — CAN RX cache: RAM feasibility

Investigation only. **No production source, host tool, test, protocol or build file was
modified.** Branch `fix/v36-nand-can-flow-control`.

Every figure is labelled:
**[L]** linker-derived · **[S]** source-derived · **[C]** calculated here · **[E]** estimate
without measurement · **[U]** unknown without hardware.

---

## 1. The real RAM budget

Source of truth: `app/out/lcdnode.elf` (image of the current branch),
`arm-none-eabi-size -A`, `arm-none-eabi-nm -S`, and `app/linker.ld`.

### 1.1 Section map **[L]**

```
.isr_vector            268 B   @ 0x08000000   (flash)
.text               42,304 B
.rodata              8,144 B
.ARM                     8 B
.init_array              4 B
.fini_array              4 B
.data                   48 B   @ 0x20000000
.bss                15,612 B   @ 0x20000030
._user_heap_stack    2,052 B   @ 0x20003D2C   <- linker-enforced reserve, not live data
```

`app/linker.ld:21-22` declares `FLASH 55K @0x08002000` and `RAM 20K @0x20000000`; `:15` puts
`_estack` at the top of RAM; `:16-17` set `_Min_Heap_Size = 0x000`, `_Min_Stack_Size = 0x800`.

### 1.2 Exact occupancy **[L]**

| item | bytes |
|---|---:|
| `.data` | 48 |
| `.bss` | 15,612 |
| `._user_heap_stack` (heap 0 + 2,048 stack reserve, aligned) | 2,052 |
| **image RAM used** | **17,712** |
| RAM total | 20,480 |
| **arithmetic margin to `_estack`** | **2,768** |

This reproduces the build report's `Used Size 17712 B` exactly, and it is the only number that
matters: **the free margin is 2,768 B, not 20 KB − .bss.**

### 1.3 Stack, and why the margin is not free either **[E]**

`._user_heap_stack` is a *spacer*, not a guard: the stack grows down from `0x20005000` and
collides with `.bss` at `0x20003D2C`, so the physical stack ceiling today is **4,820 B** and
the linker merely refuses an image that does not leave 2,048 B.

The static analysis already in the tree (`work/v36/stack-analysis.txt`, built from `.su`
frame sizes plus the call graph) gives:

| path | depth |
|---|---|
| deepest thread chain | **1,180 B** — `main(104) → STORE_Init(8) → dir_load(1024) → dir_validate(32) → CRC32_Calc(12)` |
| deepest single ISR | **196 B** — `USB_LP_CAN1_RX0_IRQHandler(8) → USB_IrqHandler(88) → usb_tx_kick(88) → pma_write(12)` |
| conservative worst case (thread + one ISR) | **1,376 B** |

That is a **static** number: it cannot see register spill at the deepest point, a compiler
change, or data-dependent branches. The stack high-water mark **cannot be measured without
hardware [U]** (it needs a filled-pattern run under a debugger). Conservative reserve:
keep the linker's **2,048 B** as the budget and treat 1,376 B as the floor.

Consequence: **any new static buffer comes out of 2,768 B and must not consume the 2,048 B
stack reserve.** Comfortable allowance for new statics: **≤ 1,768 B** (leaves ≥ 1 KB unused);
hard wall: 2,768 B.

### 1.4 Where the RAM actually is **[L]**

Largest RAM symbols (`nm -S`), with the module each belongs to:

| bytes | symbol | module / role |
|---:|---|---|
| 2,048 | `s_upBuf` | `store.c:112` — NAND page buffer (upload) |
| 1,024 | `buf.1` | `uart.c` — debug UART RX ring (compiler-named) |
| 1,024 | `s_rx` | USB CDC receive buffer |
| 768 | `row.2` | LCD row buffer (compiler-named) |
| 704 | `s_map` | `store.c:128` — CREP map rows |
| 610 | `s_design` | `layout.c` — parsed design |
| 528 | `s_rd` | block-read buffer |
| 512 ×9 | `s_dir`, `s_fat`, `s_boot`, `s_sec`, `s_rb`, `s_tx`, `s_scratch`, `s_rows`, `buf.0`, `nbuf.3` | disk / USB / MSC sector buffers |
| 500 ×2 | `rb.2`, `s_dir` | rollback frame (`store.c`), FAT root |
| **392** | **`s_ring`** | **`ican.c` — the CAN receive ring, 32 × 12 B + 8 B** |
| 128 | `line.0` | text scratch |
| 126 | `s_font` | font state |
| 120 | `s_pe` | painted-element cache |
| 106 ×2 | `s_genA`, `s_genB` | `store.c:102-104` — directory range sets (R1) |
| 22 | `s_ses` | `proto.c:96` — the whole session struct |
| 227 symbols | — | **15,575 B total** (remainder is alignment / `*fill*`) |

Protocol and storage *state* is small; the RAM is dominated by **display, disk and USB
buffers**. That is why a cache has to justify itself against a 2,768 B wall.

### 1.5 Transfer-related RAM and the proposed additions

| Component | Current RAM | Proposed additional RAM |
|---|---:|---:|
| CAN RX ring (`s_ring`: 32 slots × 12 B + 8 B head/tail/counters) | **392 B** | **0** (architecture A) / +96 B (8 frames) / +288 B (24 frames) |
| NAND page buffer (`s_upBuf`) | **2,048 B** | 0 |
| Upload state (`s_upKind/Idx/Len/Crc/CrcRun/Start/Pages/Written/Fill/On/needWrap`) | **30 B** | +4 B (`upState`, `upBlocks`) |
| Other protocol/state buffers (`s_ses`, `s_genA/B`, store `s_dir`, `s_map`, `s_uid`) | **1,392 B** | 0 |
| Instrumentation block (S3) | 0 | +46 B |
| **Stack reserve** (`_Min_Stack_Size`, static worst case 1,376 B) | **2,048 B** | 0 |
| Everything else (LCD, font, layout, disk, USB) | ~9,850 B | 0 |
| **Remaining margin** | **2,768 B** | **2,768 − cache − 50** |

With architecture A and no cache: **2,722 B of margin remains**, the stack reserve is
untouched and the design adds ~34-50 B.

---

## 2. CAN reception during NAND operations

### 2.1 Call graph **[S]**

```
CAN1 cell --(hardware: accept, CRC, ACK, FIFO0 = 3 deep)-->
   |
   +-- RX0 interrupt, NVIC priority 1                 ican.c:380-381
   |      USB_LP_CAN1_RX0_IRQHandler                   ican.c:460ff
   |        reads sFIFOMailBox[0].RIR/RDTR/RDLR/RDHR   ican.c:467-470
   |        -> ican_ring_push(&s_ring, &f)             ican.c:498
   |
   +-- main-loop fallback
          PROTO_Poll()                     main.c:508
            PROTO_PollCan()                proto.c:1945
              ICAN_Service()               ican.c:600   (PRIMASK window, ican.c:617-624)
              while (ICAN_Pop()) PROTO_OnFrame()        proto.c:1968-1969
                handle_frame()             proto.c:408
                  OP_DATA  -> STORE_Data() -> NAND_WritePage()   proto.c:597, store.c:634
                  first DATA -> STORE_Begin() -> NAND_EraseBlock() store.c:596
```

### 2.2 The ten questions

1. **Does CAN keep receiving during NAND erase/program?** **Yes.** Reception is hardware; the
   erase loop (`nand.c:63-82`) only reads a GPIO and drives NAND control lines. Nothing in
   `nand.c` touches CAN1.
2. **Can the RX interrupt run during a NAND operation?** **Yes.** The NAND path masks nothing.
   The only `__disable_irq()` sites in `app/` are `config.c:239, 288, 363` — settings-page
   flash programming, which happens in `PROTO_ServiceSession`, never during DATA.
3. **ISR or polling?** **Both, by design.** The ISR pushes into the ring (`ican.c:498`); the
   loop drain (`ICAN_Service`, `ican.c:600`) is a documented fallback for a board whose RX
   interrupt never fires (`proto.c:1960-1966`). While a handler blocks, only the ISR runs.
4. **Can masking prevent reception?** Only in two narrow places: the PRIMASK window in
   `ICAN_Service` (`ican.c:617-624`, microseconds to drain FIFO0) and the settings-page flash
   writes in `config.c`. Neither coincides with a NAND erase.
5. **When the hardware FIFO fills?** FIFO0 is 3 deep; on overrun the frame is lost and FOVR0
   is raised, counted in `s_fifoOverruns` (`ican.c:43`, `:455-461`).
6. **When the software ring fills?** `ican_ring_push` (`ican_ring.c:32-68`) classifies the
   arriving frame.
7. **Dropped, overwritten or counted?** All three, **counted separately**: bulk DATA dropped
   (`ican_ring.c:48-52` → `lostData`); a control frame is dropped rather than displacing a
   queued control frame (`:56-60` → `lostControl`); anything else replaces the newest queued
   frame (`:65-67` → `overwrote`).
8. **Can DATA losses be distinguished from control losses?** **Yes** — three counters,
   `ican_ring.h:82-87`, readable through `ICAN_RingStats` (`ican.h:41-42`).
9. **Can the ring be enlarged safely?** Mechanically yes (`ican_ring.h:78-87`), but
   `ICAN_RING_QLEN` is used in modular arithmetic (`% ICAN_RING_QLEN`, `ican_ring.c:34, 45, 76, 82`)
   so it must stay a power of two; see the comparison document for the abort-latency argument
   against a DATA-sized ring.
10. **Is there another buffer already?** **Yes: the 3-deep hardware FIFO0.** Total capacity is
    31 + 3 = 34 frames; only the ring is classified.

---

## 3. The 2 KB page buffer as a staging cache

**[S] `store.c`:**

| question | answer |
|---|---|
| when is the first DATA frame accepted? | `proto.c:525` calls `STORE_Begin()`, then `store.c:606-644` copies 6 bytes into `s_upBuf` and advances the running CRC |
| when is the buffer allocated/cleared? | statically at `store.c:112`; cleared logically by `s_upFill = 0` in `STORE_Begin` (`:549`) and `STORE_Abort` (`:746`) |
| when does `s_upFill` advance? | once per accepted byte (`store.c:630`) |
| when does programming occur? | when `s_upFill >= NAND_PAGE_SIZE` (`:631-641`), and for the remainder at `STORE_End` (`:674-679`) |
| can `STORE_Data()` accept DATA while preparing? | **yes** — it only touches RAM and the CRC; *programming* is the blocked operation |
| duplicate / out-of-order handling | entirely in `proto.c` before the store: `want = (STORE_Uploaded()/6)&0xFF` (`:570`), duplicate test `:589-593`, gap gate `:574-582`; `STORE_Data` has no sequence knowledge |
| does abort clear the buffer safely? | yes — `s_upFill = 0` (`store.c:746`); stale bytes are overwritten later and never programmed |
| can a half-filled page survive an interruption? | yes — bytes live only in RAM until a full page is programmed; an abort or reset loses them, which is correct because nothing was committed |

**So the 2 KB buffer already is a staging cache for 341 DATA frames = 76 ms at 500 kbit/s**
(2048/6 = 341.3 frames × 222 µs). The incremental-erase design needs ≤ 26 ms for ten erases:
a **2.9× runway**. No second buffer is required for preparation.

Qualification: the page buffer absorbs *bytes*, not *frames*. It helps only once the handler
is running. If the loop is blocked **before** the handler, the bytes are still in the ring —
the page buffer cannot cover that, which is why the ring window remains the binding constraint.

---

## 4. NAND timing, independently re-verified

| item | value | source | label |
|---|---|---|---|
| page size | 2048 B + 64 B spare | `board.h:103`, `nand.h:4` | [S] |
| pages per block | 64 | `board.h:105` | [S] |
| block size | 131,072 B (128 KB) | `board.h:103,105` | [C] |
| device identification | only rejects 0 / 0xFFFFFFFF — **the part is not identified** | `nand.c:120` | [S] |
| part named by the header | K9F2G08U / S34ML (2 Gbit) | `nand.h:2` | [S] |
| part named by the brief | W29N01HVSINA (1 Gbit) | brief | — |
| R/B connected and usable? | **No** — "the R/B input does NOT read back on this board - it is a floating input that only drifts high after ~33 ms" | `nand.c:57-59` | [S] |
| erase wait | `nand_wait(30000)` = blind delay + one status read | `nand.c:335`, `:63-82` | [S] |
| program wait | `nand_wait(8000)` | `nand.c:316` | [S] |
| read wait | fixed 800-iteration delay (~44 µs declared) | `nand.c:102` | [S]/[E] |
| timeout behaviour | status byte read after the delay; `ST_ERROR` or `!ST_READY` → `NAND_FAIL` | `nand.c:71-80` | [S] |
| source-comment estimate | tPROG ~700 µs, tBERS ~3.5 ms, tRST ~5 ms | `nand.c:59`, `:316`, `:335` | [E] |
| derived from loop arithmetic | program 0.44-0.93 ms, erase 1.67-3.50 ms | 8 000 / 30 000 iterations @ 4-8.4 cycles, 72 MHz | [C] |
| datasheet typical / maximum | **not quoted** — the fitted part is unidentified and the two candidates do not share timings | — | **[U]** |
| hardware-measured | none | — | **[U]** |

**The distinction the brief asks for, stated plainly:** the firmware does not time out a NAND
operation in the usual sense. It waits a *fixed number of iterations* and then reads the
status byte; if the device is not ready, the operation is reported as **failure**
(`nand.c:76-80`). So 8 000 / 30 000 are **not** measured durations and **not** datasheet
maxima — they are the firmware's blind budget. Showing that the budget exceeds the fitted
part's true maximum is a bench task (recommendation document, §5).

Consequence for the cache question: the erase duration is *known only as a range*. Any cache
sized from "2.63 ms" is sized from an estimate. The comparison document therefore sizes the
cache against the **worst derived value (3.5 ms)** and, where a bound cannot be derived at all,
says so instead of inventing one.
