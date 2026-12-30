# V4.7 — handoff + wake-up prompt (2026-12-28)

**READ THE FILES, NOT THIS NOTE.** Every claim below was true when written; re-derive it from the code/log
before you rely on it. The rule stands: prove a claim from a file or a fresh log.

Previous note (protocol background): `work\v46\HANDOFF_WAKEUP.md`
Milestone: `work\v47\V47_FLOOR_MAP_MILESTONE.md` (§10 documents the floor command).

---

## The two jobs to do next (the user named them, in this order)

### JOB 1 — LCD-node firmware: make the V4.6 upload fast

The upload is SLOW because every **ACK gate pause costs one dongle round trip** (~410–1900 ms at 8× on
this bench). The root cause is in the node firmware:

* `firmware_4/app/proto.c` (DATA handler, ~930-948): the DATA ACK carries the number of accepted frames
  only as **one byte** — `detail = accepted_frames & 0xFF`.
* the firmware **coalesces** ACKs (one answer per answer slot), so for a gate > 256 the host cannot tell
  256 accepted frames from 512 and accepts a half-gate ACK.
* ⇒ the host clamps the gate at **256 (the 4× button)**; beyond that it is unverifiable, so pacing cannot
  go faster than 4× today.

**Wanted**: make the DATA progress counter unambiguous past 256 so bigger gates (8×/16×) become exact →
fewer pauses → fast upload. Options (decide with the user, then implement `firmware_4/app/proto.c` +
`proto.h`, client side `tools/v46-core.js`, `tools/v46-batch.js`, `tools/lcd-can-v46-upload.js`):

* widen the accepted count to 16 bits across two ACK payload bytes (e.g. low byte in `detail`, high byte
  in the next field) behind a flag/version so old nodes still work;
* or send a cumulative "frames accepted so far" 16-bit counter in the ACK payload instead of a delta;
* and/or reduce ACK coalescing.

Must keep working: the node's answer slots (`RESP_SLOT_MS 3`, `slotted_send()`, `ack_for()`), the V4.4
sequential upload (`tools/lcd-can-v44-upload.js`), the attempt counter, the V4.6c rate fix
(`s_rates[0] = { 36, 6, 1, 100 }` — do NOT revert). After the change rebuild
`firmware_4/out/lcdnode-full-v4.6.bin` per `firmware_4/VERSION.md` (size + SHA-256 there), and the bench
node must be flashed with it.

Host-side facts already in place (verify, do not re-derive):
* adaptive window: starts `2×RTT+250`, floor 500, cap **2500**, then slowest real answer + 5 %, +25 % on a
  missed ACK, measured from `lastTxAt`, **no ×nodes** multiplier.
* progress round is advisory (1 try, resumes); `ack-reconcile` / `status` ≥6 tries; the ACK gate waits up
  to 3 full windows; the tail is drained (0.9×window) before END2.
* page: `ACK gate` (1×…16×) and `progress` selects → env `ICAN_V46_ACK_EVERY` / `ICAN_V46_EVERY`
  (`--ackevery` / `--every`); progress interval aligned to a gate boundary (LCM).
* `tools/v46-pacing-bench.ps1` walks 2,4,6,8,10 × (`-Pack`, `-Force`; drops a stale journal).

Separate, not blocking — user's call: show the iCAN fault code inside the OOS-F box (possible, needs
firmware to compose the string from a CAN fault word).

### JOB 2 — dongle: get the USB↔UART bridge working, then sniff the vendor iCAN tool's menu UART

Goal: capture what the vendor iCAN tool sends on its UART menu (STX '3' addr ETX read, '4' datetime
write, '8' byte write + checksum) so the menu maps to parameter addresses / bit writes.

Already known: `tools/uart-sniff.js` on 8089 got 0 bytes (the bridge is single-owner — `dongle_bridge_take`
— not a passive tap). `tools\com-sniff-dongle.ps1` on COM4 captured ESP32 boot + the iCAN banner
`iCAN USB-CAN dongle (SLCAN) v1015 … commands: O open, C close, S3=100k, V version, A pin scan` — no `B`
in the banner — and a bare `B` got 0 bytes.

NEW 2026-12-28 (this session):

* **The bridge is already compiled in.** `D:\Projects\_dongle_build_stable\build\can_dongle.bin` (built
  from `firmware\can_dongle\`) contains the literal `bridge open` (offset ≈ 20514); the banner is a static
  string that just does not advertise `B`. `firmware\can_dongle\main\slcan.c` has `s_bridge`,
  `bridge_open()/bridge_close()/pump_bridge()`, `B<rate>` sets `s_bridgeBaud` (default
  `DONGLE_BRIDGE_BAUD`), pins `DONGLE_BRIDGE_TX_GPIO`/`RX_GPIO` in `main\dongle_config.h`; the
  confirmation message is around lines 707-732.
* **`B` was never tested properly**: `com-sniff-dongle.ps1` line 14 writes a bare `'B'` (no CR). The
  commands are line-terminated — send `"B`r"` (also try `B<rate>\r`), expect
  `# bridge open 9600 8N1 on GPIO13/14`. Leave with `ESC 'b'` (`0x1B,0x62`) — the script already does.
* ESP-IDF (VS Code extension install, NOT `D:\esp`): `C:\esp\v6.1\esp-idf` + python env
  `C:\Users\User\.espressif\python_env\idf6.1_py3.12_env`. Recipe (see
  `work\v36\hw-2026-12-15\dongle-fw-build-v1015.txt` / `…-flash-v1015.txt`):
  `. C:\esp\v6.1\esp-idf\export.ps1` then `idf.py build` / `idf.py -p COM4 flash`.
  `D:\esp\esp-idf` is a stub (no `tools\`), `C:\Espressif` has only `dist`+`tools` — ignore both.
  There is **no ESP MCP** in the agent tool set; only `espressif.esp-idf-extension-2.3.0`.
* A clean build of `firmware\can_dongle` was started in `D:\Projects\_dongle_build_bridge` (copy of the
  source) via `%TEMP%\build-dongle.ps1` (log `%TEMP%\dongle-build.log`): configure OK (target esp32s3,
  ccache on), killed by the agent at ~259/1083 objects to free COM4. Resume/rerun it. The stable tree
  `D:\Projects\_dongle_build_stable` has a warm `build\` (incremental is fast) — but do not overwrite its
  image unless you mean to lose the v1015 raw-TX fix.
* Accident + recovery: a DTR/RTS probe put the dongle in ROM download mode
  (`boot:0x21 DOWNLOAD(USB/UART0)`); recovered with
  `python -m esptool --port COM4 --after hard_reset flash_id` → `Hard resetting via RTS pin...`.
  **Since then COM4 emits continuous binary noise at 9600 and at 115200** instead of the clean ASCII
  banner — resolve that state first (unplug/replug, then 9600 capture as in `com-sniff-dongle.ps1`).
* Clock context (solved earlier): over UART 8089 `STX '3' 008EC ETX` → `A8E2AC7E 0F2AFF00…` = packed
  datetime `0x7EACE2A8` → 2026-12-28 10:40. Over CAN `0x3A0 OP=6` no answer; `0xF0→0xF8` tunnel works
  for identify (`STX '5' '0' ETX` → "ICAN-V4.29 191025") but a block read `'3'` returns fixed junk;
  cyclic 0x010…0x0E0 carry no clock; no serial-addr→CAN-id map in the docs.

---

## Second open item — the host test suite has not been re-run after the last engine edits

`work\v36\host\v46-batch.test.js` last full pass was **78 passed**, BEFORE the final edits (progress round
1 try/advisory, `status` tries ≥6, ACK gate waits 3 windows, tail drain before END2). Re-run it (and
`v46-core`, `v46-journal`, `v44-attempt`, `v44-batch-plan`, `v44-core`, `v44-server-mock`) before touching
anything else. From the v46 note: `v44-gui-model` fails one check (L12) because it hashes
`tools/lcd-can-v36-upload.js`, modified vs git HEAD — pre-existing, not caused by this work.

Then, with JOB 1 done, re-check whether the page defaults should become `ACK gate 4× (256)` and
`progress 64` (given the current clamp) — in `Lcd_node_gui/index.html`.

## What was done on 2026-12-27/28 (host side only — no firmware change; `main.c`/`menu.c` edits reverted)

* **GUI** `Lcd_node_gui/index.html`: "Project" card removed; new *V4.6 — update the nodes* section (load/
  save design .json, detect nodes, build pack, per-node list, object list with tick boxes, buttons
  `upload graphic pack` / `upload background pictures only` / `upload ticked objects`, `ACK gate` 1×…16×,
  `progress` select; tick list reflects the pressed button via `v46RenderObjs(u8, mode)`).
  Canvas box fixed 854×480 (`#stage`), no inline size in `applyOrient()`.
  "CREP to floor design" card: per-row design select removed (`fmt=0`), new `upload CREP map to nodes`
  (`#mapup`) → `uploadMapOnly()` → `mapObject()` + `packOfObjects()` (PK02 with one kind-3 MAP1) →
  `window.v46UploadPack`; status line `#mapstat` (start / progress % / verified n/n / result).
  `stop`/`recover` POST now send headers + body `'{}'` (HttpListener 411 HTML fix). `S = ''` (same-origin
  on 8088).
* **Servers**: 8088 (`D:\Projects\Autinor\tools\icangui-web.ps1`) proxies `/v46/*`, `/identify`,
  `/remember`, `/upload`, `/probe`, `/cancel`, `/uid`, `/gui` to loopback 8092 (`Invoke-UploadProxy`, holds
  the dongle via `Close-CanForHandover`); `tools\start-gui.ps1` starts 8092 with `-OwnerPid $PID
  -NoGuiRelease` and kills leftovers via `tools\stop-v36-upload.ps1`; both watch `-OwnerPid`; `Open-CanLink`
  refuses while `CanBusyUntil` (that was the uploader `ETIMEDOUT`); `Read-Frame` sanitised +
  `Clean-Identity`; empty "no answer on " fixed (capture `$BoardName` before `Close-Board`).
* **Uploader/engine**: adaptive window + gate clamp 256 + progress on a gate boundary + tail drain (see
  JOB 1); engine: attempt counter auto-closes stale `allocating` when no lock + journal closed, closes on
  `!attOnWire`/`stopped`; new `tools/lcd-can-v46-floor.js` + `GET /v46/floor` (SID→broadcast wake→
  TARGET_SID→APPLY_FLOOR→wait 32 s `PROG_IDLE_MS`; 8 s bounded connect).
* **iCAN CAN-layer probes** (read-only): clock over CAN negative (see JOB 2).

## Environment quirks (cost the last agent a lot of time)

* The terminal mangles **long inline PowerShell commands** (`PSReadLine … top was negative`). Keep inline
  commands short; put anything longer into a `.ps1`/`.cmd` in `%TEMP%` and call
  `powershell -NoProfile -ExecutionPolicy Bypass -File <file>` (`.ps1` cannot be dot-run in the shell).
* Long console output can also break; **write results to a file and read the file**.
* `$env:TEMP\com5.ps1` collides with the reserved device name — rename such temp files.
* `idf.py` is only on PATH after `. C:\esp\v6.1\esp-idf\export.ps1`; it prints a harmless "Your environment
  is not configured to handle Unicode characters" warning (`PYTHONUTF8=1` or ignore).
* COM4 = the dongle's USB-CDC (ESP32-S3 USB-Serial/JTAG). Tools: `tools\com-sniff-dongle.ps1` (9600
  read-only, sends `B`), `tools\com-listen.ps1 -Port COM5 -Baud 921600 -Sec 12 -Send <hex>` (node console).
  Never close a TCP connection to the Wi-Fi dongle (192.168.1.52:8090) without sending `C\r` first.
* Temp scripts left in `%TEMP%`: `gr.js`, `gd.js`, `ls.js`, `tail.js`, `winchk.ps1`, `vt.ps1`,
  `bridge-test.ps1`, `build-dongle.cmd` (obsolete), `build-dongle.ps1`, `probeB.ps1`, `probeB2.ps1`,
  `probeB3.ps1`, `banner.ps1`, `paths.ps1`, `run1.cmd`, `run2.cmd`, `ican*.js`, `uartclock.js`.

## Files (read these before acting)

| file | why |
|---|---|
| `firmware_4/app/proto.c`, `proto.h` | DATA ACK (`accepted & 0xFF`, ~930-948), `slotted_send()`/`ack_for()`/`resp_tick()`, `prog_rate_tick()`, `session_tick()` |
| `firmware_4/VERSION.md`, `firmware_4/out/lcdnode-full-v4.6.bin` | current image + hashes |
| `tools/v46-batch.js`, `tools/v46-core.js`, `tools/lcd-can-v46-upload.js` | V4.6 engine + SLCAN transport (gate clamp, adaptive window, tries) |
| `tools/v46-pacing-bench.ps1`, `tools/lcd-can-v46-floor.js` | pacing bench; floor command |
| `tools/lcd-v36-upload-server.ps1`, `tools/stop-v36-upload.ps1`, `tools/start-gui.ps1/.cmd` | 8092 server + launchers |
| `D:\Projects\Autinor\tools\icangui-web.ps1` | 8088 GUI server + proxy (other repo dir — tell the user before editing) |
| `Lcd_node_gui/index.html` | GUI (V4.6 panel, map upload) |
| `firmware/can_dongle/main/slcan.c`, `main\dongle_config.h` | the `B` bridge |
| `tools/com-sniff-dongle.ps1`, `tools/uart-sniff.js` | capture tools (sniff script needs `"B`r"`) |
| `D:\Projects\Autinor\docs\ican-parameter-map.md`, `ican-serial-protocol.md` | vendor parameter/UART protocol |
| `tools/out/v46-run.log`, `v46-journal.json`, `v44-attempt.txt` | evidence of the last runs |
| `work/v47/V47_FLOOR_MAP_MILESTONE.md` §10 | floor command + pacing notes |

## Wake-up prompt

The prompt to paste into the new session is in **`work\v47\WAKEUP_PROMPT_2026-12-28.md`** (same folder). It
points at this file; keep the two together.



