# V3.4 — CAN session reliability: V3.3 forensic diagnosis and engineering proposal

**Status:** forensic only. No file in `firmware/` or `firmware_2/` was modified, nothing was built, flashed or
connected. No frame was transmitted while producing this document. No NAND operation was performed.

**Tree under inspection:** `firmware_2/` (V3.3 baseline). Every source reference is
`firmware_2/app/<file>:<line>` in that tree. Host references are `work/phase2/can-com.ps1:<line>`.

**Predecessor:** `work/CAN_UID_SESSION_FAILURE_AUDIT.md` (V3.3 audit). This document does not simply restate it:
reading the source again **invalidates one of its exclusions** (§5.3) and adds one mechanism it did not consider
the primary defect (§6, D1).

**Boundaries kept:** no CAN frames, no controller/elevator network access, no flashing, no NAND, no V2.56/V3.3
edit, no GUI edit, no bitrate change, no recovered-iCAN behaviour change.

---

## 1. The observed failure, and how much of it is evidence

| link | TARGET `0x0B` | UID_LO `0x0C` | UID_HI `0x0D` | then |
|---|---|---|---|---|
| UART 921 600, `0xA5` framing | `8B 01` SES_UID | (no answer expected) | (no answer expected) | `8B 00` SES_ACCEPT, BEGIN ACK |
| CAN 500 kbit/s, `t2A0` | `8B 01` SES_UID | **nothing** | **nothing** | BEGIN → NAK 10 |

*Classification:* **Observed** (recorded in the predecessor audit's bench table), with one caveat stated plainly:
**the raw capture files from that bench run are not preserved in this workspace.** The table is a record written
at the time, not re-derivable now. Everything else in this document is **Proven** from source.

Note what the CAN row already establishes: TARGET was answered with `SES_UID`. By `proto.c:908` that answer is
only reachable when `ICAN_Rate() == CAN_PROG_KBPS`, i.e. the cell was at **exactly 500 kbit/s** during that run.
The rate gate is therefore **not** the cause of this observation (it is, however, the cause of the *opposite*
symptom on the 100 kbit/s bus — §5.4).

---

## 2. Reconstructed protocol sequence (from V3.3 source, not from notes)

### 2.0 Constants and state

| item | value | source |
|---|---|---|
| host→node id | `0x2A0` (`ID_UP`) | `proto.h:12` |
| node→host id | `0x2A1` (`ID_DOWN`) | `proto.h:13` |
| session answer status | `0x8B` (`STS_SESSION`) | `proto.h:33` |
| session states | `SES_NONE 0`, `SES_PENDING 1`, `SES_OPEN 2` | `proto.c:79-81` |
| session lifetime | `SESSION_MS = 5000` | `proto.c:75` |
| programming-link rate | `CAN_PROG_KBPS 500` | `proto.c:155` |

`Session s_ses` (`proto.c:96`) holds `state`, `netAllow`, `id`, `gen`, `op`, `uid[12]`, `uidHave`, `deadline`.

### 2.1 TARGET — opcode `0x0B`

* **Request:** `f[0]=0x0B`, `f[1..4]` = UID low 32 bits little-endian, `f[5]` = `sid (1..127) | op<<7`,
  `f[6..7]` = 16-bit generation little-endian. DLC 8. (`proto.c:875-879`)
* **Tag filter:** if `tag != UID_Tag()` the node returns **without answering** (`proto.c:881-892`). One tag
  collision makes two nodes answer; the 96-bit confirm is what resolves it.
* **Rate gate:** `if (s_srcCan && ICAN_Rate() != CAN_PROG_KBPS)` → **`8B 04` SES_NET**, return (`proto.c:908-915`).
* **sid 0:** → **`8B 05` SES_BAD_ID** (`proto.c:917-921`).
* **Generation:** `if (!GEN_Usable(gen) || !GEN_Newer(gen, s_lastGen))` → **`8B 03` SES_STALE_GEN**
  (`proto.c:928-939`). `s_lastGen` is loaded from the settings page, so it survives a reboot.
* **Pre-emption:** a newer generation aborts an abandoned open transfer (`STORE_Abort()` only, no NAND write)
  and clears both ownership flags (`proto.c:941-954`).
* **State:** `id= sid`, `gen`, `op`, `uidHave= 0`, **`state = SES_NONE`**, `netAllow = session_net_ok()`,
  `deadline = now + 5000` (`proto.c:956-962`).
* **Answer:** **`8B 01` SES_UID** — "tag hit, send me my full 96 bits" (`proto.c:963`).

Transition: `(any) → SES_NONE[id set, netAllow recorded, deadline armed]`.

### 2.2 UID_LO `0x0C` / UID_HI `0x0D`

* **Request:** `f[0]=0x0C|0x0D`, `f[1..6]` = `uid[0..5]` or `uid[6..11]`, `f[7]` = sid. DLC 8. (`proto.c:980-984`)
* **Guard 1 — SILENT** if `s_ses.state != SES_NONE || f[7] != s_ses.id` (`proto.c:1002-1010`).
* **Guard 2 — SILENT** if the deadline has passed (`proto.c:1011-1018`).
* **Store:** six bytes into `s_ses.uid[base..]`, OR `1` (LO) or `2` (HI) into `uidHave` (`proto.c:1020-1021`).
* **No answer is sent for a single half** (`proto.c:1063-1070`, just `session_touch()`).

When `uidHave == 3` (`proto.c:1023`), exactly one of:

| condition | source | answer |
|---|---|---|
| `!session_net_ok() \|\| !s_ses.netAllow` | `proto.c:1028-1036` | **`8B 04` SES_NET**, session dropped |
| 96 bits match | `proto.c:1037-1050` | **none yet** → `state = SES_PENDING`, `session_touch()` |
| 96 bits differ | `proto.c:1051-1061` | **`8B 02` SES_UID_BAD**, session dropped |

Transition on match: `SES_NONE → SES_PENDING` (deadline re-armed to `now + 5000`).

### 2.3 Session acceptance — `PROTO_ServiceSession()`

This is the only place `SES_OPEN` is set, and therefore the only place the host's ACCEPT comes from:

| step | source | outcome |
|---|---|---|
| not pending → return | `proto.c:2023-2024` | — |
| deadline passed → `session_drop()` | `proto.c:2026-2031` | console line, **NO BUS ANSWER** |
| `!s_ses.netAllow` → drop | `proto.c:2035-2040` | `8B 04` SES_NET |
| `CFG_SetGen(gen) != 0` → drop | `proto.c:2044-2050` | `8B 06` SES_GEN_FAIL |
| success | `proto.c:2052-2056` | `s_lastGen = gen`, `state = SES_OPEN`, **`8B 00` SES_ACCEPT** |

`CFG_SetGen` (`config.c:465-494`) returns `-1` on `gen == 0`, on a full page whose compaction fails, or when the
record does not read back; the RAM window is only advanced after the record is on the page — which is what makes
"open only if persisted" true.

**Call site:** `main.c:593` only. The menu loop calls `PROTO_PollCan()` (`menu.c:239`) and **not**
`PROTO_ServiceSession()`.

### 2.4 Generation validation

* `GEN_Usable(gen)` and `GEN_Newer(gen, s_lastGen)` (`proto.c:928`, `gen.h`): modular window 1..32767; the
  ambiguous half-window is refused; wraparound accepted; `gen == 0` refused.
* `s_lastGen` is persisted (`CFG_GenGet/CFG_SetGen`), so a reboot does not reset the window — unlike V3.0.
* Host side: `Next-HostGeneration` (`work/phase2/can-com.ps1`) increments a persisted counter and
  `Open-CanSession` tries candidates, `continue`-ing on `SES_STALE_GEN` (`can-com.ps1:383-386`).

### 2.5 Session timeout and expiration

* Armed by `session_touch()` to `now + SESSION_MS` (5 s) at TARGET, at each single half, and at activation.
* `session_alive()` (`proto.c:162-167`) is a pure predicate: false unless `SES_OPEN` **and** not expired; on
  expiry it silently sets `SES_NONE`.
* `session_tick()` (`proto.c:217-234`), called from `PROTO_PollCan()` (`proto.c:1934`), aborts the CAN transfer
  the session owned and drops the session.
* **`SES_PENDING` is not alive** (`proto.c:164`): BEGIN/DATA/END/APPLY/READ are all refused while pending. So a
  pending session can only end in ACCEPT, GEN_FAIL, NET or silent expiry.

### 2.6 BEGIN validation (and what follows)

* `BEGIN 0x02` / `BEGIN2 0x08`: `if (!session_alive())` → **`01 0A` NAK 10** (`proto.c:426-430`, `:607-610`).
* On success the transfer records its owner: `s_xferCan = s_srcCan` (`proto.c:443`, `:620`).
* `DATA 0x03`: over CAN **also** requires `session_alive()` (`proto.c:475-477`, NAK 10) — V3.3 added that.
* `END 0x04`: over CAN requires a live session **and** `f[6] != 0` **and** `f[6] == s_ses.id`
  (`proto.c:657-661`, NAK 11); the sid therefore travels in the END frame's byte 6.
* `APPLY 0x05`: same rule on `f[7]` (`proto.c:708-712`, NAK 11).
* `READ 0x06`: over CAN needs a live session (`proto.c:745-747`).
* `ABORT 0x07`: over CAN needs a live session and a matching `f[1]` (`proto.c:818-822`).

### 2.7 Session id through the rest of the session

The sid is a transport token, never an identity. It is set at TARGET (`f[5] & 0x7F`), echoed in `f[7]` of both
UID halves, committed in the host's END (`f[6]`) and APPLY (`f[7]`) and ABORT (`f[1]`). `op` (bits 7 of `f[5]`)
selects the answer mode. 0 means "not supplied" and is refused on the CAN path for END/APPLY/ABORT.

### 2.8 The complete answer set (what a host must be able to parse)

| frame | meaning | source |
|---|---|---|
| `8B 00` | SES_ACCEPT — session open | `proto.c:2055` |
| `8B 01` | SES_UID — send the 96 bits | `proto.c:963` |
| `8B 02` | SES_UID_BAD | `proto.c:1056` |
| `8B 03` | SES_STALE_GEN | `proto.c:930` |
| `8B 04` | SES_NET — not a programming link | `proto.c:910`, `:1031`, `:2038` |
| `8B 05` | SES_BAD_ID — sid 0 | `proto.c:919` |
| `8B 06` | SES_GEN_FAIL — could not persist | `proto.c:2047` |

`ack()` builds `f[0]=status, f[1]=detail` (`proto.c:273-276`) and `send_frame()` puts the frame on the **bus
first**, then console, then USB (`proto.c:242-270`). The answer is therefore not held behind the console — a V3.3
fix, and it is why `SES_UID` did reach the host on the bench.

---

## 3. UART versus CAN: stage-by-stage

| stage | UART / Mini-USB | CAN 500 kbit/s | same? |
|---|---|---|---|
| receive | `USART1_IRQHandler` → 1024 B ring (`uart.c`, `uart.h:34`) | FIFO0 → `fifo_drain()` in the RX0 ISR **and** `ICAN_Service()` in the loop (`ican.c:481-486`, `:521-540`) | different mechanism, both asynchronous |
| framing | `0xA5` + 8 bytes, reassembled byte by byte (`proto.c:1876-1881`) | whole frame in the FIFO, DLC from hardware | different |
| dispatch | `handle_frame(s_buf)` with `s_srcCan == 0` | `s_srcCan = 1; handle_frame(data); s_srcCan = 0` (`proto.c:1297-1306`) | **identical handler, identical 8 bytes** |
| queueing | ring 1024 B, overflow drops the newest byte | `IcanRing`, 31 slots, overflow policy in `ican_ring.c` | different |
| session gate | `session_net_ok()` short-circuits on `!s_srcCan` → always allowed (`proto.c:159`) | `ICAN_Rate() == 500` required at TARGET and at activation | **carrier-specific, and its failure answers `SES_NET`** |
| ACCEPT origin | `PROTO_ServiceSession()` from the main loop | same function, same call site | identical |
| answer path | `send_frame`: `ICAN_Send` then UART then USB | same | identical code, the first step is a no-op without a bus |

**Verdict:** there is no CAN-specific *validation* divergence. The only carrier-dependent decision is the rate
gate, and it cannot be silent — it answers `8B 04`. Every other difference is in transport mechanics.

---

## 4. The CAN-specific investigation

### A. CAN receive path

| question | answer | source | verdict |
|---|---|---|---|
| FIFO0 interrupt | `USB_LP_CAN1_RX0_IRQHandler`: `s_irqCount++`, `USB_IrqHandler()`, `fifo_drain()` | `ican.c:481-486` | present |
| main-loop servicing | `ICAN_Service()` drains FIFO0 too, so a board whose RX interrupt never fires still receives | `ican.c:521-540`, called at `proto.c:1943` | **V3.3 fix — the "silent FIFO" failure is closed** |
| PRIMASK protection | save/disable/restore in inline asm (`mrs` / `cpsid i` / `msr primask`), `FMP0` re-checked inside the section, the *saved* mask restored | `ican.c:488-540` | **V3.3 fix — no double read, no lost release** |
| mailbox ownership | copy RIR/RDTR/RDLR/RDHR **then** set `RFOM0`; only the drain releases | `ican.c:383-443` | correct |
| duplicate / missing frames | excluded by that handshake; the ring is single-producer/single-consumer by construction | `ican_ring.h:32-35` | correct |
| ring overflow | 31 slots; the DATA overflow policy was fixed in V3.3 | `ican_ring.c:13-40` | see next row |
| **FOVR0** | **never read, never counted** — no overrun counter exists in the tree | no `FOVR0` reference in `ican.c` | **blind spot** |
| can a frame be received but not delivered? | **Yes, two ways:** (1) ring full **and** `id == 0x2A0` → the *arriving* frame is discarded (`ican_ring.c:25-31`), counted only in `lost`; (2) FIFO0 overrun when both the ISR and the loop are starved for >3 frames — uncounted | — | **material** |

The V3.3 ring comment is accurate about its own history (`ican_ring.h:27-30`): earlier code wrote the frame to
`s_q[head]` — the *empty* slot — so it was invisible to the consumer. That is fixed. What the current code does
**not** do is distinguish *which* `0x2A0` frame arrived: TARGET, both UID halves and DATA all take the same
"drop on full" branch, although only DATA is a byte stream whose contiguity matters.

### B. Protocol dispatch

* CAN → `PROTO_OnFrame(id,data,dlc)` → `if (id == ID_UP) { s_srcCan = 1; handle_frame(data); s_srcCan = 0; }`
  (`proto.c:1297-1306`). UART → `handle_frame(s_buf)` (`proto.c:1876-1881`). **Same function, same 8 bytes.**
* No opcode filter and **no DLC check** on the `ID_UP` path: `handle_frame` indexes `f[0..7]` regardless. With
  the dongle sending DLC 8 this is harmless; with a short frame it would read stale bytes from the caller's
  buffer. Latent robustness issue, not a cause of this observation.
* `0x0B/0x0C/0x0D` are explicit `case`s in the same `switch (f[0])` (`proto.c:863`, `:980-981`).
* Nothing is refused because of transport **except** the rate gate — and that one answers.

### C. Scheduling and blocking

| fact | source | consequence |
|---|---|---|
| `PROTO_ServiceSession()` has exactly one call site | `main.c:593` | the ACCEPT depends on the main loop reaching line 593 |
| the menu loop services CAN but **not** sessions | `menu.c:231-239` | with the menu open, frames are handled (TARGET answers, halves are stored, `SES_PENDING` is set) yet the ACCEPT is **never** sent; after 5 s the pending session is dropped **silently** (`proto.c:2026-2031`) |
| the menu stays open up to 12 s, or indefinitely while keys are pressed | `main.c:523`, `menu.c` loop | the 5 s `SESSION_MS` always expires first |
| a paint blocks the loop for hundreds of ms (24-bit background measured 490 ms; the host-driven `LCD_Grab` path longer) | `main.c:571-584`, `:609-629` | frames queue in the ring (31 slots ≈ 7-8 ms of bus at 500 kbit/s) and overflow while it runs |
| `PROTO_PollCan()` is bounded and cheap | `proto.c:1922-1947` | the protocol does not starve the loop |
| watchdog | IWDG 1 s, fed at `main.c:505` | a 12 s menu cannot trip it |

**The one source-proven scheduling defect:** the function that turns a matched UID pair into an open session is
reachable from the main loop only, while the function that keeps frames flowing is reachable from both loops. A
loop that can receive a TARGET can therefore also receive both halves and then be unable to answer — leaving the
host waiting for an ACCEPT that never arrives, with no NAK and no status frame.

### D. CAN transmission

* `ICAN_Send` (`ican.c:606-617`) → `ican_tx()` picks the **first free of three mailboxes** (`:589-602`); V3.3
  replaced "mailbox 0 or drop". When all three are busy it returns 0 and **only logs** (`ican.c:617`) — the frame
  is lost, silently on the bus side.
* Auto-retransmit is on, so an unacknowledged frame holds its mailbox until it wins the bus. With three mailboxes
  on a healthy 500 kbit/s bus this is not a practical limit for a seven-frame exchange.
* `ICAN_Send` returns `void` (`ican.h:25`): **no caller can learn that a frame was not queued**; `send_frame()`
  cannot react (`proto.c:260`).
* ACK is generated in hardware **before** the acceptance filter, so a scope showing an ACK never proves the
  firmware saw the frame (`ican.c:363-378`).

### E. Host interaction

| question | finding | source |
|---|---|---|
| does the predicate match the firmware frames exactly? | **Yes.** `PredTarget` = id `0x2A1`, `data[0] == 0x8B`, detail 1..6; `PredAccept` = id `0x2A1`, `0x8B`, detail in {0,2,4,6} | `can-com.ps1:193-194` |
| are all seven statuses interpreted? | Yes — ACCEPT, UID, UID_BAD, STALE_GEN, NET, GEN_FAIL, BAD_ID each map to a named outcome | `can-com.ps1:337-399` |
| watermarks, duplicates, late frames | append-only RX log, monotonic cursor, per-request mark; late answers logged, never applied | `can-com.ps1:155-199` |
| stale RX data | Phase 3 drains a freshly claimed socket and keeps only a partial line between reads | `maint-server.ps1` `Maint-Read` |
| wait budget | TARGET 900 ms (default), ACCEPT 8000 ms | `can-com.ps1:308-310` |
| **host blind spot** | the dongle answers a refused transmit with **BEL**; the host parses only `t...` lines, so a BEL is discarded and the write still "succeeds" | `maint-server.ps1` `Maint-Read` |

**Conclusion for E:** the host is not why the ACCEPT is missing, and it is not mis-reading a status the node
sent. It simply cannot tell that a command never left the dongle.

---

## 5. Facts, observations, hypotheses, unknowns

| finding | evidence | classification | confidence |
|---|---|---|---|
| CAN and UART run the same handler on the same 8 bytes | `proto.c:1297-1306` vs `:1876-1881` | Proven | High |
| A CAN session requires **exactly** 500 kbit/s; refusal answers `8B 04` | `proto.c:155-160`, `:908-915`, `:1028-1036`, `:2035-2040` | Proven | High |
| TARGET on a tag hit answers `8B 01` SES_UID | `proto.c:956-963` | Proven | High |
| A single UID half is stored **without any answer** | `proto.c:1020-1021`, `:1063-1070` | Proven | High |
| The matched pair yields `SES_PENDING` and still no answer | `proto.c:1037-1045` | Proven | High |
| The ACCEPT exists only in `PROTO_ServiceSession()` | `proto.c:2019-2057` | Proven | High |
| That function has exactly one call site, the main loop | `main.c:593` | Proven | High |
| The menu loop services CAN frames but not sessions | `menu.c:231-239` | Proven | High |
| A pending session that expires answers **nothing** on the bus | `proto.c:2026-2031` | Proven | High |
| The RX ring silently discards an arriving `0x2A0` when full | `ican_ring.c:25-31` | Proven | High |
| No FIFO0 overrun (`FOVR0`) counter exists | absent in `ican.c` | Proven (by absence) | High |
| `ICAN_Send` cannot report a refusal to its caller | `ican.h:25`, `ican.c:606-617` | Proven | High |
| Bench 500 kbit/s: TARGET → `8B 01`, both halves → nothing, BEGIN → NAK 10 | predecessor audit's bench table | Observed | High (record only — raw capture not preserved) |
| Bench UART: the same node completes a session | same table | Observed | High |
| The two halves were lost before `handle_frame` | inferred from "no answer at all" | Hypothesis | Medium |
| A pending session expired unserviced (menu / long block) | mechanism proven; trigger unproven | Hypothesis | Medium |
| A FIFO0 overrun occurred | no counter, no capture | Unknown | Low |
| The dongle refused a transmit (BEL) | possible, unrecorded | Unknown | Low |
| The V3.3 image on the bench matches this source tree | no hash was recorded | Unknown | Low |

---

## 6. Ranked hypotheses

### H1 — a matched UID pair can be left unserviced, and the failure is silent (rank 1)

*Mechanism.* `SES_PENDING` is set inside the frame handler the moment the second half matches (`proto.c:1044`),
but the only code that persists the generation and sends `8B 00` is `PROTO_ServiceSession()`, called from
`main.c:593`. The menu loop (`menu.c:231-239`) calls `PROTO_PollCan()` — which *does* process frames and *does*
run `session_tick()` — but never calls `PROTO_ServiceSession()`. Any pass that enters the menu (or any block
longer than `SESSION_MS = 5000`) between draining the halves and reaching line 593 lets the pending session
expire, and the expiry path answers **nothing** (`proto.c:2026-2031`).

*Supporting:* all four steps are source-proven; the window is 5 s against a menu that stays open 12 s or longer;
`session_tick()` — which the menu *does* run — is precisely the function that drops the expired session, so the
menu actively destroys the pending state it had just allowed to be created.

*Contradicting:* the gap between draining a frame and reaching line 593 is normally a single pass (a few ms), so
the menu must be entered at exactly that moment — a key press during the exchange, or the start of a paint. The
bench operator was working at the panel.

*Correction to the predecessor audit:* it excluded this hypothesis because "the console never printed
`target: uid confirmed, waiting for the generation to persist`". **That exclusion is void:** `uart.h:41` states
that debug output is *compiled in only when `DBG_UART` is 1*. Unless that image had `DBG_UART=1`, the absence of
the line proves nothing about whether the branch ran.

### H2 — a control frame on `0x2A0` is discarded by the ring's drop-on-full rule (rank 1, tied)

*Mechanism.* `ican_ring_push()` treats every full-queue `0x2A0` frame as upload DATA and discards the arriving
frame (`ican_ring.c:25-31`). TARGET and both UID halves are also `0x2A0`. A paint blocks the loop for hundreds of
milliseconds (`main.c:571-584`) while frames keep arriving; 31 slots hold about 7-8 ms of bus at 500 kbit/s. The
ring overflows and the session frame is dropped with `lost++` and **no answer** — exactly the observed silence.

*Supporting:* source-proven drop path; the queue is drained only by the loop, and the loop blocks for paint; the
failure would be intermittent and timing-dependent, which matches an "alternating" bench history.

*Contradicting:* it needs the ring to be *already* full when the half arrives. On a quiet bench carrying only
`0x010`/`0x7E0` traffic the ring should be empty, and TARGET itself was delivered — proof the ring was working
120 ms earlier. A paint must have been in progress at that instant.

### H3 — the frames never left the dongle (rank 2)

*Mechanism.* `twai_transmit` with a 20 ms timeout; a refusal is a **BEL** to the host, invisible to the node and
to every CAN counter (dongle source is outside this tree). The host discards non-`t` lines and cannot notice.

*Supporting:* the predecessor bench measured closely spaced SLCAN commands being lost; the host is blind to BEL.

*Contradicting:* no BEL was recorded for those two commands, and the same host path delivered TARGET.

### H4 — FIFO0 overrun (rank 3, unknown)

Both the ISR and `ICAN_Service()` would have to be starved for more than three frames. V3.3's loop-side drain
makes that unlikely, and **nothing counts `FOVR0`**, so existing evidence can neither confirm nor exclude it.

### H5 — rate gate (excluded for this observation)

`SES_UID` was answered, which is only reachable when `ICAN_Rate() == 500` (`proto.c:908`). It remains the correct
explanation for the *other* symptom: at 100 kbit/s TARGET answers `8B 04` SES_NET **by design**. Not a defect —
a premise every bench run must respect (§8).

### H6 — "alternating or delayed responses", specifically

Three mechanisms produce that pattern; only one is firmware.

1. **Two SLCAN clients, or stale host RX** — one client's answer consumed by the other, or a late answer matched
   against a newer request. *Structurally impossible in the Phase 3 host now:* one manager, one exclusively
   claimed socket, late answers logged but never applied (`can-com.ps1:155-199`).
2. **The 5 s expiry racing the host's 8 s ACCEPT wait** — a silently expired session leaves the host waiting the
   full budget and then reporting "state unknown" (`can-com.ps1:352-357`). A *delay*, not a wrong answer: this is
   H1 seen from the host side.
3. **Two nodes sharing a 32-bit tag** — the tag filter is only 32 bits (`proto.c:881`, `uid.h:31-33`); two boards
   with colliding tags both answer TARGET. The 96-bit confirm resolves it, but the TARGET answers duplicate.
   Bench-specific; excluded if only one node was powered.

None of the three needs a protocol change: (1) is already fixed on the host, (2) is H1, (3) is an operating rule.

---

## 7. Proposed V3.4 correction

**Versioning and isolation (proposal; nothing created yet).** A new tree `firmware_34/` copied from `firmware_2/`,
version string moved `3.3 -> 3.4`, with `firmware/` (V2.56) and `firmware_2/` (V3.3) left **byte-identical** as
the reference and rollback images. No existing file is renamed or overwritten in place. The protocol version
reported by IDENT stays as it is unless a frame changes — these changes do not.

### D1 — service a pending session from the carrier loop, not only from `main()`

* **Defect it addresses.** A session that reaches `SES_PENDING` is completed only by `PROTO_ServiceSession()`
  (`proto.c:2019-2057`), whose single call site is `main.c:593`. The menu loop (`menu.c:231-239`) services CAN
  frames via `PROTO_PollCan()` and therefore *creates* pending sessions it can never complete, while also running
  `session_tick()` — which drops the pending session after 5 s **without answering** (`proto.c:2026-2031`).
* **Why V3.3 behaves this way.** V3.2 deliberately moved flash programming out of the frame handler ("nothing
  that blocks may sit between a received frame and its answer", `proto.h:95-107`) — a correct decision — but the
  new deferred step was wired into the main loop only, while the frame-draining step had already been wired into
  both loops for an earlier reason (`menu.c:236-239`).
* **Exact change.** Call `PROTO_ServiceSession()` from `PROTO_PollCan()` (next to `session_tick()`,
  `proto.c:1934`) and remove the call from `main.c:593`, leaving **one** place that services both the queue and the
  pending session. `PROTO_PollCan()` is already called from the main loop (`main.c:508`) and the menu
  (`menu.c:239`), so every loop that can create a pending session can also complete it.
* **Files/functions:** `firmware_34/app/proto.c` (`PROTO_PollCan`), `firmware_34/app/main.c` (delete one line).
  No header change.
* **Regression risk:** low and bounded. `PROTO_ServiceSession()` returns immediately unless the state is
  `SES_PENDING`, so the added call is a load-and-compare per pass. The flash write still happens outside the frame
  handler, so the property V3.2 was protecting is preserved.
* **How it is tested:** §8 stage 3 (host-model test: the pending state is serviced when only the carrier loop
  runs) and stage 5 (bench: the session completes with the menu open).
* **Protocol impact:** **none.** No frame, id, DLC, opcode or status changes; the same `8B 00` from the same
  function, at most one pass earlier on the menu path.

### D2 — the ring's drop-on-full rule must not discard control frames

* **Defect it addresses.** `ican_ring_push()` discards an arriving frame whenever the queue is full **and**
  `f->id == 0x2A0` (`ican_ring.c:25-31`). That rule exists to keep an upload's byte stream contiguous and is right
  for `OP_DATA`. But TARGET (`0x0B`), both UID halves (`0x0C`/`0x0D`), `BEGIN`/`BEGIN2` and the other control
  opcodes travel on the same id, and for them a silent drop is unrecoverable: the host has no sequence number to
  notice it, waits for an answer, and reports a dead node.
* **Why V3.3 behaves this way.** The V3.3 fix corrected *where* an overflowing frame was written (`s_q[head]`, the
  empty slot — invisible) but kept the V2.53-era rule "`0x2A0` = upload data" unchanged, because the upload path
  was the only thing being repaired at the time.
* **Exact change.** In `ican_ring_push()`, take the "drop the arriving frame" branch only when the frame is
  actually DATA — `f->id == 0x2A0 && f->dlc >= 1 && f->data[0] == OP_DATA (0x03)`. Every other frame, including
  all session frames, takes the existing "replace the newest queued frame" branch (`ican_ring.c:33-39`). The cost
  is one queued DATA frame under saturation, and a DATA gap is exactly what the host's go-back-N recovers from;
  the benefit is that a control frame cannot be swallowed.
* **Files/functions:** `firmware_34/app/ican_ring.c` (policy), `firmware_34/app/ican_ring.h` (comment),
  `firmware_34/tests/can_ring_test.c` (new cases). `OP_DATA` normally comes from `proto.h`; to keep `ican_ring.c`
  free of protocol headers the opcode can be passed in, or the header included — an implementation detail, the
  policy is the same either way.
* **Regression risk:** low, and only under saturation: one more DATA frame may be lost when the queue is full,
  which is the loss the current rule already accepts (it drops the arriving frame). The change never loses *more*
  DATA than today and never loses a control frame silently.
* **How it is tested:** §8 stage 3 — `tests/can_ring_test.c` gains four cases: full + `0x0C` (overwrite newest,
  `lost++`), full + `0x03` (drop the arriving frame), full + `0x0B` (overwrite), and frame order of the survivors.
* **Protocol impact:** **none.** What goes on the wire is unchanged; only which frame the node keeps when it is
  already too late to keep both.

### D3 — a DIAG build that can attribute the failure (no production behaviour change)

* **Defect it addresses.** Neither H1 nor H2 can be confirmed from any existing artefact: `FOVR0` is uncounted,
  the ring's `lost` counter is never printed, and `UART_Debug` is compiled out unless `DBG_UART=1` (`uart.h:41`).
  The predecessor audit's conclusion ("the halves never reached the handler") rests on the absence of a console
  line that may never have been compiled in.
* **Exact change.** **No production code change** — a build configuration: `DIAG_TRACE=1` (traces already present
  in `ican.c`/`proto.c`) plus `DBG_UART=1`, and, as the only code addition *inside* the `DIAG_TRACE` blocks,
  counters for `FOVR0` and `ican_ring_lost()` printed by the existing `ICAN_DiagDump()`.
* **Files/functions:** `firmware_34/app/ican.c` (guarded counter + dump), build-script defines.
* **Regression risk:** none for the production image (everything is inside `#ifdef DIAG_TRACE`). The DIAG image is
  slower and must not be used to measure paint/upload timing.
* **How it is tested:** §8 stage 5 runs it first; its console decides between H1, H2 and H3.
* **Protocol impact:** **none.** No new id, no new opcode, no change to any answer. The doctor's flags byte is a
  contract with the tool and is **not** touched.

### What is deliberately *not* proposed

* No change to the 500 kbit/s programming-link rule. It is a deliberate safety property (a field node on the
  running lift cannot be talked into accepting an upload), it is not the cause of this observation, and changing
  it would alter recovered-iCAN behaviour.
* No master polling, no token ownership, no arbitration scheme.
* No change to `SESSION_MS`, no new retry inside the node, no weakening of the `session_alive()` gates.
* No change to any frame layout, opcode, status code or NAK code.
* No graphic-transfer optimisation and no firmware-update work of any kind.

---

## 8. Staged acceptance plan

Each stage states what it proves and what it must *not* be confused with. **Stages 1–4 are host-side or build
only; no frame is transmitted until stage 5.**

| # | stage | kind | proves | acceptance |
|---|---|---|---|---|
| 1 | static source verification of the V3.4 delta | source only | the three edits exist and touch nothing else (diff review against `firmware_2/`; `git diff --stat`) | only the listed functions changed; no frame constant differs |
| 2 | host-side protocol tests | **mock** | the host still parses all seven `SES_*` statuses and the session lifecycle | `work/phase2/tests/run-tests.ps1` 21/21 and `work/phase3/tests/run-phase3.ps1` 10/10 unchanged |
| 3 | firmware model / unit tests | **host, no hardware** | the two corrected policies behave as intended | `tests/can_ring_test.c` passes the four new cases; a new `tests/proto_session_test.c` (stubs, no CMSIS) shows a pending session being serviced by the carrier loop alone, and NOT serviced when only the frame drain runs — i.e. it reproduces H1 before the fix and passes after |
| 4 | build + linker verification | **build only** | the image builds and fits | `arm-none-eabi` build clean, no new symbols, no CMSIS helper pulled in (the PRIMASK asm note at `ican.c:488-494` says the intrinsics are not linkable here), `.map` flash/RAM within budget, DIAG build and release build both build |
| 5 | **bench CAN handshake** | **hardware** | the acceptance target itself | see below |
| 6 | small resource upload | hardware | a real object commits and applies | one small object, END acknowledged, APPLY acknowledged, content visible |
| 7 | larger upload incl. `BEGIN2` | hardware | the `BEGIN2` path (>65 535 B) works over CAN | a font or picture over 64 KB, CRC verified at END, no NAK 3 |

### Stage 5 — the first and only hardware acceptance target for now

**TARGET → UID_LO → UID_HI → `8B 00` SES_ACCEPT**, over CAN, with no UART session involved.

Preconditions that are part of the test, not of the firmware:

1. **The link must be exactly 500 kbit/s** (`ICAN_Rate() == 500`). At 100 kbit/s a session is refused by design
   with `8B 04` SES_NET — a run at the field rate is a *failed precondition*, not a firmware failure.
2. **One node powered**, one SLCAN client (the Phase 3 server claims the socket exclusively), one host.
3. **The DIAG image first**, with the console captured (921 600, `DtrEnable = true`), so the run produces
   `[RX]`, `[Q]`, `[DISP]` and the session lines regardless of outcome.
4. **Record the panel state** (menu closed / open) and repeat the sequence **20 times**, at least 5 of them with
   the menu deliberately opened during the exchange.

Pass criterion: **20 / 20** complete the pair and show `8B 00` within 1 s, and **at least one** run with the menu
open also completes. A BEGIN may then be attempted (stage 6). Anything less is a failed stage 5, whatever stage 6
would have shown.

---

## 9. Unresolved questions

| # | question | why it matters | how it is closed |
|---|---|---|---|
| Q1 | Which of H1 / H2 / H3 / H4 actually produced the observed silence? | it decides whether V3.4 fixes the *observed* fault or only a *plausible* one | stage 5 with the DIAG image: `[DISP]` + `[UID_LO]/[UID_HI] handler entered` + `[UID] ACCEPTED` localise it in one run |
| Q2 | Was `DBG_UART=1` in the image used on the bench? | determines whether the predecessor audit's exclusion of H1 was ever valid | rebuild with a recorded define set; the build log is the answer |
| Q3 | Was the panel menu open, or a paint in progress, during the failing attempt? | H1 needs the menu; H2 needs a saturated ring (i.e. a paint) | record the panel state during stage 5 |
| Q4 | Did the dongle answer `\r` or BEL for each of the two UID commands? | separates H3 from the node-side hypotheses without touching the node | capture the raw SLCAN replies on the host side (a host-only change, proposed for a later stage) |
| Q5 | Does the bench image hash-match this source tree? | every "proven from source" statement is about *this* tree | record `sha256` of the `.bin` and the build defines with each bench run |
| Q6 | Was more than one node powered on the bus? | a 32-bit tag collision duplicates TARGET answers and can confuse a bench log | power one node during stage 5 |
| Q7 | Was `ICAN_Rate()` exactly 500 during the failing run? | the `SES_UID` answer implies yes, but the raw frames were not preserved | the DIAG console prints the rate on every refusal, and the doctor's flags bit 3 reports "not 100 kbit/s" |
| Q8 | Does the host's 80 ms gap between the halves matter? | it should not: each frame is ~0.24 ms on the wire and the session window is 5 s | stage 5 repeats with 80 ms and with 500 ms gaps |

---

## 10. Recommendation

**Is a V3.4 firmware change justified? Yes — narrowly, and not for the reason the symptom first suggests.**

The V3.3 protocol is **not** broken at the frame level: TARGET, both UID halves and the ACCEPT have one
implementation, one byte layout and one status set, and the host parses all seven statuses correctly. What V3.3
gets wrong is the **servicing and the queueing** around that protocol:

1. **A matched UID pair can be left unserviced, and its expiry is silent** (D1). `SES_PENDING` is created by the
   frame path but completed only by `main()` — while the menu loop, which services frames, also runs
   `session_tick()`, which destroys the pending session after 5 s **without sending anything**. The host cannot
   distinguish that from a lost frame.
2. **A session frame can be silently discarded by a policy meant for bulk data** (D2). `ican_ring_push()`
   classifies "`0x2A0` and the queue is full" as "upload DATA, drop it", and TARGET/UID_LO/UID_HI are `0x2A0`.
   A control frame lost that way is unrecoverable and unanswerable.

Both corrections are **protocol-neutral**: not one frame, id, opcode, status, NAK or timing constant changes, and
the recovered-iCAN behaviour and the 500 kbit/s programming-link rule are untouched. A third item (D3) is not a
firmware change at all but a DIAG build, and it is a **prerequisite**, because the existing bench evidence cannot
tell D1 from D2 from a dongle-side loss.

The first — and for now only — hardware acceptance target stays exactly as commissioned:
**TARGET → UID_LO → UID_HI → valid session acceptance, 20/20 at 500 kbit/s, with the menu open in at least five
of the runs.** No graphic upload is attempted before that passes.

**Not justified by this evidence:** changing the 500 kbit/s session rule, changing `SESSION_MS`, adding
retries/master polling/token ownership inside the node, or altering any frame format. If the DIAG run shows the
frames never reached the node (H3), the correct next step is the *dongle* and the *host's BEL handling*, not the
node firmware.

---

*Nothing in this document was produced by transmitting a frame, building an image, flashing a device or touching
NAND. Review and approval are requested before any `firmware_34/` tree is created.*








