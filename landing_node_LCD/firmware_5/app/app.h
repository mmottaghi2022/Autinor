//
//  app.h -- shared types and the one place the wire formats are described.
//
//  The pack the designer emits (Lcd_node_gui, tools\lcd-pack-inspect.js) is the authority; this file
//  mirrors it byte for byte so the node parses exactly what the browser built.
//
#ifndef APP_H
#define APP_H

#include "board.h"

// --------------------------------------------------------- build options ---
/* ENABLE_MINI_USB -- the Mini-USB port: the CDC console and the USB Mass Storage volume
 * (usb.c + msc.c + disk.c; PA11 = D-, PA12 = D+ -- see board.h PIN_USB_DM/PIN_USB_DP and
 * docs\hw\pinout-hardware-vs-firmware.md §2.3).
 *
 *      0   PRODUCTION (default): the three USB-only sources are not compiled, USB_Init()/USB_Poll()/
 *          USB_IrqHandler() are not called, the shared USB_LP_CAN1_RX0 vector serves CAN1 RX0 only, and
 *          proto.c / uart.c / lcd.c never reach USB. No Mass Storage, no FAT volume on the NAND.
 *      1   the legacy build: the complete V2.1/V2.5 USB stack, exactly as before
 *          (build.ps1 -Define ENABLE_MINI_USB=1).
 *
 * build.ps1 passes -DENABLE_MINI_USB=0 explicitly on every production build (the compiler line is
 * recorded in out\build.txt) and leaves usb.c/msc.c/disk.c out of the link when it is 0, so a stray
 * USB_* reference fails to link instead of quietly bringing the port back. The USB sources stay in
 * the tree untouched and are rebuilt by the ENABLE_MINI_USB=1 configuration. */
#ifndef ENABLE_MINI_USB
#define ENABLE_MINI_USB     0
#endif

// ------------------------------------------------------------- constants ---
#define APP_VERSION_MAJOR   5
#define APP_VERSION_MINOR   1           /* V5.1 - THE ARROW MASK IS FITTED INTO ITS BOX, NOT STRETCHED (draw_arrow):
                                         *  the tighter axis decides the scale and the result is centred, so a
                                         *  square PNG in a 90x110 box keeps its aspect and a mask that is
                                         *  already the drawn size is blitted 1:1 (no upscale, no jaggies).
                                         *  2026-12-30.
                                         *
                                         *  V5.0 - FULL-COLOUR ELEMENT COLOURS (LYT3): an element record now
                                         *  carries R,G,B for fg and bg (24-bit, what the panel takes), so a
                                         *  colour is no longer one of the six app.c PAL_Color() entries.
                                         *  LYT1/LYT2 packs keep the palette path unchanged. 2026-12-30.
                                         *  Tree: landing_node_LCD\firmware_5 (V4.6 lives on in firmware_4). */
/* ---- history: the release this tree is based on ----------------------------------------------------
 *  V4.6 - MULTI-NODE BATCH PROGRAMMING (see VERSION.md and
                                         *  work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md):
                                         *  1. 'S' channel on 0x7E0 (field rate only): SID_LO / SID_HI
                                         *     carry the node's COMPLETE 96-bit UID, SID_SET assigns a
                                         *     temporary RAM-only SID (1..64), SID_ACK returns SID + uid[0..3].
                                         *     The SID is never persisted and is cleared by APPLY, session
                                         *     expiry, SID_SET 0 and a boot.  The UID stays the identity.
                                         *  2. OP_TARGET_SID 0x10: session open in ONE frame by SID.
                                         *  3. OP_BATCH 0x11 / STS_BATCH 9: broadcast ping / progress / status.
                                         *  4. A node with a SID answers the broadcast-triggered events
                                         *     (periodic DATA ACK, DATA NAK, END2 result, OP_BATCH) after
                                         *     (SID-1) x RESP_SLOT_MS - no two nodes answer ID_DOWN at once.
                                         *  IDENT d3 = 0x06.
                                         *
                                         * ---- V4.5 below (unchanged) ----
                                         * V4.5 - FIELD RATE + COMPLETE UID IN DISCOVERY (see VERSION.md):
                                         *  1. BOOT RATE: the node boots and runs on the 100 kbit/s iCan
                                         *     field bus (the production image is built WITHOUT
                                         *     CAN_RATE_KBPS=500).  A graphic upload needs a session, and
                                         *     a session is only allowed at 500 kbit/s (session_net_ok),
                                         *     so a service request on 0x7E0 ('P' + the node's tag) makes
                                         *     the node switch the CAN cell to 500 kbit/s; it returns to
                                         *     100 by itself after APPLY, when the session expires, or
                                         *     30 s after the last valid frame (PROG_IDLE_MS).
                                         *  2. DISCOVERY: a third answer frame follows 0x81/0x82 -
                                         *     0x83 = uid[6..11] (the complete second half, the same
                                         *     split as UID_LO / UID_HI).  0x81 + 0x83 are the full
                                         *     96-bit UID; 0x82 is unchanged, so old hosts still work.
                                         *  IDENT d3 = 0x05, doctor 04 05.
                                         *
                                         * ---- V4.4 below (unchanged) ----
                                         *  IDENTIFIED ATTEMPTS (S-B1):
                                         *  BEGIN2 d6..d7 = 16-bit attempt id (0 = legacy, unchanged),
                                         *  END2 0x0E validates the FULL id before the store is touched,
                                         *  ABORT2 0x0F is the only client command that releases a
                                         *  failed/abandoned identified attempt, PROGRESS answers status 6
                                         *  (d1 id_lo, d2..d5 uploaded, d6 open, d7 id_hi) while an
                                         *  identified attempt is open and the unchanged status 5
                                         *  otherwise, and END2 answers status 7 (ok) / 8 (fail) with
                                         *  d1/d2 = attempt id LE, d3 = code, d4..d7 = UID tag.  While an
                                         *  identified attempt is locked, legacy BEGIN/BEGIN2(0)/END/
                                         *  ABORT/APPLY are refused with NAK 14 before any STORE_* call.
                                         *  IDENT d3 = 0x04, doctor 04 04.
                                         *
                                         *  V4.3 note kept verbatim: V4.3 - RESPONSE IDENTITY,
                                         *  ADDRESSED-NODE SILENCE, TARGET HAND-OVER
                                         *  (the first wire change since V3.3; see
                                         *  work\v36\V43_BATCH_UPLOAD_NODE_IDENTITY_DESIGN.md):
                                         *  (1) proto.c: every status-0 (ACK), status-1 (NAK) and 0x8B session
                                         *      answer carries an identity block - d2 = answered opcode,
                                         *      d3 = floor_base, d4..d7 = UID_Tag() little-endian (ack_for()).
                                         *      Deferred READ answers name OP_READ; deferred session answers
                                         *      name the UID half that completed the pair (0x0C / 0x0D).
                                         *      IDENT (2), READ data (3) and PROGRESS (5) keep their payloads
                                         *      (status 5 keeps d7 = 0).
                                         *  (2) proto.c: S1 - on CAN a node that is not addressed stays SILENT
                                         *      for BEGIN/BEGIN2/DATA/END/APPLY/READ/ABORT/ARM and unknown
                                         *      opcodes when it has no live session (it used to answer NAK 10 /
                                         *      11 / 7 / 1 from every node on the bus); serial carriers
                                         *      unchanged.  PING / PROGRESS take a target tag in d1..d4
                                         *      (0 = broadcast, as before); on CAN PROGRESS is answered only
                                         *      while a session is alive.  OP_BEGIN2 now clears s_gapGate.
                                         *  (3) proto.c: E1 - a TARGET for another node, with a valid link
                                         *      rate, a usable sid and a newer generation, drops this node's
                                         *      session and its CAN-owned transfer (foreign_target_drop()).
                                         *      s_lastGen is never changed by a foreign TARGET.
                                         *  (4) proto.c: an ID_UP frame whose DLC is not 8 is rejected before
                                         *      any payload byte is read.
                                         *  IDENT d3 = 0x03, doctor 04 03.
                                         *
                                         *  V4.2 note kept verbatim: V4.2 - UPLOAD ANSWER BURDEN AND CAN HEALTH COUNTERS (no wire change).
                                         *  From work\v36\CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md (§7) and its
                                         *  addendum §11.3 - the two firmware-side levers the audit left in the tree:
                                         *  (1) proto.c: the periodic DATA progress ack is sent every 64 accepted frames
                                         *      again, not every 16 (DATA_ACK_EVERY). 64 is the value both host
                                         *      senders were written against (tools\lcd-upload-uart.ps1:300 waits for
                                         *      one ack per 64-frame block; tools\lcd-upload.js:254), and the CAN
                                         *      uploader never waits on a progress ack at all. For the 1.38 MB pack
                                         *      this removes 10 781 of the node's ~33 500 answers.
                                         *  (2) proto.c: a DATA frame refused for a PERSISTENT reason (no live session
                                         *      / not the owner / no transfer open) is still answered at once and then
                                         *      at most once every 64 refused frames (data_nak_due()). A dead session
                                         *      used to be answered one NAK per frame - 12 per 12-frame burst, the
                                         *      "NAK storm" of the audit. CAN only; the UART/Mini-USB carriers answer
                                         *      as before.
                                         *  (3) proto.c: console key 'I' prints ONE line of CAN health counters on
                                         *      demand (txnom fovr ldata lctl over txwmax irq polldrn) from the
                                         *      always-on counters and ICAN_TxWaitMax(). No per-frame printing, no new
                                         *      RAM, no bus traffic.
                                         *  No id, opcode, status byte, payload, rate or NAND format moved:
                                         *  IDENT d3 = 0x02, doctor 04 02.
                                         *
                                         *  V4.1 note kept verbatim: V4.1 - FIFO0 RECEIVE-DRAIN CORRECTION (no wire change).
                                         *  ican.c fifo_drain() now captures CAN_RF0R.FMP0 ONCE at entry and
                                         *  takes at most that many messages (copy the output mailbox -> push
                                         *  to the ring -> release that mailbox once); it no longer re-tests
                                         *  FMP0 after RFOM0, which was measured to read the pre-release
                                         *  count and re-read the same message (work/v36/
                                         *  FIFO0_SNAPSHOT_DRAIN_FIX_REPORT.md). No id, opcode, status byte,
                                         *  payload, rate or NAND format moved: IDENT d3 = 0x01, doctor 04 01.
                                         *
                                         *  V4.0 note kept verbatim: V4.0 - VERSION BUMP ONLY (no wire change): the tree in
                                         *  firmware_4/ is now numbered 4.0, so the folder name and the
                                         *  version on the bus agree. This is the only firmware change; no
                                         *  id, opcode, status byte or payload moved. IDENT d3 = 0x00,
                                         *  doctor 04 00; the banner and MAP_InfoLine() follow the macros.
                                         *
                                         *  The V3.6 note below still describes the wire, so it is kept verbatim:
                                         *  V3.6 - CLEAN DEVELOPMENT BASELINE (no wire change):
                                         *  V3.6 is a byte-identical copy of V3.5 except for this number and the
                                         *  build script's define auditing. Behaviour, frames, ids, opcodes,
                                         *  status bytes, the 500 kbit/s programming-link rule, UID
                                         *  authentication, the generation window and SESSION_MS are all
                                         *  unchanged, and D1/D2/D3 are carried over as they are.
                                         *  It exists so the CAN-only graphic-update work starts from a tree that
                                         *  can be told apart from V3.5 on the bus: IDENT d3 = 0x06, doctor 03 06.
                                         *
                                         *  The V3.5 note below still describes the wire, so it is kept verbatim:
                                         *  V3.5 - SELF-HEALING CAN (no wire change):
                                         *  * a failed init transition is retried from ICAN_Service() every
                                         *    500 ms instead of being permanent, so a node whose boot clashed
                                         *    with a busy pair comes alive as soon as the bus goes idle
                                         *    (before: deaf at every rate until a power cycle);
                                         *  * one-shot transmit (NART) by default, so a frame nobody
                                         *    acknowledges cannot hold a mailbox - and the bus - for ever,
                                         *    which is what kept a two-node bench mutually deaf;
                                         *  * optional 1 Hz bench beacon on 0x0B0 (DIAG builds only,
                                         *    -Define CAN_BENCH_BEACON=1): proves TX without pressing a button.
                                         *
                                         *  No frame, id, opcode or status changed (see VERSION.md).
                                         *
                                         *  The V3.4 note below still describes the wire, so it is kept:
                                         *  V3.4 - CAN session reliability: the pending session is serviced
                                         *  where the frames are drained, and the receive queue no longer applies
                                         *  the bulk-DATA overflow rule to session-control frames. No frame, id,
                                         *  opcode or status changed (see VERSION.md).
                                         *
                                         *  The V3.3 note below still describes the wire, so it is kept:
                                         *  V3.3 differs from

                                         *  V3.2 in exactly ONE byte per identification path, so a bench can
                                         *  tell the two images apart without guessing:
                                         *    - IDENT  (0x2A1 answer to OP_PING): d3 carries only the MINOR,
                                         *      so 02 -> 03;
                                         *    - doctor (0x7E0 'N' answer to FIND): d2 = MAJOR, d3 = MINOR,
                                         *      so 03 02 -> 03 03.
                                         *  The console agrees by construction: MAP_InfoLine() and the boot
                                         *  banner/beacon both derive the text from these two macros.
                                         *
                                         *  Everything else is the protocol below, unchanged:
                                         *    - transfer authenticity: OP_DATA needs a live session on CAN,
                                         *      OP_END/OP_APPLY/OP_ABORT a matching non-zero session id on
                                         *      CAN, BEGIN and the ARMs cannot pre-empt another carrier's
                                         *      transfer, and a CAN-owned transfer aborts when its session
                                         *      expires;
                                         *    - DATA/ACK integrity: the periodic ACK is emitted after the frame
                                         *      is stored, and `uploaded/6` is the only authority for the
                                         *      gate/duplicate/ACK decision (s_seqExpect is a mirror), with an
                                         *      explicit duplicate guard and uint8 wraparound;
                                         *    - OP_READ is a bounded state machine on the CAN carrier only,
                                         *      refused while a transfer is open, and off/len are validated
                                         *      against the object length instead of being clamped;
                                         *    - the repaint quiet gate counts serial AND CAN traffic with
                                         *      wrap-safe timestamps (PROTO_QuietAll);
                                         *    - the receive-queue overflow policy lives in ican_ring.c so it
                                         *      is testable, and the main loop drains the FIFO as well as
                                         *      the interrupt.
                                         *  The number is bumped BEFORE the image is flashed on purpose:
                                         *  without it V3.3 answered byte-for-byte like V3.2 and an A/B
                                         *  could not prove which image was on the wire.
                                         *
                                         * V3.2 - the generation-persistence ordering the Stage-2/3 review asked for.
                                         *  A session is no longer acknowledged before its generation is safely in
                                         *  the settings page:
                                         *    - the 96-bit UID confirm only marks the session PENDING and sends NO
                                         *      answer at all;
                                         *    - PROTO_ServiceSession() writes the generation from the main loop,
                                         *      verifies it by read-back, and only then opens the session and
                                         *      answers SES_ACCEPT;
                                         *    - a write that fails refuses the session (SES_GEN_FAIL) and leaves the
                                         *      accepted window untouched, so a retry with the same generation
                                         *      still works;
                                         *    - a power cut in between leaves NO acknowledged session, and the old
                                         *      window still stands after the reboot, so that generation cannot be
                                         *      replayed either.
                                         *  The generation record is written UPPER HALF-WORD FIRST and carries a
                                         *  check byte: before, `valid` was in the first half-word, so a torn
                                         *  write loaded as a plausible but wrong generation.
                                         *  The 16-bit comparison is plain unsigned arithmetic (the signed cast
                                         *  it replaced is implementation-defined), and every path that can
                                         *  create a session re-checks that it is on the programming network.
                                         *
                                         * V3.1 - the two protocol defects the Stage-2/3 review found, fixed before
                                         *  the stage was committed. Nothing else moved.
                                         *
                                         *  1. DISCOVERY COLLISIONS. V3.0 gave every unassigned board eight slots
                                         *     (`8 + (tag & 7)`), so with 20 boards a collision was certain, two
                                         *     boards sharing a 32-bit tag collided on EVERY round, and slots 8..15
                                         *     overlapped the floors 8..15 they were meant to avoid. Worse, a node
                                         *     treated another node's ANSWER as a request, so answers re-armed
                                         *     every board on the bus for ever.
                                         *     Now: the host seeds each round, the slot is derived from all three
                                         *     UID words + seed + round, answers are marked as answers
                                         *     (d1 = 0x81/0x82), the host can mask the slots it already has,
                                         *     and the 40 ms slot is unchanged. Proven by tools/lcd-disc-sim.js:
                                         *     20 boards, including a same-tag pair, converge in <N> rounds.
                                         *
                                         *  2. GENERATION. V3.0 compared 8-bit generations held in RAM, so a
                                         *     reboot reset the window and ANY old TARGET reopened a session.
                                         *     Now: 16-bit, compared with gen.h's modular rule (window
                                         *     1..32767, +32768 refused as ambiguous, wraparound accepted) and
                                         *     PERSISTED in the settings page, so a reboot changes nothing. The
                                         *     width doubled without growing a frame: TARGET spends d6..d7 and
                                         *     `op` moved into bit 7 of the session id. END/ABORT/APPLY now carry
                                         *     the session id in their spare byte, so a stale frame from an
                                         *     earlier transaction is refused instead of landing in this one.
                                         *     The six-byte DATA payload is untouched.
                                         *
                                         *  Also in V3.1: a session can only be opened on the PROGRAMMING link.
                                         *  A TARGET that arrives at 100 kbit/s on the field iCan bus is refused
                                         *  (SES_NET) - the logical half of "keep the 500 kbit/s programming
                                         *  network separate from the 100 kbit/s field CAN". No bootloader, NAND
                                         *  staging or firmware-update code exists yet; Stage 5/6 stay gated.
                                         *
                                         * V3.0 - the type-2 line ("firmware_2"). Starts from V2.56, unchanged on the
                                         *  wire, and adds what the commissioning milestone needs:
                                         *
                                         *   - identity: the STM32 factory 96-bit UID (0x1FFFF7E8) is READ, never
                                         *     written, and is the permanent identity of the board. uid.c/uid.h.
                                         *   - targeting: a command may name a UID, so one node on a shared bus
                                         *     accepts a graphics upload and the others ignore it.
                                         *   - firmware update over CAN, staged so that an interrupted transfer can
                                         *     never leave an image that the bootloader would jump into.
                                         *
                                         *  V3.0 keeps the V2.56 graphics protocol byte for byte (0x2A0/0x2A1,
                                         *  PING/BEGIN/DATA/END/APPLY/READ/ABORT/BEGIN2/PROGRESS/ARM) so an existing
                                         *  node and the existing host tools keep working. Everything new is
                                         *  additive and ignored by old nodes.
                                         *
                                         *  Phase 1 (audit + design) is in firmware_2/docs/; the two fixes it
                                         *  justified are already in this tree: the bootloader's config page
                                         *  address, and the application size limit it used to reject.
                                         *
                                         *  ---- history carried over from the V2 line below ----
                                         *
                                         * V2.56 - the gap gate: a DATA frame that is not next is not stored.
                                           *
                                           *  V2.55 gave the host a way to ask where the node really is
                                           *  (OP_PROGRESS). That alone was not enough, and the reason is
                                           *  worth writing down: the transfer is one long byte stream with
                                           *  no offsets, so when a frame is lost the frames after it land
                                           *  6 bytes early. Asking "how many bytes do you have" then
                                           *  returns a count of SHIFTED bytes - resuming from it keeps the
                                           *  hole and the CRC can never match. Measured: 15/18, then
                                           *  14/18, same large objects, every time.
                                           *
                                           *  So the gate: the store's accepted count says what the next
                                           *  frame must be numbered ((accepted / 6) & 0xFF) and a frame
                                           *  that is not next is rejected before it is written. The
                                           *  accepted prefix therefore stays contiguous - no shift, and
                                           *  nothing in NAND ever has to be undone - and the host resends
                                           *  exactly the frame that was lost (NAK detail 9 = gap).
                                           *  A loss now costs one frame instead of the object, which is
                                           *  what makes a 2.7 MB pack deliverable over CAN.
                                           *
                                           * V2.55 - OP_PROGRESS (resumable upload).
                                           *
                                           *  Why this exists: over CAN a lost DATA frame shifts the stream and
                                           *  only OP_END's CRC notices (NAK 5). For a 1 229 770 B background
                                           *  that is 205 000 frames - the chance of one loss-free pass is
                                           *  effectively zero, so large objects could never be uploaded over
                                           *  CAN, whatever the pacing. Measured: 15/18 then 14/18, always the
                                           *  same big objects, always ending in CRC.
                                           *
                                           *  OP_PROGRESS (0x09) answers with the bytes the node has really
                                           *  accepted for the open object (s_upWritten + s_upFill, exactly the
                                           *  bytes the running CRC covers) and whether a transfer is open.
                                           *  The host sends a window, asks for progress, and continues from that
                                           *  byte - so loss costs one window instead of the whole object.
                                           *  This is the "byte offset" the protocol was missing; it is
                                           *  backward compatible (an old host simply never asks).
                                           *
                                           * V2.54 - wipe the pack over CAN (APPLY_WIPE = 6).
                                           *
                                           *  The store is copy-on-write and never reclaims pages: every 2.7 MB
                                           *  pack writes ~1 350 pages of 2 KB, and after the one complete pack the
                                           *  allocation counter read next=2627 of lim=32768. A bench that has taken
                                           *  a dozen packs reaches the limit, and then writes fail with NAK 5
                                           *  (CRC) and NAK 7 (store not open) - objects simply stop committing.
                                           *
                                           *  STORE_Wipe() clears the directory AND resets nextPage to the first
                                           *  data page, so a wipe is the "erase the NAND" the bench needs. Until
                                           *  now it was console key 'Z' only; the board is usually reachable over
                                           *  CAN alone, so it is now `OP_APPLY` arg 6 (4 is APPLY_VENDOR, 5 is
                                           *  APPLY_FLOOR - the first attempt collided with VENDOR and the compiler
                                           *  caught it):
                                           *      tools/lcd-upload.js <pack> --wipe --kbps=500
                                           *
                                           * V2.53 - the RX queue drops a DATA frame instead of punching a hole.
                                           *
                                           *  ican.c overwrote a queued frame when the 32-slot queue was full
                                           *  (V2.44, so a doctor request survives while a background paints).
                                           *  For the upload stream that is fatal: replacing a queued 0x2A0
                                           *  DATA frame creates a hole in the middle of the byte sequence,
                                           *  which the protocol only discovers at END as CRC 5 - the object then
                                           *  never commits, whatever the host pacing. Measured with the
                                           *  resync counter in lcd-upload.js: 80 of 120 frames resent, objects
                                           *  ending in NAK 5 even though the bus counters were TEC 0 / REC 0.
                                           *
                                           *  Now: a 0x2A0 frame that arrives with a full queue is DROPPED, so
                                           *  the hole is always at the tail of the window and go-back-N
                                           *  resends from exactly there. Every other id keeps the V2.44 rule.
                                           *
                                           * V2.52 - the post-commit reload no longer blocks the next object.
                                           *
                                           *  OP_END used to call FONT_Load(0..2) + LAYOUT_LoadAll() (which
                                           *  read the object just committed back out of NAND) BEFORE ack(0,0).
                                           *  A 100 KB font took long enough that the next object's BEGIN
                                           *  arrived during the reload and was never answered: a 2.7 MB pack
                                           *  stalled on object 2 with "BEGIN not acked (try 1..6)".
                                           *  The reload is now a flag (PROTO_TakeReload) that main.c consumes
                                           *  when the bus is quiet, and the END ack goes out immediately.
                                           *
                                           *  This is the third instance of one rule, so it is now stated as such:
                                           *  NOTHING may sit between a received frame and its answer - not a
                                           *  page program (V2.49), not a diagnostic dump (V2.50), not a content
                                           *  reload (V2.52).
                                           *
                                           *  'Q' also stopped running the NAND scratch test (it made Q print
                                           *  nothing at all); that test lives on 'R'.
                                           *
                                           * V2.51 - recovery key 'Z': wipe the pack from the console.
                                           *
                                           *  The failure that sent us here: a 42 KB pack went in with 15 of 18
                                           *  objects committed (the link dropped the rest at 500 kbit/s), the node
                                           *  ran, and then a remote APPLY_RESET was sent to force a directory
                                           *  reload - after which the node never answered again (no 0x7E0, no
                                           *  0x2A1). With no console on that board the only way back is a
                                           *  power cycle and, if it still refuses, a known-clean store.
                                           *
                                           *  'Z' clears the directory (pages are released, not erased), commits
                                           *  it through the same twice-safe path as an upload, and calls
                                           *  store_refresh(), so content-ready drops, the map is gone and the
                                           *  renderer falls back to the vendor look. The next upload then starts
                                           *  from a known state instead of on top of a half pack.
                                           *
                                           *  Two lessons, written down so they are not repeated:
                                           *    - never APPLY_RESET a node whose pack is incomplete; use
                                           *      APPLY_SETTINGS (2), which reloads without rebooting;
                                           *    - a soft reset re-samples BOOT0, exactly like a power-on. A board
                                           *      whose BOOT0 is strapped high comes back in the ROM loader and looks
                                           *      dead on both CAN and the console.
                                           *
                                           * V2.50 - PING answers immediately; the self-report moved to 'Q'.
                                           *
                                           *  OP_PING printed the clock, the panel id, the USB state, the store
                                           *  report, the NAND bus AND ran a NAND scratch write/read test BEFORE
                                           *  send_frame(). On a board whose NAND is slow or busy the IDENT never
                                           *  came out: the uploader said "no answer to PING" while the node was
                                           *  demonstrably receiving 0x2A0 - an unknown opcode on the same id was
                                           *  NAKed within a millisecond - and the doctor's 0x7E0 was answered
                                           *  normally. Measured 2026-11-24 at 500 kbit/s:
                                           *      tx 0x2A0 opcode EE -> rx t2A1 8 01 01 ...   (arrives, answers)
                                           *      tx 0x2A0 PING  x3  -> nothing, console silent (stuck in the case)
                                           *  The link was clean the whole time (TEC 0, REC 0, tx_failed 0), which
                                           *  is what made it look like a wiring fault for so long.
                                           *
                                           *  The self-report is now console key 'Q'. ident[] also grew to 8 bytes:
                                           *  send_frame() copies 8 and was reading 2 bytes past ident[6].
                                           *
                                           * V2.49 - CAN upload: the DATA ack no longer waits for NAND.
                                           *
                                           *  OP_DATA used to ack AFTER STORE_Data(), and STORE_Data() programs a
                                           *  2 KB NAND page inline when its buffer fills (tPROG ~1 ms, more when
                                           *  the part is busy). At 500 kbit/s one page is 341 frames = ~80 ms of
                                           *  wire, so a page program inside a frame handler overflowed the
                                           *  32-deep RX queue: BEGIN was dropped, the host kept streaming, and the
                                           *  node answered NAK 7 ("transfer not open") half an object later -
                                           *  the pack then never committed even though the CRC was fine.
                                           *
                                           *  The frame is accepted in RAM first (store.c already keeps the
                                           *  running CRC, s_upCrcRun, so the payload check was never a NAND
                                           *  read-back), the ack goes out immediately, and only then is the
                                           *  payload handed to the store. NAND therefore never paces CAN.
                                           *
                                           *  The ack cadence for CAN is 16 frames instead of 64: the round-trip
                                           *  cost that made 64 right belongs to the FTDI/UART path, where every
                                           *  ack pays the 16 ms latency timer. On the bus an ack is just a frame.
                                           *
                                           *  Rule for the future: nothing that touches the NAND may sit between a
                                           *  received frame and its answer.
                                           *
                                           * V2.46 - the boot can no longer be stopped by a dead CAN.
                                           *
                                           *  ICAN_Init() waited for the CAN cell to leave initialisation mode
                                           *  with an UNBOUNDED loop (`while (CAN1->MSR & CAN_MSR_INAK) { }`).
                                           *  The cell only leaves init once it has seen 11 recessive bits on
                                           *  RX, so with the pair unplugged, RX shorted dominant or the
                                           *  transceiver unpowered/absent, INAK never clears: the firmware
                                           *  spun there for ever. That is the whole "the boot does not
                                           *  finish, no heartbeat, and it cannot take a pack" report on a board
                                           *  converted from vendor firmware whose CAN side was not wired -
                                           *  stages 1..5 printed, DISK_Init printed "disk: ok", then silence.
                                           *
                                           *  All eleven INAK waits are bounded now (20 ms to enter, 200 ms to
                                           *  leave) and a failure is printed instead of hanging. A node with a
                                           *  dead CAN is still a node: the PROGRAM lead does not depend on CAN,
                                           *  and that is the only way to load the pack that gets it going.
                                           *
                                           * V2.45 - the boot names every step after stage 5.
                                           *
                                           *  A board converted from vendor firmware went silent right after
                                           *  "[7271] stage 5 ok: nand+store": no heartbeat, no pack, console
                                           *  dead - while stages 1..5 all reported ok. Between that line and
                                           *  the blink/heartbeat there were five silent steps at once
                                           *  (DISK_Init, PROTO_Init, ICAN_Init, CREP_Init, UIO_Init), so
                                           *  "the boot does not finish" had no address to look at.
                                           *
                                           *  Now the console says: boot: next=disk, disk: meta A, disk: meta B,
                                           *  disk: meta erase, disk: meta written, disk: ok, can: ok, uio: ok.
                                           *  Whichever line is last is the step that hangs, and the heartbeat
                                           *  question is answered by the same capture.
                                           *
                                           * V2.44 - the CAN RX queue keeps the NEWEST frame when it is full.
                                           *
                                           *  It used to drop the frame that had just arrived ("the display
                                           *  comes first"). While a 24-bit background paints, the main loop
                                           *  does not drain, ~50 controller frames/s fill the 32 slots, and
                                           *  the 0x7E0 doctor request was one of the discarded frames - the
                                           *  node answered the CAN doctor only when a gap happened to appear
                                           *  (one answer in eight 10 s windows on the bench, which reads as
                                           *  "the node does not answer 0x7E0").
                                           *
                                           *  Now a full queue overwrites the newest slot: the oldest queued
                                           *  frames stay in order for the display, and the frame that just
                                           *  arrived (doctor request, call release, 0x02C lamp echo) is the
                                           *  one that survives.
                                           *
                                           * V2.43 - the CAN doctor answers on its OWN address, 0x7E0.
                                           *
                                           *  Until now the node read the 0x7E0 "NODE ALIVE" request and replied on
                                           *  0x7E1, i.e. the function used two identifiers. The doctor now runs on
                                           *  one dedicated address that is not an iCan id (the controller ignores
                                           *  everything there), request and answer both on 0x7E0:
                                           *
                                           *      request  d0 = 0, d2 bit0 = 1, d3 = floor to ask (0 = every node)
                                           *      answer   d0 'N', d1 floor, d2/d3 version, d4 flags, d5 uptime/5 s,
                                           *               d6 TEC, d7 REC   - on the SAME id
                                           *
                                           *  A request is therefore "a 0x7E0 frame whose d0 is not 'N'". Without
                                           *  that test a node would answer another node's answer (d2 of an answer is
                                           *  the version major, and its bit0 can be set) and two nodes on one
                                           *  bench would echo each other forever. 0x7E1 is no longer sent, but the
                                           *  host tools still accept it, so an older node in the shaft is not
                                           *  reported as silent.
                                           *
                                           * V2.41 - the landing call went out on the wrong CAN identifier.
                                           *
                                           * ican.c: ICAN_SendButton() set StdId = floor_base, but the contract
                                           * (docs\lcd-node-protocol.md, "0x040 + n | node -> controller |
                                           * landing call button") is 0x040 + n. The frame was transmitted -
                                           * TXOK set, nothing in the log - onto an identifier the iCan
                                           * controller does not read, so no call was registered, no echo
                                           * (0x02C/0x02D) came back, and the button lamp never lit. That is
                                           * the whole "the BTN jack does not work" report.
                                           *
                                           * Also: console 'J' fires the call by hand
                                           * ("call: floor N -> id 0x4N mask 3") so the path can be checked on
                                           * the bench with only a dongle on the pair, and it says so out loud
                                           * when floor_base is 0 - an unconfigured node sends nothing.
                                           *
                                           * The field build is THIS one (no CAN_RATE_KBPS): the call needs the
                                           * controller, which runs the bus at 100 kbit/s. See
                                           * docs\lcd-node-car-write-debug-milestone.md.
                                           *
                                           * The shaft has many nodes on one pair and the only diagnosis tool was
                                           * "does anything at all answer". The 0x7E0 alive branch existed since
                                           * v2.4 but only printed a console line; it now answers, and V2.43 moved
                                           * the answer onto the SAME dedicated address - request and answer share
                                           * 0x7E0, which is not an iCan address, so the controller never sees it:
                                           *
                                           *   request 0x7E0 d0 = 0, d2 bit0 = 1, d3 = floor to interrogate (0 = all)
                                           *   answer  0x7E0 d0 'N', d1 floor (menu "node address"), d2/d3 version,
                                           *                  d4 flags (1 ready, 2 pictures, 4 OOS, 8 CAN != 100k),
                                           *                  d5 uptime/5 s, d6 TEC, d7 REC
                                           *
                                           * A request is "0x7E0 whose d0 is not 'N'": without that test a node would
                                           * read another node's answer as a request (d2 of an answer is the version
                                           * major) and two nodes on one bench would echo each other forever.
                                           *
                                           * tools\lcd-can-doctor.js asks one floor at a time (no answer collisions),
                                           * prints a table of floor / version / content / uptime / error counters and
                                           * names the floors that stayed silent. --repeat N turns it into a
                                           * stability test, --json into a report.
                                           *
                                           * V2.39 - keep: CAN_RATE_KBPS build option + QLEN 32.
                                           *
                                           * Build with  -Define CAN_RATE_KBPS=500  (or 250) to pin CAN1 to that
                                           * rate at boot; the default build is byte-for-byte the old behaviour
                                           * (100 kbit/s), because a node in a live lift shares the bus with the
                                           * iCan controller. ican.c already had the rate table (100/250/500);
                                           * this hooks it to ICAN_Init and prints "can: pinned to 500 kbit/s".
                                           *
                                           * QLEN 8 -> 32 at the same time: a 500 kbit/s bus delivers a frame
                                           * every 250 us and the store blocks 4-10 ms on each 2 KB page write, so
                                           * seven slots were overflowed by any burst - one dropped frame is a
                                           * sequence gap and the whole object is retried (the NAKs seen on the
                                           * 100 kbit/s bench run). 32 slots = 288 B of RAM.
                                           *
                                           * Measured on the 100 kbit/s bus with tools\lcd-upload.js repaced
                                           * (no ack wait per 4 frames, bursts of 6): 3.8 KB/s = 640 frames/s,
                                           * against 0.83 KB/s before. 500 kbit/s should give ~5x that.
                                           *
                                           * V2.36 - keep: the menu's design is painted, "no picture" paints the
                                           * design's own flat colour.
                                           *
                                           * V2.33's rule (explicit 0x0 stub = "no picture", inherit only from
                                           * the same mount) went into pr_bg_obj(), which the PARTIAL repaint
                                           * uses - but LAYOUT_Background() had its own inheritance block that
                                           * still borrowed design 0 unconditionally. The console showed both at
                                           * once: "render: design=2 count=5" (Landing H, correct) followed by
                                           * "bg: design 2 has no picture - painting design 0's" (Cabin H's
                                           * photograph on the landing screen). Both paths now resolve the
                                           * picture through pr_bg_obj(), and 0xFF paints the design's own flat
                                           * colour and says so.
                                           *
                                           * The console proved where it went wrong after APPLY_MODE 2:
                                           *     lyt2: 2 len=105 ... count=5      <- Landing H IS on the node
                                           *     render: design=0 count=6 ...     <- yet design 0 was painted
                                           * MAP_Design()'s out-of-service rule ("paint a design that carries the
                                           * OOS box") ran on every repaint - the live code is 50 - and Cabin H
                                           * has that box while Landing H does not, so it returned 0. The whole
                                           * screen was Cabin H: layout, glyphs and background. The map-row
                                           * rule had the same effect from the other side (every row says
                                           * design 0). Both are gone: the menu's design is painted, its
                                           * same-mount partner and the map row are only fallbacks for a
                                           * missing layout object.
                                           *
                                           * MAP_Design() returned the wrong design for every repaint on this
                                           * installation. The live CAN frame is code 50 (out of service), so the
                                           * OOS branch ran every time: it scanned the mount's designs starting at
                                           * the EVEN one, so on a landscape install it tried Cabin H (0) before
                                           * Landing H (2) and returned 0 as soon as Cabin H carried an OOS box -
                                           * the whole LAYOUT was design 0, glyphs and background with it. And on
                                           * the normal path `((row->design >= 2) ? 2 : 0) | mount` re-derived the
                                           * cabin pair from map rows that say "design 0" for every code, so the
                                           * menu's LAND H/LAND V could never be painted either.
                                           *
                                           * Now: the chosen design is painted; the OOS scan looks at it first,
                                           * then at its same-mount partner; the map row survives only as a
                                           * fallback for a node whose chosen design was never uploaded.
                                           *
                                           * V2.33 - keep: a designer-written BGD1 with w=h=0 means "this design has
                                           * no picture" (paint its flat colour); only a MISSING BGD1 inherits, and
                                           * only from the same mount (0<->2, 1<->3).
                                           *
                                           * Measured, not guessed: the 654 060 B pack took 121 112 ms = 5.4 KB/s
                                           * on a 921 600 line whose wire time for that pack is 10.6 s. The
                                           * remaining 110 s was 3 407 ack round trips (~35 ms each) - the FTDI
                                           * virtual COM port's latency timer is 16 ms, so every ack costs at
                                           * least that, whatever the baud rate.
                                           *
                                           * 64 frames = 384 B payload = 576 B on the wire per round trip: half the
                                           * round trips of V2.13's 32, still inside the 1 024 B RX ring with the
                                           * node's 2 KB page-program pause. The sender no longer sleeps 3 ms per
                                           * block either - waiting for the ack IS the flow control - and it lays
                                           * the object's wire bytes out in one array instead of allocating three
                                           * PowerShell objects per 6 bytes (~44 s of the old 121 s).
                                           *
                                           * lcd-upload-uart.ps1 must use the same 64; the two sides disagreeing
                                           * by one ack leaves a stale ack in the buffer and the host runs ahead.
                                           *
                                           * V2.29 - keep: IDENT bits 3..6 = BGD1 slot 0..3 usable, filled by the
                                           * boot pack audit.
                                           *
                                           * IDENT's object-mask byte gains bits 3..6 = BGD1 slot 0..3 is a
                                           * picture the renderer can paint. The boot audit fills it, and every
                                           * STORE_BG commit refreshes its own bit, so a host can ask "does
                                           * design 0 have a background picture?" and get the truth in one
                                           * frame. Measured before this change: objects=0x07 while slot 0
                                           * held FAT debris ("KDSM...") - the mask said nothing about
                                           * pictures at all.
                                           *
                                           * V2.28 - keep: STORE_PackCheck() at boot (fonts 9/9, layouts 4/4,
                                           * map rows, set, arrows, then `pictures N/4` with a reason per
                                           * unusable slot: empty, unreadable, junk 'XXXX', 0x0, bad fmt,
                                           * truncated).
                                           *
                                           *   pack: fonts 9/9  layouts 4/4  map 4 rows  set y  arrows 3/3
                                           *   pack: pictures 1/4  bg0 junk 'KDSM'  bg2 0x0  bg3 0x0
                                           *
                                           * That second line is the answer to "the background is black /
                                           * blue and nothing tells me why": the object exists, so the
                                           * directory looked complete, but what is stored in it is not a
                                           * BGD1 the renderer can paint. Reasons printed per slot: empty,
                                           * unreadable, junk 'XXXX', 0x0 (the designer's "no picture" stub),
                                           * bad fmt, truncated. The check is the same rule LAYOUT_
                                           * Background() applies, so it cannot promise a picture the
                                           * painter will refuse, and it runs before the first paint.
                                           *
                                           * V2.27 - keep: "no picture" paints ONE colour. Every exit of
                                           * LAYOUT_Background() that used to return without drawing now falls
                                           * to the flat fill (the 24-bit length check was the one that bit),
                                           * and bg_restore() fills a band it cannot restore.
                                           *
                                           * LAYOUT_Background() has five exits that drew nothing at all:
                                           *   - fmt 3 (raw 24-bit) with a payload shorter than w*h*3,
                                           *   - fmt 2 whose object has a header/palette but no pixels,
                                           *   - fmt 1 whose RLE stream cannot be opened,
                                           *   - an unknown fmt byte,
                                           *   - a header that would not read.
                                           * Each of them returned and left the glass exactly as it was, which
                                           * after a power-up is black. So "no picture", "half a picture" and "the
                                           * node is dead" were the same pixels, and the 24-bit hole is the one
                                           * that mattered: the picture object on the board was FAT debris, its
                                           * header passed the BGD1 test (magic and dims looked sane), and the
                                           * length check quietly gave up. The function now tracks whether a
                                           * pixel reached the glass and, if none did, fills the frame with the
                                           * design's background colour and prints
                                           *   "bg: no usable picture for design 0 (fmt 3, len 12) - painting the flat colour".
                                           * bg_restore() (the partial repaint) got the same rule per box, so a
                                           * floor-number band cannot keep stale pixels over a picture that is
                                           * no longer restorable.
                                           *
                                           * V2.26 - keep: the store fence (next= / lim= in the STORE line) and the
                                           * BGD1 diagnostic. On this board next=37889 against lim=32768: the log
                                           * had walked 10 MB past the end of the object area, which is how a 24-bit
                                           * BGD1 came to read back as "KDSM..." FAT debris.
                                           *
                                           * THE BLACK BACKGROUND, FOUND. Read back off the board on COM5:
                                           *     bgd1[0] magic 'KDSM' design 1 65535x255 fmt 2   <- not a picture
                                           *     bgd1[1] BGD1 480x854 fmt 2                       <- a real one
                                           * Slot 0 did not hold the 24-bit picture at all: it held FAT
                                           * debris. pr_bg_has() rejected it - correctly - and filled the
                                           * panel with the design colour. Nothing anywhere said so.
                                           *
                                           * Why it happened: the append-only log had no upper bound. disk.c
                                           * owns the blocks from DISK_FIRST_BLOCK (512) up, and after enough
                                           * re-uploads the allocator walked into it, erasing the volume's
                                           * metadata and writing objects over it. Worse, an entry whose pages
                                           * had been reused stayed in the directory, so the node answered a
                                           * read with the *next* object's bytes under the old name.
                                           *
                                           * 1. DATA_LAST_PG fences the object area below the FAT volume; a full
                                           *    area wraps instead of walking on, and an object too big for the
                                           *    whole area is refused at BEGIN (error 9) instead of half written.
                                           * 2. dir_drop_range() removes every entry whose pages are about to be
                                           *    erased and commits that BEFORE the erase, so a failure can never
                                           *    leave the directory pointing at pages that now hold something
                                           *    else. A pack re-sends every object, so a drop is recoverable.
                                           * 3. STORE_DbgPrint() prints "next= lim=" - the log position against
                                           *    the fence - so a store that is about to wrap is visible from
                                           *    the console instead of from a mystery.
                                           * 4. LAYOUT_Background() prints one line when it refuses a BGD1:
                                           *    "bg: BGD1[0] len=12 magic='KDSM' 65535x255 fmt=2 - treating as
                                           *    no picture". Two minutes of guessing last time; this line
                                           *    would have ended it.
                                           *
                                           * V2.25 - keep them: the paint gate (a repaint after an upload must
                                           * not wait for a quiet bus) and APPLY_SETTINGS (LAYOUT_SetOrientation,
                                           * not a raw MADCTL):
                                           *
                                           * 1. THE PAINT GATE WAS NEVER OPEN. The repaint waited for
                                           *    PROTO_Quiet(1500) - 1.5 s of bus silence - and a live line
                                           *    carries a 0x010 frame about once a second, so after a pack was
                                           *    committed the new picture never appeared: "I uploaded the 24-bit
                                           *    picture and the background is still black", and only a power
                                           *    cycle showed it. The gate exists to keep an UPLOAD alive, so it
                                           *    now applies only while an object is being received or within
                                           *    3 s of the last commit (PROTO_IsBusy()); once the transfer is
                                           *    over, the node repaints at once. Measured on the board with a
                                           *    24-bit 854x480 background: "bg: 490 ms", whole frame 551 ms -
                                           *    the loading was never slow, it just never happened.
                                           *
                                           * 2. APPLY_SETTINGS wrote a raw MADCTL. Since V2.19 `orientation`
                                           *    is only the 180-degree flip, so LCD_Orientation(orientation)
                                           *    forced PORTRAIT (0x08) whatever the active design was, and the
                                           *    design was then painted into the wrong frame: black glass right
                                           *    after a pack. It goes through LAYOUT_SetOrientation() now,
                                           *    the single resolver that derives the mode from the design.
                                           *
                                           * V2.24 - the menu decides the MOUNT, the code decides CABIN/LANDING:
                                           *
                                           * "When I choose Cabin V in the menu it still shows Cabin H." MAP_Design()
                                           * took the design straight out of the map row and - worse - the
                                           * out-of-service branch scanned all four designs for the OOS box and
                                           * returned the first it found. Their live frame is code 50, so every
                                           * repaint ended in that scan and came back with design 0: the menu was
                                           * never consulted at all, and any mapped row that said design 0 forced
                                           * Cabin H too, whatever the operator had chosen.
                                           *
                                           * The four designs are the H/V pairs of two contents: 0/1 = cabin,
                                           * 2/3 = landing; even = landscape, odd = portrait. So the MENU picks
                                           * the parity (the mount - an installation decision, permanent) and the
                                           * CODE picks the pair (cabin or landing). A row that says design 3 on a
                                           * landscape installation paints design 2, which is what the designer's
                                           * "Landing H / Landing V" naming already implies. The OOS branch now
                                           * only searches the designs of the chosen mount.
                                           *
                                           * One design is painted per repaint - LAYOUT_Background() reads exactly
                                           * one BGD1 object (the design's own, else design 0's) - so the other
                                           * picture sits in flash and is never touched.
                                           *
                                           * V2.23 - the keys are timed in ms, and a design without a picture
                                           *         inherits design 0's instead of painting black:
                                           *
                                           * 1. K1/K2. The debounce and the long-press threshold were counted in
                                           *    UIO_Poll() CALLS (6 and KEY_LONG_MS/10 = 150), which is only
                                           *    true where the poll really runs every 10 ms - the main loop.
                                           *    MENU_Run() polls in a tight loop, so inside the menu *any*
                                           *    press reached 150 counts in a few milliseconds and came out as
                                           *    EV_K1_LONG: the long press opened the menu and the next push
                                           *    jumped straight back out. Both are msTimer based now
                                           *    (KEY_DEBOUNCE_MS 25, KEY_LONG_MS 1500), so a short press is
                                           *    short and a long press is 1.5 s no matter who polls. The
                                           *    landing call buttons were counted the same way (6 polls) and
                                           *    now need 60 ms of a stable level.
                                           *
                                           * 2. Backgrounds. The designer writes a 14-byte BGD1 with w = h = 0
                                           *    and fmt 0 for a design that has no picture. The node took it
                                           *    literally and filled the panel with that colour, so "Cabin V"
                                           *    (design 1) came out black while design 0 showed its picture.
                                           *    pr_bg_has() now requires w and h to be non-zero, so such an
                                           *    object means "no picture" and the inheritance applies: design
                                           *    0's picture, else the design's own colour. It is the same
                                           *    predicate the partial repaint uses, so the key and what is
                                           *    painted cannot disagree.
                                           *
                                           * V2.22 - the floor number is anchored on its CENTRE:
                                           *
                                           * A text element has had no box since V2.13 (w = h = 0), so `align` was
                                           * written as 0 and the run always started at x - the LEFT edge. The
                                           * floor label changes length at runtime ("1" here, "12" or "GF" there),
                                           * so the wider run grew to the right and the digits were never
                                           * centred on the same point.
                                           *
                                           * align = 1 on a text element that carries no box now means "x IS the
                                           * middle of the ink": layout.c starts the run at x - text_w/2. The
                                           * designer writes align 1 for the floor element, draws its own preview
                                           * the same way, hit-tests and clamps the centre (w/2 .. LCD_W - w/2)
                                           * and labels the field "mid" instead of "x". Every label length is
                                           * then centred on that one point, on the canvas and on the glass.
                                           *
                                           * Packs built before this keep align = 0 for text, so an old pack
                                           * still draws from the left edge exactly as it did - nothing moves
                                           * under content that is already on a node.
                                           *
                                           * V2.21 - ROTATE 180 is a rotation, not a mirror:
                                           *
                                           * LCD_Orientation() wrote MADCTL 0x28 for "landscape, flipped". That is
                                           * 0x68 with MX cleared - a MIRROR of the landscape frame - so with
                                           * ROTATE on the whole design came out mirrored left-right instead of
                                           * upside down.
                                           *
                                           * A 180-degree turn is the product of the two mirrors, i.e. the mode
                                           * XOR (MX|MY) = XOR 0xC0: portrait 0x08 -> 0xC8 (already right),
                                           * landscape 0x68 -> 0xA8 (was 0x28). Cross-check with the common
                                           * driver tables for this controller: their rot 0 = MX (0x48) pairs
                                           * with rot 2 = MY (0x88) = 0x48 ^ 0xC0, and rot 1 = MV (0x28) pairs
                                           * with MX|MY|MV (0xE8) = 0x28 ^ 0xC0.
                                           *
                                           * V2.20 - the menu can be left again, and it is no longer bold:
                                           *
                                           * K1 SHORT now wraps (6 -> 0) instead of falling off the end, and
                                           * K1 LONG leaves the menu (symmetric with the long press that opens
                                           * it). Before, the last page "broke out" of the menu loop and the
                                           * panel was left showing the menu screen: MENU_Run() only armed
                                           * g_scene.dirty, and the paint gate wants PROTO_Quiet(1500) - which
                                           * on a live bus is almost never true (0x010 arrives about once a
                                           * second) - so the design only came back at the next floor change,
                                           * and that change repainted a single element over the menu text.
                                           * The panel looked frozen/garbled and the cure was a power cycle.
                                           * main.c now invalidates s_pe[] and renders synchronously right
                                           * after MENU_Run(), the same way the grab path does.
                                           *
                                           * MENU_SCALE is 3, not 4: the 8x16 raster has 1 px strokes, so at
                                           * scale 4 the menu read BOLD. 24x48 px glyphs are still legible at
                                           * a metre, the 18-character hint (432 px) now fits the 480 px
                                           * portrait panel on one line, and the footer says "LONG K1 = EXIT"
                                           * instead of the database footnote.
                                           *
                                           * V2.19 - the design owns the orientation, the menu owns ROTATE:
                                           *
                                           * The four designs are the H/V pairs (0/2 landscape 854x480, 1/3
                                           * portrait 480x854), so an "orientation" setting next to the design
                                           * was a second source of truth for the same thing - and the two
                                           * disagreed: LAYOUT_Render() cached the mode in a function-static
                                           * while MENU_Run() pushed LCD_Orientation(orientation) on its way
                                           * out, so after a menu visit the panel kept whatever MADCTL the
                                           * menu had written and the V design was painted into the wrong
                                           * frame (sideways, mostly outside the window): "Cabin V does not
                                           * load".
                                           *
                                           * There is now ONE resolver, CFG_OrientForDesign(design) =
                                           * (portrait for 1/3, landscape for 0/2) | (flip ? 2 : 0), and ONE
                                           * writer, LAYOUT_SetOrientation(), used by the renderer, by the
                                           * menu exit and by the menu's new ROTATE page. MADCTL is never
                                           * written anywhere else.
                                           *
                                           * The menu page 2 is now ROTATE with two values, 0 DEG / 180 DEG,
                                           * instead of the four VERTICAL / HORIZONTAL / VERTICAL* /
                                           * HORIZONTAL* entries: choosing CABIN V is what makes the panel
                                           * portrait. The flip is applied live, and an abandoned edit (12 s)
                                           * puts it back. A stored legacy 0..3 keeps its meaning: only the
                                           * mirrored bit is kept, so "landscape" stays upright and
                                           * "landscape mirrored" stays 180 degrees.
                                           *
                                           * V2.18 - H/V design pairs:
                                           *
                                           * The four designs are now "Cabin H / Cabin V / Landing H / Landing V"
                                           * (H = the normal landscape mount, 854x480; V = the panel rotated,
                                           * 480x854). LAYOUT_Render() switches the panel's own orientation with
                                           * the design (0 and 2 landscape, 1 and 3 portrait) and forces a full
                                           * repaint on the flip, because a MADCTL change scrambles what is
                                           * already on the glass. The designer follows the same rule, so the
                                           * canvas is vertical for the V designs.
                                           *
                                           * V2.17 - a floor change stops erasing its neighbours:
                                           *
                                           * The partial repaint puts the picture back under the rectangle the
                                           * changed element covered, which also wipes any OTHER element drawn
                                           * there. With w = h = 0 a 400 px floor number's rectangle is half
                                           * the panel, so the caption in the upper left and the text below it
                                           * disappeared on every floor change. The renderer now records the
                                           * rectangles it restored and repaints exactly the elements that
                                           * intersect one of them (logged as "el N repair"), so only the
                                           * floor number and the arrows change.
                                           *
                                           * Also prints "render: no ARROW element in this design" when the
                                           * active layout has no ET_ARROW box - the other reason an arrow can
                                           * never appear.
                                           *
                                           * V2.16 - the NAND "lag" was a dead spin on R/B:
                                           *
                                           * nand_wait() spun NAND_TIMEOUT (200 000 iterations, ~33 ms) for
                                           * program, erase AND reset, because the chip's R/B input does not
                                           * read back on this board - it only drifts high after ~33 ms. So
                                           * every 2 KB page program cost 33 ms (a 1.2 MB picture is 600 of
                                           * them = 20 s of pure waiting) and any jitter past the budget
                                           * returned NAND_FAIL -> STORE_Data error -> the host's "NAK 1".
                                           * The wait is now per operation: tPROG ~1 ms, tBERS ~5 ms, tRST
                                           * ~5 ms, and a page READ no longer follows tR with a dead 5 000
                                           * iteration poll (~0.35 ms of every read used by the renderer).
                                           *
                                           * V2.15 - one design in RAM, not four:
                                           *
                                           * `static Design s_design[DESIGN_MAX]` cost 2 440 B of a 20 KB part
                                           * and only one design is ever on the glass. The active one is now
                                           * read from NAND when it actually changes (one LYT object, <= 384 B,
                                           * ~1.4 ms), so the other three no longer sit in RAM: +1 830 B free,
                                           * which is more than the whole free RAM was before.
                                           *
                                           * V2.14 - the store stops dying in a bad region:
                                           *
                                           * nextPage is an append-only log (no wrap, no bad-block check), so
                                           * after enough 1.2 MB pictures it walked into an area that refuses a
                                           * page program: "NAK 1 at frame 480 of object 1" on the 166 KB font
                                           * while every small object still committed, and the picture never
                                           * landed at all. A refused page now sets a flag and the next upload
                                           * restarts at DATA_FIRST_PG (the object that failed is retried by
                                           * the host, and the whole pack follows), which is where the pages
                                           * are known good.
                                           *
                                           * V2.13 - the upload stops losing frames:
                                           *
                                           * STORE_Data() programs a 2 KB NAND page every 2 KB received and
                                           * blocks 4-10 ms doing it, while the UART ring held 512 B = 5.5 ms
                                           * at 921 600. Every page program that landed mid-stream dropped a
                                           * frame; the node answered NAK 3 (sequence mismatch) and the
                                           * object died - "NAK 3 at frame 3680 of object 1" on a 166 KB
                                           * font, while every object under 2 KB went through. Two fixes:
                                           *
                                           *  1. UART_RX_SIZE 512 -> 1024, one whole page program of
                                           *     margin;
                                           *  2. a sequence gap no longer kills the object: the node resyncs
                                           *     on the host's counter and lets the CRC at OP_END catch a
                                           *     real gap (NAK 5, one object retried) instead of leaving
                                           *     the pack half-applied.
                                           *
                                           * The host uploader also paces its 288-byte chunks to the wire
                                           * (3 ms) and sends an object's first frame alone before the
                                           * bulk, so STORE_Begin()'s block erase happens off-wire.
                                           *
                                           * V2.12 - full-resolution glyphs:
                                           *
                                           * The font cell was capped at 96 x 128 because font.c held a whole
                                           * glyph in `static uint8_t bits[1536]`, and the node can only scale a
                                           * glyph by a WHOLE number - so a 400 px floor number was stored as a
                                           * 100-row bitmap and blown up x4. On the glass it was visibly blocky
                                           * while the designer's own preview (vector text) was sharp, which
                                           * is exactly the "the pixel quality is low on the node" report.
                                           *
                                           * font.c now reads a glyph a few ROWS at a time from NAND (512-byte
                                           * row buffer) and blits it 1:1, so the cell can be the height the
                                           * element asks for; the 1536-byte whole-glyph buffer is gone, i.e.
                                           * RAM goes down. FNT2 carries 16-bit cellW/cellH (a u8 capped the
                                           * cell at 255 rows); FNT1 packs still load unchanged.
                                           *
                                           * V2.10 - centring is centring:
                                           *
                                           * layout.c clamped the align/valign offset at 0 (`e->w > tw ?
                                           * (e->w - tw)/2 : 0`), so a run wider or taller than its box was
                                           * pushed to the box's left/top edge instead of being centred - a
                                           * 400 px two-character floor in a 360 px box, exactly the field
                                           * case. The offset is now symmetric (signed) and only the panel
                                           * edge clamps it. The designer does the identical maths, and it
                                           * centres by the node's monospaced advance (cellW + spacing) x
                                           * scale, not the browser's proportional width.
                                           *
                                           * V2.9 - four fixes from one field session:
                                           *
                                           * 1. ELEMENT_MAX 10 (was 8): a real design reached nine
                                           *    elements and the designer refused to build it;
                                           * 2. 50 paints ET_OOS, 52 paints ET_OOSF again (V2.8 had
                                           *    given 50 to the map, so a controller sending 50 showed a
                                           *    floor number where the panel must say out-of-service).
                                           *    52 + (3<<6) is the vendor's NOSIGNAL_FLOOR and lands in
                                           *    the same state;
                                           * 3. the paint waits for 1500 ms of line silence instead of
                                           *    200: the host's gap between two objects is longer than
                                           *    that, a repaint started inside a pack, and an 18 587 B
                                           *    font was rejected with NAK 3 (dropped frames) - which
                                           *    left a half-applied pack: new layout, old font, wrong
                                           *    face and wrong size on the glass;
                                           * 4. a code with no map row draws the CODE, not the first
                                           *    row's label (kept from V2.8).
                                           *
                                           * V2.8 - three field fixes on a real bus:
                                           *
                                           * 1. 50 and 52 are floors again. "No signal" is 52 WITH BOTH
                                           *    arrows (52 + (3<<6), the vendor's NOSIGNAL_FLOOR) and it
                                           *    paints the ET_OOSF box; every other code - 50 included -
                                           *    goes through MAP_FloorText, so the pack decides the text
                                           *    (give 50 a row, e.g. "--"). A code with no row now shows
                                           *    the code itself instead of the first row's label;
                                           * 2. the partial repaint restores FOUR background rows per
                                           *    NAND read instead of one. "el 1 restore: 443 ms" was 319
                                           *    page reads under a 360x280 number; it is ~4x fewer now
                                           *    (STORE_RenderScratch(), the upload buffer, handed out
                                           *    only while no upload is open);
                                           * 3. (v2.7, kept) an element whose font slot cannot draw its
                                           *    string is drawn with slot 0 instead of not at all.
                                           *
                                           * V2.7 - a layout element whose font slot cannot draw the string it
                                           * is given is no longer left blank. The field pack's floor
                                           * element asked for slot 2, whose ten glyphs were
                                           * " - ACGIKNOi" (no digit), so the landing panel showed no
                                           * floor number at all. draw_text() now falls back to slot 0
                                           * (8x16 printable ASCII, scaled by the same size rule) and
                                           * says so on the console: `text: slot 2 lacks this string,
                                           * using slot 0`. The real cure is re-exporting the pack with
                                           * the map labels' glyphs in that slot; docs\lcd-node-v2.7-
                                           * milestone.md has the evidence and the designer fix.
                                           *
                                           * V2.6 - four field fixes, no format change:
                                           *
                                           * 1. the CAN queue is drained while the MENU and the DEMO are
                                           *    open (PROTO_PollCan). Both run their own loops and never
                                           *    reached PROTO_Poll, so a 12 s menu meant 12 s of frames
                                           *    queued and dropped, and the panel came back showing the
                                           *    scene from before the menu instead of the live one;
                                           * 2. OUT OF SERVICE is no longer persisted: a node that was
                                           *    rebooted while the controller sent 50 came back claiming
                                           *    "out of service" forever, bus or no bus. Floor + arrows
                                           *    still survive a restart;
                                           * 3. the 0x7E0 NODE ALIVE frame counts as bus traffic (it used
                                           *    to return before g_canFrames++), and PROTO_CanAge() gives
                                           *    an on-panel "CAN alive" element a time to compare;
                                           * 4. PB8's pull-up is really enabled (ODR8 was never set, so
                                           *    the "input pull-up" was a pull-down).
                                           *
                                           * V2.5 = the Mini-USB drive (msc.c/disk.c, BG0-3.BIN on
                                           * it becomes a design background). V2.4 = the bench
                                           * diagnostics ('K', 'B', NODE ALIVE). V2.1 = Mini-USB CDC.
                                           *
                                           * These two numbers are the ONLY place the version is
                                           * written: the boot banner, the 1 Hz beacon and the image
                                           * file name are derived from them (build.ps1 merges
                                           * boot+lcdnode into firmware\out\lcdnode-full-v2.7.bin).
                                           * See docs\lcd-node-v2.6-milestone.md and
                                           * docs\lcd-node-v2.7-milestone.md. */

#define DESIGN_MAX          4           /* two cabin, two landing (V2.0)          */
/* 8 and not 6: a real landing design is header + floor number + two arrows + call lamp + a footer
   line + the design's top bar, i.e. seven or eight elements. At ELEMENT_MAX 6 LAYOUT_Load() silently
   dropped the tail of the element array - "not all texts are shown" was the node, not the designer. */
/* 10 and not 8: a real landing/cabin design reached nine elements in the field (header, floor, two
   arrows, call lamp, footer, top bar, an out-of-service box and a name), and the designer refused to
   build it with ELEMENT_MAX 8. The cost is two Element records (20 B each) in the ONE design kept in
   RAM, i.e. 40 B plus 4 B of string offsets - measured, the image stays inside 20 KB. */
#define ELEMENT_MAX         10          /* elements per design                    */
/* 384 and not 256: 7 B header + 8 x 16 B elements = 135 B, so 256 B left only ~120 B for the string
   pool; the last text of a design then fell off the end of the LYT1 object. */
#define DESIGN_BUF          384         /* a whole LYT1 object fits in RAM        */
/* 9 and not 3. Slot 0 is the node's OWN font: menu.c draws every menu glyph with FONT_DrawChar(0, ...),
   so slot 0 has to carry the full printable ASCII at 8x16. Slots 1..8 belong to the design.
   A slot is one family at one height, so "every element has its own font" means one slot per distinct
   (family, weight, height). ELEMENT_MAX is 8, so 9 slots is exactly "all eight elements of a design can
   each have a different font" - with three slots two texts of different sizes were forced into the same
   raster as the floor number, and the designer ended up with a single family for the whole panel, which
   is why editing the font changed every element at once (docs\lcd-node-render-defects.md, round 5).
   Nine slots cost 108 B of headers: the 128-byte code table is no longer kept per slot (font.c loads the
   one it needs), so this is still less RAM than the three fully-cached slots of V2.3. */
#define FONT_SLOTS          9
#define FONT_CODES_MAX      128
#define MAP_ROWS_MAX        64
#define MAP_TEXT_MAX        8

/* palette indices, as they appear in an element's fg/bg byte (0xFF = transparent) */
#define PAL_BLACK           0
#define PAL_WHITE           1
#define PAL_AMBER           2
#define PAL_GREEN           3
#define PAL_RED             4
#define PAL_BLUE            5
#define PAL_NONE            0xFF
/* V5.0: an element's colour is FULL COLOUR now - the LYT3 record carries R,G,B for fg and bg (the panel is
   written three bytes a pixel, lcd.h LCD_PIXEL_INLINE, so 24-bit colour is what it takes anyway; LYT1/LYT2
   could only name one of the six palette entries above, app.c PAL_Color). A colour word is 0x00BBGGRR,
   exactly like COLOR_* in board.h - B in the high byte, because that is the order on the bus.
   COL_NONE is the "nothing painted behind" marker for a background colour (PAL_NONE keeps that meaning in
   the LYT1/LYT2 palette byte); it can never be a real colour because a colour's top byte is 0. */
#define COL_NONE            0xFFFFFFFFUL

/* element types, as written by the designer (TYPE_ID in index.html) */
#define ET_TEXT             1
#define ET_FLOOR            2
#define ET_ARROW            3
#define ET_LAMP             4
#define ET_RECT             5
#define ET_LINE             6
#define ET_NAME             7
#define ET_BITMAP           8
#define ET_NEXT             9          /* V2.0: the assigned-stops box           */
/* "out of service" boxes. CREP code 50 means "out of service" and 52 "out of service - F" on the
   iCAN side; they are NOT floors, so the floor box keeps the last real floor and one of these two
   boxes shows the message at the same time (proto.c sets scene.oos, layout.c draws the box only
   while its flag matches). Their text comes from the layout's string pool, like ET_TEXT. */
#define ET_OOS              10         /* shown while CREP 50 is being received   */
#define ET_OOSF             11         /* shown while CREP 52 is being received   */

/* object ids inside the store */
#define OBJ_FONT            1          /* + slot                                 */
#define OBJ_LAYOUT          2          /* + design index                         */
#define OBJ_MAP             3
#define OBJ_SET             4
#define OBJ_ARROW           5          /* + arrow index (0 up, 1 down, 2 both)    */
#define OBJ_BG              6          /* + design index                         */

// ---------------------------------------------------------------- types ---
/* one 16-byte element record, exactly §4.1 of docs\lcd-node-protocol.md */
typedef struct {
    uint8_t  type;
    uint16_t x;
    uint16_t y;
    uint16_t w;
    uint16_t h;
    uint8_t  font;
    uint8_t  align;
    uint8_t  valign;
    uint8_t  fg;
    uint8_t  bg;                    /* PAL_NONE = nothing painted behind the element            */
    uint32_t fgC;                   /* V5.0: the REAL colour (0x00BBGGRR, as COLOR_*). LYT3 carries it
                                       as R,G,B bytes; a LYT1/LYT2 record derives it from `fg` with
                                       PAL_Color() so every drawing site has one field to read.      */
    uint32_t bgC;                   /* the same for the fill; COL_NONE when `bg` is PAL_NONE       */
    uint16_t size;                  /* glyph height in px. LYT1 carries one byte (255 max); the LYT2 record
                                       adds a high byte, so a floor number can be as tall as the panel. */
    uint8_t  arrow;
    int8_t   spacing;               /* extra px between glyphs at scale 1 (negative tightens). LYT1 = 0.
                                       The advance is cellW + spacing, on the glass and in the designer, so
                                       a narrow 'I' no longer leaves a phantom gap before the next letter. */
} Element;

/* a design parsed out of its LYT1 object, plus the string pool it points into */
typedef struct {
    uint8_t  valid;
    uint8_t  index;
    uint8_t  bg;
    uint8_t  count;
    Element  el[ELEMENT_MAX];
    uint16_t strOff[ELEMENT_MAX];      /* offset of the element's text in pool   */
    uint8_t  pool[DESIGN_BUF];
    uint16_t poolLen;
} Design;

/* font header kept in RAM; glyph bitmaps AND the code table stay in NAND and are read on demand.
   The 128-byte code table used to live here, per slot: 8 slots would have cost 1 KB of the 20 KB part.
   font.c keeps ONE table for the slot being drawn instead (s_codes), so 8 slots now cost less RAM than
   the 3 cached slots of V2.3 did. */
typedef struct {
    uint8_t  valid;
    uint8_t  slot;
    uint8_t  bpp;
    uint8_t  hdr;                      /* V2.12: 1 = FNT1 (u8 cw/ch, 10-byte header), 2 = FNT2 (u16 cw/ch, 12) */
    uint16_t cw;                       /* V2.12: uint16 - a full-resolution cell is up to 300 x 480 px, and */
    uint16_t ch;                       /* the u8 pair is what capped the cell at 255 rows */
    uint16_t count;
    uint16_t dataOff;                  /* offset of the first glyph in the object */
    uint16_t glyphBytes;
} FontMeta;

/* what the renderer needs to know about "now" */
typedef struct {
    uint8_t  code;                     /* the CREP code, 0-63                     */
    uint8_t  arrows;                   /* 0 none, 1 up, 2 down, 3 both            */
    uint8_t  mode;                     /* active design 0-3                       */
    uint8_t  callUp, callDn;           /* this landing's call lamps               */
    uint8_t  stops[8];                 /* 0x2A2 assigned-stops bitmask            */
    uint8_t  stopsValid;
    uint8_t  oos;                      /* 0 none, 1 = CREP 50, 2 = CREP 52        */
    uint8_t  dirty;                    /* something changed, repaint              */
} Scene;

// -------------------------------------------------------------- globals ---
extern volatile uint32_t msTimer;      /* 1 ms since boot, from TIM4              */
extern volatile uint8_t  g_grab;       /* 0 = idle, else the downsample step a 'G'/'H' asked for */
/* every frame PROTO_OnFrame() takes off the CAN queue, counter only - the console 'B' sweep uses it to say
   at which bit rate the bus actually runs */
extern volatile uint16_t g_canFrames;
extern Scene g_scene;

// ------------------------------------------------------------- helpers ----
/* palette index -> the panel's 0xBBGGRR word */
uint32_t PAL_Color(uint8_t index);
/* one-letter helper used all over: is a design element a text box? */
uint8_t APP_IsText(uint8_t type);

#endif /* APP_H */
