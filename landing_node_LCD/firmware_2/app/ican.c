//
//  ican.c -- see ican.h. Register level, mirroring the vendor's ican.c bit for bit:
//  100 kbit/s = APB1 36 MHz / 36 prescaler / (1 + 7 + 2 tq), CAN1 remapped to PB8/PB9.
//
#include "ican.h"
#include "config.h"
#include "usb.h"
#include "uart.h"

#define QLEN    32                      /* V2.39: was 8. A 500 kbit/s bus delivers a frame every 250 us and the
                                           store blocks 4-10 ms on every 2 KB page write, so seven slots (8 - 1)
                                           were overflowed by any burst - a dropped frame is a sequence gap and
                                           the whole object is retried. 32 slots cost 288 B of RAM. */

/* --- v2.4 autobaud + bench hook (implemented at the end of this file) --------- */
uint16_t ICAN_AutoBaud(void);
void     ICAN_SetRate(uint16_t kbps);
uint16_t ICAN_Rate(void);
uint8_t  ICAN_IsAutoBaud(void);
uint8_t  ICAN_IsAliveFrame(uint16_t id, uint8_t dlc, const uint8_t d[8]);

typedef struct {
    uint16_t id;
    uint8_t  dlc;
    uint8_t  data[8];
} CanFrame;

static CanFrame s_q[QLEN];
static volatile uint8_t s_qHead, s_qTail;

/* V2.46: the CAN cell only enters or leaves initialisation mode once it has seen 11 recessive bits on RX.
   With the pair unplugged, the transceiver unpowered, RX shorted dominant or the wrong pins, INAK never
   changes - and every `while (... INAK ...)` below used to spin for ever. That is exactly the "boot does
   not finish: no heartbeat, console stops, and the node cannot take a pack" seen on a board converted from
   vendor firmware whose CAN side was not wired: stages 1..5 printed, DISK_Init printed "disk: ok", then
   silence inside ICAN_Init() - so the node never reached its protocol loop and no pack could be loaded.
   Bounded waits turn that into a console verdict and let the boot continue: a node with a dead CAN is still
   reachable over the PROGRAM lead, which is the only way to load the very pack that gets it going. */
#ifndef ICAN_INAK_MS
#define ICAN_INAK_MS    20
#endif
#ifndef ICAN_NOINAK_MS
#define ICAN_NOINAK_MS  200
#endif

static uint8_t ican_wait_inak(uint16_t ms)
{
    uint32_t t0 = msTimer;
    while (!(CAN1->MSR & CAN_MSR_INAK))
    {
        if ((uint16_t)(msTimer - t0) > ms)
            return 0;
    }
    return 1;
}

static uint8_t ican_wait_noinak(uint16_t ms)
{
    uint32_t t0 = msTimer;
    while (CAN1->MSR & CAN_MSR_INAK)
    {
        if ((uint16_t)(msTimer - t0) > ms)
            return 0;
    }
    return 1;
}

void ICAN_Init(void)
{
    /* PB8 = CAN_RX (input pull-up), PB9 = CAN_TX (AF push-pull 50 MHz), CAN1 remapped */
    RCC->APB2ENR |= RCC_APB2ENR_AFIOEN | RCC_APB2ENR_IOPBEN;
    RCC->APB1ENR |= RCC_APB1ENR_CAN1EN;

    GPIOB->CRH = (GPIOB->CRH & ~((0xFUL << 0) | (0xFUL << 4)))
               |  (0x8UL << 0)               /* PB8  input pull-up */
               |  (0xBUL << 4);              /* PB9  AF push-pull  */

    /* V2.6: 0x8 only says "input with pull-up/pull-down"; WHICH of the two is decided by ODR8, and it
       was never set, so PB8 actually came up as a ~40 k pull-DOWN while the comment above claimed a
       pull-up. A powered transceiver drives RXD either way, so it made no difference on a live bus -
       but with U7 unpowered, or the pair unplugged, the pin sat low and looked like a permanent
       dominant to the cell. One write, and the comment is true. */
    GPIOB->BSRR = (1UL << 8);
    AFIO->MAPR = (AFIO->MAPR & ~0x00006000UL) | 0x00004000UL;

    CAN1->MCR |= CAN_MCR_INRQ;
    (void)ican_wait_inak(ICAN_INAK_MS);

    /* STAY IN INIT MODE here: BTR and the filter registers are only writable while
       INRQ = 1. v2.4 (and the old code) cleared INRQ at this point, so the BTR write
       below was silently ignored and the cell ran at its reset default timing
       (prescaler 1 -> ~12 Mbit/s) - it heard edges and decoded no frame at all.
       NART is left OFF (auto retransmit), exactly like the vendor firmware. */
    CAN1->MCR = CAN_MCR_INRQ | CAN_MCR_ABOM;
    CAN1->BTR = (0UL << 24)                  /* SJW   = 1 tq */
              | (1UL << 20)                  /* TS2   = 2 tq */
              | (6UL << 16)                  /* TS1   = 7 tq */
              | (CAN_BAUD_PRESCALER - 1);    /* 36   -> 1 MHz tq -> 100 kbit/s */

    /* filter 0: mask 0 = accept everything, exactly like the vendor node */
    CAN1->FMR  |= CAN_FMR_FINIT;
    CAN1->FA1R &= ~1UL;
    CAN1->FS1R &= ~1UL;                      /* 32-bit scale */
    CAN1->FM1R &= ~1UL;                      /* mask mode    */
    CAN1->sFilterRegister[0].FR1 = 0;
    CAN1->sFilterRegister[0].FR2 = 0;
    CAN1->FA1R |= 1UL;
    CAN1->FMR  &= ~CAN_FMR_FINIT;

    CAN1->IER |= CAN_IER_FMPIE0;
    NVIC_EnableIRQ(USB_LP_CAN1_RX0_IRQn);
    NVIC_SetPriority(USB_LP_CAN1_RX0_IRQn, 1);

    CAN1->MCR &= ~CAN_MCR_INRQ;
    if (!ican_wait_noinak(ICAN_NOINAK_MS))
    {
        /* The cell could not leave initialisation: it never saw 11 recessive bits, i.e. RX is held
           dominant. The boot continues on purpose - the display, the pack channel on the PROGRAM lead and
           everything else still work, and a node that stops here could never be given the pack that makes
           it useful (this is exactly the board converted from vendor firmware whose CAN side was not
           wired: stages 1..5 ok, "disk: ok", then silence for ever). */
        UART_Debug("can: still in init mode after ");
        UART_DebugNum(ICAN_NOINAK_MS);
        UART_Debug(" ms - RX stuck dominant (pair shorted, transceiver unpowered or absent)\r\n");
    }

    /* v2.6: NO autobaud here. The vendor firmware runs a fixed 100 kbit/s and that
       is proven on this board; an autobaud probe inside init is one moving part too
       many while the receive path is still being brought up. ICAN_SetRate(250) can
       be called later from the menu if a site really runs another rate. */
    /* ICAN_AutoBaud(); */

#if defined(CAN_RATE_KBPS) && (CAN_RATE_KBPS != 100)
    /* V2.39: a DEDICATED bus - the dongle and the node(s) only, the iCan controller physically off the pair -
       has no reason to stay at the vendor's 100 kbit/s. Build with -Define CAN_RATE_KBPS=500 (or 250) and set
       the dongle to the same rate (SLCAN S6 / S5; tools\lcd-upload.js --kbps=500). A node in a live lift must
       NOT get this build: the rate is shared with the controller. The way back is the PROGRAM lead - the ROM
       loader and this UART are independent of CAN - so a wrong rate can never strand the board. */
    ICAN_SetRate(CAN_RATE_KBPS);
    UART_Debug("can: pinned to ");
    UART_DebugNum(CAN_RATE_KBPS);
    UART_Debug(" kbit/s (dedicated-bus build)\r\n");
#endif
}

void USB_LP_CAN1_RX0_IRQHandler(void)
{
    /* V2.1: on this part CAN1 RX0 and the USB low-priority events are THE SAME VECTOR (20). USB
       goes first because it is time-critical for the host, and USB_IrqHandler() returns at once when
       the USB peripheral is not running (no crystal) or has nothing pending - so the CAN path below
       behaves exactly as it did in V2.0. */
    USB_IrqHandler();

    while (CAN1->RF0R & CAN_RF0R_FMP0)
    {
        CanFrame f;
        uint32_t rir  = CAN1->sFIFOMailBox[0].RIR;
        uint32_t rdtr = CAN1->sFIFOMailBox[0].RDTR;
        uint32_t rdlr = CAN1->sFIFOMailBox[0].RDLR;
        uint32_t rdhr = CAN1->sFIFOMailBox[0].RDHR;

        f.id  = (uint16_t)(rir >> 21);
        f.dlc = (uint8_t)(rdtr & 0x0F);
        if (f.dlc > 8)
            f.dlc = 8;
        f.data[0] = (uint8_t)(rdlr >> 0);
        f.data[1] = (uint8_t)(rdlr >> 8);
        f.data[2] = (uint8_t)(rdlr >> 16);
        f.data[3] = (uint8_t)(rdlr >> 24);
        f.data[4] = (uint8_t)(rdhr >> 0);
        f.data[5] = (uint8_t)(rdhr >> 8);
        f.data[6] = (uint8_t)(rdhr >> 16);
        f.data[7] = (uint8_t)(rdhr >> 24);

        {
            uint8_t next = (uint8_t)((s_qHead + 1) % QLEN);
            if (next != s_qTail)
            {
                s_q[s_qHead] = f;
                s_qHead = next;
            }
            else
            {
                /* V2.44: the queue is full.
                   The old rule dropped the frame that had just arrived ("the display comes first"). That is
                   what made the CAN doctor answer once in ten seconds: while a 24-bit background paints the
                   main loop does not drain, ~50 controller frames/s fill the 32 slots, and every 0x7E0
                   request was one of the discarded frames - it answered only when a gap happened to appear.
                   Overwriting the NEWEST slot instead keeps the oldest queued frames in order (so nothing the
                   display still needs is lost), touches neither head nor tail (only this ISR writes the head,
                   so there is no race with ICAN_Pop), and guarantees that the frame that just arrived - a
                   doctor request, a call release, a 0x02C lamp echo - is the one that survives.

                   V2.53: ... but NOT for the upload stream. Replacing a queued 0x2A0 DATA frame punches a hole
                   in the middle of the byte sequence, and the uploader can only discover that at END (CRC 5):
                   "the object never commits", however carefully the host paces. So a DATA frame that arrives
                   when the queue is full is DROPPED instead: the hole is then always at the tail of the
                   window, and go-back-N (lcd-upload.js) resends from exactly there. Measured: with the old
                   rule the node resent 80 of 120 frames and objects ended in NAK 5. */
                if (f.id != 0x2A0)                   /* upload DATA keeps the stream contiguous */
                    s_q[s_qHead] = f;
            }
        }
        CAN1->RF0R |= CAN_RF0R_RFOM0;
    }
}

uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc)
{
    uint8_t i;

    if (s_qHead == s_qTail)
        return 0;
    *id  = s_q[s_qTail].id;
    *dlc = s_q[s_qTail].dlc;
    for (i = 0; i < 8; i++)
        data[i] = s_q[s_qTail].data[i];
    s_qTail = (uint8_t)((s_qTail + 1) % QLEN);
    return 1;
}

void ICAN_Send(uint16_t id, const uint8_t data[8])
{
    uint32_t t = 100000UL;

    while (!(CAN1->TSR & CAN_TSR_TME0) && t--)
        ;
    if (!(CAN1->TSR & CAN_TSR_TME0))
        return;                              /* no free mailbox: drop rather than block a paint */

    CAN1->sTxMailBox[0].TIR  = ((uint32_t)id << 21);
    CAN1->sTxMailBox[0].TDTR = 8;
    CAN1->sTxMailBox[0].TDLR = (uint32_t)data[0] | ((uint32_t)data[1] << 8) |
                               ((uint32_t)data[2] << 16) | ((uint32_t)data[3] << 24);
    CAN1->sTxMailBox[0].TDHR = (uint32_t)data[4] | ((uint32_t)data[5] << 8) |
                               ((uint32_t)data[6] << 16) | ((uint32_t)data[7] << 24);
    CAN1->sTxMailBox[0].TIR |= CAN_TI0R_TXRQ;
}

void ICAN_SendButton(uint8_t mask)
{
    if (!floor_base)
        return;                              /* address 0 means "not configured" */

    /* V2.41: 0x040 + floor, not the bare floor. docs\lcd-node-protocol.md row "0x040 + n | node ->
       controller | landing call button" is the contract the iCan controller answers; sending StdId = floor
       put our call on an id nobody listens to, so no call was ever registered and no echo (0x02C/0x02D) came
       back - the button never lit and the car never came. That is the whole "the BTN jack does not work"
       report: the frame left the node, but on the wrong identifier. */
    CAN1->sTxMailBox[0].TIR  = ((uint32_t)(0x40U + (floor_base & 0x3FU)) << 21);
    CAN1->sTxMailBox[0].TDTR = 1;                       /* DLC 1: data[0] = 1 up, 2 down, 3 both */
    CAN1->sTxMailBox[0].TDLR = mask;
    CAN1->sTxMailBox[0].TDHR = 0;
    CAN1->sTxMailBox[0].TIR |= CAN_TI0R_TXRQ;
}

/* A REAL transmission on the live pair (no SILM, no LBKM). This is the discriminator the console cannot
   otherwise make:
     * another node on the segment ACKs -> TXOK0 sets, TEC stays 0  => the pair IS there and alive, so a deaf
       receiver means the RX path (transceiver RXD / PB8), not the wire;
     * nobody there -> the mailbox reports an error and TEC climbs by 8 => the controller is not on this
       segment (unplugged, unpowered, or no termination).
   Returns 1 when the frame was acknowledged, 0 otherwise; *tecBefore/*tecAfter expose the counter. */
uint8_t ICAN_TestAck(uint8_t *tecBefore, uint8_t *tecAfter, uint32_t *tsrOut)
{
    uint32_t t0;

    if (tecBefore)
        *tecBefore = (uint8_t)((CAN1->ESR >> 16) & 0xFF);

    /* normal mode: the loopback test above leaves the cell in normal mode, but be explicit */
    CAN1->MCR &= ~CAN_MCR_INRQ;
    (void)ican_wait_noinak(ICAN_NOINAK_MS);

    /* make sure mailbox 0 is free before loading it */
    if (CAN1->TSR & 0x00000001UL)          /* RQCP0 still set from an earlier request */
        CAN1->TSR = 0x00000001UL;          /* write 1 to clear */

    CAN1->sTxMailBox[0].TIR  = (0x2A1UL << 21);     /* std id 0x2A1, data frame */
    CAN1->sTxMailBox[0].TDTR = 8;
    CAN1->sTxMailBox[0].TDLR = 0x00000001UL;
    CAN1->sTxMailBox[0].TDHR = 0;
    CAN1->sTxMailBox[0].TIR |= CAN_TI0R_TXRQ;

    t0 = msTimer;
    while ((uint32_t)(msTimer - t0) < 20U)
    {
        uint32_t tsr = CAN1->TSR;

        if (tsr & 0x00000001UL)            /* RQCP0: the request completed (ok or error) */
        {
            if (tecAfter)
                *tecAfter = (uint8_t)((CAN1->ESR >> 16) & 0xFF);
            if (tsrOut)
                *tsrOut = tsr;
            return (uint8_t)((tsr & 0x00000002UL) ? 1 : 0);   /* TXOK0 = acknowledged */
        }
    }
    if (tecAfter)
        *tecAfter = (uint8_t)((CAN1->ESR >> 16) & 0xFF);
    if (tsrOut)
        *tsrOut = CAN1->TSR;
    return 0;
}

/* Change the bit rate at run time: tq = APB1 / prescaler, 10 tq per bit (1 + 7 + 2), so
   prescaler 36 = 100 kbit/s, 29 = 125k, 18 = 200k, 14 = 250k, 7 = 500k.
   Used by the console 'B' sweep: the node hears edges but decodes nothing, so the first thing to rule out
   is that the BUS is not running at the 100 kbit/s the vendor's ican.c (and ours) programs. */
void ICAN_SetBitrate(uint8_t prescaler)
{
    if (!prescaler)
        prescaler = 1;
    CAN1->MCR |= CAN_MCR_INRQ;
    (void)ican_wait_inak(ICAN_INAK_MS);
    CAN1->BTR = (0UL << 24)                  /* SJW = 1 tq */
              | (1UL << 20)                  /* TS2 = 2 tq */
              | (6UL << 16)                  /* TS1 = 7 tq */
              | ((uint32_t)prescaler - 1UL);
    CAN1->MCR &= ~CAN_MCR_INRQ;
    (void)ican_wait_noinak(ICAN_NOINAK_MS);
}

// ---------------------------------------------------------------- diagnostics ---
void ICAN_Counters(uint8_t *rec, uint8_t *tec, uint8_t *lec, uint8_t *state)
{
    uint32_t esr = CAN1->ESR;
    uint32_t msr = CAN1->MSR;

    /* ESR: bits 24..31 = REC, 16..23 = TEC, 6..4 = LEC (0 = none, 1 = stuff, 2 = form, 3 = ACK,
       4 = bit recessive, 5 = bit dominant, 6 = CRC, 7 = software), bit 2 = BOFF, bit 1 = EPV (error
       passive), bit 0 = EWGF (error warning).
       (This used to read MSR bits 2..3, which are ERRI/WKUI - that is why an earlier run printed a
       "BUS-OFF" that never existed.) */
    *rec   = (uint8_t)((esr >> 24) & 0xFF);
    *tec   = (uint8_t)((esr >> 16) & 0xFF);
    *lec   = (uint8_t)((esr >> 4) & 0x07);
    *state = (uint8_t)(esr & 0x07) | ((msr & CAN_MSR_ERRI) ? 0x10 : 0);
}

uint8_t ICAN_LoopbackTest(uint16_t id, const uint8_t data[8], uint16_t *rxId, uint8_t rxData[8])
{
    uint32_t btr = CAN1->BTR;
    uint8_t  i, got;
    uint16_t rid;
    uint8_t  rdata[8], rdlc;
    uint32_t t0;

    /* drain whatever was queued from the bus, so only our own frame can match */
    while (ICAN_Pop(&rid, rdata, &rdlc))
        ;

    /* internal loopback: SILM (bit 31) + LBKM (bit 30). Silent mode means the TX pin is not driven and the
       RX pin is ignored, so nothing reaches the transceiver and no ACK is needed. */
    CAN1->MCR |= CAN_MCR_INRQ;
    (void)ican_wait_inak(ICAN_INAK_MS);
    CAN1->BTR = btr | 0x80000000UL | 0x40000000UL;
    CAN1->MCR &= ~CAN_MCR_INRQ;
    (void)ican_wait_noinak(ICAN_NOINAK_MS);

    CAN1->sTxMailBox[0].TIR  = ((uint32_t)id << 21);
    CAN1->sTxMailBox[0].TDTR = 8;
    CAN1->sTxMailBox[0].TDLR = (uint32_t)data[0] | ((uint32_t)data[1] << 8) |
                               ((uint32_t)data[2] << 16) | ((uint32_t)data[3] << 24);
    CAN1->sTxMailBox[0].TDHR = (uint32_t)data[4] | ((uint32_t)data[5] << 8) |
                               ((uint32_t)data[6] << 16) | ((uint32_t)data[7] << 24);
    CAN1->sTxMailBox[0].TIR |= CAN_TI0R_TXRQ;

    /* wait up to 100 ms for the looped frame to land in the queue (it is one frame: ~0.16 ms on the wire) */
    got = 0;
    t0  = msTimer;
    while ((uint32_t)(msTimer - t0) < 100U)
    {
        if (ICAN_Pop(&rid, rdata, &rdlc))
        {
            if (rxId)
                *rxId = rid;
            if (rxData)
                for (i = 0; i < 8; i++)
                    rxData[i] = rdata[i];
            got = 1;
            break;
        }
    }

    /* back to normal mode, and drain anything the loopback left behind */
    CAN1->MCR |= CAN_MCR_INRQ;
    (void)ican_wait_inak(ICAN_INAK_MS);
    CAN1->BTR = btr;
    CAN1->MCR &= ~CAN_MCR_INRQ;
    (void)ican_wait_noinak(ICAN_NOINAK_MS);
    while (ICAN_Pop(&rid, rdata, &rdlc))
        ;

    return got;
}

/* ============================== v2.4 autobaud =================================
 * CAN1 is remapped to PB8 (RX) / PB9 (TX) and the vendor firmware programs a fixed
 * 100 kbit/s. A bus at another rate decodes nothing at all - the node "hears edges"
 * and never sees a frame. v2.4 probes the three rates that matter here and keeps the
 * one that actually delivers a frame.
 *
 *   100k : prescaler 36, TS1 7 (8 tq), TS2 1 (2 tq)  = 10 tq
 *   250k : prescaler 12, TS1 8 (9 tq), TS2 1 (2 tq)  = 12 tq
 *   500k : prescaler  6, TS1 8 (9 tq), TS2 1 (2 tq)  = 12 tq
 * ============================================================================= */

typedef struct { uint16_t prescaler; uint8_t ts1; uint8_t ts2; uint16_t kbps; } CanRate;

static const CanRate s_rates[] = {
    { 36, 7, 1, 100 },
    { 12, 8, 1, 250 },
    {  6, 8, 1, 500 },
};
#define NRATES ((uint8_t)(sizeof(s_rates) / sizeof(s_rates[0])))

static uint8_t s_rateIdx  = 0;
static uint8_t s_autobaud = 0;

static void ic24_set_btr(const CanRate *r)
{
    CAN1->BTR = ((uint32_t)r->ts2 << 20) | ((uint32_t)r->ts1 << 16)
              | ((uint32_t)r->prescaler - 1UL);
}

static void ic24_init_mode(void)
{
    CAN1->MCR |= CAN_MCR_INRQ;
    (void)ican_wait_inak(ICAN_INAK_MS);
}

static void ic24_normal_mode(void)
{
    CAN1->MCR &= ~CAN_MCR_INRQ;
    (void)ican_wait_noinak(ICAN_NOINAK_MS);
}

uint16_t ICAN_AutoBaud(void)
{
    uint8_t  i, bestIdx = 0, haveBest = 0;
    uint16_t rid;
    uint8_t  d[8], dlc, rec, tec, lec, st;
    uint32_t t0;

    for (i = 0; i < NRATES; i++)
    {
        ic24_init_mode();
        ic24_set_btr(&s_rates[i]);
        ic24_normal_mode();

        while (ICAN_Pop(&rid, d, &dlc))
            ;

        t0 = msTimer;
        while ((uint32_t)(msTimer - t0) < 400U)     /* 400 ms per rate: 0x010 comes ~0.6/s */
        {
            if (ICAN_Pop(&rid, d, &dlc))            /* a real frame -> this is the rate */
            {
                s_rateIdx  = i;
                s_autobaud = 1;
                UART_Debug("can: autobaud ");
                UART_DebugNum(s_rates[i].kbps);
                UART_Debug(" kbit/s\r\n");
                return s_rates[i].kbps;
            }
        }

        ICAN_Counters(&rec, &tec, &lec, &st);
        if (lec || rec || tec)                      /* right bus, wrong timing */
        {
            bestIdx  = i;
            haveBest = 1;
        }
    }

    s_rateIdx  = haveBest ? bestIdx : 0;
    s_autobaud = haveBest ? 1 : 0;

    ic24_init_mode();
    ic24_set_btr(&s_rates[s_rateIdx]);
    ic24_normal_mode();

    UART_Debug("can: autobaud fallback ");
    UART_DebugNum(s_rates[s_rateIdx].kbps);
    UART_Debug(" kbit/s\r\n");
    return s_rates[s_rateIdx].kbps;
}

/* 0 = autobaud, otherwise pin 100 / 250 / 500 (menu/config) */
void ICAN_SetRate(uint16_t kbps)
{
    uint8_t i;
    if (kbps == 0) { ICAN_AutoBaud(); return; }
    for (i = 0; i < NRATES; i++)
    {
        if (s_rates[i].kbps == kbps)
        {
            ic24_init_mode();
            ic24_set_btr(&s_rates[i]);
            ic24_normal_mode();
            s_rateIdx  = i;
            s_autobaud = 0;
            return;
        }
    }
}

uint16_t ICAN_Rate(void)       { return s_rates[s_rateIdx].kbps; }
uint8_t  ICAN_IsAutoBaud(void) { return s_autobaud; }

/* 0x7E0, 8 bytes, data[2] bit0 = bench "NODE ALIVE" request.
   V2.43: the answer travels on 0x7E0 as well and starts with d0 = 'N', so a request is "0x7E0 that is
   not an answer". Without that test a node would treat another node's answer as a request (d2 of an
   answer is the version major, and its bit0 can be set) and two nodes on one bench would echo forever. */
uint8_t ICAN_IsAliveFrame(uint16_t id, uint8_t dlc, const uint8_t d[8])
{
    return (uint8_t)(id == 0x7E0 && dlc >= 8 && d[0] != 0x4E && (d[2] & 0x01));
}
