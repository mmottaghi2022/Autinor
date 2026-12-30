//
//  ican_ring.c -- see ican_ring.h. Pure C, no hardware, so the overflow policy is unit-testable.
//
#include "ican_ring.h"

static void bump(uint16_t *c)
{
    if (*c != 0xFFFFu)
        (*c)++;
}

/* 1 when the frame carries bulk upload bytes. Every other 0x2A0 opcode is session control (see the header). */
uint8_t ican_ring_is_data(const CanFrame *f)
{
    return (uint8_t)(f->id == ICAN_RING_ID_UP && f->dlc >= 1u && f->data[0] == ICAN_RING_OP_DATA);
}

static uint8_t is_control(const CanFrame *f)
{
    return (uint8_t)(f->id == ICAN_RING_ID_UP && f->dlc >= 1u && f->data[0] != ICAN_RING_OP_DATA);
}

void ican_ring_init(IcanRing *r)
{
    r->head        = 0;
    r->tail        = 0;
    r->lostData    = 0;
    r->lostControl = 0;
    r->overwrote   = 0;
}

uint8_t ican_ring_push(IcanRing *r, const CanFrame *f)
{
    uint8_t next   = (uint8_t)((r->head + 1u) % ICAN_RING_QLEN);
    uint8_t newest;

    if (next != r->tail)
    {
        r->f[r->head] = *f;                  /* copy the frame, THEN publish it via head */
        r->head = next;
        return ICAN_RING_OK;
    }

    /* The queue is full. */
    newest = (uint8_t)((r->head + ICAN_RING_QLEN - 1u) % ICAN_RING_QLEN);

    /* 1. Bulk DATA: keep the byte stream contiguous, drop the arriving frame (V2.53 policy, unchanged). */
    if (ican_ring_is_data(f))
    {
        bump(&r->lostData);
        return ICAN_RING_DROPPED;
    }

    /* 2. Session control: never dropped as if it were DATA, and never allowed to overwrite a control frame
          the consumer has not read. It may displace bulk DATA - that loss is recoverable by go-back-N. */
    if (is_control(f) && !ican_ring_is_data(&r->f[newest]))
    {
        bump(&r->lostControl);
        return ICAN_RING_DROPPED;
    }

    /* 3. Everything else, plus a control frame displacing DATA: replace the NEWEST queued frame. head and
          tail stay where they are, so the consumer's view (tail .. head-1) is untouched except for its last
          element, which becomes the frame that just arrived. */
    r->f[newest] = *f;
    bump(&r->overwrote);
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
    uint32_t total = (uint32_t)r->lostData + (uint32_t)r->lostControl + (uint32_t)r->overwrote;

    return (uint16_t)((total > 0xFFFFu) ? 0xFFFFu : total);
}

uint16_t ican_ring_lost_data(const IcanRing *r)     { return r->lostData; }
uint16_t ican_ring_lost_control(const IcanRing *r)  { return r->lostControl; }
uint16_t ican_ring_overwrote(const IcanRing *r)     { return r->overwrote; }

