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
