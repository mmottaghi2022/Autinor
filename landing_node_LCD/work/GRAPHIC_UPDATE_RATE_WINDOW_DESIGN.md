# Graphic maintenance — selected architecture (Option B, 100 kbit/s)

Revision 4 — **Option B selected; 500 kbit/s switching removed from the architecture.** This revision
keeps the verified evidence of revisions 1-3, replaces the protocol sections with the 100 kbit/s
maintenance design, and adds the NAND implementation plan (Phase B), the backward-compatibility
analysis, the host detector specification (Phase C) and the hardware verification plan. Option A
survives only as Appendix A.

Decisions carried into this revision:

| # | decision |
|---|---|
| D1 | **All landing nodes and the dongle stay at 100 kbit/s** during graphic maintenance. |
| D2 | **No temporary 500 kbit/s switching.** Option A is a documented alternative only. |
| D3 | The controller is **physically disconnected** before maintenance; host-side presence detection is an *additional refusal guard*, never proof of isolation. |
| D4 | **NAND two-generation directory staging (Approach 1)** is the selected storage architecture. |

Status markers:

- **[VERIFIED]** — read in the source / measured on this bench; file and line references given.
- **[PROPOSED]** — new behaviour, not in the firmware today.
- **[DECIDED]** — a decision taken here, with its evidence.
- **[MODEL]** — result of the host-side model in `work/`, not of hardware.
- **[VERIFY-ON-HW]** — an assumption only physical hardware can settle (§11).
- **[OPEN]** — still needs a decision or a measurement; §12 lists every one.

Out of scope: firmware-image updating, GUI changes, dongle firmware changes, any rate other than
100 kbit/s.

**Deliverable map for this phase**

| # | deliverable | where |
|---|---|---|
| 1 | revised design document with Option B selected | §1-§4, §8-§9; Option A retained in Appendix A |
| 2 | NAND implementation plan with source locations and proposed changes | §5 (5.1-5.9) |
| 3 | backward-compatibility analysis | §6 |
| 4 | host controller-presence detector specification | §7 |
| 5 | hardware verification plan | §10, §11 |
| 6 | implementation risks and unresolved questions | §12 |


---

## 1. Verified architecture (what the design builds on)

### 1.1 One CAN cell, one rate in use

**[VERIFIED]** rate table `ican.c:844-848`, `ICAN_SetRate()` `ican.c:940-973`, `ICAN_Rate()`
`ican.c:975`. The table still contains 250/500 kbit/s entries, but **no production path selects them**:
the only automatic selection is the build define `CAN_RATE_KBPS` (`ican.c:333-359`), which exists solely
to produce the bench image. Option B never calls `ICAN_SetRate()`.

### 1.2 Boot is 100 kbit/s, always

**[VERIFIED]** `ICAN_Init()` `ican.c:245-360`: `MCR = INRQ | ABOM` with **NART off** (`ican.c:293`),
`BTR` hard-coded for 100 kbit/s (`294-297`), filter 0 accept-all (`299-310`), `FMPIE0`, NVIC priority 1.
Clock: HSE 8 MHz → PLL ×9 → 72 MHz, APB1 = 36 MHz (`main.c:34-127`). If the crystal fails the node runs
on HSI with APB1 = 4 MHz and its CAN timing is wrong by 9× — such a node cannot answer at 100 kbit/s at
all (`main.c:71-83`).

**[DECIDED]** the maintenance session is refused when the clock tree fell back (`DENIAL_CLOCK`),
because a node timing CAN from an RC oscillator must not be trusted with an upload.

### 1.3 Receive path and the diagnostics that already exist

**[VERIFIED]** one FIFO0 reader (`fifo_drain()`, contract at `ican.c:447-461`), a 31-slot software ring
(`ican_ring.h:42-66`; SPSC, `0x2A0` dropped when full, others replace the newest), drained by
`ICAN_Service()` (`ican.c:521-541`) under `ican_irq_save/restore` (`501-518`), consumed by
`PROTO_PollCan()`.

Bus-age diagnostics already exist and are the basis of the node's absence evidence:

| symbol | meaning | evidence |
|---|---|---|
| `s_canLastMs`, `s_canSeen` | when the last CAN frame arrived, and whether one ever did | `proto.c:53-58` |
| `PROTO_CanAge()` | ms since the last bus frame | `proto.h:92`, `proto.c:1950` |
| `PROTO_Quiet(ms)`, `PROTO_QuietAll(ms)` | "no serial" / "no traffic at all" for ms | `proto.h:115-118`, `proto.c:2108-2127` |
| `g_canFrames` | frame counter | `proto.c:54` |

`PROTO_CanAge()` measures **any** frame, not controller frames. Option B needs the controller-specific
age (§7.4) — one small addition, not a redesign.

### 1.4 The session gate — the single thing Option B changes

**[VERIFIED]** `proto.c:155-160`:

```c
#define CAN_PROG_KBPS 500u
static uint8_t session_net_ok(void) { return (uint8_t)(!s_srcCan || ICAN_Rate() == CAN_PROG_KBPS); }
```

A frame arriving **over the bus** may open a session only when the node is at exactly 500 kbit/s;
`proto.c:902-915` answers `ack(STS_SESSION, SES_NET)` otherwise and logs "this is not the 500k
programming bus". UART/Mini-USB is unaffected (`s_srcCan == 0`).

Session rules **[VERIFIED]**: `SESSION_MS 5000` (`proto.c:75`); `session_touch/alive/tick`
(`proto.c:162-230`) with the wrap-safe `(int16_t)(msTimer - deadline) > 0`; the generation is
persisted (`CFG_GenGet/Set`, `config.h:42-50`); TARGET/UID_LO/UID_HI/BEGIN/DATA/READ/ABORT/APPLY are
session-gated (`proto.c:659, 710, 426, 475, 745, 820`, plus the APPLY rule above `case OP_APPLY`).

### 1.5 The 16-frame application ACK — unchanged by this work

**[VERIFIED]** `OP_DATA` (`proto.c:540-606`): 6 payload bytes per frame, `want = (STORE_Uploaded()/6)
& 0xFF` (`553`), duplicate guard (`572`), one ACK per 16 frames (`596-601`); `OP_END` answers `ack(0,0)`
(`697`); `OP_APPLY` answers `ack(0,0)` (`722`). **This contract is preserved exactly**: the storage work
changes what happens *behind* `STORE_End()` and `APPLY`, never what the host sees.

### 1.6 What V3.3 transmits, and what it never transmits

**[VERIFIED]** exactly three transmit sites:

| frame | when | evidence |
|---|---|---|
| `0x40 + floor`, DLC 1 (1 up / 2 down / 3 both / 0 released) | **only when the button mask changes** | `ICAN_SendButton` `ican.c:632-656`, from `uio.c:129-133` |
| `0x2A1` ACK / NAK / IDENT / READ / PROGRESS | only in answer to `0x2A0` | `send_frame()` `proto.c:253-260` |
| `0x7E0` doctor answer | only in answer to a doctor request | `proto.c:1292`, `1919` |

There is **no periodic CAN transmission** from a landing node — the 1 Hz activity is the LED. This is
what makes Option B cheap: with the controller disconnected the pair is otherwise idle, so the upload
owns the bus. A neighbour's `0x40+floor` frame is the only interference, it is human-triggered, and at
100 kbit/s it is just another frame — no error frames, no rate conflict, at most a few hundred µs of
arbitration (Appendix A records what the same frame does to a 500 kbit/s bus).

### 1.7 Host tooling as it exists

**[VERIFIED]** `/api/canrate?kbps=N` sets the server's rate and closes the SLCAN stream
(`icangui-web.ps1:3206-3223`, close at 3219); `Open-CanLink` (`1295-1329`) sends `C\r`, `S<rate>\r`,
`O\r` with 150 ms spacing and **parses no replies**; `Set-LcdModeCan()` (`603-628`) and
`Set-LcdFloorCan()` (`630-654`) are the existing "send an APPLY on `0x2A0`, wait for `0x2A1`" pattern
with a trace watermark and a 900 ms budget. The doctor flag byte is decoded at `can-doctor.html:90,146`
(bit 3 = "not at 100 kbit/s" raises a **red alarm**) and `lcd-can-doctor.js:16,138`.

**[DECIDED]** under Option B the host stays on `S3` for the entire procedure: no `S6` is ever sent,
`/api/canrate` is only used to *assert* 100 kbit/s, and doctor bit 3 must read 0 throughout — which
doubles as a free self-check of the whole architecture (a node that switched rate would raise the very
alarm the field already understands).

### 1.8 NAND geometry and capacity

**[VERIFIED]**

| quantity | value | evidence |
|---|---|---|
| page / block | 2048 B data + 64 B spare; **64 pages = 128 KB** per block | `nand.h:4`, `NAND_WritePage` |
| directory copies | page 0 (block 0) and page 64 (block 1), 500 B used each | `store.c:22-24, 36-55` |
| object area | `DATA_FIRST_PG 128` … `DATA_LAST_PG 32768` → **510 blocks = 63.75 MiB** | `store.c:24, 34` |
| FAT volume (unrelated) | blocks 512…577 | `disk.h:53-60` |
| directory entry | 20 B, **24 max** (500 B struct) | `store.c:20, 36-55` |
| full pack | ~21 objects ≈ 5-6 MB ≈ 40-48 blocks (4 × 1.2 MB pictures worst case) | `docs/lcd-node-protocol.md:76-90`, `disk.h:39` |

Two complete generations plus a staging generation need ≈144 of 510 blocks. **The scarce resource is
the directory (24 entries), not the NAND**, which is exactly why two generations must use the two
directory slots that already exist (§5.2).

### 1.9 Why the controller must be physically disconnected

**[VERIFIED — `docs/ican-can-buses.md`]** the iCAN drives CAN-H (`H_STATUS7`, `H_CMD5`, `H_AUX5` every
100 ms per node), polls its error state, and on `ERR >> 24 == 0xFF` (TEC saturated) **re-initialises the
whole channel** (§1.5 there). A CAN transmitter adds 8 to TEC per unacknowledged attempt and reaches
bus-off after ~32 attempts — milliseconds at 100 kbit/s. Any node unable to acknowledge takes the
controller into a channel restart that drops **all sixteen** landing nodes.

Under Option B no node changes rate, so this is no longer a consequence of programming — but it remains
the reason for the disconnect: while a pack is being replaced the target is busy, and a controller-
initiated channel restart would raise a maintenance-window fault that looks like a node defect. The
disconnect is the interlock (§8); the detector (§7) is a guard against forgetting it.

---

## 2. Selected architecture: Option B (100 kbit/s maintenance)

### 2.1 What "maintenance mode" is, now that there is no rate change

Under Option B the node never leaves 100 kbit/s, so maintenance mode is **not** a bit-rate state. It is
a small, leased, RAM-only authorisation that does four things:

1. **opens the session gate** for CAN frames (`session_net_ok()`, §2.2) so the existing target/UID/upload
   flow can run on the field bus;
2. **freezes the landing application** — call outputs hold their last state, button presses are dropped
   (not queued), and no `0x40+floor` frame is transmitted while the window is open;
3. **bounds itself** — inactivity 10 s, maximum 120 s, wrap-safe `uint32_t` deadlines, and it dies with a
   reset because it is RAM-only;
4. **reports itself honestly** — doctor bit 5 (new) says "in update mode"; doctor bit 3 stays 0 because
   the rate never changes (§7.5).

Everything else keeps working: the panel renders from the **active** generation (§5 guarantees the active
generation is never touched during an upload), IDENT and the doctor answer normally, and the upload runs
the unmodified 16-frame ACK protocol (§1.5).

### 2.2 The one gate change

**[PROPOSED]** `proto.c:155-160` becomes:

```c
#define CAN_PROG_KBPS 500u

static uint8_t  s_maintOn;       /* RAM only: an authorised maintenance window is open   */
static uint16_t s_maintUid;      /* the 16-bit UID selector it was opened for           */
static uint32_t s_maintIdle;     /* wrap-safe deadline, refreshed only by valid traffic */
static uint32_t s_maintMax;      /* wrap-safe deadline, never refreshed                 */

static uint8_t session_net_ok(void)
{
    if (!s_srcCan)                    return 1;   /* PROGRAM lead / Mini-USB: unchanged   */
    if (ICAN_Rate() == CAN_PROG_KBPS)  return 1;   /* bench 500k image: unchanged (App. A) */
    return s_maintOn;                             /* Option B: only inside a window       */
}
```

Three properties are deliberate and must be kept:

- **The 500 kbit/s branch stays**, so the existing bench image (`CAN_RATE_KBPS=500`) behaves exactly as
  V3.3 does; removing it would regress a proven diagnostic path for no benefit.
- **`s_maintOn` is RAM only.** A reset returns the node to a closed gate; nothing about the window is
  persisted (`config.h` is not touched by the window itself).
- **The window is opened only by `OP_MAINT_ENTER`** — not by a session, not by a TARGET, not by a build
  option. The rule "a field node cannot be talked into accepting an upload" therefore still holds,
  except inside an explicitly authorised, time-bounded window.

### 2.3 The two window opcodes

Both are host→node on `ID_UP` (`0x2A0`, `proto.h:12`). **[VERIFIED]** the opcode space in use is
`0x01…0x0D` (`proto.h:16-30, 75`), so **`0x0E` and `0x0F` are the only free values**.

```c
#define OP_MAINT_ENTER   0x0E      /* open (or query) a maintenance window at 100 kbit/s */
#define OP_MAINT_EXIT    0x0F      /* close it                                           */
#define STS_MAINT_DENIED 4
#define STS_MAINT_READY  6         /* window open (or re-confirmed)                      */
#define STS_READY_NORMAL 7         /* not in maintenance - normal operation              */
```

**`OP_MAINT_ENTER` — `0x2A0`, DLC 8**

```
d0  0x0E
d1  flags        bit0 = the technician confirms the controller is PHYSICALLY DISCONNECTED
                 bits 1..7 reserved, must be 0
d2  lease_s      requested duration; 0 = status query only (no state change)
d3  uid0         target selector, UID byte 0
d4  uid1         target selector, UID byte 1
d5  auth         maintenance token f(uid, boot nonce); 0 = absent
d6..d7           the HOST's own measured controller-quiet, 0.1 s units, LE, 0xFFFF = unknown
```

**Answers** on `ID_DOWN` (`0x2A1`):

| status | content | meaning |
|---|---|---|
| `6` MAINT_READY | `d1` = 0 (rate mode: unchanged), `d2` = granted lease s, `d3` = the **node's** controller-quiet in 0.1 s (saturating), `d4..d7` = 32-bit UID tag | window open / re-confirmed |
| `7` READY_NORMAL | — | not in maintenance (answer to a status query, or after exit) |
| `4` MAINT_DENIED | `d1` = detail | refused, see below |

**Denial details**

| detail | meaning |
|---|---|
| 1 | not my UID |
| 2 | feature not supported (a V3.3 node answers `NAK 1` "bad opcode" instead) |
| 3 | a window is already open for a different UID |
| 4 | authorisation refused — token missing/invalid, or flags bit0 clear |
| 5 | a transfer is already open (`s_xferOn`) |
| 6 | busy: a pack promotion is in progress (§5.4) |
| 7 | clock tree fell back to HSI (§1.2) |
| 8 | config forbids maintenance (`CFG_MaintAllowed()` clear, §5.6) |
| 9 | controller traffic seen too recently (§7.4) — the node's own second opinion |

**`OP_MAINT_EXIT` — `0x2A0`, DLC 8**: `d0 = 0x0F`, `d1 = reason` (0 finished, 1 cancelled, 2 abort
transfer), `d2..d7 = 0`. Answer `STS_READY_NORMAL`. If a transfer is open, `EXIT` performs
`STORE_Abort()` first (no NAND access, §5.1), then closes.

### 2.4 Absence evidence travels in both directions

**[DECIDED]** the window opens only when **both** observations agree that no controller traffic has been
seen for ≥ 2 s: the host's (`d6-d7`, measured on the dongle, §7) and the node's (`d3` in the answer).
The node gates on its own value (detail 9) and reports it; the host additionally refuses to send `ENTER`
unless its own value qualifies. Neither is proof of disconnection (§7.1, D3) — they are two independent
implementations of the same *observation*, which is the most a node and a dongle can offer between them.

### 2.5 What does not change

The graphic transfer protocol, the object formats and the 16-frame ACK contract are untouched: PING,
TARGET, UID_LO/HI, BEGIN, DATA, END, APPLY, ABORT and READ keep their exact payloads and semantics. The
only new frames are the two window opcodes, and a V3.3 node that receives them answers `NAK 1`
(bad opcode) — a safe, visible failure in a mixed fleet (§6.5).

---

## 3. Maintenance state machine (Option B)

### 3.1 Node

| state | gate | what runs | leaves on | bound |
|---|---|---|---|---|
| `NORMAL` | closed | the whole landing application | valid `OP_MAINT_ENTER` | — |
| `MAINT_OPEN` | **open** | outputs frozen; doctor/IDENT answered; new sessions allowed | `OP_MAINT_EXIT`, inactivity, max duration, controller traffic, reset | 10 s idle / 120 s max |
| `MAINT_XFER` | open | as above **plus** an open transfer (`s_xferOn`) | `END`/`ABORT`/session loss, or any `MAINT_OPEN` trigger | session 5 s (`SESSION_MS`) |
| `PROMOTING` | open | the `APPLY` store promotion (§5.4) — a few ms, no CAN handling inside it | completion or store error | 1 s watchdog → `FAULT` |
| `CLOSING` | closed | queue `READY_NORMAL`, drop the frozen outputs back to live | one frame sent | 20 ms |
| `FAULT` | closed | record the store error, keep painting the **previous** generation | next valid `ENTER` | — |

Two transitions deserve emphasis:

- **`MAINT_OPEN` → `NORMAL` on controller traffic.** Under Option B the node still hears the bus at
  100 kbit/s, so a controller-set frame (§7.3) arriving mid-window is detected *by the node itself*:
  `STORE_Abort()`, close the gate, answer `READY_NORMAL` with reason "controller present". This is a
  capability Option A could not have (a 500 kbit/s node was deaf), and it is the strongest reason to
  prefer B.
- **`PROMOTING` is not interruptible by CAN.** The promotion is one directory erase + page write +
  read-back (`store.c:146-192`). Incoming frames wait in the ring (31 slots ≈ 3 ms of 100 kbit/s
  traffic); nothing may call `STORE_*` re-entrantly.

### 3.2 Host

| state | action | leaves on | bound |
|---|---|---|---|
| `IDLE` | — | operator starts maintenance | — |
| `CHECK_ABSENCE` | open at S3, verify with `V`/`P`, doctor `FIND`, then watch for controller frames | 3 s with none | 3 s (then refuse) |
| `ENTER` | send `OP_MAINT_ENTER`, wait for `MAINT_READY` | status 6 with matching UID tag | 1 s × 3 tries |
| `TARGETING` | `TARGET` → `UID_LO` → `UID_HI` → `SES_ACCEPT` (unchanged protocol) | session open | 5 s per step (`SESSION_MS`) |
| `TRANSFER` | `BEGIN` / `DATA`… / `END` per object (unchanged) | last object's `END` acked | window lease − 5 s |
| `ACTIVATE` | `APPLY` (promotes the staged generation, §5) | `ack(0,0)` | 2 s |
| `EXIT` | `OP_MAINT_EXIT`, wait `READY_NORMAL` | status 7 | 1 s × 3 |
| `VERIFY` | doctor `FIND` (bit3 = 0, bit5 = 0), `IDENT` object mask, optional `READ` of one object | answers match | 3 s × 3 |
| `ERROR` | report, leave the node in `NORMAL` (it returns by itself) | operator | — |

### 3.3 Convergence, in one sentence per side

**The node always returns to `NORMAL` on its own**: the window is bounded by two `uint32_t` deadlines and
dies on reset; the gate is RAM-only; no host is needed for recovery.

**The host always ends by re-probing at 100 kbit/s**: it never leaves the bus, never switches rate, and
`READY_NORMAL` + `FIND` + bit3/bit5 = 0 are all observable at the same rate it started on.

### 3.4 Deadlines

**[VERIFIED]** `msTimer` is `volatile uint32_t` (`app.h:979`). The existing session field is `uint16_t`
(`proto.c:93`) and therefore limited to 32.7 s; the window does **not** copy that — it uses two
`uint32_t` deadlines with `(int32_t)(msTimer - deadline) > 0`, valid to 24.8 days:

| timer | value | refreshed by |
|---|---|---|
| window inactivity | 10 s (`WIN_IDLE_MS`) | any frame that passes `session_net_ok()` **and** is addressed to this node (TARGET/UID/DATA/END/READ/ABORT/PROGRESS), plus a re-`ENTER` from the same UID |
| window maximum | 120 s (`WIN_MAX_MS`) | never |
| transfer session | 5 s (`SESSION_MS`, existing) | existing `session_touch()` |

Malformed frames, frames for another UID and `0x40+floor` traffic from neighbours never refresh anything.

---

## 4. Maintenance sequence and exit paths

### 4.1 Enter (operator + host)

```
 1. operator   disconnect the controller's CAN pair; note it in the job sheet   (§8, I1)
 2. host       open the dongle at S3, send "V" (dongle alive), "P" (state 0), doctor FIND
 3. host       watch the controller ID set for 3 s: none seen -> continue, else refuse  (§7.4)
 4. host     -> 0x2A0 OP_MAINT_ENTER(flags=1, lease=120, uid0, uid1, token, quiet_host)
 5. node       validate: UID, token, flags, config flag, clock, no transfer, own quiet01s >= 20
 6. node     <- 0x2A1 STS_MAINT_READY(lease=120, quiet_node, uid tag)      [gate now open]
 7. host     -> TARGET -> UID_LO -> UID_HI -> SES_ACCEPT                    [unchanged protocol]
 8. host     -> BEGIN / DATA ... / END  per object                          [unchanged protocol]
 9. host     -> APPLY            -> the store promotes the staged generation (§5.4)
10. host     -> OP_MAINT_EXIT    <- READY_NORMAL
11. host       doctor FIND: bit3 = 0, bit5 = 0; IDENT object mask as expected
12. operator   reconnect the controller, clear the job sheet
```

Nothing in steps 7-9 differs from a V3.3 bench upload: the same frames, the same acks, the same
16-frame window. The only difference is that step 6 opened the gate that `session_net_ok()` was blocking.

### 4.2 Exit paths

| # | trigger | node action | host action |
|---|---|---|---|
| 1 | `OP_MAINT_EXIT` (normal end) | `STORE_Abort()` if a transfer is open, close the gate, `READY_NORMAL` | verify, done |
| 2 | `OP_MAINT_EXIT` reason = abort | same, with `STORE_Abort()` (§5.1 — touches no NAND) | report, previous pack intact |
| 3 | **controller traffic seen** (node's own detection) | `STORE_Abort()`, close, `READY_NORMAL` reason "controller present" | abort, re-run the absence check |
| 4 | inactivity 10 s | as (1), reason "idle timeout" | re-enter if still needed |
| 5 | maximum 120 s | as (1), reason "lease expired" | re-enter (a fresh lease) |
| 6 | reset / power cut | state is RAM-only → boots in `NORMAL` with the previous or new pack, whichever the directory says (§5.3) | probe; the pack is consistent either way |
| 7 | store error during promotion | `FAULT`, gate closed, previous generation still active | report; retry the upload |

Path 3 is the Option B speciality: because the node keeps hearing at 100 kbit/s, the reappearance of the
controller is detected by the *responsible* participant, not only by the host. Under Option A the node was
deaf and the host could not see 100 kbit/s traffic on a 500 kbit/s dongle — the detection was purely
symptomatic (Appendix A §A.6).

### 4.3 Lost frames, and what each side does

| lost / event | node state | host state | convergence |
|---|---|---|---|
| `ENTER` lost | `NORMAL` | `ENTER` (retry) | retry ×3; nothing changed on the node |
| `MAINT_READY` lost | `MAINT_OPEN` | `ENTER` (retry) | the retry is **idempotent**: same UID + token returns `MAINT_READY` again with the remaining lease |
| `DENIED` lost | `NORMAL` | `ENTER` | retry gets the denial again (nothing changed) |
| `TARGET`/`UID` lost | `MAINT_OPEN`, no session | `TARGETING` | resend; `SESSION_MS` (5 s) bounds the wait |
| `DATA` batch ack lost | `MAINT_XFER` | `TRANSFER` | existing go-back-N via `want = (uploaded/6)&0xFF` (§1.5) |
| `END` ack lost | entry committed, `s_xferOn` cleared | `TRANSFER` | host resends `END`; the node answers from the committed state |
| `APPLY` ack lost | **promoted** | `ACTIVATE` | host re-queries with `ENTER` lease=0: if the window is still open it gets `MAINT_READY`; then `READY`/`IDENT` show the new generation. Re-sending `APPLY` is safe (idempotent: nothing staged → `ack(0,0)`) |
| `EXIT` lost | `MAINT_OPEN` until a timer | `EXIT` | host retries, else the 10 s/120 s timers close it; `READY_NORMAL` is visible on the next probe |
| node reset mid-window | `NORMAL` | any | host probe returns `READY_NORMAL`; the pack is the previous or the new generation per §5.3 |
| dongle reset | unchanged | link reopens at 100 kbit/s (its power-up default) | re-probe; the window is unaffected because no rate change was ever needed |
| host crash | `MAINT_OPEN` → timers | gone | node closes itself within 10 s (idle) or 120 s (max) |

Because no rate is ever changed, the whole class of "both sides waiting at different rates" that
dominated revisions 1-3 simply cannot occur.

### 4.4 What the operator must see

The maintenance state must be obvious without a laptop: while the window is open the node keeps painting
the **active** generation and additionally sets the doctor bit 5 (§7.5). The display itself is deliberately
not decorated — a "maintenance" banner painted over a live landing display would be indistinguishable
from a fault the moment the technician walks away.

---

## 5. Storage integrity — NAND implementation plan (Phase B)

### 5.1 Requirement, and what the store does today

**Requirement (D4).** *The previously active graphic pack must remain usable until the complete
replacement pack has been written and verified.* The unit of commit must therefore be the **generation**,
not the object.

**What exists [VERIFIED].** Per-object atomicity only:

- `STORE_Begin()` allocates a **block-aligned** range at the committed `nextPage` and erases exactly those
  blocks (`store.c:284-343`); a page is never rewritten without an erase.
- `STORE_End()` checks length and CRC **before** writing anything (`store.c:402-411`), then commits the
  directory with `seq+1` into the *other* slot (`dir_commit`, `store.c:146-192`: erase → write → read
  back → compare → only then flip `s_slot`).
- `STORE_Abort()` clears two flags and **touches no NAND** (`store.c:450-454`).
- The directory is rewritten at **every** `END`, so after the first object of a new pack the active pack
  is already a mixture. On log wrap the overlapping entries are **dropped and committed before the erase**
  (`store.c:323-335`) — deliberately, to avoid serving erased bytes.

**[MODEL]** `work/nand_generation_model.js` reproduces both halves: of the 27 NAND operations a
four-object pack needs, **21 leave a mixed pack** (first at cut 7, the first `END`), while all 31 cut
points of a staged pack leave the previous generation intact. Results: `work/nand_generation_model_results.txt`.

### 5.2 On-NAND encoding

The struct sizes stay **exactly** as they are (`store.c:36-55`), so the page layout, the CRC coverage and
the 500-byte footprint are unchanged:

```c
typedef struct {             /* 20 B, unchanged */
    uint8_t  used;           /* SLOT_USED 0xA5 when live            */
    uint8_t  kind;
    uint8_t  index;
    uint8_t  rsv;            /* stays 0                             */
    uint32_t startPage;
    uint32_t pages;
    uint32_t len;
    uint32_t crc;
} DirEnt;

typedef struct {             /* 500 B, unchanged size */
    uint32_t magic;          /* "RID2" = COMPLETE, "RID3" = STAGING  */
    uint32_t seq;            /* monotonic, +1 on every commit        */
    uint32_t nextPage;       /* informational: highest page+1 used   */
    uint16_t count;
    uint16_t rsv;            /* low byte = generation (0..255)       */
    DirEnt   ent[ENT_MAX];   /* 24                                   */
    uint32_t crc;
} Directory;
```

**The state lives in the magic, and only there.** Two sources of truth would be worse than one: a
directory is STAGING exactly when its magic is `RID3`, and COMPLETE exactly when it is `RID2`. `RID2` is
the value every existing node already writes, which is what makes the downgrade path work (§6.1).

`rsv` carries the generation number for diagnostics and for the wrap rule (§5.6.4); nothing reads it to
make a decision.

### 5.3 Boot selection and recovery rules

`dir_load()` (`store.c:110-143`) becomes:

```
read slot A (page 0) and slot B (page 64):
    a = parse(A)   -> valid if magic in {RID2,RID3} and CRC matches
    b = parse(B)

candidates = valid slots
complete   = candidates whose magic == RID2

if complete is non-empty:
    pick the COMPLETE slot with the highest seq              # a STAGING slot is never preferred
else if candidates is non-empty:
    pick the highest seq among them                          # first-ever pack on a blank device
else:
    start from an empty directory (seq 1, no entries)        # §5.6.5
```

Three properties this buys, in order of importance:

1. **A staged generation can never be served while a complete one exists** — the whole point.
2. **A blank device that was cut mid-first-upload still comes up** with whatever was committed, because
   there is no complete generation to prefer. Nothing is protected in that case, and nothing needs to be.
3. **A V3.3 downgrade serves the last complete generation**, because `RID3` fails its magic test (§6.1).

`s_nextSlot` (which slot to write next) is **not** derived from the winner: it is always *the other slot*
of the active one for staging, and it is tracked in RAM as `s_activeSlot`.

### 5.4 STAGING → COMPLETE → activation

| step | what is written | slot | effect on the active generation |
|---|---|---|---|
| `ENTER` accepted | nothing | — | — |
| first `BEGIN` of the window | a clone of the **active** directory, `magic = RID3`, `seq = active.seq+1`, `gen = active.gen+1` | **inactive** | none (write only) |
| every `END` | the staging directory with the new/replaced entry, `seq+1` each time | inactive | none |
| `END` verification failure | nothing (length/CRC checked before any write) | — | none |
| `APPLY` | **the same staging content with `magic = RID2`** and `seq+1` — one directory write | inactive | **the boundary**: before it the old generation is active, after it the new one |
| after `APPLY` | config: `CFG_SetMode`/`CFG_Save` (existing `APPLY_MODE` path, `proto.c:344-352`) | flash page | the *design index*, not the pack |
| next window | the old generation's slot becomes the new staging slot (its pages become reclaimable) | — | the previous pack is now history |

Because the promotion is a single page write (erase → write → read-back → compare, `store.c:146-192`),
the two possible outcomes are "old generation" and "new generation" — never a mixture.

**[DECIDED]** `APPLY` is made the promotion point *because it already is the host's "activate this pack"
step* (`docs/lcd-node-protocol.md:74`: "Nothing changes on screen until `APPLY 1 <format>`"). No new host
frame is needed; the semantics the operator already expects become the semantics the storage enforces.

### 5.5 Reference-set allocation (tier 1) and delayed reclamation (tier 2)

The allocation rule replaces the `nextPage` append pointer. It is defined purely in terms of what the
directories currently name:

```
referenced(active)  = { pages of every entry in the active COMPLETE directory }
referenced(other)   = { pages of the other slot, if it holds a valid directory }
referenced(stage)   = { pages of the staging directory, if one is being built }

tier 1  pick the first run of ceil(pages/64) whole blocks in [block 2 .. block 511]
        that contains NO page in referenced(active) ∪ referenced(stage) ∪ referenced(other)
tier 2  otherwise, allow a run whose referenced pages all belong to referenced(other) ONLY
        (i.e. the older, non-active generation) and to nothing else
        -> those pages are reclaimed, and the generation they belong to stops being usable
else    fail with NAK 9 (§5.6.3)
```

Why whole blocks: erase granularity is a block (128 KB), so a candidate run is only usable if **every**
page in its blocks is non-referenced — otherwise the erase would destroy a live object. This is the
single rule that makes the previous generation untouchable.

**Tier 2 is the delayed reclamation.** After a promotion the *old* generation is still named by the slot
that is now inactive. Its pages stay reserved until the next staging window overwrites that slot; then
they become tier-2 reclaimable. Consequences: up to three generations of pages are alive at once
(≈144 blocks of 510, §1.8), and the previous-previous pack is the first to be sacrificed when space runs
low — which is exactly the right order.

**Cost.** A scan of 510 blocks against ≤72 referenced page ranges is ~37 k page-interval comparisons,
tens of microseconds at 72 MHz — negligible next to one block erase (~2 ms). **No RAM bitmap**: the node
is at ~93 % RAM and a 4 KB bitmap is not available. First-fit over blocks is adequate because at most
~30 % of the blocks are ever in use; fragmentation is bounded by the block alignment of every allocation.

### 5.6 The awkward cases

**5.6.1 Bad blocks.** There is **no bad-block table** today; a refused erase sets `s_needWrap`
(`store.c:298-303, 378`) and the object fails. Proposal: on a refused erase, add the block to a RAM
`skip` set and retry the allocation (the model does exactly this and skips blocks 6 and 7 successfully).
A refused *page program* fails the object (`NAK 6`), which commits nothing, so the previous generation is
untouched and the host simply re-sends that object. **[OPEN]** whether to persist the skip set; today the
cost of rediscovering a bad block is one failed erase per boot.

**5.6.2 Torn directory writes.** The commit is erase → write → read-back → compare (`store.c:146-192`).
A torn write leaves a page whose CRC fails, so the slot is invalid and the other slot wins. If the torn
slot was the staging slot, nothing is lost; if it was the promotion write, the result is "still staging"
= the old generation stays active. **[VERIFY-ON-HW]** what a real part does to the *other* 63 pages of the
erased block is irrelevant (they are unused), but a partially erased/written page has only been modelled,
never measured (§5.9, §11).

**5.6.3 Capacity exhaustion.** `_allocAndErase` returns −1, `STORE_Begin` answers `NAK 9`, `STORE_Abort`
runs, the staging directory is left as it was and the previous generation remains active. **[MODEL]**
verified on a 6-block device: `err 9`, active pack still the old one.

**5.6.4 Generation and sequence wrap.** `gen` is a byte (0..255) and is *diagnostic only* — wrapping it is
harmless. `seq` is `uint32` and **is** the ordering key, so it must be compared with serial-number
arithmetic, not `<`: `newer(a,b) = (int32_t)(a - b) > 0`. Without that, a wrap after 2^32 commits (not
reachable in service, but not impossible in a test rig) would make the *older* directory win. The model's
`seq` comparison must be changed to match before implementation.

**5.6.5 Neither slot valid.** Both slots fail magic+CRC (a blank device, or two torn writes). `dir_load`
starts from an empty directory (`seq 1`), exactly as it does today (`store.c:126-137`): the node paints
its vendor fallback, serves no objects, and is recoverable by a fresh upload. Nothing can serve wrong
bytes because nothing is referenced. **[OPEN]** whether to attempt a best-effort scan of the object area
in that state; the current behaviour (start empty, require a re-upload) is the safe minimum.

**5.6.6 `STORE_Wipe`.** It clears the in-RAM directory and commits (`store.c:462-482`). Under the new
scheme it must commit a **COMPLETE** directory (RID2) with no entries — that is a deliberate "no pack"
state, and the *other* slot still holds the old generation until the next staging overwrites it. That is
the only operation that intentionally destroys the previous pack, and it is already session-gated.

### 5.7 Power loss at every NAND operation

"Previous generation" = the COMPLETE directory that was active when the upload started. Every row is the
*design* statement; the model reproduces all of them (§5.10).

| # | operation interrupted | what is on NAND afterwards | `dir_load()` picks | previous generation |
|---|---|---|---|---|
| P0 | idle | active RID2 (+ older slot) | active | usable |
| P1 | allocation scan (reads only) | unchanged | unchanged | **usable** |
| P2 | block **erase** of the staging target | target blocks partially erased; named by nothing | unchanged | **usable** |
| P3 | **page program** of object data | some staging pages written or torn; nothing names them yet | unchanged (or an older staging page) | **usable** |
| P4 | `END` length/CRC check | nothing written | unchanged | **usable** |
| P5 | staging commit: erase inactive slot | the *older* generation's directory page is gone; the active one untouched | active | **usable** |
| P6 | staging commit: write RID3 page | a torn RID3 page | active — the torn page fails CRC | **usable** |
| P7 | staging commit: read-back compare | page written, comparison unfinished | active (the code has not flipped `s_activeSlot`; a RID3 page is not preferred anyway) | **usable** |
| P8 | **promotion**: erase inactive slot | staging page gone | active | **usable** |
| P9 | promotion: write RID2 page | torn RID2 page | active (CRC fails) | **usable** |
| P10 | promotion: read-back compare | RID2 page fully written | **new** generation (already RID2, higher `seq`) | replaced — correctly |
| P11 | config write after promotion | pack promoted, `active_mode` possibly stale | new generation | replaced; re-issue `APPLY` |
| P12 | tier-2 reclamation in a later `BEGIN` | reclaimed blocks erased; the generation that named them is the *inactive* older one | unchanged | **usable** |

The guarantee rests on three facts, each checkable in code after the change: the active directory page is
**never written** during an upload; the allocator **never** selects a block containing a page named by the
active or staging directory; and the promotion is a **single page write** whose outcomes are "old" and
"new".

### 5.8 Exact source locations and proposed changes

| file / function | current lines | change |
|---|---|---|
| `store.c` defines | 19-24 | add `#define DIR_MAGIC_STAGE 0x33444952UL /* "RID3" */`; keep `DIR_MAGIC` ("RID2") as *complete* |
| `store.c` structs | 36-55 | **unchanged** (size, CRC coverage, entry layout) |
| `store.c` state | 57-59, 79-91 | add `s_activeSlot`, `s_stageSlot`, `s_staging`, `s_gen`; stop using `s_needWrap` for allocation (keep for diagnostics) |
| `STORE_Init` → `dir_load` | 110-143 | new selection rule (§5.3): prefer RID2 with the highest `seq`, serial-number compare |
| `dir_commit` | 145-192 | parameterise as `dir_commit_to(slot, magic)`; the read-back compare stays exactly as is |
| `dir_find`, `dir_put` | 194-218 | logic unchanged, but they operate on the **staging copy** while a window is open |
| `dir_overlaps`, `dir_drop_range` | 220-265 | **delete** — reference-set allocation makes an overlap impossible (this is the code path that dropped entries before erasing) |
| `STORE_Begin` | 268-346 | replace the append/wrap/overlap block with `_alloc_and_erase(pages)` (§5.5); open the staging directory on first use |
| `STORE_Data` | 348-386 | unchanged, except a refused page program marks the block and fails the object (§5.6.1) |
| `STORE_End` | 396-448 | same checks; commit to the **staging** slot with `RID3` |
| `STORE_Abort` | 450-454 | also clear `s_staging` (the RID3 page stays on NAND, harmless) |
| `STORE_Wipe` | 462-482 | commit `RID2` with no entries |
| **new** `STORE_Activate` | — | promote: rewrite the staging slot as `RID2`, `seq+1`; returns 0/6/7 |
| **new** `_alloc_and_erase`, `_referenced`, `_find_run` | — | §5.5 |
| `store.h` | 24-43 | add `int STORE_Activate(void);`, `uint8_t STORE_Staged(void);` |
| `proto.c` `PROTO_Apply` | 340-372 | `APPLY_MODE`: call `STORE_Activate()` **before** `CFG_SetMode`/`CFG_Save`; on failure `ack(1,8)` and do not change the mode |
| `proto.c` gate | 155-160 | §2.2 |
| `proto.c` new handlers | after `OP_ARM` (~390) | `OP_MAINT_ENTER`, `OP_MAINT_EXIT`, the window tick, the controller-frame hook |
| `proto.c` frame dispatch | 1297-1360 | update `s_lastCtrlMs` on a controller-set frame; abandon the window if open (§3.1) |
| `config.c` / `config.h` | record pattern at `config.h:42-50` | a **fourth** record type `CFG_MaintGet/Set` for `allow_update`, exactly as the generation record was added — neither existing format changes |

Nothing else in `store.c` moves: `STORE_ObjRead`, `STORE_ObjToLCD`, `map_load`, `STORE_MapSave`,
`store_refresh`, `STORE_PackCheck` and `STORE_PicMask` all work off `dir_find`, which is unchanged.

### 5.9 What the model does not prove — assumptions for hardware

**[VERIFY-ON-HW]** each of these is taken for granted by the design and none of them has been measured:

| # | assumption | why it matters | how to settle it |
|---|---|---|---|
| A1 | a cut during a **block erase** leaves the block fully or partially erased, and a re-erase succeeds | rows P2, P8 | power-cut rig, N cycles, full read-back each time |
| A2 | a torn **page program** is caught by CRC and the block is reusable after an erase | rows P3, P6, P9 | same rig |
| A3 | a **500-byte** write into a 2048-byte page reads back reliably at temperature/voltage extremes | the promotion page must never be wrong | chamber, or -20/+60 °C spot checks |
| A4 | an erase/program failure is **sticky** (the block stays bad) | skip-set correctness (§5.6.1) | repeated erases on a known-bad block |
| A5 | erase ≈ 2 ms, page program ≈ 0.3-0.7 ms | `PROMOTING` watchdog and ring margin (31 slots) | measure on the console timing or a scope |
| A6 | the part's internal ECC accepts main-area-only writes | inherited from today, but the promotion page is the one that must be right | long read-back run |
| A7 | the drive strength of an erase over a block that contains *no* live pages does not disturb a neighbouring block | tier-2 reclamation erases a block adjacent to live data | read back neighbours after N reclaim cycles |

### 5.10 Model results [MODEL]

`work/nand_generation_model.js` implements both stores on the same NAND rules (page 2048, block 64,
program-once, erase-per-block, directory with magic/seq/CRC, commit = erase→write→read-back→compare),
cuts power at **every** operation in turn, reboots, and classifies what the node would serve by reading
each entry back, CRC-checking it and matching it against the known bytes of pack 1 or pack 2.

Reproduce: `node work/nand_generation_model.js` → output in `work/nand_generation_model_results.txt`.

| scenario | result |
|---|---|
| BASELINE, 64 blocks, no wrap | **21 of 27 cut points leave a MIXED pack**, first at cut 7 (the first `END`) |
| BASELINE, 8 blocks (log wrap) | same 21/27 |
| BASELINE, torn page programs | same 21/27 |
| STAGED, 64 blocks | **all 31 cut points leave the previous pack intact** |
| STAGED, torn page programs | all 31 → previous pack |
| STAGED, 8 blocks (cannot hold two packs) | all cuts → previous pack; the second pack is refused (`NAK 9`) |
| STAGED, completed + activated | → new pack (proves the promotion works) |
| STAGED, bad blocks 6 and 7 | skipped, upload completes |
| STAGED, capacity exhausted | `err 9`, previous pack active |
| STAGED, staged but not activated | previous pack active |
| STAGED, 10 blocks: two generations | fits, new pack active |
| STAGED, 10 blocks: third generation | succeeds via tier-2 reclamation, all CRCs verify |
| verdict | `all checks passed` |

**Model limits (so the result is not over-read):** the model implements `seq` comparison as plain `<`
(§5.6.4 requires serial-number arithmetic — a to-do before implementation); it uses a 4-object pack, not
the ~21 of a real one; it does not model ECC, timing, `disk.c` or the config page; and it models a torn
write as "first half written", which is one of several possible failure shapes (A1/A2).

---

## 6. Backward compatibility

### 6.1 On-NAND: old firmware reading a new device

The complete-generation magic stays `RID2` — the exact value every existing node writes. The staging
magic `RID3` is *new*, and a V2.56/V3.3 `dir_load()` (`store.c:118-121`) requires
`magic == DIR_MAGIC`, so a `RID3` slot is **rejected as invalid** and the node falls back to the other
slot, which is the last complete generation. Consequences:

| scenario | V3.3 firmware | new firmware |
|---|---|---|
| both slots written by V3.3 (a factory pack) | reads the higher `seq` (today's rule) | both are `RID2` → both complete → picks the higher `seq` — **identical behaviour** |
| new firmware uploaded and activated, then downgraded | — | the active slot is `RID2`; V3.3 reads it and serves the new pack ✔ |
| new firmware **mid-upload** (staging `RID3` present), then downgraded | serves the last **complete** generation (the `RID3` slot fails its magic test) ✔ | — |
| new firmware promoted, then a further staging left behind, then downgraded | serves the promoted `RID2` generation | — |

So a downgrade never loses the pack and never serves a half-written one. The one thing an old firmware
does not know is the *generation number* — it does not need it, because it only ever sees complete
directories.

### 6.2 Config page

The settings live in a flash page used as a log of records, each with its own valid marker
(`config.h:2-6`); the generation was added exactly this way as a "third record type" without touching the
first two formats (`config.h:42-50`). `allow_update` is added the same way, as a **fourth** record type.
Nothing in the existing records changes, so a downgrade ignores the new record and keeps its defaults.

### 6.3 Host protocol

Unchanged for the whole transfer: PING, TARGET, UID_LO/HI, BEGIN, DATA, END, APPLY, ABORT, READ keep
their payloads, their acks and the 16-frame window (§1.5). Two *new* opcodes appear (`0x0E`, `0x0F`), and
a V3.3 node answers them with `NAK 1` (bad opcode) — a visible, harmless failure, not a corruption.

`APPLY_MODE` gains a side effect (the promotion), which is the only change in behaviour of an existing
frame, and it is exactly the behaviour the protocol always described: "the new pack becomes active when
the host says so".

### 6.4 Factory-installed packs and existing objects

- Object **formats** are untouched: `FNT1`, `LYT1`, `MAP1`, `SET1`, `ARR1`, `BGD1` are read exactly as
  before (`store.h:16-22`, `docs/lcd-node-protocol.md:76-90`).
- Object **indexing** (`BEGIN` byte 4, `docs/lcd-node-protocol.md:87-90`) is untouched.
- A pack installed at the factory is a `RID2` directory with entries pointing at pages in the append-log
  area. The new allocator treats those pages as referenced and will not touch them until tier 2 needs
  them — so a factory pack keeps working, and the first maintenance window stages a new generation
  beside it.
- `nextPage` from an old directory is ignored by allocation but rewritten on the next commit; an old
  firmware reading it after a downgrade sees a plausible value, which is all it uses it for.

### 6.5 Mixed fleet (some nodes updated, some not)

| host action | updated node | V3.3 node |
|---|---|---|
| `OP_MAINT_ENTER` | `MAINT_READY` or `DENIED` | `NAK 1` → the host reports "this node does not support maintenance mode" |
| `TARGET`/upload at 100 kbit/s with no window | `DENIED` (gate closed) | `ack(STS_SESSION, SES_NET)` — the existing refusal |
| doctor `FIND` | answers, bit 5 = 0/1 | answers, bit 5 = 0 |

Nothing in the plan requires the whole network to be updated before the first node is usable — the
opposite of the constraint that killed Option A (§7.6/A.2). A V3.3 node keeps behaving exactly as it does
today.

### 6.6 What the plan does *not* preserve

The `nextPage` append-log behaviour disappears: pages are no longer allocated in a monotonic sweep, so a
node's object layout changes shape after the first window. That is a deliberate, internal change with no
protocol or format consequence, but it does mean **a downgrade after a maintenance window returns to a
layout the old firmware cannot extend** — it will allocate from its stale `nextPage` and may collide with
the new generation's pages. **[OPEN]** mitigation: on downgrade, do `STORE_Wipe` + re-upload the pack, or
carry a "layout version" bit so the old firmware refuses to write (it cannot know without a change).

---

## 7. Host controller-presence detector (Phase C)

### 7.1 The premise, checked

The brief for revision 3 said "the dongle already has a mechanism to detect the controller's
presence/absence". **It does not.** Searched, case-insensitively, for `controller`, `presence`,
`heartbeat`, `0x010`, `ctrl`:

| location | result |
|---|---|
| `firmware/can_dongle/main/*.{c,h}` | no match (only comments about the ESP32's USB controller) |
| `firmware/can_dongle_v2/main/*.{c,h}` | no match |
| `Lcd_node_gui/*.html` | no match for `controller` |
| `tools/*.js`, `tools/*.ps1` | only protocol decoders (`tools/can/ican-can.js`) and bench scripts that *inject* `0x010` |

What the dongle gives is the raw observation: every received frame is emitted verbatim as SLCAN text
(`emit_frame()`, `slcan.c:189-206`), plus `P` (state/TEC/REC/arb_lost/bus_err/tx_failed/rx_missed/
rx_overrun), `F` (overrun/bus-error flags) and `D` (output-queue counters). **Any detector must be built on
those, in the host.** No dongle change is proposed (§7.8).

### 7.2 The identifier sets — what is documented, what is only observed

**[VERIFIED]** `docs/lcd-node-protocol.md:14-27` documents exactly four controller→node identifiers and one
node→controller range:

| ID | direction | meaning | source |
|---|---|---|---|
| `0x010` | controller→node | floor + arrows | table row 1 |
| `0x02C`, `0x02D` | controller→node | call-LED bitmaps | table rows 2-3 |
| `0x2A2` | controller→node | assigned-stops bitmask | table row 6 |
| `0x040 + n` | node→controller | landing call button | table row 4 |

The same document lists what was **measured** on a live bus (`:25`):
`0x010 0x01D 0x01F 0x020 0x021 0x023 0x024 0x02C 0x02D 0x031-0x037 0x03D 0x0B0 0x0E0`. Those extra IDs are
*observed*, not *documented*; project tooling attributes some of them to the controller
(`tools/out/ican-page.js` shows `status010`, `0x01F`, `0x023`, `0x01D` on an iCan monitor page), but that
attribution is not in the protocol document and is **not** relied on as proof.

**A critical detail that changes the design:** `0x010` is sent **only when the landing state changes**
(`proto.c:1356-1357`: "the controller only sends this frame when the state CHANGES"), and `0x02C/0x02D`
follow the same pattern. **There is no verified periodic controller frame.** So "no `0x010` for N
seconds" is *not* evidence of an absent controller — a connected but idle controller looks identical.

**[DECIDED]** the detector therefore refuses on *anything it cannot attribute*, rather than looking for a
particular controller frame:

| class | IDs | interpretation | host action |
|---|---|---|---|
| our own traffic | `0x2A0`, `0x2A1`, `0x7E0` | the tool and the target node | ignore |
| documented neighbour button | `0x040`..`0x07F` | someone pressed a call at another node | **restart** the absence window (not a failure) |
| documented controller | `0x010`, `0x02C`, `0x02D`, `0x2A2` | **controller is transmitting** | **refuse**, name the ID |
| observed, unattributed | `0x01D`, `0x01F`, `0x020`, `0x021`, `0x023`, `0x024`, `0x031`..`0x037`, `0x03D`, `0x0B0`, `0x0E0` | unknown origin | **refuse**, name the ID |
| anything else | — | unknown | **refuse**, name the ID |

The rule is deliberately conservative in one direction only: it can refuse a safe maintenance job (a
neighbour's button press restarts the window; an unknown ID stops it), and it can never accept an unsafe
one *that is transmitting*. It does not, and cannot, detect a connected-but-silent controller.

### 7.3 Node-side diagnostic fields available

**[VERIFIED]**

| field | content | where | free for the detector? |
|---|---|---|---|
| doctor `r[4]` bit 3 | "not at 100 kbit/s" — already raises a red alarm in the GUI | `proto.c:1285-1288`, `can-doctor.html:146` | **used** — stays 0 under Option B, and is a free self-check |
| doctor `r[4]` bit 5 | (free) | same byte | **new**: "in maintenance mode" |
| doctor `r[4]` bits 6-7 | (free) | same byte | **new**: maintenance reason / last store result |
| doctor `r[6]`, `r[7]` | TEC, REC | `proto.c:1290-1291` | already reported |
| IDENT `r[6]`, `r[7]` | **0** today | `proto.c:416-417` | **new**: node's controller-quiet in 0.1 s (two bytes, LE) |
| `PROTO_CanAge()` | ms since any bus frame | `proto.c:1950` | not specific enough (see below) |

`PROTO_CanAge()` counts **every** frame, including our own, so it cannot answer "no controller traffic".
The node needs one new static — `s_lastForeignMs`, updated in `PROTO_OnFrame` for any ID that is **not**
`0x2A0/0x2A1/0x7E0` — and a saturating derived value `quiet01s = min((msTimer - s_lastForeignMs)/100, 255)`.
That is the number the node reports in `MAINT_READY d3` and in IDENT `r[6..7]`, and the number its own
denial detail 9 uses.

### 7.4 The detector algorithm (host)

```
state WATCH:
    t_quiet_start = now
    loop:
        r = next SLCAN frame (100 ms poll, non-blocking)
        if r is absent:  continue
        class = classify(r.id)                     # the table in §7.2
        if class == OURS:      continue
        if class == BUTTON:    t_quiet_start = now; continue        # harmless, restart
        if class == CONTROLLER or class == UNKNOWN:
            REFUSE("id 0x.. seen 0.4 s ago; the controller is not disconnected")
    if now - t_quiet_start >= T_ABS: return ABSENT
```

| parameter | value | rationale |
|---|---|---|
| `T_ABS` | **3 s** | covers the slowest *documented* controller signal (a state change) with margin; short enough that a technician will wait |
| socket read timeout | 100 ms | keeps the UI responsive |
| `P` sample | at start and after the watch | TWAI state 0, TEC/REC 0 — a dongle in error state cannot be trusted |
| doctor `FIND` | at start | proves the target answers **before** anything is claimed (and that its bit 3 is 0) |
| node second opinion | `MAINT_READY d3` ≥ 20 (2 s) | an independent receiver; if it disagrees with the host the host aborts |

**Refusal message (exact shape, so it can be tested):**

```
maintenance refused at HH:MM:SS
  reason: controller-originated frame 0x010 seen 0.4 s ago
  last 5 foreign frames: 0x010@0.4s 0x010@1.2s 0x02C@1.3s 0x01F@2.0s 0x01F@2.6s
  the controller must be PHYSICALLY DISCONNECTED before graphic maintenance (procedure I1);
  this check only detects a controller that is transmitting - it cannot prove isolation.
```

The last line is not decoration: it is the sentence that stops the tool from being mistaken for a safety
device (D3).

### 7.5 What the detector proves, and what it does not

| statement | true? |
|---|---|
| "no controller-attributable frame arrived in the last 3 s" | what the detector actually establishes |
| "the controller is not transmitting" | probable, but only for the window measured — it may start one second later |
| "the controller is physically disconnected" | **not established.** A connected controller is silent between state changes; a controller whose channel was disabled in software is silent too |
| "the pair is electrically isolated" | **not established**, and not establishable from the bus at all |

Therefore the detector's status is exactly what D3 says: an **additional refusal guard**. The
mandatory procedure is the physical disconnection, recorded in the job sheet (§8, I1).

### 7.6 Recovery when absence is not established, or is lost

| situation | detection | action |
|---|---|---|
| controller traffic during `WATCH` | a `CONTROLLER`/`UNKNOWN` class frame | refuse; show the ID and its age; **no override in the GUI** |
| technician insists it is disconnected but frames appear | contradiction | stop and escalate: either the disconnect was not done, or another device transmits in that ID space |
| node's `d3` disagrees with the host (< 2 s) | `MAINT_READY` still returned, `d3` low | treat as absent-refused: close immediately with `OP_MAINT_EXIT` and report |
| a neighbour presses a call during `WATCH` | `BUTTON` class | restart the window; after 3 restarts in 30 s, ask the operator to retry (a busy landing) |
| controller traffic **during** the window | the node detects it first (§3.1) and closes with reason "controller present" | host sees `READY_NORMAL` on the next probe; re-run `WATCH` before any retry |
| dongle in error state (`P` ≠ state 0, TEC > 0) | `P` sample | refuse: a dongle that cannot hear cannot vouch for anything |
| node unreachable | `FIND` timeout | refuse; nothing about the controller is knowable without the target |

### 7.7 Where the detector lives, and where it must not

**[DECIDED]** the detector lives **in the host** (`tools/icangui-web.ps1` + a small reusable module), not
in the dongle:

- the host already receives every frame as text and already has the trace watermark machinery
  (`Set-LcdModeCan`, `icangui-web.ps1:603-628`);
- the dongle would need a new SLCAN command and a notion of "which IDs matter", duplicating a policy that
  belongs to the tool, and it would be a firmware change (out of scope);
- the node cannot be the authority either: it only sees what the bus carries, and it must not be able to
  authorise itself.

### 7.8 What would make the detector genuinely useful

**[OPEN]** the tool could ask the *controller* for proof, e.g. a visible state change (send a floor change
from VisuPC and watch for `0x010`). That turns "silent for 3 s" into "silent for 3 s **and** did not react
to a stimulus" — much stronger. It needs no protocol change (the controller's own service interface does
the work) and it belongs in the site procedure, not the firmware. Recommended as a future addition to the
detector's checklist.

---

## 8. Safety and recovery

### 8.1 Interlocks (as they stand under Option B)

| # | interlock | who | status |
|---|---|---|---|
| **I1** | **Physically disconnect the controller's CAN pair**; all landing nodes stay connected | technician, at the cabinet | **mandatory — the interlock** |
| **I2** | Host-side controller-presence detector (§7) | host | **mandatory refusal guard**, not proof |
| **I3** | Maintenance token in `OP_MAINT_ENTER d5`, issued by the tool only after the operator confirms I1 | tool + operator | recommended |
| **I4** | Neighbour nodes silenced | — | **no longer required** (no rate change; 100 kbit/s neighbours are harmless, §1.6) |
| **I5** | Controller-side maintenance mode | iCAN firmware | not available, and no longer needed |

The reason I4 disappeared is worth stating plainly: it existed only because a 500 kbit/s target and a
100 kbit/s neighbour corrupt each other (Appendix A.2). At one rate, a neighbour is just another node.

### 8.2 Behaviour while the window is open

| aspect | behaviour |
|---|---|
| call outputs | hold their last commanded state; no new drive |
| button presses | scanned, **dropped**, not queued, not transmitted |
| `0x40 + floor` frames | not transmitted while the window is open |
| panel | keeps rendering the **active** generation — which the storage design never touches (§5.7) |
| controller-derived state | frozen at the last value; the node is not re-learning from anything |
| doctor / IDENT | answered normally; bit 5 = 1, bit 3 = 0 |
| PING / TARGET / UID / BEGIN / DATA / END / APPLY / ABORT / READ | served, as inside any session |
| `STORE_Wipe` | still session-gated and still destructive by design (§5.6.6) |

### 8.3 Reset and power interruption

- The window is **RAM only**: a reset returns the node to `NORMAL` with the gate closed. Nothing to clean
  up, nothing to expire.
- The pack is whatever the directories say: the previous generation (if the promotion had not completed)
  or the new one — never a mixture (§5.7).
- The node is discoverable immediately: `IDENT` and the doctor answer at boot rate, as today.

### 8.4 Operator checklist (to be printed on the job sheet)

1. Put the lift in the state the site procedure requires for landing-node work.
2. **Disconnect the controller's CAN pair.** Record the time and the connector.
3. Connect the dongle to the node pair.
4. Start the tool; it must report **"controller absent (3 s)"**. If it refuses, the disconnect was not
   done, or something else transmits — stop and check.
5. Run the upload. The tool must show the maintenance window open (doctor bit 5) and bit 3 = 0.
6. After `APPLY` + `EXIT`, confirm "READY_NORMAL", bit 5 = 0, bit 3 = 0.
7. **Reconnect the controller.**
8. Confirm the landing behaves normally (floor display follows the car, call lamps respond).

Steps 2 and 7 are the interlock. Everything else is a check.

### 8.5 Doctor reporting

**[DECIDED]** bit 3 keeps its meaning ("this image was built for a rate other than 100 kbit/s") and must
read **0** in a proper Option B image — it is the standing proof that no node switched rate. Bit 5 is new:
"maintenance window open". Bits 6-7 carry the maintenance reason / last store result so a field failure can
be told from a successful job after the fact.

`can-doctor.html:146` currently treats `flags & 8` as a **red alarm**. Under Option B that alarm should
never fire during a correct maintenance job, which is precisely why bit 3 was left alone and a new bit was
allocated instead of repurposing it.

---

## 9. The transfer contract, restated as unchanged

Nothing in §2-§8 alters what the host and the node exchange during a transfer
(`docs/lcd-node-protocol.md`, §1.5 here):

- `BEGIN` opens one object; a second `BEGIN` restarts it.
- `DATA` carries 6 payload bytes and a wrapping 8-bit sequence; the node acks with the **next sequence it
  wants** (`want = (STORE_Uploaded()/6) & 0xFF`, `proto.c:553`), so a lost frame is recovered by resending
  from that number.
- One application ACK per 16 frames (`proto.c:596-601`); duplicates are detected (`proto.c:572`).
- `END` verifies length and CRC before anything is committed; `NAK 5` on mismatch, `NAK 6` on write
  failure, `NAK 7` when no transfer is open, `NAK 8` when the directory is full, `NAK 9` when the
  allocator cannot place the object.
- `APPLY` is the activation point — and now it is *also* the storage boundary (§5.4).
- `ABORT` discards; it never touches NAND.

**The only observable difference for the host is that `APPLY` can now answer `NAK 8`** (promotion failed)
instead of always `ack(0,0)`. The host must treat that as "pack not activated, previous one still live" —
which is a truthful statement, and it is the case the current protocol has no way to express at all.

---

## 10. Test matrix

`S` = static/desk check · `M` = model · `H` = hardware. Every `H` test is repeated with the controller
**disconnected** unless the row says otherwise.

| # | test | expected | type |
|---|---|---|---|
| 1 | boot at 100 kbit/s, doctor FIND | answers, `ICAN_Rate()==100`, bit 3 = 0 | S+H |
| 2 | no 500 kbit/s path in the image | `ICAN_SetRate()` never called except `ICAN_Init`'s build-define branch; `CAN_RATE_KBPS` absent | S |
| 3 | `ENTER` with no token | `DENIED(4)` | H |
| 4 | `ENTER` with the controller connected | detector refuses **before** sending; nothing changes on the node | H |
| 5 | `ENTER` while the node has seen foreign traffic < 2 s ago | `DENIED(9)` | H |
| 6 | `ENTER` valid | `MAINT_READY`, lease granted, bit 5 = 1, bit 3 = 0 | H |
| 7 | upload **without** a window | TARGET refused with `SES_NET` (as today) | H |
| 8 | upload inside the window, 100 kbit/s | 16-frame ACKs, `END` commits each object | H |
| 9 | `APPLY` | promotion; after reboot the new generation is active; "no change on screen until APPLY" still true | H |
| 10 | `EXIT` | `READY_NORMAL`; bit 5 = 0; gate closed (a TARGET is refused again) | H |
| 11 | inactivity 10 s | window closes by itself, `READY_NORMAL` | H |
| 12 | maximum 120 s | window closes regardless of traffic | H |
| 13 | controller reappears mid-upload | node aborts the transfer, closes, `READY_NORMAL` reason "controller present"; previous pack intact | H |
| 14 | reset mid-window | boots `NORMAL`, pack = previous or new per §5.7 | H |
| 15 | host crash mid-upload | window closes on a timer; pack unchanged | H |
| 16 | dongle reset mid-upload | link reopens at 100 kbit/s; window still open until a timer; re-probe works | H |
| 17 | power cut during `DATA`, 5 runs | every reboot serves the **previous** complete pack; object re-sent | H |
| 18 | power cut during `APPLY`, 10 runs | every reboot serves old **or** new, never mixed | H |
| 19 | staged but not activated, then power cut | previous pack active | H |
| 20 | bad block encountered during `BEGIN` | block skipped, object completes, pack promotes | H |
| 21 | capacity exhaustion | `NAK 9`, previous pack active | H |
| 22 | downgrade to V3.3 after a maintenance job | V3.3 serves the promoted `RID2` generation; `RID3` slot ignored | H |
| 23 | V3.3 node receives `0x0E` | answers `NAK 1` (bad opcode); tool reports "not supported" | H |
| 24 | neighbour presses a call mid-window | `0x40+floor` is seen and ignored; upload unaffected; detector restarts its watch only | H |
| 25 | unknown ID on the bus during `WATCH` | detector refuses and names the ID | H |
| 26 | detect-then-silence: controller connected but idle (no state change) | detector **cannot** tell — documented limitation, verified as such | H |
| 27 | all storage power-cut rows P1-P12 | table §5.7 reproduced on hardware | H |
| 28 | model regression after implementation | model re-run against the new allocator's constants | M |

**Pass criteria for the storage work:** tests 17-21 and 27 must show *zero* mixed-pack outcomes over ≥ 20
power cuts each. A single mixture is a fail.

---

## 11. Hardware verification plan

### 11.1 Rig

| item | purpose |
|---|---|
| one landing node on the bench (V3.3 image with the new firmware), PROGRAM lead on COM5 for the console | target |
| the WiFi SLCAN dongle on the same pair | host link |
| a switchable 5 V/3.3 V supply or a MOSFET cut-off on the node's power rail, driven by the PC | power-cut rig |
| a second node (optional) | neighbour-traffic and mixed-fleet tests |
| the controller **disconnected** for all tests except 4, 13, 26 | interlock |
| no CAN analyser is required; the dongle trace + the node console are the instruments | — |

### 11.2 Sequence for the storage rows (P1-P12)

1. Install pack A, activate, record `STORE_DbgPrint()` and the object CRCs via `READ`.
2. Start a pack B upload from the tool, with the power-cut rig armed at a chosen operation count.
3. Cut power; restore; boot; read `STORE_DbgPrint()`; `READ` every object and compare CRCs against pack A.
4. Classify: `OLD` (all CRCs match A), `NEW` (all match B), `MIXED` (both), `CORRUPT`.
5. Repeat for cut points swept across the whole upload (the model's sweep, done in hardware at a coarse
   sweep: ~30 cut points).

### 11.3 What must be measured before shipping (the A-list of §5.9)

| item | measurement | pass |
|---|---|---|
| A1 erase cut | 50 cuts during block erase, then re-erase and full read-back | block usable, no data loss outside it |
| A2 program cut | 50 cuts during page program | CRC detects; block re-erasable |
| A3 500-byte page write | 10 000 promotion cycles with read-back | zero mismatches |
| A4 sticky bad block | force a failure, retry 20 times | consistent fail (skip set works) |
| A5 timings | measure erase and program | watchdog values justified |
| A6 ECC | long read-back run | zero uncorrectable |
| A7 neighbour disturb | 100 tier-2 reclaim cycles, read the adjacent block each time | unchanged |

### 11.4 Detector verification

- With the controller disconnected and all nodes idle: `WATCH` must reach ABSENT in 3 s, reproducibly, 20
  times.
- With the controller connected: press a call / change the floor in VisuPC to force `0x010`; the detector
  must refuse and name `0x010`.
- With the controller connected but idle for 10 minutes: the detector must **accept** — and the run log
  must carry the limitation notice. This test exists to prove the documentation is honest, not to prove
  the detector is a safety device.

### 11.5 What "done" looks like for this phase

Implementation is ready to start when: §11.2 has been executed at least once on the current V3.3 image to
establish the *baseline* behaviour (it should show mixtures, matching the model), and the A-list has been
measured at least once. **Neither is done yet** — this revision is design and planning only.

---

## 12. Implementation risks and unresolved questions

### 12.1 Risks

| # | risk | severity | mitigation |
|---|---|---|---|
| R1 | `store.c` is the module between an upload and a working display; a mistake bricks the pack | **high** | the model (§5.10) exercises the algorithm; §9 tests 17-21 gate the merge; the previous generation is the fallback by construction |
| R2 | the new allocator breaks `STORE_Data`'s page arithmetic (`s_upStart + s_upWritten/PAGE`) | medium | `STORE_Data` is unchanged by design; the only thing that moves is how `s_upStart` was chosen |
| R3 | `APPLY` can now answer `NAK 8`, which no host expects | medium | document it in §9; hosts must treat it as "not activated"; a V2/V3 host that ignores the NAK still sees the old pack |
| R4 | the gate now opens on CAN at 100 kbit/s — a wider surface than before | medium | token + config flag + UID + 120 s lease + RAM-only; a closed gate is the default after every reset |
| R5 | the maintenance token has no good entropy source (the node has UID + uptime) | medium | token = `f(uid, bootNonce)` where `bootNonce` is derived from `msTimer` at first CAN frame — weak against a determined attacker, adequate against a mistake. It is not the interlock |
| R6 | a host that reads doctor bits may mis-render bit 5 | low | `can-doctor.html` `FLAG()` ignores unknown bits; only bit 3 raises the alarm |
| R7 | `PROMOTING` blocks CAN for ~3 ms | low | the ring holds 31 frames (≈3 ms of 100 kbit/s); no frame is lost at the rates in use |
| R8 | downgrade after a maintenance job leaves V3.3's `nextPage` stale (§6.6) | medium | documented; recovery is `STORE_Wipe` + re-upload |
| R9 | detector false negative on an idle-but-connected controller | **high, inherent** | stated in the tool, in §7.5 and in the job sheet; I1 remains the interlock |
| R10 | the model's `seq` comparison is `<`, not serial-number arithmetic | low | fixed before implementation (§5.6.4) and re-run (§10 test 28) |

### 12.2 Unresolved questions

| # | question | who can answer it |
|---|---|---|
| U1 | Which connector on the controller cabinet carries the pair, and is there a lock-off point? | site visit / schematic |
| U2 | Is a stronger maintenance token wanted (a per-node secret in the config page)? | project owner |
| U3 | Persist the bad-block skip set, or rediscover per boot? (§5.6.1) | bench measurement of A4 |
| U4 | On "neither slot valid", attempt a recovery scan or require a re-upload? (§5.6.5) | project owner |
| U5 | Should `STORE_Wipe` be refused *inside* a maintenance window? It currently is session-gated and allowed | project owner |
| U6 | Does any existing host read IDENT `r[6]`/`r[7]` (about to carry the quiet time)? | `tools/` + GUI audit before implementation |
| U7 | Is a "layout version" marker wanted for downgrade safety (§6.6)? | project owner |
| U8 | The A-list measurements of §11.3 | bench |

---

## 13. Files inspected

Read-only for this revision; nothing was modified.

| file | what was taken |
|---|---|
| `firmware_2/app/store.c` | directory layout 4-10/22-24, `dir_load` 110-143, `dir_commit` 146-192, `dir_find/put` 194-218, `dir_overlaps/dir_drop_range` 220-265, `STORE_Begin` 268-346, `STORE_Data` 348-386, `STORE_End` 396-448, `STORE_Abort` 450-454, `STORE_Wipe` 462-482, `store_refresh` 620-624 |
| `firmware_2/app/store.h` | power-cut contract 7-9, upload API 24-43, object kinds 16-22 |
| `firmware_2/app/nand.h`, `nand.c` | page 2048+64, block 64 pages, main-area-only `NAND_WritePage`, `NAND_IsErased` |
| `firmware_2/app/disk.h` | `DATA_LAST_PG` boundary, `DISK_FIRST_BLOCK 512`, volume layout, 1.2 MB picture |
| `firmware_2/app/proto.c` | gate 155-160, session 162-230, `OP_PING` 397-420, `PROTO_Apply` 340-372, ACK window 553/572/596-601, END/APPLY acks 697/722, doctor 1276-1292, controller frame 1307-1360, `PROTO_CanAge` 1950, `PROTO_Quiet` 2108-2127 |
| `firmware_2/app/proto.h` | opcode space 16-30/75, IDs 12-14/61, `PROTO_CanAge` 92, `PROTO_Quiet` 115-118 |
| `firmware_2/app/config.h` / `config.c` | settings log 2-6, generation record 42-50, `CFG_Mode`/`CFG_SetMode` 24-25 |
| `firmware_2/app/ican.c` | rate table 844-848, `ICAN_SetRate` 940-973, `ICAN_Rate` 975, `ICAN_Init` 245-360, `ICAN_Send` 606-630, `ICAN_SendButton` 632-656, ring/IRQ 447-541 |
| `firmware_2/app/ican_ring.c/.h` | queue policy, `ICAN_RING_QLEN`, `lost` |
| `firmware_2/app/main.c` | clock tree 34-127 |
| `firmware_2/app/uio.c` | button → `ICAN_SendButton` on mask change 108-134 |
| `firmware_2/app/app.h` | `msTimer` is `uint32_t` (979) |
| `firmware/can_dongle/main/slcan.c`, `dongle_config.h` | SLCAN `S<n>` 519-529, driver restart 153-187, normal mode 165-171, `P`/`F` diagnostics, 100 kbit/s default 38-40, `emit_frame` 189-206 |
| both dongle trees | searched for controller-presence logic — none (§7.1) |
| `tools/icangui-web.ps1` | `Open-CanLink` 1295-1329, `Set-LcdModeCan/FloorCan` 603-654, `/api/canrate` 3206-3223 |
| `tools/lcd-can-doctor.js`, `Lcd_node_gui/can-doctor.html` | doctor flag consumers (16, 90, 138-146) |
| `docs/lcd-node-protocol.md` | ID table 14-27, object list 76-90, transfer rules 64-74, measured IDs 25 |
| `docs/ican-can-buses.md` | controller hardware, error handling §1.5, node absence §4.4, scheduling §4.5 |

---

## Appendix A — Option A: the 500 kbit/s maintenance window (documented, **not selected**)

Retained because the analysis is sound and the measurements that could revive it are cheap. **Nothing in
this appendix is part of the selected architecture.**

### A.1 What it was

The controller present, all nodes at 100 kbit/s, and the target alone switching to 500 kbit/s for the
duration of a pack transfer, then returning. Its whole purpose was throughput: the existing gate
(`session_net_ok()`, §1.4) only opens on a 500 kbit/s node, so "program at 500" and "be allowed to program
at all" were the same feature.

### A.2 Why it was not selected

1. **A 500 kbit/s node and a 100 kbit/s node cannot share one pair.** A CAN controller that hears frames it
   cannot decode does not ignore them — it transmits error flags, which destroy the frames. At 100 kbit/s an
   error flag is ~60 µs of dominant inside 2 µs bits, so every 500 kbit/s frame is corrupted and every
   participant's TEC climbs to bus-off within ~32 attempts. **Verified from the bxCAN behaviour and the
   controller's recovery logic (`docs/ican-can-buses.md` §1.5); not measured on this bench.**
2. **Silencing the neighbours (`SILM`) fixes that but cannot be deployed.** Every node in the network would
   need the new firmware before the first window could be used, because one un-updated 100 kbit/s node
   destroys every 500 kbit/s frame. That is a fleet-wide precondition for a feature that Option B provides
   for nothing.
3. **The node went deaf.** At 500 kbit/s the node cannot see the controller, so it cannot notice the
   controller coming back; only the host could, and only symptomatically (A.6).
4. **The controller must still be disconnected** — so the traffic that motivated 500 kbit/s in the first place
   is already gone.

### A.3 Condensed state machine (as designed in revision 3)

Opcode names in this appendix are the revision-3 ones (`OP_ENTER_UPDATE`/`OP_EXIT_UPDATE`); revision 4
renamed them `OP_MAINT_ENTER`/`OP_MAINT_EXIT` and dropped the rate field from the payload (§2.3). The
numbered state names below exist only if Option A is ever revived.

| node state | rate | exit trigger |
|---|---|---|
| `NORMAL_100K` | 100 | valid `ENTER_UPDATE` |
| `ENTER_ACK_PENDING` | 100 | TX-idle observed (≤20 ms), else deny |
| `SWITCHING_TO_500K` | 100→500 | `ICAN_SetRate(500)` confirmed |
| `UPDATE_500K` | 500 | END/APPLY, EXIT, ABORT, 10 s idle, 120 s max |
| `EXIT_ACK_PENDING` | 500 | TX-idle observed (≤20 ms), else switch anyway |
| `SWITCHING_TO_100K` | 500→100 | `ICAN_SetRate(100)` confirmed |
| `NORMAL_RECOVERY` | 100 | `READY_NORMAL` ×3, then normal app |
| `UPDATE_ERROR` | 100 | next `ENTER_UPDATE` |

### A.4 What Option A needed that Option B does not

- **Transmit-completion tracking.** `ICAN_Send()` is `void` and `ican_tx()` reports no mailbox, so a rate
  change could not prove its own answer had left the wire. The design specified
  `ICAN_SendTracked(id, d, &mb)`, `ICAN_TxDone(mb, ms, &why)`, `ICAN_TxIdle()`; `RQCPn` as the only
  completion gate; `TXOKn/ALSTn/TERRn` interpreted only while `RQCPn` is set; the five per-mailbox status
  bits (0-4 / 8-12 / 16-20) cleared **before** loading; `TME0/1/2` at bits 26/27/28; abort via `ABRQn` with
  three distinguishable outcomes; and the rule that a frame left pending across `INRQ` is transmitted with
  the **new** BTR. **All of that is unnecessary under Option B**, where the ack is an ordinary ack.
- **RX quiescence.** Process every queued frame, then require the ring to be empty before switching, with a
  rate-epoch counter as an assertion. Unnecessary at one rate.
- **Two round trips of host/rate coordination** (below).

### A.5 The SLCAN sequence Option A required

`C` → `V` → `S6` → `O`, with `P` confirming TWAI state, then a probe at 500 kbit/s; on the way back
`S3` + `O` + probe at 100. Three verified facts made this fragile: `S<n>` answers `\r` **even when
`bus_open()` failed** (`slcan.c:526-527`); switching **uninstalls the driver and destroys both queues**
(`slcan.c:153-187`); and the dongle powers up at 100 kbit/s (`dongle_config.h:38-40`). Option B needs none
of it: the host stays at `S3` for the whole job.

### A.6 Why in-window absence detection was weak under Option A

At 500 kbit/s the dongle cannot decode 100 kbit/s traffic, so a controller reconnected mid-window was
invisible. The only evidence was symptomatic: no acks, no batches, TEC climbing. Under Option B the node
sees the controller directly and closes the window itself (§3.1).

### A.7 What would change the decision

| measurement | threshold that would matter |
|---|---|
| full-pack upload time at 100 kbit/s with the controller disconnected | if it exceeds the maintenance slot the site can give (to be stated by the operator) |
| the same at 500 kbit/s with neighbours silenced | must be ≥ 2× faster to be worth the fleet-wide firmware precondition |
| a deployed fleet that already runs one firmware image everywhere | removes the deployment blocker of A.2(2) |

Until then, Option A stays on the shelf.

---

## Closing statement

**Nothing was implemented.** No file under `firmware/`, `firmware_2/`, `firmware/can_dongle_v2/`,
`Lcd_node_gui/` or `tools/` was modified; nothing was built, flashed, transmitted or written to NAND; no
device setting was changed. The artefacts of this phase are this document, the host-side model
`work/nand_generation_model.js` and its output `work/nand_generation_model_results.txt`.

The two constraints everything else follows from:

**100 kbit/s is the only rate the node ever uses**, and **the pack that is running stays running until a
complete replacement has been verified and the host says "activate it".**
















