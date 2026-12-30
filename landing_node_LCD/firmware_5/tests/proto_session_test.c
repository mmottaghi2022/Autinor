//
//  proto_session_test.c -- WHEN is a pending session completed? (V3.4 D1)
//
//  Why this is a model and not a link against proto.c: proto.c includes app.h, which includes the vendor
//  CMSIS headers and the ST register map, so it cannot be compiled on a host. The ordering decision that D1
//  changes is therefore transcribed here, statement for statement, from the V3.4 sources:
//
//      proto.c  PROTO_PollCan()      : session_tick / ICAN_Service / drain frames -> PROTO_ServiceSession()
//                                      (the last step is what V3.4 adds)
//      proto.c  session_tick()       : expires ONLY state == SES_OPEN
//      proto.c  PROTO_ServiceSession : PENDING -> (expired | NET | GEN_FAIL | OPEN + ACCEPT)
//      main.c   main loop            : PROTO_Poll()  [and, in V3.3 ONLY, PROTO_ServiceSession()]
//      menu.c   MENU_Run()           : PROTO_PollCan()   [and nothing else - the V3.3 trap]
//
//  What it proves: with the V3.3 wiring a UID pair confirmed while the menu is open is NEVER answered and
//  the session LINGERS (nothing is sent, and no later UID half is accepted); with the V3.4 wiring the same
//  pair is answered in the same pass. It also pins what D1 must not break: one persist per session, one
//  ACCEPT, no re-entrant second completion, the 5 s deadline unchanged, and the documented failure when the
//  generation cannot be persisted.
//
//  Built and run by tests/run-tests.ps1 (needs a host C compiler). tests/model/model_tests.js is the same
//  model in JavaScript, for a machine with no C compiler; keep the two in step.
//
#include <stdio.h>
#include <stdint.h>
#include <string.h>

#define SESSION_MS  5000u

#define SES_NONE    0u
#define SES_PENDING 1u
#define SES_OPEN    2u

/* which loop calls what - the only difference between V3.3 and V3.4 */
#define WIRE_V33    0       /* PROTO_ServiceSession() from main() only                  */
#define WIRE_V34    1       /* PROTO_ServiceSession() at the end of PROTO_PollCan()     */
#define MODE_MAIN   0
#define MODE_MENU   1

typedef struct {
    uint8_t op;
    uint8_t sid;
} Frame;

typedef struct {
    uint8_t  state, sid, allowNet, uidHave, uidOk;
    uint16_t gen, deadline;

    /* counters, as in proto.c */
    uint16_t pendingN, doneN, expN, rejNet, rejUid, genFailN;

    /* observable side effects */
    int persistCalls;           /* CFG_SetGen() invocations                    */
    int accepts;                /* SES_ACCEPT frames that went out             */
    int serviceCalls;           /* PROTO_ServiceSession() invocations          */
} S;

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

static void ses_reset(S *s, uint8_t allowNet)
{
    memset(s, 0, sizeof *s);
    s->allowNet = allowNet;
    s->uidOk    = 1;
    s->state    = SES_NONE;
}

/* ---- the model of the firmware ------------------------------------------------------------------- */

static void ses_target(S *s, uint8_t sid, uint16_t gen, uint16_t now)
{
    /* proto.c OP_TARGET: tag ok, link ok, sid != 0, gen newer -> skeleton; state NONE, deadline armed */
    s->sid      = sid;
    s->gen      = gen;
    s->uidHave  = 0;
    s->state    = SES_NONE;
    s->deadline = (uint16_t)(now + SESSION_MS);
}

static void ses_half(S *s, uint8_t op, uint8_t sid, uint16_t now)
{
    uint8_t bit;

    if (s->state != SES_NONE || sid != s->sid)
        return;                                         /* silent guard 1: proto.c:1002 */
    if ((int16_t)(now - s->deadline) > 0)
        return;                                         /* silent guard 2: proto.c:1011 */

    bit = (uint8_t)((op == 0x0C) ? 1u : 2u);
    s->uidHave |= bit;

    if (s->uidHave != 3u)
    {
        s->deadline = (uint16_t)(now + SESSION_MS);     /* still waiting for the other half */
        return;
    }

    if (!s->allowNet) { s->state = SES_NONE; s->rejNet++; return; }
    if (!s->uidOk)    { s->state = SES_NONE; s->rejUid++; return; }

    s->state    = SES_PENDING;                          /* proto.c:1044 - NO answer yet */
    s->pendingN++;
    s->deadline = (uint16_t)(now + SESSION_MS);
}

static void ses_tick(S *s, uint16_t now)
{
    /* proto.c:217 - ONLY an open session expires here. A pending session is left alone, which is exactly
       why the V3.3 menu case LINGERED instead of failing loudly. */
    if (s->state != SES_OPEN)
        return;
    if ((int16_t)(now - s->deadline) <= 0)
        return;
    s->state = SES_NONE;
    s->expN++;
}

static int ses_service(S *s, uint16_t now, int persistOk)
{
    s->serviceCalls++;

    if (s->state != SES_PENDING)
        return 0;                                       /* re-entrancy guard: proto.c:2023 */

    if ((int16_t)(now - s->deadline) > 0)
    {
        s->state = SES_NONE;
        s->expN++;
        return -1;                                      /* proto.c:2026 - sends NOTHING */
    }
    if (!s->allowNet)
    {
        s->state = SES_NONE;
        s->rejNet++;
        return -2;
    }
    if (!persistOk)
    {
        s->state = SES_NONE;
        s->genFailN++;
        return -3;
    }

    s->persistCalls++;                                  /* CFG_SetGen(), exactly once */
    s->state = SES_OPEN;
    s->doneN++;
    s->accepts++;
    s->deadline = (uint16_t)(now + SESSION_MS);
    return 1;
}

/* One pass of whichever loop is running. `n` frames are drained first, as PROTO_PollCan() does. */
static int pass(S *s, uint16_t now, int wiring, int mode, int persistOk, const Frame *fr, int n)
{
    int i, acc = 0, r;

    ses_tick(s, now);

    for (i = 0; i < n; i++)
    {
        if (fr[i].op == 0x0B)      ses_target(s, fr[i].sid, 7, now);
        else if (fr[i].op == 0x0C) ses_half(s, 0x0C, fr[i].sid, now);
        else if (fr[i].op == 0x0D) ses_half(s, 0x0D, fr[i].sid, now);
    }

    if (wiring == WIRE_V34)
    {
        r = ses_service(s, now, persistOk);
        if (r == 1) acc++;
    }
    else if (mode == MODE_MAIN)
    {
        /* V3.3: main() called it. The menu never did. */
        r = ses_service(s, now, persistOk);
        if (r == 1) acc++;
    }

    return acc;
}

/* ===================================================================================================
 *  The scenarios the review asked for.
 * =================================================================================================== */

/* 1. THE ORIGINAL FAILURE, REPRODUCED: a pair confirmed while the menu is open. */
static void t_v33_menu_failure(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;

    check(pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 3) == 0, "V3.3/menu: the pass sends no ACCEPT");
    check(s.state == SES_PENDING, "V3.3/menu: the session is PENDING");
    check(s.pendingN == 1, "V3.3/menu: the pending state was created");
    check(s.doneN == 0 && s.accepts == 0, "V3.3/menu: nothing is open and nothing was answered");
    check(s.persistCalls == 0, "V3.3/menu: the generation was never persisted");

    /* The menu keeps running. Nothing expires it (session_tick handles OPEN only) and nothing answers it. */
    now = (uint16_t)(now + SESSION_MS + 1u);
    check(pass(&s, now, WIRE_V33, MODE_MENU, 1, NULL, 0) == 0, "V3.3/menu: still no ACCEPT after the deadline");
    check(s.state == SES_PENDING, "V3.3/menu: the session LINGERS - this is the V3.3 defect");
    check(s.expN == 0, "V3.3/menu: it is not even expired; no code path could expire it");

    /* A repeated half is swallowed by the state guard, so the host cannot recover either. */
    f[0].op = 0x0D; f[0].sid = 1;
    (void)pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 1);
    check(s.uidHave == 3, "V3.3/menu: a repeated half changes nothing");
    check(s.accepts == 0, "V3.3/menu: nothing ever reaches the bus");
}

/* 2. THE V3.4 FIX: the same frames, the same loop, one pass. */
static void t_v34_menu_completes(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;

    check(pass(&s, now, WIRE_V34, MODE_MENU, 1, f, 3) == 1, "V3.4/menu: the same pass answers the ACCEPT");
    check(s.state == SES_OPEN, "V3.4/menu: the session is OPEN");
    check(s.doneN == 1 && s.accepts == 1, "V3.4/menu: one completion, one ACCEPT");
    check(s.persistCalls == 1, "V3.4/menu: the generation was persisted exactly once");
    check(s.expN == 0, "V3.4/menu: nothing expired");
}

/* 3. The normal main loop - and the V3.3 wiring on that loop, which was never broken. */
static void t_main_loop(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;

    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;

    ses_reset(&s, 1);
    check(pass(&s, now, WIRE_V34, MODE_MAIN, 1, f, 3) == 1, "V3.4/main: completes in one pass");
    check(s.state == SES_OPEN && s.accepts == 1, "V3.4/main: open, answered");

    ses_reset(&s, 1);
    check(pass(&s, now, WIRE_V33, MODE_MAIN, 1, f, 3) == 1, "V3.3/main: still completes (the main loop was never the problem)");
    check(s.state == SES_OPEN && s.accepts == 1, "V3.3/main: open, answered");
}

/* 4. Session timeout: reached only when the loop really did not run. */
static void t_timeout(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;

    (void)pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 3);     /* pending, deliberately not serviced */
    check(s.state == SES_PENDING, "timeout: pending before the deadline");

    now = (uint16_t)(now + SESSION_MS + 1u);
    check(pass(&s, now, WIRE_V34, MODE_MAIN, 1, NULL, 0) == 0, "timeout: no ACCEPT is sent");
    check(s.state == SES_NONE, "timeout: the session is dropped");
    check(s.expN == 1, "timeout: it is COUNTED (observable, no longer silent)");
    check(s.persistCalls == 0 && s.accepts == 0, "timeout: nothing persisted, nothing sent");
    check(SESSION_MS == 5000u, "timeout: the 5 s window is unchanged");
}

/* 5. Duplicate UID responses. */
static void t_duplicate_halves(void)
{
    S s;
    Frame f[4];
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;
    f[3].op = 0x0D; f[3].sid = 1;                          /* the half arrives twice */

    check(pass(&s, now, WIRE_V34, MODE_MENU, 1, f, 4) == 1, "duplicate HI: exactly one ACCEPT");
    check(s.accepts == 1 && s.persistCalls == 1, "duplicate HI: one persist, one ACCEPT");
    check(s.uidHave == 3, "duplicate HI: the pair stays complete");
    check(s.state == SES_OPEN, "duplicate HI: the session is open, not re-opened");
}

/* 6. No duplicate generation persistence, no duplicate ACCEPT. */
static void t_no_double_persist(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;
    (void)pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 3);     /* pending, unserviced */

    check(ses_service(&s, now, 1) == 1, "no double persist: the first call opens the session");
    check(ses_service(&s, now, 1) == 0, "no double persist: the second call does nothing");
    check(ses_service(&s, now, 1) == 0, "no double persist: and so does a third");
    check(s.persistCalls == 1, "no double persist: CFG_SetGen ran exactly once");
    check(s.accepts == 1 && s.doneN == 1, "no double persist: one ACCEPT, one completion");
}

/* 7. Generation persistence failure - the V3.2 contract, preserved. */
static void t_persist_failure(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;
    (void)pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 3);

    check(ses_service(&s, now, 0) == -3, "persist failure: the session is refused");
    check(s.state == SES_NONE, "persist failure: the session is dropped");
    check(s.genFailN == 1, "persist failure: counted");
    check(s.accepts == 0 && s.persistCalls == 0, "persist failure: no ACCEPT, nothing persisted");

    /* the host retries with the SAME generation: a fresh TARGET is still a legitimate advance */
    check(pass(&s, now, WIRE_V34, MODE_MENU, 1, f, 3) == 1, "persist failure: the retry completes");
    check(s.doneN == 1 && s.persistCalls == 1, "persist failure: one open after the retry");
}

/* 8. No re-entrant completion. */
static void t_reentrancy(void)
{
    S s;
    Frame f[3];
    uint16_t now = 1000;
    int a, b;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;
    (void)pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 3);

    a = ses_service(&s, now, 1);
    b = ses_service(&s, now, 1);                           /* called again inside the same pass */
    check(a == 1 && b == 0, "re-entrancy: the second completion is refused");
    check(s.persistCalls == 1 && s.accepts == 1, "re-entrancy: one persist, one ACCEPT");
    check(s.serviceCalls == 2, "re-entrancy: both calls were made, the second was harmless");
}

/* 9. A new TARGET clears a lingering pending session (the only way out in V3.3). */
static void t_target_preempts(void)
{
    S s;
    Frame f[3], t;
    uint16_t now = 1000;

    ses_reset(&s, 1);
    f[0].op = 0x0B; f[0].sid = 1;
    f[1].op = 0x0C; f[1].sid = 1;
    f[2].op = 0x0D; f[2].sid = 1;
    (void)pass(&s, now, WIRE_V33, MODE_MENU, 1, f, 3);
    check(s.state == SES_PENDING, "pre-empt: pending to start with");

    t.op = 0x0B; t.sid = 2;
    (void)pass(&s, now, WIRE_V34, MODE_MENU, 1, &t, 1);
    check(s.state == SES_NONE && s.sid == 2 && s.uidHave == 0, "pre-empt: a new TARGET clears the lingering session");
    check(s.accepts == 0, "pre-empt: the new TARGET alone answers nothing");
}

int main(void)
{
    printf("proto_session_test -- V3.4 session servicing model (deadline %u ms)\n", (unsigned)SESSION_MS);

    t_v33_menu_failure();
    t_v34_menu_completes();
    t_main_loop();
    t_timeout();
    t_duplicate_halves();
    t_no_double_persist();
    t_persist_failure();
    t_reentrancy();
    t_target_preempts();

    printf("  %d checks, %d failure(s)\n", checks, failures);
    if (failures)
    {
        printf("RESULT: %d FAILED\n", failures);
        return 1;
    }
    printf("RESULT: all pass\n");
    return 0;
}



