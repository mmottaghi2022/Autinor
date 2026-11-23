# Milestone: LCD node **V2.6** — CAN in the field, without the traps

**Scope.** Four fixes found by debugging a live node over the `PROGRAM` lead (COM5, 921 600 8N1). No wire
format, no pack format and no bit timing changes: an existing controller, an existing pack and an
existing bootloader are untouched.

**The symptom that started it.** "The node is in AUTO, the CAN wire is connected, and the panel does not
show the input." The live trace said otherwise — the node was receiving everything:

```
can rx   : PB8=1  edges in 2 s=414  frames received=15
can loopback: TX+RX ok, id=0x10 code=2
can ack  : ACKed by another node - the pair is alive
can: rec=0 tec=53 lec=0 ok
can 010: 00 32 00 06 82 A0 98 80 -> code=50 arrows=0 -> OUT OF SERVICE (50)
v2.5 alive
```

So CAN reception, the 100 kbit/s timing and the decode were all correct. What was wrong was *when the
node acts on what it receives*, and what survives a restart.

---

## 1. The four changes

### 1.1 The menu and the demo never drained the CAN queue

`MENU_Run()` and `MENU_Demo()` run their own loops and never call `PROTO_Poll()`. The queue is eight
frames deep and one frame is ~130 µs at 100 kbit/s, so **a menu that stayed open for 12 s meant every
frame in those 12 s was queued, overwritten and lost** — and the first thing on the glass after leaving
the menu was the scene from *before* the menu, not the live one. That is exactly how "it did not show
the input and then it did" looks from the outside.

* `proto.c`: new `PROTO_PollCan()` — the CAN half of `PROTO_Poll()`, on its own.
* `proto.c`: `PROTO_Poll()` now ends with `PROTO_PollCan()` (one implementation, not two).
* `menu.c`: `MENU_Run()` and `MENU_Demo()` call `PROTO_PollCan()` every pass.

The scene is now current while the menu is on screen, so leaving it shows the truth instead of the
pre-menu picture.

### 1.2 "OUT OF SERVICE" is no longer restored from flash

The scene record persisted `code`, `arrows` **and** `oos`, and `main.c` restored all three at boot. A
node that happened to be rebooted while the controller was sending code 50 therefore came back claiming
**out of service forever** — even with the CAN pair unplugged.

OOS describes the *link*, not the landing. Floor and arrows still survive a restart (that is the
original reason the record exists); OOS is now live-only.

* `config.c` `scene_append()`: `w.s.oos = 0`.
* `config.c` `CFG_GetScene()`: returns `*oos = 0`.
* `config.c` `CFG_SetScene()`: an OOS change no longer triggers a flash write (`oosMoved` dropped), so
  a genuine 50 no longer costs an append.

After a reboot the node shows the last floor and is corrected by the next `0x010` (~1 s later) — which
is the honest state, because nothing is known about the link yet.

### 1.3 The `0x7E0` NODE ALIVE frame is bus traffic too

`PROTO_OnFrame()` returned **before** `g_canFrames++` for the alive frame, so a segment that only
carried "NODE ALIVE" reported `0 frame(s)` in the `B` sweep — the diagnostic denied the very frame the
bench was using to prove the bus.

* `proto.c`: `g_canFrames++` moved to the top of `PROTO_OnFrame()`.
* `proto.c`/`proto.h`: `s_canLastMs`/`s_canSeen` and `uint16_t PROTO_CanAge()` — milliseconds since the
  last frame off the bus, `0xFFFF` before the first. An on-panel "CAN alive" element needs a *duration*
  ("nothing for 3 s"); a one-shot flag cannot say that, which is why the old hook could never drive one.

### 1.4 PB8's pull-up was really a pull-down

`GPIOB->CRH` selected `0x8` ("input with pull-up/pull-down"), but **which** of the two is decided by
`ODR8`, and it was never set. A powered transceiver drives RXD so a live bus saw no difference — but with
U7 unpowered, or the pair unplugged, the pin sat low and looked like a permanent dominant to the cell.

* `ican.c`: `GPIOB->BSRR = (1UL << 8);` after the `CRH` write.

---

## 2. What deliberately did **not** change

| item | value | why it stays |
|---|---|---|
| CAN bit timing | 36 MHz / 36 = 1 µs tq, SJW 1, TS1 7, TS2 2 → **100 kbit/s**, sample 80 % | measured working on the live node (`rec=0 lec=0`) |
| filter | mask 0, 32-bit, FIFO0 = accept everything | the code decides, like the vendor |
| frames | `0x010` floor, `0x02C/0x02D` call lamps, `0x2A0/0x2A2`, `0x7E0` alive | no controller change |
| scene persistence | floor + arrows still restored at boot | that fix (V2.0) is still right; only OOS moved out |
| pack / font / disk formats | untouched | v2.6 is a behaviour release |

**Errata, so nobody "fixes" it later:** `0x010` carries a **6-bit floor in `D[1]`** and the **arrows in
`D[4]` bits 5:4** (`arrows = (D[4]>>4)&3`). `proto.c` builds an 8-bit value with the arrow bits in place
and then masks `code &= 0x3F` — that is *not* a bug and it is exactly what the vendor's `main.c:554`
(`ShowFloor(new_floor&0x3F, new_floor>>6)`) does. There are no floor codes ≥ 64 to lose.

---

## 3. Build

```
powershell -File firmware\app\build.ps1 -Clean
```

```
FLASH: 39 816 B / 55 KB   70.70 %
RAM  : 19 104 B / 20 KB   93.28 %
image: firmware\out\lcdnode-full-v2.6.bin   48 008 B
       firmware\out\lcdnode-full-v2.6.hex
```

The merged image is boot (`firmware\boot\out\boot.hex`) + app, named from `APP_VERSION_*` by
`build.ps1`, so the artefact and the chip cannot disagree. **RAM is at 93 %** — the next feature needs
headroom, not a bigger build.

Flashing is unchanged (`docs\lcd-node-flashing.md`): `PROGRAM` + BOOT0 = 1 + reset → ST ROM loader
(115200 8E1) → `stm32flash`, or the 2 Mbaud bootloader. On the bench lead, DTR = BOOT0 and RTS = RESET;
`tools\com-listen.ps1` documents the safe (deasserted RTS, asserted DTR) convention.

---

## 4. Acceptance test — what the log must say

Run the console at **921 600 8N1** (not 115 200; that is the `-Define UART_BAUD=115200` diagnostic build).

| # | do | expect |
|---|---|---|
| 1 | power up | `LCD node V2.6 alive`, `boot: …`, then `v2.6 alive` once a second |
| 2 | leave it on the bus | `can 010: … -> code=NN arrows=N` about once a second; no `rec`/`lec` growth in `K` |
| 3 | press the GUI's `can_alive` button | `can 7E0: NODE ALIVE`, and `K`'s `frames received` includes it |
| 4 | open the menu for ~10 s with the bus live, then leave it | the panel shows the **current** floor, not the pre-menu one (this is the v2.5→v2.6 fix) |
| 5 | power-cycle with the CAN pair unplugged | the last floor — **not** "out of service" |
| 6 | `B` | a non-zero count at 100 k (the sweep now counts alive frames too) |

---

## 5. Known limits, stated so they are not mistaken for regressions

* **No on-screen "CAN alive" yet.** `PROTO_CanAge()` is the data source; drawing it needs a new element
  type in the pack format, `layout.c` and the designer. Doing that without a format bump is not possible.
* **No vendor-style "no signal" blink / auto re-arm.** The vendor's AUTO latch (`main.c:538-573` +
  `Protocol_Reset()` on timeout) is deliberately absent: CAN is applied unconditionally here, and the
  CREP/CAN selector only gates the CREP wire (`main.c:496`). Adding a timeout would mean deciding what
  the panel shows when *both* inputs are silent — a product decision, not a port.
* **The menu still cannot receive an upload.** Only the CAN queue is drained there; `PROTO_Poll()` (the
  `0xA5` upload parser) stays in the main loop, so the menu cannot corrupt a pack.
* `tec=53` on a bench node is history, not a fault: the counter keeps the count of failed transmissions
  from whenever the pair was last unplugged and decrements on each successful one.

