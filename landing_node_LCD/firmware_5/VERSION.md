# V5.1 — the arrow mask is FITTED into its box, not stretched

**Date:** 2026-12-30. **Tree:** this one (`landing_node_LCD\firmware_5`). **Basis:**
`work\v48\V50_FIRMWARE_MILESTONE.md` §1.4 (arrows). **No wire change:** `ARR1` is the same object
(`"ARR1"` u8 index u16 w u16 h u8 pad + 1-bit rows, MSB first); only how the mask is DRAWN changes.

`APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 1` → IDENT `05 01`, doctor `05 01`.

| # | file | change | why |
|---|---|---|---|
| 1 | `app/layout.c` | `draw_arrow()`: the mask is **fitted** into the element box — the tighter axis decides the scale (`bw*h <= bh*w` → `dw = bw, dh = h*bw/w`, else `dh = bh, dw = w*bh/h`) and the result is **centred** (`ox`, `oy`); no stretch | a square PNG uploaded into a 90x110 box came out squashed (the mask was stretched to the box in the designer AND on the glass), and a mask that already was the drawn size was blown up by nearest neighbour — “the quality is low and the aspect ratio and size are different” |
| 2 | `app/app.h` | `APP_VERSION_MINOR 1` | — |

**Designer (`Lcd_node_gui\index.html`, same release):** `arrowInkBox()` measures the picture's ink in a
256 px working raster with the V5 threshold; `arrowMaskV5()` rasters exactly that ink box at the size it
will be drawn — the ink fits `arrowSize()` keeping its aspect, **one mask pixel = one panel pixel** — so a
500x500 PNG whose arrow is 45x44 px yields a ~90x88 mask for a 90x110 box, drawn 1:1 and centred. The
mask no longer needs a trim pass (it IS the ink box). The preview (`arrowMaskCanvas()` + `drawEl()`) fits
the same way; the V4.6 preview view keeps the old stretch, mirroring firmware_4. `ARR1` header w/h are
the mask's own (unchanged format). **Designer V5.2 (no firmware change):** the raster budget is now 512 px —
the node's own limit, `s_ar[64]` in `draw_arrow()` (a 512 px row is 64 B) — instead of 256, the downscale
asks for `imageSmoothingQuality = 'high'`, the `mask` field is auto unless pinned, and the arrow element
carries an aspect lock (`lock w/h`, `e.arLock`) plus a `box = picture` button. A mask no larger than the
box was upscaled by the node (nearest neighbour) → 2-px stairs; with the box locked to the picture's aspect
the mask is 1:1 with the panel. **Designer V5.3 (no firmware change):** an upload now gives the arrow
element the picture's OWN size (`arrowInkSize` / `applyArrowNaturalSize`, clamped to the panel) instead of
leaving it in the 90x110 preset box, so the arrow opens at full resolution — a 500 px PNG with a 470x460
arrow opens as 470x460 and the mask is 470x460.

**Compatibility:** a V4.6 node stretches the same mask (it ignores nothing new), so a V5.1 pack still
draws on firmware_4 — only the aspect differs. Nothing in LYT3/FNT3/the 16-bit DATA ACK changed.

**Build** (2026-12-30, `tools\gcc-arm` 13.2.Rel1, `ENABLE_MINI_USB=0`, `CAN_RATE_KBPS` production default):
`out\lcdnode-full-v5.1.bin` **55 092 B**, SHA-256 `667232758cda7387491af7f89c2f93044ae6b2f62ff4f11cb780b5921c9abbd0`;
app image `FLASH 46 900 B / 55 KB (83.27 %)`, `RAM 13 600 B / 20 KB (66.41 %)`.
The V5.0 image (`out\lcdnode-full-v5.0.bin`, 55 024 B) is still in `out\`.

---

# V5.0 — full-colour element colours: `LYT3` (wire change)

**Date:** 2026-12-30. **Tree:** this one (`landing_node_LCD\firmware_5`), copied from `firmware_4` at V4.6 —
`firmware_4` is left untouched (`FIRMWARE_VERSION_PRESERVATION_POLICY.md` §2). **Basis:**
`work\v48\V50_FIRMWARE_MILESTONE.md` §1.7 and `work\v48\V50_RENDER_PROPOSAL.md` §7.

`APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 0` → IDENT `05 00`, doctor `05 00`. **Wire change (additive):**
`LYT3` layout = `LYT2` + 6 bytes per element (`p[18..20]` fg R,G,B, `p[21..23]` bg R,G,B; 24-byte records).
LYT1/LYT2 packs draw exactly as before through the palette.

| # | file | change | why |
|---|---|---|---|
| 1 | `app/app.h` | `APP_VERSION_MAJOR 5`, `APP_VERSION_MINOR 0`; `Element.fgC / bgC` (0x00BBGGRR, as `COLOR_*`); `COL_NONE` | an element colour is 24-bit now |
| 2 | `app/layout.c` | `design_read()`: `LYT3` (stride 24) → `fgC/bgC` from R,G,B; LYT1/LYT2 → `PAL_Color(fg/bg)`; every `PAL_Color(e->fg/bg)` drawing site reads `fgC/bgC`; the repaint hash covers both colours | the panel is written three bytes a pixel (`lcd.h`); only the element record was palette-limited (`app.c PAL_Color`, 6 entries) |
| 3 | `app/font.c`, `app/font.h` | `FONT_DrawChar()` takes colour words; `COL_NONE` = nothing behind the glyph | glyphs are painted in the element's own colour |
| 4 | `app/menu.c` | the menu maps its palette index itself: `PAL_Color(fg)` | the menu is still palette-named, unchanged on the glass |
| 5 | `app/font.c`, `app/font.h`, `app/layout.c` | **FNT3**: the FNT2 header + `count x u8 advance` between the codes and the glyphs. `FONT_Load` reads `hdr[3]=='3'` (dataOff = 12 + 2*count, `cw > 255` refused); `FONT_Prepare` reads the CODE table at `dataOff - 2*count` and the ADVANCES at `dataOff - count` into `s_adv[]`; new `FONT_Advance(slot, c)`; `FONT_TextWidth` sums the advances; `draw_text` advances by `FONT_Advance() + spacing`. FNT1/FNT2 return `cw` per glyph, so an old pack draws identically | the pen now moves by the glyph's OWN width: `10` no longer reads `1 0` because a narrow `1` carried the slack of the widest glyph of the slot (the `G` of a "GF" label) on both sides |
| 6 | `app/proto.c` | **the DATA ACK count is 16 bits**: `ack_for_d3(op, status, detail, d3)` + `ack_for_data()`; the periodic ACK (`s_dataCount >= DATA_ACK_EVERY`) and the duplicate ACK send d1 = count & 0xFF, **d3 = count >> 8** (count = `STORE_Uploaded()/6`, absolute). Every other opcode keeps `floor_base` in d3 | with one byte a gate above 256 frames could not be verified (detail 0 came back after 256 accepted frames too), so every uploader clamped the gate at 4x / 256 frames |

**Not changed:** LYT1/LYT2 packs (palette path), `PAL_Color()`, the flat design background (a BGD1
`RLE_SOLID` object already carried a 24-bit colour word), the answer slots, the bit rates, the V4.4 upload.

**Compatibility:** a V4.6 node cannot read `LYT3` or `FNT3` — `design_read()` returns with `d->valid = 0`
(the design draws nothing) and an FNT3 font reads as an invalid slot (`ch = 0`). The designer
(`Lcd_node_gui\index.html`) writes them only when the design needs them (a colour that is not a palette
entry, a slot whose widest advance fits a byte). A V4.6 host ignores d3 on a DATA ACK, so the 16-bit count
is backward compatible both ways — a V5 node at a gate ≤ 256 frames works with the old uploader unchanged.

**Build** (2026-12-30, `tools\gcc-arm` 13.2.Rel1, `ENABLE_MINI_USB=0`, `CAN_RATE_KBPS` production default):
`out\lcdnode-full-v5.0.bin` **55 024 B**, SHA-256 `4a2fd987d79d44b57332a905e26b2e2e7769c97fd87b2416184937664fb719b8`;
app image `FLASH 46 832 B / 55 KB (83.15 %)`, `RAM 13 600 B / 20 KB (66.41 %)`.

---

# V4.6 — multi-node batch programming: temporary SID, TARGET_SID, slotted broadcast answers, OP_BATCH (wire change)

**Date:** 2026-12-21. **Basis:** the V4.6 milestone (`work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md`):
one broadcast DATA stream received by every enrolled node; the STM32 UID stays the permanent identity,
a temporary RAM-only SID is the runtime identity, and every broadcast-triggered answer is sent in the
node's own time slot so that no two nodes put `0x2A1` on the wire at the same moment.

`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 6`. **Wire change (additive)**: `'S'` channel on `0x7E0`
(`SID_LO 0x01`, `SID_HI 0x02`, `SID_SET 0x03`, answer `SID_ACK 0x83`), `OP_TARGET_SID 0x10`,
`OP_BATCH 0x11`, `STS_BATCH 9`. IDENT `d3 = 0x06`, doctor `04 06`. Parent: V4.5.

| # | file | change | why |
|---|---|---|---|
| 1 | `app/proto.h` | `SID_CHAR 0x53`, `SID_REQ_LO/HI/SET`, `SID_ANS 0x83`, `OP_TARGET_SID 0x10`, `OP_BATCH 0x11`, `STS_BATCH 9`, `BATCH_OP_PING/PROGRESS/STATUS`, `BATCH_MAX_NODES 64`, `RESP_SLOT_MS 3` | the V4.6 constants (opcodes 0x10/0x11 and status 9 were free; §11 of the milestone) |
| 2 | `app/proto.c` | `'S'` channel (`sid_request()`): `SID_LO` + `SID_HI` carry the node's **complete 96-bit UID**, `SID_SET` assigns a **RAM-only SID 1..64**, the node answers `SID_ACK` (SID + uid[0..3]) once. Field rate only (ignored at 500 kbit/s), never during a live session; any mismatch is silent and cannot change an existing SID | permanent identity = UID, temporary runtime identity = SID; assignment is acknowledged and verified |
| 3 | `app/proto.c` | `OP_TARGET_SID`: `[0x10, SID lo, SID hi, session id\|op<<7, gen lo, gen hi, 0]` → the TARGET path (500 kbit/s only, session id ≠ 0, generation newer, persisted by `PROTO_ServiceSession()`, `SES_ACCEPT`); a SID that is not this node's is silent | one-frame session open; the 3-frame `TARGET`+`UID_LO`+`UID_HI` path is unchanged (V4.4/V4.5 hosts) |
| 4 | `app/proto.c` | **slotted answers** (`slotted_send`/`resp_tick`): a node with a SID sends the periodic DATA ACK (every `DATA_ACK_EVERY` = 64 accepted frames), a DATA NAK, the END2 result and the `OP_BATCH` answer after `(SID-1) × RESP_SLOT_MS`. Three pending slots per node (0 ACK, 1 NAK/END2, 2 batch), sent 2→1→0, so a NAK is never lost behind a periodic ACK. Without a SID everything is sent at once, byte for byte as V4.5 | identical CAN id `0x2A1` with different data cannot arbitrate: the slot makes the broadcast answers collision-free |
| 5 | `app/proto.c` | `OP_BATCH` (500 kbit/s only, node with a SID): `[0x11, op, round, token lo, token hi, 0,0,0]` → `STS_BATCH [9, op, round, SID, token, st]`; one answer per `(round, token)`; `st`: PING 0, PROGRESS = percent (0xFF none), STATUS 0 idle / 1 session open / 2 uploading / 3 committed / 4 error | one broadcast request, one SID-attributable answer per node |
| 6 | `app/proto.c` | SID lifetime: cleared by `OP_APPLY` (ok), by session expiry (`session_tick`), by `SID_SET 0` and at boot (`PROTO_Init`); `s_lastCommit` (STATUS 3) is set on END2 ok and cleared by BEGIN/BEGIN2 | the SID never survives a reboot and cannot be replayed into a new session |
| 7 | `app/app.h` | `APP_VERSION_MINOR 6` | IDENT `d3 = 0x06` |
| 8 | `tests/proto_v46_test.c`, `tests/run-c-tests-qemu.ps1` | new test: SID trio + refusals, `TARGET_SID`, slotted ACK/NAK/END2, `OP_BATCH` ping/progress/status, SID lifecycle, no-SID legacy path — plus the complete V4.4 regression (220 checks) | deterministic, on the real `proto.c` + `ican_ring.c` (QEMU mps2-an385) |
| 9 | `tests/proto_v43_test.c` | G6: `floor_base` must differ from the version byte (6 when the version is not 6, 7 for V4.6) | the IDENT "not an identity block" check |

**Not in this change:** uploader/host/GUI side (P3/P4 of the milestone), the `'P'` wake, discovery,
`DATA_ACK_EVERY 64`, the V4.4 attempt logic, the 500 kbit/s-only rule — all unchanged.

**V4.6b — same version, rebuilt 2026-12-22 (no wire change).** `prog_rate_tick()` now **retries a rate
switch that failed** instead of giving up for ever. bxCAN enters init mode only after 11 recessive bits
and the wait is `ICAN_INAK_MS` = 20 ms, so a busy — or error-flagged — bus misses it; the old code had
already cleared the request and then also cleared `s_progOn`, which left the node on the **wrong** rate
until a power cycle: at 100 kbit/s when the wake failed (it could never join a 500 kbit/s batch), or at
500 kbit/s after APPLY / the 30 s window, where it error-flags every 100 kbit/s frame and answers nobody.
Bench 2026-12-22: after a V4.4 upload the node no longer answered the V4.6 `'S'` trio *nor* a targeted
PING at 100 kbit/s. Covered by `tests/proto_v46_test.c` W12 (228 checks).
Image: `firmware_4/out/lcdnode-full-v4.6.bin` 54 740 B, SHA-256
`665B962364303141C942D49B9955E165C75D7BF898E23744DEDA58FFF62B6441`; FLASH 46 548 B / 55 KB (82.65 %),
RAM 13 392 B / 20 KB (65.39 %).

**V4.6c — same version, rebuilt 2026-12-22 15:06 (no wire change): the 100 kbit/s row of the rate table was
one tq too long.** `s_rates[]` (`app/ican.c`) had `{ 36, 7, 1, 100 }` = 1 sync + 8 tq (TS1) + 2 tq (TS2) =
**11 tq → 90.909 kbit/s**, 9 % off. The boot path (`ICAN_Init`, `:501-504`) writes TS1 = 6 by hand and is
exact (`1+7+2 = 10 tq` → 100.000 kbit/s), so the node always worked after a power cycle — and then went
deaf the moment it "returned to the field rate": `back_to_field_rate()` → `request_rate(100)` →
`ICAN_SetRate(100)` programmed 90.9 kbit/s and the 100 kbit/s dongle could no longer reach it. Measured
2026-12-22 on the bench node: after every V4.6 batch it answered nothing at 100 kbit/s *nor* at 500 (it
was no longer at 500 either), `REC = 135`, LEC 4, error-passive; the console `B` sweep (`ICAN_SetBitrate(36)`
= TS1 6) ended with the node answering again at once, and reply `K` showed the cell healthy (loopback ok,
TX ok, `frames received = 0`). This is also the real cause of the V4.6b bench note "after a V4.4 upload the
node no longer answered the 'S' trio nor a targeted PING at 100 kbit/s": the switch did not **fail** (so
the V4.6b retry could never help) — it succeeded with the wrong timing.

Row changed: `{ 36, 7, 1, 100 }` → `{ 36, 6, 1, 100 }`. Image: `firmware_4/out/lcdnode-full-v4.6.bin`
54 740 B, SHA-256 `31F168C06C5CC1835CC9BD6AF12FC07C4E52DD9AF72DEE9DB8D8D0F2437CE972`;
FLASH 46 548 B / 55 KB (82.65 %), RAM 13 392 B / 20 KB (65.39 %) — sizes unchanged.

---

# V4.5 — field rate (100 kbit/s) + programming-mode switch, complete UID in discovery (wire change)

**Date:** 2026-12-21. **Basis:** bench: the nodes did not answer at 100 kbit/s (the 500 kbit/s build pins the
cell at boot) and the discovery answer carried only 10 of the 12 UID bytes.

`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 5`. **Wire change (additive)**: discovery answer frame `0x83`;
service request `'P'` on `0x7E0`. IDENT `d3 = 0x05`, doctor `04 05`. Parent: V4.4.

| # | file | change | why |
|---|---|---|---|
| 1 | `app/proto.h` | `DISC_ANS2 0x83`, `PROG_CHAR 0x50` | the V4.5 constants |
| 2 | `app/proto.c` | `discovery_tick()`: **three** answer frames per node, 3 ms apart — `0x81 = uid[0..5]`, `0x82 = uid[6..9]+floor+flags` (unchanged), `0x83 = uid[6..11]` | `0x81 + 0x83` are the full 96-bit UID (same split as UID_LO / UID_HI); old hosts keep working on `0x81/0x82` |
| 3 | `app/proto.c` | service request on `0x7E0`: `d0 'P'`, `d1..d4` = node tag (uid[0..3] LE, 0 = nobody) → answer `'P' 0 <rate LE>` at the rate it is leaving, cell switched to 500 kbit/s 6 ms later (`request_rate` → `prog_rate_tick`) | the node runs at 100 kbit/s and a session is only allowed at 500 (`session_net_ok`) |
| 4 | `app/proto.c` | return to 100 kbit/s: after `OP_APPLY`, on session expiry (`session_tick`), and `PROG_IDLE_MS` (30 s) after the last valid frame (`s_progUntil` refreshed in `PROTO_OnFrame`) | a node left at 500 after an abandoned upload would be deaf to the lift |
| 5 | build | the production image is built **without** `CAN_RATE_KBPS=500` → boots at 100 kbit/s: `firmware_4/out/lcdnode-full-v4.5.bin` 53 524 B, FLASH 45 332 B (80.5 %), RAM 13 344 B | field rate = iCan 100 kbit/s |
| 6 | `tools/lcd-can-identify.js` | runs at 100 kbit/s, groups a node's answers as one time-cluster (30 ms), reads `0x83` → 24-hex UID; old firmware → 20 hex + "(old firmware)" | multi-round discovery for up to 64 nodes (new since V4.4) |
| 7 | `tools/lcd-can-v44-upload.js` | `wakeBatch()` once before the first session: **fresh connection** at 100 (`reconnectAt(100)`, this dongle does not always honour an in-place rate change), one `'P'`+tag per node of the batch, **fresh connection** at 500, a targeted PING per node (`onProgBus()`); an applied node is put back on the programming bus (`reWakeApplied()`) while nodes remain; mixed pair → wait 31 s for the window to expire | the pair must be single-rate: a node still at 100 kbit/s error-flags the 500 kbit/s frames. `s_progUntil` is refreshed by ANY 500 kbit/s frame, so the window stays open for the whole batch; the last node returns to 100 on APPLY |
| 8 | `tools/lcd-v36-upload-server.ps1`, `Lcd_node_gui/index.html` | `/identify` default 100 kbit/s; `NODE` parsing accepts 20 or 24 hex | the scan runs at the field rate |

---

# V4.4 — identified attempts: BEGIN2 id, END2 0x0E, ABORT2 0x0F, status 6/7/8 (wire change)

**Date:** 2026-12-21. **Basis:** the V4.4 S-B1 final safety correction (read-only design report).
**Stage:** S-B1 — firmware plus the new host modules/uploader and their offline tests. The legacy uploader
(`tools/lcd-can-v36-upload.js` is **not** touched), the GUI `#v36up` window, the port-8092 server and the
dongle are unchanged.

`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 4`. **Wire change**: IDENT `d3 = 0x04`, doctor `04 04`, banner
`LCD node V4.4 alive`. Parent: V4.3.

| # | file | change | why |
|---|---|---|---|
| 1 | `app/proto.h` | `OP_END2 0x0E`, `OP_ABORT2 0x0F`, `NAK_ATTEMPT 14`, `STS_PROGRESS 5`, `STS_PROGRESS_ID 6`, `STS_END2_OK 7`, `STS_END2_FAIL 8` | the S-B1 D1–D4 constants and the exact layouts (comment block) |
| 2 | `app/proto.c` | RAM-only `s_attId` / `s_attHigh` / `s_attFailed` + `att_locked()` (`s_xferOn && s_attId != 0`) | the identified attempt is owned by its attempt id, not by the carrier |
| 3 | `app/proto.c` | `OP_BEGIN2`: `d6..d7` = 16-bit attempt id. Duplicate of the open attempt (same id, kind, length) = NO-OP ACK 0; any other id / a failed attempt / an id `<= s_attHigh` = NAK 14; serial BEGIN2 with an id = NAK 14; id 0 keeps V4.3 byte for byte | a BEGIN2 retry can no longer destroy an upload; an accepted id is never reused |
| 4 | `app/proto.c` | `att_locked()` guards: `OP_BEGIN`, `OP_BEGIN2` id 0, `OP_END`, `OP_ABORT`, `OP_APPLY` → **NAK 14 before any `STORE_*` call or state change** (`OP_READ` was already refused by `s_xferOn`) | legacy commands can no longer abort / commit / wipe an identified attempt |
| 5 | `app/proto.c` | `OP_END2` 0x0E: `d1..d4` CRC-32 LE, `d5..d6` attempt id LE, `d7` sid; the full id is checked **before** `STORE_SetExpectedCrc`/`STORE_End`. Answer = `end2_answer()`: status **7** (ok) / **8** (fail): `d1` id_lo, `d2` id_hi, `d3` code, `d4..d7` tag LE — the id of the request is echoed | a delayed answer cannot authorise another object (status 7/8 + id + tag) |
| 6 | `app/proto.c` | a failed `STORE_End` in END2 sets `s_attFailed`, keeps `s_attId` and ownership: DATA → NAK 7, a second END2 → status 8 code 14, a duplicate BEGIN2 → NAK 14; only a matching `OP_ABORT2` (or expiry / E1 / own TARGET pre-emption) releases it | "failed" is a closed state, not a re-openable one |
| 7 | `app/proto.c` | `OP_ABORT2` 0x0F: `d1..d2` attempt id LE, `d3` sid; refuses wrong id / id 0 / wrong session before `STORE_Abort` | the only client command that may release an identified attempt |
| 8 | `app/proto.c` | `OP_PROGRESS` answers **status 6** while `s_attId != 0` (`d1` id_lo, `d2..d5` uploaded u32 LE, `d6` open, `d7` id_hi) and the unchanged **status 5** otherwise | full 16-bit attribution of a PROGRESS answer |
| 9 | `app/proto.c` | `s_attId` cleared at: END2 success, ABORT2, legacy BEGIN/BEGIN2/END/ABORT, a failed `STORE_Begin`, session expiry, E1 (`foreign_target_drop`), own TARGET pre-emption. `s_attHigh` is cleared **only** by a boot (`PROTO_Init`, which now resets the transfer state too); `op_needs_session` includes END2/ABORT2 | the boot-lifetime high-water is what makes an old id permanently stale |

| 10 | `app/app.h` | `APP_VERSION_MINOR` 3 → 4 + the V4.4 note above the kept V4.3 note | the version on the bus and the console |
| 11 | `tests/proto_v44_test.c` (new) + `tests/run-c-tests-qemu.ps1` | **147 checks** on the real `proto.c` + `ican_ring.c`: identified BEGIN2 + high-water, duplicate no-op after DATA, same id other kind/length, foreign ids, legacy BEGIN/BEGIN2(0)/END/ABORT/APPLY while locked, READ while locked, PROGRESS status 6 vs status 5, END2 wrong id / id 0 / wrong sid / success / duplicate / failed (failed = closed, ABORT2 releases, READ then allowed), ABORT2 cases, high-water across ABORT2 + expiry + E1 + TARGET pre-emption, legacy transfers unchanged, serial BEGIN2 with an id, the status 7/8 echo, and "a refusal never touches the store" on every path | the S-B1 firmware rules, executed |
| 12 | `tools/v44-core.js` (new) | frame builders, strict status-6 and status-7/8 parsers, `attributeProgress` (attributable / stale-id / legacy / regression / protocol / malformed), `attributeEnd2` (committed / failed / unknown / other-attempt / other-node / not-end2) | the host-side attribution rules, pure and testable |
| 13 | `tools/v44-attempt.js` (new) | the fail-closed counter `tools/out/v44-attempt.txt` (`format`,`series`,`provisioned_by/at`,`last`,`state=idle|allocating|recovery`), write-ahead `allocate` (temp + fsync + close + rename + read-back), `finish`, `markRecovery`, explicit `provision`/`retire` (need `--confirm`; a host with `v36-gen.txt` must retire), the shared `upload-lock.txt` lock | D5: never auto-provisioned, never wrapped, crash = RECOVERY REQUIRED |
| 14 | `tools/lcd-can-v44-upload.js` (new) | the V4.4 batch uploader: counter pre-flight before any socket, shared lock (kind `v44`), TARGET/UID session with the identity block checked, BEGIN2 + barrier PROGRESS (status 6 must echo the id, uploaded 0, open 0), ARM, windowed DATA driven by status 6, **END2 once** (status 7/8 only; no retry), ABORT2 only as explicit cleanup, APPLY only after a committed END2, sequential nodes (stop on failed/unknown), `--plan` | the S-B1 host half |
| 15 | `tools/uid-core.js` | `NAK.ATTEMPT 14`; `classifyAnswer` for status 6 (`progress-id`) and 7/8 (`end2`); status 5 and every legacy name unchanged | additive only |
| 16 | `work/v36/host/v44-core.test.js`, `v44-attempt.test.js`, `uid-core-v44.test.js` (new) | 56 + 44 + 16 checks: counter provisioning / retirement / corruption / missing / exhaustion / crash points / lock exclusion, status-5 and mismatched-status-6 handling, status-6 validation and monotonicity, END2 attribution incl. a delayed answer from a previous attempt, failure/UNKNOWN recovery, batch advancement and stop conditions | the host rules, executed offline |
| 17 | `VERSION.md` | this section | provenance |

## Verification (offline only)

- **Build** `& firmware_4\app\build.ps1 -Verbose2 -Define @('CAN_RATE_KBPS=500')` → FLASH **44 676 B** / 55 KB
  (79.33 %), RAM **13 336 B** / 20 KB (65.12 %); Mini-USB guard ok; merged image
  `out\lcdnode-full-v4.4.bin` **52 868 B**, SHA-256
  `E9BBBBBC5C2B0E2D1B39541AAB93AD9A6D90C4673D59927FF18798086268F63D`; `app\out\lcdnode.bin` 44 676 B,
  SHA-256 `2333FAEA616A44F7A3AAE51BEA6977EAE1345ADB00951971152B41A3796E9949`. A second build (without
  `-Verbose2`) produced the **same** image hash. No new compiler warning in `proto.c` (the warnings listed
  by `-Verbose2` are the pre-existing ones in `lcd.c`, `store.c`, `ican.c`, `menu.c`).
- **QEMU C tests** `firmware_4\tests\run-c-tests-qemu.ps1` → all **6** pass on mps2-an385:
  `can_ring_test` 56, `proto_session_test` 46, `session_expiry_test` 88, `proto_ping_test` 101,
  `proto_v43_test` 131, `proto_v44_test` **147** checks, 0 failures.
- **JavaScript** `node firmware_4\tests\session_data_model.js` → 237 checks, 0 failures (unchanged).
  `node work\v36\host\v44-core.test.js` 56, `v44-attempt.test.js` 44, `uid-core-v44.test.js` 16,
  and the existing mirrors `uid-core.test.js` 54, `ident.test.js` 59, `dataack.test.js` 27,
  `store_preflash.test.js` 104, `store_repair.test.js` 69, `can-data-diagnostic.test.js` 38 cases — all pass.
- **Not run to completion:** `work\v36\host\v36-upload.test.js` (the legacy uploader against its TCP mock)
  did not finish in this environment and was stopped. The legacy uploader and its code path are unchanged
  by V4.4 (no file of the legacy path is in the change list above).

## Not done in this stage

The image was **not** flashed and nothing was sent: no CAN frame, no serial/USB/NAND/dongle/server/network
activity. The **batch GUI is not implemented**: the `#v36up` window and the port-8092 server keep running
`lcd-can-v36-upload.js` only. The uploader already prints the line protocol a batch window needs
(`NODE <i>/<n> <uid> <pack> STATE ...`, `PROGRESS <i> <uid> <done>/<total> <pct> <pack>`,
`OBJECT <i> <uid> <k>/<m> kind= attempt=`, `RESULT: ...`, `RECOVERY REQUIRED ...`); a V4.4 batch route has to
be added beside `/upload` (new route names, a `v44` branch in `Complete-Run`, the same
`tools\out\upload-lock.txt` kind `v44`) without renaming or re-purposing the legacy routes.

## Compatibility

Legacy hosts (attempt id 0, `END 0x04`) are unchanged whenever no identified attempt is open. While one is
open they are refused with **NAK 14** instead of destroying it. A V4.2/V4.3 node fails closed: it has no
identity block / no status 6, so the host stops before the first DATA.

## Limits (unchanged)

`DATA` carries no attempt id (six payload bytes); no proven dongle queue-drain boundary; status 6 has no
nonce (attribution, not freshness); the counter file is excluded from backups (a restore means: retire the
series) and the durability of the Windows directory entry of its rename is not guaranteed by Node's API.

---


# V4.3 — response identity, addressed-node silence, TARGET hand-over (wire change)

**Date:** 2026-12-20. **Specification:** `work/v36/V43_BATCH_UPLOAD_NODE_IDENTITY_DESIGN.md` (rev 3).
**Stage:** S-A — firmware only. The host uploader, the GUI / port 8092 server, the legacy tools and the
ESP32 dongle are **not** touched by this stage.

`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 3`. **First wire change since V3.3**: IDENT `d3 = 0x03`,
doctor `04 03`, banner `LCD node V4.3 alive`. Parent: V4.2.

| # | file | change | why |
|---|---|---|---|
| 1 | `app/proto.h` | `ACK_ID_OP 2`, `ACK_ID_FLOOR 3`, `ACK_ID_TAG 4`, `OP_TAG_LEN 4` | the layout constants of the identity block and of the PING / PROGRESS target tag (§4.1) |
| 2 | `app/proto.c` | `ack_for(op, status, detail)` replaces `ack(status, detail)`: **every** status-0 (ACK), status-1 (NAK) and status-0x8B (session) answer carries `d2` = answered opcode, `d3` = floor_base, `d4..d7` = `UID_Tag()` little-endian. All 42 call sites pass the opcode of the request they answer. Status 2 (IDENT), 3 (READ data) and 5 (PROGRESS) are unchanged (status 5 keeps `d7 = 0`) | a batch host cannot tell which node - or which request - an answer belongs to otherwise (§2.5) |
| 3 | `app/proto.c` | the deferred answers name what they belong to: the READ completion (`read_tick()`) = `OP_READ`; the deferred session answers (`PROTO_ServiceSession()`) = the UID half that **completed** the pair (`Session.opDone`, recorded when `uidHave` reaches 3: `0x0C` or `0x0D`) | the two status answers with no request in scope (§4.1) |
| 4 | `app/proto.c` | **S1**: `op_needs_session()` + a gate at the top of `handle_frame()` - on **CAN** a node with no live session answers **nothing** to BEGIN, BEGIN2, DATA, END, APPLY, READ, ABORT, ARM and to an unknown opcode. The UART / Mini-USB carriers keep every old answer (NAK 10 / NAK 7 / NAK 1) | every node on the bus used to answer every upload frame; two nodes' answers collide on `0x2A1` and destroy each other (§2.2, §2.3) |
| 5 | `app/proto.c` | targeted `PING` (`d1..d4` = tag LE; 0 = broadcast, as before) and targeted `PROGRESS` (tag **and** live session on CAN; broadcast = live session only). CAN only | one PING / PROGRESS, one answer (§4.2, §4.2.1) |
| 6 | `app/proto.c` | a TARGET for **another** tag (E1, CAN only) drops this node's session and its CAN-owned transfer (`foreign_target_drop()`), but only when the frame is valid: rate 500, sid != 0, `GEN_Usable && GEN_Newer(gen, s_lastGen)`. `s_lastGen` is never changed by a foreign TARGET; the frame is never answered | a second node's session stayed alive and accepted the next node's stream (§2.4) |
| 7 | `app/proto.c` | `s_gapGate = 0` in `OP_BEGIN2` — the **only** new clearing site. `OP_BEGIN`, a failed `STORE_Begin` and the E1 clean-up (`foreign_target_drop`) clear the gate as before / as §4.4 requires; **`END`, `ABORT` and session expiry still do not clear it** (§4.2.1) | BEGIN2 kept a gate armed from a previous transfer, so a duplicate frame was answered NAK 9 (§4.2.1) |
| 8 | `app/proto.c` | an `ID_UP` frame whose DLC is not 8 is rejected in `PROTO_OnFrame()` before any payload byte is read | `handle_frame()` reads d1..d7, and `ican.c` copies all eight bytes out of the mailbox whatever the DLC says |
| 9 | `app/app.h` | `APP_VERSION_MINOR` 2 → 3 + the V4.3 note above the kept V4.2 note | the version on the bus and the console |
| 10 | `tests/proto_v43_test.c` (new) + `tests/run-c-tests-qemu.ps1` | 131 checks on the REAL `proto.c` + `ican_ring.c`: identity block, deferred opcodes, S1 silence, targeted PING / PROGRESS, PROGRESS read-only, BEGIN2 gate, E1 (valid / stale / equal / gen 0 / sid 0 / wrong rate / serial), DLC, the serial carrier and the single-node regression (R9b: the gate is armed before the expiry; R13 / R14: the next BEGIN and the next BEGIN2 each start with the gate cleared) | the V4.3 rules, executed |
| 11 | `tests/proto_ping_test.c` | the four `ICAN_*` stubs the test had never needed (`ICAN_RingStats`, `ICAN_TxWaitMax`, `ICAN_RxIrqSeen`, `ICAN_RxByPollSeen`), and test 7 now expects the V4.3 silence for an unknown opcode | the test no longer linked against V4.2's `proto.c`; its old NAK 1 expectation is exactly what S1 removes |
| 12 | `tests/session_data_model.js` | the model gains the opcode / floor / tag on every answer, `begin2()`, `ping()`, `progress()`, `foreignDrop()`, `dlcOk()`; the V4.2 cases that expected NAK 10 / NAK 11 / NAK 1 from a CAN node without a session now expect silence; a new V4.3 section, including the gate lifecycle: `END`, `ABORT` and session expiry leave `s_gapGate` armed, `OP_BEGIN`, `OP_BEGIN2` and a failed `STORE_Begin` clear it | the model must say what the C says; the expiry rule is not observable on the wire, so the model is where it is asserted |
| 13 | `VERSION.md` | this section | provenance |

## Verification (offline only)

- `firmware_4\tests\run-c-tests-qemu.ps1` → **all 5 C programs pass on mps2-an385**: `can_ring_test` 56,
  `proto_session_test` 46, `session_expiry_test` 88, `proto_ping_test` 101, `proto_v43_test` 131 checks,
  0 failures each. `proto_ping_test` and `proto_v43_test` run the real `proto.c` + `ican_ring.c`. The
  `s_gapGate` expiry rule itself is **not** observable in a black-box C test (the flag is file-static and
  has no wire echo): `proto_v43_test` proves the observable consequences (expiry closes the transfer,
  nothing is answered without a new session, the next BEGIN / BEGIN2 starts with the gate cleared), and
  the flag's own value on expiry is asserted in the model below.
- `firmware_4\tests\run-tests.ps1` → the 6 JavaScript mirrors pass (367 checks); the 3 C programs of that
  script were **not** run here (no host C compiler on this machine — the QEMU runner above is what runs them).
- `node firmware_4\tests\session_data_model.js` → 237 checks, 0 failures (includes: END, ABORT and session
  expiry leave `s_gapGate` armed; OP_BEGIN, OP_BEGIN2 and a failed `STORE_Begin` clear it).

## Not done in this stage

The firmware image was **not** built or flashed, no CAN frame was transmitted, no serial/USB/NAND/dongle
activity took place, and no host, GUI, server or dongle file was touched. E1 / E2 remain **unproven** until
a two-board bench test (§4.4). The host-side safe transmission boundary of §4.3a is unchanged and is not
solved by this image.

## Compatibility

Old hosts read `d0` / `d1` only and are unaffected by the identity block. A host that expects a `NAK 10` /
`NAK 11` from a node it is not talking to now sees **silence** on CAN (the serial carriers are unchanged).

---

# V4.2 — fewer answers per upload, and a way to read the CAN health counters (no wire change)

**Date:** 2026-12-15. **Basis:** `work/v36/CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md` §7 (reply reduction) and
its addendum §11.3 R1 (counter exposure). **Full report:** `work/v36/V42_RELEASE_REPORT.md`.

`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 2`. **No wire change**: no id, opcode, status byte, payload, rate
or NAND format moved. IDENT `d3 = 0x02`, doctor `04 02`, banner `LCD node V4.2 alive`. Parent: V4.1 (FIFO0
snapshot drain; `work/v36/FIFO0_SNAPSHOT_DRAIN_FIX_REPORT.md` — VERSION.md had no V4.1 section, the V4.1 note
lives in `app/app.h`).

| # | file | change | why |
|---|---|---|---|
| 1 | `app/proto.c` | `DATA_ACK_EVERY 64u`: the periodic DATA progress ack is sent every 64 accepted frames again (it was 16) | audit §7: at 16 the progress ack alone was 14 375 of the node's ~33 500 answers for the 1.38 MB pack, and every answer costs one of the three bxCAN mailboxes plus an 8-byte frame on a bus the host is already filling. 64 is the value both host senders were written against (`tools\lcd-upload-uart.ps1:300` waits for one ack per 64-frame block; `tools\lcd-upload.js:254` notes "the firmware now acks every 64"), and the CAN uploader (`tools\lcd-can-v36-upload.js`) never waits on a progress ack at all |
| 2 | `app/proto.c` | `DATA_NAK_EVERY 64u` + `data_nak_due()`: a DATA frame refused for a **persistent** reason (no live session, not the owner, no transfer open) is still answered at once, then at most once every 64 refused frames. An accepted DATA frame, BEGIN/BEGIN2, END, ABORT, a pre-empting TARGET and session expiry reset the count. **CAN only** - the UART/Mini-USB carriers answer every frame as before | audit §Q6/§Q12: a dead session was answered one NAK per frame - 12 NAKs per 12-frame burst, the "NAK storm", the largest reply load the firmware can produce. The immediate failures (`STORE_Begin`, `STORE_Data`) are not rate-limited |
| 3 | `app/proto.c` | console key `I`: one line `can: txnom=… fovr=… ldata=… lctl=… over=… txwmax=… irq=… polldrn=…`, built from `ICAN_RingStats()` + `ICAN_TxWaitMax()` + `ICAN_RxIrqSeen()` / `ICAN_RxByPollSeen()` | audit §11.3 R1: those counters are kept in RAM in every build (`ican.c`, `ican_ring.c`) but were printed only by a `DIAG_TRACE` build, whose per-frame `[RX]`/`[DISP]` records are what breaks a full-size upload. One line per key press; no new RAM, no ISR work, no bus traffic; `UART_Debug*` is muted while an upload is open in production (same as `Q`), a DIAG build answers at any time |
| 4 | `app/app.h` | `APP_VERSION_MINOR` 1 → 2 + the V4.2 note above the kept V4.1 note | the version on the bus and the console |
| 5 | `tests/session_data_model.js` | mirror of 1 and 2 (`DATA_ACK_EVERY`/`DATA_NAK_EVERY`, `nakDue`), the 16-frame test replaced by a 63/64/128-frame test, 4 new refusal-limit blocks | the model must say what the C says |
| 6 | `docs/lcd-node-protocol.md` | new §4.8: the `I` key and its eight tokens | operator contract for the key |
| 7 | `VERSION.md` | this section | provenance |

## Builds

```
& firmware_4\app\build.ps1 -Define @('CAN_RATE_KBPS=500')     # production, bench rate -> out\lcdnode-full-v4.2.bin
& firmware_4\app\build.ps1                                   # 100 kbit/s variant
```

| configuration | FLASH | RAM | merged 500 kbit/s image | SHA-256 |
|---|---|---|---|---|
| production `ENABLE_MINI_USB=0`, `CAN_RATE_KBPS=500` | 43 632 B | 13 328 B | `out\lcdnode-full-v4.2.bin` 51 824 B (log: `out\build-v42-prod.txt`) | `19F2212AC0D87ACF4FF88F170B24E135E1322398D45ACFB985AF51DE9B93B860` |

Against V4.1 (`out\lcdnode-full-v4.1.bin` 51 348 B, `88B56997…388969`, FLASH 43 156 B, RAM 13 328 B): FLASH
+476 B (the four counter getters that `--gc-sections` used to drop, the `data_nak_due()` helper, the `I` key's
strings), RAM unchanged. `out\lcdnode-full-v4.1.bin` is left in place.

## Verification

- build: no error, Mini-USB guard ok (no USB/MSC/DISK symbol, `USB_LP_CAN1_RX0_IRQHandler` + `fifo_drain`
  present); the banner's `movs r0,#4` / `movs r0,#2` pair before the two `UART_DebugNum` calls and the IDENT
  handler carry 4.2; `data_nak_due()` disassembles to `cmp #64 / it cs / movcs #0` + the `clz` zero test;
  the getters have real addresses in the map (`ICAN_RingStats` `0x08009430`, `ICAN_TxWaitMax` `0x08009484`,
  `ican_ring_lost_*` `0x080099b8…`), the counters keep their `.bss` slots.
- tests: `tests\run-tests.ps1` -> all 6 JavaScript mirrors pass (367 checks); `tests\session_data_model.js`
  -> 150 checks, 0 failures. The 3 C tests were not run (no host C compiler on this machine).

## Not done in this step

Nothing was flashed; no CAN frame was transmitted; no host change was made (the host half of the audit -
`--burst/--gap` forwarding, the dongle `Y` counters in `dongleReport()` - is still open and independent of
this image).

---

# V4.0 — ENABLE_MINI_USB: the Mini-USB port is a compile-time option (OFF in production)

**Date:** 2026-12-16. **Full report:** `work/v36/MINI_USB_DISABLE_AUDIT.md`.

The Mini-USB port (CDC console + USB Mass Storage on a FAT12 volume in the NAND: `usb.c`, `msc.c`,
`disk.c`) is no longer part of the production execution path. One switch decides it, `ENABLE_MINI_USB`
in `app.h`, **default 0**. No wire change: no id, opcode, status byte, payload, CAN timing, FIFO0 rule or
ring-buffer policy moved.

| # | file | change |
|---|---|---|
| 1 | `app/app.h` | `ENABLE_MINI_USB` defined here, default **0** (block at the top of the file) |
| 2 | `app/build.ps1` | passes `-DENABLE_MINI_USB=0` on every build that does not name the switch (the compiler line in `out/build.txt` shows it), leaves `usb.c`/`msc.c`/`disk.c` out of the link when it is 0, and after the link **fails the build** if the map still carries a USB/MSC/DISK symbol or has lost `USB_LP_CAN1_RX0_IRQHandler` / `fifo_drain` |
| 3 | `app/ican.c` | `USB_IrqHandler()` in the shared vector is inside `#if ENABLE_MINI_USB`; the vector name and `fifo_drain()` stay (the CAN receive path is byte-identical) |
| 4 | `app/main.c` | `USB_Init()` / `USB_IsUp()` / `USB_Poll()` / `DISK_Init()` / `DISK_DbgPrint()` only with the switch; otherwise the boot prints `usb: off (ENABLE_MINI_USB=0)` / `disk: off (ENABLE_MINI_USB=0) - no USB volume` |
| 5 | `app/proto.c` | `USB_WriteAll()` in `send_frame()`, the USB ring drain in `PROTO_Poll()`, `USB_SendStr("U OK")` and `USB_DbgPrint()` (console `Q`) inside `#if ENABLE_MINI_USB` - the 50 ms USB wait does not exist in production |
| 6 | `app/uart.c` | `UART_Debug*` mirrors to `USB_SendStr`/`USB_SendNum` only with the switch |
| 7 | `app/lcd.c` | the two `USB_SendStr` console lines (`slow-mode done`, `pattern ok`) only with the switch |
| 8 | `app/layout.c` | `DISK_PaintBackground()` (BGn.BIN from the USB volume) only with the switch; the stored BGD1 path is unchanged |
| 9 | `app/board.h` | the Mini-USB pins are now in the pin-out: `PIN_USB_DM` 11 (PA11, pin 44), `PIN_USB_DP` 12 (PA12, pin 45) - netlist `USB_DM`/`USB_DP`, `docs\hw\pinout-hardware-vs-firmware.md` §2.3 |
| 10 | `app/usb.c` | uses `PIN_USB_DM`/`PIN_USB_DP` for the CRH fields instead of literals 11/12 (same bits; the ENABLE_MINI_USB=1 build is byte-identical to the previous production image) |

## Builds

```
& firmware_4\app\build.ps1 -Define @('CAN_RATE_KBPS=500')                        # production, ENABLE_MINI_USB=0 by default
& firmware_4\app\build.ps1 -Define @('ENABLE_MINI_USB=1','CAN_RATE_KBPS=500')    # legacy USB image
```

| configuration | FLASH | RAM | merged 500 kbit/s image | SHA-256 |
|---|---|---|---|---|
| production `ENABLE_MINI_USB=0` | 43 144 B | 13 328 B | `out\lcdnode-full-v4.0.bin` 51 336 B (also `-nousb-500k`) | `28619F7C5C8561E9F25DE74768FEE65AE652D1B63B64BF34D178A02BA2F5A8E2` |
| legacy `ENABLE_MINI_USB=1` | 51 432 B | 17 720 B | `out\lcdnode-full-v4.0-usb-500k.bin` 59 624 B | `4E1CE9D39A0841392200A4C8BC58B635B188AAF920288887B84FC0A9EEF9F2D1` |

The legacy number is the production image of the earlier V4.0 entries below, byte for byte: switching the
port back on changes nothing, and the switch costs 8 288 B of flash and 4 392 B of RAM.

---

# V4.0 — the `firmware_4/` tree numbered 4.0 (version bump only)

`APP_VERSION_MAJOR 4`, `APP_VERSION_MINOR 0`. **No wire change**: no id, opcode, status byte or payload moved.

## What changed relative to V3.6

| # | file | change | why |
|---|---|---|---|
| 1 | `app/app.h` | `APP_VERSION_MAJOR` 3 → 4, `APP_VERSION_MINOR` 6 → 0 (plus a V4.0 note above the kept V3.6 note) | the tree lives in `firmware_4/`; a node carrying it must say 4.0 on the bus and on the console: **IDENT `d3 = 0x00`**, doctor `04 00`, banner `LCD node V4.0 alive` |
| 2 | `VERSION.md` | this section | provenance |
| 3 | `app/uart.c` | the three `if (PROTO_IsBusy()) return;` console mutes (`UART_Debug`, `UART_DebugNum`, `UART_DebugHex`) are wrapped in `#ifndef DIAG_TRACE` | **DIAG builds only**: `PROTO_IsBusy()` is true for the whole transfer, so the `[RX]` / `[DISP]` / `[DIAG]` / `[TX]` trace of an upload was muted (measured 2026-12-16, `C:\Temp\com5_log90.txt`). The production build compiles the guard exactly as before — `out\lcdnode-full-v4.0.bin` rebuilds to the same SHA-256 `4E1CE9D3…F2D1` |

`app/app.h` is the only firmware file changed **for the wire/production build** (`uart.c` differs only inside
`#ifndef DIAG_TRACE`, which a normal build does not take). Behaviour, frames, ids, opcodes, status bytes, the 500 kbit/s
programming-link rule, UID authentication, the generation window, `SESSION_MS` and D1/D2/D3 are exactly V3.6.
`firmware_4/out/` now holds the **500 kbit/s** merged image of this version (the bench node's rate); the old
V3.6 images were removed from that folder.

## Builds

```
# the image placed in firmware_4/out for the bench node (500 kbit/s, boot + app merged)
& firmware_4\app\build.ps1 -Define @('CAN_RATE_KBPS=500')     # -> out\lcdnode-full-v4.0.bin / .hex
# 100 kbit/s variant (field rate)
& firmware_4\app\build.ps1
```

`build.ps1` names the merged image from `APP_VERSION_MAJOR/MINOR`, so the artefact name follows the version.
The V3.6 sources are archived in `versions/v3.6/` (taken before this bump, per `versions/README.md`).

## Bench diagnostic builds (not releases)

Built with `& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')`, then copied aside
(the build itself always writes `out\lcdnode-full-v4.0.bin`):

| image in `firmware_4/out/` | bytes | SHA-256 | note |
|---|---|---|---|
| `lcdnode-full-v4.0-diag-500k.bin` | 62 572 | `CDEDF8EA427BB5814567EE3BBB5F47D13E88BBA5A164D71EBA1F06F87AB67023` | `DIAG_TRACE` only; the trace is muted while `PROTO_IsBusy()` (upload open) |
| `lcdnode-full-v4.0-diag2-500k.bin` | 62 548 | `1D9C9DDED877DD3B39D9D72F79529AEECA5737B3E50B96B8B699C4DA1BD928E2` | same + `uart.c` `#ifndef DIAG_TRACE` (change 3 above): `[RX]`/`[DISP]`/`[DIAG]`/`[TX]` kept on during an upload |

Never flash either as a release: the instrumentation is bench-only and the console traffic slows the main loop.

## Not done in this step

Nothing was flashed; no CAN frame was transmitted; the duplicate-PING investigation stays open (V3.7 was not
created — see `work/v37/V37_RELEASE_REPORT.md`).

---

# V3.6 — clean development baseline

`APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 6`. **No wire change**: no id, opcode, status byte or payload moved.

## What this tree is

A **straight copy of `firmware_3/` (V3.5)**, taken with `robocopy /E` excluding `out/`, `obj/` and the
`vendor-cmsis` junction (which `app\build.ps1` re-creates through `link-cmsis.ps1`).
The copy was proven byte-identical before being touched: 73 files, 0 differences, 0 extra, 0 missing
(`work/v36/V36_BASELINE_REPORT.md` §2 records the manifest method and the hashes).

## What changed relative to V3.5

| # | file | change | why |
|---|---|---|---|
| 1 | `app/app.h` | `APP_VERSION_MINOR` 5 → 6, plus the V3.6 note above the kept V3.5 note | the tree must be tellable apart from V3.5 on the bus: **IDENT `d3 = 0x06`**, doctor `03 06`. This is the *only* firmware change |
| 2 | `app/build.ps1` | **define auditing**: every `-D` name must be a legal identifier *and* referenced in `app\*.c|*.h`, else the build stops before compiling; the full compiler `argv` is written to `out\build.txt` | removes the "silently ignored define" class of error (V3.5 once produced three identical images from one mis-quoted list), and makes `CAN_RATE_KBPS` verifiable from evidence |
| 3 | `VERSION.md` | this section | provenance |

Nothing else differs. Verified by manifest diff against `firmware_3/`: only `app/app.h`, `app/build.ps1`
and `VERSION.md` changed.

## What is deliberately preserved (V3.6 == V3.5 behaviour)

* the 500 kbit/s programming-link rule (`CAN_PROG_KBPS 500`, `session_net_ok()`), refused at any other rate;
* 96-bit UID authentication (`TARGET` → `SES_UID` → `UID_LO`/`UID_HI` → `SES_ACCEPT`) and the generation
  window/persistence (`gen.h`, `CFG_SetGen`);
* `SESSION_MS 5000`, the `session_alive()`/`session_touch()`/`session_drop()` state machine and every NAK code;
* **D1** (the pending session is serviced where the frames are drained), **D2** (the ring's overflow policy
  classifies control frames), **D3** (FOVR0 and the loss counters);
* every CAN id, frame layout, opcode, status byte and timing constant;
* no UART/hybrid session path and no firmware-update functionality were added.

## Builds

```
& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1')                        # 100 kbit/s diagnostic
& firmware_4\app\build.ps1 -Define @('DIAG_TRACE=1','CAN_RATE_KBPS=500')    # 500 kbit/s diagnostic
```

`build.ps1` must be called **directly with an array** (a `powershell -File … -Define A,B` call collapses the
list into one token). The build now refuses an unknown define instead of ignoring it.

## Not done in this step

Nothing was flashed. No CAN frame was transmitted. No NAND was written. `firmware/`, `firmware_2/` and
`firmware_3/` are untouched.

---

# V3.5 — self-healing CAN (bench build)

`APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 5`. **No wire change**: no id, opcode, status byte or payload moved.

## What changed

| # | file | change | why |
|---|---|---|---|
| 1 | `app/ican.c`, `app/ican.h` | new `ICAN_EnsureReady()`, called from `ICAN_Service()` every pass | a failed init transition was **permanent**: the cell stayed in init mode (neither ACK nor TX) until a power cycle. Now retried every `ICAN_RETRY_MS` (500 ms) and it recovers when the bus falls idle |
| 2 | `app/ican.c` | `CAN_ONE_SHOT_TX` (default 1) → `MCR.NART` | auto-retransmit lets one un-acknowledged frame hold a mailbox **and the bus** for ever, which kept a two-node bench mutually deaf. One-shot still retries after lost arbitration; only the error path changes |
| 3 | `app/proto.c` | `CAN_BENCH_BEACON` (DIAG builds only) → 0x0B0 once a second | the node said nothing spontaneously on the bus, so "not transmitting" and "not receiving" looked identical |

## Builds (all three verified by strings/symbols inside the produced binary)

| image | app | merged | note |
|---|---|---|---|
| `lcdnode-v3.5-release-100k-full.bin` | 50 160 B | 58 352 B | field build, no beacon |
| `lcdnode-v3.5-diag-beacon-100k-full.bin` | 53 240 B | 61 432 B | DIAG + 1 Hz 0x0B0 beacon |
| `lcdnode-v3.5-diag-beacon-500k-full.bin` | 53 540 B | 61 732 B | same at 500 kbit/s (`CAN_RATE_KBPS=500`) |

Build note: `build.ps1` must be called **directly** with an array —
`& build.ps1 -Define @('DIAG_TRACE=1','CAN_BENCH_BEACON=1')`. Calling it as
`powershell -File build.ps1 -Define A,B` hands the whole comma list over as ONE string, so only the first
name is defined; that mistake produced three identical images during this session.

Full details, evidence and the flash/verification procedure: `work/v35/V35_FIRMWARE_AUDIT.md`.

---

# V3.4 — version identity and source baseline


## What this tree is

A **development candidate**, created as a straight copy of `firmware_2/` (V3.3) and then modified to correct
exactly two defects. `firmware/` (V2.56) and `firmware_2/` (V3.3) are untouched and byte-identical to what
they were before this work started.

## Source baseline (what was copied)

| item | value |
|---|---|
| source tree | `landing_node_LCD/firmware_2/` |
| declared version in the baseline | `APP_VERSION_MAJOR 3`, `APP_VERSION_MINOR 3` (V3.3) |
| repo git HEAD at the time of the copy | `54daf2cc980cd88e3199c39e6a422f9ac7941874` |
| working-tree state of the baseline | **dirty** — 11 paths differ from HEAD (see below) |
| V3.3 build | FLASH 49 308 B / 55 KB (87.55 %), RAM 17 456 B / 20 KB (85.23 %) |

The baseline was **not** a clean commit. `git status --short` on `firmware_2/` at copy time reported:

```
 M firmware_2/app/app.h          M firmware_2/app/main.c        ?? firmware_2/app/ican_ring.c
 M firmware_2/app/build.ps1      M firmware_2/app/proto.c       ?? firmware_2/app/ican_ring.h
 M firmware_2/app/ican.c         M firmware_2/app/proto.h       ?? firmware_2/docs/stage3-uid-confirm-diagnosis.md
 M firmware_2/app/ican.h                                        ?? firmware_2/tests/
```

That matters for bench identity: **the V3.3 image on the bench cannot be reproduced from a commit alone.**
It has to be reproduced from this tree. SHA256 of the files V3.4 changes, as copied:

```
app/app.h         ca9eb9361bc32ded…   app/ican.c        31efcee1f04271fa…
app/ican_ring.c   5e98aaa1d1846c73…   app/ican_ring.h   6c0d440ad311b38a…
app/ican.h        b9489216c815c912…   app/main.c        1bc648fc401411f1…
app/proto.c       9d8fe1d199ff2a50…   app/proto.h       67b0d360e142d0d1…
tests/can_ring_test.c 1f7699bda1161da5…
```

(These are the V3.3 hashes. `V34_IMPLEMENTATION_REPORT.md` §2 lists the hashes after the change.)

## What V3.4 changes

| file | change |
|---|---|
| `app/app.h` | `APP_VERSION_MINOR` 3 → 4, and the version comment |
| `app/proto.c` | **D1**: `PROTO_ServiceSession()` is called at the end of `PROTO_PollCan()`; **D3**: eight session counters + a DIAG state-change line |
| `app/main.c` | **D1**: the call site at the old `main.c:593` is removed (one owner for one transition) |
| `app/ican_ring.c` | **D2**: the full-queue policy classifies the arriving frame (bulk DATA vs session control vs other) and counts each outcome separately |
| `app/ican_ring.h` | **D2**: the policy documentation, the classifier, three separate loss counters |
| `app/ican.c` | **D3**: FOVR0 overrun counter, TX-no-mailbox counter (both always compiled), `ICAN_RingStats()`, richer DIAG dump |
| `app/ican.h` | the `ICAN_RingStats()` declaration |
| `tests/can_ring_test.c` | cases 5–10 (the file had cases 1–4 and **no `main()`**: it had never been runnable) |
| `tests/proto_session_test.c` | new: the session-servicing model, nine scenarios |
| `tests/run-tests.ps1` | new: builds and runs both on a host compiler, and runs the JS mirrors |
| `tests/model/ring_model.js`, `tests/model/session_model.js` | new: executable mirrors of the same two policies |
| `docs/` `README.md` `milestone_*.md` | copied unchanged |

No protocol constant, CAN id, frame layout, payload length, opcode, status value or timing rule is changed.

## How the version appears on the wire

Both numbers come from `app/app.h` only (`MAP_InfoLine()` and the boot banner derive their text from them):

* **IDENT** (0x2A1 answer to `OP_PING`): `d3` carries the **minor** → `0x04`.
* **doctor** (0x7E0 `'N'` answer to FIND): `d2` = major, `d3` = minor → `03 04`.

So a V3.4 image is distinguishable from V3.3 (`03 03`) on the bus without a console.

## Builds

```
powershell -File firmware_3\app\build.ps1                    # release
powershell -File firmware_3\app\build.ps1 -Verbose2 `
           -Define DIAG_TRACE=1 DBG_UART=1                   # diagnostic
```

`build.ps1` finds the toolchain itself (`<repo>/tools/gcc-arm/…/bin/arm-none-eabi-gcc.exe`), re-creates the
`vendor-cmsis` junction when it is missing, and writes `firmware_3/out/build.txt`.

| build | FLASH | RAM | `lcdnode.bin` | full image |
|---|---|---|---|---|
| release | 49 616 B (88.10 %) | 17 480 B (85.35 %) | 49 616 B | `out/lcdnode-full-v3.4.bin` 57 808 B |
| DIAG | 52 556 B (93.32 %) | 17 688 B (86.37 %) | 52 556 B | — |

The DIAG build uses 2 940 B more flash and 208 B more RAM than the release build; that is the 16-entry
capture ring and the trace strings, and none of it is compiled into the release image.

## Tests

```
powershell -File firmware_3\tests\run-tests.ps1
```
