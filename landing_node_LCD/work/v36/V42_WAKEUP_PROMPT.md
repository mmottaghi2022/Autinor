# WAKE-UP PROMPT — paste this as the first message of the new session

You are resuming work on **landing-node LCD firmware V4.2** in `D:\Projects\Autinor\landing_node_LCD`
(STM32F1 + bxCAN + NAND, cube-style C; hosts are Node/PowerShell tools; the CAN dongle firmware lives in a
separate project `D:\Projects\Autinor\firmware\can_dongle_v1015_rawtx`).

## Standing rules
- Read-only unless the user explicitly asks for an edit. **Never commit, push, flash, or emit CAN/UART traffic** —
  flashing and all hardware/bus activity are the user's. Do not edit host tools without being asked.
- Use absolute paths. Reports/audits go under `work\v36\*.md`. Keep the existing style: measured numbers, file:line
  citations, clear "proved vs inferred" separation.
- The PowerShell tool is flaky with long commands (`PSReadLine` crashes, output lost): keep commands short, redirect
  to a file and read it with the file-reading tool.
- Read `work\v36\V42_CAN_UPLOAD_FAILURE_DIAGNOSIS.md` first — it is the authoritative state of the open problem.

## Where we stand (end of previous session)

### V4.2 firmware — built, tested, user-flashed, running
- `firmware_4\app\proto.c`: `DATA_ACK_EVERY 64u` (was 16), `DATA_NAK_EVERY 64u` + `data_nak_due()` (persistent CAN
  DATA refusals answered once then 1/64), console key `I` → one line
  `can: txnom= fovr= ldata= lctl= over= txwmax= irq= polldrn=`.
- `app.h` minor 1→2; `VERSION.md`; `docs\lcd-node-protocol.md` §4.8; `firmware_4\tests\session_data_model.js`.
- Image `firmware_4\out\lcdnode-full-v4.2.bin` 51 824 B, SHA-256 `19F2212AC0D87ACF4FF88F170B24E135E1322398D45ACFB985AF51DE9B93B860`
  (500 kbit/s build; flash 43 632 B, RAM 13 328 B); rebuild was byte-identical.
- Reports: `work\v36\V42_RELEASE_REPORT.md`, `work\v36\V42_GUI_COMPATIBILITY_CHECK.md`,
  `work\v36\CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md` (12 questions + §11 addendum).
- Host compatibility: confirmed, no host change required. 4 cosmetic host items still NOT done (stale "every 16
  frames" comments in `tools\lcd-can-v36-upload.js:15`/`:412`; mock cadence `% 16` in `work\v36\host\mock-node.js`;
  GUI text `Lcd_node_gui\index.html:2542`; nibble version display in `D:\Projects\Autinor\tools\icangui-web.ps1:477`/`:1734`,
  `tools\lcd-upload-uart.ps1:366`, `tools\lcd-ping.ps1:99`, `tools\lcd-can-ping.ps1:113`).
- Nothing committed/pushed anywhere.

### The open incident (2026-12-20) — CAN upload of the 1.38 MB pack failed in the GUI, diagnosed
Log: GUI upload of `v36-upload-pack.bin` (20 objects, 1 380 149 B), 500 kbit/s, dongle 192.168.1.52:8090,
`TRANSMITTING 2320.6 s`, `object 9/20 · 162928/1380044 B · 12 %`. Objects #1,#2,#4,#5,#7,#8 committed; #3 (FNT2
107 769 B), #6 (FNT2 31 849 B) and #9 (BGD1 1 229 770 B) reported failed and retried; 4 `RX BEL`s; one
`NAK_NO_SESSION` → session reopen (`SES_STALE_GEN`, gen 1089→1090).

**Diagnosis (full text in `work\v36\V42_CAN_UPLOAD_FAILURE_DIAGNOSIS.md`, §0–§11):**
1. **Node and V4.2 are fine**: every answer is status 0 (progress ack exactly every 64 accepted frames) or status 2
   IDENT with minor `0x02` = V4.2; **no status-1 NAK except the one NAK_NO_SESSION**; the node answers 7 duplicate
   BEGINs in the same millisecond.
2. **The uploader writes ~2× faster than the dongle→node pipeline carries.** Measured from the log: one progress ack
   (64 DATA + 5.33 priming PINGs) every ≈355 ms → **≈195 SLCAN lines/s, 5.1 ms/line**. Uploader: 12 DATA + 1 PING
   per `prime 25 ms + gap 6 ms` ≈ 33 ms → **≈400 lines/s** → queue grows **+210 lines/s**.
3. **When END is sent, thousands of the host's own DATA frames are queued ahead of it** → the node keeps answering
   (progress ack every 355 ms) for the whole **8 s** END window (`lcd-can-v36-upload.js:494-524`) → the window never
   goes quiet → the verdict is "the last status-0/1 frame" = a progress ack (`detail 64/128/192`) →
   *"END: status 0x0 detail 64 - retrying the object"* → the object restarts from BEGIN although the node refused
   nothing. Threshold matches the log exactly: every object ≤ 1 625 B committed; 31 849 B, 107 769 B, 1 229 770 B
   never could.
4. **Retries stack another full copy into the same FIFO** → BEGIN answered late or not at all, session expires after
   5 s (`SESSION_MS 5000`, `proto.c:78`), `TARGET` aborts the open transfer (`proto.c:1066-1076`). Each BEL
   (`slcan.c:297-379,416-417`) drops one SLCAN line for good.
5. **The 2× gap is the dongle's TCP path, not the node**: `slcan_task` (prio 10) holds `s_outLock` and blocks up to
   10 ms inside it in `usb_serial_jtag_read_bytes()` (`slcan.c:917, 968-988`), then `vTaskDelay(1)`; the TCP client
   needs the same mutex **per SLCAN line** (`slcan.c:1027`); tick = 1 ms (`sdkconfig.defaults:23`) → ~2 lines per
   11 ms ≈ 180 lines/s. (Inferred from source, matches the measured 5.1 ms/line to ~6 % — one `Y` read or a timed
   `t`-line loop would confirm.)

### Bench confirmation from the user (after pressing Cancel)
> "as I cancelled the upload the background picture appeared on node!"

So **the node committed object #9** (and probably #3, #6) while the uploader still said "retrying": the FIFO queue
delivered a whole BEGIN → 204 962 DATA → END and the node committed. The GUI bar (`sent*6` of its own socket
writes) was never the node's state. **The remaining pack objects are the small ones #10..#20 (80 B … 2 110 B)** —
the size class that committed fine.

### Protocol finding the user asked for (BEGIN / END / 0x2A1 reply)
Audit in `V42_CAN_UPLOAD_FAILURE_DIAGNOSIS.md` §11:
- Reply frame = `[status, detail, d2..d7]` (`send_frame`, `proto.c:332-366`); **no opcode echo**.
- **Seven** producers of the exact bytes `00 00 00 00 00 00 00 00`: BEGIN (`:550`), BEGIN2 (`:746`), END committed
  (`:814`), APPLY (`:839`), ABORT (`:954`), ARM (`:978`), READ end (`:430`) — plus the 64-frame progress ack whose
  detail is 0 (`:714`, every 4th ack in V4.2) and the duplicate DATA ack `ack(0, want)` (`:682`).
- `status 5 = PROGRESS` (d2..d5 accepted bytes LE, d6 open) exists (`:1199-1229`, `:1227`) but **no host tool sends
  `OP_PROGRESS` (0x09) over CAN** → the one unambiguous probe is unused. `OP_PROGRESS` right after BEGIN reports
  `open=0` (STORE_Begin runs on the first DATA, `:596-637`).
- OP_BEGIN always does `STORE_Abort()` + `s_gapGate = 0` (`:548-549`): a retry discards the copy in flight and the
  node stays in the legacy "resync and store" path (`:663-685`) → one lost frame = silent 6-byte shift → CRC NAK 5
  at END.
- Loader (`tools/lcd-can-v36-upload.js`) uses "last status-0/1 frame in the window" for BEGIN (`:417-421`) and END
  (`:494-524`) → false failures (progress acks) and ~25 % false commits (wrapped `0000`); the DATA loop (`:457-476`)
  never compares ack `detail` with the frame sent (no flow control); `uid-core.js:136` knows status 5 but it is unused.
- Prior audit with the same finding: `work\v36\host\can-data-ack-correlation-audit.md` §1.3.

## Next steps (suggested order — ask the user which)
1. **P1 host-only fix in `tools/lcd-can-v36-upload.js`** (no wire change): flow control on `detail` (≤64 DATA frames
   in flight, wait for the ack whose `detail == expected mod 256`); BEGIN only after ≥1.5 s quiet; END = `ack(0,0)`
   only as the first status-0/1 frame after ≥1 s silence with the last progress detail matching `frames_sent mod 256`;
   a continuing ack stream = "still draining", never "retry"; quiet before any retry; optional `OP_PROGRESS` confirm
   after the first DATA frame. Re-run the existing suites (`work\v36\host\*.test.js`, `v36-upload.test.js`) and
   `firmware_4\tests\session_data_model.js` if the model changes.
2. **P2 V4.3 wire change** (needs the user's go): put the answered opcode in `d7` of status-0/1 frames (d2..d7 are
   zeros today): `00 00 … 02` BEGIN, `00 kk … 03` DATA ack, `00 00 … 04` END, `05` APPLY, `06` READ, `07` ABORT, `0A`
   ARM. Alternative: answer the periodic ack with status 5 (would change `lcd-upload-uart.ps1`'s Receive-Ack contract —
   more review). Any of this means `proto.c` + docs + `tests\session_data_model.js` + version bump.
3. **D1 dongle fix** (`D:\Projects\Autinor\firmware\can_dongle_v1015_rawtx\main\slcan.c`, separate project, user's go):
   don't hold `s_outLock` across the 10 ms `pump_commands()` USB read; skip the USB path while `s_netClient >= 0`;
   take the mutex once per `recv` chunk instead of per line; enlarge `buf[128]`. → wire-limited (~2 000 frames/s):
   object #9 ≈ 2 min, pack ≈ 2.5 min.
4. **H4 host housekeeping**: forward `--burst/--gap` from `tools\lcd-v36-upload-server.ps1` (not today); add `'Y'` to
   `dongleReport()` (`V P D F Y`); drop/thin `prime()` (1 PING / 12 frames = 8 % of lines; premise unsourced per
   `CAN_NAND_TIMING_AND_SYNC_AUDIT.md:424`); the GUI's "~2 min on CAN" for 1.2 MB is wrong (real ≈1.1 KB/s → ~19 min).
5. **Bench (user)**: upload the remaining small objects #10..#20 (GUI "only object #" / `--only-list`); "verify node";
   press `I` on the console before/after (counters cumulative).

## Key numbers to keep
- 1 380 149 B pack = 230 025 DATA frames (+19 168 prime PINGs). Object #9 = 1 229 770 B = 204 962 frames.
- Host writes ≈400 lines/s (12 frames / 33 ms); pipeline measured ≈195 lines/s (64 frames / 355 ms = 5.1 ms/line).
- END window = 16 × 500 ms = 8 s max; quiet = 2 polls (1 s). Session = 5 s; settle after commit = 3.5 s; link
  cooldown = 6 s; dongle TCP recv buffer = 128 B (5.8 lines); tick = 1 ms.
- Progress ack: status 0, `detail = (STORE_Uploaded()/6) & 0xFF`; detail 0 every 256 frames (4th ack in V4.2).
- IDENT `02 00 01 02 03 0F 04 00` = status 2, model 1, **minor 2 (V4.2)**, fonts 3, mask 0F, maps 4, mode 0.
  NAK `01 0A …` = NAK_NO_SESSION. `01 0B` = NAK_BAD_SESSION, `01 09` gap, `01 07` transfer not open, `01 05` CRC.

## Files to read first
- `work\v36\V42_CAN_UPLOAD_FAILURE_DIAGNOSIS.md` (this is the current state; §0–§11)
- `work\v36\V42_RELEASE_REPORT.md`, `work\v36\V42_GUI_COMPATIBILITY_CHECK.md`
- `work\v36\CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md` (incl. §11 addendum)
- `work\v36\host\can-data-ack-correlation-audit.md`, `work\v36\host\can-data-diagnostic.js`
- Code: `firmware_4\app\proto.c` (OP_BEGIN 517-551, OP_DATA 553-717, OP_BEGIN2 719-747, OP_END 749-816,
  OP_PROGRESS 1199-1229, send_frame/ack 332-371), `firmware_4\app\proto.h`,
  `tools\lcd-can-v36-upload.js` (400-528 object loop, 494-524 END window), `tools\uid-core.js` (classifyAnswer:118,
  parseSlcan:146), `tools\lcd-upload-uart.ps1`, `tools\lcd-v36-upload-server.ps1`,
  `D:\Projects\Autinor\firmware\can_dongle_v1015_rawtx\main\slcan.c` (914-931, 968-988, 1001-1059, 297-379),
  `D:\Projects\Autinor\firmware\can_dongle_v1015_rawtx\sdkconfig.defaults`, `dongle_config.h`.

## Open questions for the user (ask first)
1. Apply P1 (host-only uploader fix) now, or the V4.3 wire echo (P2), or the dongle fix (D1), or all three?
2. Any objection to touching `tools\lcd-can-v36-upload.js` (it is the production uploader, guarded by
   `work\v36\host\*.test.js`)?
3. Is the remaining pack (#10..#20) already uploaded, and did "verify node" show #3/#6/#9 present?


