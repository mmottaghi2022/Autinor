//
//  ican_ring.c -- see ican_ring.h. Pure C, no hardware, so the overflow policy is unit-testable.
//
#include "ican_ring.h"

void ican_ring_init(IcanRing *r)
{
    r->head = 0;
    r->tail = 0;
    r->lost = 0;
}

uint8_t ican_ring_push(IcanRing *r, const CanFrame *f)
{
    uint8_t next = (uint8_t)((r->head + 1u) % ICAN_RING_QLEN);

    if (next != r->tail)
    {
        r->f[r->head] = *f;                  /* copy the frame, THEN publish it via head */
        r->head = next;
        return ICAN_RING_OK;
    }

    /* The queue is full. */
    if (f->id == 0x2A0u)
    {
        /* Upload DATA: keep the byte stream contiguous, drop the arriving frame (see the header). */
        if (r->lost != 0xFFFFu)
            r->lost++;
        return ICAN_RING_DROPPED;
    }

    /* Everything else: replace the NEWEST queued frame. head and tail stay where they are, so the
       consumer's view (tail .. head-1) is untouched except for its last element, which becomes the
       frame that just arrived. */
    r->f[(uint8_t)((r->head + ICAN_RING_QLEN - 1u) % ICAN_RING_QLEN)] = *f;
    if (r->lost != 0xFFFFu)
        r->lost++;
    return ICAN_RING_OVERWROTE;
}

uint8_t ican_ring_pop(IcanRing *r, CanFrame *f)
{
    if (r->tail == r->head)
        return 0;                            /* empty */

    *f = r->f[r->tail];
    r->tail = (uint8_t)((r->tail + 1u) % ICAN_RING_QLEN);
    return 1;
}

uint8_t ican_ring_count(const IcanRing *r)
{
    return (uint8_t)((r->head + ICAN_RING_QLEN - r->tail) % ICAN_RING_QLEN);
}

uint16_t ican_ring_lost(const IcanRing *r)
{
    return r->lost;
}
