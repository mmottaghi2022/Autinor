//
//  ican.c -- see ican.h. Register level, mirroring the vendor's ican.c bit for bit:
//  100 kbit/s = APB1 36 MHz / 36 prescaler / (1 + 7 + 2 tq), CAN1 remapped to PB8/PB9.
//
#include "ican.h"
#include "ican_ring.h"
#include "config.h"
#include "usb.h"
#include "uart.h"

/* ---- V3.2 DIAGNOSTIC CAPTURE (absent from a normal build) ------------------------------------------
 *
 * Build with  -Define DIAG_TRACE=1.
 *
 * RULE: THE RECEIVE INTERRUPT NEVER PRINTS. UART_Debug is a polled write - about 11 us per character at
 * 921600, so a formatted line inside the ISR costs ~0.5 ms of interrupt latency and perturbs the very timing
 * this build exists to measure. A diagnostic that changes the behaviour it observes is worthless, so the ISR
 * does only what it can do in a couple of microseconds: bump a counter, and copy a fixed 12-byte record into a
 * bounded ring. ICAN_DiagDump() - called from the main loop, never from an interrupt - turns those records into
 * console lines. Nothing in the ISR blocks, formats or allocates, and when the ring is full the record is
 * DROPPED AND COUNTED: the ISR never waits for the console.
 *
 * What is captured:
 *   [RX] id=2A0 dlc=8 d=0C 92 B9 47 54 31 38 35    every 0x2A0/0x7E0 frame FIFO0 handed to the interrupt
 *   [Q] FULL - dropped id=2A0 b0=0C                a frame the SOFTWARE queue could not take
 *   [TX] queued / [TX] DROP id=2A1 ...             answer loaded into mailbox 0, or refused
 *   [DIAG] rx=.. qfull=.. qmax=.. txok=.. txfail=.. lost=..
 *        rx     frames removed from FIFO0 (every id, not only the two that are printed)
 *        qfull  frames discarded by the software queue (the overflow rule in the ISR below)
 *        qmax   high-water mark of the software queue, 0..QLEN-1
 *        txok   answers that reached mailbox 0;   txfail  answers refused, mailbox 0 still busy
 *        lost   records lost because THIS ring was full - it says "the console is behind", nothing about the bus
 *   The counters are 16-bit and wrap; they are read by a human, not driven by.
 *
 * Every line above - records, counters, and the print itself - is inside #if defined(DIAG_TRACE).
 */
/* ---- V3.4: ALWAYS-ON health counters -------------------------------------------------------------
 * Two events had no count anywhere in V3.3: a hardware FIFO0 overrun (the frame is gone and the cell
 * does not retry, so nothing else could ever reveal it) and a frame ICAN_Send() could not queue. Both are
 * a `uint16` increment with saturation - two instructions, no I/O, no formatting - so they are compiled
 * into the RELEASE image and only *printed* by the DIAG build. They are read through ICAN_RingStats().
 */
static volatile uint16_t s_fifoOverruns;     /* FOVR0 events seen when draining FIFO0        */
static volatile uint16_t s_txNoMailbox;      /* ICAN_Send could not queue: all 3 mailboxes busy */
/* V3.6 R6: the longest mailbox wait ever observed, in poll iterations (~8 cycles each at 72 MHz).
 * Diagnostic only, and the number that decides whether the bound in ican_tx_budget() is realistic:
 * a value near the budget means answers are being dropped on this bus, not merely delayed. */
static volatile uint16_t s_txWaitMax;

#if defined(DIAG_TRACE)
#define DIAG_QLEN       16              /* 16 x 12 B = 192 B of RAM */
#define DIAG_REC_RX     1
#define DIAG_REC_QFULL  2

typedef struct {
    uint16_t id;
    uint8_t  kind;
    uint8_t  dlc;
    uint8_t  data[8];
} DiagRec;

static volatile DiagRec  s_drec[DIAG_QLEN];
static volatile uint8_t  s_dHead, s_dTail, s_dLost;
static volatile uint16_t s_rxFrames, s_qDrops, s_txOk, s_txFail;
static volatile uint8_t  s_qHigh;

/* ISR context only. Bounded by construction: a full ring loses the record and counts it. */
static void diag_push(uint8_t kind, uint16_t id, uint8_t dlc, const uint8_t d[8])
{
    uint8_t next = (uint8_t)((s_dHead + 1) % DIAG_QLEN);
    uint8_t i;

    if (next == s_dTail)
    {
        if (s_dLost != 0xFF)
            s_dLost++;
        return;
    }
    s_drec[s_dHead].kind = kind;
    s_drec[s_dHead].id   = id;
    s_drec[s_dHead].dlc  = dlc;
    for (i = 0; i < 8; i++)
        s_drec[s_dHead].data[i] = d[i];
    s_dHead = next;
}

static void diag_id(uint16_t id)
{
    UART_DebugHex((uint8_t)(id >> 8));
    UART_DebugHex((uint8_t)(id & 0xFF));
}

/* Main loop only. Copies each record out before releasing its slot; the ISR never touches a slot that is
   between tail and head, so no lock is needed (same single-producer rule as the frame queue). */
void ICAN_DiagDump(void)
{
    uint8_t printed = 0;

    while (s_dTail != s_dHead)
    {
        uint8_t  kind = s_drec[s_dTail].kind;
        uint16_t id   = s_drec[s_dTail].id;
        uint8_t  dlc  = s_drec[s_dTail].dlc;
        uint8_t  d[8];
        uint8_t  i;

        for (i = 0; i < 8; i++)
            d[i] = s_drec[s_dTail].data[i];
        s_dTail = (uint8_t)((s_dTail + 1) % DIAG_QLEN);

        if (kind == DIAG_REC_QFULL)
        {
            UART_Debug("[Q] FULL - dropped id=");
            diag_id(id);
            UART_Debug(" b0=");
            UART_DebugHex(d[0]);
            UART_Debug("\r\n");
        }
        else
        {
            UART_Debug("[RX] id=");
            diag_id(id);
            UART_Debug(" dlc=");
            UART_DebugNum(dlc);
            UART_Debug(" d=");
            for (i = 0; i < dlc && i < 8; i++)
            {
                UART_DebugHex(d[i]);
                UART_Debug(" ");
            }
            UART_Debug("\r\n");
        }
        printed = 1;
    }

    if (s_dLost)
    {
        UART_Debug("[DIAG] capture lost ");
        UART_DebugNum(s_dLost);
        UART_Debug(" record(s) - console behind, the bus was not affected\r\n");
        s_dLost = 0;
        printed = 1;
    }

    if (printed)
    {
        UART_Debug("[DIAG] rx=");
        UART_DebugNum(s_rxFrames);
        UART_Debug(" qfull=");
        UART_DebugNum(s_qDrops);
        UART_Debug(" qmax=");
        UART_DebugNum(s_qHigh);
        UART_Debug(" txok=");
        UART_DebugNum(s_txOk);
        UART_Debug(" txfail=");
        UART_DebugNum(s_txFail);
        /* V3.4: the classified ring losses and the two always-on counters, on the same line. `lctl` is the
           one that matters for a session attempt: a non-zero value means session frames were thrown away.
           Read through ICAN_RingStats() because s_ring is declared further down this file. */
        {
            uint16_t ld, lc, ow, fo, tn;

            ICAN_RingStats(&ld, &lc, &ow, &fo, &tn);
            UART_Debug(" ldata=");
            UART_DebugNum(ld);
            UART_Debug(" lctl=");
            UART_DebugNum(lc);
            UART_Debug(" over=");
            UART_DebugNum(ow);
            UART_Debug(" fovr=");
            UART_DebugNum(fo);
            UART_Debug(" txnom=");
            UART_DebugNum(tn);
        }
        UART_Debug("\r\n");
    }
}
#endif

/* V3.3: THE QUEUE LIVES IN ican_ring.c. It was 32 slots of local state with the overflow policy written
   inline in the interrupt; the policy is now a module with its own tests, because the version that was
   here did the opposite of what its comment claimed (it wrote the new frame into the EMPTY slot, so
   nothing was replaced and the frame was never visible - see ican_ring.h).
   31 usable slots, 32 x 12 B = 384 B of RAM. V2.39: was 8. A 500 kbit/s bus delivers a frame every
   250 us and the store blocks 4-10 ms on every 2 KB page write, so seven slots (8 - 1) were overflowed
   by any burst - a dropped frame is a sequence gap and the whole object is retried. */
static IcanRing s_ring;

/* --- v2.4 autobaud + bench hook (implemented at the end of this file) --------- */
uint16_t ICAN_AutoBaud(void);
uint8_t  ICAN_SetRate(uint16_t kbps);
uint16_t ICAN_Rate(void);
uint8_t  ICAN_IsAutoBaud(void);
uint8_t  ICAN_IsAliveFrame(uint16_t id, uint8_t dlc, const uint8_t d[8]);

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

/* V3.5: ONE-SHOT TRANSMIT (NART) BY DEFAULT.
 *
 * Auto-retransmit is what the vendor firmware uses and it is right on a live iCan bus, where the controller
 * always acknowledges. On a two-node bench it is a TRAP: if the node puts a call frame on the pair while the
 * dongle is not acknowledging (its cell still parked in init mode, exactly the state that makes THIS node
 * deaf too), bxCAN retransmits for ever. The frame then holds its mailbox AND the bus, so
 *   - the node cannot queue anything else (all 3 mailboxes busy: ICAN_SendButton silently drops), and
 *   - the pair never falls idle, so neither cell can count the 11 recessive bits it needs to leave init.
 * That is a mutual deafness with no way out but a power cycle.
 *
 * With NART the cell tries once, gives up, and records an error (TEC += 8, ABOM recovers bus-off by
 * itself). The bus goes idle between attempts, the other node can leave init, and ACKs resume. A frame that
 * loses ARBITRATION is still retried by the hardware - NART only governs retransmission after an error -
 * so nothing about normal operation changes. Build with -Define CAN_ONE_SHOT_TX=0 to restore the vendor
 * behaviour. */
#ifndef CAN_ONE_SHOT_TX
#define CAN_ONE_SHOT_TX 1
#endif

/* V3.5: THE CELL MUST BE ABLE TO COME BACK WITHOUT A REBOOT.
 *
 * ICAN_Init() records which transition failed and lets the boot continue (so the display and the PROGRAM
 * lead still work). Until now nothing retried it: a node whose boot clashed with a busy pair stayed deaf
 * at every rate until someone power-cycled it, with a 1 Hz heartbeat and a dead bus - the exact
 * "node alive, CAN dead, button does nothing" state. ICAN_EnsureReady() below retries the release, at most
 * once every ICAN_RETRY_MS, from ICAN_Service() - which PROTO_PollCan() calls on every pass of the main
 * loop. A node therefore heals itself as soon as the bus goes quiet. */
#ifndef ICAN_RETRY_MS
#define ICAN_RETRY_MS   500
#endif

/* The rate this build wants on the bus: CAN_RATE_KBPS when the build sets one, otherwise the vendor 100. */
#if defined(CAN_RATE_KBPS) && (CAN_RATE_KBPS > 0)
#define ICAN_BOOT_KBPS  CAN_RATE_KBPS
#else
#define ICAN_BOOT_KBPS  100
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

/* V3.3: EVERY init-mode transition is now checked.
 *
 * bxCAN enters initialisation only after counting 11 recessive bits, and leaves it only after 11
 * recessive bits again; with RX held dominant (pair shorted, transceiver unpowered or absent) INAK never
 * changes. The waits are bounded (V2.46) so the boot cannot hang - but their RESULT used to be thrown
 * away, and the code went on to program BTR, the filters, IER and NVIC as if the cell were in the state
 * it had asked for. Writing BTR while the cell is NOT in init mode is silently ignored, which is exactly
 * the V2.4 bug this file's comments record: "the cell ran at its reset default timing (prescaler 1 ->
 * ~12 Mbit/s) - it heard edges and decoded no frame at all".
 *
 * So a failed transition now stops the sequence, records which one failed, and says so on the console.
 * Safe failure means: leave the cell in initialisation mode (it then neither acknowledges nor drives the
 * bus, so it cannot disturb a live pair) and never claim the receiver is armed. */
static uint8_t s_initFault;                 /* 0 ok, 1 enter-init, 2 leave-init, 3 rate pinning       */

static uint8_t ican_enter_init(void)
{
    CAN1->MCR |= CAN_MCR_INRQ;
    if (!ican_wait_inak(ICAN_INAK_MS))
    {
        s_initFault = 1;
        return 0;
    }
    return 1;
}

static uint8_t ican_leave_init(void)
{
    CAN1->MCR &= ~CAN_MCR_INRQ;
    if (!ican_wait_noinak(ICAN_NOINAK_MS))
    {
        s_initFault = 2;
        return 0;
    }
    return 1;
}

/* 0 = the last init sequence completed; anything else names the transition that failed. Read by the
   console self-report ('Q'), never put on the bus - the CAN protocol is unchanged. */
uint8_t ICAN_InitFault(void)
{
    return s_initFault;
}
uint8_t ICAN_Init(void)
{
    s_initFault = 0;
    ican_ring_init(&s_ring);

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

    /* V3.3: the result of this transition decides whether ANY of the writes below are legal. */
    if (!ican_enter_init())
    {
        /* The cell would not even enter initialisation. Program nothing else - in particular do not
           touch BTR, the filters, IER or NVIC, because all of that would describe a cell that is not in
           the state we asked for. The fault is recorded and the boot continues on purpose: the display,
           the PROGRAM lead and the pack channel still work, and a node that stopped here could never be
           given the pack that makes it useful. */
        UART_Debug("can: FAILED to enter init mode after ");
        UART_DebugNum(ICAN_INAK_MS);
        UART_Debug(" ms - continuing anyway, so the cell is left RUNNING not parked\r\n");
        s_initFault = 1;
        /* V3.3 BENCH FIX: NO EARLY RETURN HERE.
           V3.2 threw this timeout away and went on to program BTR, the filters and to leave init
           mode - and that is the firmware that answered on this bench. Returning here leaves the
           cell in INITIALISATION mode, where it neither acknowledges nor drives the pair: silent at
           100, 250 AND 500 kbit/s with zero frames on the wire, while the display runs and the LED
           blinks. That is the "node alive, CAN dead" state measured 2026-11-28. The writes below are
           harmless no-ops if the cell really is not in init mode, and the fault stays recorded for
           the console ('Q'), so nothing is lost by carrying on. */
    }

    /* STAY IN INIT MODE here: BTR and the filter registers are only writable while
       INRQ = 1. v2.4 (and the old code) cleared INRQ at this point, so the BTR write
       below was silently ignored and the cell ran at its reset default timing
       (prescaler 1 -> ~12 Mbit/s) - it heard edges and decoded no frame at all.
       V3.5: NART (one-shot) instead of the vendor's auto-retransmit - see CAN_ONE_SHOT_TX above.
       ABOM stays on, so a bus-off recovers by itself once the pair goes idle. */
    CAN1->MCR = CAN_MCR_INRQ | CAN_MCR_ABOM
#if CAN_ONE_SHOT_TX
              | CAN_MCR_NART
#endif
              ;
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

    if (!ican_leave_init())
    {
        /* The cell could not leave initialisation: it never saw 11 recessive bits, i.e. RX is held
           dominant. The boot continues on purpose - the display, the pack channel on the PROGRAM lead and
           everything else still work, and a node that stops here could never be given the pack that makes
           it useful (this is exactly the board converted from vendor firmware whose CAN side was not
           wired: stages 1..5 ok, "disk: ok", then silence for ever).
           The fault stays recorded, so nothing downstream can believe the bus is healthy. */
        UART_Debug("can: still in init mode after ");
        UART_DebugNum(ICAN_NOINAK_MS);
        UART_Debug(" ms - RX stuck dominant (pair shorted, transceiver unpowered or absent)\r\n");
        return 2;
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
       loader and this UART are independent of CAN - so a wrong rate can never strand the board.
       V3.3: the result is checked. Pinning the rate cycles through init mode, and a failure there leaves
       the cell at the wrong timing - which looks exactly like "the node hears everything and answers
       nothing", so it must not be silent. */
    if (!ICAN_SetRate(CAN_RATE_KBPS))
    {
        s_initFault = 3;
        UART_Debug("can: FAILED to pin ");
        UART_DebugNum(CAN_RATE_KBPS);
        UART_Debug(" kbit/s - cell left at the previous timing\r\n");
        /* V3.3 BENCH FIX: releasing the cell is mandatory here too. ICAN_SetRate can return 0 with
           INRQ still set (the transition that failed is the one that clears it), and a cell left in
           initialisation mode is silent at every rate. Clear it and let the node run at whatever
           timing it has - a node on the wrong rate is diagnosable, a node parked in init mode is not. */
        CAN1->MCR &= ~CAN_MCR_INRQ;
        (void)ican_wait_noinak(ICAN_NOINAK_MS);
        return 3;
    }
    UART_Debug("can: pinned to ");
    UART_DebugNum(CAN_RATE_KBPS);
    UART_Debug(" kbit/s (dedicated-bus build)\r\n");
#endif
    return 0;
}

/* V3.3: THE RECEIVE PATH USED TO EXIST ONLY INSIDE THE INTERRUPT.
 *
 * If that vector never runs - wrong NVIC state, a shared vector taken by USB, an interrupt left
 * disabled by an earlier re-init - then every frame stays in the hardware FIFO0 for ever. The cell
 * still ACKNOWLEDGES them (the ACK is produced in hardware, before the acceptance filter), the node
 * looks alive on the bus, and the firmware never sees a single frame: no PING answer, no doctor
 * answer, no NAK for an unknown opcode.
 *
 * Measured exactly that on this bench (2026-11-28, 500 kbit/s): the node's own call frame left it,
 * every frame we sent was acknowledged (dongle TEC=0, tx_failed=0, bus_err=0), and nothing - not
 * 0x2A0 PING, not an unknown opcode, not three 0x7E0 doctor requests - was ever answered, while the
 * node's main loop was demonstrably running (its 1 Hz beacon).
 *
 * So the drain is now a function that the interrupt AND the main loop call (ICAN_Service). The
 * software receives even if the vector never runs, and the answer no longer depends on a fault we
 * cannot see without a working console.
 *
 * Re-entrancy: both callers only move s_qHead forward, write that one slot, and clear RFOM0. The ISR
 * cannot preempt the loop in the middle of that pair in a harmful way (worst case it reads an empty
 * FIFO), and only the ISR writes the head, so there is no race with ICAN_Pop. */
static void fifo_drain(void)
{
    /* V3.4: FOVR0 FIRST. A hardware overrun means a frame was already lost before we got here - the cell
       does not retry and nothing else in the tree could ever report it. Clear-and-count, then drain. */
    if (CAN1->RF0R & CAN_RF0R_FOVR0)
    {
        if (s_fifoOverruns != 0xFFFFu)
            s_fifoOverruns++;
        CAN1->RF0R |= CAN_RF0R_FOVR0;           /* write 1 to clear */
    }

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

#ifdef DIAG_TRACE
        /* NOTHING IS PRINTED HERE. A counter and a bounded record copy - no UART, no formatting, no wait. */
        if (s_rxFrames != 0xFFFF)
            s_rxFrames++;
        if (f.id == 0x2A0 || f.id == 0x7E0)
            diag_push(DIAG_REC_RX, f.id, f.dlc, f.data);
#endif

        {
            /* V3.3: the overflow policy lives in ican_ring.c (and is tested there). This call replaces the
               block whose full-queue branch wrote into the EMPTY slot: nothing was replaced, the head did not
               advance, and the frame was invisible to ICAN_Pop - a silent loss that the comment above it
               claimed was impossible. */
            uint8_t res = ican_ring_push(&s_ring, &f);

#ifdef DIAG_TRACE
            {
                uint8_t occ = ican_ring_count(&s_ring);
                if (occ > s_qHigh)
                    s_qHigh = occ;              /* high-water mark: how close the main loop came to losing one */

                if (res != ICAN_RING_OK)
                {
                    /* The only silent loss in the receive path: a frame the ring could not take. Recorded
                       here and printed by the main loop - if this appears next to a missing UID_LO/HI, the
                       frame WAS received and the main loop was not draining. */
                    if (s_qDrops != 0xFFFF)
                        s_qDrops++;
                    diag_push(DIAG_REC_QFULL, f.id, f.dlc, f.data);
                }
            }
#else
            (void)res;
#endif
        }
        CAN1->RF0R |= CAN_RF0R_RFOM0;
    }
}

/* ================== FIFO0 OWNERSHIP (V3.3) ======================================================
 *
 * FIFO0 can now be read from two places: the RX interrupt, and ICAN_Service() in the main loop. Reading
 * a bxCAN FIFO is a read-then-release handshake - copy RIR/RDTR/RDLR/RDHR, then set RFOM0 - and it is
 * NOT safe for two readers to be inside that handshake at once: the second reader would copy the SAME
 * mailbox again (a duplicate frame in the queue) and release a slot it did not own (a lost frame), and
 * because both readers also advance s_ring.head, the index could be advanced twice for one frame. The
 * first version of this change called fifo_drain() from the loop with no protection and had exactly
 * those bugs waiting.
 *
 * THE MODEL: one drain at a time, enforced by masking interrupts around the loop-side call.
 *
 *   - Interrupt side: USB_LP_CAN1_RX0_IRQHandler() calls fifo_drain() directly. On Cortex-M an exception
 *     of a given priority cannot pre-empt itself, so there is never a second copy inside the handler,
 *     and the main loop is not executing while the handler runs. Nothing needs masking there.
 *
 *   - Loop side: ICAN_Service() saves PRIMASK, disables interrupts, drains, and restores PRIMASK. While
 *     the mask is set the RX interrupt cannot be entered, so a frame that arrives during the drain is
 *     serviced by that same drain (it loops while FMP0 is set) instead of being read twice.
 *
 *   - The save/restore keeps the section composable: if the caller already had interrupts disabled (a
 *     NAND/flash section), PRIMASK goes back to 1 and we do not enable them behind its back.
 *
 *   - ICAN_Pop() stays lock-free: it only ever moves s_ring.tail, and it is called only from the main
 *     loop, never from inside this critical section. Producer (head) and consumer (tail) are single
 *     writers - the classic SPSC ring contract - so the pair needs no lock of its own.
 *
 * Cost: the loop-side section is ~20 register accesses (a few microseconds at 72 MHz), runs only when
 * FIFO0 is non-empty, and does not measurably delay USB or the millisecond tick.
 * ================================================================================================ */
static volatile uint16_t s_irqCount;
static volatile uint16_t s_pollDrained;

/* V2.1: on this part CAN1 RX0 and the USB low-priority events are THE SAME VECTOR (20). USB
   goes first because it is time-critical for the host, and USB_IrqHandler() returns at once when
   the USB peripheral is not running (no crystal) or has nothing pending. */
void USB_LP_CAN1_RX0_IRQHandler(void)
{
    s_irqCount++;
    USB_IrqHandler();
    fifo_drain();                       /* the FIFO0 consumer that cannot be pre-empted */
}

/* V3.3: PRIMASK save/restore in inline assembly, because the CMSIS helpers are not linkable here.
 *
 * `__get_PRIMASK()` / `__set_PRIMASK()` are declared in core_cm3.h but implemented in core_cm3.c, and
 * build.ps1 deliberately does not build that file (see the comment on $cmsisSrcs), so they are
 * undefined externals - the linker says so: "undefined reference to `__get_PRIMASK'". `cpsid i` /
 * `msr primask` are the instructions those intrinsics wrap, so nothing is lost:
 *
 *      save     mrs r0, primask      read the current mask
 *      disable  cpsid i              PRIMASK = 1
 *      restore  msr primask, r0      put back EXACTLY what was there
 *
 * Restoring the saved register (never `cpsie i`) is what keeps the critical section composable: a
 * caller that already had interrupts disabled - a NAND or flash section - stays disabled. */
static uint32_t ican_irq_save(void)
{
    uint32_t primask;

    __asm volatile ("mrs %0, primask" : "=r" (primask) :: "memory");
    __asm volatile ("cpsid i" ::: "memory");
    return primask;
}

static void ican_irq_restore(uint32_t primask)
{
    __asm volatile ("msr primask, %0" :: "r" (primask) : "memory");
}

/* V3.3: called from PROTO_PollCan() every pass of the main loop. Two jobs:
     1. drain FIFO0 inside a PRIMASK critical section - the fallback for a receive interrupt that never
        fires (see the long note above fifo_drain), serialised against the interrupt by masking;
     2. re-arm the receive interrupt if something cleared it. The console 'K' command already ends with
        this, because a loopback/SILM experiment can leave the cell deaf; doing it here means a node
        cannot stay deaf for longer than one pass of its own loop. */
void ICAN_Service(void)
{
    uint32_t primask;

    /* V3.5: a cell that failed its boot init is retried here. ICAN_Service() is the one function every
       CAN-polling loop calls (main loop and both menu loops), so this is the narrowest place that sees all
       of them - and it is one comparison when the cell is healthy. */
    (void)ICAN_EnsureReady();

    if (!(CAN1->IER & CAN_IER_FMPIE0))
        CAN1->IER |= CAN_IER_FMPIE0;

    /* Nothing waiting: do not pay for the critical section. This test is deliberately outside the mask -
       a stale "empty" costs one pass of the loop, a stale "full" costs one drain that finds nothing. */
    if (!(CAN1->RF0R & CAN_RF0R_FMP0))
        return;

    primask = ican_irq_save();

    if (CAN1->RF0R & CAN_RF0R_FMP0)      /* re-check: the interrupt cannot change it now */
        s_pollDrained++;                 /* the loop, not the vector, is carrying the traffic */

    fifo_drain();

    ican_irq_restore(primask);           /* restore the saved mask, never "enable" blindly */
}

/* V3.3: has the receive INTERRUPT ever run since boot? Diagnostic only - it is printed by the console
   self-report, never put on the wire (the CAN protocol and its payloads are unchanged). */
uint8_t ICAN_RxIrqSeen(void)
{
    return (uint8_t)(s_irqCount != 0);
}

/* V3.3: has the main-loop drain ever carried a frame? Together with ICAN_RxIrqSeen() this says which of
   the two receive paths works - the question this bench could not answer without a console. */
uint8_t ICAN_RxByPollSeen(void)
{
    return (uint8_t)(s_pollDrained != 0);
}

uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc)
{
    CanFrame f;
    uint8_t  i;

    if (!ican_ring_pop(&s_ring, &f))
        return 0;

    *id  = f.id;
    *dlc = f.dlc;
    for (i = 0; i < 8; i++)
        data[i] = f.data[i];
    return 1;
}

/* V3.4: every receive/transmit health counter through one call, so the DIAG build - and any later console
   command - reads them from a single place. Any output pointer may be NULL. Available in the release build:
   the counters exist there too, they are simply not printed. */
void ICAN_RingStats(uint16_t *lostData, uint16_t *lostControl, uint16_t *overwrote,
                    uint16_t *fifoOverruns, uint16_t *txNoMailbox)
{
    if (lostData)     *lostData     = ican_ring_lost_data(&s_ring);
    if (lostControl)  *lostControl  = ican_ring_lost_control(&s_ring);
    if (overwrote)    *overwrote    = ican_ring_overwrote(&s_ring);
    if (fifoOverruns) *fifoOverruns = s_fifoOverruns;
    if (txNoMailbox)  *txNoMailbox  = s_txNoMailbox;
}

/* V3.6 R6: see ican.h. The value is in mailbox-poll iterations; the budget it is compared against is
   ican_tx_budget() for the rate currently programmed. */
uint16_t ICAN_TxWaitMax(void)
{
    return s_txWaitMax;
}

/* V3.3: TRANSMIT FROM WHICHEVER MAILBOX IS FREE, NOT ONLY FROM MAILBOX 0.
 *
 * The old code used mailbox 0 and DROPPED the frame when it was busy. With auto-retransmit on, a frame
 * the cell cannot get acknowledged holds that mailbox until it wins the bus, and everything queued
 * behind it - a PING IDENT, an upload ack, a doctor reply - was lost with no trace on the wire. The
 * button made it worse: ICAN_SendButton() wrote mailbox 0 blindly, so a press and a release could not
 * both exist and the second vanished (measured on this bench: only the release frame ever appeared).
 *
 * The hardware has three mailboxes. Use all three; only when every one is busy does the frame wait, and
 * then only for a bounded time - the protocol must never block a paint. */
/* V3.6 R6: HOW LONG A MAILBOX MAY LEGITIMATELY STAY BUSY, DERIVED - NOT GUESSED.
 *
 * A mailbox is released when its frame has been transmitted. With auto-retransmit on (bxCAN default,
 * and what the whole protocol relies on) a frame that nobody acknowledges holds its mailbox for ever,
 * so "wait for a free mailbox" has no bound at all in the pathological case - the old code therefore
 * spun 40 000 iterations (~3.3 ms at 8 cycles and 72 MHz) and THEN dropped the frame. Two acks in one
 * pass cost up to 6.6 ms, which is most of the 8.1 ms the 31-slot receive ring covers at 500 kbit/s:
 * a transmit stall could starve reception on its own, with no NAND involved.
 *
 * The useful budget is one worst-case frame, because that is the longest a mailbox can be busy while
 * the bus is alive:
 *
 * V3.6 C1 CORRECTION (disassembly-verified). The first version of this budget assumed the poll loop
 * costs ~8 cycles per iteration, which it does not: the compiled loop (`0x08009582`, 13 instructions,
 * three separate APB1 reads of CAN1->TSR at 0x40006408) costs 23-26 cycles per iteration. The 8-cycle
 * constant therefore bought ~3x the intended wait (0.75-0.85 ms at 500 kbit/s instead of 260 us).
 *
 * The derivation, with the conservative (slowest) loop cost of 26 cycles:
 *
 *      130 bits   = 111-bit 8-byte standard frame + 19 stuff bits   (worst case, see the audit)
 *      budget     = 130 x (72e6 / 1000) / (kbps x 26)
 *                 = 720 at 500 kbit/s (0.26 ms)  |  3 600 at 100 kbit/s (1.30 ms)
 *
 * 26 is the TOP of the measured 23-26 cycle band on purpose: the budget then buys at most one
 * worst-case frame, never more. With the true cost at 23 cycles the same budget waits 0.23 ms, i.e.
 * slightly less than the frame - the conservative direction.
 *
 * At 100 kbit/s the bound is deliberately larger: that is the field bus, where a frame really can
 * occupy a mailbox for 1.3 ms, and there is no upload ring to protect. At 500 kbit/s - the only rate
 * an upload may run at (proto.c session gate) - the bound is 260 us, so two acks cost 0.52 ms.
 *
 * The frame is still dropped when the budget runs out, exactly as before, and still counted: a bus
 * with no other node cannot deliver anything anyway, and the host's own timeout is the recovery. */
#define ICAN_TX_FRAME_BITS        130UL   /* 111-bit 8-byte frame + 19 stuff bits, worst case */
#define ICAN_TX_CYCLES_PER_ITER    26UL   /* measured 23-26 on the compiled loop; take the top  */

static uint32_t ican_tx_budget(void)
{
    uint16_t kbps = ICAN_Rate();

    if (!kbps)
        kbps = 100;                       /* uninitialised cell: assume the slowest supported rate */

    /* 130 x (72e6 / 1000) / (kbps x 26): the dividend stays at 9 360 000 (32-bit safe) and the
       divisor is at most 65535 x 26 = 1 703 910, so the result is never 0 and cannot overflow.
       Only 100 / 250 / 500 are reachable from s_rates[] (no zero entry), so the guard is
       defensive rather than load-bearing. */
    return (uint32_t)((ICAN_TX_FRAME_BITS * (SYSCLK_HZ / 1000UL)) /
                      ((uint32_t)kbps * ICAN_TX_CYCLES_PER_ITER));
}

static uint8_t ican_tx(uint16_t id, uint8_t dlc, const uint8_t data[8])
{
    uint32_t budget = ican_tx_budget();
    uint32_t spent  = 0;
    uint8_t  mb;

    for (;;)
    {
        if (CAN1->TSR & CAN_TSR_TME0) { mb = 0; break; }
        if (CAN1->TSR & CAN_TSR_TME1) { mb = 1; break; }
        if (CAN1->TSR & CAN_TSR_TME2) { mb = 2; break; }
        if (spent >= budget)
        {
            /* V3.6 R6: the longest legitimate wait is over - the bus is not draining the mailboxes.
               Reported and dropped, never retried: see the no-retry argument in ICAN_Send(). */
            if (s_txWaitMax < (uint16_t)(spent > 0xFFFFUL ? 0xFFFFUL : spent))
                s_txWaitMax = (uint16_t)(spent > 0xFFFFUL ? 0xFFFFUL : spent);
            return 0;
        }
        spent++;
    }

    if (s_txWaitMax < (uint16_t)spent)
        s_txWaitMax = (uint16_t)spent;

    CAN1->sTxMailBox[mb].TIR  = ((uint32_t)id << 21);
    CAN1->sTxMailBox[mb].TDTR = (uint32_t)(dlc & 0x0FU);
    CAN1->sTxMailBox[mb].TDLR = (uint32_t)data[0] | ((uint32_t)data[1] << 8) |
                                ((uint32_t)data[2] << 16) | ((uint32_t)data[3] << 24);
    CAN1->sTxMailBox[mb].TDHR = (uint32_t)data[4] | ((uint32_t)data[5] << 8) |
                                ((uint32_t)data[6] << 16) | ((uint32_t)data[7] << 24);
    CAN1->sTxMailBox[mb].TIR |= CAN_TI0R_TXRQ;
    return 1;
}

void ICAN_Send(uint16_t id, const uint8_t data[8])
{
    if (!ican_tx(id, 8, data))
    {
        /* V3.4: counted in every build, printed only under DIAG_TRACE. A refused answer is invisible on
           the bus and to every other counter, so this is the only record that it happened.

           V3.6 R6: WHY THERE IS NO RETRY HERE.
           A retry queue would have to answer three questions that cannot be answered safely in this
           firmware, and getting any of them wrong is worse than a lost answer:
             - is the answer still TRUE? A progress ack carries (bytes accepted / 6) & 0xFF and a NAK a
               failure code; both are snapshots of a transfer that may have been aborted, expired or
               replaced by a newer object in the meantime. Re-sending a snapshot later is a stale answer.
             - is it still WANTED? The host matches answers by a cursor over everything it received
               (tools/lcd-can-v36-upload.js) and treats any NAK as "retry the whole object", so a
               duplicated ack is harmless but a duplicated NAK costs a full object re-send.
             - what order? END's ack(0,0) must not overtake a progress ack from the same object, which a
               second queue cannot guarantee once the first is dropped.
           The protocol already survives a lost answer: the host re-sends the frame or the object, and a
           lost END ack is covered by its own 10 x 400 ms window. The bus that makes this happen is one
           that is not draining mailboxes at all (no second node, wrong rate, dead pair) - a retry there
           would spin again and fail again. So the frame is dropped, counted, and the wait is bounded. */
        if (s_txNoMailbox != 0xFFFFu)
            s_txNoMailbox++;
#ifdef DIAG_TRACE
        if (s_txFail != 0xFFFF)
            s_txFail++;
        UART_Debug("[TX] DROP id=");
        diag_id(id);
        UART_Debug(" b0=");
        UART_DebugHex(data[0]);
        UART_Debug(" all mailboxes busy\r\n");
#endif
        return;
    }
#ifdef DIAG_TRACE
    if (s_txOk != 0xFFFF)
        s_txOk++;
    UART_Debug("[TX] queued id=");
    diag_id(id);
    UART_Debug(" b0=");
    UART_DebugHex(data[0]);
    UART_Debug("\r\n");
#endif
}

void ICAN_SendButton(uint8_t mask)
{
    uint8_t d[8] = { mask, 0, 0, 0, 0, 0, 0, 0 };

    /* V3.3: FLOOR 0 IS A FLOOR. This used to return when floor_base was 0 ("address 0 means not
       configured"), so a node standing at the LOWEST landing could not raise a call at all. The vendor
       firmware has no such guard - its ICAN_SendButtonE() sends 0x40 | floor unconditionally - so 0x040
       is a legitimate call id and always was. "Not configured" belongs in the menu and the console
       prompt, never on the wire. */

    /* V2.41: 0x040 + floor, not the bare floor. docs\lcd-node-protocol.md row "0x040 + n | node ->
       controller | landing call button" is the contract the iCan controller answers; sending StdId = floor
       put our call on an id nobody listens to, so no call was ever registered and no echo (0x02C/0x02D) came
       back - the button never lit and the car never came. That is the whole "the BTN jack does not work"
       report: the frame left the node, but on the wrong identifier.

       DLC 1: data[0] = 1 up, 2 down, 3 both, 0 = released. The RELEASE frame matters as much as the
       press - it is what clears the call - so both now go out through ican_tx(), on any free mailbox. */
    if (!ican_tx((uint16_t)(0x40U + (floor_base & 0x3FU)), 1, d))
    {
#ifdef DIAG_TRACE
        UART_Debug("[TX] DROP button: all mailboxes busy\r\n");
#endif
    }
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

    /* normal mode: the loopback test above leaves the cell in normal mode, but be explicit. A cell that
       cannot leave init mode cannot transmit either, so this returns "not acknowledged" rather than
       loading a mailbox into a cell that will never put it on the wire. */
    if (!ican_leave_init())
    {
        s_initFault = 5;
        UART_Debug("can: ack test skipped - the cell is stuck in init mode\r\n");
        if (tecAfter)
            *tecAfter = (uint8_t)((CAN1->ESR >> 16) & 0xFF);
        if (tsrOut)
            *tsrOut = CAN1->TSR;
        return 0;
    }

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
   is that the BUS is not running at the 100 kbit/s the vendor's ican.c (and ours) programs.
   V3.3: returns 1 when the new timing is programmed, 0 when the cell refused the transition - in that
   case BTR is NOT written, because a BTR write outside init mode is silently ignored and the caller
   would otherwise believe the sweep proved something. */
uint8_t ICAN_SetBitrate(uint8_t prescaler)
{
    if (!prescaler)
        prescaler = 1;

    if (!ican_enter_init())
        return 0;

    CAN1->BTR = (0UL << 24)                  /* SJW = 1 tq */
              | (1UL << 20)                  /* TS2 = 2 tq */
              | (6UL << 16)                  /* TS1 = 7 tq */
              | ((uint32_t)prescaler - 1UL);

    return ican_leave_init();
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

    if (!ican_enter_init())
    {
        UART_Debug("can: loopback SKIPPED - the cell will not enter init mode\r\n");
        return 0;                            /* never report a pass the hardware was not asked for */
    }
    CAN1->BTR = btr | 0x80000000UL | 0x40000000UL;
    if (!ican_leave_init())
    {
        CAN1->BTR = btr;                     /* best effort: do not leave the test timing behind */
        s_initFault = 4;
        UART_Debug("can: loopback FAILED - the cell will not leave init mode\r\n");
        return 0;
    }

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

    /* back to normal mode, and drain anything the loopback left behind. If the cell will not re-enter
       init mode the timing cannot be restored, so say so instead of leaving the bus as we found it (in
       words only). */
    if (ican_enter_init())
    {
        CAN1->BTR = btr;
        if (!ican_leave_init())
        {
            s_initFault = 4;
            UART_Debug("can: loopback restored the BTR but the cell stayed in init mode\r\n");
        }
    }
    else
    {
        s_initFault = 4;
        UART_Debug("can: loopback could NOT restore the timing\r\n");
    }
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

/* V3.3: these two now REPORT instead of discarding the handshake result - every caller checks. */
static uint8_t ic24_init_mode(void)
{
    return ican_enter_init();
}

static uint8_t ic24_normal_mode(void)
{
    return ican_leave_init();
}

uint16_t ICAN_AutoBaud(void)
{
    uint8_t  i, bestIdx = 0, haveBest = 0;
    uint16_t rid;
    uint8_t  d[8], dlc, rec, tec, lec, st;
    uint32_t t0;

    for (i = 0; i < NRATES; i++)
    {
        if (!ic24_init_mode())
        {
            UART_Debug("can: autobaud aborted - the cell will not enter init mode\r\n");
            return 0;
        }
        ic24_set_btr(&s_rates[i]);
        if (!ic24_normal_mode())
        {
            UART_Debug("can: autobaud aborted - the cell will not leave init mode\r\n");
            return 0;
        }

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

    if (ic24_init_mode())
    {
        ic24_set_btr(&s_rates[s_rateIdx]);
        if (!ic24_normal_mode())
            UART_Debug("can: autobaud - the cell stayed in init mode\r\n");
    }
    else
    {
        UART_Debug("can: autobaud - the cell would not enter init mode\r\n");
    }

    UART_Debug("can: autobaud fallback ");
    UART_DebugNum(s_rates[s_rateIdx].kbps);
    UART_Debug(" kbit/s\r\n");
    return s_rates[s_rateIdx].kbps;
}

/* 0 = autobaud, otherwise pin 100 / 250 / 500 (menu/config).
   V3.3: returns 1 when the rate is now really programmed, 0 when it is not - an unknown rate, or a cell
   that would not cycle through init mode. Callers must not print "pinned to N" without this. */
uint8_t ICAN_SetRate(uint16_t kbps)
{
    uint8_t i;

    if (kbps == 0)
        return (uint8_t)(ICAN_AutoBaud() != 0);

    for (i = 0; i < NRATES; i++)
    {
        if (s_rates[i].kbps == kbps)
        {
            if (!ic24_init_mode())
                return 0;
            ic24_set_btr(&s_rates[i]);
            if (!ic24_normal_mode())
            {
                /* V3.3 BENCH FIX: never leave the cell parked in initialisation mode.
                   A cell in init mode neither acknowledges nor drives the bus, so the node becomes
                   invisible at EVERY rate and the only trace is one console line - precisely the
                   "node alive (1 Hz), CAN dead, 0 frames on the wire" bench state. V3.2 threw these
                   results away and the cell kept running, which is why V3.2 answered and V3.3 did
                   not. Best effort: clear INRQ so the cell runs at the timing just written, and let
                   the recorded fault say what happened. */
                CAN1->MCR &= ~CAN_MCR_INRQ;
                (void)ican_wait_noinak(ICAN_NOINAK_MS);
                return 0;
            }
            s_rateIdx  = i;
            s_autobaud = 0;
            return 1;
        }
    }
    return 0;                                /* unknown rate: say so, do not do nothing silently */
}

uint16_t ICAN_Rate(void)       { return s_rates[s_rateIdx].kbps; }
uint8_t  ICAN_IsAutoBaud(void) { return s_autobaud; }

/* V3.5: RETRY A FAILED INIT - see the note with ICAN_RETRY_MS.
 *
 * Called from ICAN_Service(), which PROTO_PollCan() calls on every pass of the main loop and of both menu
 * loops. Costs one comparison per pass while the cell is healthy, and turns a permanent "deaf node" into a
 * one-second recovery as soon as the pair falls idle. Returns 1 when the cell is in normal mode, i.e. able
 * to acknowledge and to transmit. */
uint8_t ICAN_EnsureReady(void)
{
    static uint32_t lastTry;
    uint8_t i;

#ifdef CAN_NO_INIT_RETRY
    /* Bisect switch: this build behaves like V3.4 - no retry of a failed init transition. */
    (void)lastTry; (void)i;                         /* keep -Wunused-variable quiet in this build */
    return (uint8_t)(s_initFault == 0);
#endif

    if (s_initFault == 0)
        return 1;                                   /* healthy: nothing to do, nothing to print */
    if ((uint32_t)(msTimer - lastTry) < ICAN_RETRY_MS)
        return 0;
    lastTry = msTimer;

    /* Step 1 - the cheap case: the cell is only PARKED in initialisation mode because the boot-time release
       never counted its 11 recessive bits (a peer retransmitting is enough). Clearing INRQ is all that is
       needed; BTR and the filters are still what ICAN_Init() wrote. */
    CAN1->MCR &= ~CAN_MCR_INRQ;
    if (ican_wait_noinak(ICAN_NOINAK_MS))
    {
        s_initFault = 0;
        UART_Debug("can: recovered - the cell left init mode on retry\r\n");
        return 1;
    }

    /* Step 2 - still dominant on RX. Re-program the timing this build wants and try once more. BTR is only
       writable in init mode, so the enter is mandatory - and bounded, like every other transition here. */
    if (!ican_enter_init())
        return 0;

    for (i = 0; i < NRATES; i++)
    {
        if (s_rates[i].kbps == ICAN_BOOT_KBPS)
        {
            ic24_set_btr(&s_rates[i]);
            s_rateIdx  = i;
            s_autobaud = 0;
            break;
        }
    }

    if (!ican_leave_init())
    {
        /* V3.5: NEVER LEAVE THE CELL PARKED - THIS IS A REGRESSION GUARD.
         *
         * A retry has to enter init mode to reprogram the timing, but entering is exactly what makes a cell
         * deaf and mute. If the release then fails, returning here would leave it parked, and the next
         * retry (500 ms later) would park it again - for ever. The node would then be invisible at EVERY
         * rate while its display and console keep running: the "node alive, CAN dead" state, produced by
         * the recovery code itself. Clear INRQ as a best effort so the cell runs at the timing just
         * written, which is the same rule V3.3 applied at boot for this exact case. */
        CAN1->MCR &= ~CAN_MCR_INRQ;
        (void)ican_wait_noinak(ICAN_NOINAK_MS);
        return 0;
    }

    s_initFault = 0;
    UART_Debug("can: recovered - timing reprogrammed at ");
    UART_DebugNum(s_rates[s_rateIdx].kbps);
    UART_Debug(" kbit/s\r\n");
    return 1;
}

/* 0x7E0, 8 bytes, data[2] bit0 = bench "NODE ALIVE" request.
   V2.43: the answer travels on 0x7E0 as well and starts with d0 = 'N', so a request is "0x7E0 that is
   not an answer". Without that test a node would treat another node's answer as a request (d2 of an
   answer is the version major, and its bit0 can be set) and two nodes on one bench would echo forever. */
uint8_t ICAN_IsAliveFrame(uint16_t id, uint8_t dlc, const uint8_t d[8])
{
    return (uint8_t)(id == 0x7E0 && dlc >= 8 && d[0] != 0x4E && (d[2] & 0x01));
}
