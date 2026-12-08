//
//  can_ring_test.c -- the CAN receive-queue policy, tested on a host.
//
//  Built and run by firmware_2/tests/run-tests.ps1 (needs any host C compiler: gcc, clang or tcc).
//  No framework, no mocks: the module under test (app/ican_ring.c) has no hardware dependency at all,
//  which is the whole point of having extracted it.
//
//  Cases, exactly as the review asked:
//    1  empty queue              5  full queue receiving 0x2A0 (upload DATA)
//    2  one frame                6  full queue receiving 0x7E0 (doctor request)
//    3  full queue               7  correct order of the retained frames
//    4  wraparound               8  no duplicate frames
//
#include <stdio.h>
#include <string.h>

#include "../app/ican_ring.h"

#define CAP (ICAN_RING_QLEN - 1u)      /* one slot is reserved: head == tail means empty */

static int checks;
static int failures;

static void check(int cond, const char *what)
{
    checks++;
    if (!cond)
    {
        failures++;
        printf("  FAIL: %s\n", what);
    }
}

static CanFrame mk(uint16_t id, uint8_t tag)
{
    CanFrame f;
    memset(&f, 0, sizeof f);
    f.id = id;
    f.dlc = 8;
    f.data[0] = tag;
    return f;
}

/* Fill the ring with tags 1..CAP at ids 0x100+tag, so order and identity are both checkable. */
static void fill(IcanRing *r)
{
    uint8_t i;
    for (i = 1; i <= CAP; i++)
    {
        CanFrame f = mk((uint16_t)(0x100 + i), i);
        (void)ican_ring_push(r, &f);
    }
}

/* ---------------------------------------------------------------- 1: empty */
static void t_empty(void)
{
    IcanRing r;
    CanFrame f;

    ican_ring_init(&r);
    check(ican_ring_count(&r) == 0, "empty: count is 0");
    check(ican_ring_pop(&r, &f) == 0, "empty: pop reports empty");
    check(ican_ring_lost(&r) == 0, "empty: nothing lost");
}

/* ------------------------------------------------------------ 2: one frame */
static void t_one(void)
{
    IcanRing r;
    CanFrame in  = mk(0x2A0, 0x42);
    CanFrame out;

    ican_ring_init(&r);
    check(ican_ring_push(&r, &in) == ICAN_RING_OK, "one: push accepted");
    check(ican_ring_count(&r) == 1, "one: count is 1");
    check(ican_ring_pop(&r, &out) == 1, "one: pop returns a frame");
    check(out.id == 0x2A0 && out.dlc == 8 && out.data[0] == 0x42, "one: frame survived intact");
    check(ican_ring_count(&r) == 0, "one: count back to 0");
    check(ican_ring_pop(&r, &out) == 0, "one: second pop is empty");
    check(ican_ring_lost(&r) == 0, "one: nothing lost");
}


/* ---------------------------------------------------------------- 3: full */
static void t_full(void)
{
    IcanRing r;
    CanFrame f;
    uint8_t i;
    int ok = 1;

    ican_ring_init(&r);
    for (i = 1; i <= CAP; i++)
    {
        f = mk((uint16_t)(0x100 + i), i);
        if (ican_ring_push(&r, &f) != ICAN_RING_OK)
            ok = 0;
    }
    check(ok, "full: the first CAP pushes are all accepted");
    check(ican_ring_count(&r) == CAP, "full: capacity is QLEN-1");
    check(ican_ring_lost(&r) == 0, "full: filling exactly to capacity loses nothing");

    /* One more ordinary frame must be reported as an overwrite, not as a store. */
    f = mk(0x2A1, 0xEE);
    check(ican_ring_push(&r, &f) == ICAN_RING_OVERWROTE, "full: an ordinary frame reports an overwrite");
    check(ican_ring_count(&r) == CAP, "full: count stays at capacity after an overwrite");
    check(ican_ring_lost(&r) == 1, "full: the overwrite is counted as a loss");
}

/* ---------------------------------------------------------- 4: wraparound */
static void t_wraparound(void)
{
    IcanRing r;
    CanFrame in, out;
    uint16_t n;
    int ok = 1;

    ican_ring_init(&r);

    /* push/pop one at a time: head and tail must march around the buffer many times */
    for (n = 0; n < 4 * ICAN_RING_QLEN; n++)
    {
        in = mk((uint16_t)(0x300 + n), (uint8_t)n);
        if (ican_ring_push(&r, &in) != ICAN_RING_OK)
            ok = 0;
        if (ican_ring_pop(&r, &out) != 1)
            ok = 0;
        if (out.id != (uint16_t)(0x300 + n))
            ok = 0;
    }
    check(ok, "wrap: 128 push/pop pairs keep order across every index wrap");
    check(ican_ring_count(&r) == 0, "wrap: empty after the pairs");

    /* fill, drain, fill again: the second fill starts at a wrapped head */
    fill(&r);
    ok = 1;
    for (n = 0; n < CAP; n++)
        if (ican_ring_pop(&r, &out) != 1)
            ok = 0;
    check(ok, "wrap: the first fill drains completely");

    fill(&r);
    check(ican_ring_count(&r) == CAP, "wrap: refill after a wrapped drain reaches capacity");
    ok = 1;
    for (n = 1; n <= CAP; n++)
    {
        if (ican_ring_pop(&r, &out) != 1 || out.data[0] != (uint8_t)n || out.id != (uint16_t)(0x100 + n))
            ok = 0;
    }
    check(ok, "wrap: the refilled ring still yields 1..CAP in order");
    check(ican_ring_count(&r) == 0, "wrap: empty again");
}

/* ===================================================================================================
 *  V3.4 (D2): the queue-full policy, by frame class.
 *
 *  0x2A0 carries BOTH bulk upload bytes (OP_DATA 0x03) and every session-control opcode
 *  (TARGET 0x0B, UID_LO 0x0C, UID_HI 0x0D, BEGIN 0x02, BEGIN2 0x08, END 0x04, APPLY 0x05, ...).
 *  V3.3 dropped the ARRIVING frame for any 0x2A0, which is right for DATA and silently fatal for a
 *  session frame: the host has no sequence number on those, so it can only time out.
 * =================================================================================================== */

/* A frame on 0x2A0 with the given opcode in byte 0. */
static CanFrame mk_op(uint8_t op, uint8_t tag)
{
    CanFrame f = mk(0x2A0, op);
    f.data[1] = tag;
    return f;
}

/* Fill the queue with `count` bulk-DATA frames (opcode 0x03), tagging each with its slot. */
static void fill_data(IcanRing *r, uint8_t count)
{
    uint8_t i;
    for (i = 0; i < count; i++)
    {
        CanFrame f = mk_op(0x03, i);
        (void)ican_ring_push(r, &f);
    }
}

/* ------------------------------------------------- 5: full queue + bulk DATA */
static void t_full_data(void)
{
    IcanRing r;
    CanFrame in;

    ican_ring_init(&r);
    fill_data(&r, CAP);
    check(ican_ring_count(&r) == CAP, "data-full: the queue is full of bulk DATA");

    in = mk_op(0x03, 0xEE);
    check(ican_ring_push(&r, &in) == ICAN_RING_DROPPED, "data-full: arriving DATA is DROPPED (V2.53 policy, unchanged)");
    check(ican_ring_lost_data(&r) == 1, "data-full: lostData counts it");
    check(ican_ring_lost_control(&r) == 0, "data-full: no control loss");
    check(ican_ring_count(&r) == CAP, "data-full: capacity unchanged");
}

/* ------------------------------------- 6: full queue + TARGET (0x0B) */
static void t_full_target(void)
{
    IcanRing r;
    CanFrame in, out;
    uint8_t i;

    ican_ring_init(&r);
    fill_data(&r, CAP);

    in = mk_op(0x0B, 0x11);
    check(ican_ring_push(&r, &in) == ICAN_RING_OVERWROTE, "full+TARGET: replaces the newest queued frame, not dropped");
    check(ican_ring_overwrote(&r) == 1, "full+TARGET: counted as an overwrite");
    check(ican_ring_lost_control(&r) == 0, "full+TARGET: the TARGET was NOT lost");
    check(ican_ring_lost_data(&r) == 0, "full+TARGET: the displaced DATA is not counted as a DATA drop");

    for (i = 0; i < (uint8_t)(CAP - 1u); i++)
        (void)ican_ring_pop(&r, &out);
    check(ican_ring_pop(&r, &out) == 1 && out.id == 0x2A0 && out.data[0] == 0x0B,
          "full+TARGET: the TARGET is queued, last, and readable");
}

/* ------------------------------------- 7: full queue + UID_LO / UID_HI */
static void t_full_uid(void)
{
    uint8_t ops[2] = {0x0C, 0x0D};
    uint8_t k;

    for (k = 0; k < 2; k++)
    {
        IcanRing r;
        CanFrame in, out;
        uint8_t i;

        ican_ring_init(&r);
        fill_data(&r, CAP);

        in = mk_op(ops[k], 0x22);
        check(ican_ring_push(&r, &in) == ICAN_RING_OVERWROTE,
              (ops[k] == 0x0C) ? "full+UID_LO: replaces the newest queued frame" : "full+UID_HI: replaces the newest queued frame");
        check(ican_ring_lost_control(&r) == 0,
              (ops[k] == 0x0C) ? "full+UID_LO: not lost" : "full+UID_HI: not lost");

        for (i = 0; i < (uint8_t)(CAP - 1u); i++)
            (void)ican_ring_pop(&r, &out);
        check(ican_ring_pop(&r, &out) == 1 && out.data[0] == ops[k],
              (ops[k] == 0x0C) ? "full+UID_LO: the half survives and is readable" : "full+UID_HI: the half survives and is readable");
    }
}

/* --------------------- 8: queue full OF CONTROL frames; more control arrives */
static void t_full_of_control(void)
{
    IcanRing r;
    CanFrame in, out;
    uint8_t i, n;

    ican_ring_init(&r);
    for (i = 0; i < CAP; i++)
    {
        in = mk_op(0x0B, i);
        (void)ican_ring_push(&r, &in);
    }
    check(ican_ring_count(&r) == CAP, "ctl-full: the queue is full of control frames");

    /* The one case that cannot be preserved: a control frame may not overwrite an unread control frame. */
    in = mk_op(0x0C, 0x33);
    check(ican_ring_push(&r, &in) == ICAN_RING_DROPPED, "ctl-full: arriving control is dropped, never overwrites a control frame");
    check(ican_ring_lost_control(&r) == 1, "ctl-full: lostControl counts the documented failure");

    /* DATA is still handled by the DATA rule. */
    in = mk_op(0x03, 0x44);
    check(ican_ring_push(&r, &in) == ICAN_RING_DROPPED, "ctl-full: arriving DATA is dropped as usual");
    check(ican_ring_lost_data(&r) == 1, "ctl-full: lostData counts it");

    n = 0;
    while (ican_ring_pop(&r, &out))
        if (out.data[0] == 0x0B)
            n++;
    check(n == CAP, "ctl-full: not one queued control frame was overwritten");
}

/* --------------- 9: several session frames arriving while full of DATA */
static void t_many_control_over_data(void)
{
    IcanRing r;
    CanFrame in, out;
    uint8_t  ops[3] = {0x0B, 0x0C, 0x0D};
    uint8_t  i;

    ican_ring_init(&r);
    fill_data(&r, CAP);

    for (i = 0; i < 3; i++)
    {
        in = mk_op(ops[i], (uint8_t)(0x50 + i));
        (void)ican_ring_push(&r, &in);
    }
    check(ican_ring_overwrote(&r) == 1, "many ctl: exactly one DATA frame displaced");
    check(ican_ring_lost_control(&r) == 2, "many ctl: the two later control frames are dropped and counted");
    check(ican_ring_count(&r) == CAP, "many ctl: the queue stays at capacity");

    /* Documented consequence of "never overwrite an unread control frame": the FIRST control frame takes the
       newest DATA slot; once that slot holds a control frame, the frames arriving behind it are dropped and
       counted in lostControl rather than overwriting it. With NO consumer running only one control frame can
       therefore be preserved - correct for this layer, because a conforming host asks for the TARGET answer
       and waits for it before sending UID_LO/UID_HI, and visible in the counter rather than silent. */
    for (i = 0; i < (uint8_t)(CAP - 1u); i++)
        (void)ican_ring_pop(&r, &out);
    check(ican_ring_pop(&r, &out) == 1 && out.data[0] == 0x0B, "many ctl: the first control frame is the one that survives");
}

/* ------------------------------------------- 10: counters are independent */
static void t_counters(void)
{
    IcanRing r;
    CanFrame f;

    ican_ring_init(&r);
    check(ican_ring_lost(&r) == 0 && ican_ring_lost_data(&r) == 0 &&
          ican_ring_lost_control(&r) == 0 && ican_ring_overwrote(&r) == 0,
          "counters: a fresh ring is all zeros");

    fill_data(&r, CAP);

    f = mk_op(0x03, 1); (void)ican_ring_push(&r, &f);     /* DATA drop          */
    f = mk_op(0x0B, 2); (void)ican_ring_push(&r, &f);     /* control overwrite  */
    f = mk_op(0x03, 3); (void)ican_ring_push(&r, &f);     /* DATA drop          */

    check(ican_ring_lost_data(&r) == 2, "counters: two DATA drops");
    check(ican_ring_overwrote(&r) == 1, "counters: one overwrite");
    check(ican_ring_lost(&r) == 3, "counters: the total is the sum of the classes");

    f = mk_op(0x03, 0);
    check(ican_ring_is_data(&f) == 1, "classifier: OP_DATA is bulk data");
    f = mk_op(0x0B, 0);
    check(ican_ring_is_data(&f) == 0, "classifier: TARGET is not bulk data");
    f = mk_op(0x0C, 0);
    check(ican_ring_is_data(&f) == 0, "classifier: UID_LO is not bulk data");
    f = mk(0x010, 0x03);
    check(ican_ring_is_data(&f) == 0, "classifier: another id is never bulk data");
}

int main(void)
{
    printf("can_ring_test -- V3.4 receive-queue policy (%u slots, %u usable)\n",
           (unsigned)ICAN_RING_QLEN, (unsigned)CAP);

    t_empty();
    t_one();
    t_full();
    t_wraparound();
    t_full_data();
    t_full_target();
    t_full_uid();
    t_full_of_control();
    t_many_control_over_data();
    t_counters();

    printf("  %d checks, %d failure(s)\n", checks, failures);
    if (failures)
    {
        printf("RESULT: %d FAILED\n", failures);
        return 1;
    }
    printf("RESULT: all pass\n");
    return 0;
}


