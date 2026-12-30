//
//  proto_ping_test.c -- ONE CAN PING (0x2A0, op 0x01) must produce exactly ONE IDENT (0x2A1).
//
//  Built and run by tests/run-c-tests-qemu.ps1 (test name: proto_ping_test).
//
//  WHY THIS TEST EXISTS
//
//  On the bench a single PING sometimes produced TWO IDENT answers and the next PING none at all
//  (work/v36/hw-2026-12-15: 13 PINGs -> 7 doubled IDENTs, 6 none; measured again with the dongle's
//  transmit path rewritten, same 0/2/0/2 pattern). This test drives the production receive chain
//  with the REAL protocol source and the REAL ring-buffer source linked in:
//
//      ican_ring_push()  ->  ICAN_Pop()  ->  PROTO_PollCan()  ->  PROTO_OnFrame()
//          ->  handle_frame()  ->  OP_PING  ->  send_frame()  ->  ICAN_Send()
//
//  WHAT IS REAL AND WHAT IS A STUB
//
//    real   app/proto.c           PROTO_PollCan, PROTO_OnFrame, handle_frame, send_frame, ack, ...
//    real   app/ican_ring.c       the queue: push/pop/wraparound/overflow policy
//    stub   the hardware-facing modules (UART, USB, STORE, CFG, UID, MAP, FONT, LAYOUT, LCD, MENU,
//           NAND) -- none of them takes part in answering a PING, they are only referenced by the
//           other opcodes' handlers in the same switch.
//    stub   ICAN_Service() and ICAN_Pop(): ican.c itself cannot be linked here, because its FIFO0
//           drain reads the bxCAN registers at 0x40006400 and QEMU's mps2-an385 has no CAN model
//           (an access there faults). These two functions are therefore the test's model of the
//           interrupt/main-loop contract: ICAN_Service() does nothing (the test has already pushed
//           the "received" frames into the ring) and ICAN_Pop() is the real ican_ring_pop().
//
//  WHAT THIS CAN AND CANNOT PROVE
//
//    It CAN prove that the protocol layer is 1:1: every frame that reaches the queue is dispatched
//    exactly once, every PING dispatches once, every dispatch asks the CAN layer for exactly one
//    IDENT, and polling without new input produces nothing.
//    It CANNOT prove anything about the physical bxCAN FIFO0 handshake (reading the mailbox and
//    releasing it with RFOM0) or about the bus: those are hardware and are outside this model.
//
#include <stdio.h>
#include <string.h>
#include <stdint.h>

#include "../app/proto.h"
#include "../app/ican_ring.h"
#include "../app/store.h"
#include "../app/config.h"
#include "../app/uart.h"
#include "../app/usb.h"
#include "../app/ican.h"
#include "../app/lcd.h"
#include "../app/layout.h"
#include "../app/font.h"
#include "../app/map.h"
#include "../app/menu.h"
#include "../app/nand.h"
#include "../app/uid.h"
#include "../app/gen.h"

/* ------------------------------------------------------------------------------------------------
 *  the application globals the protocol module expects (main.c / config.c / ican.c in the firmware)
 * ---------------------------------------------------------------------------------------------- */
volatile uint32_t msTimer;                 /* 1 ms tick                                     */
uint8_t           floor_base;              /* node address (config.c)                       */
Scene             g_scene;                 /* the panel scene (main.c)                      */
uint32_t          g_core_hz   = 72000000UL;/* board.h externs                               */
uint32_t          g_apb2_hz   = 72000000UL;
uint16_t          LCD_W = 854, LCD_H = 480;
uint8_t           lcd_freeze, lcd_slow;
uint8_t           orientation, protocol, beeponfloor, active_mode, input_mode;
volatile uint8_t  g_grab;                  /* main.c: "photograph the glass" request        */

/* ------------------------------------------------------------------------------------------------
 *  the independent counts the test checks (each one is a different stage of the chain)
 * ---------------------------------------------------------------------------------------------- */
static unsigned n_rx_frames;       /* frames handed to the protocol (pushed into the ring)       */
static unsigned n_ring_push_ok;    /* ican_ring_push() returned ICAN_RING_OK                     */
static unsigned n_ring_push_other; /* ... returned OVERWROTE / DROPPED                           */
static unsigned n_ring_pop;        /* ican_ring_pop() returned a frame (ICAN_Pop)                */
static unsigned n_service;         /* ICAN_Service() calls                                       */
static unsigned n_ican_send;       /* ICAN_Send() calls = answers put into a CAN mailbox         */
static unsigned n_send_2a1;        /* ICAN_Send() on 0x2A1 (the answer identifier)               */
static unsigned n_ident_requests;  /* send_frame() records: 0xA5 written to the debug UART, one
                                      per answer of ANY status (IDENT, NAK, ...)                  */

static uint16_t last_id;
static uint8_t  last_data[8];
static unsigned n_status_hist[8];  /* how many answers carried each status byte                  */

static uint16_t g_dispatched_at_push;   /* g_canFrames snapshot = PROTO_OnFrame entries          */

/* ------------------------------------------------------------------------------------------------
 *  the receive queue: the REAL ican_ring.c behind the two ican.c entry points the protocol calls
 * ---------------------------------------------------------------------------------------------- */
static IcanRing g_ring;

static void rx_reset(void)
{
    ican_ring_init(&g_ring);
    n_rx_frames = n_ring_push_ok = n_ring_push_other = n_ring_pop = 0;
    n_service = n_ican_send = n_send_2a1 = n_ident_requests = 0;
    last_id = 0;
    memset(last_data, 0, sizeof last_data);
    memset(n_status_hist, 0, sizeof n_status_hist);
    g_dispatched_at_push = g_canFrames;
}

/* A frame arriving from the bus: this is what fifo_drain() does with the hardware FIFO0 (it pushes
   each frame with ican_ring_push()). Returns the push outcome. */
static uint8_t rx_push(uint16_t id, const uint8_t *data, uint8_t dlc)
{
    CanFrame f;
    uint8_t  res;

    memset(&f, 0, sizeof f);
    f.id  = id;
    f.dlc = dlc;
    if (data && dlc)
        memcpy(f.data, data, dlc > 8 ? 8 : dlc);

    res = ican_ring_push(&g_ring, &f);
    n_rx_frames++;
    if (res == ICAN_RING_OK)
        n_ring_push_ok++;
    else
        n_ring_push_other++;
    return res;
}

/* ican.c surface used by the protocol loop (see the header comment: the registers are not here) */
void ICAN_Service(void)
{
    n_service++;
}

uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc)
{
    CanFrame f;

    if (!ican_ring_pop(&g_ring, &f))
        return 0;
    n_ring_pop++;
    *id  = f.id;
    *dlc = f.dlc;
    memcpy(data, f.data, 8);
    return 1;
}

void ICAN_Send(uint16_t id, const uint8_t data[8])
{
    n_ican_send++;
    last_id = id;
    memcpy(last_data, data, 8);
    if (id == ID_DOWN)
        n_send_2a1++;
    /* the status byte is data[0]: 0 = ACK, 1 = NAK, 2 = IDENT, 3 = READ chunk ... */
    if (data[0] < 8u)
        n_status_hist[data[0]]++;
}

/* ---- stubs: everything the protocol file references but that takes no part in a PING ----------
 * Every one of these is a hardware or storage module. None of them is reached by OP_PING; they are
 * here so that the REAL proto.c links as it is.                                                  */
void     UART_SendByte(uint8_t b)                 { if (b == UART_FRAME_SYNC) n_ident_requests++; }
void     UART_Send(const uint8_t *d, uint16_t len){ (void)d; (void)len; }
void     UART_SendStr(const char *s)              { (void)s; }
void     UART_Debug(const char *s)                { (void)s; }
void     UART_DebugNum(uint32_t v)                { (void)v; }
void     UART_DebugHex(uint32_t v)                { (void)v; }
uint16_t UART_Available(void)                     { return 0; }
uint8_t  UART_ReadByte(void)                      { return 0; }

uint16_t USB_WriteAll(const uint8_t *d, uint16_t len, uint32_t ms) { (void)d; (void)len; (void)ms; return len; }
void     USB_SendStr(const char *s)               { (void)s; }
uint16_t USB_Available(void)                      { return 0; }
uint8_t  USB_ReadByte(void)                       { return 0; }
void     USB_DbgPrint(void)                       { }

int      STORE_IsReady(void)                      { return 1; }
uint8_t  STORE_ObjectMask(void)                   { return 0; }
uint8_t  STORE_PicMask(void)                      { return 0; }
uint8_t  STORE_MapCount(void)                     { return 0; }
void     STORE_DbgPrint(void)                     { }
int      STORE_Begin(uint8_t k, uint8_t i, uint32_t l, uint32_t c) { (void)k; (void)i; (void)l; (void)c; return 0; }
void     STORE_SetExpectedCrc(uint32_t c)         { (void)c; }
int      STORE_Data(const uint8_t *b, uint16_t l) { (void)b; (void)l; return 0; }
int      STORE_Tick(void)                         { return 0; }
int      STORE_End(void)                          { return 0; }
void     STORE_Abort(void)                        { }
int      STORE_Wipe(void)                         { return 0; }
uint32_t STORE_Uploaded(void)                     { return 0; }
uint8_t  STORE_UploadOpen(void)                   { return 0; }
uint8_t  STORE_Busy(void)                         { return 0; }
uint32_t STORE_ObjLen(uint8_t k, uint8_t i)       { (void)k; (void)i; return 0; }
int      STORE_ObjRead(uint8_t k, uint8_t i, uint32_t o, uint8_t *b, uint16_t l)
                                                  { (void)k; (void)i; (void)o; (void)b; (void)l; return 0; }

void     CFG_Load(void)                           { }
int      CFG_Save(void)                           { return 0; }
/* CFG_Mode() and CFG_SetMode() are macros in config.h (they read/write active_mode, defined above) */
void     CFG_SetScene(uint8_t c, uint8_t a, uint8_t o) { (void)c; (void)a; (void)o; }
uint16_t CFG_GenGet(void)                         { return 0; }
int      CFG_SetGen(uint16_t g)                   { (void)g; return 0; }

const uint8_t *UID_Bytes(void)                    { static const uint8_t u[12] = { 0 }; return u; }
uint32_t UID_Word(uint8_t i)                      { (void)i; return 0; }
uint32_t UID_Tag(void)                            { return 0; }
int      UID_Matches(const uint8_t *w)            { (void)w; return 1; }

uint8_t     MAP_Design(void)                      { return 0; }
const char *MAP_FloorText(uint8_t code)           { (void)code; return ""; }
const char *MAP_NextText(void)                    { return ""; }
const char *MAP_InfoLine(void)                    { return ""; }

void     FONT_Load(uint8_t slot)                  { (void)slot; }
void     FONT_LoadAll(void)                       { }

Design  *LAYOUT_Get(uint8_t i)                    { (void)i; return 0; }
void     LAYOUT_LoadAll(void)                     { }
void     LAYOUT_Render(uint8_t i, const char *f, const char *n) { (void)i; (void)f; (void)n; }
void     LAYOUT_Invalidate(void)                  { }
void     LAYOUT_SetOrientation(uint8_t i)         { (void)i; }

void     LCD_Orientation(uint8_t m)               { (void)m; }
uint32_t LCD_ReadID(void)                         { return 0; }
void     LCD_SelfTest(void)                       { }
void     LCD_FillArea(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint32_t c)
                                                  { (void)x; (void)y; (void)w; (void)h; (void)c; }
void     LCD_TestPattern(uint8_t id)              { (void)id; }
void     LCD_ColourTest(void)                     { }
void     LCD_SlowMode(uint8_t on)                 { (void)on; }

int      MENU_Run(void)                           { return 0; }
void     MENU_Demo(void)                          { }

uint32_t NAND_ReadID(void)                        { return 0; }
void     NAND_DbgPrint(void)                      { }
void     NAND_SelfTestPrint(void)                 { }

void     ICAN_SendButton(uint8_t mask)            { (void)mask; }
void     ICAN_Counters(uint8_t *r, uint8_t *t, uint8_t *l, uint8_t *s) { (void)r; (void)t; (void)l; (void)s; }
uint8_t  ICAN_LoopbackTest(uint16_t id, const uint8_t d[8], uint16_t *ri, uint8_t rd[8])
                                                  { (void)id; (void)d; (void)ri; (void)rd; return 0; }
uint8_t  ICAN_TestAck(uint8_t *a, uint8_t *b, uint32_t *c) { (void)a; (void)b; (void)c; return 0; }
uint16_t ICAN_Rate(void)                          { return 500; }
uint8_t  ICAN_SetRate(uint16_t k)                 { (void)k; return 1; }
uint8_t  ICAN_SetBitrate(uint8_t p)               { (void)p; return 1; }
uint8_t  ICAN_Init(void)                          { return 0; }
/* V4.2 console key 'I' (health counters) - referenced by proto.c, not reached by a PING */
void     ICAN_RingStats(uint16_t *ld, uint16_t *lc, uint16_t *ow, uint16_t *fo, uint16_t *tn)
                                                  { (void)ld; (void)lc; (void)ow; (void)fo; (void)tn; }
uint16_t ICAN_TxWaitMax(void)                     { return 0; }
uint8_t  ICAN_RxIrqSeen(void)                     { return 0; }
uint8_t  ICAN_RxByPollSeen(void)                  { return 0; }

/* ------------------------------------------------------------------------------------------------
 *  the checks
 * ---------------------------------------------------------------------------------------------- */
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

/* a PING frame: 0x2A0, 8 bytes, op 0x01 */
static const uint8_t PING[8] = { OP_PING, 0, 0, 0, 0, 0, 0, 0 };

/* After a PING that was answered: the answer snapshot must be the IDENT of this firmware. */
static void check_ident(void)
{
    check(last_id == ID_DOWN, "answer identifier is 0x2A1");
    check(last_data[0] == 2, "answer status is 2 (IDENT)");
    check(last_data[1] == 0, "answer detail is 0");
    check(last_data[2] == 1, "IDENT model byte is 1 (LCD node)");
    check(last_data[3] == (uint8_t)APP_VERSION_MINOR, "IDENT version byte is APP_VERSION_MINOR");
}

/* 1. ONE PING -> ONE IDENT ---------------------------------------------------------------------- */
static void t_one_ping(void)
{
    rx_reset();
    check(rx_push(ID_UP, PING, 8) == ICAN_RING_OK, "1: the PING enters the queue");

    PROTO_PollCan();

    check(n_ring_pop == 1, "1: exactly one frame left the queue");
    check(n_ican_send == 1, "1: exactly one answer was requested");
    check(n_send_2a1 == 1, "1: the answer went out on 0x2A1");
    check(n_ident_requests == 1, "1: send_frame() wrote exactly one 0xA5 record");
    check((uint16_t)(g_canFrames - g_dispatched_at_push) == 1, "1: PROTO_OnFrame was entered exactly once");
    check_ident();
    check(n_status_hist[2] == 1, "1: one IDENT, no other status");
}

/* 2. TWO PINGs -> TWO IDENTs -------------------------------------------------------------------- */
static void t_two_pings(void)
{
    rx_reset();
    (void)rx_push(ID_UP, PING, 8);
    (void)rx_push(ID_UP, PING, 8);

    PROTO_PollCan();

    check(n_ring_pop == 2, "2: two frames left the queue");
    check(n_ican_send == 2, "2: two answers were requested");
    check(n_send_2a1 == 2, "2: two answers on 0x2A1");
    check(n_ident_requests == 2, "2: two 0xA5 records");
    check((uint16_t)(g_canFrames - g_dispatched_at_push) == 2, "2: PROTO_OnFrame entered twice");
    check(n_status_hist[2] == 2, "2: two IDENTs, no other status");
}

/* 3. MANY PINGs, one at a time (the bench pattern: a request, a poll, a request ...) ----------- */
static void t_repeated_one_at_a_time(void)
{
    int i;

    rx_reset();
    for (i = 0; i < 25; i++)
    {
        (void)rx_push(ID_UP, PING, 8);
        PROTO_PollCan();                    /* exactly one answer per PING, never 0 and never 2 */
        check(n_ican_send == (unsigned)(i + 1), "3: one answer per PING (running count)");
    }
    check(n_ident_requests == 25, "3: 25 PINGs -> 25 IDENTs");
    check(n_ring_pop == 25, "3: 25 pops for 25 pushes");
}

/* 4. RING WRAPAROUND: more frames than slots, drained one at a time --------------------------- */
static void t_wraparound(void)
{
    unsigned sent = 0, polled = 0;
    int i;

    rx_reset();
    for (i = 0; i < 3 * (int)ICAN_RING_QLEN; i++)
    {
        (void)rx_push(ID_UP, PING, 8);
        sent++;
        PROTO_PollCan();
        polled = n_ring_pop;
        if (polled != sent)
            break;
    }
    check(polled == sent, "4: every PING of the wraparound run was popped once");
    check(n_ring_push_other == 0, "4: the ring never overflowed (one push, one poll)");
    check(n_ican_send == sent, "4: one IDENT per PING across the wraparound");
    check(n_ident_requests == sent, "4: one 0xA5 record per IDENT across the wraparound");
}

/* 5. RING FULL: 31 slots hold 31 control frames; the 32nd control frame is dropped, not doubled - */
static void t_ring_full(void)
{
    unsigned i;
    const unsigned cap = ICAN_RING_QLEN - 1u;

    rx_reset();
    for (i = 0; i < cap; i++)
        check(rx_push(ID_UP, PING, 8) == ICAN_RING_OK, "5: push into a free slot");
    check(rx_push(ID_UP, PING, 8) == ICAN_RING_DROPPED, "5: the 32nd control frame is DROPPED (policy)");
    check(ican_ring_lost_control(&g_ring) == 1, "5: counted as a lost control frame");
    check(ican_ring_count(&g_ring) == cap, "5: the queue holds exactly CAP frames");

    PROTO_PollCan();
    check(n_ring_pop == cap, "5: CAP frames popped");
    check(n_ican_send == cap, "5: CAP IDENTs (the dropped one answers nothing)");
    check(n_ident_requests == cap, "5: CAP 0xA5 records");

    PROTO_PollCan();
    check(n_ring_pop == cap && n_ican_send == cap, "5: a second poll finds an empty queue");
}

/* 6. POLLING WITHOUT NEW INPUT must produce nothing ------------------------------------------- */
static void t_poll_without_input(void)
{
    int i;

    rx_reset();
    (void)rx_push(ID_UP, PING, 8);
    PROTO_PollCan();
    check(n_ican_send == 1, "6: the one PING answered once");

    for (i = 0; i < 20; i++)
        PROTO_PollCan();
    check(n_ican_send == 1, "6: 20 empty polls request no further answer");
    check(n_ring_pop == 1, "6: and pop nothing");
    check(n_ident_requests == 1, "6: and write no further 0xA5 record");
}

/* 7. PRODUCER / CONSUMER INTERLEAVING: ISR pushes while the loop drains ------------------------ */
static void t_interleave(void)
{
    int i;

    rx_reset();
    /* push two, poll (pops both), push one, poll, push three, poll ... */
    (void)rx_push(ID_UP, PING, 8);
    (void)rx_push(ID_UP, PING, 8);
    PROTO_PollCan();
    check(n_ican_send == 2, "7: two pushed together -> two IDENTs");

    (void)rx_push(ID_UP, PING, 8);
    PROTO_PollCan();
    check(n_ican_send == 3, "7: one more -> exactly one more IDENT");

    for (i = 0; i < 3; i++)
        (void)rx_push(ID_UP, PING, 8);
    PROTO_PollCan();
    check(n_ican_send == 6, "7: three more -> exactly three more IDENTs");

    /* a frame that is not a PING must not produce an IDENT.  V4.3 (S1): an unknown opcode on 0x2A0
       also produces NO answer from a node that holds no session - and this test never opens one. */
    {
        uint8_t other[8] = { 0x7F, 0, 0, 0, 0, 0, 0, 0 };     /* unknown opcode on 0x2A0 */
        (void)rx_push(ID_UP, other, 8);
        PROTO_PollCan();
    }
    check(n_ident_requests == 6, "7: V4.3 S1 - the unknown opcode is silent (no 0xA5 record) without a session");
    check(n_status_hist[2] == 6, "7: still exactly six IDENTs");
    check(n_status_hist[1] == 0, "7: V4.3 S1 - no NAK 1 from a node that holds no live session");
}

/* 8. THE BENCH PATTERN: PING, gap, PING ... with empty polls in between ------------------------ */
static void t_bench_pattern(void)
{
    unsigned i;

    rx_reset();
    for (i = 0; i < 13; i++)
    {
        (void)rx_push(ID_UP, PING, 8);
        PROTO_PollCan();
        PROTO_PollCan();                      /* the main loop keeps polling between frames */
        PROTO_PollCan();
    }
    check(n_ident_requests == 13, "8: 13 PINGs -> 13 IDENTs (no 0/2 alternation in software)");
    check(n_ican_send == 13, "8: 13 answers requested");
    check(n_ring_pop == 13, "8: 13 frames popped");
    check(n_status_hist[2] == 13, "8: exactly 13 IDENTs, nothing else");
}

int main(void)
{
    printf("proto_ping_test -- PING (0x2A0 op 0x01) -> IDENT (0x2A1), real proto.c + ican_ring.c\n");
    printf("  version under test: V%d.%d\n", (int)APP_VERSION_MAJOR, (int)APP_VERSION_MINOR);

    t_one_ping();
    t_two_pings();
    t_repeated_one_at_a_time();
    t_wraparound();
    t_ring_full();
    t_poll_without_input();
    t_interleave();
    t_bench_pattern();

    printf("  %d checks, %d failure(s)\n", checks, failures);
    if (failures)
    {
        printf("RESULT: %d FAILED\n", failures);
        return 1;
    }
    printf("RESULT: all pass\n");
    return 0;
}
