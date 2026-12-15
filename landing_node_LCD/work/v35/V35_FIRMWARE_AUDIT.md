# V3.5 firmware audit — a build to flash, and why

Date: 2026-12-02.  Tree: `firmware_3/`.  Verified against the bench state of the same day.

## Verdict

Two real defects were found in the CAN bring-up, both of which produce **exactly** the reported symptom
("the node blinks, the button does nothing, the dongle sees nothing"), and both are fixed. Nothing on the
wire changed: no id, no opcode, no status byte, no payload. The version is bumped to **3.5** so the build
can be told apart on the bus and in the console.

There is also one new *diagnostic-only* frame (0x0B0, once a second) that is compiled **only** when the
build is given `CAN_BENCH_BEACON=1`. It is not in the release image.

## Defect 1 — a failed CAN init was permanent

`ican.c`, `ICAN_Init()`: every init-mode transition is bounded (`ICAN_INAK_MS` 20 ms, `ICAN_NOINAK_MS`
200 ms) and every failure is recorded in `s_initFault` … and then **nothing ever retried it**. There was no
caller: `grep ICAN_EnsureReady` found no such symbol before this change.

bxCAN leaves initialisation only after counting **11 consecutive recessive bits**. If the pair is busy at
the instant of boot — a peer retransmitting an un-acknowledged frame is enough, 9–10 bit gaps — the
transition fails, the cell stays in initialisation mode, and a cell in init mode **neither acknowledges nor
drives the bus**. From then on the node is deaf at every bit rate: no PING answer, no doctor answer, and its
own button frames never leave. The display keeps running and the LED keeps blinking at 1 Hz. That is the
state measured on this bench.

Fix (`ican.c`, new `ICAN_EnsureReady()`, called from `ICAN_Service()` on every pass of every CAN-polling
loop — main loop and both menu loops):

* step 1 — the cheap case: clear `INRQ`. If the cell was only parked, this is enough and nothing is
  reprogrammed (BTR and the filters are untouched);
* step 2 — still dominant on RX: enter init (bounded), reprogram the timing this build wants
  (`ICAN_BOOT_KBPS`), leave init again;
* at most once every `ICAN_RETRY_MS` (500 ms), one comparison per pass while healthy;
* each recovery prints one console line (`can: recovered - …`) so the event is visible, not silent.

Effect: a node whose boot clashed with a busy pair now comes alive **within a second of the bus going
quiet**, instead of needing a power cycle.

## Defect 2 — auto-retransmit can deadlock a two-node bench

`ican.c`, `ICAN_Init()`: `CAN1->MCR = CAN_MCR_INRQ | CAN_MCR_ABOM` — the vendor's auto-retransmit (NART off).

If the node puts a call frame on the pair while the dongle is not acknowledging (its own cell parked in init
mode, which is the state that makes *this* node deaf too), bxCAN retransmits **for ever**. The frame then
holds its mailbox **and** the bus:

* the node cannot queue anything else — `ican_tx()` finds all three mailboxes busy and the frame is dropped
  (counted in `s_txNoMailbox`, invisible on the wire);
* the pair never falls idle, so neither cell can count the 11 recessive bits needed to leave init.

That is a mutual deafness with no escape but a power cycle.

Fix: **one-shot transmit by default** (`CAN_ONE_SHOT_TX`, default 1). The cell tries once, gives up
(TEC += 8, `ABOM` recovers bus-off by itself), and the bus goes idle between attempts so the other node can
leave init. A frame that loses *arbitration* is still retried by the hardware — NART only governs
retransmission after an *error* — so normal operation on a live iCan bus is unchanged. Build with
`-Define CAN_ONE_SHOT_TX=0` to restore the vendor behaviour.

## Addition 3 (diagnostic builds only) — 1 Hz bench beacon on 0x0B0

The node says nothing spontaneously on the bus: until a button is pressed or a question is asked, a silent
node and a dead node look identical from the dongle. `proto.c`, inside `PROTO_PollCan()` under
`#ifdef CAN_BENCH_BEACON`, sends one frame per second on **0x0B0** (the id the iCan docs give the idle
landing node), payload:

```
d0 floor   d1 major   d2 minor   d3 init fault (0 = healthy, 1/2/3 = failing step)
d4 FIFO0 overruns   d5 TX refused (no mailbox)   d6 DATA frames lost   d7 0x01 = cell ready
```

A node whose cell is parked **cannot** send it — which is precisely the information the bench lacks. It is
not compiled into a release build.

## Proof

### Builds (ARM GCC 13.2, `firmware_3/app/build.ps1`)

| image | app | merged (boot+app) | FLASH used | RAM used |
|---|---|---|---|---|
| release 100 k | 50 160 B | 58 352 B | 49.0 KB / 55 KB | 17.3 KB / 20 KB |
| DIAG + beacon 100 k | 53 240 B | 61 432 B | 94.3 % | 86.4 % |
| DIAG + beacon 500 k | 53 540 B | 61 732 B | 94.8 % | 86.4 % |

Zero errors. The only warnings are the toolchain's own newlib stubs (`_read`/`_write` not implemented) and
an RWX LOAD segment — both pre-existing and unrelated.

### Each change was found *inside the produced binary*, not only in the source

| check | release 100 k | DIAG+beacon 100 k | DIAG+beacon 500 k |
|---|---|---|---|
| string `can: recovered - the cell left init mode` | present | present | present |
| string `can: recovered - timing reprogrammed` | present | present | present |
| symbol `ICAN_EnsureReady` in the map | yes | yes | yes |
| string `dedicated-bus build` (CAN_RATE_KBPS != 100) | absent (correct) | absent (correct) | **present** |
| beacon code size delta | — | +140 B vs DIAG-only | +140 B |

### The merged image is in the layout the flasher needs

The app is linked at `0x08002000`; flashing an app-only image at `0x08000000` is what produced the "node
does not start" failure earlier. Both merged images were checked byte-wise:

```
app vector table @0x2000: SP=0x20005000  reset=0x0800C2D1 / 0x0800CA4D   OK
bootloader @0x0000: 1684 B programmed, 6508 blank                        OK
```

### Tests

* `firmware_3/tests/run-tests.ps1`: the two mirror models pass — ring policy **33 checks / 0 failures**,
  session servicing **40 checks / 0 failures**.
* **Honest limitation:** the C unit tests were **skipped** — there is no host C compiler on this machine
  (`gcc`, `clang`, `cc`, `tcc` all absent from PATH). They model the ring and the session, not the CAN
  bring-up; the bring-up changes are verified by the binary checks above and must be verified on the node.

## Artifacts

| file (`work/v35/images/`) | bytes | SHA256 |
|---|---|---|
| `lcdnode-v3.5-release-100k-full.bin` | 58 352 | `8622BE731E5DEAFD3EE4FE70E217E4231010F61CF3FB991B58400EA8A665853A` |
| `lcdnode-v3.5-diag-beacon-100k-full.bin` | 61 432 | `1EC7A4324AC03EC0281ABB4B70BF87050DC076AE4A13BF4A17D0A39AB5D4FB16` |
| `lcdnode-v3.5-diag-beacon-500k-full.bin` | 61 732 | `67E478032139913E7ECE62B48858D7C82C86790E50F4F9F407A5160BB0C11B3E` |

Each also has a `.hex` next to it for a Keil/ST-Link path.

## Flash procedure

Flash the **merged** image at `0x08000000` (the flasher does that by default; only an app-only image needs
`-S 0x08002000`, and these builds do not produce one):

```
powershell -NoProfile -ExecutionPolicy Bypass -File tools\lcd-flash-stm32flash.ps1 `
    -Image work\v35\images\lcdnode-v3.5-diag-beacon-100k-full.bin -Port COM5
```

Start with the **DIAG + beacon 100 k** image: 100 kbit/s is the rate this node already answered at, and the
DIAG build prints its CAN state. Move to the 500 k image only after 100 k is proven.

## What to expect — the decision tree

With the PROGRAM lead on the console (921600 8N1) and `/canlab` **Enabled**:

| observation | meaning |
|---|---|
| `0B0` appears in the lab **every second** | the node transmits and the dongle acknowledges: the CAN path is healthy, the original problem is gone |
| `0B0` every second, but a button press produces no DLC-1 frame | the button/scan path (`uio.c`), not CAN |
| console prints `can: still in init mode after 200 ms - RX stuck dominant` **repeatedly** | the cell can never leave init: RX is held dominant → pair shorted, CANH/CANL crossed, transceiver unpowered, or no common ground. **Hardware, not firmware** — and it is now reported instead of being silent |
| console prints `can: recovered - …` once, then `0B0` appears | the boot clash happened and the retry fixed it — exactly the failure this build addresses |
| nothing at all on the console, LED blinking | the PROGRAM lead is not connected (RX/TX/GND) |

## Remaining risk

The two fixes remove the *firmware* reasons for a deaf node. They cannot remove a wiring or transceiver
fault: if `RXD` is held dominant by the pair, the cell still cannot leave init — but it now says so every
500 ms and the beacon stays absent, which separates hardware from firmware in one look.

