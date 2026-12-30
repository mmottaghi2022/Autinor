You are picking up work on the Autinor "LCD node" project in d:\Projects\Autinor\landing_node_LCD
(workspace root) with the sister repo dir D:\Projects\Autinor.

FIRST read, in this order:
  1. work\v47\HANDOFF_WAKEUP_2026-12-28.md   (the whole file)
  2. work\v47\V47_FLOOR_MAP_MILESTONE.md    (§10 floor command + pacing)
  3. work\v46\HANDOFF_WAKEUP.md              (protocol background)
Treat every claim there as unverified until you see it in a file or a fresh log — the user insists on
proof from files/logs, no hand-waving.

TWO JOBS, in this order:

1) LCD-node FIRMWARE update for upload SPEED.
   The V4.6 upload pauses at every ACK gate and each pause costs one dongle round trip. The node's DATA
   ACK carries the accepted frame count only as ONE BYTE (firmware_4/app/proto.c, accepted & 0xFF) and
   the firmware coalesces ACKs, so gates > 256 are unverifiable and the host clamps at 4x (256).
   Make the accepted-frame count unambiguous past 256 (16-bit field or a cumulative counter in the ACK),
   adapt the host behind a version flag so old nodes keep working (tools/v46-core.js, tools/v46-batch.js,
   tools/lcd-can-v46-upload.js), rebuild firmware_4/out/lcdnode-full-v4.6.bin, update firmware_4/VERSION.md
   (size + SHA-256).
   Must keep working: V4.4 sequential upload (tools/lcd-can-v44-upload.js), the answer slots
   (RESP_SLOT_MS 3, slotted_send()/ack_for()), the attempt counter (tools/v44-attempt.js), and the V4.6c
   rate fix s_rates[0] = { 36, 6, 1, 100 } (do NOT revert).
   BEFORE changing anything, re-run the host tests — work\v36\host\v46-batch.test.js last full pass was 78
   and that was BEFORE the final engine edits (progress round 1 try/advisory, status tries >= 6, ACK gate
   waits 3 windows, tail drain before END2); also v46-core, v46-journal, v44-attempt, v44-batch-plan,
   v44-core, v44-server-mock (v44-gui-model L12 is a known pre-existing failure).

2) DONGLE job: get the ESP32-S3 dongle's USB<->UART "B" bridge working on COM4 and capture the vendor
   iCAN tool's UART menu protocol (STX '3' addr ETX read, '4' datetime write, '8' byte write + checksum).
   Facts: the bridge is ALREADY in the built/flashed image — the banner is a static string that does not
   list B (the string "bridge open" is in D:\Projects\_dongle_build_stable\build\can_dongle.bin); the
   earlier test sent a bare 'B' with no CR, so send "B\r" at 9600 (also try B<rate>\r) and expect
   "# bridge open 9600 8N1 on GPIO13/14"; leave the bridge with ESC 'b'.
   ESP-IDF is the VS Code extension install: C:\esp\v6.1\esp-idf + python env
   C:\Users\User\.espressif\python_env\idf6.1_py3.12_env — `. C:\esp\v6.1\esp-idf\export.ps1` then
   `idf.py build` / `idf.py -p COM4 flash`. D:\esp\esp-idf is a stub and C:\Espressif has no python_env —
   ignore both. There is NO ESP MCP in your tool set.
   A clean build sits in D:\Projects\_dongle_build_bridge (killed at ~259/1083 objects, log
   %TEMP%\dongle-build.log, script %TEMP%\build-dongle.ps1); the warm tree
   D:\Projects\_dongle_build_stable builds incrementally (do not overwrite its image unless you mean to
   lose the v1015 raw-TX fix).
   After the last session COM4 emitted continuous binary noise at 9600 AND at 115200 instead of the ASCII
   banner (an accidental DTR/RTS pulse had put the chip in download mode; esptool --after hard_reset
   brought it back) — resolve that state first (power cycle), then run a 9600 read-only capture with
   tools\com-sniff-dongle.ps1 after fixing its 'B' to "B\r".

WORKING RULES:
  * The terminal mangles long inline PowerShell commands (PSReadLine "top was negative") and .ps1 files
    cannot be dot-run: write scripts to %TEMP%\*.ps1 and run
    `powershell -NoProfile -ExecutionPolicy Bypass -File <file>`; write results to a file and read it.
  * Never open a TCP connection to the Wi-Fi dongle (192.168.1.52:8090) and close it without C\r first.
  * Do not edit firmware_4/app/main.c or menu.c (those edits were reverted on purpose).
  * Ask the user before editing D:\Projects\Autinor\tools\icangui-web.ps1 (outside this repo).
  * Show your plan before executing; verify each claim with a file or a fresh log.
