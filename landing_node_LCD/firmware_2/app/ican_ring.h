//
//  ican_ring.h -- the CAN receive queue, extracted from ican.c so its overflow policy can be tested on a
//  host (firmware_2/tests/can_ring_test.c). No CMSIS, no registers, no global state: one struct, four
//  functions, so the policy is provable instead of asserted.
//
//  ---------------------------------------------------------------------------------------------------
//  THE OVERFLOW POLICY (this is the part that was wrong)
//
//  The queue holds ICAN_RING_QLEN-1 frames (one slot is reserved so head == tail means "empty", which
//  keeps every index range check free of a +1 mask).
//
//  While there is room, a frame is appended and the head advances.
//
//  When the queue is FULL there are two cases, and they are deliberately different:
//
//    * an UPLOAD frame (0x2A0) is DROPPED. Replacing anything would punch a hole in the middle of the
//      byte stream the uploader is streaming, and the host can only discover that at END (CRC failure).
//      Dropped at the end of the window instead, so go-back-N resends from exactly that point - the
//      behaviour lcd-upload.js was built around (V2.53: with the old rule the node resent 80 of 120
//      frames and objects ended in NAK 5).
//
//    * any OTHER frame REPLACES THE NEWEST QUEUED FRAME - the one at (head-1). The oldest frames keep
//      their order and are never lost, the head and the tail do not move (so nothing the consumer is
//      about to read is disturbed), and the frame that just arrived - a doctor request, a call release,
//      a 0x02C lamp echo - is the one that survives.
//
//  V2.44/V3.3 wrote the new frame to s_q[head] instead. That is the EMPTY slot: no queued frame was
//  replaced, and because the head did not advance the frame was never visible to the consumer either.
//  The frame was simply lost, with the comment above it claiming the opposite. This module is that
//  policy written the way the comment always described it, and tested.
//
//  THREADING: single producer, single consumer. The producer (the CAN RX0 interrupt) writes f[head]
//  and then head. The consumer (ICAN_Pop in the main loop) reads tail, then f[tail], then tail. Only one
//  writer per index, so no lock is needed for that pair - see the ownership note in ican.c for the one
//  place that needs a critical section (two potential FIFO0 producers).
// ---------------------------------------------------------------------------------------------------
#ifndef ICAN_RING_H
#define ICAN_RING_H

#include <stdint.h>

#define ICAN_RING_QLEN 32u          /* 31 usable slots, 32 x 12 B = 384 B of RAM */

typedef struct {
    uint16_t id;
    uint8_t  dlc;
    uint8_t  data[8];
} CanFrame;

/* ican_ring_push() outcomes */
#define ICAN_RING_OK        0u      /* stored; the queue grew                              */
#define ICAN_RING_OVERWROTE 1u      /* full: the newest queued frame was replaced          */
#define ICAN_RING_DROPPED   2u      /* full: the arriving frame was discarded (upload data) */

typedef struct {
    CanFrame f[ICAN_RING_QLEN];
    uint8_t  head;                   /* next free slot (producer writes)                    */
    uint8_t  tail;                   /* oldest queued frame (consumer writes)               */
    uint16_t lost;                   /* frames lost to a full queue, saturating at 0xFFFF    */
} IcanRing;

void     ican_ring_init(IcanRing *r);
uint8_t  ican_ring_push(IcanRing *r, const CanFrame *f);
uint8_t  ican_ring_pop(IcanRing *r, CanFrame *f);      /* 1 = one frame copied out            */
uint8_t  ican_ring_count(const IcanRing *r);          /* 0 .. ICAN_RING_QLEN-1               */
uint16_t ican_ring_lost(const IcanRing *r);

#endif
