# CAN 500 kbit/s UID Session Handshake — Diagnosis

**Deliverable for:** `TARGET → 8B 01 → UID_LO → UID_HI → 8B 00` over CAN at exactly 500 kbit/s.

**Status: NOT DEMONSTRATED.** This run produced a **source-only forensic audit, a bitrate-audit proposal and a
controlled test plan**. No firmware, host tool or GUI file was modified; nothing was built or flashed; no frame was
transmitted for this report; COM5 was not opened; the GUI was not stopped and the dongle was not claimed. The
acceptance target is open and blocked on the authorisation points in §9.

**Trees under inspection**

| tree | role | version |
|---|---|---|
| `firmware_3/app/` | node firmware (what the board runs) | **V3.5** (`APP_VERSION_MAJOR 3`, `MINOR 5`) |
| `D:\Projects\_dongle_build_stable\main\slcan.c` | dongle firmware **as flashed** | the fixed build copy |
| `D:\Projects\dongle_stable_old_firm\main\slcan.c` | dongle firmware **as shipped** (reference, untouched) | — |
| `tools/` (`icangui-web.ps1`, `lcd-can-ident.js`, `lcd-upload.js`) | host | current |
| `work/v34/*.md` | predecessor investigations, reconciled in §3 | — |

> Every "proven" statement is a statement about **this source**, not about a binary. Where a binary matters, its
> hash is recorded.

---

## 0. Headline

1. **The two defects the earlier audits identified are already fixed in V3.5.** `PROTO_ServiceSession()` is now
   called from the frame-drain function (`proto.c:2006`, removed from `main.c:589-594`), and the RX ring no longer
   treats every `0x2A0` frame as bulk DATA (`ican_ring.c:13-68`). The monitoring those audits asked for also
   exists (`FOVR0`, `lostData`/`lostControl`/`overwrote`, pending/accept/expiry counters). **Neither can be the
   reason the handshake fails on V3.5.**
2. **A source-proven host defect reproduces the observed failure exactly.** `tools/lcd-can-ident.js` builds the UID
   from discovery as **10 bytes** (`:121-122`) and then sends `UID_HI` from indices `6..11` (`:215-217`). Indices 10
   and 11 are `undefined`; `hex()` (`:97`) calls `b.toString(16)` on each byte, which throws — so **`UID_HI` never
   reaches the wire**. The node stores `UID_LO`, never reaches `uidHave == 3`, and therefore **answers nothing**,
   which is exactly the recorded bench observation.
3. **The firmware's identity answer cannot carry the full 96-bit UID.** `proto.h:65` defines answer part 1 as
   *"uid[6..9], floor, flags"* — 6 + 4 = **10 of 12 bytes**. Confirmed on the wire today:
   `49 81 92 B9 47 54 31 38` + `49 82 35 01 41 32 01 00`. **Bytes 10..11 must be known out of band**, so a host
   that derives the UID from the bus alone can never build a valid `UID_HI`. Item 2 is the consequence.
4. **The dongle RX bug was real, is fixed, and is in the flashed image** (§2). It hid **node → host** answers, so
   it could mask an `8B 00` or an `8B 02`. It could **not** have dropped `UID_LO`/`UID_HI`, which travel
   host → node. With it fixed, silence on the bus is now meaningful evidence.
5. **500 kbit/s has a second, independent precondition** that has already bitten this bench: the pin happens
   ~7.2 s after reset and fails if the pair is not idle (`work/v34/CAN_INIT_500K_FAILURE_ANALYSIS.md`). A "500 k"
   image that boots `can: NOT READY` answers nothing at *any* rate.

---

## 1. Exact source paths and line references

### 1.1 Node protocol (V3.5) — `firmware_3/app/`

| item | value | location |
|---|---|---|
| host→node / node→host ids | `0x2A0` / `0x2A1` | `proto.h:12-13` |
| session answer status | `STS_SESSION 0x8B` | `proto.h:33` |
| NAK codes | `10 NO_SESSION`, `11 BAD_SESSION`, `12 STALE_GEN`, `13 UID_MISMATCH` | `proto.h:43-46` |
| discovery | `DISC_CHAR 'I' 0x49`, req `0x00`, ans0 `0x81` = **uid[0..5]**, ans1 `0x82` = **uid[6..9], floor, flags** | `proto.h:62-71` |
| programming-link rate | `CAN_PROG_KBPS 500` | `proto.c:171` |
| rate gate | `session_net_ok() = !s_srcCan \|\| ICAN_Rate()==500` | `proto.c:173-176` |
| session lifetime | `SESSION_MS 5000` | `proto.c:75` |
| alive predicate | `SES_OPEN` **and** not expired — pending is **not** alive | `proto.c:178-183` |
| `TARGET 0x0B` | tag filter → rate gate → sid → generation → pre-emption → `8B 01` | `proto.c:880-998` |
| `UID_LO` / `UID_HI` | two silent guards, 6-byte store, `uidHave` OR, `uidHave==3` block | `proto.c:1000-1095` |
| pending → open | `PROTO_ServiceSession()` (persist + read-back + `8B 00`) | `proto.c:2122-2167` |
| **its only call site** | inside `PROTO_PollCan()`, after the drain | `proto.c:2006` (comment `:1971-2005`) |
| former call site | removed, with the reason left in place | `main.c:589-594` |
| BEGIN / BEGIN2 | `if (!session_alive()) ack(1,10)` | `proto.c:439-450`, `:623-650` |
| DATA | session required **only when `s_srcCan`** | `proto.c:480-496` |
| END | over the bus: session **and** `f[6]!=0` **and** `f[6]==sid` | `proto.c:652-716` |
| APPLY | over the bus: session **and** `f[7]==sid` | `proto.c:718-740` |
| doctor FIND answer | flags: bit0 ready, bit1 pictures, bit2 OOS, **bit3 = `ICAN_Rate() != 100`** | `proto.c:1273-1318`, `:1308-1311` |
| UID source | `0x1FFFF7E8`, 3 words → 12 bytes LE | `uid.c:13-30`, `uid.h:19-20` |
| tag | `UID_Word(0)` = uid[0..3] LE | `uid.c:47-50` |
| 96-bit compare | `UID_Matches()` over **12** bytes | `uid.c:67-76` |
| generation rules | window 1..32767, `0` refused, half-window refused | `gen.h:40-56` |

### 1.2 RX path and its monitoring — `firmware_3/app/`

| item | location |
|---|---|
| FIFO0 drained in the RX ISR **and** in the loop (`ICAN_Service()`) | `ican.c:481-486`, called `proto.c:1966` |
| `FOVR0` detected, counted, cleared | `ican.c:43`, `:455-461` |
| ring policy: DATA dropped, control never silently dropped | `ican_ring.c:13-68` |
| ring counters exposed | `ican.c:662-663`, `ican_ring.c:85-94` |
| autobaud at boot | **disabled** — `/* ICAN_AutoBaud(); */` `ican.c:397-401` |
| rate pin | `ICAN_SetRate(CAN_RATE_KBPS)` checked; failure keeps the old timing and prints | `ican.c:403-429` |
| boot pin message a test can assert | `can: pinned to <N> kbit/s (dedicated-bus build)` | `ican.c:426-428` |

### 1.3 Host — `tools/`

| item | location | note |
|---|---|---|
| SLCAN line builder, `hex()` | `lcd-can-ident.js:97`, `:101-108` | `hex()` throws on `undefined` |
| discovery parse | `lcd-can-ident.js:113-127` | `uid12 = uid6 (6) + bytes[2..5] (4)` = **10 bytes** |
| TARGET | `lcd-can-ident.js:198-207` | tag `uid[0..3]` LE, `sid|op<<7`, gen LE |
| UID halves | `lcd-can-ident.js:209-219` | **sends `uid12[6..11]`** — the defect |
| ACCEPT wait | `lcd-can-ident.js:221-225` | last `8B` in the window, **detail not checked** |
| session flow | `lcd-can-ident.js:273-324` | discovery → target → halves → verdict |
| V2 uploader with `--sid` | `lcd-upload.js:22-25`, `:67-70`, `:198`, `:303-304`, `:322` | END `f[6]`, APPLY `f[7]` |
| GUI CAN kernel (single reader, monotonic ring) | `icangui-web.ps1:1483`, `:1497` | `CanRingSeq` cursors |
| GUI one-owner guard | `icangui-web.ps1:114`, `:1344`, `:1665-1667`, `:3052`, `:3416` | `CanBusyUntil` |
| GUI V3 session support | **none** | no `0x0B`/`0x0C`/`0x0D`/`0x8B` in the 306 894 B server |


---

## 2. The dongle RX bug — original defect, correction, proof

### 2.1 Original defect

`pump_rx()` moves frames the CAN cell received into the dongle's output path. In the shipped firmware it is called
from **two tasks**:

| task | call | loop behaviour |
|---|---|---|
| `slcan_task` (USB console) | `slcan.c:816` (original) | `for(;;)` with **no delay** — a bare spin |
| `slcan_net_client` (TCP 8090) | `slcan.c:881` (original) | blocks in `select()` |

Both take `s_outLock` first, so whichever wins appends the frames to **its own** output. The spinning USB task won
essentially always. Measured consequence on this bench (2026-12-02 15:47): a network client received **15 frames
after connecting and then zero for 12 s** while a controller kept transmitting `0x0E0` about once a second — with
that controller alone on the pair.

### 2.2 Correction (fixed build copy only)

`Git`-level unified diff, original → fixed (5 hunks, 2 of them compile-only):

```c
/* 1. compile-only: the declaration used by pump_bridge() moved to the top of the file
      ("s_lastUsb undeclared" otherwise) — the shipped file could not compile as-is */

/* 2. new state, one owner for the receive stream */
static volatile int s_netClient = -1;

/* 3. USB task: it no longer consumes the stream while a network client is attached, and it yields */
-            pump_rx();
+            if (s_netClient < 0) pump_rx();
             maybe_banner();
             out_flush();
             xSemaphoreGive(s_outLock);
         }
+        vTaskDelay(1);                     /* was a bare spin: it starved every other task and the lock */

/* 4. TCP client claims the stream on entry */
+    s_netClient = cl;
     for (;;) { ... }

/* 5. and releases it when the client goes */
+    s_netClient = -1;
```

Fixed-file anchors: `s_netClient` declared `slcan.c:816`, USB-task guard `:831`, `vTaskDelay(1)` `:836`, claim
`:857`, net-client `pump_rx()` `:899`, release `:908`.

### 2.3 Proof that the running dongle carries it

| evidence | value |
|---|---|
| image built by the fixed tree | `D:\Projects\_dongle_build_stable\build\can_dongle.bin`, **741 808 B**, 2026-12-02 15:50:40 |
| SHA256 | **`714E8C959F7B31F46E855F81D4E7D347590178D1A57465C42E3E9DB260DE6EC5`** |
| that same hash was hash-verified by the flasher before reset (recorded when the image was written) | exit 0 |
| behavioural proof, dongle alone | `frames 26 → 114 in 12 s` continuous, listing `0E0/03D/010/023/02C/032–037/01F/024/031` |
| behavioural proof, protocol | identity answers, `8B 04`, `NAK 11`, IDENT v3.5 all now arrive (today's captures, §5) |

**Not yet proven by instrumentation:** no on-device build string was read from the dongle (that needs the SLCAN
channel, i.e. authorisation A5). If absolute certainty is required, the dongle's diag counters (`frames`,
`overrun`, `busErrors`) can be read and compared against a USB-only session — see A5.

### 2.4 What this bug can and cannot explain

| direction | path | could the bug drop it? |
|---|---|---|
| host → node (`TARGET`, `UID_LO`, `UID_HI`, `BEGIN`…) | PC → TCP → `twai_transmit` | **no** — the transmit path is untouched by `pump_rx()` |
| node → host (`8B 01`, `8B 00`, `8B 02`, ACK/NAK) | `twai_receive` → `pump_rx()` → socket | **yes** — this is exactly what it hid |

Therefore the dongle bug can explain *"the ACCEPT was never seen"* but **not** *"the halves were never processed"*.
The predecessor audits' inference ("the halves never reached `handle_frame`") rested on the absence of an answer
that the dongle was capable of swallowing. That inference is **not sound** and is withdrawn here.


---

## 3. Firmware session state machine (V3.5, as it is now)

### 3.1 Call graph of the UID path

```
CAN frame 0x2A0
  └─ CAN1 RX0 ISR ─ ican.c:481-486 ─ fifo_drain()                        [or loop: ICAN_Service(), ican.c:521-540]
       └─ ican_ring_push() ─ ican_ring.c:32-68      (control frames are NOT dropped as DATA — V3.4 D2)
            └─ ICAN_Pop() ─ ican.c:557-570
                 └─ PROTO_PollCan() ─ proto.c:1943-1946
                      ├─ PROTO_OnFrame(id,data,dlc) ─ proto.c:1138
                      │     ├─ 0x7E0 discovery / FIND branches      proto.c:1199-1318
                      │     └─ id == 0x2A0 → s_srcCan = 1; handle_frame(data); s_srcCan = 0   proto.c:1320-1329
                      │           ├─ OP_TARGET  0x0B  proto.c:880-998    → ack(STS_SESSION, SES_UID)   :983
                      │           ├─ OP_UID_LO  0x0C  proto.c:1000-1095 → store uid[0..5], uidHave |= 1
                      │           ├─ OP_UID_HI  0x0D  proto.c:1000-1095 → store uid[6..11], uidHave |= 2
                      │           │      └─ uidHave == 3 → UID_Matches() → state = SES_PENDING     :1043-1072
                      │           └─ everything else: BEGIN/DATA/END/APPLY gates   :439-740
                      └─ PROTO_ServiceSession() ─ proto.c:2006 → :2122-2167
                            └─ CFG_SetGen(gen) → read-back → s_lastGen = gen, state = SES_OPEN,
                               ack(STS_SESSION, SES_ACCEPT) = 8B 00                              :2152-2166
```

**Ownership property (V3.4, D1):** the drain and the session completion are in the *same* function, so every loop
that can create a `SES_PENDING` can also complete it — the main loop (`PROTO_Poll`), `MENU_Run()`
(`menu.c:239`) and `MENU_Demo()` (`menu.c:326`). The former single call site at `main.c:593` is gone
(`main.c:589-594`).

**No double completion:** `PROTO_ServiceSession()` returns unless `state == SES_PENDING` (`proto.c:2126-2127`), and
it is the only writer of `SES_OPEN` and the only sender of `SES_ACCEPT`.

### 3.2 States and the exact answer set

| from | trigger | to | answer on the bus |
|---|---|---|---|
| any | `TARGET`, tag matches, rate 500, sid≠0, gen newer | `SES_NONE` (id/gen/deadline set) | `8B 01` SES_UID |
| any | `TARGET`, tag ≠ `UID_Tag()` | unchanged | **silence** (by design: another board) |
| any | `TARGET` over CAN at rate ≠ 500 | unchanged | `8B 04` SES_NET |
| any | `TARGET` with sid = 0 | unchanged | `8B 05` SES_BAD_ID |
| any | `TARGET` with gen not newer / 0 / half-window | unchanged | `8B 03` SES_STALE_GEN |
| `SES_NONE`, id matches | one UID half | `SES_NONE` (half stored) | **silence** — *a single half is never answered* |
| `SES_NONE`, id matches | second half, 96 bits match | `SES_PENDING` | silence *yet* |
| `SES_PENDING` | next `PROTO_ServiceSession()` pass, gen persisted + read back | `SES_OPEN` | `8B 00` SES_ACCEPT |
| `SES_PENDING` | `CFG_SetGen()` fails | dropped | `8B 06` SES_GEN_FAIL |
| `SES_PENDING` | 5 s deadline before the service pass | dropped | **silence** (counted as `s_sesExpN`) |
| `SES_NONE`, id matches | second half, 96 bits differ | dropped | `8B 02` SES_UID_BAD |
| `SES_OPEN` | 5 s with no in-session frame | `SES_NONE` | silence |
| `SES_PENDING`/`SES_OPEN` | further UID half | unchanged | **silence** (`state != SES_NONE` guard) |

### 3.3 Reconciliation with the predecessor audits

| predecessor item | status in V3.5 | evidence |
|---|---|---|
| **D1** — a pending session could only be completed from `main()` | **FIXED** | `proto.c:2006` inside `PROTO_PollCan`; `main.c:589-594` explains the removal |
| **D1 follow-up** — `session_tick()` returns early unless `SES_OPEN`, so a pending session *lingers* | **not a defect any more**, and documented | `proto.c:1979-1984` |
| **D2** — the ring dropped any `0x2A0` frame when full, control frames included | **FIXED** | `ican_ring.c:13-21` classify, `:44-67` three-way policy, counters `lostData`/`lostControl`/`overwrote` |
| **D3** — `FOVR0` uncounted, ring loss invisible, `UART_Debug` compiled out unless `DBG_UART=1` | **FIXED** | `ican.c:43`, `:455-461`, `:662-663`; `DIAG_TRACE` blocks throughout |
| "the halves never reached `handle_frame`" | **inference withdrawn** — see §2.4 | an absent answer is not proof while the dongle could swallow it |
| "UART completes the session, CAN does not" | still *observed*; the mechanism proposed here is host-side (§4.3), not carrier-side | `proto.c:1320-1329` vs `:1876-1881` run the same handler |

**Verdict for §3:** the firmware state machine is internally consistent and every silent path is now either
counted or impossible. Nothing in the V3.5 session machine needs a correction to reach `8B 00`.


---

## 4. UID byte order and frame validation

### 4.1 The firmware side is correct and consistent

| fact | evidence |
|---|---|
| UID is **12 bytes** (96 bits), read from `0x1FFFF7E8` as 3 LE words | `uid.h:19-20`, `uid.c:13-30` |
| `UID_Tag()` = bytes 0..3 little-endian | `uid.c:38-50` |
| `TARGET` tag is `f[1] \| f[2]<<8 \| f[3]<<16 \| f[4]<<24` compared to `UID_Tag()` | `proto.c:892-898` |
| `UID_LO` stores `uid[0..5]` (`base = 0`), `UID_HI` stores `uid[6..11]` (`base = 6`) | `proto.c:1004`, `:1040` |
| `UID_Matches()` compares **all 12** bytes | `uid.c:67-76` |
| sid must match and state must be `SES_NONE` for a half to be stored | `proto.c:1022-1029` |

With the UID given in this commission, `92 B9 47 54 31 38 35 30 41 32 34 33`:

```
tag  = bytes[0..3] LE            = 92 B9 47 54            → 0x5447B992   (matches the brief)
UID_LO f[1..6] = uid[0..5]       = 92 B9 47 54 31 38
UID_HI f[1..6] = uid[6..11]      = 35 30 41 32 34 33
```

### 4.2 The identity answer cannot deliver 12 bytes — and this is the structural defect

`proto.h:65`:

```c
#define DISC_ANS1  0x82   /* d1 of answer part 1 (uid[6..9], floor, flags) */
```

Part 0 carries `uid[0..5]` (6 bytes) and part 1 carries `uid[6..9]` (4 bytes) plus `floor` and `flags`. That is
**10 of the 12 UID bytes**; `uid[10]` and `uid[11]` are **never transmitted**.

Measured on the bench today (identity request `t7E084900000000000100`, V3.5 board, floor 1):

```
7E0 [8] 49 81 92 B9 47 54 31 38     <- part 0: uid[0..5]
7E0 [8] 49 82 35 01 41 32 01 00     <- part 1: uid[6..9]=35 01 41 32, floor=01, flags=00
```

Consequences:
* a host **cannot** learn the full 96-bit UID from the bus alone;
* `uid[10]`/`uid[11]` must come from another source (the console boot line `id: ... uid=<25 hex>`
  `docs/lcd-node-identity-milestone.md:30`, or a commissioning record);
* both facts are *silent* to the operator — nothing fails visibly, the session simply never opens.

**Byte-order discrepancy that must be reconciled before any 500 k run.** The brief's UID has
`uid[6..9] = 35 30 41 32`, the wire (and `work/uart-session.ps1`'s default `92B947543138350141323433`) has
`uid[6..9] = 35 01 41 32`. **Byte 7 differs: `0x30` vs `0x01`.** If a host sends the wrong byte the node answers
`8B 02` (SES_UID_BAD) — an *answer*, not silence — which would be misread as a handshake failure. Tiebreaker: the
console `uid=` line, which prints `UID_Hex()` straight from the silicon.

### 4.3 The host defect that reproduces the recorded observation

`tools/lcd-can-ident.js`:

```js
// :113-127  discovery parse
const uid12 = pending.uid6.concat(f.bytes.slice(2, 6));   // 6 + 4 = 10 bytes   <-- only 10
...
out.push({ uid12, uidHex: hex(uid12), ... });

// :97
const hex = a => a.map(b => b.toString(16).padStart(2, '0').toUpperCase()).join('');

// :101-108
function send(id, bytes) { const h = hex(bytes); ... sock.write(line + '\r'); }

// :212-219
function uidConfirmSend(uid12, sid) {
  send(0x2A0, [0x0C, uid12[0], uid12[1], uid12[2], uid12[3], uid12[4], uid12[5], sid]);  // OK
  await sleep(60);
  send(0x2A0, [0x0D, uid12[6], uid12[7], uid12[8], uid12[9], uid12[10], uid12[11], sid]); // 10,11 = undefined
}
```

`uid12[10]` and `uid12[11]` are `undefined`; `hex()` calls `b.toString(16)` on the first `undefined` it meets and
**throws** before any byte is written. Therefore:

| step | what actually happens |
|---|---|
| `TARGET` | sent, node answers `8B 01` ✔ |
| `UID_LO` | sent correctly; node stores the half and answers **nothing** (by design) |
| `UID_HI` | **never sent** — the tool throws inside `hex()` |
| ACCEPT | never requested, never sent → the host waits its timeout |
| what an operator sees | *"UID_LO: no answer, UID_HI: no answer, no ACCEPT"* |

That is **exactly** the bench row recorded by the predecessor audit (`work/CAN_UID_SESSION_FAILURE_AUDIT.md`,
"C:\Program Files… CAN 500 kbit/s: UID_LO no answer / UID_HI no answer"). Note the extra trap: **"no answer" to
`UID_LO` would have been normal anyway** — a lone half is never answered (`proto.c:1086-1093`). So the recorded row
never contained any evidence of loss.

Scope: the defect needs the UID to come from discovery. The maintenance tooling that takes a **12-byte UID from a
list** (`work/phase2/can-com.ps1`, `-Uid` supplied by the operator/commissioning record) does not have it.

### 4.4 Frame validation summary (what a host must get right)

| field | must be | consequence if wrong |
|---|---|---|
| `TARGET f[1..4]` | `uid[0..3]` LE | no answer at all (tag mismatch is deliberately silent) |
| `TARGET f[5]` | `sid (1..127) \| op<<7` | `8B 05` if `sid == 0` |
| `TARGET f[6..7]` | generation LE, newer than the node's persisted value, ≠ 0 | `8B 03` |
| `UID_LO f[1..6]` | `uid[0..5]`, `f[7] = sid` | silent (guard) if sid ≠ session id |
| `UID_HI f[1..6]` | `uid[6..11]`, `f[7] = sid` | silent (guard) if sid ≠ session id; `8B 02` if bytes differ |
| `END f[6]`, `APPLY f[7]` | session id, non-zero, over the bus | `NAK 11` |
| rate (CAN) | exactly 500 | `8B 04` at TARGET, and `SES_NET` again at activation |


---

## 5. Host / GUI response-correlation analysis

### 5.1 The GUI cannot drive this handshake at all

`tools/icangui-web.ps1` (306 894 B) contains **no** `0x0B`, `0x0C`, `0x0D` opcode and **no** `0x8B` status handling.
Its uploader is V2-shaped (`BEGIN`/`DATA`/`END`, now optionally carrying a session id via the new `--sid`), so:

* **the GUI cannot open a V3 session**, and therefore cannot be used for the 500 k acceptance test;
* the test must be driven by `tools/lcd-can-ident.js` (which does speak TARGET/UID) or by the maintenance manager
  in `work/phase2/can-com.ps1` (which takes the 12-byte UID out of band).

### 5.2 What the GUI *does* get right

| property | implementation |
|---|---|
| one reader only | `Can-Pump` → `CanRing` with a monotonic `CanRingSeq`; every module reads `Get-CanFramesSince(cursor)` and consumes nothing (`icangui-web.ps1:1483`, `:1497`) |
| single SLCAN owner | `Open-CanLink` (`:1344`) plus the `CanBusyUntil` lease (`:114`, `:1665-1667`, `:3052`, `:3416`), with `busyReason` surfaced to the pages |
| no hidden interference… | …while the lease holds. **Without** a lease, a page poll reconnects and takes the dongle's single client. Measured today: a direct read of the dongle returned nothing until the server was stopped, then answered immediately. |

### 5.3 Correlation weaknesses that would mislead a 500 k run

| # | weakness | evidence | effect |
|---|---|---|---|
| C1 | `targetSent()` takes the **last** `8B` in a 400 ms window; `waitSessionAccept()` takes the **last** `8B` in a 900 ms window and **never checks `detail`** | `lcd-can-ident.js:205-206`, `:221-225`, `:317-318` | a delayed `8B 01` (or a late `8B 03`) is accepted as "the confirm answer" and the run is reported as a failure |
| C2 | answers can arrive **one exchange late** | measured today: a `NAK 10` belonging to a previous `BEGIN` appeared in the *next* capture window (`C:\Temp\gate3.txt`, first line of step 1) | C1 is not hypothetical |
| C3 | the tool clears its frame buffer per request (`frames.length = 0`) | `:200`, `:213`, `:234` | good: no stale frames from earlier requests — but it also discards the `8B 01` it just matched, so cross-checking is impossible |
| C4 | UID_HI never sent (10-byte UID) | §4.3 | the run cannot succeed with a discovered UID |
| C5 | no BEL / refused-transmit detection | the dongle answers a refused transmit with BEL; the host parses only `t…` lines | a command that never left the dongle looks like a lost frame |
| C6 | two nodes on the bench | tag is 32 bits (`proto.c:892`) | duplicate `8B 01`; also a second node's `NAK` pollutes `0x2A1` |

### 5.4 What the wire looks like today (V3.5, 100 kbit/s, one node, dongle fixed)

These captures are the **pre-condition evidence** for the 500 k test: the link, the board and the gates are all
individually visible, and nothing here is a session.

| # | sent | answer | meaning |
|---|---|---|---|
| 1 | `t2A080100000000000000` PING | `2A1 02 00 01 05 03 00 00 00` | IDENT **v3.5**, link healthy |
| 2 | `t2A080201200011223344` BEGIN | `2A1 01 0A` | **NAK 10** `NAK_NO_SESSION` |
| 3 | `t2A080300…` DATA ×3 | `2A1 01 0A` ×3 | same refusal per data frame |
| 4 | `t2A080B92B94754011027` TARGET (real tag) | `2A1 8B 04` | **SES_NET** — 100 k field bus |
| 5 | `t2A080400000000000500` END, sid 5 | `2A1 01 0B` | **NAK 11** `NAK_BAD_SESSION` |
| 6 | PING / TARGET at 500 k | *(nothing)* | the board is a 100 k image |
| 7 | identity request | `49 81 …` / `49 82 …` | UID part 0 + part 1 (10 bytes), floor 1, flags 0 |

Recorded artefacts: `C:\Temp\gate.txt`, `C:\Temp\gate2.txt`, `C:\Temp\gate3.txt`, `C:\Temp\uid2.txt`,
`C:\Temp\v35can.txt` (raw SLCAN and decoded frames).


---

## 6. Root cause — ranked, with the evidence for each

| rank | cause | class | evidence | what it explains | what it does NOT explain |
|---|---|---|---|---|---|
| **R1** | **`lcd-can-ident.js` cannot send `UID_HI`** when the UID came from discovery (10-byte array → `undefined` → `hex()` throws) | host | `lcd-can-ident.js:97`, `:113-127`, `:209-219` — proven by reading the code | the exact recorded observation: TARGET answered, `UID_LO` sent, **no `UID_HI`**, no ACCEPT, silence | would give `8B 02` if the bytes were merely wrong instead of missing |
| **R2** | **the identity answer carries only 10 of 12 UID bytes** (`uid[10..11]` never transmitted) | firmware/protocol | `proto.h:65` + wire `49 82 35 01 41 32 01 00` | why a host that relies on the bus alone cannot build a valid `UID_HI`; it is the structural parent of R1 | does not affect a host that is given the 12-byte UID |
| **R3** | **the dongle's RX-stream race hid node→host answers** | dongle (fixed) | §2 diff + hash + behaviour | a completed session (or `8B 02`) that "never came back" | cannot drop `UID_LO`/`UID_HI` (transmit path) |
| **R4** | **UID byte 7 disagreement** (`0x30` in the brief vs `0x01` on the wire) | record/host data | §4.2 | a run that fails with `8B 02` and looks like a lost frame | does not produce silence |
| **R5** | **the 500 k pin can fail at boot** if the pair is not idle (`INAK` never clears) → `can: NOT READY`, node silent at every rate | firmware + bench procedure | `ican.c:403-429`, `work/v34/CAN_INIT_500K_FAILURE_ANALYSIS.md` | "500 k image answers nothing at all" | does not apply to a node that answers at 100 k |
| **R6** | historical D1/D2 (pending session unserviced; control frames dropped) | firmware — **already fixed in V3.5** | §3.3 | would explain the same symptom on V3.3/V3.4 images | not present in the current tree |

**Which is "the" root cause?** For the *recorded bench observation* the most economical explanation is **R2 + R1**,
with **R3** removing the last piece of contrary evidence. All three are now either fixed (R3) or precisely
identified (R1, R2). **None of them has been confirmed by a completed 500 k handshake**, because that handshake
has never been run with a 12-byte UID on a 500 k node through the fixed dongle.

---

## 7. Proposed minimal correction (nothing implemented)

### P1 — host: give the tool the full UID (blocks the test, 10 lines)

* Add `--uid <24 hex>` to `tools/lcd-can-ident.js`, used in preference to the discovered value.
* Hard-fail with a clear message instead of throwing: if `uid12.length < 12`, print
  `discovery gives only 10 of the 12 UID bytes - pass --uid (see the console id: line)` and stop **before** TARGET.
* Optional: `--uid` may also be read from a file so a commissioning record can be reused.

### P2 — protocol: make the identity answer able to carry 96 bits (needs a version bump; NOT for the test)

`proto.h:65` spends two bytes of part 1 on floor and flags. Options, cheapest first:

1. add a **third part** `0x83` = `uid[10..11]` + reserved bytes — additive, old hosts ignore it;
2. move `floor`/`flags` to the `0x83` part and let `0x82` carry `uid[6..11]` — cleaner, but changes the meaning of
   an existing answer.

Either way the tool must be updated in the same change, and IDENT's minor version should move so a host can tell
whether the third part exists. **Out of scope until the handshake itself is proven.**

### P3 — host: correlation hardening (small, and it makes the test verdict trustworthy)

* `waitSessionAccept()` must require `detail === 0` for ACCEPT and must report *every* `8B` seen with its
  timestamp, instead of silently returning the last one.
* `targetSent()` should assert `detail === 1` and log the detail it got.
* Log a `BEL` (0x07) from the dongle as "the dongle refused to transmit" rather than ignoring it (C5).

### P4 — nothing else

No change to `SESSION_MS`, to the 500 kbit/s rule, to the generation window, to any frame layout, or to the
`session_alive()` gates. No retries inside the node. No UART session.


---

## 8. Required 500 kbit/s test image and hardware setup (specification only — nothing built)

### 8.1 The image

| item | requirement |
|---|---|
| source tree | `firmware_3/app/` (V3.5) — the same tree audited here; **not** `firmware/` (V2.56, must stay untouched) |
| build command | `& build.ps1 -Define @('CAN_RATE_KBPS=500', 'DIAG_TRACE=1')` — called **directly with an array** (a `powershell -File … -Define A,B` call collapses to one `-D` token) |
| why DIAG | the DIAG build is the only one that prints `[DISP]`, `[UID_LO]/[UID_HI]`, `[SES]`, `fovr=` and the ring counters (`DIAG_TRACE` blocks in `proto.c`/`ican.c`) |
| **define verification (all three, not just the log)** | 1. `firmware_3/app/out/build.txt` line `defines: CAN_RATE_KBPS=500 DIAG_TRACE=1`; 2. the DIAG-only strings present in the `.bin` (`[SES] state=`, `[DIAG] rx=`, `fovr=`, `txnom=`) as the V3.4 report did; 3. **behaviour**: the boot console prints `can: pinned to 500 kbit/s (dedicated-bus build)` |
| image identity to record | size + SHA256 of `app/out/*.bin` **and** the merged `out/lcdnode-full-*.bin`, before flashing |
| config to keep | session gates, generation window, UID authentication, `SESSION_MS` — all unchanged |

**A boot that prints `can: FAILED to pin 500 kbit/s` or `can: NOT READY` invalidates the run** (§6/R5): the node
would be silent at every rate and any handshake result would be meaningless.

### 8.2 The bench

| # | condition | why |
|---|---|---|
| 1 | **one node** on the pair; the iCan/production controller **physically disconnected** | a 32-bit tag collision duplicates `8B 01`; a live controller adds traffic and can hold the pair dominant |
| 2 | dongle at **S6 (500 k)**, confirmed by `S6` on the SLCAN channel and by `/api/canrate` | the gate is `ICAN_Rate()==500` |
| 3 | **the dongle's SLCAN channel closed while the node boots** | `ICAN_Init()` pins at ≈7.2 s after reset and needs ≥11 consecutive recessive bits; a peer auto-retransmitting blocks `INAK` (`work/v34/CAN_INIT_500K_FAILURE_ANALYSIS.md`) |
| 4 | **one SLCAN owner**: the GUI server stopped or leased out (`/api/can/close` + stop), nothing else polling | the dongle serves one client; measured today, a second reader sees silence |
| 5 | node console captured at **921 600 8N1, DTR = BOOT0 high, no reset pulse**, or the DIAG console log otherwise unavailable | the console is the only place the state transitions and counters appear |
| 6 | the **full 12-byte UID** from the console `id: … uid=<25 hex>` line, not from discovery | discovery truncates (`proto.h:65`) |
| 7 | a generation that is newer than the node's persisted value, ≤ 32767 ahead; record it before and after | `gen.h:40-56` |

### 8.3 The run (one handshake first; 20 repeats only if the first succeeds)

| step | stimulus | must be established |
|---|---|---|
| 1 | node boot console | `can: pinned to 500 kbit/s`; no `NOT READY` |
| 2 | dongle `C`/`S6`/`O` | SLCAN at 500 k, channel open |
| 3 | `PING` `t2A0 01 …` | `2A1 02 00 01 05 …` IDENT v3.5 |
| 4 | `TARGET` with `92 B9 47 54`, sid 1, gen G | **`8B 01`** (SES_UID) |
| 5 | `UID_LO` `0x0C` + `uid[0..5]` + sid | console `[UID_LO] DISPATCHED (half stored, have=1)`; **no bus answer expected** |
| 6 | `UID_HI` `0x0D` + `uid[6..11]` + sid | console `[UID_HI] DISPATCHED (have=3)` then `[UID] ACCEPTED` |
| 7 | — | state `SES_PENDING`; `CFG_SetGen` written and read back |
| 8 | — | state `SES_OPEN` |
| 9 | — | **`2A1 8B 00`** (SES_ACCEPT) within 1 s of step 6 |
| 10 | record | generation before/after, `fovr=`, `lctl=`, `lostd=`, `txnom=`, TEC/REC from a FIND, dongle counters |

Capture per run: raw SLCAN TX/RX with timestamps, the console log, the counters above, the panel state
(menu closed / menu open). **Repeat 20×** only after one clean pass, with ≥5 runs having the menu deliberately
opened during the exchange (that is the historical D1 scenario, now fixed but never verified on hardware).

**Pass criterion:** `TARGET → 8B 01`, `UID_LO` accepted, `UID_HI` accepted, `SESSION → 8B 00`, all on one
connection at 500 kbit/s, and 20/20 with at least one menu-open run.

---

## 9. Authorisation points (each is a separate decision)

| id | action | risk | needed for |
|---|---|---|---|
| **A1** | edit `tools/lcd-can-ident.js` (P1 `--uid`, P3 correlation) | host-only, reversible | the test cannot pass without P1 |
| **A2** | change the identity-answer protocol (P2) | firmware + tool + version bump | not needed for the handshake; belongs to commissioning |
| **A3** | **build** the 500 k DIAG image | build only, no device touched | the test |
| **A4** | **flash** that image onto the board (and restore V3.5-100k afterwards) | device state; needs BOOT0/RESET by hand, per the V3.4 report | the test |
| **A5** | take the SLCAN channel: stop the GUI server / `/api/can/close`, then `C`, `S6`, `O` and transmit TARGET/UID frames | the dongle serves one client; the GUI is down while it runs | the test |
| **A6** | the 20-run matrix incl. menu-open runs | bench time | the pass criterion |

Until A1–A6 are granted: **no frame is transmitted and no source, image or device is changed.** Everything in this
document is a reading of source that already exists plus captures that already happened before it was written.


---

## 10. Phase B — GUI bitrate awareness (proposal only, not implemented)

**The rule that must not be broken:** the dongle's rate and the node's rate are two different facts. Setting the
dongle to 500 k does **not** change the node, and the GUI must never imply that it does.

The node reports exactly one bit (`proto.c:1308-1311`): **bit 3 of the FIND flags = `ICAN_Rate() != 100`**. It never
says *which* rate it is on. The GUI already decodes it (`can-doctor.html:101`, `:156`), so the smallest safe
improvement is presentational plus one refusal:

| # | change | where | rule it respects |
|---|---|---|---|
| **B1** | label the existing selector **"dongle / bus rate"** and show the value the server actually holds (`/api/canrate` → `{"kbps":100,"slcan":"S3"}`) | `can-doctor.html:306-329`, `icangui-web.ps1` status strip | the dongle rate is exact and known |
| **B2** | show a **separate node-rate** field with exactly three values: `100 k` (bit 3 clear), `not 100 k` (bit 3 set), `unknown` (no FIND answer) | doctor row + the state column | never invent "500 k" from a single bit |
| **B3** | show a **compatibility** line: `OK` when both known and equal; `MISMATCH` when node = 100 k and dongle ≠ 100 k, or node = not-100 k and dongle = 100 k; `UNKNOWN` otherwise | doctor + maintenance page | compatibility is a comparison, not an assumption |
| **B4** | **refuse to start a maintenance session / upload** when the node reports **100 k** and the dongle is not at 100 k — and refuse when the node reports **not 100 k** but the dongle is at 100 k | server-side guard next to the `CanBusyUntil` lease (`:3052`, `:3416`), mirrored in the page | it is already refused by the firmware (`8B 04`); refusing earlier gives a reason instead of a silence |
| **B5** | when the node's rate is only "not 100 k", the text must say the truth: *"the node is not at 100 kbit/s; its exact rate is not reported by this firmware"* — and a maintenance attempt must additionally state *"a CAN session requires exactly 500 kbit/s"* | doctor + maintenance page | no claim beyond the evidence |

Explicitly **not** proposed: inferring 500 k from the dongle setting; auto-changing the dongle rate when a mismatch
is seen (live rate switching destabilises this dongle); adding a node-rate setter over CAN (none exists,
`ican.c:403-429` + §3 of the brief).

---

## 11. Verdict against the definition of success

```
TARGET   → 8B 01        NOT DEMONSTRATED at 500 kbit/s
UID_LO   → accepted     NOT DEMONSTRATED at 500 kbit/s
UID_HI   → accepted     NOT DEMONSTRATED at 500 kbit/s
SESSION  → 8B 00        NOT DEMONSTRATED at 500 kbit/s
```

What *is* established by this document:

* the V3.5 firmware's session state machine is coherent, its two historical defects are fixed, and its silent paths
  are enumerated and (except the expiry race, which is now inside one loop pass) impossible;
* the recorded bench failure has a **source-proven host cause** (R1) with a **structural parent** (R2) and a
  **fixed masker** (R3) — no mystery remains that requires a firmware change to explain it;
* a 500 k run is **specified**, including the exact image, the define-verification triple, the bench conditions that
  have invalidated earlier attempts, and the ten observations that constitute a pass;
* nothing was flashed, nothing was built, no device was claimed and no frame was sent while producing this report.

**Next action is a decision, not a test:** grant A1 (host tool) and A3/A4/A5 (build, flash, channel) or stop here.

