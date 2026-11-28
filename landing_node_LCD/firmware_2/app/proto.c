//
//  proto.c -- see proto.h.
//
//  Two things to know before reading:
//
//  1. The pack identifies objects by id, but there are three fonts, four designs, three arrows and
//     four backgrounds - and every object of the same kind arrives with the *same* id. The index is
//     inside the payload, at byte offset 4 ("FNT1"<slot>, "LYT1"<index>, "ARR1"<index>, "BGD1"<index>).
//     So BEGIN only records length/CRC and the session opens when the first DATA frame reveals byte 4.
//  2. Acks mirror the host's pacing exactly (one per 4 DATA frames, plus BEGIN/END/APPLY/PING), because
//     both host senders drain one ack per BEGIN and per 4 frames; any other pacing would make them read
//     a stale ack as the result of END.
//
#include "proto.h"
#include "store.h"
#include "nand.h"
#include "layout.h"
#include "font.h"
#include "map.h"
#include "config.h"
#include "uart.h"
#include "ican.h"
#include "usb.h"
#include "lcd.h"
#include "uid.h"                /* V3.0 Stage 3: discovery answers carry the factory UID */
#include "gen.h"                /* V3.1: the one place that decides "is this generation newer?" */
#include <string.h>

static uint8_t  s_crep;
/* V2.52: set by OP_END, consumed by main.c when the bus is quiet (see PROTO_TakeReload) */
static uint8_t  s_reloadPending;
/* see app.h - counted by PROTO_OnFrame(), read by the 'B' bit-rate sweep */
volatile uint16_t g_canFrames;
/* V2.6: when the last CAN frame came off the bus, and whether one ever did. Kept as a *time*, not a
   flag, so PROTO_CanAge() can say "nothing for 3 s" without the scene changing on every frame. */
static volatile uint16_t s_canLastMs;
static volatile uint8_t  s_canSeen;
static uint8_t  s_pendKind, s_pendOn;
static uint32_t s_pendLen, s_pendCrc;
static uint8_t  s_seqExpect;
static uint8_t  s_gapGate;          /* V2.56: set once this transfer's sender has asked OP_PROGRESS */

/* ---------------- V3.0 Stage 3: discovery and temporary sessions -------------------------------
   A 96-bit UID does not fit in a CAN frame, and every byte of a DATA frame is already spoken for
   (d1 = sequence, d2..d7 = six payload bytes - that layout is preserved on purpose, it is what makes
   the transfer recover from lost frames). So targeting happens ONCE, before the transfer:

       discovery (0x7E0 'I')  ->  TARGET with the 32-bit tag  ->  full 96-bit confirmation  ->  session

   After that, an upload command is accepted only by a node that has a CONFIRMED session, which is what
   stops "BEGIN on every node" - the defect the milestone names. A node that is not selected answers
   NOTHING at all, so several nodes can never collide on an answer.
   ------------------------------------------------------------------------------------------------ */
#define SESSION_MS      5000u       /* a session dies after 5 s without a valid in-session frame */

/* V3.2: a session has three states, not a boolean, because "the UID matched" and "the session is open" are
 * different facts and the gap between them is a flash write. See PROTO_ServiceSession(). */
#define SES_NONE        0u          /* no session, or only the TARGET skeleton                        */
#define SES_PENDING     1u          /* UID matched: the generation is NOT persisted yet, NOT open      */
#define SES_OPEN        2u          /* generation persisted and verified, ACCEPT sent: uploads allowed */

typedef struct {
    uint8_t  state;                 /* SES_NONE / SES_PENDING / SES_OPEN                              */
    uint8_t  netAllow;              /* V3.2: the link this session was opened on may carry sessions    */
    uint8_t  id;                    /* host-chosen session id (transport only, never an identity)     */
    uint16_t gen;                   /* V3.1: 16-bit now - the host walks it forward, one transfer at a
                                     *       time. Persisted in the settings page (config.c), because a
                                     *       RAM-only copy made a reboot reopen any old transaction.       */
    uint8_t  op;                    /* 1 = graphics, 2 = firmware (bit 7 of TARGET d5 in V3.1)        */
    uint8_t  uidHave;               /* bit0 low half received, bit1 high half                         */
    uint8_t  uid[12];
    uint16_t deadline;              /* msTimer value after which the session is dropped               */
} Session;

static Session  s_ses;
static uint16_t s_lastGen;          /* highest generation accepted AND persisted                     */
static uint8_t  s_srcCan;           /* the frame being handled came off the bus, not the UART/USB     */

/* ---- V3.1 discovery round state --------------------------------------------------------------
   The host seeds each round, so these three bytes are all a node needs to answer: which request it
   is answering, when, and which half to send next. `s_discSeen` is the duplicate guard - the same
   (seed,round) twice must not produce four answer frames. */
static uint8_t  s_discPart = 0xFF;  /* 0xFF = no answer pending, else the half to send                */
static uint16_t s_discAt;           /* when to send it, msTimer                                       */
static uint8_t  s_discRound;        /* round of the request being answered                            */
static uint16_t s_discSeed;         /* its seed (the slot depends on it, so the host can predict it)   */
static uint8_t  s_discSeen;         /* 1 = s_discSeed/s_discRound hold a request already handled       */

/* The slot this board answers in, for one (seed, round).
 *
 * 40 ms per slot is kept from the commissioning decision; what changed in V3.1 is where the slot
 * comes from. V3.0 used `8 + (tag & 7)`: eight slots for every unassigned board on the bus, so with
 * 20 boards a collision was not possible but CERTAIN, and two boards that share a 32-bit tag (the
 * user's second case) collided on every single round - neither could ever be discovered, and the
 * host could not even tell that two were there, because both frames die on the same bit and the
 * bus reports an error frame instead.
 *
 * Now: all three UID words are mixed with the seed and the round, so
 *   - a shared tag (uid[0..3]) cannot pin two boards to the same slot,
 *   - a collision in one round is a different slot in the next round (the round is an input),
 *   - the host can compute the same value and mask the slots of the UIDs it already has.
 * The mixing is 32-bit integer arithmetic only, because tools/lcd-disc-sim.js replicates it byte for
 * byte to prove convergence, and a float or a division by a variable would be a portability trap.
 */
static uint8_t disc_slot(uint16_t seed, uint8_t round)
{
    uint32_t h = UID_Word(0) ^ (UID_Word(1) * 0x9E3779B1UL) ^ (UID_Word(2) * 0x85EBCA77UL);

    h ^= ((uint32_t)seed << 16) | (uint32_t)round;
    h += 0x9E3779B9UL;
    h ^= h >> 16;  h *= 0x7FEB352DUL;
    h ^= h >> 15;  h *= 0x846CA68BUL;
    h ^= h >> 16;

    return (uint8_t)(h & (uint32_t)(DISC_SLOTS - 1));
}

/* V3.2: may a session be opened on the link this frame arrived on?
 *
 * The programming network is the dedicated 500 kbit/s link; the 100 kbit/s iCan bus is the running lift and
 * must never accept one. Frames from the UART/Mini-USB carriers are programming links whatever rate the
 * board was built for, so they are allowed. This predicate is used at EVERY point where a session can come
 * into existence - TARGET (skeleton) and the 96-bit confirm (activation) - so no path escapes it. */
static uint8_t session_net_ok(void)
{
    return (uint8_t)(!s_srcCan || ICAN_Rate() != 100);
}

static uint8_t session_alive(void)
{
    if (s_ses.state != SES_OPEN) return 0;                 /* pending is NOT alive: nothing may start */
    if ((int16_t)(msTimer - s_ses.deadline) > 0) { s_ses.state = SES_NONE; return 0; }
    return 1;
}

static void session_touch(void)
{
    s_ses.deadline = (uint16_t)(msTimer + SESSION_MS);
}

/* Drop the session completely. Used when the 96-bit confirm does not match: leaving a half-filled
   session behind kept its deadline alive, so a frame from the SAME stale transaction could arrive a
   second later and ride on state it no longer owns. Also used when the generation cannot be persisted:
   a node that cannot remember the transaction must not accept it. */
static void session_drop(void)
{
    s_ses.state   = SES_NONE;
    s_ses.netAllow = 0;
    s_ses.id      = 0;
    s_ses.uidHave = 0;
}

static uint8_t  s_dataCount;

/* msTimer of the last commit; see proto.h. Zero at boot, i.e. old enough for the first paint. */
volatile uint32_t g_lastCommitMs;

// -------------------------------------------------------------- answering ---
static void send_frame(uint8_t status, uint8_t detail, const uint8_t *payload)
{
    uint8_t wire[9];
    uint8_t f[8];
    uint8_t i;

    f[0] = status;
    f[1] = detail;
    for (i = 0; i < 6; i++)
        f[2 + i] = payload ? payload[i] : 0;

    UART_SendByte(UART_FRAME_SYNC);          /* 0xA5 + the 8-byte frame */
    UART_Send(f, 8);

    /* V2.1: the same frame on the Mini-USB. WriteAll and not Write, because a dropped byte here
       costs the host a retransmit of the whole object. */
    wire[0] = UART_FRAME_SYNC;
    for (i = 0; i < 8; i++)
        wire[1 + i] = f[i];
    USB_WriteAll(wire, 9, 50);

    ICAN_Send(ID_DOWN, f);                   /* and on the bus, for a CAN host */
}

static void ack(uint8_t status, uint8_t detail)
{
    send_frame(status, detail, 0);
}

// ------------------------------------------------------------------ apply ---
void PROTO_Apply(uint8_t cmd, uint8_t arg)
{
    switch (cmd)
    {
    case APPLY_MODE:
        if (arg < DESIGN_MAX)
        {
            CFG_SetMode(arg);
            CFG_Save();
            g_scene.mode  = arg;
            g_scene.dirty = 1;
        }
        break;
    case APPLY_SETTINGS:
        CFG_Load();
        FONT_LoadAll();
        LAYOUT_LoadAll();
        LAYOUT_Invalidate();               /* the design/background may have changed under the glass */
        /* V2.25: this used to be LCD_Orientation(orientation). Since V2.19 `orientation` is only the
           180-degree flip (0/1), so a raw write put the panel in PORTRAIT (0x08) whatever the design was -
           right after a pack was applied the design was then painted into the wrong frame and the glass went
           black. The geometry comes from the design, through the one resolver. */
        LAYOUT_SetOrientation(CFG_Mode());
        g_scene.mode  = CFG_Mode();
        g_scene.dirty = 1;
        break;
    case APPLY_RESET:
        NVIC_SystemReset();
        break;
    case APPLY_VENDOR:
        g_scene.dirty = 1;                   /* nothing stored: the renderer falls back */
        break;
    case APPLY_FLOOR:
        floor_base = (uint8_t)(arg & 0x3F);
        CFG_Save();
        break;
    case APPLY_WIPE:
        /* V2.54: wipe the pack over CAN. The store is copy-on-write and never reclaims pages, so every pack
           attempt consumes ~1 350 pages (2.7 MB / 2 KB) and the allocation counter eventually reaches its
           limit - after which writes fail with NAK 5 / NAK 7 and objects stop committing. STORE_Wipe() clears
           the directory AND resets nextPage, so the next upload starts from the first data page again. This
           makes the recovery reachable without a console lead (the board is often only on CAN). */
        (void)STORE_Wipe();
        g_scene.dirty = 1;
        break;
    default:
        break;
    }
}

// -------------------------------------------------------- the state machine ---
static void handle_frame(const uint8_t *f)
{
    uint8_t op = f[0];

    switch (op)
    {
    case OP_PING:
    {
        /* V2.50: ANSWER FIRST. This used to print the clock, the panel id, the USB state, the store report,
           the NAND bus AND run a NAND scratch write/read test *before* send_frame() - so on a board whose NAND
           is slow or busy the IDENT never came out at all: the uploader reported "no answer to PING" while the
           node was demonstrably receiving 0x2A0 (an unknown opcode on the same id was NAKed within a
           millisecond) and the doctor's 0x7E0 was answered normally. Measured 2026-11-24 at 500 kbit/s:
             tx 0x2A0 opcode EE -> rx t2A1 8 01 01 00...   (the frame arrives, the node answers)
             tx 0x2A0 PING  x3  -> nothing, and the console went silent too (the main loop was inside this case)
           Same rule as OP_DATA: nothing that touches the NAND may sit between a received frame and its
           answer. The self-report is a console diagnostic - press 'Q' for it. */
        uint8_t ident[8];

        ident[0] = 1;                                        /* model: LCD node      */
        ident[1] = APP_VERSION_MINOR;                        /* one byte: 50 for 2.50 */
        ident[2] = 3;                                        /* font slots           */
        ident[3] = (uint8_t)(STORE_ObjectMask() | (uint8_t)(STORE_PicMask() << 3));   /* V2.28: bits 3..6 = BGD1 0..3 usable */
        ident[4] = STORE_MapCount();
        ident[5] = CFG_Mode();
        ident[6] = 0;
        ident[7] = 0;                                        /* V2.50: was 2 bytes past the end of ident[6] */
        send_frame(2, 0, ident);                             /* status 2 = IDENT - before any console work */
        break;
    }

    case OP_BEGIN:
        /* V3.0 Stage 3: an upload may only start on a node that was individually selected and whose full
           96-bit UID was confirmed. This is the defence the milestone asks for - a broadcast BEGIN now
           moves nothing, on any node. (A V2.56 host sees NAK 10 here; it must target first.) */
        if (!session_alive())
        {
            ack(1, NAK_NO_SESSION);
            return;
        }
        session_touch();
        s_pendOn    = 1;
        s_pendKind  = f[1];
        s_pendLen   = (uint32_t)f[2] | ((uint32_t)f[3] << 8);
        s_pendCrc   = (uint32_t)f[4] | ((uint32_t)f[5] << 8) |
                      ((uint32_t)f[6] << 16) | ((uint32_t)f[7] << 24);
        s_seqExpect = 0;
        s_dataCount = 0;
        s_gapGate   = 0;                /* V2.56: off until this sender proves it can ask for progress */
        STORE_Abort();
        ack(0, 0);
        break;

    case OP_DATA:
    {
        uint8_t seq = f[1];
        uint8_t payload[6];
        uint8_t rc;

        memcpy(payload, &f[2], 6);

        if (s_pendOn)
        {
            /* The object's index arrives in byte 4 of the first DATA frame, because BEGIN has no free
               byte for it. That byte is the index ONLY for the kinds that carry one there:
                   FNT1 -> the font slot (0..2)        LYT1 -> the design index (0..3)
                   ARR1 -> the arrow index (0..2)      BGD1 -> the design index (0..3)
               MAP1 and SET1 have no index field at all - byte 4 is the row count and the orientation -
               and there is exactly one of each, so they are always stored as index 0.
               Reading payload[4] blindly stored the map as "MAP1 index 4" (its row count), which is
               why IDENT reported objects=0x03 with maps=0 while the map was sitting in NAND. */
            uint8_t objIdx = payload[4];

            if (s_pendKind == STORE_MAP || s_pendKind == STORE_SET)
                objIdx = 0;

            rc = (uint8_t)STORE_Begin(s_pendKind, objIdx, s_pendLen, s_pendCrc);
            s_pendOn = 0;
            if (rc)
            {
                ack(1, rc);
                return;
            }
        }
        if (!STORE_Busy())
        {
            ack(1, 7);                                       /* transfer not open   */
            return;
        }
        if (seq != s_seqExpect)
        {
            /* V2.13 kept one lost frame from killing the whole object by resyncing, but that only moved the
               failure to OP_END (NAK 5): the stream is a plain byte sequence with no offsets, so every frame
               after a loss lands 6 bytes early and no CRC can ever match. Measured consequence: 15/18 and
               14/18 "committed" on every run, always the same large objects - a 1 229 770 B background is
               204 962 frames, and one loss in that many is near-certain.

               V2.56 fixes it at the only place where it can be fixed: a frame that is not next is NOT STORED.
               The store's own accepted count is authoritative, and both senders number DATA frames
               (offset / 6) & 0xFF, so the expected sequence is derivable from it. Rejecting the frame leaves
               the accepted prefix contiguous - nothing is shifted, nothing has to be un-written from NAND -
               and OP_PROGRESS then reports that exact offset, so the host resends the lost frame and
               continues. A loss now costs one frame, not the object.

               This gate is armed only after the sender has asked OP_PROGRESS in THIS transfer (s_gapGate), so a
               sender that cannot resume - the old UART path, for instance - still gets the V2.13 behaviour
               instead of stalling on a resend it has no way to interpret. */
            if (!s_gapGate)
            {
                s_seqExpect = seq;
            }
            else
            {
                uint8_t want = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);

                if (seq != want)
                {
                    s_seqExpect = seq;
                    ack(1, 9);                   /* 9 = gap: ask OP_PROGRESS, resend from that offset */
                    return;
                }
            }
        }
        /* V2.49: ACK FIRST, then store - and ack CAN every 16 frames, not 64.
           Why: STORE_Data programs a 2 KB NAND page when its buffer fills (tPROG ~1 ms, sometimes more), and it
           used to do that *before* the ack. At 500 kbit/s a 2 KB page is 341 frames = ~80 ms of wire, so a page
           program inside one frame's handler overflowed the 32-deep RX queue: BEGIN was dropped, the host kept
           streaming, and the node answered NAK 7 ("transfer not open") half an object later.
           The bytes are checked in RAM already (store.c keeps s_upCrcRun over exactly the payload it accepted),
           so "received" and "verified" are separate facts: this ack says received, OP_END's CRC says verified.
           NAND is never allowed to pace CAN - the only cost of acking early is that a length overflow is then
           reported at OP_END instead of here, and STORE_Data's overflow is deterministic from BEGIN's length. */
        if (s_ses.state == SES_OPEN) session_touch();      /* V3.0: a running transfer keeps its session alive */
        s_seqExpect = (uint8_t)(s_seqExpect + 1);
        s_dataCount++;
        if (s_dataCount >= 16)
        {
            s_dataCount = 0;
            ack(0, s_seqExpect);
        }
        rc = (uint8_t)STORE_Data(payload, 6);
        if (rc)
        {
            STORE_Abort();
            ack(1, rc);
            return;
        }
        break;
    }

    case OP_BEGIN2:
    /* V3.0 Stage 3: same gate as OP_BEGIN - a large-object upload also needs a confirmed session. */
    if (!session_alive())
    {
        ack(1, NAK_NO_SESSION);
        return;
    }
    session_touch();
        /* Same as OP_BEGIN but the length is 32-bit and the CRC-32 follows in OP_END. The object index
           still arrives in byte 4 of the first DATA frame, exactly as for OP_BEGIN. */
        s_pendOn    = 1;
        s_pendKind  = f[1];
        s_pendLen   = (uint32_t)f[2] | ((uint32_t)f[3] << 8) |
                      ((uint32_t)f[4] << 16) | ((uint32_t)f[5] << 24);
        s_pendCrc   = 0;                                     /* OP_END supplies it */
        s_seqExpect = 0;
        s_dataCount = 0;
        STORE_Abort();
        ack(0, 0);
        break;

    case OP_END:
    {
        uint8_t rc;

        /* V3.1: END is one of the three frames with a spare byte, so it carries the session id (d6). A
           stale END from an earlier transfer is then REFUSED instead of committing the wrong CRC against
           the object that is open now - the one hole the 6-byte DATA payload cannot close by itself.
           d6 = 0 means "not supplied" and is accepted, so a V2.56 sender is not broken by this. */
        if (f[6] != 0 && f[6] != s_ses.id)
        {
            ack(1, NAK_BAD_SESSION);
            break;
        }
        if (s_ses.state == SES_OPEN) session_touch();
        /* Big objects could not fit a CRC-32 into their BEGIN frame, so it arrives here: f[1..4] = CRC-32
           and f[5] = 1 when present. Hosts that declare the CRC in BEGIN send zeros here, which is why
           this is conditional rather than unconditional. */
        if (f[5] == 1)
        {
            STORE_SetExpectedCrc((uint32_t)f[1] | ((uint32_t)f[2] << 8) |
                                 ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 24));
        }
        rc = (uint8_t)STORE_End();
        if (rc)
        {
            ack(1, rc);
            break;
        }
        /* V2.52: ACK FIRST, RELOAD LATER. FONT_Load(0..2) + LAYOUT_LoadAll() read the object that was just
           committed back out of NAND - hundreds of milliseconds for a 100 KB font - and doing that here meant
           the next object's BEGIN arrived while the loop was inside the reload: it was never acknowledged
           ("BEGIN not acked (try 1..6) for object 1 (107769 B)"), so a 2.7 MB pack stalled on its second
           object. The reload is now a flag that main.c honours when the bus is quiet. */
        s_reloadPending = 1;
        /* Tell main.c that an object was just committed: it will hold the repaint back for 3 s, because
           in a pack the next object is already on the wire and a 20 s paint would swallow it. */
        g_lastCommitMs = msTimer;
        ack(0, 0);
        break;
    }

    case OP_APPLY:
        /* V3.1: d7 = session id (0 = not supplied). APPLY can reset the node or wipe the pack, so it is
           the last frame that should be accepted on a guess. */
        if (f[7] != 0 && f[7] != s_ses.id)
        {
            ack(1, NAK_BAD_SESSION);
            break;
        }
        PROTO_Apply(f[1], f[2]);
        ack(0, 0);
        break;

    case OP_READ:
    {
        uint8_t  kind = f[1];
        uint8_t  idx  = f[2];
        uint32_t off  = ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 8) | (uint32_t)f[5];
        uint32_t len  = (uint32_t)f[6] | ((uint32_t)f[7] << 8);
        uint8_t  buf[6];
        uint32_t done = 0;

        while (done < len)
        {
            uint16_t n = 6;
            if ((len - done) < 6)
                n = (uint16_t)(len - done);                  /* zero-pad the last reply frame */
            memset(buf, 0, sizeof(buf));
            if (STORE_ObjRead(kind, idx, off + done, buf, n) != 0)
                break;
            send_frame(3, 0, buf);                           /* status 3 = DATA reply */
            done += 6;
        }
        ack(0, 0);                                           /* end of the read      */
        break;
    }

    case OP_ABORT:
        /* V3.1: d1 = session id (0 = not supplied). A node with a live session refuses an abort that names
           a different one, so a stray or replayed ABORT cannot kill somebody else's transfer. */
        if (f[1] != 0 && f[1] != s_ses.id)
        {
            ack(1, NAK_BAD_SESSION);
            break;
        }
        STORE_Abort();
        s_pendOn = 0;
        ack(0, 0);
        break;

    case OP_ARM:
        /* V2.56: the sender says it can resume (it will ask OP_PROGRESS and resend from the answer), so from here
           a DATA frame that is not next is refused instead of shifting the stream. Senders that never send this -
           the old UART path, any older tool - keep the V2.13 resync behaviour exactly as before. */
        s_gapGate   = 1;
        s_seqExpect = 0;
        ack(0, 0);
        break;

    case OP_TARGET:
    {
        /* V3.0 Stage 3, revised in V3.1. Only the node whose 32-bit tag matches answers; every other node
           stays SILENT, so two boards can never collide on an answer and a stale frame can never select
           the wrong one.

              d1..d4 = uid tag (low 32 bits)          d5 = session id 1..127 | op << 7
              d6..d7 = generation, 16-bit little endian (V3.0 spent a byte and had only 8 bits)

           The session id holds `op` in its top bit because a session id of 0 means "not supplied" on
           END/ABORT/APPLY, and ids only need 7 bits. That is how the generation doubled in width without
           growing the frame - the six-byte DATA payload is untouched, which the whole transfer depends on. */
        uint32_t tag = (uint32_t)f[1] | ((uint32_t)f[2] << 8) |
                       ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 24);
        uint8_t  sid = (uint8_t)(f[5] & 0x7Fu);
        uint8_t  op  = (uint8_t)(f[5] >> 7);
        uint16_t gen = (uint16_t)f[6] | ((uint16_t)f[7] << 8);

        if (tag != UID_Tag())
            return;                                     /* not me: no answer, no state change */

        /* V3.1: THE PROGRAMMING NETWORK IS NOT THE FIELD BUS.
           A session is only opened on the dedicated 500 kbit/s programming link. On the 100 kbit/s iCan
           bus - the running lift, the controller listening - a TARGET is refused with a visible answer
           instead of silently opening a session that a stray frame could then use. The 500 kbit/s image
           and the 100 kbit/s field image stay physically separate, and this is the logical half of that
           separation: a field node running at 100 kbit/s cannot be talked into accepting an upload.
           It applies to frames that arrived OVER THE BUS; the UART/USB carriers are programming links too
           and keep working at whatever rate the board was built for. */
        if (s_srcCan && ICAN_Rate() == 100)
        {
            ack(STS_SESSION, SES_NET);
            UART_Debug("target: refused, this is the 100k field bus\r\n");
            return;
        }

        if (sid == 0)
        {
            ack(STS_SESSION, SES_BAD_ID);               /* 0 is reserved: "no id supplied" */
            return;
        }

        /* Generation. A frame from an earlier transfer must never reopen a session, and neither must the
           same one be replayed. GEN_Newer() (gen.h) is a modular compare: window 1..32 767, the ambiguous
           half-window refused, wraparound accepted, and s_lastGen survives a reboot because it is loaded
           from the settings page - the V3.0 copy lived in RAM, so after a power cut ANY non-zero
           generation looked newer and a two-day-old TARGET reopened a session. */
        if (!GEN_Usable(gen) || !GEN_Newer(gen, s_lastGen))
        {
            ack(STS_SESSION, SES_STALE_GEN);
            return;
        }

        /* A newer generation is, by definition, a newer intent, so it pre-empts an object that is still
           open: that transfer's host is gone (crash, power cut, another laptop) and its session id is no
           longer known to anybody, so refusing here would leave the node reachable only by a power cycle.
           STORE_Abort() only clears two flags - no NAND is touched in this path. */
        if (s_pendOn || STORE_UploadOpen())
        {
            STORE_Abort();
            s_pendOn = 0;
            UART_Debug("target: pre-empted an abandoned transfer\r\n");
        }

        s_ses.id       = sid;
        s_ses.gen      = gen;
        s_ses.op       = op;
        s_ses.uidHave  = 0;
        s_ses.state    = SES_NONE;                      /* not open until the full UID matches */
        s_ses.netAllow = session_net_ok();              /* recorded now, re-checked at activation */
        session_touch();
        ack(STS_SESSION, SES_UID);                      /* tag hit: send me my full 96-bit UID */

        UART_Debug("target: tag hit, uid halves wanted\r\n");
        break;
    }

    case OP_UID_LO:
    case OP_UID_HI:
    {
        uint8_t i;
        uint8_t base = (uint8_t)((f[0] == OP_UID_LO) ? 0 : 6);

        if (s_ses.state != SES_NONE || f[7] != s_ses.id) return;  /* not this session, or already confirmed */
        if ((int16_t)(msTimer - s_ses.deadline) > 0) return;

        for (i = 0; i < 6; i++) s_ses.uid[base + i] = f[1 + i];
        s_ses.uidHave |= (uint8_t)((f[0] == OP_UID_LO) ? 1u : 2u);

        if (s_ses.uidHave == 3u)
        {
            /* V3.2: EVERY path into a session passes the network gate. TARGET already refuses the field
               bus, but a session becomes real here, so the check is repeated at the point of activation
               (and again in PROTO_ServiceSession, which is what actually opens it). */
            if (!session_net_ok() || !s_ses.netAllow)
            {
                session_drop();
                ack(STS_SESSION, SES_NET);
                UART_Debug("target: refused, this is the 100k field bus\r\n");
            }
            else if (UID_Matches(s_ses.uid))
            {
                /* V3.2: THE ORDERING THAT MATTERS. The UID matches, so the transaction may exist - but the
                   session is NOT open and NO answer is sent yet. It becomes open only when its generation is
                   on the settings page and read back: PROTO_ServiceSession() does that from the main loop and
                   sends the ACCEPT. A power cut in between therefore leaves no acknowledged session, and on
                   the next boot the OLD window still stands, so this generation cannot be replayed either. */
                s_ses.state = SES_PENDING;
                session_touch();
                UART_Debug("target: uid confirmed, waiting for the generation to persist\r\n");
            }
            else
            {
                /* V3.1: drop it completely, not just the state. A half-filled session whose deadline is
                   still alive is state that a frame from the same stale transaction can arrive into. */
                session_drop();
                ack(STS_SESSION, SES_UID_BAD);          /* 96-bit mismatch: never accept on a tag alone */
                UART_Debug("target: uid mismatch, session dropped\r\n");
            }
        }
        else
        {
            session_touch();
        }
        break;
    }

    case OP_PROGRESS:
    {
        /* V2.55: "how far did you get?" - the answer that makes a CAN upload resumable.
           Answer on 0x2A1: status 5 = PROGRESS, detail 0, D2..D5 = bytes accepted (little endian), D6 = 1 while
           a transfer is open. A single lost frame over CAN used to cost the whole object (the stream shifts and
           only END's CRC notices). Now the host sends a window, asks this, and continues from the byte the node
           really has - so loss costs one window, never the object. Large objects (1.2 MB backgrounds) only
           become possible this way. */
        uint8_t  p[8];
        uint32_t n = STORE_Uploaded();

        /* asking for progress is what arms the V2.56 gap gate for this transfer: only a sender that can resume
           may have frames refused */
        if (STORE_UploadOpen())
            s_gapGate = 1;

        /* no transfer open: report 0 and open=0, so the host can tell "nothing yet" from "in progress" */
        if (!STORE_UploadOpen())
            n = 0;

        p[0] = (uint8_t)(n & 0xFF);
        p[1] = (uint8_t)((n >> 8) & 0xFF);
        p[2] = (uint8_t)((n >> 16) & 0xFF);
        p[3] = (uint8_t)((n >> 24) & 0xFF);
        p[4] = STORE_UploadOpen();
        p[5] = 0;
        p[6] = 0;
        p[7] = 0;
        send_frame(5, 0, p);
        break;
    }

    default:
        ack(1, 1);                                           /* bad opcode           */
        break;
    }
}

// ---------------------------------------------------------------- runtime ---
void PROTO_ShowFloor(uint8_t code, uint8_t arrows)
{
    code &= 0x3F;
    if (g_scene.code == code && g_scene.arrows == arrows)
        return;
    g_scene.code   = code;
    g_scene.arrows = arrows;
    g_scene.dirty  = 1;
}

uint8_t PROTO_LastCrep(void)
{
    return s_crep;
}

const char *PROTO_InfoLine(void)
{
    return MAP_InfoLine();
}

int PROTO_OnFrame(uint16_t id, const uint8_t *data, uint8_t dlc)
{
    /* V2.6: EVERY frame that comes off the bus counts, the alive frame included. Until now the 0x7E0
       branch returned first, so a segment that only carried "NODE ALIVE" counted zero frames and the
       'B' sweep reported "0 frame(s)" at the very rate that was working. */
    g_canFrames++;
    s_canLastMs = (uint16_t)msTimer;
    s_canSeen   = 1;

    /* V2.43: 0x7E0 is the doctor's OWN address - request and answer both travel on it, because a dedicated
       id names the function, not the direction (0x7E0 is not an iCan address, so the controller ignores
       everything sent or received there). Request: d0 = 0, d2 bit0 = 1, d3 = floor (0 = every node).
       Answer: d0 = 'N'. The d0 test is required, not cosmetic: d2 of an answer carries the version major,
       whose bit0 is set for an odd minor/major pair, so without it a node would answer another node's
       answer and two nodes on the bench would echo each other forever. */
    if (id == ID_DISC && dlc == 8 && data[0] == DISC_CHAR)   /* 'I' - identity request (V3.1 form) */
    {
        /* V3.1 identity request - the framing is in proto.h. Two things this block has to get right.

           (1) AN ANSWER IS NOT A REQUEST. d1 = DISC_REQ marks a request; the two answer halves use
               DISC_ANS0/DISC_ANS1. V3.0 tested only d0, so every answer re-armed every node: on a bench
               with two boards each board kept scheduling rounds from the other's answers, and a single
               board re-announced itself once per answer for ever. The slot does not change the fact
               that this is a bus flood, so it is fixed here rather than worked around in the tool.

           (2) THE SLOT IS DERIVED FROM THE UID, THE SEED AND THE ROUND - disc_slot(). V3.0 used
               `8 + (tag & 7)`: eight slots shared by every unassigned board (20 boards cannot fit), two
               boards sharing a 32-bit tag collided on every round for ever, and slots 8..15 overlapped
               the floors 8..15 they were meant to avoid. All three are gone: the round is an input, so a
               collision in one round is a different slot in the next, and the host seeds the round.

           The delay is SCHEDULED, never slept in the RX path: blocking here would break the one rule this
           bench earned, that nothing may sit between a received frame and its answer. */
        uint16_t seed, mask;
        uint8_t  round, flags, slot;

        if (data[1] != DISC_REQ)
            return 1;                                   /* one of the two answer halves: ignore it */

        seed  = (uint16_t)data[2] | ((uint16_t)data[3] << 8);
        round = data[4];
        mask  = (uint16_t)data[5] | ((uint16_t)data[7] << 8);
        flags = data[6];

        /* A ZERO MASK MEANS "EVERY SLOT". Read literally, mask 0 says "no slot takes part", i.e. the whole
           field stays silent - and the legacy V3.0 request (d2..d7 all zero) IS mask 0, so an older tool
           would have been answered by nobody and would have concluded the bus was dead. A host that
           forgets to fill d5/d7 gets the same answer. There is no use for a request that asks nobody, so
           zero is redefined as "all": one byte less to get wrong, and the legacy form keeps working. */
        if (mask == 0)
            mask = DISC_MASK_ALL;

        /* The V3.0 request form is always a FRESH sweep - otherwise a second identical legacy request in
           the same power cycle would be deduplicated and the tool would report a dead board. */
        if ((data[2] | data[3] | data[4] | data[5] | data[6] | data[7]) == 0)
            flags |= DISC_FRESH;

        if (flags & DISC_FRESH)
            s_discSeen = 0;

        if (s_discSeen && s_discSeed == seed && s_discRound == round)
            return 1;                                   /* the host retried the same round: answer once */

        s_discSeen  = 1;
        s_discSeed  = seed;
        s_discRound = round;
        slot        = disc_slot(seed, round);

        UART_Debug("can 7E0: identity round ");
        UART_DebugNum(round);

        if ((mask & (uint16_t)(1u << slot)) == 0)
        {
            s_discPart = 0xFF;                          /* this slot is covered: stay silent */
            UART_Debug(" slot ");
            UART_DebugNum(slot);
            UART_Debug(" masked\r\n");
            return 1;
        }

        s_discPart = 0;
        s_discAt   = (uint16_t)(msTimer + (uint16_t)slot * DISC_SLOT_MS);
        UART_Debug(" slot ");
        UART_DebugNum(slot);
        UART_Debug("\r\n");
        return 1;
    }

    if (id == 0x7E0 && dlc == 8 && data[0] != 0x4E && (data[2] & 0x01))   /* v2.4 bench: NODE ALIVE */
    {
        /* V2.40: CAN DOCTOR. Until now this branch only printed to the console - a node proved "something on
           the bus is alive" and nothing else. Now it ANSWERS on the SAME address with what the shaft
           diagnosis needs:

               data[3] of the request = the floor to interrogate, 0 = every node
               reply: d0 'N', d1 floor (menu "node address", 0..63), d2 version major, d3 version minor,
                      d4 flags (1 = content ready, 2 = pictures present, 4 = out of service now,
                                8 = CAN is not at 100 kbit/s), d5 uptime/5 s, d6 TEC, d7 REC

           One floor at a time, so two nodes can never collide on the answer and "floor 7 did not reply" is a
           statement about floor 7 and not about arbitration. A broadcast (d3 = 0) is for "who is there" only:
           two nodes answering the same id can lose an arbitration, which is why the scan asks floor by floor.
           A node with floor_base = 0 stays silent on purpose - that is "not configured", not a fault. */
        uint8_t want = data[3];
        uint8_t fl   = floor_base;

        UART_Debug("can 7E0: NODE ALIVE (want floor ");
        UART_DebugNum(want);
        UART_Debug(", this node ");
        UART_DebugNum(fl);
        UART_Debug(")\r\n");

        if (want == 0 || want == fl)
        {
            uint8_t  r[8];
            uint32_t esr = CAN1->ESR;

            r[0] = 0x4E;                                     /* 'N' - a node answer */
            r[1] = fl;
            r[2] = (uint8_t)APP_VERSION_MAJOR;
            r[3] = (uint8_t)APP_VERSION_MINOR;
            r[4] = (uint8_t)((STORE_IsReady() ? 1 : 0) |
                             (STORE_PicMask() ? 2 : 0) |
                             (g_scene.oos ? 4 : 0) |
                             ((ICAN_Rate() != 100) ? 8 : 0));
            r[5] = (uint8_t)(msTimer / 5000UL);
            r[6] = (uint8_t)((esr >> 16) & 0xFF);            /* TEC */
            r[7] = (uint8_t)((esr >> 24) & 0xFF);            /* REC */
            ICAN_Send(0x7E0, r);                             /* V2.43: the answer goes back on the same id */
        }
        return 1;
    }

    if (id == ID_UP)
    {
        /* V3.1: TARGET has to know whether this frame arrived on the bus or on a cable, because a session
           may only be opened on the programming link and never on the 100 kbit/s field bus. Set and
           cleared around the one call, so no other handler can observe a stale value. */
        s_srcCan = 1;
        handle_frame(data);
        s_srcCan = 0;
        return 1;
    }
    if (id == 0x010 && dlc == 8)                             /* the controller's floor frame */
    {
        uint8_t code   = (uint8_t)((data[1] & 0x3F) | ((data[4] & 0x30) << 2));
        uint8_t arrows = (uint8_t)((data[4] >> 4) & 0x03);
        uint8_t floorc = (uint8_t)(data[1] & 0x3F);           /* the 6-bit code alone */
        uint8_t k;
        s_crep = floorc;
        /* TRACE: every floor frame the node takes off the bus, raw and decoded. The glass's number comes
           from nowhere else, so "does the node see the frame?" is answered here instead of guessed from the
           panel. A real bus carries this ~0.6 times a second, so it is not a flood. */
        UART_Debug("can 010:");
        for (k = 0; k < 8; k++)
        {
            UART_Debug(" ");
            UART_DebugHex(data[k]);
        }
        UART_Debug(" -> code=");
        UART_DebugNum(code);
        UART_Debug(" arrows=");
        UART_DebugNum(arrows);
        if (code == 50)
            UART_Debug("  -> OUT OF SERVICE (50)");
        else if (code == 52)
            UART_Debug("  -> OUT OF SERVICE - F (52)");
        UART_Debug("\r\n");

        /* V2.9: 50 and 52 are the two out-of-service codes again - the pack's designer types the wording
         * into the ET_OOS / ET_OOSF elements and the floor box keeps the last real floor underneath.
         *
         *   50  -> ET_OOS   ("Out of Service")
         *   52  -> ET_OOSF  ("Out of Service - F"); 52 + (3<<6) is the vendor's NOSIGNAL_FLOOR and lands
         *         in the same state, so no-signal and oos-f share one box on purpose.
         *
         * V2.8 briefly gave 50 to the map instead; a controller that sends 50 then showed a floor number
         * where the panel must say out-of-service, which is what the field saw.
         */
        if (floorc == 50)
        {
            if (g_scene.oos != 1) { g_scene.oos = 1; g_scene.dirty = 1; }
        }
        else if (floorc == 52)
        {
            if (g_scene.oos != 2) { g_scene.oos = 2; g_scene.dirty = 1; }
        }
        else
        {
            if (g_scene.oos) { g_scene.oos = 0; g_scene.dirty = 1; }
            PROTO_ShowFloor(code, arrows);
        }
        /* Persist what the landing is showing: the controller only sends this frame when the state CHANGES,
           so a restart would otherwise paint the default screen and wait for the next change. */
        CFG_SetScene(g_scene.code, g_scene.arrows, g_scene.oos);
        return 1;
    }
    if ((id == 0x02C || id == 0x02D) && dlc == 8)            /* this landing's call lamps */
    {
        uint8_t idx  = (uint8_t)(floor_base & 0x3F);
        uint8_t mask = (uint8_t)(1U << (idx % 8));
        uint8_t on   = (uint8_t)((data[idx / 8] & mask) ? 1 : 0);
        if (id == 0x02C)
        {
            if (g_scene.callUp != on)
            {
                g_scene.callUp = on;
                g_scene.dirty = 1;
                UART_Debug(on ? "can 02C: call lamp UP on\r\n" : "can 02C: call lamp UP off\r\n");
            }
        }
        else
        {
            if (g_scene.callDn != on)
            {
                g_scene.callDn = on;
                g_scene.dirty = 1;
                UART_Debug(on ? "can 02D: call lamp DOWN on\r\n" : "can 02D: call lamp DOWN off\r\n");
            }
        }
        return 1;
    }
    if (id == ID_STOPS && dlc == 8)                          /* assigned stops bitmask */
    {
        if (memcmp(g_scene.stops, data, 8) != 0)
        {
            memcpy(g_scene.stops, data, 8);
            g_scene.stopsValid = 1;
            g_scene.dirty = 1;
        }
        return 1;
    }

    /* TRACE: a frame the node takes off the bus but does not act on. Printed so that "the bus is alive but
       the display ignores the frame" can be told apart from "nothing arrives at all" - every other line of
       this function only speaks when it *does* something. The real bus carries a handful of these per
       second (0x023 door, 0x031/0x033 panel, 0x0B0/0x0E0 ...), which is nothing at 921 600 baud. */
    {
        uint8_t k;
        UART_Debug("can ");
        /* one call: UART_DebugHex() emits the "0x" itself, so splitting the id in two bytes printed
           "0x00x23" and made the log harder to read than the bus */
        UART_DebugHex(id);
        UART_Debug(" [");
        UART_DebugNum(dlc);
        UART_Debug("]");
        for (k = 0; k < dlc && k < 8; k++)
        {
            UART_Debug(" ");
            UART_DebugHex(data[k]);
        }
        UART_Debug("  (not for this node)\r\n");
    }
    return 0;
}

// ------------------------------------------------------- the byte parser ---
// One parser, both serial carriers. V2.1 added the Mini-USB as a second source of the same bytes:
// proto_byte() does not care whether the byte came from USART1 or from the CDC endpoint, so a frame
// sent over USB is handled exactly like one that arrived on the PROGRAM lead.
static uint8_t  s_inFrame;
static uint8_t  s_count;
static uint8_t  s_buf[8];
static uint32_t s_lastByte;

// ------------------------------------------------------------------ start ---
void PROTO_Init(void)
{
    memset(&g_scene, 0, sizeof(g_scene));
    g_scene.mode = CFG_Mode();
    s_pendOn  = 0;
    s_crep    = 0xFF;
    s_inFrame = 0;
    s_count   = 0;

    /* V3.1: the generation window starts at the value the SETTINGS PAGE holds, not at zero. This one line
       is the difference between "a reboot cannot reopen an old session" and V3.0, where a power cut reset
       the window and any non-zero generation was accepted again - so a TARGET captured two days earlier
       would reopen a session on the fresh boot. CFG_Load() has already run (main.c loads the settings
       before it starts the protocol). */
    memset(&s_ses, 0, sizeof(s_ses));
    s_lastGen  = CFG_GenGet();
    s_srcCan   = 0;
    s_discPart = 0xFF;
    s_discSeen = 0;
}

static void proto_byte(uint8_t b)
{
    s_lastByte = msTimer;

    if (!s_inFrame)
    {
        if (b == UART_FRAME_SYNC)
        {
            s_inFrame = 1;
            s_count   = 0;
        }
        else if (b == 'U')
        {
            /* One-byte link test. A single 'U' that comes back as "U OK" proves the wire in both
               directions without knowing anything about frames. Answered on both carriers, because
               which one the host is watching is not something the node needs to know. */
            UART_SendStr("U OK\r\n");
            USB_SendStr("U OK\r\n");
        }
        else if (b == 'L')
        {
            LCD_SelfTest();              /* pin-level LCD report on demand (V2.1) */
        }
        else if (b == 'T')
        {
            /* cycle the bench patterns 1..6 (R, G, B, white, black, colour bars) and freeze the paint
               loop, so "is anything on the glass?" is answered without a re-flash or an instrument */
            static uint8_t pat = 1;
            LCD_TestPattern(pat);
            pat = (uint8_t)(pat >= 6 ? 1 : pat + 1);
        }
        else if (b == 'S')
        {
            /* toggle the padded WR strobe and repaint: if the screen lights up here, the panel needed
               longer write pulses than the vendor's tight loop gives it */
            LCD_SlowMode(lcd_slow ? 0 : 1);
        }
        else if (b == 'N')
        {
            /* Bench test of the cheap path: cycles real floor CODES (2,3,4,5,2,...) through the same entry a
               bus frame uses - a code with no map row keeps the design, so this is a pure number change. The
               render log then says whether it took the partial path and how many ms it cost. Nothing goes on
               the CAN bus, so it is safe next to a live controller. */
            static uint8_t nstep = 0;
            uint8_t frame[8];
            uint8_t code = (uint8_t)(2 + (nstep % 4));

            nstep++;
            memset(frame, 0, sizeof(frame));
            frame[1] = code;                       /* d[1] bits 0-5 = the CREP code */
            UART_Debug("inject 0x010 floor=");
            UART_DebugNum(code);
            UART_Debug("\r\n");
            PROTO_OnFrame(0x010, frame, 8);
            g_scene.dirty = 1;
        }
        else if (b == 'A')
        {
            /* Arrows-only test: keep the floor code, cycle the arrows 0 -> up -> down -> both through the same
               entry a bus frame uses (PROTO_ShowFloor), so the arrow boxes can be watched on their own. On the
               bench this is the quickest way to see that the arrows element paints and that a change to it
               repaints only its own box. */
            static uint8_t astep = 0;
            uint8_t code = g_scene.code ? g_scene.code : 2;

            astep = (uint8_t)((astep + 1) & 3);
            UART_Debug("inject 0x010 arrows=");
            UART_DebugNum(astep);
            UART_Debug(" (floor ");
            UART_DebugNum(code);
            UART_Debug(")\r\n");
            PROTO_ShowFloor(code, astep);
            g_scene.dirty = 1;
        }
        else if (b == 'F')
        {
            /* LCD write-rate probe: fill a known area and print the time, so "how fast can this panel be
               written" becomes a measurement instead of a cycle-count guess. 20 000 px is small enough to
               stay inside the watchdog period (LCD_FillArea feeds it) and large enough to time in ms. */
            uint32_t fT0 = msTimer;
            uint16_t fMs;

            LCD_FillArea(0, 0, 200, 100, 0x00102030UL);
            fMs = (uint16_t)(msTimer - fT0);
            UART_Debug("lcd fill: 20000 px in ");
            UART_DebugNum(fMs);
            UART_Debug(" ms = ");
            UART_DebugNum((uint16_t)(((uint32_t)fMs * 1000UL) / 20000UL));
            UART_Debug(" us/px\r\n");
            g_scene.dirty = 1;                    /* put the picture back on the next pass */
        }
        else if (b == 'R')
        {
            /* NAND call-cost probe. The render log showed ~50 ms per STORE_ObjRead whatever its length;
               this splits that into a call that carries no page read at all (ReadID) and real reads of 64 B
               and 512 B, so "is it the tR wait, the byte loop or the directory" becomes measurable. */
            static uint8_t  nbuf[512];
            uint32_t t0, idT, r64T, r512T, r10T;
            uint16_t i;
            uint8_t  bad = 0;

            t0 = msTimer; (void)NAND_ReadID();                       idT   = msTimer - t0;
            t0 = msTimer; if (STORE_ObjRead(STORE_BG, 0, 0, nbuf, 64) != 0) bad |= 1;  r64T  = msTimer - t0;
            t0 = msTimer; for (i = 0; i < 10; i++) { if (STORE_ObjRead(STORE_BG, 0, 0, nbuf, 64) != 0) bad |= 2; } r10T = msTimer - t0;
            t0 = msTimer; if (STORE_ObjRead(STORE_BG, 0, 0, nbuf, 512) != 0) bad |= 4;  r512T = msTimer - t0;

            UART_Debug("nand: id=");
            UART_DebugNum(idT);
            UART_Debug(" ms  64B=");
            UART_DebugNum(r64T);
            UART_Debug(" ms  x10=");
            UART_DebugNum(r10T);
            UART_Debug(" ms  512B=");
            UART_DebugNum(r512T);
            UART_Debug(" ms  bad=");
            UART_DebugNum(bad);
            UART_Debug("\r\n");
        }
        else if (b == 'Z')
        {
            /* V2.51: wipe the pack. The recovery key for a node whose content is unusable or incomplete - the
               directory is cleared, the pages are released and the node falls back to the vendor look, so the
               next upload starts from a known state instead of on top of a half pack.
                   Z  -> "store wipe: ok (pack removed)", content: none, pack: fonts 0/9 ... */
            int rc = STORE_Wipe();
            UART_Debug("store wipe: ");
            UART_Debug(rc == 0 ? "ok (pack removed)\r\n" : "FAILED (the directory did not commit)\r\n");
            g_scene.dirty = 1;
        }
        else if (b == 'Q')
        {
            /* V2.50: this is the self-report OP_PING used to run BEFORE answering - clock, panel id, USB, the
               store report and a NAND scratch write/read test. It is a console diagnostic, so it lives on the
               console now: pressing Q is the only thing that pays for a NAND test, and a PING on the bus is
               answered immediately instead of after it. */
            UART_Debug("clock: ");
            UART_DebugNum(g_core_hz / 1000UL);
            UART_Debug(" kHz core, ");
            UART_DebugNum(g_apb2_hz / 1000UL);
            UART_Debug(" kHz apb2\r\n");
            UART_Debug("panel: id=");
            UART_DebugHex(LCD_ReadID());
            UART_Debug("\r\n");
            USB_DbgPrint();
            STORE_DbgPrint();
            NAND_DbgPrint();
            /* V2.52: NAND_SelfTestPrint() used to be here too. It writes and reads a scratch page, and with the
               console ring flushed by the main loop that meant Q printed nothing at all (measured: 0 bytes in
               9 s). Q is a diagnostic and must never block; the scratch test stays on its own key ('R'). */
            UART_Debug("Q: done (NAND scratch test is 'R')\r\n");
        }
        else if (b == 'B')
        {
            /* Bit-rate sweep. The node hears edges but decodes no frame, so before blaming the wire:
               program each plausible rate for 1.2 s and count the frames that decode. The rate at which
               frames appear IS the bus rate; if no rate decodes anything, the waveform is not CAN at all
               (transceiver / pair / level) and no register setting will help.
               prescaler = APB1(36 MHz) / (10 tq * bitrate):  36 = 100k, 29 = 125k, 18 = 200k,
               14 = 250k, 7 = 500k */
            static const uint8_t  presets[5] = { 36, 29, 18, 14, 7 };
            static const uint16_t kbps[5]    = { 100, 125, 200, 250, 500 };
            uint8_t i;

            UART_Debug("can sweep: listening 1.2 s at each rate\r\n");
            for (i = 0; i < 5; i++)
            {
                uint16_t n0;
                uint16_t id;
                uint8_t  d[8], l;
                uint32_t t0;

                ICAN_SetBitrate(presets[i]);
                n0 = g_canFrames;
                t0 = msTimer;
                while ((uint32_t)(msTimer - t0) < 1200U)
                {
                    IWDG->KR = 0xAAAA;
                    while (ICAN_Pop(&id, d, &l))      /* the queue is ours while this runs */
                        PROTO_OnFrame(id, d, l);
                }
                UART_Debug("can ");
                UART_DebugNum(kbps[i]);
                UART_Debug("k: ");
                UART_DebugNum((uint16_t)(g_canFrames - n0));
                UART_Debug(" frame(s)\r\n");
            }
            ICAN_SetBitrate(36);
            UART_Debug("can sweep: back to 100 kbit/s\r\n");
        }
        else if (b == 'J')
        {
            /* V2.41: fire a landing call without a button, so the whole path can be checked on the bench with
               only a dongle on the pair:
                   J  -> sends StdId 0x040 + floor, DLC 1, data 3 (up | down)
               What to look for: the frame on the bus (tools\lcd-can-doctor.js / a trace), and - with the
               controller connected - the registration echo 0x02C/0x02D that main.c turns into PA5/PA2, i.e.
               the button lamp. If floor_base is 0 nothing is sent, which is the "not configured" case. */
            UART_Debug("call: floor ");
            UART_DebugNum(floor_base);
            UART_Debug(" -> id ");
            UART_DebugHex((uint32_t)(0x40 + (floor_base & 0x3F)));   /* DebugHex prints its own 0x */
            UART_Debug(" mask 3");
            if (!floor_base)
                UART_Debug("  (floor not configured - nothing sent; set the node address in the menu)");
            else
                ICAN_SendButton(3);
            UART_Debug("\r\n");
        }
        else if (b == 'K')
        {
            /* CAN self test. Two answers in one line each:
                 1. the error counters - has this node EVER seen a dominant bit on CANH/CANL?
                      rec=0 tec=0 lec=0   -> no: the fault is the wire/transceiver, not the decoder
                      rec>0 lec!=0        -> it hears a bus it cannot decode (bit rate or polarity)
                      tec>0 / "bus off"   -> it transmitted with nobody acknowledging
                 2. an internal loopback (SILM+LBKM) of the floor frame 0x010 code 2: TX into its own RX,
                    with the transceiver disconnected from the pin. Passing proves CAN1, the accept-all
                    filter, the RX0 interrupt and the queue are all working. */
            uint8_t rec, tec, lec, state;
            uint8_t frame[8], back[8];
            uint16_t rid = 0;
            uint8_t  ok;

            ICAN_Counters(&rec, &tec, &lec, &state);
            UART_Debug("can: rec=");
            UART_DebugNum(rec);
            UART_Debug(" tec=");
            UART_DebugNum(tec);
            UART_Debug(" lec=");
            UART_DebugNum(lec);
            UART_Debug(" ");
            UART_Debug((state & 0x04) ? "BUS-OFF" : ((state & 0x02) ? "error-passive" : ((state & 0x01) ? "warning" : "ok")));
            UART_Debug("\r\n");

            /* The RX pin itself, because "rec=255 and nothing is delivered" has two very different
               causes: an idle line (transceiver not driving RXD at all) or a line full of edges
               (floating pin picking up the LCD bus, or a real bus at the wrong bit rate). 20 ms is
               ~200 bit times at 100 kbit/s, so a live bus shows tens of edges and an idle line 0.
               The vendor's ican.c has nothing like this; it is only for our own diagnosis. */
            {
                uint8_t  lvl = (uint8_t)((GPIOB->IDR >> 8) & 1U);
                uint8_t  prev = lvl;
                uint16_t edges = 0, frames = 0;
                uint16_t id2;
                uint8_t  d2[8], l2;
                uint32_t t0 = msTimer;

                /* TWO SECONDS, not 20 ms. One frame at 100 kbit/s lasts ~130 us, so a bus that sends a frame per
                   second lands inside a 20 ms window only about 1 % of the time - the old window could not tell a
                   quiet bus from a sparse one, and that is exactly how "the node is deaf" was mis-diagnosed.
                   Frames arriving during the window are decoded too, so nothing is lost and the trace prints. */
                while ((uint32_t)(msTimer - t0) < 2000U)
                {
                    uint8_t v = (uint8_t)((GPIOB->IDR >> 8) & 1U);
                    if (v != prev) { edges++; prev = v; }
                    while (ICAN_Pop(&id2, d2, &l2))
                    {
                        frames++;
                        PROTO_OnFrame(id2, d2, l2);
                    }
                    IWDG->KR = 0xAAAA;
                }
                UART_Debug("can rx  : PB8=");
                UART_DebugNum(lvl);
                UART_Debug("  edges in 2 s=");
                UART_DebugNum(edges);
                UART_Debug("  frames received=");
                UART_DebugNum(frames);
                UART_Debug("\r\n");
            }

            memset(frame, 0, sizeof(frame));
            frame[1] = 0x02;                      /* floor "2", no arrows */
            ok = ICAN_LoopbackTest(0x010, frame, &rid, back);
            UART_Debug(ok ? "can loopback: TX+RX ok, id=" : "can loopback: NO RETURN, id=");
            UART_DebugHex(rid);
            UART_Debug(" code=");
            UART_DebugNum(back[1]);
            UART_Debug("\r\n");

            /* The loopback above runs in SILENT mode, so it says nothing about the wire. This transmits one
               frame on the real pair: ACK means another node is there (so a deaf receiver is an RX-path fault),
               no ACK means the controller is not on this segment. */
            {
                uint8_t  tb = 0, ta = 0;
                uint32_t tsrBits = 0;
                uint8_t  acked = ICAN_TestAck(&tb, &ta, &tsrBits);

                UART_Debug("can ack  : ");
                if (acked)
                {
                    UART_Debug("ACKed by another node - the pair is alive, so a deaf receiver is the RX path\r\n");
                }
                else
                {
                    UART_Debug("NO ACK - nobody else answering on this pair (tec ");
                    UART_DebugNum(tb);
                    UART_Debug("->");
                    UART_DebugNum(ta);
                    UART_Debug(") tsr=");
                    UART_DebugHex(tsrBits);
                    UART_Debug("\r\n");
                }
            }

            /* Put the cell back into a clean normal-mode receive. The loopback above switches SILM/LBKM on and
               off and the ack test loads a mailbox; without this re-init the cell could stay deaf afterwards -
               which is exactly how "K says frames=0" and "the sweep decodes code=50 two seconds later" were
               both measured on the same bus. ICAN_SetBitrate() rewrites BTR (clearing SILM/LBKM) and cycles
               INRQ, and the RX interrupt is re-armed below. */
            ICAN_SetBitrate((uint8_t)CAN_BAUD_PRESCALER);
            CAN1->IER |= CAN_IER_FMPIE0;
            UART_Debug("can: receiver re-armed\r\n");
            if (ok)
                UART_Debug("can: the MCU side receives; if no \"can 0x...\" line appears, suspect the lead before "
                           "the pair - DTR is BOOT0, and with it released this chip runs ST's ROM loader where "
                           "ICAN_Init() never runs (see docs\\lcd-node-usb-and-boot-trace.md 3.1)\r\n");
        }
        else if (b == 'O')
        {
            /* Bench test of the "out of service" path with no bus and no wire: each press injects ONE
               synthetic 0x010 frame through the same entry point a real frame uses (PROTO_OnFrame) and
               then prints what the scene became, plus whether the active layout even carries the boxes.
               50 -> "out of service", 52 -> "out of service - F", 2 -> a real floor (clears the message).
               Nothing goes on the CAN bus: this only feeds the decoder, so it is safe next to a live
               controller (the vendor firmware has no equivalent; it exists because our RX is unproven). */
            static uint8_t step = 0;
            uint8_t frame[8];
            uint8_t code = (uint8_t)((step == 0) ? 50 : ((step == 1) ? 52 : 2));
            Design *d;
            uint8_t i, hasOos = 0, hasOosF = 0;

            memset(frame, 0, sizeof(frame));
            frame[1] = code;                       /* d[1] bits 0-5 = the CREP code, d[4] bits 4-5 = 0 */
            UART_Debug("inject 0x010 code=");
            UART_DebugNum(code);
            UART_Debug("\r\n");
            PROTO_OnFrame(0x010, frame, 8);
            g_scene.dirty = 1;

            UART_Debug("scene: floor=");
            UART_DebugNum(g_scene.code);
            UART_Debug(" arrows=");
            UART_DebugNum(g_scene.arrows);
            UART_Debug(" oos=");
            UART_DebugNum(g_scene.oos);
            UART_Debug("\r\n");

            d = LAYOUT_Get(MAP_Design());        /* the layout the code actually paints (map row) */
            if (d && d->valid)
            {
                for (i = 0; i < d->count; i++)
                {
                    if (d->el[i].type == ET_OOS)  hasOos  = 1;
                    if (d->el[i].type == ET_OOSF) hasOosF = 1;
                }
            }
            UART_Debug("layout boxes: ET_OOS ");
            UART_Debug(hasOos ? "present" : "MISSING");
            UART_Debug(", ET_OOSF ");
            UART_Debug(hasOosF ? "present" : "MISSING");
            UART_Debug("   (MISSING = add it in the designer and re-send the pack)\r\n");

            step = (uint8_t)((step + 1) % 3);
        }
        else if (b == 'C')
        {
            /* Colour pipeline check. Bars on the glass (two paint paths) plus, on the console, the panel's
               own COLMOD/MADCTL and the first 16 bytes of the stored design-0 background - "BGD1", the
               index/w/h/format and then the first pixel as B, G, R, so the bytes on the glass can be
               compared with the bytes in the pack. */
            uint8_t hd[16];
            uint8_t q;

            LCD_ColourTest();
            if (STORE_ObjRead(STORE_BG, 0, 0, hd, sizeof(hd)) == 0)
            {
                UART_Debug("colour: bg0 stored = ");
                for (q = 0; q < 16; q++)
                {
                    UART_DebugHex(hd[q]);
                    UART_Debug(" ");
                }
                UART_Debug("  (BGD1 idx w h fmt then pixel 0 as B G R)\r\n");
            }
            else
            {
                UART_Debug("colour: no BGD1 stored for design 0 (the glass keeps whatever was there)\r\n");
            }
        }
        else if (b == 'G')
        {
            g_grab = 4;                  /* main loop repaints, then grabs at 1/4 scale (213x120) */
        }
        else if (b == 'H')
        {
            g_grab = 8;                  /* 1/8 scale (106x60) */
        }
        else if (b == 'N')
        {
            LCD_TestPattern(0);          /* unfreeze; the loop repaints the scene on the next pass */
            g_scene.dirty = 1;
            UART_SendStr("normal\r\n");
        }
        return;
    }

    s_buf[s_count++] = b;
    if (s_count == 8)
    {
        s_inFrame = 0;
        handle_frame(s_buf);
    }
}

/* V2.6: the CAN half of PROTO_Poll(), on its own.
 *
 * The menu (MENU_Run/MENU_Demo) draws its own pages and never reaches PROTO_Poll. For as long as it was
 * open every frame the bus sent went into the 8-slot queue and was overwritten - one frame is ~130 us at
 * 100 kbit/s - so a 12 s menu meant a scene minutes old, and the first thing on the glass after leaving
 * the menu was whatever had been there when it was entered. The menu now calls this on every pass.
 */
/* V3.0 Stage 3: sends the two slotted discovery answers when their slot time has come. Driven from the
   main loop rather than from the RX path, so a 40 ms slot never delays the answer to any other frame. */
static void discovery_tick(void)
{
    uint8_t r[8];
    const uint8_t *u;

    if (s_discPart == 0xFF) return;
    if ((int16_t)(msTimer - s_discAt) < 0) return;

    u = UID_Bytes();
    r[0] = DISC_CHAR;                               /* 'I' */
    r[1] = (uint8_t)((s_discPart == 0) ? DISC_ANS0 : DISC_ANS1);

    if (s_discPart == 0)
    {
        r[2] = u[0]; r[3] = u[1]; r[4] = u[2];
        r[5] = u[3]; r[6] = u[4]; r[7] = u[5];
        s_discPart = 1;
        s_discAt   = (uint16_t)(msTimer + 3u);      /* the second half follows 3 ms later */
    }
    else
    {
        r[2] = u[6]; r[3] = u[7]; r[4] = u[8]; r[5] = u[9];
        r[6] = floor_base;
        r[7] = (uint8_t)((STORE_IsReady() ? 1 : 0) | (STORE_PicMask() ? 2 : 0));
        s_discPart = 0xFF;
    }
    ICAN_Send(0x7E0, r);
}

void PROTO_PollCan(void)
{
    uint16_t id;
    uint8_t  data[8], dlc;

    discovery_tick();
    session_alive();                                /* drops a session that timed out */

    while (ICAN_Pop(&id, data, &dlc))
        PROTO_OnFrame(id, data, dlc);
}

/* ms since the last frame taken off the bus; 0xFFFF before the first one. */
uint16_t PROTO_CanAge(void)
{
    if (!s_canSeen)
        return 0xFFFFU;
    return (uint16_t)(msTimer - s_canLastMs);
}

void PROTO_Poll(void)
{
    /* A frame is 0xA5 + 8 bytes on a 2 Mbaud line, so it arrives in well under a millisecond. If a
       partial frame goes quiet for 50 ms the sync byte was stray (a lone 0xA5 after a cable glitch, for
       instance): drop it and hunt for the next one, otherwise one lost byte desynchronises the parser
       for every frame that follows, which is exactly how an upload ends in sequence errors. */
    if (s_inFrame && (msTimer - s_lastByte) > 50)
    {
        s_inFrame = 0;
        s_count   = 0;
    }

    /* carrier 1: USART1, 0xA5 then the 8-byte frame of §2 */
    while (UART_Available())
        proto_byte(UART_ReadByte());

    /* carrier 2 (V2.1): the Mini-USB CDC ring, same bytes, same parser */
    while (USB_Available())
        proto_byte(USB_ReadByte());

    /* the bus carrier: ican.c queued whatever arrived, we do the work here (never in the ISR,
       because a frame can trigger a NAND write) */
    PROTO_PollCan();
}

uint8_t PROTO_IsBusy(void)
{
    return (uint8_t)(STORE_Busy() || s_pendOn);
}

/* V2.52: consume the "an object was committed, reload the content" flag. main.c calls this when the bus is
   quiet, so the NAND reads that reloading costs never delay the answer to a frame. */
uint8_t PROTO_TakeReload(void)
{
    uint8_t r = s_reloadPending;
    s_reloadPending = 0;
    return r;
}

/* V3.1: hand main.c the generation that was just confirmed, once. 0 = nothing to do.
 *
 * Why it is not written here: a settings-page append programs a flash half-word and can erase the page
 * (tens of milliseconds) - the same rule as the post-commit reload, nothing that blocks may sit between a
 * frame and its answer or in the path that accepts the next one. main.c calls this only when no transfer
 * is open. If the node loses power before the write lands, the RAM value is lost and the host's next
 * TARGET (which is always newer) simply re-opens the window - the window never jumps backwards. */
/* V3.2: open a pending session - but only after its generation is safely on the settings page.
 *
 * This is the ordering the review asked for, and it is deliberately NOT done in the frame handler: a settings
 * append programs flash (a millisecond, up to a page erase when the log fills), and nothing that blocks may
 * sit between a received frame and its answer. So the UID confirm only decides "this transaction may exist";
 * the session becomes real HERE, and the ACCEPT the host waits for goes out AFTER the write:
 *
 *   write succeeds -> the accepted window advances, state = SES_OPEN, answer SES_ACCEPT
 *   write fails    -> session dropped, window untouched, answer SES_GEN_FAIL (the host must treat that as
 *                     "no session"; a retry with the same generation is still a valid advance)
 *   power fails    -> no ACCEPT was ever sent, and the OLD window still stands after the reboot, so the
 *                     transaction cannot be replayed either. That is the whole point of the ordering.
 *   deadline first -> dropped silently: as if the confirm had never arrived
 *
 * Called from the main loop on every pass. No transfer can be in flight while a session is pending: BEGIN and
 * BEGIN2 require session_alive(), which is false in SES_PENDING. */
void PROTO_ServiceSession(void)
{
    uint16_t gen;

    if (s_ses.state != SES_PENDING)
        return;

    if ((int16_t)(msTimer - s_ses.deadline) > 0)
    {
        session_drop();
        UART_Debug("target: confirm timed out before persist - no session\r\n");
        return;
    }

    /* The link was vetted when the frame arrived (s_srcCan is meaningless here, outside the RX path), and it
       is vetted again at the confirm. This is the last gate before the session exists. */
    if (!s_ses.netAllow)
    {
        session_drop();
        ack(STS_SESSION, SES_NET);
        return;
    }

    gen = s_ses.gen;

    if (CFG_SetGen(gen) != 0)
    {
        session_drop();
        ack(STS_SESSION, SES_GEN_FAIL);
        UART_Debug("target: generation NOT persisted - session refused\r\n");
        return;
    }

    s_lastGen   = gen;
    s_ses.state = SES_OPEN;
    session_touch();
    ack(STS_SESSION, SES_ACCEPT);          /* the session exists NOW - and not a moment before */
    UART_Debug("target: session open (uid confirmed, generation persisted)\r\n");
}

/* V3.1: exhaustive check of gen.h, run once at boot (main.c prints the result).
 *
 * The generation comparison is the only thing standing between a replayed TARGET and a reopened session,
 * so it is TESTED ON THE TARGET instead of argued about in a comment. For every one of the 65 535 values
 * the settings page could hold, the four decisive cases are checked: +1 (the normal step), +32 767 (the
 * largest unambiguous advance), +32 768 (exactly half way round - must be refused) and the value itself
 * (the same transaction - must be refused). The wrap the host actually uses (0xFFFF -> 0x0002) and the
 * reserved zero are checked once each. A few tens of milliseconds at boot, no RAM, no NAND.
 *
 * n + 1 can land on 0 at g = 0xFFFF; that case is deliberately skipped because 0 is refused by
 * GEN_Usable() before GEN_Newer() is ever asked - the host must go 0xFFFF -> 0x0001, not to 0. */
uint8_t PROTO_SelfTest(void)
{
    uint32_t bad = 0;
    uint32_t o;

    for (o = 1; o <= 0xFFFFUL; o++)
    {
        uint16_t g = (uint16_t)o;
        uint16_t n;

        n = (uint16_t)(g + 1u);
        if (n && !GEN_Newer(n, g)) bad++;              /* the normal step                          */
        n = (uint16_t)(g + (uint16_t)GEN_WINDOW);
        if (n && !GEN_Newer(n, g)) bad++;              /* the largest unambiguous advance           */
        n = (uint16_t)(g + (uint16_t)GEN_AMBIGUOUS);
        if (GEN_Newer(n, g)) bad++;                    /* exactly half way: never newer            */
        if (GEN_Newer(g, g)) bad++;                     /* the same transaction                     */
    }
    if (GEN_Usable(0)) bad++;                          /* 0 means "never targeted"                 */
    if (!GEN_Newer(2, 0xFFFF)) bad++;                  /* the wrap: 0xFFFF -> 0x0002               */
    if (GEN_Newer(0xFFFF, 0x0001)) bad++;              /* and the other way round is not newer     */

    UART_Debug("gen: window 1..");
    UART_DebugNum(GEN_WINDOW);
    UART_Debug(bad ? " FAIL\r\n" : " ok, wrap ok, 0 and +32768 refused\r\n");

    return (uint8_t)(bad ? 1u : 0u);
}

/* Has the line been quiet for `ms` milliseconds?
 *
 * The painter needs this. LAYOUT_Render() blocks for seconds on this bit-banged bus, and while it runs
 * PROTO_Poll() is never called - so every frame the host streams meanwhile is lost, which is how an upload
 * ends in "END -> NAK 7 (transfer not open)" or in a silent node: the first DATA frame of the next object
 * was dropped, so STORE_Begin() never ran. Gating the paint on a gap in the traffic keeps the renderer out
 * of the host's way without changing what is painted - the commit still marks the scene dirty, it is simply
 * drawn once the upload has finished (which is what the protocol promises anyway: content changes on APPLY).
 */
uint8_t PROTO_Quiet(uint16_t ms)
{
    return (uint8_t)((uint32_t)(msTimer - s_lastByte) > (uint32_t)ms);
}


