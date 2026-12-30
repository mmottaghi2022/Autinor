# Dongle V1015 raw-TX / TWAI command-register race — verification report

**Date:** 2026-12-15
**Scope:** `firmware/can_dongle_v1015_rawtx/main/slcan.c` (`twai_tx_raw_sync()`), ESP-IDF 6.1.0, ESP32-S3 TWAI.
**Status: ROOT CAUSE NOT ESTABLISHED (unproven in the direction claimed). NO SOURCE CHANGE MADE.**

Nothing was flashed, no CAN frame was sent, the node firmware and V1013 were not touched, and
nothing was committed. The only new file is this report.

---

## 1. Phase 0 — baseline

| item | value |
|---|---|
| branch | `fix/v36-nand-can-flow-control`, HEAD `b3e7a5e916d6bb4c40b25209972f0e3beed68f73` (ahead 1 of origin) |
| staged | nothing |
| modified tracked (pre-existing, untouched) | `work/v36/R6_GUI_GRAPHICS_UPLOAD_VALIDATION_REPORT.md`, `work/v36/sim/harness.c`, `work/v36/sim/out/store_harness_qemu.elf`, `work/v36/sim/proposed/run-qemu.ps1` |
| V1015 source | `firmware/can_dongle_v1015_rawtx/main/slcan.c` 45 161 B, sha256 `8680B9AC…37D3` (also in `D:\Projects\_dongle_build_stable\main\slcan.c`, same size/date) |
| V1015 image | `firmware/can_dongle_v1015_rawtx/can_dongle_v1015.bin` 742 528 B, sha256 `A31AE5A6AA2921DC6407418C7C508A369B93761B8C5A4F72600C938E09129B49` |
| V1013 (preserved) | `firmware/can_dongle_stable/` — untouched |
| build platform | ESP-IDF **6.1.0** at `C:\esp\v6.1\esp-idf` (`git describe` → `v6.1`), target **esp32s3** (`sdkconfig.defaults`), legacy TWAI driver `components/driver/twai/twai.c` + `components/esp_hal_twai` (HAL v1: `twai_hal_v1.c`, LL `esp32s3/include/hal/twai_ll.h`, SOC `esp32s3/register/soc/twai_struct.h`) |

---

## 2. Phase 1 — what the ESP-IDF 6.1.0 source and headers actually say

All paths below are relative to `C:\esp\v6.1\esp-idf`.

### 2.1 The command register (esp32s3)

`components/soc/esp32s3/register/soc/twai_struct.h:37-45`:

```
volatile union {
    struct {
        uint32_t tr: 1;    /* CMR.0 Transmission Request */
        uint32_t at: 1;    /* CMR.1 Abort Transmission */
        uint32_t rrb: 1;   /* CMR.2 Release Receive Buffer */
        uint32_t cdo: 1;   /* CMR.3 Clear Data Overrun */
        uint32_t srr: 1;   /* CMR.4 Self Reception Request */
        uint32_t reserved5: 27;
    };
    uint32_t val;
} command_reg;                     /* Address 0x0004 */
```

### 2.2 How the driver/LL writes it

`components/esp_hal_twai/esp32s3/include/hal/twai_ll.h`:

| helper | line | write |
|---|---|---|
| `twai_ll_set_cmd_tx()` | 288-291 | `hw->command_reg.tr = 1;` (bit-field → read-modify-write) |
| `twai_ll_set_cmd_tx_single_shot()` | 306-309 | `hw->command_reg.val = 0x03;` (full 32-bit write, TR+AT) |
| `twai_ll_set_cmd_abort_tx()` | 326-329 | `hw->command_reg.at = 1;` (RMW) |
| `twai_ll_set_cmd_release_rx_buffer()` | 339-342 | `hw->command_reg.rrb = 1;` (**RMW**) |
| `twai_ll_set_cmd_clear_data_overrun()` | 352-355 | `hw->command_reg.cdo = 1;` (RMW) |
| `twai_ll_set_cmd_self_rx_request()` | 372-375 | `hw->command_reg.srr = 1;` (RMW) |

So **yes: the RX release is a read-modify-write of the whole command register** — `command_reg.rrb = 1`
reads the 32-bit word and writes it back with RRB set.

### 2.3 What the IDF documentation says about a command write after TR

Both `twai_ll_set_cmd_tx()` (lines 283-285) and `twai_ll_set_cmd_tx_single_shot()` (302-303), and the
abort/self-rx variants (321-323, 367-369, 386-388), carry the same note:

> `@note Transmit commands should be called last (i.e., after handling buffer release and clear data
> overrun) in order to prevent the other commands overwriting this latched TX bit with 0.`

Two facts follow from the vendor's own wording:

1. the TX request **is latched** in the command register while pending;
2. a later command write (the RMW of `rrb`, `cdo`, `at`, `srr`) can **overwrite that latched TX bit
   with 0** — i.e. the read-back does **not** return the latched 1, otherwise the RMW would preserve it
   and the note would not exist.

`twai_ll_set_cmd_abort_tx()` (313-315) adds: *"Frames awaiting TX will be aborted. Frames already
being TX are not aborted."*

**Caveat on the reference manual.** The ESP32-S3 Technical Reference Manual could not be consulted in
this session (the PDF is larger than the fetch limit). The register-level wording above comes from the
ESP-IDF 6.1.0 headers; the TRM's exact sentence on the command register read-back was **not** seen.

### 2.4 Where the RX release runs (interrupt context)

- `components/esp_hal_twai/twai_hal_v1.c:428-445` `twai_hal_read_rx_fifo()`:
  line 442 `twai_ll_get_rx_buffer(...)`, line **443 `twai_ll_set_cmd_release_rx_buffer(...)`**;
  line 433 releases an overrun entry.
- `twai_hal_v1.c:460-471` `twai_hal_clear_rx_fifo_overrun()`: releases in a loop (line 465) and
  clears data overrun (line 469).
- `components/driver/twai/twai.c:127-174` `twai_handle_rx_buffer_frames()` calls
  `twai_hal_read_rx_fifo()` per message; line 170 calls the overrun clear.
- `twai.c:207-288` `twai_intr_handler_main()`: line 214 `twai_hal_get_events()` (reads and clears the
  interrupt register — *"Reading the interrupt registers will automatically clear all interrupts
  except for the Receive Interrupt"*, twai_ll.h:415-416), line **232** →
  `twai_handle_rx_buffer_frames()`.
- Registered in `twai.c:407-411` with `esp_intr_alloc(twai_periph_signals[controller_id].irq_id,
  g_config->intr_flags | ESP_INTR_FLAG_INTRDISABLED, twai_intr_handler_main, …)` — a normal interrupt
  handler, i.e. it **preempts tasks**.

### 2.5 The TX bookkeeping path

`twai.c:176-205` `twai_handle_tx_buffer_frame()`:

```
p_twai_obj->tx_msg_count--;
assert(p_twai_obj->tx_msg_count >= 0);          // twai.c:187-188
…
if (!bus-off && p_twai_obj->tx_msg_count > 0 && tx_queue != NULL) {
    xQueueReceiveFromISR(tx_queue, &frame, …);
    twai_hal_set_tx_buffer_and_transmit(hal, &frame, 0);   // twai.c:197  ← the only extra-TX path
}
```

It is reached from `twai_intr_handler_main()` line 235 when `TWAI_HAL_EVENT_TX0_DONE` is decoded
(`twai_hal_v1.c:236-252`: `interrupts & TWAI_LL_INTR_TI`, and `TX0_SUCCESS` if `TCS`).

The raw path of the dongle never calls `twai_transmit()` (only the `Y0` fallback does,
`slcan.c:419`), so `tx_queue` is empty and `tx_msg_count` stays 0: an unexpected TX0_DONE would hit
`assert(tx_msg_count >= 0)` (behaviour then depends on the assertion level of the build) rather than
transmit anything.

---

## 3. Answers to the Phase-1 questions

| # | question | answer | basis |
|---|---|---|---|
| 1 | Is TR readable while a transmission is pending? | **Not established.** The IDF note says the latched TX bit can be "overwritten … with 0" by another command write, which implies the read-back does not carry the latched 1. A TRM sentence was not obtainable. | twai_ll.h:283-285, 302-303 |
| 2 | Can reading and rewriting TR start another transmission? | **Not established** (depends on 1). If the read returns 0, the RMW writes TR=0 and **cancels** a pending request — the opposite failure. | same |
| 3 | Does AT change retry behaviour only? | Yes — single-shot = "will not automatically retry transmission upon an error"; and AT does **not** abort a frame already being transmitted. A new `TR=1` write would still be a new request, but no path is shown that writes TR=1 during the window. | twai_ll.h:293-308, 313-315 |
| 4 | Does RX release use read-modify-write? | **Yes** — `hw->command_reg.rrb = 1` (bit-field assignment). | twai_ll.h:339-342 |
| 5 | Can the RX ISR execute between the raw TX command write and the cleanup? | **Yes, in principle.** V1015 masks only IER bits 0/1 (`TWAI_IER_RX_TX_MASK 0x03`, slcan.c:114, 333) and holds `portENTER_CRITICAL(&s_txMux)` only around that mask (331-335) and the cleanup (366-371). The `command_reg.val = 0x03` write (340) and the wait loop (346-355) run with interrupts enabled and with the error/overrun/arb enables (EIE, DOIE, EPIE, ALIE, BEIE) still set. Also, reading the interrupt register clears everything **except** RI, so a pending RX (RI) stays flagged. | slcan.c:331-371; twai_ll.h:415-416 |
| 6 | Same core? | The ISR is allocated with `esp_intr_alloc(… g_config->intr_flags …)`; with the dongle's `TWAI_GENERAL_CONFIG_DEFAULT` (`intr_flags = 0` → level 1) the handler is bound to the core that installs it (`slcan_net_client` / the task that called `twai_driver_install`). `portENTER_CRITICAL(&s_txMux)` is a FreeRTOS spinlock critical section — it disables interrupts **on the calling core only**. | twai.c:407-411; slcan.c:190-191, 331 |
| 7 | Does `s_txMux` protect the relevant ISR? | **No — not for the whole sequence.** It is taken only around the IER mask/restore; the TR write and the wait loop are outside it. And the ISR takes its own `p_twai_obj->spinlock` (twai.c:213), not `s_txMux`. | slcan.c:331-371; twai.c:213 |
| 8 | Can the next TX be lost through bookkeeping? | There is a real assert path (`tx_msg_count--` then `assert(… >= 0)`) if the ISR ever decodes TX0_DONE while the driver has not queued anything; but with the raw path nothing queues, and V1015 clears the interrupt register while TIE is masked before restoring IER, so no TX0_DONE is expected. This is a risk, not a demonstrated event. | twai.c:187-188, 234-236; slcan.c:366-371 |

### 3.1 What is established vs not

**Established (source-level):**
- the RX release is a read-modify-write of the whole `command_reg` and runs inside the TWAI ISR;
- the IDF headers state that the TX request is latched and that another command write can overwrite
  that latched bit with 0 — i.e. a command write during a pending TX is hazardous;
- V1015's raw TX has an unprotected window (TR write → wait loop) in which that ISR can run.

**NOT established:**
- that a read of `command_reg` returns the latched TR as 1, which is what the V1015 comment assumes
  ("that read-modify-write writes TR=1 again and the controller sends the frame … a SECOND time");
- that the observed 0/2 alternation is produced by this race at all.

### 3.2 Evidence that argues against the "re-arm TR → duplicate frame" reading

- The vendor note describes the *loss* of the latched TX bit ("overwriting … with 0"), not a re-arm.
- The previous session's own `Y` counters after 6 lines were `Y1,6,0,0,00,00`
  (`s_txOk=6, s_txFail=0, s_txTmo=0, cmdBefore=00, cmdAfter=00`): every line completed with TCS, no
  timeout was counted — a cancelled TR would have produced `s_txTmo` (the wait loop's `busy==false`
  exit, slcan.c:374) and a BEL.
- The only code path that can originate an *extra* transmission is
  `twai_handle_tx_buffer_frame()` → `twai_hal_set_tx_buffer_and_transmit()` with `tx_msg_count > 0`
  (twai.c:191-197); the raw path never queues anything (`twai_transmit` is only used by the `Y0`
  fallback).
- 2026-12-15 bench: with EE and PING interleaved (8 lines) the node replied 0, 2, 0, 2, 0, 2, 0, 2 —
  the alternation also appears for opcodes that have nothing to do with IDENT, so it is not a
  property of one handler; and a K-window count showed the **node's own** RX ring receiving 2 frames
  for a request (node-side `frames received=2`), which a second dongle transmission would also
  explain — the two explanations were not separated.

**Conclusion of Phase 1: the suspected mechanism (RX-release RMW re-arming TR → duplicate physical
frame) is NOT verified; the documentation available points the other way (request cancellation).**
Per the task's rule the fix is not implemented.

---

## 4. Phase 2 — the two candidate fixes, evaluated (not implemented)

### Strategy A — put the whole raw-TX sequence into one critical section

Sequence to protect: mask RIE/TIE → read interrupt state → load the TX buffer → write TR+AT → wait
for TBS 0→1 → check TCS → clear `command_reg` → restore IER.

Assessment:

- `portENTER_CRITICAL(&s_txMux)` on ESP32 disables interrupts on the **calling core only**. The TWAI
  ISR is allocated with `esp_intr_alloc` at level 1 and is bound to the core that installed the
  driver; on ESP32-S3 (two cores) a critical section on the other core would not block it — it would
  only serialise via the spinlock if the ISR also took `s_txMux` (it does not; it takes
  `p_twai_obj->spinlock`).
- The wait loop is a busy spin with a **20 ms** time-out (slcan.c:345-355, 20 ms via
  `xTaskGetTickCount()`); holding interrupts off for up to 20 ms would block the tick, stall the other
  ISRs and starve `pump_rx()` — a real RX FIFO overrun risk on a 500 kbit/s bus (a frame every
  ~250 µs) and a FreeRTOS critical-section rule violation (critical sections must be short and must
  not call blocking APIs; the current loop already contains no `vTaskDelay`, but 20 ms of radio/USB
  interrupt blocking is not acceptable).
- A watchdog is not the main risk (task WDT is seconds), but the tick loss / latency is.
- Making it safe would mean restructuring the loop (bounded spin ~ one frame ≈ 250-300 µs) and
  proving the ISR affinity.

### Strategy B — make the RX release write only RRB (no read-modify-write)

`twai_ll_set_cmd_release_rx_buffer()` lives in the **ESP-IDF header**
(`components/esp_hal_twai/esp32s3/include/hal/twai_ll.h:339-342`) — a private inline used by
`twai_hal_v1.c`. Changing it means patching the shared ESP-IDF installation (forbidden by the task
brief) or vendoring a driver copy inside the project (a far larger change than a minimal fix, with
its own maintenance cost).

Note also that a direct write `command_reg.val = 0x04` would be *no safer* than the RMW if the
vendor note is right: **any** command write overwrites the latched TX bit, so writing only RRB still
clears a pending TR.

### Decision

Neither strategy is implemented:

- the premise for "A" (a duplicate transmission arising from the RMW) is **unproven**; the documented
  hazard points to a *lost* request instead;
- "B" cannot be done without touching IDF or vendoring a driver;
- the task's own rule: *"If the suspected register interaction cannot be established from
  authoritative source or documentation, report it as unproven. Do not implement a speculative
  workaround."*

`firmware/can_dongle_v1015_rawtx/main/slcan.c` is unchanged; no rebuild was made; the V1015 image
`can_dongle_v1015.bin` (`A31AE5A6…9B49`) stays the current artefact; V1013 stays untouched.

---

## 5. Phase 3 / 4 — implementation, build, static validation

Not performed: the root cause is not established (section 3), so no source change was made and no
rebuild was needed. Nothing to validate statically beyond what sections 2-3 record.

---

## 6. Phase 5 — hardware test plan (prepared, NOT executed)

No hardware was touched. When a hardware session is authorised, run this to settle the question and
to validate any future fix:

**A. Decide the register question first (small diagnostic build, dongle only)**

1. In `twai_tx_raw_sync()`, right after `hw->command_reg.val = 0x03;` (slcan.c:340) record
   `hw->command_reg.val` while `status_reg.tbs == 0` (frame in flight) and again right after TBS
   returns to 1. Report both in the `Y` line (the `s_cmdBefore` / `s_cmdAfter` fields already exist,
   slcan.c:108-109, 338, 368, 900-901): a read-back of `0x01/0x03` proves TR is readable, `0x00`
   proves it is not.
2. Count **physical** frames with a passive observer (a second CAN adapter / analyser in listen
   mode, not the node): one host line must be exactly one `0x2A0`.
3. Eight single PING submissions, 4 s apart → expected: 8 `0x2A0` on the wire, 8 IDENTs, no 0/2
   alternation.
4. `Y` counters before/after: `s_txOk` == lines submitted, `s_txFail == 0`, `s_txTmo == 0`, and the
   raw `s_diagTcpSend`/`s_diagRxFrame` counters must balance.
5. Repeat **with the driver ISR disabled** (`esp_intr_disable` on the TWAI handle, or install the
   driver but never enable the interrupt): if the 0/2 disappears, the ISR interaction is confirmed;
   if it persists, the cause is elsewhere (node RX path or the agent).
6. Repeat with `Y0` (legacy `twai_transmit` path): the alternation must disappear there if the raw
   path's window is the cause.
7. Verify RX keeps flowing during repeated TX (the node's answers must all be seen: `D` counter).
8. Watch `P` / `twai_get_status_info()` for `rx_missed`, `rx_overrun`, `tx_failed`, `bus_error`,
   `arb_lost` — all must stay 0.
9. Do **not** treat TCS alone as proof of one physical frame: it is set by the controller's own
   bookkeeping; only the passive observer counts frames.

**B. Only after (A) decides the register question**, choose the fix: if TR turns out readable and
re-triggerable, protect the TR window (short, bounded spin — not 20 ms — with interrupts disabled on
the core that owns the TWAI IRQ, or allocate the IRQ to a core the critical section covers); if the
hazard is cancellation instead, the same window protection applies but the expected symptom is a
*missing* frame + BEL, not a duplicate.

---

## 7. Phase 6 — report summary

| item | value |
|---|---|
| verified root cause | **none — the suspected register interaction is unproven (evidence in §3)** |
| files changed | only this report: `work/v36/DONGLE_V1015_RAW_TX_RACE_FIX_REPORT.md` |
| build result | not rebuilt (no source change) |
| tests | source-level verification only (no model test written: nothing to model until the read-back semantics are known) |
| V1015 image SHA-256 | `A31AE5A6AA2921DC6407418C7C508A369B93761B8C5A4F72600C938E09129B49` (742 528 B, unchanged) |
| hardware flashing / testing | **not performed** — no flash, no CAN, no node, no V1013 change |
| git | nothing staged, nothing committed (report is an untracked new file) |

### Evidence logs of this verification (this machine, `C:\Temp`)

`v37p0_baseline.txt` (git + V1015 identity) · `v37p1_idf.txt` (ESP-IDF versions, TWAI file list) ·
`v37p1_twai_regs.txt` (command/status bit-fields, `set_cmd_release_rx_buffer` definitions and call
sites) · `v37p1_struct.txt` (esp32s3 `twai_struct.h` + `twai_ll.h` command helpers with the "latched
TX bit" note) · `v37p1_hal.txt` (RX FIFO read/release) · `v37p1_isr.txt` (ISR + HAL event decode) ·
`v37p1_cmdreg_grep.txt`, `v37p1_misc.txt` (intr_alloc flags, `s_txMux`, periph table).




