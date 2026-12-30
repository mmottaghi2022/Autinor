# CAN uploader + node download — algorithm

**Two halves of the same exchange:** the **host tool** `tools/lcd-can-v36-upload.js` (top of this file) and
the **node side** that receives the upload, `firmware_4/app/proto.c` (from "Node side" below).

**Short reference, written 2026-12-16 before the `diag6` build.** Source: `tools/lcd-can-v36-upload.js`
(640 lines) + `tools/uid-core.js`. The V2 sender (`lcd-upload.js`) and the serial sender are separate and
unchanged.

## What it talks to

| item | value |
|---|---|
| link | TCP **SLCAN** to the WiFi dongle (`--host 192.168.1.52 --port 8090`), one client slot |
| open sequence | `C`, `S6` (= 500 kbit/s, `--kbps`), `O`, 200 ms apart, then 400 ms settle (`openLink`) |
| connect guard | `out/v36-link.lock`: refuses a new connect within **6 s** of the last (rapid reconnects wedge the dongle) |
| frames | 8-byte frame: **0x2A0 host→node**, **0x2A1 node→host**, 0x7E0 only for `--identify` |
| generation | `--gen N`, else `out/v36-gen.txt` +1 (monotonic, wraps 65535→1); every run writes it |
| defaults | `--burst 12`, `--gap 6 ms`, `--tries 4`, `--settle 3500 ms`, `--sid 1` |
| pack | `PK01`/`PK02`: 4-byte magic, count byte, per object `[id][len][data]` |

Every received frame is appended to `frames[]` with a running number (`seq`), a timestamp and its bytes.
All waits work on **a cursor**: `cursor() = seq`, "frames since the mark" = `frames.filter(f => f.seq > c)`.
So an answer that arrives late is never mistaken for the answer to the *next* question.

## Step 1 — `openSession()`

1. **PING** — `0x2A0: 01 00 00 00 00 00 00 00`, `ask()` up to 3×, 900 ms each → wait for `0x2A1` status **2**
   (IDENT: `02 00 model ver fonts objmask mapcount mode`). Prints `IDENT: model … version byte …`.
2. **TARGET** — `0x0B, tag[4], sid|op<<7, gen(LE16)`, `ask()` up to 4×, 900 ms → expects `8B 01` (SES_UID:
   "tag hit — send your 96 UID bits"). Any other `8B xx` → refusal.
3. **sleep 1200 ms** — lets every duplicate of the TARGET answer land before the UID halves go out.
4. **UID halves** — up to 3 rounds. Each round: `LO, LO, HI, HI` (`0x0C` = uid[0..5]+sid, `0x0D` =
   uid[6..11]+sid), **45 ms** between frames, **each half sent twice** (work-around for the "first frame
   after a gap is lost" symptom). Then waits up to 15 × 200 ms for `8B 00` (SES_ACCEPT).
   * `8B 01` inside this window = a late TARGET answer, ignored.
   * No ACCEPT → **verify with the same TARGET**: `8B 03` = generation already persisted → session is open
     (ACCEPT was lost, not withheld); `8B 00` → open; `8B 01` → halves did not land → next round.
   * A TARGET is never repeated inside the UID loop: TARGET resets `uidHave` (proto.c:965-979).
5. Session is now open: `sid` + generation, kept alive by any in-session frame (`SESSION_MS` 5 s).

## Step 2 — object plan

`--obj <kind>` (all objects of one id) / `--only-index N` (one position in the pack) / `--only-list 1,3,5`.

## Step 3 — `putObject(o)` — up to `--tries` (4) attempts

### 3a. BEGIN
`0x02, kind, len(LE16), crc32(LE32)` (`0x08 BEGIN2` for len > 65535). Up to 8 tries, back-off 1 s → 8 s:
`prime()` PING then BEGIN → sleep `(t+1)` s → look at **the last status-0/1 frame in the window**:
* status 0 **and detail 0** → BEGIN accepted;
* status 1 → NAK; detail 10/11 (no/bad session) → reopen the session; other NAK → retry;
* nothing → "BEGIN unanswered", wait 2.5 s, try again (a busy node is not a dead one).

### 3b. DATA
6 bytes per frame: `0x03, seq, data[6…]`, `seq` = 0…255 wrapping. Every **12** frames (`--burst`) a PING is
sent first (`prime()`, 25 ms) — the "lost first frame" lands on the PING, never on DATA. After each burst:
sleep `--gap`, then any status-1 frame since the mark → NAK → abandon the attempt and retry the object.

### 3c. END
`0x04, 0,0,0,0,0, sid, 0` (≤65535) or `0x04, crc[0..3], 1, sid, 0` (big, BEGIN2). Preceded by a PING.
Verdict: poll every 500 ms, take **the last status-0/1 frame**, and only accept it once the stream has been
quiet for two polls (1 s). Success = status 0 **and** detail 0 (a wrapped DATA progress ack is byte-identical
to `ack(0,0)`, so it is never taken for the END answer).
On success: `--settle` (3.5 s) with a PING each second (session keep-alive) before the next object.
On failure: print `classifyAnswer`, sleep 300 ms, retry the object.

## Step 4 — APPLY and result

`0x05, 1, 0, 0, 0, 0, 0, sid` → sleep 900 ms → ACK iff the last status-1 / status-0-detail-0 frame is status 0.
Final line: `RESULT: <n> committed, <m> failed, <k> in the pack   tx lines …  rx frames …  dongle BEL x…`,
exit code 0 / 1 (object failed) / 2 (no link) / 3 (session refused) / 4 (pack unreadable).

## Things the uploader *assumes* (and what the DIAG runs showed instead)

* "the bridge eats the first frame after a quiet gap" → every burst is PING-primed, every UID half is sent
  twice. The diag3/diag4 console runs show the loss/doubling is **inside the node's FIFO0 read**
  (`fifo_drain`: FMP0 = 1 pending → 2 `[RX]` records), not on the bridge side.
* "duplicating a DATA frame is not allowed" → DATA is never repeated; only control frames are doubled.
* The per-window verdict is always **the last** status-0/1 frame (see BEGIN/END above) — the fix of
  2026-12-16; earlier versions took the first `ack(0,0)` they saw.

---

# Node side — receiving the upload (`firmware_4/app/proto.c`, `ican.c`, `store.c`)

## A. Receive path (before any protocol decision)

```
bxCAN CAN1 (500 kbit/s build)  filter bank 0, mask 0 = accept every id, FIFO0 depth 3, FMPIE0
  IRQ 20  USB_LP_CAN1_RX0_IRQHandler → fifo_drain()                 (ican.c)
  main loop ICAN_Service() → fifo_drain()   (PRIMASK critical section, the fallback drain)
fifo_drain():  while (RF0R & FMP0) { read RIR/RDTR/RDLR/RDHR → CanFrame → ican_ring_push(&s_ring)
                                      RF0R |= RFOM0 }
ican_ring     : 32 slots (31 usable), SPSC; full → DATA dropped (lostData), control replaces newest
                 (lostControl when the newest is also control), others replace newest (overwrote)
PROTO_Poll() → PROTO_PollCan():                                             (proto.c:1992)
    ICAN_DiagDump()   (DIAG build only)      discovery_tick()
    session_tick()    read_tick()             ICAN_Service()
    while (ICAN_Pop(&id, data, &dlc)) PROTO_OnFrame(id, data, dlc);
    STORE_Tick()      (at most ONE block erase per pass)
    PROTO_ServiceSession()   (persists a SES_PENDING session, sends 8B 00)
```

`PROTO_OnFrame(id, …)` — every frame counts (`g_canFrames++`, `s_canLastMs`, `s_canSeen`); then:

| id | handler |
|---|---|
| **0x2A0** | `s_srcCan = 1; handle_frame(data); s_srcCan = 0;` (no DLC check) |
| 0x7E0 | discovery ('I' identity round, slotted answers) / doctor 'N' answer to 0x7E0 alive |
| 0x010 | controller floor/orientation frame |
| other | ignored |

`handle_frame()` = `switch (f[0])` over the opcodes; **every answer** goes through `send_frame(status,
detail, payload)`: `ICAN_Send(0x2A1, f)` first, then `0xA5 + f[0..7]` on the PROGRAM lead (no USB in the
V4.0 production build).

## B. Session state (`proto.c`)

`SES_NONE(0)` → `SES_PENDING(1)` → `SES_OPEN(2)`. `session_alive()` = `state == SES_OPEN` **and**
`msTimer ≤ deadline`. `session_touch()` = `deadline = msTimer + SESSION_MS` (**5000 ms**). Any accepted
in-session frame refreshes it. `session_tick()` (every main-loop pass) is the only expiry owner: deadline
passed → if a **CAN-owned** transfer is open: `STORE_Abort()` + clear `s_pendOn/s_xferOn/s_xferCan/
s_dataCount`; then `session_drop()`.

| frame | gates (CAN) | answer |
|---|---|---|
| **TARGET 0x0B** `tag(4) sid\|op<<7 gen(2)` | tag == `UID_Tag()` (else silent); `ICAN_Rate()==500` (else `8B 04` SES_NET); sid ≠ 0 (`8B 05` SES_BAD_ID); `GEN_Usable && GEN_Newer(gen, s_lastGen)` (`8B 03` SES_STALE_GEN) | pre-empts an open transfer (`STORE_Abort`), `sid/gen/op` stored, `uidHave=0`, `state=SES_NONE`, `netAllow`, touch → **`8B 01` SES_UID** |
| **UID_LO 0x0C / UID_HI 0x0D** | `state==SES_NONE`, `f[7]==sid`, deadline not passed — else silent | `uid[0..5]` / `uid[6..11]` stored, `uidHave \|= 1/2`; when `==3`: net gate (`8B 04`), `UID_Matches` → yes: `state=SES_PENDING` (**no answer yet**); no: `8B 02` SES_UID_BAD + `session_drop` |
| `PROTO_ServiceSession()` (main loop) | `state==SES_PENDING`, deadline alive, `netAllow` | `CFG_SetGen(gen)` + read-back: OK → `state=SES_OPEN`, touch, **`8B 00` SES_ACCEPT**; fail → `8B 06` SES_GEN_FAIL; timeout → drop, silent |

## C. Transfer (`handle_frame` cases)

**BEGIN 0x02** `kind len(2) crc(4)` — gates: `session_alive()` else **NAK 10**; if a transfer is open, only its
own carrier (`xfer_owner_ok()`) else NAK 7. Then `session_touch`, `s_xferCan=1`, `s_xferOn=1`,
`s_pendOn=1`, `s_pendKind=f[1]`, `s_pendLen`, `s_pendCrc`, `s_seqExpect=0`, `s_dataCount=0`, `s_gapGate=0`,
`STORE_Abort()` → **`ack(0,0)`**. *Nothing is written to NAND by BEGIN.*
**BEGIN2 0x08** — same gates, 32-bit length, CRC deferred to END.

**DATA 0x03** `seq + 6 bytes` — order of the checks:
1. `s_srcCan && !session_alive()` → **NAK 10**;
2. `!xfer_owner_ok()` → NAK 7;
3. **first DATA of the object** (`s_pendOn`): `objIdx = payload[4]` (map/set kinds force 0) →
   `STORE_Begin(kind, idx, len, crc)`; refusal → clear transfer state, `ack(1, rc)`;
4. `!STORE_Busy()` → NAK 7;
5. `want = (STORE_Uploaded()/6) & 0xFF`: `seq != want` → if `s_gapGate` (host asked OP_PROGRESS in this
   transfer): **NAK 9** "gap, ask PROGRESS"; else legacy resync: if something stored and `seq == want-1`
   → duplicate → `ack(0, want)` and **no store**;
6. `session_touch()`; `STORE_Data(payload, 6)` → error: `STORE_Abort()` + `ack(1, rc)`;
7. `s_dataCount++`; every **16** accepted frames → `ack(0, uploaded/6 & 0xFF)` (progress detail).

**END 0x04** — `!xfer_owner_ok()` → NAK 7; from CAN: `session_alive() && f[6] != 0 && f[6] == sid` else
NAK 11; `f[5]==1` → CRC from `f[1..4]` (`STORE_SetExpectedCrc`); `STORE_End()` → `rc != 0` → `ack(1, rc)`
(5 = length/CRC mismatch, 7 = no upload open); success → `s_reloadPending=1`, `g_lastCommitMs=msTimer`
(3 s repaint hold-off), transfer flags cleared → **`ack(0,0)`**.

**APPLY 0x05** `cmd, arg, … sid` — from CAN: `session_alive() && f[7] == sid` else NAK 11 →
`PROTO_Apply(f[1], f[2])` (1 activate design, 2 reload settings, 3 reset, 4 vendor picture, 5 floor,
6 wipe) → `ack(0,0)`.

**Other opcodes** — `PROGRESS 0x09`: status 5, `D2..D5 = STORE_Uploaded()` LE32, `D6 = upload open`, and it
**arms `s_gapGate`**; `ARM 0x0A`; `ABORT 0x07` (closes transfer, session kept); `READ 0x06` (session-gated
on CAN, bounded `read_tick`, status-3 frames + `ack(0,0)`); unknown opcode → `ack(1, 1)`.

## D. Store (`store.c`) — what "write the data" means

`STORE_Begin(kind, idx, len, crc)` validates kind/index/length/CRC and *plans* the NAND blocks (the erase
is deferred); `STORE_Data(payload, 6)` appends 6 bytes into the 2 KB page buffer, programming a page every
2048 B; `STORE_Tick()` (one call per pass, after the frame drain) erases at most one block of the plan;
`STORE_End()` checks total length and CRC-32 and commits the directory entry. `STORE_Abort()` discards.
