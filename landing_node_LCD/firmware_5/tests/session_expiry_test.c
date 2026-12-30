//
//  session_expiry_test.c -- WHO expires a session, and who cleans up after it?  (V3.6 R5)
//
//  THE DEFECT THIS PINS (proto.c:178, V3.5 and earlier):
//
//      if ((int16_t)(msTimer - s_ses.deadline) > 0) { s_ses.state = SES_NONE; return 0; }
//
//  session_alive() expired the session as a SIDE EFFECT of being asked. session_tick() - the only
//  function that aborts the transfer the session owned and releases its ownership - looks at
//  `state != SES_OPEN` FIRST and returns. So one late frame was enough to destroy the cleanup:
//
//      PROTO_PollCan():  session_tick()  ->  drain up to 31 frames  ->  PROTO_ServiceSession()
//                                            ^ a deadline that passes during the drain is caught by a
//                                              handler's session_alive() call, never by a tick
//
//  and the damage is permanent: s_pendOn stays 1 (PROTO_IsBusy() true for ever -> the console stays
//  muted and a later TARGET no longer sees the store as closed), s_xferOn/s_xferCan keep a transfer
//  that does not exist (the serial carrier stays locked out), the STORE upload stays open and
//  s_sesExpN never counts the expiry.
//
//  WHY THIS IS A MODEL AND NOT A LINK AGAINST proto.c: proto.c includes app.h, which includes the vendor
//  CMSIS headers and the ST register map, so it cannot be compiled off-target. Every statement below is
//  transcribed from the V3.6 sources at the line quoted next to it.
//
//  MIRRORS (V3.6, after the fix)
//      proto.c:201-205   session_alive()      state == SES_OPEN && (int16_t)(msTimer - deadline) <= 0,
//                                             NO side effect                             (m_alive)
//      proto.c:207-210   session_touch()      deadline = msTimer + SESSION_MS           (m_touch)
//      proto.c:216-222   session_drop()       state/netAllow/id/uidHave cleared         (m_drop)
//      proto.c:255-281   session_tick()       OPEN only; past the deadline: abort the transfer ONLY
//                                             when s_xferOn && s_xferCan, release it in the same
//                                             branch, s_sesExpN++, session_drop()          (m_tick)
//      proto.c:1957-2006 PROTO_PollCan()      session_tick -> drain -> service          (m_pass)
//      proto.c:2122-2167 PROTO_ServiceSession PENDING -> expired | NET | GEN_FAIL | OPEN (m_service)
//      proto.c:439-472   OP_BEGIN             gates, touch, ownership, STORE_Abort      (m_begin)
//      proto.c:474-650   OP_DATA              CAN needs a session; owner; pendOn->STORE_Begin;
//                                             touch only if alive                          (m_data)
//      proto.c:652-745   OP_END               owner; CAN needs alive+id; commit releases  (m_end)
//      proto.c:2085-2088 PROTO_IsBusy()       STORE_Busy() || s_pendOn                   (m_busy)
//
//  WHAT IT CANNOT PROVE: that the compiled firmware behaves this way. It proves the DECISION TABLE
//  above is self-consistent across expiry, abort, ownership release and the frame guards. It says
//  nothing about NAND timing, ICAN ring loss, or whether a frame reaches the handler at all - those need
//  the bench. m->buggy reproduces the V3.5 side effect, so every scenario runs against BOTH rules and
//  the pair of results is the proof.
//
//  Built and run by tests/run-tests.ps1 (host compiler) or tests/run-c-tests-qemu.ps1 (ARM + QEMU).
//  tests/model/expiry_model.js is the same model in JavaScript; keep the two in step.
//
#include <stdio.h>
#include <stdint.h>
#include <string.h>

#define SESSION_MS   5000u

#define SES_NONE     0u
#define SES_PENDING  1u
#define SES_OPEN     2u

/* NAK details, as proto.c answers them */
#define NAK_TRANSFER    7     /* no transfer open for this carrier           */
#define NAK_NO_SESSION  10    /* no live session                            */
#define NAK_BAD_SESSION 11    /* session id missing or not this session     */

#define CAN     1
#define SERIAL  0

/* Everything the firmware keeps about a session, plus the transfer it may own. */
typedef struct {
    /* --- proto.c s_ses --- */
    uint8_t  state, netAllow, id, op, uidHave, uidOk;
    uint16_t gen, deadline, lastGen;

    /* --- proto.c ownership: s_xferOn, s_xferCan, s_pendOn, s_dataCount, s_gapGate --- */
    uint8_t  xferOn, xferCan, pendOn, dataCount, gapGate;
    uint8_t  storeOpen;               /* STORE_UploadOpen()                         */

    /* --- proto.c counters --- */
    uint16_t pendingN, doneN, expN, genFailN;

    /* --- observables the firmware does not keep: what "exactly once" is checked against --- */
    int storeAborts;                  /* every STORE_Abort() call                   */
    int tickAborts;                   /* ... of which came from session_tick()      */
    int releases;                     /* ... that cleared an ownership that existed */
    int accepts, persists;

    int buggy;                        /* 1 = reproduce the V3.5 side effect         */
    uint16_t now;
} M;

static int checks, failures;

static void check(int cond, const char *what)
{
    checks++;
    if (!cond)
    {
        failures++;
        printf("  FAIL: %s\n", what);
    }
}

/* ------------------------------------------------------------------ the firmware model ------------- */

/* proto.c: (int16_t)(msTimer - s_ses.deadline) > 0 -- unsigned wrap, then a signed compare. */
static int m_past(const M *m)
{
    return ((int16_t)(m->now - m->deadline) > 0);
}

/* proto.c:201-205 session_alive() -- V3.6: a PURE predicate. buggy = the V3.5 statement. */
static uint8_t m_alive(M *m)
{
    if (m->state != SES_OPEN)
        return 0;
    if (m_past(m))
    {
        if (m->buggy)
            m->state = SES_NONE;      /* <- the side effect under test; only when reproducing V3.5 */
        return 0;
    }
    return 1;
}

static void m_touch(M *m)
{
    m->deadline = (uint16_t)(m->now + SESSION_MS);
}

static void m_drop(M *m)
{
    m->state    = SES_NONE;
    m->netAllow = 0;
    m->id       = 0;
    m->uidHave  = 0;
}

/* proto.c:255-281 session_tick() -- the ONLY owner of the expiry transition and of the cleanup. */
static void m_tick(M *m)
{
    if (m->state != SES_OPEN)
        return;
    if (!m_past(m))
        return;

    if (m->xferOn && m->xferCan)
    {
        m->storeAborts++;
        m->tickAborts++;
        m->releases++;                /* an ownership that existed is released, here and only here */
        m->storeOpen = 0;
        m->pendOn    = 0;
        m->xferOn    = 0;
        m->xferCan   = 0;
        m->dataCount = 0;
    }
    m->expN++;
    m_drop(m);
}

/* proto.c:2085-2088 PROTO_IsBusy() -- what "nothing ever cleans up" looks like from outside. */
static int m_busy(const M *m)
{
    return (m->storeOpen || m->pendOn);
}

/* proto.c:2122-2167 PROTO_ServiceSession(). 1 = ACCEPT sent, 0 = nothing, <0 = refused. */
static int m_service(M *m, int persistOk)
{
    if (m->state != SES_PENDING)
        return 0;
    if (m_past(m))
    {
        m_drop(m);
        m->expN++;
        return -1;
    }
    if (!m->netAllow)
    {
        m_drop(m);
        return -2;
    }
    if (!persistOk)
    {
        m_drop(m);
        m->genFailN++;
        return -3;
    }
    m->persists++;
    m->lastGen = m->gen;
    m->state   = SES_OPEN;
    m->doneN++;
    m->accepts++;
    m_touch(m);
    return 1;
}

/* proto.c:880-997 OP_TARGET, reduced to what this model needs. */
static void m_target(M *m, uint8_t sid, uint16_t gen)
{
    m->id       = sid;
    m->gen      = gen;
    m->uidHave  = 0;
    m->state    = SES_NONE;
    m->netAllow = 1;
    m_touch(m);
}

/* proto.c:1000-1095 OP_UID_LO/HI, reduced: two halves with a matching UID -> PENDING. */
static uint8_t m_half(M *m, uint8_t bit)
{
    if (m->state != SES_NONE)
        return 0;                                    /* silent guard: proto.c:1022           */
    if (m_past(m))
        return 0;                                    /* silent guard: proto.c:1031           */
    m->uidHave |= bit;
    if (m->uidHave != 3u)
    {
        m_touch(m);
        return 0;
    }
    if (!m->uidOk)
    {
        m_drop(m);
        return 0;
    }
    m->state = SES_PENDING;                          /* proto.c:1065 - no answer yet         */
    m->pendingN++;
    m_touch(m);
    return 1;
}

/* proto.c:439-472 OP_BEGIN. Returns the NAK detail, or 0 for ack(0,0). */
static int m_begin(M *m, int can)
{
    if (!m_alive(m))
        return NAK_NO_SESSION;                       /* proto.c:443                          */
    if (m->xferOn && can != m->xferCan)
        return NAK_TRANSFER;                         /* proto.c:454 xfer_owner_ok()          */
    m_touch(m);                                      /* proto.c:459                          */
    m->xferCan   = (uint8_t)can;
    m->xferOn    = 1;
    m->pendOn    = 1;
    m->dataCount = 0;
    m->gapGate   = 0;
    m->storeAborts++;                                /* proto.c:470 STORE_Abort()            */
    m->storeOpen = 0;
    return 0;
}

/* proto.c:474-650 OP_DATA. One 6-byte frame; the first DATA of a transfer opens the store. */
static int m_data(M *m, int can)
{
    if (can && !m_alive(m))
        return NAK_NO_SESSION;                       /* proto.c:492                          */
    if (m->xferOn && can != m->xferCan)
        return NAK_TRANSFER;                         /* proto.c:502                          */
    if (m->pendOn)
    {
        m->storeOpen = 1;                            /* proto.c:525 STORE_Begin()            */
        m->pendOn    = 0;
    }
    if (!m->storeOpen)
        return NAK_TRANSFER;                         /* proto.c:551                          */
    if (m_alive(m))                                  /* proto.c:630 - V3.6: not the raw state */
        m_touch(m);
    m->dataCount++;
    return 0;
}

/* proto.c:652-745 OP_END. */
static int m_end(M *m, int can, uint8_t sid)
{
    if (m->xferOn && can != m->xferCan)
        return NAK_TRANSFER;                         /* proto.c:659                          */
    if (can)
    {
        if (!m_alive(m) || sid == 0 || sid != m->id)
            return NAK_BAD_SESSION;                  /* proto.c:676                          */
    }
    else if (sid != 0 && sid != m->id)
    {
        return NAK_BAD_SESSION;                      /* proto.c:682                          */
    }
    if (m_alive(m))                                  /* proto.c:723 - V3.6: not the raw state */
        m_touch(m);
    m->storeOpen = 0;                                /* STORE_End() committed                */
    m->xferOn    = 0;
    m->xferCan   = 0;
    m->dataCount = 0;
    return 0;
}

/* One pass of PROTO_PollCan(): tick, drain, service. */
static void m_pass(M *m, int persistOk)
{
    m_tick(m);
    (void)m_service(m, persistOk);
}

static void m_reset(M *m, int buggy)
{
    memset(m, 0, sizeof *m);
    m->uidOk    = 1;
    m->netAllow = 1;
    m->state    = SES_NONE;
    m->buggy    = buggy;
    m->now      = 1000;
}

/* Bring the model to "session OPEN, transfer owned by CAN, store open, one frame accepted". */
static void m_open_transfer(M *m)
{
    m_target(m, 1, 100);
    (void)m_half(m, 1);
    (void)m_half(m, 2);
    m_pass(m, 1);                                    /* -> SES_OPEN + ACCEPT                 */
    (void)m_begin(m, CAN);
    (void)m_data(m, CAN);                            /* -> store open, pendOn = 0            */
}

/* ===================================================================================================
 *  1. THE ORIGINAL DEFECT, REPRODUCED. Every check here fails if someone puts the side effect back.
 * =================================================================================================== */
static void t_defect_reproduced(void)
{
    M m;
    int rc;

    m_reset(&m, 1);                                   /* buggy = the V3.5 rule               */
    m_open_transfer(&m);
    check(m.state == SES_OPEN && m.storeOpen == 1 && m.xferOn == 1, "repro: session open, transfer open, store open");

    m.now = (uint16_t)(m.now + SESSION_MS + 1u);      /* the deadline passes mid-drain        */
    rc = m_data(&m, CAN);                             /* one late CAN frame asks first        */
    check(rc == NAK_NO_SESSION, "repro: the late frame is refused (NAK 10)");
    check(m.state == SES_NONE, "repro: V3.5 - asking the question DESTROYED the OPEN state");

    m_tick(&m);                                       /* the cleanup now finds nothing        */
    check(m.expN == 0, "repro: V3.5 - the expiry is never counted");
    check(m.tickAborts == 0 && m.releases == 0, "repro: V3.5 - no abort, no ownership release");
    check(m.storeOpen == 1, "repro: V3.5 - THE STORE IS STILL OPEN (the transfer leaked)");
    check(m.xferOn == 1 && m.xferCan == CAN, "repro: V3.5 - a dead transfer still owns the carrier");
    check(m_busy(&m) == 1, "repro: V3.5 - PROTO_IsBusy() stays true for ever (console muted)");

    m_tick(&m); m_tick(&m);
    check(m.storeOpen == 1 && m.expN == 0, "repro: V3.5 - repeated ticks cannot recover it either");
}

/* ===================================================================================================
 *  2. THE FIX: same sequence, pure predicate + one cleanup owner.
 *     Covers requirements 1, 2, 3, 4, 5.
 * =================================================================================================== */
static void t_fixed_lifecycle(void)
{
    M m;
    int rc;

    m_reset(&m, 0);
    m_open_transfer(&m);
    check(m.state == SES_OPEN && m.storeOpen == 1, "fix: open session with an active NAND transfer");

    m.now = (uint16_t)(m.now + SESSION_MS + 1u);
    rc = m_data(&m, CAN);                             /* req 2: the late frame asks first     */
    check(rc == NAK_NO_SESSION, "fix: the late frame is refused (NAK 10)");
    check(m.state == SES_OPEN, "fix: req 3 - the session is STILL OPEN, waiting for session_tick()");
    check(m.tickAborts == 0 && m.storeOpen == 1 && m.xferOn == 1,
          "fix: the refused frame performed no partial cleanup");

    m_tick(&m);                                       /* req 1: the cleanup runs              */
    check(m.storeOpen == 0, "fix: req 1 - the active NAND transfer was aborted");
    check(m.tickAborts == 1, "fix: req 4 - STORE_Abort() happened EXACTLY once");
    check(m.releases == 1 && m.xferOn == 0 && m.xferCan == 0,
          "fix: req 5 - ownership released EXACTLY once");
    check(m.pendOn == 0 && m.dataCount == 0, "fix: the pending flag and the progress counter are cleared");
    check(m.expN == 1, "fix: the expiry is counted exactly once");
    check(m.state == SES_NONE && m_busy(&m) == 0, "fix: the session is dropped and the node is idle again");
}

/* ===================================================================================================
 *  3. Requirement 6: repeated session_tick() must not repeat the cleanup.
 * =================================================================================================== */
static void t_tick_idempotent(void)
{
    M m;
    int abortsBefore;

    m_reset(&m, 0);
    m_open_transfer(&m);
    m.now = (uint16_t)(m.now + SESSION_MS + 1u);
    m_tick(&m);

    abortsBefore = m.storeAborts;
    m_tick(&m); m_tick(&m); m_tick(&m); m_tick(&m); m_tick(&m);
    check(m.expN == 1, "idempotent: five more ticks add no expiry");
    check(m.tickAborts == 1, "idempotent: five more ticks add no abort");
    check(m.releases == 1, "idempotent: five more ticks add no release");
    check(m.storeAborts == abortsBefore, "idempotent: five more ticks touch the store not at all");
    check(m.state == SES_NONE, "idempotent: the state stays dropped");
}

/* ===================================================================================================
 *  4. Requirement 7, first half: a transfer owned by ANOTHER carrier is not touched, and a serial
 *     frame must not revive an expired session (the V3.6 session_touch() change).
 * =================================================================================================== */
static void t_other_owner(void)
{
    M m;
    uint16_t deadlineBefore;

    m_reset(&m, 0);
    m_target(&m, 1, 100);                             /* CAN session opens, no transfer yet */
    (void)m_half(&m, 1);
    (void)m_half(&m, 2);
    m_pass(&m, 1);
    check(m.state == SES_OPEN && m.xferOn == 0, "owner: CAN session open and idle");

    check(m_begin(&m, SERIAL) == 0, "owner: a serial BEGIN is accepted while nothing is in flight");
    check(m.xferCan == SERIAL && m.xferOn == 1, "owner: the serial carrier owns the transfer");
    check(m_data(&m, SERIAL) == 0 && m.storeOpen == 1, "owner: the serial DATA opened the store");

    m.now = (uint16_t)(m.now + SESSION_MS + 1u);      /* the CAN session runs out meanwhile  */
    deadlineBefore = m.deadline;
    check(m_data(&m, SERIAL) == 0, "owner: the serial frame is still served (it never needed a session)");
    check(m.deadline == deadlineBefore, "owner: ... and it did NOT revive the expired CAN session");
    check(m.state == SES_OPEN, "owner: the stale OPEN state is left for session_tick(), not consumed here");

    m_tick(&m);
    check(m.expN == 1, "owner: the CAN session expired");
    check(m.storeOpen == 1 && m.xferOn == 1 && m.xferCan == SERIAL,
          "owner: req 7 - the SERIAL transfer was NOT aborted by the CAN session's expiry");
    check(m.tickAborts == 0 && m.releases == 0,
          "owner: req 7 - no abort and no release of somebody else's transfer");

    m_tick(&m);
    check(m.storeOpen == 1, "owner: and it stays untouched on every later tick");
}

/* ===================================================================================================
 *  5. Requirement 7, second half: cleanup from an OLD session cannot abort a NEW one.
 * =================================================================================================== */
static void t_new_session_safe(void)
{
    M m;

    m_reset(&m, 0);
    m_open_transfer(&m);
    m.now = (uint16_t)(m.now + SESSION_MS + 1u);
    m_tick(&m);                                       /* the old session is cleaned up       */
    check(m.expN == 1 && m.state == SES_NONE, "new: the old session is gone");

    /* A fresh transaction, with a fresh deadline, and its own transfer. */
    m_target(&m, 2, 101);
    (void)m_half(&m, 1);
    (void)m_half(&m, 2);
    m_pass(&m, 1);
    check(m.state == SES_OPEN && m.id == 2, "new: the new session is open");
    check(m_begin(&m, CAN) == 0 && m_data(&m, CAN) == 0, "new: its transfer is open");

    m_tick(&m);                                       /* a tick in the very same millisecond  */
    check(m.expN == 1, "new: req 7 - the old expiry is not applied twice");
    check(m.xferOn == 1 && m.storeOpen == 1 && m.tickAborts == 1,
          "new: req 7 - the new transfer was NOT aborted (abort count still 1, from the old one)");
    check(m.state == SES_OPEN, "new: the new session is untouched");

    /* And it does expire on its OWN deadline, once. */
    m.now = (uint16_t)(m.now + SESSION_MS + 1u);
    m_tick(&m);
    check(m.expN == 2 && m.tickAborts == 2 && m.state == SES_NONE,
          "new: the new session expires on its own deadline, once");
}

/* ===================================================================================================
 *  6. Requirement 8: the timer wraparound.
 * =================================================================================================== */
static void t_wraparound(void)
{
    M m;

    m_reset(&m, 0);
    m.now = 65530;                                    /* 90 ms below the 16-bit wrap         */
    m_open_transfer(&m);                              /* deadline = (65530 + 5000) & 0xFFFF  */
    check(m.state == SES_OPEN, "wrap: the session opened across the wrap");
    check(m.deadline == 4994, "wrap: the deadline really did wrap (4994)");

    m.now = 4994;                                     /* exactly at the deadline             */
    check(m_alive(&m) == 1, "wrap: exactly at the deadline the session is still alive (delta 0)");
    m_tick(&m);
    check(m.expN == 0 && m.storeOpen == 1, "wrap: and tick leaves it alone");

    m.now = 4995;                                     /* one millisecond past                */
    check(m_alive(&m) == 0, "wrap: one millisecond past the wrapped deadline it is not alive");
    check(m.state == SES_OPEN, "wrap: and the state is still OPEN (only tick may drop it)");
    m_tick(&m);
    check(m.expN == 1 && m.tickAborts == 1 && m.storeOpen == 0,
          "wrap: the wraparound expiry cleans up exactly once");

    /* The other side of the wrap: a deadline far in the "past" as unsigned, still future as signed. */
    m_reset(&m, 0);
    m.now = 4000;
    m_open_transfer(&m);                              /* deadline 9000                       */
    m.now = 65500;                                    /* (int16_t)(65500 - 9000) = -9068 < 0 */
    check(m_alive(&m) == 1, "wrap: a now beyond the wrap is correctly seen as BEFORE the deadline");
    m_tick(&m);
    check(m.expN == 0, "wrap: no false expiry from the unsigned difference");
}

/* ===================================================================================================
 *  7. Requirement 9: an unexpired session behaves exactly as before.
 * =================================================================================================== */
static void t_normal_session(void)
{
    M m;
    int i;

    m_reset(&m, 0);
    m_target(&m, 1, 100);
    (void)m_half(&m, 1);
    (void)m_half(&m, 2);
    check(m.state == SES_PENDING, "normal: the UID pair makes it pending, nothing more");
    check(m_service(&m, 1) == 1, "normal: the service call opens it and answers");
    check(m.state == SES_OPEN && m.accepts == 1 && m.persists == 1, "normal: one persist, one ACCEPT");
    check(m_alive(&m) == 1, "normal: a fresh session is alive");

    for (i = 0; i < 20; i++)
    {
        m.now = (uint16_t)(m.now + 200u);             /* 4 s of traffic, 200 ms apart        */
        if (i == 0) check(m_begin(&m, CAN) == 0, "normal: BEGIN accepted");
        if (m_data(&m, CAN) != 0) { check(0, "normal: every DATA accepted"); break; }
        m_tick(&m);
    }
    check(m.state == SES_OPEN, "normal: the session is kept alive by traffic");
    check(m.expN == 0 && m.tickAborts == 0 && m.releases == 0, "normal: nothing expired, nothing aborted");
    check(m.storeOpen == 1 && m.xferOn == 1, "normal: the transfer is intact");

    check(m_end(&m, CAN, 1) == 0, "normal: END commits");
    check(m.storeOpen == 0 && m.xferOn == 0 && m.releases == 0,
          "normal: a commit releases the ownership without the tick's help");
    check(m.state == SES_OPEN, "normal: the session survives the commit");
}

/* ===================================================================================================
 *  8. Requirement 10: a generation that cannot be persisted still behaves exactly as documented.
 * =================================================================================================== */
static void t_persist_failure(void)
{
    M m;

    m_reset(&m, 0);
    m_target(&m, 1, 100);
    (void)m_half(&m, 1);
    (void)m_half(&m, 2);
    check(m.state == SES_PENDING, "genfail: pending");
    check(m_service(&m, 0) == -3, "genfail: the service refuses (SES_GEN_FAIL, sends no ACCEPT)");
    check(m.state == SES_NONE && m.genFailN == 1, "genfail: the session is dropped and counted");
    check(m.accepts == 0 && m.persists == 0, "genfail: nothing was answered and nothing was written");
    check(m.tickAborts == 0 && m.releases == 0 && m_busy(&m) == 0,
          "genfail: no transfer state was invented or touched");

    /* The documented retry: the same generation is still a valid advance while the window is unchanged. */
    m_target(&m, 1, 100);
    (void)m_half(&m, 1);
    (void)m_half(&m, 2);
    check(m_service(&m, 1) == 1, "genfail: a retry with the same generation works");
    check(m.state == SES_OPEN && m.accepts == 1 && m.persists == 1 && m.lastGen == 100,
          "genfail: one ACCEPT, one persist, window advanced once");
}

/* ===================================================================================================
 *  9. THE ACCEPTANCE CRITERION: no frame consumes an expired OPEN session, and the one tick that
 *     follows performs the whole abort-and-release exactly once.
 * =================================================================================================== */
static void t_expired_state_authorises_nothing(void)
{
    M m;

    m_reset(&m, 0);
    m_open_transfer(&m);
    m.now = (uint16_t)(m.now + SESSION_MS + 1u);

    check(m_begin(&m, CAN) == NAK_NO_SESSION, "criterion: BEGIN refused (NAK 10)");
    check(m_data(&m, CAN) == NAK_NO_SESSION, "criterion: DATA refused (NAK 10)");
    check(m_end(&m, CAN, 1) == NAK_BAD_SESSION, "criterion: END refused (NAK 11)");

    check(m.state == SES_OPEN, "criterion: the state is untouched by all three");
    check(m.storeOpen == 1 && m.xferOn == 1 && m.xferCan == CAN,
          "criterion: no frame cleaned up partially");
    check(m.expN == 0 && m.tickAborts == 0, "criterion: no frame recorded the expiry");

    m_pass(&m, 1);                                    /* session_tick(): the one owner        */
    check(m.expN == 1, "criterion: exactly one expiry");
    check(m.storeOpen == 0, "criterion: the store was aborted");
    check(m.xferOn == 0 && m.xferCan == 0, "criterion: the ownership was released");
    check(m.releases == 1 && m.tickAborts == 1, "criterion: both exactly once");
    check(m.state == SES_NONE && m_busy(&m) == 0, "criterion: the node is idle and can be used again");
}

/* ===================================================================================================
 *  10. The predicate is side-effect free with a live session AND with an expired one.
 * =================================================================================================== */
static void t_purity(void)
{
    M a, b;
    int i;

    m_reset(&a, 0);
    m_open_transfer(&a);
    b = a;
    for (i = 0; i < 5; i++) (void)m_alive(&a);
    check(memcmp(&a, &b, sizeof a) == 0, "purity: asking a LIVE session changes nothing");

    a.now = (uint16_t)(a.now + SESSION_MS + 1u);
    b = a;
    for (i = 0; i < 5; i++) check(m_alive(&a) == 0, "purity: an expired session answers 0");
    check(memcmp(&a, &b, sizeof a) == 0, "purity: asking an EXPIRED session changes nothing either");
    check(a.state == SES_OPEN, "purity: it is still OPEN - only session_tick() may drop it");
}

int main(void)
{
    printf("session_expiry_test -- V3.6 R5: expiry, abort and ownership release (deadline %u ms)\n",
           (unsigned)SESSION_MS);

    t_defect_reproduced();
    t_fixed_lifecycle();
    t_tick_idempotent();
    t_other_owner();
    t_new_session_safe();
    t_wraparound();
    t_normal_session();
    t_persist_failure();
    t_expired_state_authorises_nothing();
    t_purity();

    printf("  %d checks, %d failure(s)\n", checks, failures);
    if (failures)
    {
        printf("RESULT: %d FAILED\n", failures);
        return 1;
    }
    printf("RESULT: all pass\n");
    return 0;
}
