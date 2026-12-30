# V4.6 — "the node ignores the floor command at 100 kbit/s after start-up" (2026-12-26)

Bench: node `56FF70067586534959411167` on COM5 (921 600 8N1, DTR asserted = BOOT0 low), three nodes
(56FF70.., 39FF6B.., 50FF6C..) answering identify at 100 kbit/s, WiFi dongle 192.168.1.52:8090 driven at
SLCAN **S3 = 100 kbit/s** through the GUI server's agent API (`/api/agent/can/open`, `/api/agent/can/send`,
`/api/agent/can/recv` on 127.0.0.1:8088).

## 1. The floor frame DOES go over the CAN bus, not over the UART

COM5 was opened **read-only: 0 bytes written to the port**. `0x010` data `00 04 00 00 00 00 00 00` was put on the
bus by `GET /api/agent/can/send?id=010&data=0004000000000000` at **10:12:27.606** (and shown by
`/api/agent/can/recv` as `010 tx 8 0004000000000000, dir=tx, src=agent, at 10:12:27.606`). The node answered on the
console:

    can 010: 0x0 0x4 0x0 0x0 0x0 0x0 0x0 0x0 -> code=4 arrows=0
    render: enter
    render: partial
    render: no ARROW element in this design
      el 1 restore: 61 ms  el 1 start type=2 box=40,234 0x0 font=2 size=136 fg/bg=1/255
    , paint 14 ms
      el 3 repair
    render: 87 ms, 1 el

Repeated with code 6 (10:17:57, `render: 41 ms, 1 el`) and with codes 1..9 every 2 s (10:22:33 .. 10:23:09, every
one decoded and painted). So a 100 kbit/s floor frame is received and the floor box is repainted; the wired-up
case works. `K` on the console at that moment: `can: rec=0 tec=0 lec=0 ok`, loopback ok, "ACKed by another node".

## 2. Why it looks dead "after start up": ~18 s of deafness, ~24 s before a
      frame is acted on

The node cannot be power-cycled in this setup (it is attached to the UART), so RESET was pulsed over the PROGRAM
lead exactly as `work/uid-reset.ps1` documents (DTR = BOOT0 low, RTS high for 80 ms). COM5 was listen-only.
A `0x010` floor frame with a new code went out on the bus every 2 s throughout.

| capture t | node line (or action) | meaning |
|---|---|---|
| 3.09 s | *(RESET pulse, RTS 80 ms)* | |
| 13.72 s | `nBXG\P` | MCU **restarts 10.0 s after the pulse** (bootloader) |
| 14.58 s | `[1450] stage 2 ok: uart` | node clock 1.45 s |
| 15.67 s | `[2551] stage 3 ok: usb` | |
| 16.20 s | `lcd: power mode 0x9C sleep_out=1 display_on=1` | LCD_Init |
| 17.56 s | `[4441] stage 4 ok: panel` + `lcdtest: ...` | LCD self-test |
| 19.08 s | `content: ok` / `pack: fonts 5/9 layouts 4/4 ...` | NAND store + fonts + layouts |
| 20.70 s | `[7561] stage 5 ok: nand+store` | |
| **20.72 s** | **`can: ok`** | **CAN cell initialised (node ms 7561)** |
| 20.76 s | `blink start t=7572` | 7 clock blinks + 3 s hold |
| **27.19 s** | `blink done t=14072` / `ready` / `loop: enter` | **main loop starts (node ms 14072)** |
| 27.20 s | `can 010 ... code=2`, `code=3`, `code=4`, `code=5` (4 lines at once) | the frames that arrived after `can: ok` were queued in the 31-slot ring and are dispatched here |
| 27.79 s | `render: full` ... `render: 526 ms, 4 el` | first full paint |
| 29.05 s | `can 010 ... code=6` -> `render: 42 ms, 1 el` | first *live* floor after boot |

Measured in 2 runs (10:29:2x and 10:33:2x): identical, ±0.05 s.

Consequences:
* A `0x010` that arrives **before `can: ok` (~17.6 s after the reset pulse)** is **lost**: the codes sent at
  4.5 / 6.6 / 8.6 / 10.6 / 12.6 / 14.6 / 16.6 s never appear.
* A `0x010` that arrives between `can: ok` and `loop: enter` (~24.1 s) is queued and painted all at once
  (2,3,4,5 in the run above).
* The lift controller sends `0x010` **only when the landing state changes** (`proto.c` "the controller sends this
  frame only when the state CHANGES"). So a node that boots and then sees no *new* change keeps the scene it
  restored from flash (`scene: restored code=0`) - "I send the floor command after start-up and the node does not
  show it".

## 3. Where the 24 s go (firmware, all in `firmware_4/app` + `firmware_4/boot`)

1. **~10 s - the bootloader listens for an OTA image at every boot.**
   `boot/boot.c:352-357`: `flags = cfg_word(CFG_W_FLAGS); t = (flags & CFG_FLAG_STAY_BOOT) ? OTA_WAIT_SYNC_STAY
   (5000) : OTA_WAIT_SYNC_MS (300)`. `CFG_W_FLAGS` is word 65 of the settings page (`boot/flashmap.h:45`).
   The application does **not** keep that word: `app/config.c` writes its records into any free slot
   (`cfg_free_slot()`, `config.c:226-243`) - erased slots read `0xFFFFFFFF` (bit0 = 1) and a scene record
   starts with `0x5B` (bit0 = 1). `u_getc()` (`boot.c:132-141`) counts `g_core_hz/8000` polls per "ms" (~2 ms
   each here), so 5000 iterations is the ~10 s measured.
2. **~5.5 s - `BOOT_STAGE_BLINKS` (default 1).** `app/main.c:188-212`: `boot_stage(n)` waits 350 ms and blinks
   n x (90 + 160) ms: 0.60 + 0.85 + 1.10 + 1.35 + 1.60 = 5.50 s of pure LED blinking inside the boot.
3. **~3.5 s - LCD_Init, LCD_SelfTest, the three full-screen fills, STORE_Init + FONT_LoadAll + LAYOUT_LoadAll**
   (`main.c:319-368`).
4. **`ICAN_Init()` runs only after all of that** (`main.c:393`, after `STORE_*`): `can: ok` at node-ms 7561.
   Before that the node neither acknowledges nor decodes anything.
5. **6.5 s after `can: ok` the main loop still does not run**: `main.c:473-507` blinks the clock code
   (7 x 500 ms = 3.5 s) and then holds 3 s (`while ((msTimer - t0) < 3000)`), spinning on `msTimer`.
   `PROTO_PollCan()` is only called from the `while (1)` loop after `ready` (`main.c:513-515`), so the frames
   that arrive in that window pile up in the ring and are dispatched in one burst at 27.20 s.

## 4. Candidate fixes (not applied - decision pending)

| # | change | saves |
|---|---|---|
| 1 | production build `-Define BOOT_STAGE_BLINKS=0` (`app/main.c:188`) | ~5.5 s |
| 2 | bootloader: treat an erased word (0xFFFFFFFF) as "not stay-boot", or reserve word 65 for the bootloader (`boot/boot.c:352`, `boot/flashmap.h:45`) | ~10 s |
| 3 | move `ICAN_Init()` right after `UART_Init()` (before LCD/NAND) | the node ACKs from ~1.5 s, frames are queued |
| 4 | call `PROTO_PollCan()` inside the clock-blink/hold block (or drop the 3 s hold in a production build) | up to 6.5 s before the first frame is acted on |

With 1+2+4 the node would be listening and acting ~2-3 s after power-up instead of ~24 s.

## 5. Tooling notes from this session

* The GUI agent API (`/api/agent/can/send`) answers **HTTP 200 with `ok:false`** when the link is down; a caller
  must read `ok` from the body (an unchecked `Invoke-WebRequest` silently "sends" nothing).
* After the node was powered down mid-use the GUI server's socket to the dongle went stale: `/api/can/status`
  still said `connected:true, slcanAlive:true` while every `/api/agent/can/send` returned
  `ok:false, "no CAN link (dongle closed and no WiFi SLCAN)"` (the write throws). `tools/lcd-can-identify.js`
  worked directly at the same moment (3 nodes at 100 kbit/s). Restarting the GUI server
  (`D:\Projects\Autinor\tools\start-gui.ps1 -NoOpen`) restored the agent API.
* `tools/com-listen.ps1` needs `-ExecutionPolicy Bypass` on this host, and a redirect target named `com1.txt`
  is rejected (PowerShell treats `com1:` as a device) - use another file name.
