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
//  When the queue is FULL the arriving frame is classified, because the three cases are not equal:
//
//    * BULK DATA (0x2A0 with OP_DATA 0x03) is DROPPED. Replacing anything would punch a hole in the middle
//      of the byte stream the uploader is sending, and the host can only discover that at END (CRC
//      failure). Dropped at the end of the window instead, so go-back-N resends from exactly that point -
//      the behaviour lcd-upload.js was built around (V2.53: with the old rule the node resent 80 of 120
//      frames and objects ended in NAK 5). THIS IS THE V2.53 POLICY, UNCHANGED.
//
//    * a SESSION-CONTROL frame (0x2A0 with any other opcode: TARGET 0x0B, UID_LO 0x0C, UID_HI 0x0D,
//      BEGIN 0x02, BEGIN2 0x08, END, APPLY, ABORT, READ, ARM, PING) NEVER takes that rule. It replaces
//      the NEWEST QUEUED FRAME - the one at (head-1) - so the oldest frames keep their order, head and
//      tail do not move, and the session frame survives. The cost is at most one queued DATA frame,
//      which is precisely the loss the upload recovers from; a lost control frame is unrecoverable
//      because the host has no sequence number to notice it. (V3.4: in V3.3 every 0x2A0 frame took the
//      DATA branch, so a TARGET or a UID half could be discarded silently.)
//
//    * any OTHER frame (0x010 floor, 0x7E0 doctor, 0x2A1 answer, a call release, a 0x02C lamp echo)
//      REPLACES THE NEWEST QUEUED FRAME, exactly as before. These frames are periodic or stateless, so
//      a newer one is always at least as good as the one it displaces.
//
//  THE ONE CASE THAT CANNOT BE PRESERVED, stated instead of hidden: if the queue is full AND the newest
//  queued frame is itself a session-control frame, the arriving session frame is discarded and counted in
//  lostControl. Nothing can be dropped safely there - the alternative is overwriting a control frame the
//  consumer has not read, which V3.4 must not do. Note that this covers a BURST: the first control frame
//  takes the newest DATA slot, and any control frame arriving behind it (before the consumer drains) is
//  dropped and counted. The counter is the contract: a non-zero lostControl means the loop was stalled long
//  enough to fill 31 slots with control frames, which is a fault in its own right and is visible in DIAG.
//  A conforming host is unaffected: it waits for the TARGET answer before sending UID_LO/UID_HI.
//
//  History: V2.44/V3.3 wrote an overflowing frame to s_q[head] - the EMPTY slot - so nothing was replaced
//  and the frame never became visible to the consumer either. The V3.3 ring fixed that write. V3.4 fixes
//  the classification that write is reached from.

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
#define ICAN_RING_OVERWROTE 1u      /* full: a queued frame was replaced                   */
#define ICAN_RING_DROPPED   2u      /* full: the arriving frame was discarded              */

/* V3.4: the two fragments of the protocol the classification needs. They are duplicated from proto.h
   (ID_UP 0x2A0, OP_DATA 0x03) ON PURPOSE: this module must stay free of app headers so it can be
   compiled and run on a host - that is the whole reason it exists. proto.h:12 and proto.h:18 are the
   authority; if either changes, this line changes with it. */
#define ICAN_RING_ID_UP   0x2A0u
#define ICAN_RING_OP_DATA 0x03u

typedef struct {
    CanFrame f[ICAN_RING_QLEN];
    uint8_t  head;                   /* next free slot (producer writes)                    */
    uint8_t  tail;                   /* oldest queued frame (consumer writes)               */
    /* V3.4: losses are classified, because they are not equal. All three saturate at 0xFFFF. */
    uint16_t lostData;               /* arriving bulk DATA discarded (V2.53 policy, kept)   */
    uint16_t lostControl;            /* arriving CONTROL frame discarded: queue full of
                                      * control frames - the documented failure case        */
    uint16_t overwrote;              /* a control/other frame replaced a queued frame       */
} IcanRing;

void     ican_ring_init(IcanRing *r);
uint8_t  ican_ring_push(IcanRing *r, const CanFrame *f);
uint8_t  ican_ring_pop(IcanRing *r, CanFrame *f);      /* 1 = one frame copied out            */
uint8_t  ican_ring_count(const IcanRing *r);          /* 0 .. ICAN_RING_QLEN-1               */
uint16_t ican_ring_lost(const IcanRing *r);           /* total, all three classes            */
uint16_t ican_ring_lost_data(const IcanRing *r);
uint16_t ican_ring_lost_control(const IcanRing *r);
uint16_t ican_ring_overwrote(const IcanRing *r);
/* 1 when f carries bulk upload bytes (0x2A0 + OP_DATA); 0 otherwise, including every session frame. */
uint8_t  ican_ring_is_data(const CanFrame *f);


#endif
