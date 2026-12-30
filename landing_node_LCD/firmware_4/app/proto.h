//
//  proto.h -- the upload state machine and the runtime frames.
//
//  One parser, two carriers: the same 8-byte frame arrives on CAN 0x2A0 or in a 0xA5-framed UART
//  packet (docs\lcd-node-protocol.md §2 and §7). Everything below is carrier-agnostic.
//
#ifndef PROTO_H
#define PROTO_H

#include "app.h"

#define ID_UP           0x2A0       /* host -> node: commands and payload          */
#define ID_DOWN         0x2A1       /* node -> host: acks, IDENT, READ replies     */
#define ID_STOPS        0x2A2       /* controller -> node: assigned-stops bitmask  */

#define OP_PING         0x01
#define OP_BEGIN        0x02
#define OP_DATA         0x03
#define OP_END          0x04
#define OP_APPLY        0x05
#define OP_READ         0x06
#define OP_ABORT        0x07
#define OP_PROGRESS     0x09        /* V2.55: "how many bytes of the open object have you accepted?" */
#define OP_ARM          0x0A        /* V2.56: "this sender can resume - refuse frames that are not next"  */
/* ---- V3.0: individual targeting (Stage 3). Nothing above 0x0A was used before. ------------------- */
/* V3.1: TARGET spends d6..d7 on a 16-bit generation (was 8 bits in d6) and `op` moves into bit 7 of the
   session id, so no frame grew a byte and the six-byte DATA payload is untouched (see gen.h). */
#define OP_TARGET       0x0B        /* d1..d4 uid tag, d5 sid|op<<7, d6..d7 generation (LE, 16 bit)         */
#define OP_UID_LO       0x0C        /* d1..d6 = uid[0..5],  d7 = session id                                */
#define OP_UID_HI       0x0D        /* d1..d6 = uid[6..11], d7 = session id                                */

/* ---- V4.4: the identified attempt (S-B1). Nothing above 0x0D was used before. --------------------
   An "attempt" is one (node, object) transfer that carries a 16-bit attempt id. The id lives in the two
   bytes BEGIN2 never used (d6..d7), is echoed in full by PROGRESS status 6, and is validated in full by
   END2 before the store is touched. An attempt id of 0 means "no attempt id" and keeps the V2/V3/V4.3
   behaviour of that frame byte for byte. Ids are CAN only.  See work\v36\V44_BATCH_UPLOAD_SB1_REPORT.md.

     BEGIN2  0x08  d1 kind, d2..d5 length u32 LE, d6..d7 attempt id LE (0 = legacy)
     END2    0x0E  d1..d4 CRC-32 LE (mandatory), d5..d6 attempt id LE, d7 session id
     ABORT2  0x0F  d1..d2 attempt id LE, d3 session id, d4..d7 reserved 0
     PROGRESS status 6: d1 id_lo, d2..d5 uploaded u32 LE, d6 open, d7 id_hi   (status 5 is unchanged
                        and is sent only while no identified attempt is open)
     END2 answer: status 7 (ok) / status 8 (fail): d1 id_lo, d2 id_hi, d3 code (0 on success), d4..d7 tag
   ------------------------------------------------------------------------------------------------ */
#define OP_END2         0x0E        /* V4.4: END with the full 16-bit attempt id                           */
#define OP_ABORT2       0x0F        /* V4.4: ABORT with the full 16-bit attempt id                         */

/* ---- V4.6: multi-node batch programming - temporary SID + slotted broadcast answers ---------------
   Design: work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md.  One broadcast DATA stream is received by
   every enrolled node; each node has its own session, its own store transfer and its own attempt
   state (all per-node RAM), so the DATA wire format does not change at all.

     SID assignment on 0x7E0, 'S' (0x53) - the FIELD rate only, and never during a live session:
       SID_LO    ['S', 0x01, uid[0..5]]                 the node's complete 96-bit UID, in two frames
       SID_HI    ['S', 0x02, uid[6..11]]
       SID_SET   ['S', 0x03, sid lo, sid hi, 0, 0, 0, 0]    sid 0 = clear the SID (no answer)
       SID_ACK   ['S', 0x83, sid lo, sid hi, uid[0..3]]     sent once, only after the full-UID match
     OP_TARGET_SID 0x10  (500 kbit/s only)
       request: [0x10, SID lo, SID hi, session id | op<<7, gen lo, gen hi, 0]
       answer : status 0x8B, detail SES_*  (ACCEPT after the generation is persisted, as TARGET)
     OP_BATCH      0x11  (500 kbit/s only, broadcast; one request, one answer per node in its slot)
       request: [0x11, op, round, token lo, token hi, 0, 0, 0]
       answer : STS_BATCH (9): [9, op, round, SID lo, SID hi, token lo, token hi, st]

   SLOTTED ANSWERS.  A node with a valid SID answers the broadcast-triggered events - the periodic
   DATA ACK (every DATA_ACK_EVERY accepted frames), a DATA NAK, the END2 result and OP_BATCH - after
   (SID - 1) x RESP_SLOT_MS.  All nodes see the same frame at the same bit time, so their slots are
   disjoint in time: two nodes never put ID_DOWN (0x2A1) on the wire at once with different data.
   A node without a SID (V4.4/V4.5 host) answers at once, byte for byte as before. */
#define SID_CHAR          0x53      /* 'S'                                                                 */
#define SID_REQ_LO        0x01      /* d1: uid[0..5]                                                       */
#define SID_REQ_HI        0x02      /* d1: uid[6..11]                                                      */
#define SID_REQ_SET       0x03      /* d1: SID lo, SID hi                                                  */
#define SID_ANS           0x83      /* d1 of the answer: SID lo, SID hi, uid[0..3]                         */
#define OP_TARGET_SID     0x10      /* V4.6: one-frame session open by SID                                */
#define OP_BATCH          0x11      /* V4.6: broadcast batch request (op, round, token)                   */
#define STS_BATCH         9         /* V4.6 answer to OP_BATCH                                             */
#define BATCH_OP_PING     1         /* st = 0                                                              */
#define BATCH_OP_PROGRESS 2         /* st = percent 0..100, 0xFF = no upload open                          */
#define BATCH_OP_STATUS   3         /* st = 0 idle, 1 session open, 2 uploading, 3 committed, 4 error      */
#define BATCH_MAX_NODES   64        /* SID range 1..64 (SID 0 = unassigned)                                */
#define RESP_SLOT_MS      3         /* ms per SID slot: (SID-1) x this is the node's answer delay          */

/* session answer (status 0x8B), detail = one of the SES_* codes below */
#define STS_SESSION     0x8B
#define SES_ACCEPT      0           /* uid confirmed, the session is open                                 */
#define SES_UID         1           /* tag hit: send me my full 96-bit UID in two frames                  */
#define SES_UID_BAD     2           /* the supplied 96 bits are not this node's: session dropped          */
#define SES_STALE_GEN   3           /* generation not newer (or ambiguous): a replay of an earlier transfer*/
#define SES_NET         4           /* V3.1: sessions exist only on the programming bus, not at 100 kbit/s*/
#define SES_BAD_ID      5           /* V3.1: session id 0 is reserved (it means "not supplied")           */
#define SES_GEN_FAIL    6           /* V3.2: the generation could NOT be persisted - the session is refused */

/* NAK details added in V3.0 */
#define NAK_NO_SESSION  10          /* BEGIN without a confirmed session - the node is not selected      */
#define NAK_BAD_SESSION 11          /* session id does not match the open one                             */
#define NAK_STALE_GEN   12          /* generation not newer: a stale frame from an earlier transfer       */
#define NAK_UID_MISMATCH 13         /* the supplied 96-bit UID is not this node's                         */
/* V4.4: the frame does not name the attempt that is open (or names none at all while an identified
   attempt is open).  Emitted for BEGIN, BEGIN2, END, ABORT, APPLY while an identified attempt is
   locked, for a BEGIN2 whose id is stale (<= the high-water) or conflicts, and as the code of a
   status-8 END2 failure.  A legacy host that never sends an attempt id can only see it while a V4.4
   identified attempt is open on that node. */
#define NAK_ATTEMPT     14

/* V4.4 answer statuses.  Statuses 0 (ACK), 1 (NAK), 2 (IDENT), 3 (READ data) and 5 (PROGRESS) keep
   their V4.3 meaning; 4 was never used.  Status 6 is the identified PROGRESS; statuses 7 and 8 are the
   END2 result and are the ONLY answer to OP_END2 (they carry the attempt id themselves, which the
   ACK/NAK identity block cannot). */
#define STS_PROGRESS      5         /* legacy PROGRESS, s_attId == 0 only                                 */
#define STS_PROGRESS_ID   6         /* V4.4 identified PROGRESS: d1 id_lo, d2..d5 uploaded, d6 open, d7 id_hi */
#define STS_END2_OK       7         /* V4.4 END2 committed: d1 id_lo, d2 id_hi, d3 0, d4..d7 tag          */
#define STS_END2_FAIL     8         /* V4.4 END2 refused/failed: d1 id_lo, d2 id_hi, d3 code, d4..d7 tag  */

/* ---- V3.1: host-seeded discovery rounds ---------------------------------------------------------
   A 40 ms slot is kept (the commissioning decision), but the slot is now derived from the UID *and*
   from a seed the host chooses, and it changes on every round, so two nodes that collide once are
   separated on the next round instead of colliding for ever. Eight slots are no longer a limit: the
   host can mask the slots of the UIDs it has already heard and keep going.

     host -> 0x7E0   d0='I' 0x49, d1=0x00, d2..d3 seed, d4 round, d5 mask lo, d6 flags, d7 mask hi
     node -> 0x7E0   d0='I', d1=0x81, d2..d7 = uid[0..5]
     node -> 0x7E0   d0='I', d1=0x82, d2..d5 = uid[6..9], d6 = floor, d7 = flags

   d1 is 0x00 for a request and 0x81/0x82 for the two answer halves, which is what stops a node from
   reading another node's ANSWER as a request (V3.0 could not tell them apart: every answer re-armed
   every node on the bus). A request with d2..d7 all zero is the V3.0 form and still works.              */
#define ID_DISC         0x7E0
#define DISC_CHAR       0x49        /* 'I'                                                                */
#define DISC_REQ        0x00        /* d1 of a request                                                    */
#define DISC_ANS0       0x81        /* d1 of answer part 0 (uid[0..5])                                    */
#define DISC_ANS1       0x82        /* d1 of answer part 1 (uid[6..9], floor, flags)                      */
#define DISC_ANS2       0x83        /* V4.5: d1 of answer part 2 (uid[6..11]) - the real second half     */
#define DISC_SLOTS      16          /* slots per round, 40 ms each = 640 ms                               */
#define DISC_SLOT_MS    40
#define DISC_MASK_ALL   0xFFFFU
/* A mask of 0 is read as DISC_MASK_ALL: literally it would mean "no slot takes part", which is both useless
   and exactly what the legacy V3.0 request (d2..d7 all zero) sends. See proto.c. */
#define DISC_FRESH      0x01        /* d6 bit0: forget the last (seed,round) - a new sweep may reuse it   */

/* V4.5: PROGRAMMING-MODE REQUEST on 0x7E0 (see proto.c).  The node boots and runs on the 100 kbit/s
   iCan field bus; a session is only allowed at 500 kbit/s (session_net_ok), so the tool wakes the node
   from the field rate:
      request: 0x7E0  d0 'P'  d1..d4 = node tag (uid[0..3], LE; 0 = no node answers)  d5..d7 = 0
      answer : 0x7E0  d0 'P'  d1 = 0  d2..d3 = rate the node is switching to (LE)
   It returns to 100 by itself: after APPLY, or 30 s after the last valid frame. */
#define PROG_CHAR       0x50        /* 'P'                                                                 */
/* BEGIN for objects larger than 65 535 B. The frame is 8 bytes, and BEGIN already spends kind + a u16
   length + a CRC-32 = exactly 7 payload bytes, so a u32 length cannot be added there. BEGIN2 therefore
   sends kind + a 32-bit length and leaves the CRC-32 to OP_END (f[1..4], f[5] = 1 marks it present). */
#define OP_BEGIN2       0x08

/* APPLY commands */
#define APPLY_MODE      1           /* activate design N in D2                     */
#define APPLY_SETTINGS  2           /* re-read config, reload fonts/designs        */
#define APPLY_RESET     3           /* soft reset                                   */
#define APPLY_WIPE      6           /* V2.54: drop every stored object (recovery)   */
#define APPLY_VENDOR    4           /* vendor picture mode (nothing stored)        */
#define APPLY_FLOOR     5           /* set the node address in D2                  */

/* ---- V4.3: response identity block in status 0 (ACK), status 1 (NAK) and status 0x8B -------------
   d2 = the opcode this frame answers (0 = not applicable), d3 = floor_base, d4..d7 = UID_Tag() LE.
   STATUS 2 (IDENT), 3 (READ data) AND 5 (PROGRESS) DO NOT CARRY IT: they have no free byte (status 5
   keeps d7 = 0).  PING and PROGRESS take an optional TARGET TAG in d1..d4, little-endian; all-zero
   keeps the legacy broadcast meaning.  See work\v36\V43_BATCH_UPLOAD_NODE_IDENTITY_DESIGN.md §4.1. */
#define ACK_ID_OP       2           /* d2: answered opcode (0 = not applicable)                    */
#define ACK_ID_FLOOR    3           /* d3: floor_base (0..63)                                       */
#define ACK_ID_TAG      4           /* d4..d7: UID tag, little-endian                               */
#define OP_TAG_LEN      4           /* d1..d4 of PING / PROGRESS: target tag (0 = broadcast)        */

void        PROTO_Init(void);
void        PROTO_Poll(void);                     /* drain the UART, run the machine */
/* Drain only the CAN queue. The menu and the demo call this on every pass: they run their own loop and
   never reach PROTO_Poll, so a menu left open for 12 s used to mean 12 s of frames queued and dropped. */
void        PROTO_PollCan(void);
/* ms since the last frame taken off the CAN bus, 0xFFFF before the first one. An on-panel "CAN alive"
   element wants a duration ("nothing for 3 s"), which a one-shot flag cannot express. */
uint16_t    PROTO_CanAge(void);
uint8_t     PROTO_IsBusy(void);
uint8_t     PROTO_TakeReload(void);   /* V2.52: consume the post-commit reload flag */
/* V3.2: complete a session whose generation is still waiting to be PERSISTED. Call from the main loop on
 * every pass.
 *
 * The ordering is the whole point. A session is NOT open when the 96-bit UID matches; it is open when this
 * function has written the generation to the settings page, read it back and sent the ACCEPT answer. So
 *   - a power cut between the UID confirm and the write leaves NO acknowledged session: the host never saw
 *     an ACCEPT, and on the next boot the old window still stands, so the same transaction cannot be
 *     replayed with the same generation;
 *   - a write that fails refuses the session (SES_GEN_FAIL) and leaves the accepted window untouched, so
 *     the host's retry with the same generation still works.
 * It lives here rather than in the frame handler because it programs flash (about a millisecond, or a page
 * erase when the log fills): nothing that blocks may sit between a received frame and its answer.
 * See docs/stage3-discovery-and-generation.md §2.4. */
void        PROTO_ServiceSession(void);
/* V3.1: exhaustive check of the generation window (gen.h) over every stored value. Costs ~20 ms at boot
   and prints one console line. The comparison decides whether a replayed TARGET is refused, so it is
   tested on the target rather than argued about in a comment. Returns 0 when every case holds. */
uint8_t     PROTO_SelfTest(void);
/* true when nothing has arrived for `ms` ms - the painter waits for this so a repaint never runs while the
   host is streaming an upload (LAYOUT_Render blocks, and the frames would be lost) */
uint8_t     PROTO_Quiet(uint16_t ms);
/* V3.3: quiet on the serial lead AND on the bus. The repaint gate uses this one: a CAN upload keeps
   s_canLastMs fresh, so a long LAYOUT_Render can no longer start while DATA frames are still arriving. */
uint8_t     PROTO_QuietAll(uint16_t ms);
/* msTimer value of the last committed object (OP_END -> STORE_End ok). main.c refuses to repaint for 3 s
   after it, so a pack that is still arriving is not interrupted by a 20 s paint. */
extern volatile uint32_t g_lastCommitMs;

/* runtime */
void        PROTO_ShowFloor(uint8_t code, uint8_t arrows);
uint8_t     PROTO_LastCrep(void);
const char *PROTO_InfoLine(void);

/* the CAN side: ican.c queues received frames and PROTO_Poll drains them (never from the ISR) */
int         PROTO_OnFrame(uint16_t id, const uint8_t *data, uint8_t dlc);
void        PROTO_Apply(uint8_t cmd, uint8_t arg);

#endif
