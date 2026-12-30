//
//  proto.c -- see proto.h.
//
//  Two things to know before reading:
//
//  1. The pack identifies objects by id, but there are three fonts, four designs, three arrows and
//     four backgrounds - and every object of the same kind arrives with the *same* id. The index is
//     inside the payload, at byte offset 4 ("FNT1"<slot>, "LYT1"<index>, "ARR1"<index>, "BGD1"<index>).
//     So BEGIN only records length/CRC and the session opens when the first DATA frame reveals byte 4.
//  2. Acks mirror the host's pacing: one periodic progress ack every DATA_ACK_EVERY accepted DATA frames
//     (64 since V4.2, 16 in V2.49..V4.1 - the serial host waits for one per 64-frame block and the CAN
//     uploader never waits on a progress ack at all), plus BEGIN/END/APPLY/PING. A stale ack must never
//     be readable as the result of END: see the END window of the uploaders.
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
#if ENABLE_MINI_USB
#include "usb.h"                                 /* the Mini-USB carrier, V4.0 switch (app.h) */
#endif
#include "lcd.h"
#include "uid.h"                /* V3.0 Stage 3: discovery answers carry the factory UID */
#include "gen.h"                /* V3.1: the one place that decides "is this generation newer?" */
#include <string.h>

static uint8_t  s_crep;
/* V2.52: set by OP_END, consumed by main.c when the bus is quiet (see PROTO_TakeReload) */
static uint8_t  s_reloadPending;

/* ---- V3.2 DIAGNOSTIC INSTRUMENTATION (compiled out unless -Define DIAG_TRACE=1) -------------------
   The point of these lines is narrow: make every SILENT decision audible. The UID handlers below return
   without printing anything in two places (wrong state / wrong session id, and an expired deadline), so on
   a bench a lost frame and a rejected frame look identical. Everything here is inside #ifdef. */
#if defined(DIAG_TRACE)
static void diag_pid(uint16_t id)
{
    UART_DebugHex((uint8_t)(id >> 8));
    UART_DebugHex((uint8_t)(id & 0xFF));
}
static void diag_pbytes(const uint8_t *d, uint8_t n)
{
    uint8_t i;
    for (i = 0; i < n; i++)
    {
        UART_DebugHex(d[i]);
        UART_Debug(" ");
    }
}
#endif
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
/* V4.4 (S-B1): the identified attempt.  s_attId is the attempt id of the transfer that is open now
   (0 = none: no transfer, or a legacy transfer that carries no id).  s_attHigh is the highest id ever
   accepted since boot; it is never cleared by END2/ABORT2/expiry/TARGET - only by a reboot (it is RAM
   only, so a power cycle resets it, which is what lets a fresh attempt series start at 1 again).
   s_attFailed marks an attempt whose END2 failed: the store is closed, the id stays held, and only
   ABORT2 (or a node-side recovery: expiry, E1, TARGET pre-emption) may release it. */
static uint16_t s_attId;
static uint16_t s_attHigh;
static uint8_t  s_attFailed;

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
    uint8_t  opDone;                /* V4.3: UID half (0x0C or 0x0D) that COMPLETED the pair - the
                                     *       opcode the deferred session answer (SES_ACCEPT /
                                     *       SES_GEN_FAIL / SES_NET) reports in d2 (§4.1)              */
    uint8_t  uid[12];
    uint16_t deadline;              /* msTimer value after which the session is dropped               */
} Session;

static Session  s_ses;
static uint16_t s_lastGen;          /* highest generation accepted AND persisted                     */
static uint8_t  s_srcCan;           /* the frame being handled came off the bus, not the UART/USB     */

/* ---- V3.4: session lifecycle counters ------------------------------------------------------------
 * V3.3 had two outcomes that left no trace anywhere: a pending session that expired before it was
 * serviced (no answer on the bus at all), and a control frame the receive queue could not keep. Both are
 * now counted here, in every build - an increment is two instructions and no I/O - and printed by the
 * DIAG build. Nothing in the protocol depends on them.
 */
static uint16_t s_sesPendingN;      /* UID pair matched: session entered SES_PENDING                   */
static uint16_t s_sesDoneN;         /* SES_ACCEPT sent: generation persisted, session open             */
static uint16_t s_sesExpN;          /* a session (pending or open) expired                             */
static uint16_t s_sesRejNet;        /* refused: not the programming link (SES_NET)                     */
static uint16_t s_sesRejId;         /* refused: session id 0 (SES_BAD_ID)                              */
static uint16_t s_sesRejGen;        /* refused: generation not newer (SES_STALE_GEN)                   */
static uint16_t s_sesRejUid;        /* refused: 96-bit UID mismatch (SES_UID_BAD)                      */
static uint16_t s_sesGenFailN;      /* refused: generation could not be persisted (SES_GEN_FAIL)       */


/* ---- V3.1 discovery round state --------------------------------------------------------------
   The host seeds each round, so these three bytes are all a node needs to answer: which request it
   is answering, when, and which half to send next. `s_discSeen` is the duplicate guard - the same
   (seed,round) twice must not produce four answer frames. */
static uint8_t  s_discPart = 0xFF;  /* 0xFF = no answer pending, else the half to send                */
static uint16_t s_discAt;           /* when to send it, msTimer                                       */
static uint8_t  s_discRound;        /* round of the request being answered                            */
static uint16_t s_discSeed;         /* its seed (the slot depends on it, so the host can predict it)   */
static uint8_t  s_discSeen;         /* 1 = s_discSeed/s_discRound hold a request already handled       */

/* ---- V4.5: the node runs on the 100 kbit/s field bus, 500 kbit/s only while it is being programmed ---
   A graphic upload needs a session, and a session is only ever opened at 500 kbit/s (session_net_ok).
   The node therefore BOOTS at 100 (the iCan controller's rate), and a service request on 0x7E0
   ('P' + the node's tag) switches the cell to 500.  It goes back to 100 by itself: after APPLY, or
   after PROG_IDLE_MS without a valid frame on the bus - a node that stayed at 500 after an abandoned
   upload would be deaf to the lift.  The switch is scheduled a few ms in the future and done in the
   main loop (prog_rate_tick), never inside the RX path: the answer to the request has to leave the
   cell at the OLD rate first, and ICAN_SetRate re-initialises the controller. */
static uint16_t s_rateWant;         /* 0 = nothing pending, else the kbit/s to program                 */
static uint16_t s_rateAt;           /* when, msTimer                                                   */
static uint8_t  s_progOn;           /* 1 = we are in programming mode (cell at 500)                    */
static uint16_t s_progUntil;        /* back to 100 at this msTimer (refreshed by every frame)          */
#define PROG_IDLE_MS 30000u
static void request_rate(uint16_t kbps);            /* V4.5: defined with the ticks, used in the handlers */
static void back_to_field_rate(void);

/* ---- V4.6: temporary runtime SID + the per-node answer slot ------------------------------------
   The SID is RAM only: it is NOT a node identity (that is the 96-bit UID) and it is never written
   to the settings.  A boot has none.  It is set by the SID_LO/SID_HI/SID_SET trio on 0x7E0 and
   cleared by APPLY, by session expiry and by SID_SET with SID 0. */
static uint16_t s_rtSid;            /* 0 = no SID assigned                                          */
static uint8_t  s_rtSidValid;       /* 1 = s_rtSid holds a live SID (1..BATCH_MAX_NODES)            */
static uint8_t  s_sidStage;         /* 0 none, 1 = LO matched, 2 = LO + HI matched                 */
static uint16_t s_sidAt;            /* msTimer of the last matched frame of the trio                */
static uint8_t  s_batchSeen;        /* 1 = s_batchRound/s_batchToken hold a request already answered */
static uint8_t  s_batchRound;
static uint16_t s_batchToken;
static uint8_t  s_lastCommit;       /* 1 = the last END2 of this transfer committed                 */
static uint8_t  s_fieldAfterRsp;    /* V4.6: APPLY answered in the slot - go back to 100 after it  */

/* Pending slotted answers: 0 = periodic DATA ACK, 1 = DATA NAK / END2 result, 2 = OP_BATCH answer.
   Sent in the order 2, 1, 0 when the slot arrives - a NAK is never lost behind a periodic ACK. */
#define RSP_N 3u
static uint8_t  s_rspOn[RSP_N];
static uint8_t  s_rspBuf[RSP_N][8];
static uint16_t s_rspAt[RSP_N];
static void sid_clear(void);        /* V4.6: defined with the answer scheduler, used by session_tick() */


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
/* V3.3: EXACTLY 500 kbit/s for a CAN-originated session.
 *
 * V3.2 rejected only 100 kbit/s ("not the field bus"), which let 125, 200, 250 - and any rate a future
 * board might be built for - open a session. The programming link is defined as the dedicated 500 kbit/s
 * link, so this is a positive test, not a blacklist: anything that is not 500 is refused. A 250 kbit/s
 * bench build is therefore a valid CAN node but NOT a programming link, which is the intended reading of
 * "the programming network must require exactly 500 kbit/s".
 *
 * The UART and Mini-USB carriers are programming links at whatever rate the board runs at; they are not
 * affected, which is also what keeps a mis-built node recoverable over the PROGRAM lead. */
#define CAN_PROG_KBPS 500u

static uint8_t session_net_ok(void)
{
    return (uint8_t)(!s_srcCan || ICAN_Rate() == CAN_PROG_KBPS);
}

/* V3.6: A PURE PREDICATE - IT ASKS, IT NEVER ACTS.
 *
 * "May this session be used right now?" is asked from inside the frame handlers (BEGIN, BEGIN2, DATA,
 * END, APPLY, READ, ABORT). A question asked there must not have a side effect: the handler around it is
 * still deciding what to answer, and the end of a session is not one function's private business - the
 * session owns a NAND transfer whose abort and release have to happen exactly once, in one place.
 *
 * V3.6 DEFECT (fixed here). This function used to write `s_ses.state = SES_NONE` in the expiry test. The
 * cleanup manager session_tick() expires an OPEN session and the transfer it owned, so it looks at
 * `state != SES_OPEN` FIRST and returns. One late frame was therefore enough to destroy the cleanup:
 *
 *     PROTO_PollCan():  session_tick()  ->  drain up to 31 frames  ->  PROTO_ServiceSession()
 *                                            ^ a deadline that passes DURING the drain is caught by a
 *                                              handler's session_alive() call, never by a tick
 *
 * and the result is permanent, not transient: s_pendOn stays 1 (so PROTO_IsBusy() is true for ever - the
 * console stays muted and a later TARGET's pre-emption test no longer sees the store as closed),
 * s_xferOn/s_xferCan keep a transfer that does not exist any more (the serial carrier stays locked out),
 * the STORE upload stays open, and s_sesExpN never counts the expiry.
 *
 * The transition and its cleanup now have exactly one owner: session_tick(). This function only reports.
 * Every caller already refuses on 0, so an expired-but-not-yet-ticked session authorises nothing: the
 * window that remains is "no frame is served", not "a dead session is still usable". */
static uint8_t session_alive(void)
{
    if (s_ses.state != SES_OPEN) return 0;                 /* pending is NOT alive: nothing may start */
    return (uint8_t)((int16_t)(msTimer - s_ses.deadline) <= 0);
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
    s_ses.opDone  = 0;                  /* V4.3: no deferred answer may name a completed half any more  */
}

/* V3.3 AUDIT: THE TRANSPORT THAT OPENS AN UPLOAD OWNS IT UNTIL END OR ABORT.
 *
 * s_xferCan alone was not an ownership record - it was a note used by the expiry cleanup. The first
 * Phase 1 implementation therefore passed the session checks and still let the OTHER carrier act on the
 * open transfer:
 *
 *   CAN BEGIN -> UART DATA            accepted (UART DATA had no check at all)
 *   CAN BEGIN -> UART END (sid 0)     committed, because the serial path tolerates sid 0
 *   CAN BEGIN -> UART ABORT           aborted somebody else's transfer
 *   UART BEGIN -> CAN DATA/END/ARM    accepted as soon as an independent CAN session existed, so a
 *                                     CAN host could inherit a transfer it never opened
 *
 * So ownership is now explicit: s_xferOn says a transfer exists, s_xferCan says which carrier opened it,
 * and DATA/END/ABORT/ARM refuse any frame whose carrier is not the owner. BEGIN/BEGIN2 set it,
 * successful END / ABORT / session expiry / a pre-empting TARGET clear it. Authorisation (the session)
 * and ownership (the carrier) are separate questions and are now answered separately. */
static uint8_t s_xferOn;                /* 1 = a transfer is open (pending or STORE open)   */
static uint8_t s_xferCan;               /* which carrier opened it: 1 CAN, 0 UART/Mini-USB  */
static uint8_t s_dataCount;             /* accepted frames since the last periodic ACK      */
static uint8_t s_dataNak;               /* V4.2: refused frames since the last refusal NAK  */

/* ---- V4.2: THE ANSWER BURDEN OF A STREAMING UPLOAD --------------------------------------------
 * work\v36\CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md §7: every answer the node emits costs one of
 * the three bxCAN transmit mailboxes and one 8-byte frame on a bus the host is already filling. For
 * the 1.38 MB pack the periodic progress ack alone was 14 375 answers of the node's ~33 500.
 *
 *   DATA_ACK_EVERY  the progress ack every N accepted frames. It was 16 in this tree since V2.49;
 *                   both host senders were written against 64: tools\lcd-upload-uart.ps1 writes 576-
 *                   byte blocks (= 64 frames) and waits for the ack after each block (its comment at
 *                   lcd-upload-uart.ps1:300 says so), tools\lcd-upload.js:254 notes "the firmware now
 *                   acks every 64", and the CAN uploader (tools\lcd-can-v36-upload.js) never waits on
 *                   a progress ack at all - it only inspects status 1 (NAK). 64 is therefore the
 *                   value the serial flow control is built on; 16 only tripled the answer load.
 *
 *   DATA_NAK_EVERY  a DATA frame refused for a PERSISTENT reason (no live session, another carrier
 *                   owns the transfer, no transfer open) used to be answered with a NAK for EVERY
 *                   frame: a 12-frame burst produced 12 NAKs (the "NAK storm", audit §Q6/§Q12).
 *                   The first refused frame is still answered at once - the host must see the
 *                   reason - then at most one more after every DATA_NAK_EVERY refused frames while
 *                   the same condition lasts. An accepted DATA frame, BEGIN/BEGIN2, END, ABORT,
 *                   a pre-empting TARGET and session expiry reset the count, so the next refusal is
 *                   prompt again. CAN only: the UART/Mini-USB carriers answer every frame as before
 *                   (they are slow and their hosts wait on every answer).
 * ------------------------------------------------------------------------------------------------ */
#define DATA_ACK_EVERY   64u
#define DATA_NAK_EVERY   64u

/* True when the carrier of the frame being handled may act on the open transfer. */
static uint8_t xfer_owner_ok(void)
{
    return (uint8_t)(!s_xferOn || (s_srcCan == s_xferCan));
}

/* V4.4 (S-B1): true while an IDENTIFIED attempt is open.  Carrier ownership (xfer_owner_ok) is not
   enough for that one: the session id is broadcast by TARGET and shared by every client in the
   session, so a legacy CAN host (BEGIN, BEGIN2 id 0, END, ABORT, APPLY) would otherwise be able to
   abort, commit or wipe an identified attempt it never opened.  While this is true only the frame
   that names the attempt (matching duplicate BEGIN2, matching END2, matching ABORT2) may act; every
   other command is refused BEFORE any STORE_* call and before any transfer state is touched. */
static uint8_t att_locked(void)
{
    return (uint8_t)(s_xferOn && s_attId != 0u);
}

/* V4.2: 1 when a persistent CAN DATA refusal may be answered now - the first one always, then one
   more after every DATA_NAK_EVERY refused frames. Advancing the count is part of the call, so it
   is called once per refused CAN DATA frame and never for the UART/Mini-USB carriers. */
static uint8_t data_nak_due(void)
{
    uint8_t due = (uint8_t)(s_dataNak == 0u);

    if (++s_dataNak >= (uint8_t)DATA_NAK_EVERY)
        s_dataNak = 0u;
    return due;
}

/* Drop an expired session AND the transfer it owned. Called from the main loop.
 *
 * session_alive() stays a pure predicate (it is asked from inside frame handlers, where a side effect
 * would be both surprising and re-entrant); the transition and its cleanup live here, in the one place
 * that runs on every pass of the loop. */
static void session_tick(void)
{
    if (s_ses.state != SES_OPEN)
        return;
    if ((int16_t)(msTimer - s_ses.deadline) <= 0)
        return;                                   /* still alive */

    /* V3.6: AND ONLY THE TRANSFER THAT THIS SESSION'S CARRIER OWNS.
     *
     * The release used to sit OUTSIDE this branch, so the expiry of a CAN session also cleared the
     * ownership of a transfer a serial host had open at that moment - reachable: CAN session open, UART
     * BEGIN while nothing is in flight, then 5 s without CAN traffic. The serial upload went on with
     * s_xferOn = 0, i.e. with no owner at all, and xfer_owner_ok() answers "anybody may act" for an
     * ownerless transfer - exactly the hole the V3.3 ownership audit closed. A transfer that belongs to
     * the other carrier is left completely alone: this session never opened it. */
    if (s_xferOn && s_xferCan)
    {
        STORE_Abort();                            /* no unauthenticated continuation or commit */
        s_pendOn    = 0;
        s_xferOn    = 0;
        s_xferCan   = 0;
        s_dataCount = 0;                          /* the progress counter dies with the transfer */
        s_dataNak   = 0;                          /* V4.2: the refusal count restarts with it     */
        s_attId     = 0;                          /* V4.4: the identified attempt dies with it     */
        s_attFailed = 0;                          /* s_attHigh is kept: it is boot-lifetime        */
        /* V4.3 §4.2.1: s_gapGate is deliberately NOT touched here.  END, ABORT and session expiry
           leave the gate as the sender armed it; it is cleared only by OP_BEGIN, OP_BEGIN2, a failed
           STORE_Begin and the E1 hand-over (foreign_target_drop).  A gate that survives an expiry
           cannot be read: OP_DATA only reaches the gate test with an upload open, and an upload is
           only opened through OP_BEGIN / OP_BEGIN2, which clear it first. */
        UART_Debug("session expired - the CAN transfer it owned was aborted\r\n");
    }
    s_sesExpN++;                                  /* V3.4: an expiry is a fact, not a silence       */
    session_drop();
    sid_clear();                                  /* V4.6: a session ended - the temporary SID goes */
    back_to_field_rate();                         /* V4.5: no session any more - back to 100 kbit/s  */
}

/* s_dataCount is declared with the transfer-ownership state above (session_tick resets it). */

/* msTimer of the last commit; see proto.h. Zero at boot, i.e. old enough for the first paint. */
volatile uint32_t g_lastCommitMs;

// -------------------------------------------------------------- answering ---
static void send_frame(uint8_t status, uint8_t detail, const uint8_t *payload)
{
#if ENABLE_MINI_USB
    uint8_t wire[9];
#endif
    uint8_t f[8];
    uint8_t i;

    f[0] = status;
    f[1] = detail;
    for (i = 0; i < 6; i++)
        f[2 + i] = payload ? payload[i] : 0;

    /* V3.3: ON THE BUS FIRST. The doctor's 0x7E0 answer calls ICAN_Send() directly and always got
       out; every 0x2A0 answer (PING/IDENT/ACK/NAK/READ) goes through here, and it used to put the
       console write and a 50 ms USB_WriteAll() IN FRONT of the CAN send. On a board whose console TX
       stalls - noisy lead, TX pin held, USB not enumerated - the frame never reached the bus while
       0x7E0 was answered normally: "the node answers the doctor but not the PING". Same doctrine as
       the V2.50 fix ("answer before any console work"), applied to the whole reply path instead of
       just the PING handler. */
    ICAN_Send(ID_DOWN, f);                   /* the bus answer cannot wait for a console */

    UART_SendByte(UART_FRAME_SYNC);          /* 0xA5 + the 8-byte frame */
    UART_Send(f, 8);

#if ENABLE_MINI_USB
    /* V2.1: the same frame on the Mini-USB. WriteAll and not Write, because a dropped byte here
       costs the host a retransmit of the whole object. V4.0: absent when ENABLE_MINI_USB=0 - the
       50 ms blocking wait cannot exist in a build that has no Mini-USB. */
    wire[0] = UART_FRAME_SYNC;
    for (i = 0; i < 8; i++)
        wire[1 + i] = f[i];
    USB_WriteAll(wire, 9, 50);
#endif
}

/* V4.6 SLOTTED ANSWER.  A node with a valid SID answers the events that a BROADCAST frame triggers
   - the periodic DATA ACK, a DATA NAK, the END2 result, an OP_BATCH request - after
   (SID - 1) x RESP_SLOT_MS.  Every node receives the same frame at the same bit time, so with
   slot = SID - 1 over the allocated range 1..BATCH_MAX_NODES no two nodes ever put ID_DOWN on the
   wire at the same moment; CAN arbitration is NOT relied on for that (two nodes with the same id
   and different data would destroy each other's frame).  A node without a SID - a V4.4 / V4.5 host,
   one node at a time - answers at once, byte for byte as before.
   Only the newest answer of each class is kept (a newer periodic ACK replaces an older pending one). */
static void slotted_send(uint8_t slot, uint8_t status, uint8_t detail, const uint8_t *payload)
{
    uint8_t i;

    if (!s_rtSidValid || s_rtSid == 0u || s_rtSid > (uint16_t)BATCH_MAX_NODES ||
        ICAN_Rate() != CAN_PROG_KBPS)
    {
        send_frame(status, detail, payload);
        return;
    }
    s_rspBuf[slot][0] = status;
    s_rspBuf[slot][1] = detail;
    for (i = 0; i < 6u; i++)
        s_rspBuf[slot][2u + i] = payload ? payload[i] : 0u;
    s_rspAt[slot] = (uint16_t)(msTimer + (uint16_t)((s_rtSid - 1u) * (uint16_t)RESP_SLOT_MS));
    s_rspOn[slot] = 1;
}

/* V4.6: send the slotted answers whose time has come, most urgent first (2 batch, 1 NAK/END2, 0 ACK). */
static void resp_tick(void)
{
    uint8_t k;

    for (k = (uint8_t)RSP_N; k-- > 0u; )
    {
        if (s_rspOn[k] && (int16_t)(msTimer - s_rspAt[k]) >= 0)
        {
            s_rspOn[k] = 0;
            ICAN_Send(ID_DOWN, s_rspBuf[k]);
        }
    }
    /* V4.6 (Phase A): APPLY is answered in this node's slot and only THEN does the node return to the
       field rate - back_to_field_rate() right after the ACK would reprogram the cell six ms later,
       long before a late slot (SID 64: 189 ms), and the answer would leave at 100 kbit/s. */
    if (s_fieldAfterRsp && !s_rspOn[0] && !s_rspOn[1] && !s_rspOn[2])
    {
        s_fieldAfterRsp = 0;
        back_to_field_rate();
    }
}

/* V4.6: clear the temporary SID (APPLY, session expiry, SID_SET 0, boot). */
static void sid_clear(void)
{
    s_rtSid      = 0;
    s_rtSidValid = 0;
    s_sidStage   = 0;
}

/* V4.3 IDENTITY BLOCK. Every ACK (status 0), NAK (status 1) and session answer (status 0x8B) carries
   the opcode it answers (d2), floor_base (d3) and the 32-bit UID tag (d4..d7, little-endian); op = 0
   means "not applicable".  send_frame() copies payload[0..5] into f[2..7], so the frame stays 8 bytes
   and old hosts (which read d0/d1 only) are unaffected.  Status 2 (IDENT), 3 (READ data) and 5
   (PROGRESS) do NOT use this helper: they have no free byte.  See the V4.3 design, §4.1.
   V5.0: `d3` is a parameter. For a DATA progress ACK it carries the HIGH BYTE of the accepted-frame
   count (see ack_for_data); every other opcode still puts floor_base there. The frame is the same 8
   bytes and an old host reads d1 as before, so nothing changes for it. */
static void ack_for_d3(uint8_t op, uint8_t status, uint8_t detail, uint8_t d3)
{
    uint8_t  id[6];
    uint32_t tag = UID_Tag();

    id[0] = op;
    id[1] = d3;
    id[2] = (uint8_t)(tag & 0xFFu);
    id[3] = (uint8_t)((tag >> 8) & 0xFFu);
    id[4] = (uint8_t)((tag >> 16) & 0xFFu);
    id[5] = (uint8_t)((tag >> 24) & 0xFFu);
    /* V4.6 (Phase A): EVERY ACK (status 0) and NAK (status 1) is slotted when this node holds a SID.
       Not only DATA: a session-scoped command has NO target field (BEGIN2, ARM, END, ABORT, ABORT2,
       APPLY, READ, an unknown opcode...), so a broadcast of it makes EVERY node with a live session
       answer - with the same CAN id 0x2A1 and different payloads (the tag differs), which CAN
       arbitration cannot separate: the frames destroy each other.  slotted_send() gives each node its
       own slot (SID-1)*RESP_SLOT_MS and falls back to send_frame() when no SID is valid, so a
       V4.4/V4.5 host (never assigns a SID) sees byte for byte the old immediate answer.
       Session answers (status 0x8B) stay immediate: they answer a targeted TARGET / TARGET_SID, only
       the addressed node answers, and the host waits for them by tag. */
    if (status == STS_SESSION)
        send_frame(status, detail, id);
    else
        slotted_send((status == 0u) ? 0u : 1u, status, detail, id);
}

static void ack_for(uint8_t op, uint8_t status, uint8_t detail)
{
    ack_for_d3(op, status, detail, (uint8_t)(floor_base & 0x3Fu));
}

/* V5.0 DATA PROGRESS ACK - THE ACCEPTED-FRAME COUNT IS 16 BITS. d1 = count & 0xFF, d3 = count >> 8.
   Why: with one byte, a gate of 512 frames asked for detail 0, and the node emits detail 0 after 256
   accepted frames as well - the host took the HALF-gate ACK for the whole gate and could not verify
   more than 256 frames, so every uploader clamped the gate at 4x (256). The count is ABSOLUTE and
   taken from STORE_Uploaded()/6 (a uint32_t), so an ACK that overwrites a pending one in the answer slot
   is harmless: the newest value is all the host needs. The identity block keeps op (d2) and the tag
   (d4..d7); only d3 is given to the count, and only for OP_DATA. */
static void ack_for_data(uint8_t status)
{
    uint32_t cnt = STORE_Uploaded() / 6u;

    ack_for_d3(OP_DATA, status, (uint8_t)(cnt & 0xFFu), (uint8_t)((cnt >> 8) & 0xFFu));
}

/* V4.4 (S-B1) END2 ANSWER.  The ACK/NAK identity block carries the opcode, the floor and the UID tag but
   not the attempt id, and the attempts of one session all share the session id - so an END2 result sent
   as a plain status 0/1 could not be attributed to the object it belongs to.  END2 therefore has its own
   two statuses and echoes the FULL 16-bit attempt id of the request it answers:

       d0 = STS_END2_OK (7) or STS_END2_FAIL (8)
       d1 = attempt id low byte        d2 = attempt id high byte
       d3 = code (0 on success; NAK_BAD_SESSION 11, NAK_ATTEMPT 14 or the STORE_End return code)
       d4..d7 = UID_Tag() little-endian

   The id echoed is the one in the REQUEST, so a delayed answer to an earlier attempt carries that
   earlier id and the host rejects it for the current object. */
static void end2_answer(uint16_t id, uint8_t status, uint8_t code)
{
    uint8_t  p[6];
    uint32_t tag = UID_Tag();

    p[0] = (uint8_t)((id >> 8) & 0xFFu);            /* -> d2: attempt id high byte */
    p[1] = code;                                    /* -> d3                       */
    p[2] = (uint8_t)(tag & 0xFFu);                  /* -> d4..d7: UID tag LE       */
    p[3] = (uint8_t)((tag >> 8) & 0xFFu);
    p[4] = (uint8_t)((tag >> 16) & 0xFFu);
    p[5] = (uint8_t)((tag >> 24) & 0xFFu);
    /* V4.6: END2 is a broadcast frame in a batch - with a SID the result goes out in this node's slot. */
    slotted_send(1u, status, (uint8_t)(id & 0xFFu), p);   /* d1: attempt id low byte     */
}

/* ---- V3.3: OP_READ as a bounded state machine -------------------------------------------------
 *
 * READ_CHUNKS reply frames per pass of the main loop. Six frames = 36 bytes of object data, which is a
 * few hundred microseconds of NAND on this board - small enough that the CAN receive queue (31 slots)
 * cannot overflow behind it, and small enough that the IWDG, fed once per pass by main.c, is never in
 * danger. The alternative (a bigger budget, or feeding the watchdog inside the loop) would hide an
 * unbounded operation instead of bounding it.
 *
 * The reply SEQUENCE is exactly what it was: status-3 frames, then ack(0,0). A read that fails now
 * answers ack(1,6) - it used to break out of its loop and then answer ack(0,0), i.e. report success for
 * an operation that never completed. Nothing about the frame layout changes. */
#define READ_CHUNKS 6u

static uint8_t  s_rdOn;
static uint8_t  s_rdKind, s_rdIdx;
static uint32_t s_rdOff, s_rdLeft;

static void read_tick(void)
{
    uint8_t buf[6];
    uint8_t sent = 0;

    if (!s_rdOn)
        return;

    while (s_rdLeft && sent < READ_CHUNKS)
    {
        uint16_t n = 6;

        if (s_rdLeft < 6u)
            n = (uint16_t)s_rdLeft;      /* zero-pad the final reply frame */

        memset(buf, 0, sizeof(buf));
        if (STORE_ObjRead(s_rdKind, s_rdIdx, s_rdOff, buf, n) != 0)
        {
            s_rdOn = 0;
            ack_for(OP_READ, 1, 6);      /* 6 = NAND error, the code the store already uses   */
            return;
        }

        send_frame(3, 0, buf);           /* status 3 = DATA reply */
        sent++;

        if (s_rdLeft > 6u)
        {
            s_rdOff  += 6u;
            s_rdLeft -= 6u;
        }
        else
        {
            s_rdLeft = 0;
        }
    }

    if (!s_rdLeft)
    {
        s_rdOn = 0;
        ack_for(OP_READ, 0, 0);          /* V4.3: the deferred READ completion names OP_READ   */
    }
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
/* V4.3 E1: a TARGET addressed to ANOTHER node is the host saying "I have moved on".  This node drops
   its own session and the transfer it owned - the same cleanup as the expiry (session_tick) - but ONLY
   when the frame itself is valid: right link rate, usable session id, and a generation newer than the
   last one this node accepted AND persisted (the wrap-safe compare of gen.h).  A stale, duplicated or
   malformed foreign TARGET changes nothing.  s_lastGen is never touched here: it records what THIS node
   accepted and persisted.  Silent - the addressed node answers, everyone else stays quiet (§4.4). */
static void foreign_target_drop(void)
{
    if (s_xferOn && s_xferCan)
        STORE_Abort();                            /* only the CAN-owned transfer - never a serial one */

    s_pendOn    = 0;
    s_xferOn    = 0;
    s_xferCan   = 0;
    s_dataCount = 0;
    s_dataNak   = 0;
    s_attId     = 0;                              /* V4.4: the hand-over kills the identified attempt  */
    s_attFailed = 0;                              /* s_attHigh is kept (boot-lifetime)                 */
    s_seqExpect = 0;
    s_gapGate   = 0;
    s_rdOn      = 0;                              /* stop a READ this session had armed               */
    s_rdLeft    = 0;
    session_drop();
}

/* V4.3 S1 (CAN only): these opcodes are answered only by a node that holds a live session. A node
   without one stays SILENT on the bus - it used to answer NAK 10 / NAK 11 / NAK 7 / NAK 1, which on a
   shared bus collides with the addressed node's ACK on 0x2A1 and destroys both (§4.2).  The UART /
   Mini-USB carriers keep the old per-opcode answers: a serial host is a physical programming link
   with no session concept.  OP_PING, OP_PROGRESS, OP_TARGET and the UID halves have their own gates. */
static uint8_t op_needs_session(uint8_t op)
{
    return (uint8_t)(op == OP_BEGIN || op == OP_BEGIN2 || op == OP_DATA || op == OP_END ||
                     op == OP_APPLY || op == OP_READ  || op == OP_ABORT || op == OP_ARM  ||
                     op == OP_END2  || op == OP_ABORT2);   /* V4.4: identified commands too   */
}

static void handle_frame(const uint8_t *f)
{
    uint8_t op = f[0];

    if (s_srcCan && !session_alive() && op_needs_session(op))
        return;                                     /* V4.3 S1: silent - this node is not addressed */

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

        /* V4.3 §4.2: PING takes an optional target tag in d1..d4 (little-endian).  All-zero keeps the
           legacy broadcast meaning (every node answers, as before).  On CAN a non-zero tag that is not
           this node's UID tag makes it stay silent: one PING, one answer.  CAN only, so a serial host
           (which sends d1..d4 = 0 anyway) is unchanged. */
        if (s_srcCan)
        {
            uint32_t tgt = (uint32_t)f[1] | ((uint32_t)f[2] << 8) |
                           ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 24);

            if (tgt != 0u && tgt != UID_Tag())
                return;
        }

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
            ack_for(OP_BEGIN, 1, NAK_NO_SESSION);   /* serial only: CAN is silent (V4.3 S1) */
#ifdef DIAG_TRACE
            UART_Debug("[BEGIN] REJECTED_STATE (no live session)\r\n");
#endif
            return;
        }
        /* V3.3 AUDIT: a BEGIN may replace a transfer only on its OWN carrier. From the other carrier it
           would silently abort work in progress (OP_BEGIN calls STORE_Abort a few lines below). The only
           documented cross-carrier pre-emption is a TARGET with a newer generation - see that note. */
        if (s_xferOn && !xfer_owner_ok())
        {
            ack_for(OP_BEGIN, 1, 7);
            return;
        }
        /* V4.4 (S-B1 issue A): a legacy BEGIN carries no attempt id, so it must never pre-empt an
           identified attempt - not even from its own carrier and session.  Refused before STORE_Abort
           and before any transfer state is touched.  With no identified attempt open, nothing here
           changes: the legacy pre-emption below is exactly V4.3. */
        if (att_locked())
        {
            ack_for(OP_BEGIN, 1, NAK_ATTEMPT);
            return;
        }
        session_touch();
        s_xferCan   = s_srcCan;             /* V3.3: this carrier now OWNS the upload */
        s_xferOn    = 1;
        s_attId     = 0;                    /* V4.4: a legacy BEGIN opens an attempt with no id */
        s_attFailed = 0;
        s_lastCommit = 0;                   /* V4.6: a new transfer is not committed          */
        s_pendOn    = 1;
        s_pendKind  = f[1];
        s_pendLen   = (uint32_t)f[2] | ((uint32_t)f[3] << 8);
        s_pendCrc   = (uint32_t)f[4] | ((uint32_t)f[5] << 8) |
                      ((uint32_t)f[6] << 16) | ((uint32_t)f[7] << 24);
        s_seqExpect = 0;
        s_dataCount = 0;
        s_dataNak   = 0;                /* V4.2: a new object starts with a prompt refusal NAK      */
        s_gapGate   = 0;                /* V2.56: off until this sender proves it can ask for progress */
        STORE_Abort();
        ack_for(OP_BEGIN, 0, 0);
        break;

    case OP_DATA:
    {
        uint8_t seq = f[1];
        uint8_t payload[6];
        uint8_t rc;

        /* V4.3 S1: a CAN DATA frame with no live session never reaches this line - handle_frame()
           drops it while staying silent.  The UART / Mini-USB carriers have never required a session
           for DATA (V2.56 hosts, physical programming link). */

        /* V3.3 AUDIT: ownership, not just authorisation. A frame from the carrier that did NOT open this
           transfer is refused even when it is otherwise authorised - otherwise a CAN session could push
           bytes into a UART-opened object (or the reverse). NAK 7 ("transfer not open") is the honest
           answer for this carrier: from its point of view no transfer of its own exists. */
        if (!xfer_owner_ok())
        {
            /* V4.2: CAN only - rate-limited like the other persistent refusals (DATA_NAK_EVERY);
               the serial carriers are slow and keep answering every frame. */
            if (!s_srcCan || data_nak_due())
                ack_for(OP_DATA, 1, 7);
            return;
        }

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
                /* V3.3.2: NO TRANSFER EXISTS, SO NO CARRIER MAY OWN ONE.
                 *
                 * STORE_Begin just refused the object (bad kind, length, CRC or a store that is full), so
                 * the transfer never opened. The ownership state was nevertheless left set by BEGIN, which
                 * had two consequences: the OTHER carrier stayed locked out by the ownership guard even
                 * though nothing was in progress, and a later TARGET could not clear it either (its
                 * pre-emption test is s_pendOn || STORE_UploadOpen(), both now false). On the serial
                 * carrier, which has no session to expire, that stale ownership lasted until the host
                 * happened to send ABORT or another BEGIN.
                 *
                 * Only transfer state is cleared here - the session and its deadline are untouched, and
                 * this frame can only arrive from the carrier that owns the transfer (the ownership guard
                 * above ran first). The failure NAK and the wire format are unchanged. */
                s_xferOn    = 0;
                s_xferCan   = 0;
                s_dataCount = 0;
                s_dataNak   = 0;             /* V4.2: the refusal count restarts with the transfer  */
                s_gapGate   = 0;             /* a transfer that never opened cannot be resume-gated */
                s_seqExpect = 0;
                s_attId     = 0;             /* V4.4: no transfer exists, so no attempt id is open  */
                s_attFailed = 0;
                ack_for(OP_DATA, 1, rc);
                return;
            }
        }
        if (!STORE_Busy())
        {
            /* V4.2: a stream into a closed transfer (the object failed, or the host kept sending
               after END) is answered once, then at most every DATA_NAK_EVERY refused frames - CAN
               only; the serial carriers keep the per-frame answer. */
            if (!s_srcCan || data_nak_due())
                ack_for(OP_DATA, 1, 7);                      /* transfer not open   */
            return;
        }
        /* V3.3: THE STORE'S ACCEPTED COUNT IS THE ONLY AUTHORITY ON PROGRESS.
         *
         * Both senders number DATA frames (offset / 6) & 0xFF, so "the next sequence this node expects" is
         * derivable from the bytes it has really accepted. That value - want - now drives the gap gate, the
         * duplicate test and the periodic ACK alike, and s_seqExpect is only a mirror of it for the console.
         * 8-bit wraparound is inherent: both ends reduce modulo 256, and want-1 is computed in uint8_t.
         *
         * V2.13 kept one lost frame from killing the object by resyncing, but the stream is a plain byte
         * sequence with no offsets, so every frame after a loss landed 6 bytes early and no CRC could ever
         * match. V2.56 fixed the CAN case: a frame that is not next is NOT stored, the accepted prefix stays
         * contiguous, OP_PROGRESS reports the exact offset and the host resends from there. That gate is
         * armed only after a sender has asked OP_PROGRESS in THIS transfer (s_gapGate), so the legacy
         * UART/Mini-USB path keeps the resync behaviour it has no way to replace. */
        {
            uint8_t want = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);

            if (seq != want)
            {
                if (s_gapGate)
                {
                    /* A resumable sender: refuse, and say where to continue from. s_seqExpect is
                       deliberately NOT moved to seq - the V3.3 inspection found that doing so left the
                       expectation permanently offset by the number of refused frames, because the resend
                       then matched `want` and the counter was never re-synced. */
                    ack_for(OP_DATA, 1, 9);      /* 9 = gap: ask OP_PROGRESS, resend from that offset */
                    return;
                }

                /* Legacy sender (no resume): resync and store, exactly as before - with one exception.
                   A DUPLICATE must never be appended twice, and the frame accepted last time is want-1.
                   The test is guarded by "something has been accepted": at offset 0 nothing can be a
                   duplicate, so a legacy sender whose first frame is seq 255 is a resync, not a repeat -
                   without the guard it was answered "already stored" and silently dropped (audit B). */
                if (STORE_Uploaded() != 0 && seq == (uint8_t)(want - 1u))
                {
                    ack_for_data(0);             /* V5.0: 16-bit accepted count in d1 + d3 */
                    return;
                }
            }
        }
        /* V3.6: session_alive(), not the raw state. The state now stays SES_OPEN until session_tick()
           expires it, so `state == SES_OPEN` no longer means "usable" - and touching an expired deadline
           would RESURRECT the session from a serial frame (this line is reached by UART/USB DATA, which
           has no session gate of its own by design). */
        if (session_alive()) session_touch();              /* a running transfer keeps its session alive */
        rc = (uint8_t)STORE_Data(payload, 6);
        if (rc)
        {
            /* V3.3: NO SUCCESS ACK FOR A FRAME THAT WAS NOT STORED.
               The periodic ack used to be emitted BEFORE this call, so a full-length overflow (or a NAND
               failure) answered 0 for a frame that then failed - and the NAK below became the second
               answer to the same frame. Ack-after-store removes both. */
            STORE_Abort();
            ack_for(OP_DATA, 1, rc);
            return;
        }

        /* The bytes are in the store. s_seqExpect mirrors the authoritative offset; the periodic progress
           ack reports only what was really accepted. V4.2: every 64 accepted frames again (it was 16 in
           this tree since V2.49) - see DATA_ACK_EVERY above: 64 is what the serial flow control waits on
           and the CAN uploader never waits on a progress ack at all. */
        s_seqExpect = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);
        s_dataNak   = 0;                    /* V4.2: the stream is healthy - the next refusal is prompt */
        s_dataCount++;
        if (s_dataCount >= DATA_ACK_EVERY)
        {
            s_dataCount = 0;
            ack_for_data(0);            /* V5.0: detail = count & 0xFF, d3 = count >> 8 (was count & 0xFF only) */
        }
        break;
    }

    case OP_BEGIN2:
    {
    uint16_t att  = (uint16_t)f[6] | (uint16_t)((uint16_t)f[7] << 8);
    uint32_t blen = (uint32_t)f[2] | ((uint32_t)f[3] << 8) |
                    ((uint32_t)f[4] << 16) | ((uint32_t)f[5] << 24);

    /* V3.0 Stage 3: same gate as OP_BEGIN - a large-object upload also needs a confirmed session. */
    if (!session_alive())
    {
        ack_for(OP_BEGIN2, 1, NAK_NO_SESSION);  /* serial only: CAN is silent (V4.3 S1) */
        return;
    }
    /* V3.3 AUDIT: see OP_BEGIN - only the owner may replace an open transfer. */
    if (s_xferOn && !xfer_owner_ok())
    {
        ack_for(OP_BEGIN2, 1, 7);
        break;
    }
    /* ---- V4.4 (S-B1): the identified attempt -------------------------------------------------
       d6..d7 carry a 16-bit attempt id.  Id 0 means "no attempt id" and keeps V4.3 byte for byte.
       With an id:
         - a duplicate of the attempt that is open (same id, kind and length) is a NO-OP answered
           ACK 0.  It touches nothing: no STORE_Abort, no gate, no counter, no pending state - so a
           retry whose first copy crossed DATA in flight cannot destroy the upload;
         - any other id, an attempt whose END2 failed, and an id that is not newer than the
           boot-lifetime high-water are refused with NAK 14 before anything is touched;
         - the attempt id is CAN only: a serial BEGIN2 that carries one is refused.
       ------------------------------------------------------------------------------------------ */
    if (att != 0)
    {
        if (!s_srcCan)
        {
            ack_for(OP_BEGIN2, 1, NAK_ATTEMPT);
            break;
        }
        if (s_xferOn)
        {
            if (!s_attFailed && s_attId == att && s_pendKind == f[1] && s_pendLen == blen)
            {
                session_touch();
                ack_for(OP_BEGIN2, 0, 0);       /* duplicate: re-ACK, NO state change */
                break;
            }
            ack_for(OP_BEGIN2, 1, NAK_ATTEMPT); /* another attempt is open, or this one failed */
            break;
        }
        if (att <= s_attHigh)
        {
            ack_for(OP_BEGIN2, 1, NAK_ATTEMPT); /* stale: an accepted id is never reused */
            break;
        }
    }
    else if (att_locked())
    {
        /* legacy BEGIN2 (id 0) while an identified attempt is open - refused (S-B1 issue A) */
        ack_for(OP_BEGIN2, 1, NAK_ATTEMPT);
        break;
    }
    session_touch();
        s_xferCan   = s_srcCan;             /* V3.3: see OP_BEGIN - owner of the upload */
        s_xferOn    = 1;
        s_attId     = att;                  /* V4.4: 0 = legacy transfer, else the identified attempt */
        s_attFailed = 0;
        s_lastCommit = 0;                   /* V4.6: a new attempt is not committed yet               */
        if (att > s_attHigh)
            s_attHigh = att;
        /* Same as OP_BEGIN but the length is 32-bit and the CRC-32 follows in OP_END. The object index
           still arrives in byte 4 of the first DATA frame, exactly as for OP_BEGIN. */
        s_pendOn    = 1;
        s_pendKind  = f[1];
        s_pendLen   = blen;
        s_pendCrc   = 0;                                     /* OP_END supplies it */
        s_seqExpect = 0;
        s_dataCount = 0;
        s_dataNak   = 0;                                     /* V4.2: see DATA_NAK_EVERY      */
        s_gapGate   = 0;                                     /* V4.3: both BEGIN forms start
                                                              * from a known gate state (§4.2.1) */
        STORE_Abort();
        ack_for(OP_BEGIN2, 0, 0);
        break;
    }

    case OP_END:
    {
        uint8_t rc;

        /* V3.3 AUDIT: only the transport that opened the upload may commit it. Without this, a CAN BEGIN
           followed by a UART END with d6 = 0 committed the object - the serial path tolerates a zero id
           by design. NAK 7 = "no transfer open (for this carrier)". */
        if (!xfer_owner_ok())
        {
            ack_for(OP_END, 1, 7);
            break;
        }

        /* V3.1: END is one of the three frames with a spare byte, so it carries the session id (d6). A
           stale END from an earlier transfer is then REFUSED instead of committing the wrong CRC against
           the object that is open now - the one hole the 6-byte DATA payload cannot close by itself.

           V3.3: ON THE BUS, A COMMIT IS NEVER ACCEPTED WITHOUT A LIVE SESSION AND A NON-ZERO MATCHING ID.
           The "d6 = 0 means not supplied" exception is kept for the UART/Mini-USB carriers only - those
           are physical programming links, and a V2.56 sender on them must keep working. Over CAN a zero
           id is not a legacy courtesy: it is an unauthenticated commit, and it was also the way to finish
           a transfer whose session had already expired (session_alive() is false then, so this refuses). */
        if (s_srcCan)
        {
            if (!session_alive() || f[6] == 0 || f[6] != s_ses.id)
            {
                ack_for(OP_END, 1, NAK_BAD_SESSION);
                break;
            }
        }
        else if (f[6] != 0 && f[6] != s_ses.id)
        {
            ack_for(OP_END, 1, NAK_BAD_SESSION);
            break;
        }
        /* V3.6: session_alive(), not the raw state - same reason as in OP_DATA. A serial END (d6 = 0 is
           the documented V2.56 compatibility case) must not revive a session that has already run out. */
        if (session_alive()) session_touch();
        /* V4.4 (S-B1 issues A/D): a legacy END carries no attempt id.  With an identified attempt open it
           would call STORE_End() on that attempt's store with the wrong CRC and destroy it (store.c
           clears s_upOn on every failure path).  Refused here, before STORE_SetExpectedCrc/STORE_End. */
        if (att_locked())
        {
            ack_for(OP_END, 1, NAK_ATTEMPT);
            break;
        }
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
            ack_for(OP_END, 1, rc);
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
        s_xferOn    = 0;                           /* V3.3: the upload is closed and its owner released */
        s_xferCan   = 0;
        s_dataCount = 0;
        s_dataNak   = 0;                           /* V4.2: see DATA_NAK_EVERY                      */
        s_attId     = 0;                           /* V4.4: a legacy commit leaves no attempt open  */
        s_attFailed = 0;
        ack_for(OP_END, 0, 0);
        break;
    }

    case OP_END2:
    {
        /* V4.4 (S-B1): the identified commit.  d1..d4 = CRC-32 LE (mandatory), d5..d6 = attempt id LE,
           d7 = session id.  The attempt id is validated IN FULL before the store is touched, so a stale
           or foreign END2 can never close - let alone commit - the object that is open now.  Every
           answer is status 7 (ok) or 8 (fail) carrying the id of the REQUEST (§5.2). */
        uint16_t att = (uint16_t)f[5] | (uint16_t)((uint16_t)f[6] << 8);
        uint8_t  rc;

        if (!xfer_owner_ok())
        {
            end2_answer(att, STS_END2_FAIL, 7);         /* no transfer open for this carrier */
            break;
        }
        if (!s_srcCan)
        {
            end2_answer(att, STS_END2_FAIL, NAK_ATTEMPT);   /* attempt ids exist on CAN only  */
            break;
        }
        if (!session_alive() || f[7] == 0 || f[7] != s_ses.id)
        {
            end2_answer(att, STS_END2_FAIL, NAK_BAD_SESSION);
            break;
        }
        session_touch();
        if (!s_xferOn || s_attId == 0 || att != s_attId)
        {
            end2_answer(att, STS_END2_FAIL, NAK_ATTEMPT);   /* no store call */
            break;
        }
        if (s_attFailed)
        {
            /* the attempt already failed its END2: closed, and not re-openable.  Only ABORT2 (or a
               node-side recovery) releases it. */
            end2_answer(att, STS_END2_FAIL, NAK_ATTEMPT);
            break;
        }
        STORE_SetExpectedCrc((uint32_t)f[1] | ((uint32_t)f[2] << 8) |
                             ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 24));
        rc = (uint8_t)STORE_End();
        if (rc)
        {
            /* STORE_End closed the store and committed nothing.  The attempt id and the transfer
               ownership stay HELD and the attempt is marked failed: a duplicate BEGIN2 must not reopen
               it, DATA and another END2 are refused, and only ABORT2 releases it. */
            s_attFailed = 1;
            end2_answer(att, STS_END2_FAIL, rc);
            break;
        }
        s_reloadPending = 1;
        g_lastCommitMs  = msTimer;
        s_lastCommit    = 1;                /* V4.6: OP_BATCH STATUS reports "committed" until a new BEGIN */
        s_xferOn    = 0;
        s_xferCan   = 0;
        s_dataCount = 0;
        s_dataNak   = 0;
        s_attId     = 0;                    /* cleared only here and on the other documented paths */
        s_attFailed = 0;
        end2_answer(att, STS_END2_OK, 0);
        break;
    }

    case OP_APPLY:
        /* V3.1: d7 = session id (0 = not supplied). APPLY can reset the node or wipe the pack, so it is
           the last frame that should be accepted on a guess.

           V3.3: over CAN it now needs a LIVE session and a NON-ZERO matching id - APPLY can wipe the pack
           or reset the node, and "0 = not supplied" made both reachable with no session at all. The
           exception stays for UART/Mini-USB (V2.56 hosts), which are physical programming links. */
        if (s_srcCan)
        {
            if (!session_alive() || f[7] == 0 || f[7] != s_ses.id)
            {
                ack_for(OP_APPLY, 1, NAK_BAD_SESSION);
                break;
            }
        }
        else if (f[7] != 0 && f[7] != s_ses.id)
        {
            ack_for(OP_APPLY, 1, NAK_BAD_SESSION);
            break;
        }
        /* V4.4 (S-B1 issue A): APPLY can wipe the pack or reset the node.  It has no attempt id, so it
           must not run while an identified attempt is open - a legacy APPLY would otherwise destroy the
           upload and the committed objects behind it.  Refused before PROTO_Apply(). */
        if (att_locked())
        {
            ack_for(OP_APPLY, 1, NAK_ATTEMPT);
            break;
        }
        PROTO_Apply(f[1], f[2]);
        if (s_rtSidValid)
        {
            /* V4.6 (Phase A): in a broadcast batch APPLY answers in this node's slot (ack_for ->
               slotted_send) and the SID is dropped at once so no later batch answer can use it; the
               return to the field rate is deferred to resp_tick() until that answer has left the
               cell at 500 kbit/s. */
            ack_for(OP_APPLY, 0, 0);
            sid_clear();
            s_fieldAfterRsp = 1;
        }
        else
        {
            ack_for(OP_APPLY, 0, 0);
            sid_clear();                 /* V4.6: the batch is finished - the temporary SID goes      */
            back_to_field_rate();        /* V4.5: the upload is finished - back to the 100 kbit/s bus */
        }
        break;

    case OP_READ:
    {
        /* THE READ WIRE CONTRACT IS UNCHANGED: request d1 = kind, d2 = index, d3..d5 = 24-bit offset,
           d6..d7 = 16-bit length; the answer is zero or more status-3 frames of six data bytes followed
           by ack(0,0). Nothing about the bytes on the wire moves here.

           V3.3 makes three changes INSIDE the node:
             1. AUTHORISATION. Over CAN a read now needs a live programming session. Before this any node
                on the pair could read every stored object - fonts, layouts, backgrounds - with no
                session at all, while every write path required one. UART/Mini-USB keep unrestricted
                access: that is the recovery path, it has no session concept, and the policy matches
                DATA/END/APPLY/ABORT.
             2. NO INTERLEAVING. A read is refused while an upload is open, because its status-3 replies
                would otherwise land inside an uploader's ack stream.
             3. BOUNDED WORK. It used to loop over the whole length in one pass - up to 10 922 frames
                with no watchdog feed, which simply reset the node mid-read. The request now arms a
                small state machine (read_tick) that emits at most READ_CHUNKS frames per pass, so CAN
                reception continues and the normal loop feed keeps the IWDG happy. The IWDG is NOT fed
                inside the read: the work per pass is bounded instead of an unbounded loop being hidden
                behind feeds. */
        /* V4.3 S1: a CAN READ with no live session never reaches this line - handle_frame() drops it
           silently.  The UART / Mini-USB carriers keep unrestricted access (recovery path). */
        if (s_xferOn || s_rdOn)
        {
            ack_for(OP_READ, 1, 7);          /* no transfer open here, and one read at a time */
            break;
        }

        /* V3.3.2: THE RANGE IS VALIDATED BEFORE THE READ IS ARMED.
         *
         * Until now the request was handed straight to STORE_ObjRead(), which clamps silently
         * ("if (off + len > e->len) len = e->len - off") and cannot tell the caller how much it actually
         * read - so a request that ran past the object emitted a partial burst of status-3 frames and then
         * failed with NAK 6 on the following pass. A host could not tell an object boundary from a NAND
         * fault, and it received data for a request that was invalid.
         *
         * The API's actual error semantics are used as they are: STORE_ObjLen() returns 0 both for a
         * missing object and for a genuine zero-length one, so the two are indistinguishable here and both
         * are refused. The store format and allocator are untouched.
         *
         * DEFINED BEHAVIOUR (documented, no clamping anywhere):
         *   object length 0 (missing or empty)      -> NAK 7, nothing armed
         *   len == 0, off <= object length           -> accepted; the reply is the terminating ack alone
         *   off == 0, len > 0                        -> accepted (the ordinary whole-object read)
         *   off == object length, len > 0            -> NAK 7 (there is nothing at the end to read)
         *   off > object length                      -> NAK 7
         *   off + len > object length (one byte too) -> NAK 7, NOT clamped, no data frames
         *   off == 0xFFFFFF (max 24-bit), len == 0xFFFF (max 16-bit) -> simply the largest request the
         *       frame can express; it is accepted only if the object really holds that many bytes.
         * The sum cannot overflow: off <= 0xFFFFFF and len <= 0xFFFF, and the extent test is written as
         * len > objLen - off with off < objLen already established. */
        {
            uint8_t  rkind = f[1];
            uint8_t  ridx  = f[2];
            uint32_t roff  = ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 8) | (uint32_t)f[5];
            uint32_t rlen  = (uint32_t)f[6] | ((uint32_t)f[7] << 8);
            uint32_t olen  = STORE_ObjLen(rkind, ridx);

            if (olen == 0u || roff > olen || (roff == olen && rlen != 0u) ||
                (rlen != 0u && rlen > olen - roff))
            {
                ack_for(OP_READ, 1, 7);      /* invalid range: nothing armed, no data frames */
                break;
            }

            s_rdKind = rkind;
            s_rdIdx  = ridx;
            s_rdOff  = roff;
            s_rdLeft = rlen;
            s_rdOn   = 1;
            read_tick();                     /* a short read still finishes in this same pass */
        }
        break;
    }

    case OP_ABORT:
        /* V3.1: d1 = session id (0 = not supplied). A node with a live session refuses an abort that names
           a different one, so a stray or replayed ABORT cannot kill somebody else's transfer.

           V3.3: over CAN the id is mandatory and the session must be live; "0 = not supplied" stays a
           UART/Mini-USB compatibility case only (a serial host may still abort a transfer it began). */
        /* V3.3 AUDIT: an ABORT may only end the transfer its own carrier opened - otherwise a serial
           ABORT (which tolerates d1 = 0) killed a CAN upload, and a CAN host with a fresh session could
           kill a serial one. */
        if (!xfer_owner_ok())
        {
            ack_for(OP_ABORT, 1, 7);
            break;
        }

        if (s_srcCan)
        {
            if (!session_alive() || f[1] == 0 || f[1] != s_ses.id)
            {
                ack_for(OP_ABORT, 1, NAK_BAD_SESSION);
                break;
            }
        }
        else if (f[1] != 0 && f[1] != s_ses.id)
        {
            ack_for(OP_ABORT, 1, NAK_BAD_SESSION);
            break;
        }
        /* V4.4 (S-B1 issue D): ABORT carries only a session id, and the session id is shared by every
           client of the session.  It must not release an identified attempt: that takes the attempt id,
           which only ABORT2 (0x0F) has.  Refused before STORE_Abort and before any state change. */
        if (att_locked())
        {
            ack_for(OP_ABORT, 1, NAK_ATTEMPT);
            break;
        }
        STORE_Abort();
        s_pendOn   = 0;
        s_xferOn    = 0;
        s_xferCan   = 0;
        s_dataCount = 0;
        s_dataNak   = 0;                /* V4.2: see DATA_NAK_EVERY                          */
        s_attId     = 0;                /* V4.4: a legacy abort closes a transfer that had no id */
        s_attFailed = 0;
        ack_for(OP_ABORT, 0, 0);
        break;

    case OP_ABORT2:
    {
        /* V4.4 (S-B1): the identified abort.  d1..d2 = attempt id LE, d3 = session id.  It is the only
           client command that may release an identified attempt (matched, or failed), and it does so
           only when the id matches the attempt that is open: it never names a transfer by session id
           alone.  STORE_Abort() only drops the uncommitted run - no committed object is touched. */
        uint16_t att = (uint16_t)f[1] | (uint16_t)((uint16_t)f[2] << 8);

        if (!xfer_owner_ok())
        {
            ack_for(OP_ABORT2, 1, 7);
            break;
        }
        if (!s_srcCan)
        {
            ack_for(OP_ABORT2, 1, NAK_ATTEMPT);    /* attempt ids exist on CAN only */
            break;
        }
        if (!session_alive() || f[3] == 0 || f[3] != s_ses.id)
        {
            ack_for(OP_ABORT2, 1, NAK_BAD_SESSION);
            break;
        }
        session_touch();
        if (!s_xferOn || s_attId == 0 || att != s_attId)
        {
            ack_for(OP_ABORT2, 1, NAK_ATTEMPT);    /* no store call, nothing released */
            break;
        }
        STORE_Abort();
        s_pendOn    = 0;
        s_xferOn    = 0;
        s_xferCan   = 0;
        s_dataCount = 0;
        s_dataNak   = 0;
        s_attId     = 0;                           /* released; s_attHigh is kept (boot-lifetime) */
        s_attFailed = 0;
        ack_for(OP_ABORT2, 0, 0);
        break;
    }

    case OP_ARM:
        /* V2.56: the sender says it can resume (it will ask OP_PROGRESS and resend from the answer), so from here
           a DATA frame that is not next is refused instead of shifting the stream. Senders that never send this -
           the old UART path, any older tool - keep the V2.13 resync behaviour exactly as before.
           V3.3 AUDIT: only the owner may change the transfer's policy; a foreign ARM cannot write or
           commit anything, but it can make the owner's stream require resends. */
        if (!xfer_owner_ok())
        {
            ack_for(OP_ARM, 1, 7);
            break;
        }
        if (!s_xferOn || !xfer_owner_ok())
        {
            /* V3.3 AUDIT: ARM is a statement about an OPEN transfer ("I can resume"). With no transfer
               it used to set the gap gate anyway, so a stray ARM left the next transfer refusing frames
               ("NAK 9") before its sender had asked for anything. */
            ack_for(OP_ARM, 1, 7);
            break;
        }
        s_gapGate   = 1;
        s_seqExpect = 0;
        ack_for(OP_ARM, 0, 0);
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
        {
            /* V4.3 E1: a VALID TARGET for another node ends my session (foreign_target_drop).  The
               gates are the same three a matching TARGET is held to: the link may carry sessions at
               all, the session id is usable, and the generation is newer than the last one this node
               accepted AND persisted.  A stale, duplicated or malformed foreign TARGET changes nothing.
               CAN only - the serial carrier keeps its old behaviour. */
            if (s_srcCan && session_net_ok() && sid != 0u &&
                GEN_Usable(gen) && GEN_Newer(gen, s_lastGen))
                foreign_target_drop();
#ifdef DIAG_TRACE
            /* Under DIAG_TRACE a foreign TARGET is still reported: a mistyped tag looks exactly like a
               dead node otherwise. */
            UART_Debug("[TARGET] ignored - tag 0x");
            UART_DebugHex((uint8_t)(tag >> 24)); UART_DebugHex((uint8_t)(tag >> 16));
            UART_DebugHex((uint8_t)(tag >> 8));  UART_DebugHex((uint8_t)tag);
            UART_Debug(" is not mine\r\n");
#endif
            return;                                     /* never answered - the addressed node answers */
        }

        /* V3.1: THE PROGRAMMING NETWORK IS NOT THE FIELD BUS.
           A session is only opened on the dedicated 500 kbit/s programming link. On the 100 kbit/s iCan
           bus - the running lift, the controller listening - a TARGET is refused with a visible answer
           instead of silently opening a session that a stray frame could then use. The 500 kbit/s image
           and the 100 kbit/s field image stay physically separate, and this is the logical half of that
           separation: a field node running at 100 kbit/s cannot be talked into accepting an upload.
           It applies to frames that arrived OVER THE BUS; the UART/USB carriers are programming links too
           and keep working at whatever rate the board was built for. */
        /* V3.3: EXACTLY 500 kbit/s, and nothing else.
           V3.2 refused only 100 kbit/s, so 125/200/250 - and any other rate a build might use - opened a
           session. The predicate is now positive (== CAN_PROG_KBPS), which is what "the programming CAN
           network must require exactly 500 kbit/s" means. A field node at 100 kbit/s and a 250 kbit/s
           bench build are both valid CAN nodes and neither is a programming link; the refusals are still
           visible on the bus (SES_NET) and on the console. */
        if (s_srcCan && ICAN_Rate() != CAN_PROG_KBPS)
        {
            s_sesRejNet++;                              /* V3.4: counted, and answered, never silent */
            ack_for(OP_TARGET, STS_SESSION, SES_NET);
            UART_Debug("target: refused, this is not the 500k programming bus (");
            UART_DebugNum(ICAN_Rate());
            UART_Debug(" kbit/s)\r\n");
            return;
        }

        if (sid == 0)
        {
            s_sesRejId++;
            ack_for(OP_TARGET, STS_SESSION, SES_BAD_ID);   /* 0 is reserved: "no id supplied" */
            return;
        }

        /* Generation. A frame from an earlier transfer must never reopen a session, and neither must the
           same one be replayed. GEN_Newer() (gen.h) is a modular compare: window 1..32 767, the ambiguous
           half-window refused, wraparound accepted, and s_lastGen survives a reboot because it is loaded
           from the settings page - the V3.0 copy lived in RAM, so after a power cut ANY non-zero
           generation looked newer and a two-day-old TARGET reopened a session. */
        if (!GEN_Usable(gen) || !GEN_Newer(gen, s_lastGen))
        {
            s_sesRejGen++;
            ack_for(OP_TARGET, STS_SESSION, SES_STALE_GEN);
#ifdef DIAG_TRACE
            UART_Debug("[TARGET] REJECTED_GENERATION gen=");
            UART_DebugNum(gen);
            UART_Debug(" last=");
            UART_DebugNum(s_lastGen);
            UART_Debug("\r\n");
#endif
            return;
        }

        /* A newer generation is, by definition, a newer intent, so it pre-empts an object that is still
           open: that transfer's host is gone (crash, power cut, another laptop) and its session id is no
           longer known to anybody, so refusing here would leave the node reachable only by a power cycle.
           STORE_Abort() only clears two flags - no NAND is touched in this path. */
        if (s_pendOn || STORE_UploadOpen())
        {
            STORE_Abort();
            s_pendOn    = 0;
            s_xferOn    = 0;               /* V3.3 AUDIT: a pre-empted transfer has NO owner left, so no
                                              later frame from either carrier can inherit it */
            s_xferCan   = 0;
            s_dataCount = 0;
            s_dataNak   = 0;               /* V4.2: see DATA_NAK_EVERY                          */
            s_attId     = 0;               /* V4.4: a newer generation is a newer intent - the   */
            s_attFailed = 0;               /* attempt is dropped; s_attHigh stays (boot-lifetime) */
            UART_Debug("target: pre-empted an abandoned transfer\r\n");
        }

        s_ses.id       = sid;
        s_ses.gen      = gen;
        s_ses.op       = op;
        s_ses.uidHave  = 0;
        s_ses.opDone   = 0;                             /* V4.3: no completing half yet            */
        s_ses.state    = SES_NONE;                      /* not open until the full UID matches */
        s_ses.netAllow = session_net_ok();              /* recorded now, re-checked at activation */
        session_touch();
        ack_for(OP_TARGET, STS_SESSION, SES_UID);       /* tag hit: send me my full 96-bit UID */

        UART_Debug("target: tag hit, uid halves wanted\r\n");
#ifdef DIAG_TRACE
        /* The generation is what tells two identical-looking "tag hit" lines apart: a repeat with the SAME
           gen is one frame seen twice, a repeat with a DIFFERENT gen is two transactions. */
        UART_Debug("[TARGET] accepted gen=");
        UART_DebugNum(gen);
        UART_Debug(" sid=");
        UART_DebugHex(sid);
        UART_Debug(" net=");
        UART_DebugNum(s_ses.netAllow);
        UART_Debug("\r\n");
#endif
        break;
    }

    case OP_UID_LO:
    case OP_UID_HI:
    {
        uint8_t i;
        uint8_t base = (uint8_t)((f[0] == OP_UID_LO) ? 0 : 6);
#ifdef DIAG_TRACE
        UART_Debug(f[0] == OP_UID_LO ? "[UID_LO] handler entered" : "[UID_HI] handler entered");
        UART_Debug(" sid=");
        UART_DebugHex(f[7]);
        UART_Debug(" want_sid=");
        UART_DebugHex(s_ses.id);
        UART_Debug(" st=");
        UART_DebugNum(s_ses.state);
        UART_Debug(" have=");
        UART_DebugNum(s_ses.uidHave);
        UART_Debug(" ms_left=");
        UART_DebugNum((uint16_t)(s_ses.deadline - msTimer));
        UART_Debug(" d=");
        diag_pbytes(&f[1], 6);
        UART_Debug("\r\n");
#endif

        if (s_ses.state != SES_NONE || f[7] != s_ses.id)
        {
#ifdef DIAG_TRACE
            UART_Debug(f[0] == OP_UID_LO ? "[UID_LO] " : "[UID_HI] ");
            UART_Debug(s_ses.state != SES_NONE ? "REJECTED_STATE (session already pending/open)\r\n"
                                               : "REJECTED_SESSION (sid mismatch)\r\n");
#endif
            return;  /* not this session, or already confirmed */
        }
        if ((int16_t)(msTimer - s_ses.deadline) > 0)
        {
#ifdef DIAG_TRACE
            UART_Debug(f[0] == OP_UID_LO ? "[UID_LO] " : "[UID_HI] ");
            UART_Debug("REJECTED_STATE (deadline expired before this frame)\r\n");
#endif
            return;
        }

        for (i = 0; i < 6; i++) s_ses.uid[base + i] = f[1 + i];
        s_ses.uidHave |= (uint8_t)((f[0] == OP_UID_LO) ? 1u : 2u);

        if (s_ses.uidHave == 3u)
        {
            /* V4.3: remember WHICH half completed the pair.  The deferred session answer that
               PROTO_ServiceSession() sends later names it in d2 (0x0C or 0x0D) - not a constant. */
            s_ses.opDone = f[0];
            /* V3.2: EVERY path into a session passes the network gate. TARGET already refuses the field
               bus, but a session becomes real here, so the check is repeated at the point of activation
               (and again in PROTO_ServiceSession, which is what actually opens it). */
            if (!session_net_ok() || !s_ses.netAllow)
            {
                s_sesRejNet++;
                session_drop();
                ack_for(f[0], STS_SESSION, SES_NET);        /* opcode = the half that just arrived */
                UART_Debug("target: refused, this is the 100k field bus\r\n");
#ifdef DIAG_TRACE
                UART_Debug("[UID] REJECTED_NETWORK\r\n");
#endif
            }
            else if (UID_Matches(s_ses.uid))
            {
                /* V3.2: THE ORDERING THAT MATTERS. The UID matches, so the transaction may exist - but the
                   session is NOT open and NO answer is sent yet. It becomes open only when its generation is
                   on the settings page and read back: PROTO_ServiceSession() does that from the main loop and
                   sends the ACCEPT. A power cut in between therefore leaves no acknowledged session, and on
                   the next boot the OLD window still stands, so this generation cannot be replayed either. */
                s_ses.state = SES_PENDING;
                s_sesPendingN++;                  /* V3.4: pending is counted when it is created */
                session_touch();
                UART_Debug("target: uid confirmed, waiting for the generation to persist\r\n");
#ifdef DIAG_TRACE
                UART_Debug("[UID] ACCEPTED - DISPATCHED to PROTO_ServiceSession (state=SES_PENDING)\r\n");
#endif
            }
            else
            {
                /* V3.1: drop it completely, not just the state. A half-filled session whose deadline is
                   still alive is state that a frame from the same stale transaction can arrive into. */
                session_drop();
                s_sesRejUid++;
                ack_for(f[0], STS_SESSION, SES_UID_BAD);/* 96-bit mismatch: never accept on a tag alone */
                UART_Debug("target: uid mismatch, session dropped\r\n");
#ifdef DIAG_TRACE
                UART_Debug("[UID] REJECTED_UID (96-bit mismatch)\r\n");
#endif
            }
        }
        else
        {
            session_touch();
#ifdef DIAG_TRACE
            UART_Debug(f[0] == OP_UID_LO ? "[UID_LO] DISPATCHED (half stored, have=1)\r\n"
                                         : "[UID_HI] DISPATCHED (half stored, have=2)\r\n");
#endif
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

        /* V4.3 §4.2.1 (CAN only).  Targeted PROGRESS (d1..d4 = tag, LE) is answered only when the tag is
           this node's AND a session is alive; broadcast (tag 0) only while a session is alive; a node
           that is not addressed stays silent.  An answered, correctly targeted PROGRESS therefore
           proves that the session is alive.  The UART / Mini-USB carriers keep the old behaviour (a
           serial host has no session concept) and the status-5 payload is unchanged: d7 stays 0. */
        if (s_srcCan)
        {
            uint32_t tgt = (uint32_t)f[1] | ((uint32_t)f[2] << 8) |
                           ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 24);

            if (!session_alive())
                return;
            if (tgt != 0u && tgt != UID_Tag())
                return;
        }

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
        p[5] = (uint8_t)((s_attId >> 8) & 0xFFu);   /* d7 = attempt id high (0 for legacy status 5) */
        p[6] = 0;
        p[7] = 0;
        /* V4.4 (S-B1): while an identified attempt is open the answer is status 6 and carries the FULL
           16-bit attempt id (d1 = low, d7 = high) so the host can attribute it to that object attempt.
           Without one the answer is exactly the V4.3 status 5 (d1 = 0, d7 = 0).  PROGRESS never NAKs:
           a host that receives another id has simply learned which attempt this node holds. */
        if (s_attId != 0)
            send_frame(STS_PROGRESS_ID, (uint8_t)(s_attId & 0xFFu), p);   /* d7 = id high via p[5] */
        else
            send_frame(STS_PROGRESS, 0, p);
        break;
    }

    case OP_TARGET_SID:
    {
        /* V4.6: ONE-FRAME SESSION OPEN BY SID.
             request: [0x10, SID lo, SID hi, session id | op<<7, gen lo, gen hi, 0]
           A SID that is not this node's (or no SID at all) is SILENT: the addressed node answers.
           Everything after that is the TARGET path: 500 kbit/s only, session id != 0, a generation
           newer than the persisted one; the generation is persisted and SES_ACCEPT is sent from
           PROTO_ServiceSession(), exactly as for the 3-frame UID-confirmed TARGET. */
        uint16_t sid = (uint16_t)f[1] | (uint16_t)((uint16_t)f[2] << 8);
        uint8_t  ses = (uint8_t)(f[3] & 0x7Fu);
        uint8_t  op  = (uint8_t)(f[3] >> 7);
        uint16_t gen = (uint16_t)f[4] | (uint16_t)((uint16_t)f[5] << 8);

        if (!s_srcCan)
        {
            ack_for(OP_TARGET_SID, 1, 1);          /* a SID exists on the bus only */
            return;
        }
        if (!s_rtSidValid || sid != s_rtSid)
            return;                                /* not addressed: silent */
        if (!session_net_ok())
        {
            s_sesRejNet++;
            ack_for(OP_TARGET_SID, STS_SESSION, SES_NET);
            return;
        }
        if (ses == 0u)
        {
            s_sesRejId++;
            ack_for(OP_TARGET_SID, STS_SESSION, SES_BAD_ID);
            return;
        }
        if (!GEN_Usable(gen) || !GEN_Newer(gen, s_lastGen))
        {
            s_sesRejGen++;
            ack_for(OP_TARGET_SID, STS_SESSION, SES_STALE_GEN);
            return;
        }
        /* a newer generation pre-empts an abandoned transfer (same rule as TARGET) */
        if (s_pendOn || STORE_UploadOpen())
        {
            STORE_Abort();
            s_pendOn    = 0;
            s_xferOn    = 0;
            s_xferCan   = 0;
            s_dataCount = 0;
            s_dataNak   = 0;
            s_attId     = 0;
            s_attFailed = 0;
        }
        s_ses.id       = ses;
        s_ses.gen      = gen;
        s_ses.op       = op;
        s_ses.uidHave  = 3u;                       /* no UID halves: the SID was assigned on the full UID */
        s_ses.opDone   = OP_TARGET_SID;            /* the deferred answer names this opcode in d2       */
        s_ses.state    = SES_PENDING;
        s_ses.netAllow = session_net_ok();
        s_sesPendingN++;
        session_touch();
        break;
    }

    case OP_BATCH:
    {
        /* V4.6: BROADCAST BATCH REQUEST (one request, one answer per node in its own slot).
             request: [0x11, op, round, token lo, token hi, 0, 0, 0]
             answer : STS_BATCH (9) = [9, op, round, SID lo, SID hi, token lo, token hi, st]
           Honoured at 500 kbit/s only and only by a node with a SID; the same (round, token) is answered
           once (a retried frame does not produce a second answer).  Never changes node state. */
        uint8_t  bop   = f[1];
        uint8_t  round = f[2];
        uint16_t token = (uint16_t)f[3] | (uint16_t)((uint16_t)f[4] << 8);
        uint8_t  st;

        if (!s_srcCan || !s_rtSidValid || ICAN_Rate() != CAN_PROG_KBPS)
            return;
        if (round == 0u || bop < (uint8_t)BATCH_OP_PING || bop > (uint8_t)BATCH_OP_STATUS)
            return;
        if (s_batchSeen && s_batchRound == round && s_batchToken == token)
            return;                                /* the same request again: answered once */

        s_batchSeen  = 1;
        s_batchRound = round;
        s_batchToken = token;

        switch (bop)
        {
        case BATCH_OP_PING:
            st = 0u;
            break;
        case BATCH_OP_PROGRESS:
            if (STORE_UploadOpen() && s_pendLen != 0u)
                st = (uint8_t)((STORE_Uploaded() * 100u) / s_pendLen);
            else
                st = 0xFFu;                        /* no upload open */
            break;
        default:                                   /* BATCH_OP_STATUS */
            if (STORE_UploadOpen())   st = 2u;     /* uploading                                  */
            else if (s_attFailed)     st = 4u;     /* the last END2 failed                       */
            else if (s_lastCommit)    st = 3u;     /* the last END2 committed                    */
            else if (session_alive()) st = 1u;     /* session open, no upload                    */
            else                      st = 0u;     /* idle                                       */
            break;
        }
        {
            uint8_t p[6];
            p[0] = round;
            p[1] = (uint8_t)(s_rtSid & 0xFFu);
            p[2] = (uint8_t)((s_rtSid >> 8) & 0xFFu);
            p[3] = (uint8_t)(token & 0xFFu);
            p[4] = (uint8_t)((token >> 8) & 0xFFu);
            p[5] = st;
            slotted_send(2u, STS_BATCH, bop, p);
        }
        break;
    }

    default:
        /* V4.3 S1: on CAN an unknown opcode is answered only by a node that holds a live session; a
           node that is not addressed stays silent.  The answer names the opcode it received (d2). */
        if (s_srcCan && !session_alive())
            return;
        ack_for(op, 1, 1);                                   /* bad opcode           */
#ifdef DIAG_TRACE
        UART_Debug("[DISP] REJECTED_OPCODE op=");
        UART_DebugHex(f[0]);
        UART_Debug(" (nak 1)\r\n");
#endif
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

/* V4.6: SID assignment on 0x7E0, d0 = 'S' (0x53).  The trio SID_LO -> SID_HI -> SID_SET carries the
   node's COMPLETE 96-bit UID in two frames; only a node whose 12 UID bytes all match takes the SID and
   answers SID_ACK (SID + uid[0..3]).  Any mismatch is silent and clears the stage: a wrong or stale
   frame can never set, change or clear a SID, except SID_SET 0 after a full-UID match.
   Accepted at the FIELD rate only (a node in its 500 kbit/s programming window ignores it) and only
   while no session is alive.  The SID is RAM only (see sid_clear()). */
static void sid_request(const uint8_t *d)
{
    const uint8_t *u = UID_Bytes();
    uint8_t  i;
    uint8_t  ok;

    if (ICAN_Rate() == CAN_PROG_KBPS || session_alive())
        return;

    switch (d[1])
    {
    case SID_REQ_LO:
        ok = 1;
        for (i = 0; i < 6u; i++)
            if (d[2u + i] != u[i]) ok = 0;
        if (ok) { s_sidStage = 1; s_sidAt = (uint16_t)msTimer; }
        else      s_sidStage = 0;
        break;

    case SID_REQ_HI:
        ok = 1;
        for (i = 0; i < 6u; i++)
            if (d[2u + i] != u[6u + i]) ok = 0;
        if (ok && s_sidStage == 1 && (uint16_t)((uint16_t)msTimer - s_sidAt) <= 200u)
        {
            s_sidStage = 2;
            s_sidAt    = (uint16_t)msTimer;
        }
        else
        {
            s_sidStage = 0;
        }
        break;

    case SID_REQ_SET:
    {
        uint16_t sid = (uint16_t)d[2] | (uint16_t)((uint16_t)d[3] << 8);

        if (s_sidStage != 2 || (uint16_t)((uint16_t)msTimer - s_sidAt) > 500u)
        {
            s_sidStage = 0;
            break;                                   /* no UID match in time: silent */
        }
        s_sidStage = 0;
        if (sid == 0u)
        {
            sid_clear();                             /* batch end / clear: no answer */
            break;
        }
        if (sid > (uint16_t)BATCH_MAX_NODES)
            break;                                   /* out of range: refused, silent */
        s_rtSid      = sid;
        s_rtSidValid = 1;
        {
            uint8_t r[8];
            r[0] = SID_CHAR;
            r[1] = SID_ANS;
            r[2] = (uint8_t)(sid & 0xFFu);
            r[3] = (uint8_t)((sid >> 8) & 0xFFu);
            r[4] = u[0]; r[5] = u[1]; r[6] = u[2]; r[7] = u[3];
            ICAN_Send(ID_DISC, r);                   /* SID_ACK: SID + uid[0..3] */
        }
        break;
    }

    default:
        s_sidStage = 0;
        break;
    }
}

int PROTO_OnFrame(uint16_t id, const uint8_t *data, uint8_t dlc)
{
    /* V2.6: EVERY frame that comes off the bus counts, the alive frame included. Until now the 0x7E0
       branch returned first, so a segment that only carried "NODE ALIVE" counted zero frames and the
       'B' sweep reported "0 frame(s)" at the very rate that was working. */
    g_canFrames++;
    s_canLastMs = (uint16_t)msTimer;
    s_canSeen   = 1;
    if (s_progOn)                    /* V4.5: any frame at 500 kbit/s keeps the programming window open */
        s_progUntil = (uint16_t)(msTimer + PROG_IDLE_MS);

#ifdef DIAG_TRACE
    /* Entry to the protocol layer. If the ISR trace shows a frame and this line does not, the loss is
       inside ICAN_Pop / the queue. If this line appears and the handler's does not, the loss is in the
       dispatch below. */
    if ((id == ID_UP || id == ID_DISC) && dlc >= 1)
    {
        UART_Debug("[DISP] id=");
        diag_pid(id);
        UART_Debug(" dlc=");
        UART_DebugNum(dlc);
        UART_Debug(" op=");
        UART_DebugHex(data[0]);
        UART_Debug(" st=");
        UART_DebugNum(s_ses.state);
        UART_Debug(" sid=");
        UART_DebugHex(s_ses.id);
        UART_Debug(" gen=");
        UART_DebugNum(s_ses.gen);
        UART_Debug(" have=");
        UART_DebugNum(s_ses.uidHave);
        UART_Debug("\r\n");
    }
#endif

    /* V2.43: 0x7E0 is the doctor's OWN address - request and answer both travel on it, because a dedicated
       id names the function, not the direction (0x7E0 is not an iCan address, so the controller ignores
       everything sent or received there). Request: d0 = 0, d2 bit0 = 1, d3 = floor (0 = every node).
       Answer: d0 = 'N'. The d0 test is required, not cosmetic: d2 of an answer carries the version major,
       whose bit0 is set for an odd minor/major pair, so without it a node would answer another node's
       answer and two nodes on the bench would echo each other forever. */
    /* V4.5: PROGRAMMING-MODE REQUEST - "leave the field rate and listen at 500 kbit/s".
       The node boots and runs on the 100 kbit/s iCan bus; a session is only allowed at 500
       (session_net_ok), so the tool wakes THIS node from the field rate before an upload:
           request: 0x7E0, d0 'P', d1..d4 = the node's tag (uid[0..3], LE; 0 = no node answers), d5..d7 0
           answer : 0x7E0, d0 'P', d1 = 0, d2..d3 = the rate the node is switching to (LE), sent at the
                    rate it is leaving; the cell is reprogrammed 6 ms later (request_rate/prog_rate_tick)
       The node returns to 100 by itself: after APPLY, or PROG_IDLE_MS after the last valid frame. */
    /* V4.6: SID assignment channel ('S') on 0x7E0 - the field rate only, see sid_request(). */
    if (id == ID_DISC && dlc == 8 && data[0] == SID_CHAR)
    {
        sid_request(data);
        return 1;
    }

    if (id == ID_DISC && dlc == 8 && data[0] == PROG_CHAR)
    {
        uint32_t tgt = (uint32_t)data[1] | ((uint32_t)data[2] << 8) |
                       ((uint32_t)data[3] << 16) | ((uint32_t)data[4] << 24);
        if (tgt != 0u && tgt != UID_Tag())
            return 1;

        {
            uint8_t r[8];
            uint16_t to = 500u;
            r[0] = PROG_CHAR;
            r[1] = 0;
            r[2] = (uint8_t)(to & 0xFF);
            r[3] = (uint8_t)(to >> 8);
            r[4] = 0; r[5] = 0; r[6] = 0; r[7] = 0;
            ICAN_Send(0x7E0, r);
        }
        if (ICAN_Rate() != 500u)
            request_rate(500u);
        else
            s_progUntil = (uint16_t)(msTimer + PROG_IDLE_MS);
        return 1;
    }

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
            /* Unchanged from V2.43 on purpose: the doctor's payload is a contract with the tool, so the
               new receive-path diagnostics (ICAN_RxIrqSeen / ICAN_RxByPollSeen) go to the console only. */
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
        /* V4.3: an upload command is ALWAYS eight bytes.  A frame with any other DLC is rejected here,
           before a single payload byte is looked at: handle_frame() reads d1..d7, and for a short frame
           those bytes are whatever the controller held in the mailbox (ican.c copies all eight out of
           RDLR/RDHR regardless of DLC).  The frame still counts as bus traffic (g_canFrames, above). */
        if (dlc != 8u)
            return 1;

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
    s_rdOn     = 0;                     /* V3.3: no half-finished READ survives an init */
    /* V4.4: a boot has no transfer and no attempt identity.  s_attHigh is RAM only and starts at 0, so
       a power cycle is what lets a fresh attempt-id series begin at 1 again (and what makes a node that
       was NOT power-cycled refuse that series with NAK 14). */
    s_xferOn    = 0;
    s_xferCan   = 0;
    s_dataCount = 0;
    s_dataNak   = 0;
    s_seqExpect = 0;
    s_gapGate   = 0;
    s_attId     = 0;
    s_attHigh   = 0;
    s_attFailed = 0;
    /* V4.6: a boot has no SID, no batch round and no pending slotted answer. */
    sid_clear();
    s_batchSeen  = 0;
    s_batchRound = 0;
    s_batchToken = 0;
    s_lastCommit = 0;
    s_fieldAfterRsp = 0;
    memset(s_rspOn, 0, sizeof(s_rspOn));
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
#if ENABLE_MINI_USB
            USB_SendStr("U OK\r\n");
#endif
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
#if ENABLE_MINI_USB
            USB_DbgPrint();
#endif
            STORE_DbgPrint();
            NAND_DbgPrint();
            /* V2.52: NAND_SelfTestPrint() used to be here too. It writes and reads a scratch page, and with the
               console ring flushed by the main loop that meant Q printed nothing at all (measured: 0 bytes in
               9 s). Q is a diagnostic and must never block; the scratch test stays on its own key ('R'). */
            UART_Debug("Q: done (NAND scratch test is 'R')\r\n");
        }
        else if (b == 'I')
        {
            /* V4.2: CAN HEALTH COUNTERS - ONE LINE, ON DEMAND.
               work\v36\CAN_TX_ARBITRATION_DURING_UPLOAD_AUDIT.md §11.3 (R1): these counters are kept in
               RAM in EVERY build (ican.c / ican_ring.c, see the V3.4 note there) but nothing printed
               them outside a DIAG build - and §8.3 measured what the per-frame [RX]/[DISP]/[TX] records
               do to an upload (they, not the transmit path, stall the main loop). This key reads the
               same getters a diagnostic would and prints one line; no ISR work, no bus traffic, no new
               RAM, nothing per frame. All values are cumulative since reset: press before and after a
               run and subtract.
                   txnom    s_txNoMailbox   answers ICAN_Send() could not queue (all 3 mailboxes busy)
                   fovr     s_fifoOverruns  FIFO0 overrun events seen (a frame lost in hardware)
                   ldata    lostData        bulk DATA frames the 31-slot ring refused
                   lctl     lostControl     session-control frames the ring refused (must stay 0)
                   over     overwrote       frames replaced in a full ring (control/other policy)
                   txwmax   s_txWaitMax     longest mailbox wait ever seen, in poll iterations
                                            (720 = one worst-case frame at 500 kbit/s = 0.23-0.26 ms)
                   irq, polldrn            1 = the RX interrupt / the main-loop drain has carried a frame
               UART_Debug* is muted while an upload is open in a production build (uart.c:88-89) - this
               is a "press it when no transfer is running" key, exactly like Q. In a DIAG build it also
               answers during an upload (one line, never per frame). */
            uint16_t ld, lc, ow, fo, tn;

            ICAN_RingStats(&ld, &lc, &ow, &fo, &tn);
            UART_Debug("can: txnom=");
            UART_DebugNum(tn);
            UART_Debug(" fovr=");
            UART_DebugNum(fo);
            UART_Debug(" ldata=");
            UART_DebugNum(ld);
            UART_Debug(" lctl=");
            UART_DebugNum(lc);
            UART_Debug(" over=");
            UART_DebugNum(ow);
            UART_Debug(" txwmax=");
            UART_DebugNum(ICAN_TxWaitMax());
            UART_Debug(" irq=");
            UART_DebugNum(ICAN_RxIrqSeen());
            UART_Debug(" polldrn=");
            UART_DebugNum(ICAN_RxByPollSeen());
            UART_Debug("\r\n");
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

                /* V3.3: the sweep must not claim a rate it never programmed. A refused transition means
                   BTR was left alone, so this line says so and skips the listen window for that rate. */
                if (!ICAN_SetBitrate(presets[i]))
                {
                    UART_Debug("can ");
                    UART_DebugNum(kbps[i]);
                    UART_Debug("k: transition REFUSED (no BTR write, nothing proved)\r\n");
                    continue;
                }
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
            if (!ICAN_SetBitrate(36))
                UART_Debug("can sweep: could NOT return to 100 kbit/s\r\n");
            else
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
            if (!ICAN_SetBitrate((uint8_t)CAN_BAUD_PRESCALER))
                UART_Debug("can: could NOT restore the timing - the cell was left as it was\r\n");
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
        else if (b == 'V')
        {
            /* V3.3: this was a SECOND `b == 'N'` branch in the same else-if chain as the floor-injection
               test above, so it could never be reached - the first 'N' always won and "normal" (unfreeze
               the test pattern and repaint the scene) was dead. The injection behaviour is the one the
               bench and the docs use, so it keeps 'N'; the restore moves to a free letter and is now
               genuinely reachable. Console map: the injection test keeps 'N'; this restore is 'V'
               (V3.3 report, Phase 3 section 2). */
            LCD_TestPattern(0);          /* unfreeze; the loop repaints the scene on the next pass */
            g_scene.dirty = 1;
            UART_SendStr("normal\r\n");
        }
#ifdef DIAG_TRACE
        /* V4.1 DIAGNOSTIC-ONLY FIFO0 hold-off (work\v36\V41_HOLD_OFF_MECHANISM_SAFETY_REVIEW.md):
             W -> arm k = 1,   X -> arm k = 2,   Y -> arm k = 3.
           One letter per command: the parser is stateless and consumes one byte at a time. The host
           sends the letter, waits for the "[ARM] k=<k>" line and then sends k CAN frames through the
           dongle - no COM5 bytes while interrupts are masked. This branch prints nothing itself: the
           text and the [ARM] record come from ICAN_DiagHoldOff() in ican.c. */
        else if (b == 'W')
        {
            (void)ICAN_DiagHoldOff(1);
        }
        else if (b == 'X')
        {
            (void)ICAN_DiagHoldOff(2);
        }
        else if (b == 'Y')
        {
            (void)ICAN_DiagHoldOff(3);
        }
#endif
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
/* V4.5: program a new CAN rate a few ms from now (never inside the RX path) and keep the programming
   window alive / expire it.  Called from PROTO_PollCan once per pass. */
static void request_rate(uint16_t kbps)
{
    s_rateWant = kbps;
    s_rateAt   = (uint16_t)(msTimer + 6u);
}

static void back_to_field_rate(void)
{
    if (s_progOn || s_rateWant == 500u || ICAN_Rate() != 100u)
    {
        s_progOn = 0;
        request_rate(100u);
    }
}

static void prog_rate_tick(void)
{
    if (s_rateWant && (int16_t)(msTimer - s_rateAt) >= 0)
    {
        uint16_t want = s_rateWant;

        if (ICAN_SetRate(want))
        {
            s_rateWant = 0;
            if (want == 500u) { s_progOn = 1; s_progUntil = (uint16_t)(msTimer + PROG_IDLE_MS); }
            else s_progOn = 0;
            UART_Debug("can: rate -> ");
            UART_DebugNum(want);
            UART_Debug(" kbit/s\r\n");
        }
        else
        {
            /* V4.6b: ONE failed switch is not a verdict.  bxCAN enters init mode only after 11 recessive
               bits and the wait is ICAN_INAK_MS (20 ms), so a busy - or error-flagged - bus misses it.
               Giving up (s_rateWant was already cleared) left the node on the WRONG rate for ever: at
               100 kbit/s when the wake failed (it never joins the 500 kbit/s batch), or at 500 kbit/s
               after APPLY / the 30 s window, where it error-flags every 100 kbit/s frame and answers
               nobody until it is power-cycled.  Retry the SAME target until it takes. */
            s_rateAt = (uint16_t)(msTimer + 20u);
            UART_Debug("can: rate change failed - retrying\r\n");
        }
    }
    if (s_progOn && (int16_t)(msTimer - s_progUntil) >= 0)
    {
        if (ICAN_SetRate(100u))
        {
            s_progOn = 0;
            UART_Debug("can: programming window expired - back to 100 kbit/s\r\n");
        }
        else
        {
            s_progUntil = (uint16_t)(msTimer + 20u);     /* never stay at 500 kbit/s: try again */
        }
    }
}

static void discovery_tick(void)
{
    uint8_t r[8];
    const uint8_t *u;

    if (s_discPart == 0xFF) return;
    if ((int16_t)(msTimer - s_discAt) < 0) return;

    u = UID_Bytes();
    r[0] = DISC_CHAR;                               /* 'I' */
    r[1] = (uint8_t)((s_discPart == 0) ? DISC_ANS0
                    : ((s_discPart == 1) ? DISC_ANS1 : DISC_ANS2));

    if (s_discPart == 0)
    {
        r[2] = u[0]; r[3] = u[1]; r[4] = u[2];
        r[5] = u[3]; r[6] = u[4]; r[7] = u[5];
        s_discPart = 1;
        s_discAt   = (uint16_t)(msTimer + 3u);      /* the second half follows 3 ms later */
    }
    else if (s_discPart == 1)
    {
        r[2] = u[6]; r[3] = u[7]; r[4] = u[8]; r[5] = u[9];
        r[6] = floor_base;
        r[7] = (uint8_t)((STORE_IsReady() ? 1 : 0) | (STORE_PicMask() ? 2 : 0));
        s_discPart = 2;
        s_discAt   = (uint16_t)(msTimer + 3u);      /* V4.5: the real second half follows */
    }
    else
    {
        /* V4.5: uid[6..11] - the whole second half of the UID, so the two UID frames (0x81 and this
           one) are the complete 96-bit identity (the same split as UID_LO / UID_HI).  0x82 keeps its
           old contents, so a host that only knows 0x81/0x82 still works. */
        r[2] = u[6]; r[3] = u[7]; r[4] = u[8];
        r[5] = u[9]; r[6] = u[10]; r[7] = u[11];
        s_discPart = 0xFF;
    }
    ICAN_Send(0x7E0, r);
}

void PROTO_PollCan(void)
{
    uint16_t id;
    uint8_t  data[8], dlc;

#ifdef DIAG_TRACE
    /* The RX interrupt stored records instead of printing; they become console lines here, in the main
       loop, where a 40-character line costs nothing that matters. */
    ICAN_DiagDump();
#endif

    discovery_tick();
    prog_rate_tick();                               /* V4.5: 100 <-> 500 kbit/s programming window       */
    session_tick();                                 /* V3.3: drops an expired session AND its CAN transfer */
    read_tick();                                    /* V3.3: bounded OP_READ work, READ_CHUNKS frames/pass */

    /* V3.3: THE BELT TO THE INTERRUPT'S BRACES. The receive path used to live only in the RX
       interrupt. If that vector never runs, every frame stays in the hardware FIFO0 for ever: the cell
       keeps acknowledging them (ACK is generated in hardware, before the filter) so the node looks
       alive on the bus, while the firmware answers nothing at all - no IDENT, no doctor reply, not even
       a NAK. Measured exactly that on this bench at 500 kbit/s. Draining here means the software
       receives on the very next pass of its own loop, interrupt or not. */
    ICAN_Service();

    while (ICAN_Pop(&id, data, &dlc))
        PROTO_OnFrame(id, data, dlc);

    /* V4.6: slotted answers that are due now.  AFTER the drain, so that an answer scheduled with no
       delay (SID 1 -> slot 0) leaves in the same pass as the frame that caused it. */
    resp_tick();

    /* ================================================================================================
     * V3.6 R6: ONE BOUNDED STORAGE STEP PER PASS - THE ONLY PLACE AN UPLOAD'S BLOCKS ARE ERASED.
     *
     * The first DATA frame of an object calls STORE_Begin(), which now only *plans*: it validates,
     * runs alloc_run() and records how many blocks the plan owns. It used to erase them all before
     * returning, inside the frame handler, for 1.7-3.5 ms per block - 26.3 ms for the ten-block 1.2 MB
     * background - while the host kept streaming into a 31-slot ring that covers 6.9 ms (8.1 ms worst)
     * at 500 kbit/s. That overflow was arithmetic, not bad luck.
     *
     * STORE_Tick() erases AT MOST ONE BLOCK, so a pass that also received frames is now bounded by one
     * erase instead of the whole run. It sits after the drain so the first DATA that created the plan is
     * followed by a step in the same pass, and before PROTO_ServiceSession() so a flash write for the
     * session never interleaves with a NAND erase.
     *
     * One call site on purpose: PROTO_PollCan() is reached from PROTO_Poll() (main loop), MENU_Run()
     * (menu.c:239) and MENU_Demo() (menu.c:326), so every loop that can receive a frame advances the
     * plan - and no second owner exists that could erase a block twice or abort the wrong transfer.
     * The return value is deliberately ignored: 1 and 0 are both normal, and 9 means the erase failed
     * and STORE_Tick() has already abandoned the upload (s_upOn = 0), so the next DATA frame answers
     * NAK 7 through the existing gate at :551 and the host retries the object. Nothing here can commit,
     * drop or destroy anything.
     * ================================================================================================ */
    (void)STORE_Tick();

    /* ================================================================================================
     * V3.4 (D1): THE PENDING SESSION IS COMPLETED HERE - WHERE THE FRAMES ARE DRAINED - AND NOWHERE ELSE.
     *
     * V3.3 completed it from main() only (main.c:593). That is one call site in the main loop, while this
     * function - the one that turns a TARGET and two UID halves into a SES_PENDING session - is reached from
     * THREE places: PROTO_Poll() in the main loop, MENU_Run() (menu.c:239), and MENU_Demo() (menu.c:326),
     * which is its own infinite paint loop. Two of the three could therefore receive a session request and
     * had no way to answer it.
     * The consequence was a trap that no counter could show: with the panel menu open, the frames were
     * received and stored, SES_PENDING was set, and no answer was ever sent. session_tick() does NOT clean
     * that up - it returns early unless the state is SES_OPEN - so a PENDING session simply LINGERS: the
     * host waits its full timeout and reports "state unknown", every later UID half is silently rejected by
     * the `state != SES_NONE` guard, BEGIN is refused because pending is not alive, and only a new TARGET
     * clears it. That is why this could not be diagnosed from the bus: nothing is ever sent.
     *
     * Putting the call here makes the two facts inseparable: whoever drains the frames is also the one who
     * finishes the session those frames created. Every loop that can create a pending session can now
     * complete it, and the window between draining the second UID half and persisting the generation is
     * one pass of that same loop (microseconds to a few milliseconds), not "until someone returns to the
     * main loop".
     *
     * Ordering inside one pass: session_tick() (expire, above) -> ICAN_Service() -> drain (which may set
     * SES_PENDING) -> PROTO_ServiceSession() (persist + ACCEPT). So a pair completed by a frame in THIS
     * pass is answered in THIS pass, and the 5 s deadline can only ever be reached by a loop that
     * genuinely did not run - the one case where a silent expiry is the truth and the counter s_sesExpN
     * records it.
     *
     * SINGLE OWNERSHIP / NO DOUBLE COMPLETION: PROTO_ServiceSession() is still the only writer of SES_OPEN
     * and the only sender of SES_ACCEPT. It is now called from exactly one place, and it re-checks
     * `state != SES_PENDING` as its first statement, so a second call in the same pass (there is none) or
     * a re-entrant one could only return. CFG_SetGen() therefore cannot run twice for the same session,
     * and the ACCEPT cannot be sent twice - test 5 and test 8 of tests/proto_session_test.c assert both.
     * The flash write stays outside the frame handler, so nothing blocks between a received frame and the
     * answer to it; the V3.2 ordering (persist, read back, then answer) is untouched.
     * ================================================================================================ */
    PROTO_ServiceSession();

    /* V3.5 NOTE: a 1 Hz bench beacon on 0x0B0 lived here for one afternoon (it proved, from the dongle's
       side, that the node could transmit). It was REMOVED on request: a periodic frame is one more thing
       that can disturb PING/FIND timing on a two-node bench, and it has no place in a field build.
       Do not re-add it here - to ask "is the node transmitting?", use the console's [TX] records or
       ICAN_TestAck(), never the wire. */

#ifdef DIAG_TRACE
    {
        /* Printed only when the state CHANGES: bounded, and it makes both silent outcomes of V3.3
           visible - a pending session that never completed (pending > open) and one that expired
           (expired), next to the ring counters ICAN_DiagDump() reports. */
        static uint8_t lastState = 0xFF;

        if (s_ses.state != lastState)
        {
            lastState = s_ses.state;
            UART_Debug("[SES] state=");
            UART_DebugNum(s_ses.state);
            UART_Debug(" sid=");
            UART_DebugHex(s_ses.id);
            UART_Debug(" gen=");
            UART_DebugNum(s_ses.gen);
            UART_Debug(" pending=");
            UART_DebugNum(s_sesPendingN);
            UART_Debug(" open=");
            UART_DebugNum(s_sesDoneN);
            UART_Debug(" expired=");
            UART_DebugNum(s_sesExpN);
            UART_Debug(" rejnet=");
            UART_DebugNum(s_sesRejNet);
            UART_Debug(" rejgen=");
            UART_DebugNum(s_sesRejGen);
            UART_Debug(" rejuid=");
            UART_DebugNum(s_sesRejUid);
            UART_Debug(" rejid=");
            UART_DebugNum(s_sesRejId);
            UART_Debug(" genfail=");
            UART_DebugNum(s_sesGenFailN);
            UART_Debug("\r\n");
        }
    }
#endif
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

#if ENABLE_MINI_USB
    /* carrier 2 (V2.1): the Mini-USB CDC ring, same bytes, same parser. Absent when the Mini-USB is
       compiled out: the PROGRAM lead (carrier 1) and the bus (carrier 3) are the only inputs. */
    while (USB_Available())
        proto_byte(USB_ReadByte());
#endif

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
    uint8_t  opDone;

    if (s_ses.state != SES_PENDING)
        return;

    opDone = s_ses.opDone;                    /* V4.3: the UID half (0x0C / 0x0D) that completed the
                                               *       pair - the opcode this deferred answer names in
                                               *       d2.  Read BEFORE any session_drop() clears it.   */

    if ((int16_t)(msTimer - s_ses.deadline) > 0)
    {
        session_drop();
        s_sesExpN++;                          /* V3.4: this branch sends NO bus answer - it must not be
                                               * invisible too. With the service call now inside
                                               * PROTO_PollCan() (V3.4) it can only be reached when the
                                               * loop was blocked for the whole 5 s window. */
        UART_Debug("target: confirm timed out before persist - no session\r\n");
        return;
    }

    /* The link was vetted when the frame arrived (s_srcCan is meaningless here, outside the RX path), and it
       is vetted again at the confirm. This is the last gate before the session exists. */
    if (!s_ses.netAllow)
    {
        session_drop();
        s_sesRejNet++;
        ack_for(opDone, STS_SESSION, SES_NET);
        return;
    }

    gen = s_ses.gen;

    if (CFG_SetGen(gen) != 0)
    {
        session_drop();
        s_sesGenFailN++;
        ack_for(opDone, STS_SESSION, SES_GEN_FAIL);
        UART_Debug("target: generation NOT persisted - session refused\r\n");
        return;
    }

    s_lastGen   = gen;
    s_ses.state = SES_OPEN;
    s_sesDoneN++;                             /* V3.4: one ACCEPT, one count */
    session_touch();
    ack_for(opDone, STS_SESSION, SES_ACCEPT);/* the session exists NOW - and not a moment before */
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

/* V3.3: quiet on EVERY carrier. Used by the repaint gate, and only by it.
 *
 * The serial timestamp alone answered "has the host stopped talking to me on the PROGRAM lead", which is
 * the wrong question for a painter that blocks the loop for 0.5-20 s: a CAN upload can be streaming at
 * full rate while s_lastByte is minutes old, so PROTO_Quiet(1500) said "quiet", the loop started a long
 * paint, PROTO_PollCan stopped being called, the 31-slot ring overflowed and DATA frames were dropped.
 *
 * Both timestamps are consulted, each with an unsigned wrap-safe difference (msTimer is 32-bit and wraps
 * after 49 days; every comparison here is subtraction, never ordering). s_canLastMs is refreshed for
 * EVERY frame taken off the bus - including frames the application later rejects - because the painter
 * must stay out of the way of traffic, not of accepted traffic.
 *
 * The serial-only PROTO_Quiet stays as it is (the once-a-second beacon uses it, and gating the beacon on
 * CAN traffic would silence the console on a busy bus, which is exactly when it is needed). */
uint8_t PROTO_QuietAll(uint16_t ms)
{
    if ((uint32_t)(msTimer - s_lastByte) <= (uint32_t)ms)
        return 0;                                    /* the serial lead is still talking */

    if (s_canSeen && (uint32_t)(msTimer - s_canLastMs) <= (uint32_t)ms)
        return 0;                                    /* the bus is still talking */

    return 1;
}


