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
#define DISC_SLOTS      16          /* slots per round, 40 ms each = 640 ms                               */
#define DISC_SLOT_MS    40
#define DISC_MASK_ALL   0xFFFFU
/* A mask of 0 is read as DISC_MASK_ALL: literally it would mean "no slot takes part", which is both useless
   and exactly what the legacy V3.0 request (d2..d7 all zero) sends. See proto.c. */
#define DISC_FRESH      0x01        /* d6 bit0: forget the last (seed,round) - a new sweep may reuse it   */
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
