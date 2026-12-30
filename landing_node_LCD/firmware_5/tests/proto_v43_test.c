//
//  proto_v43_test.c -- the V4.3 protocol changes, driven through the REAL proto.c + ican_ring.c.
//
//  Built and run by tests/run-c-tests-qemu.ps1 (test name: proto_v43_test), on mps2-an385 like
//  proto_ping_test.c, whose structure this file follows:
//
//      ican_ring_push() -> ICAN_Pop() -> PROTO_PollCan() -> PROTO_OnFrame() -> handle_frame()
//          -> send_frame() -> ICAN_Send()   (every answer is captured, in order)
//
//  REAL: app/proto.c, app/ican_ring.c.   STUB: UART, USB, CFG, MAP, FONT, LAYOUT, LCD, MENU, NAND,
//  ICAN_Service/Pop (the ring stands in for ican.c) - and, unlike proto_ping_test.c, a small FUNCTIONAL
//  model of STORE_* (upload open / uploaded / end / abort), of the UID (a fixed 12-byte board) and of
//  the persisted generation, because the V4.3 cases need uploads to open, close and be counted.
//
//  What is checked (the S-A test list of the V4.3 design, section 7):
//    1  identity block on ACK, NAK and 0x8B answers (d2 opcode, d3 floor, d4..d7 tag LE)
//    2  the deferred session answer names the UID half that COMPLETED the pair (0x0C or 0x0D)
//    3  the deferred READ answer names OP_READ; the read data frames keep their format
//    4  an unknown opcode answers with the opcode it received
//    5  status 5 PROGRESS payload unchanged (bytes LE, open, d7 = 0)
//    6  targeted PING: only the addressed tag answers; tag 0 = broadcast (legacy)
//    7  targeted PROGRESS: tag AND live session; broadcast PROGRESS: live session only
//    8  PROGRESS never mutates the upload storage; the gap gate it arms only matters with a transfer
//    9  OP_BEGIN2 clears the gap gate (OP_BEGIN already did)
//   10  S1: a CAN node with no live session is SILENT for every upload opcode (and unknown opcodes)
//   11  TARGET matching (own tag answered, foreign tag silent)
//   12  E1: a valid foreign TARGET (rate 500, sid != 0, newer generation) drops the session + transfer
//   13  E1: stale / duplicate / malformed / invalid foreign TARGET drops NOTHING
//   14  E1: a foreign TARGET never changes s_lastGen
//   15  an ID_UP frame with DLC != 8 is rejected before any payload byte is read
//   16  the serial carrier keeps its old answers (NAK 10 without a session, PING, PROGRESS)
//   17  regression: full single-node session + upload + END + APPLY, session expiry, gap gate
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

/* ------------------------------------------------------------------------------------------------ */
/* application globals                                                                               */
/* ------------------------------------------------------------------------------------------------ */
volatile uint32_t msTimer;
uint8_t           floor_base;
Scene             g_scene;
uint32_t          g_core_hz   = 72000000UL;
uint32_t          g_apb2_hz   = 72000000UL;
uint16_t          LCD_W = 854, LCD_H = 480;
uint8_t           lcd_freeze, lcd_slow;
uint8_t           orientation, protocol, beeponfloor, active_mode, input_mode;
volatile uint8_t  g_grab;

/* ------------------------------------------------------------------------------------------------ */
/* every answer the protocol asks ICAN_Send() to put on the bus, in order                            */
/* ------------------------------------------------------------------------------------------------ */
#define MAX_OUT 512
static struct { uint16_t id; uint8_t d[8]; } outq[MAX_OUT];
static unsigned nout;

static void out_reset(void) { nout = 0; memset(outq, 0, sizeof outq); }
static const uint8_t *out_last(int back)     /* 0 = last answer, 1 = the one before it ... */
{
    static const uint8_t zero[8] = { 0 };
    if ((unsigned)(back + 1) > nout)
        return zero;
    return outq[nout - 1 - (unsigned)back].d;
}

/* ------------------------------------------------------------------------------------------------ */
/* receive queue: the REAL ican_ring.c                                                               */
/* ------------------------------------------------------------------------------------------------ */
static IcanRing g_ring;
static void ring_reset(void) { ican_ring_init(&g_ring); }

static uint8_t rx_push(uint16_t id, const uint8_t *data, uint8_t dlc)
{
    CanFrame f;
    memset(&f, 0, sizeof f);
    f.id = id;
    f.dlc = dlc;
    if (data && dlc)
        memcpy(f.data, data, dlc > 8 ? 8 : dlc);
    return ican_ring_push(&g_ring, &f);
}

void ICAN_Service(void) { }

uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc)
{
    CanFrame f;
    if (!ican_ring_pop(&g_ring, &f))
        return 0;
    *id = f.id; *dlc = f.dlc;
    memcpy(data, f.data, 8);
    return 1;
}

void ICAN_Send(uint16_t id, const uint8_t data[8])
{
    if (nout < MAX_OUT) { outq[nout].id = id; memcpy(outq[nout].d, data, 8); nout++; }
    else nout++;                                   /* overflow stays visible in the count */
}

/* ------------------------------------------------------------------------------------------------ */
/* the UID of this board: a fixed 12-byte value; tag = uid[0..3] little-endian                      */
/* ------------------------------------------------------------------------------------------------ */
static const uint8_t OUR_UID[12] = { 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC };

static uint32_t our_tag(void)
{
    return (uint32_t)OUR_UID[0] | ((uint32_t)OUR_UID[1] << 8) |
           ((uint32_t)OUR_UID[2] << 16) | ((uint32_t)OUR_UID[3] << 24);
}

const uint8_t *UID_Bytes(void) { return OUR_UID; }
uint32_t UID_Word(uint8_t i)
{
    if (i >= 3) return 0;
    return (uint32_t)OUR_UID[i * 4] | ((uint32_t)OUR_UID[i * 4 + 1] << 8) |
           ((uint32_t)OUR_UID[i * 4 + 2] << 16) | ((uint32_t)OUR_UID[i * 4 + 3] << 24);
}
uint32_t UID_Tag(void)   { return UID_Word(0); }
int      UID_Matches(const uint8_t *w) { return w != 0 && memcmp(OUR_UID, w, 12) == 0; }

/* ------------------------------------------------------------------------------------------------ */
/* persisted generation, link rate, ican.c surface                                                   */
/* ------------------------------------------------------------------------------------------------ */
static uint16_t m_genStored;      /* what CFG_GenGet() returns - the highest generation persisted   */
static int      m_genFail;        /* force CFG_SetGen() to fail                                     */
static uint16_t m_rate = 500;     /* ICAN_Rate()                                                    */

uint16_t CFG_GenGet(void)                    { return m_genStored; }
int      CFG_SetGen(uint16_t g)              { if (m_genFail) return 1; m_genStored = g; return 0; }
void     CFG_Load(void)                      { }
int      CFG_Save(void)                      { return 0; }
void     CFG_SetScene(uint8_t c, uint8_t a, uint8_t o) { (void)c; (void)a; (void)o; }

uint16_t ICAN_Rate(void)                     { return m_rate; }
uint8_t  ICAN_SetRate(uint16_t k)            { (void)k; return 1; }
uint8_t  ICAN_SetBitrate(uint8_t p)          { (void)p; return 1; }
uint8_t  ICAN_Init(void)                     { return 0; }
void     ICAN_SendButton(uint8_t mask)       { (void)mask; }
void     ICAN_Counters(uint8_t *r, uint8_t *t, uint8_t *l, uint8_t *s) { (void)r; (void)t; (void)l; (void)s; }
uint8_t  ICAN_LoopbackTest(uint16_t id, const uint8_t d[8], uint16_t *ri, uint8_t rd[8])
                                             { (void)id; (void)d; (void)ri; (void)rd; return 0; }
uint8_t  ICAN_TestAck(uint8_t *a, uint8_t *b, uint32_t *c) { (void)a; (void)b; (void)c; return 0; }
void     ICAN_RingStats(uint16_t *ld, uint16_t *lc, uint16_t *ow, uint16_t *fo, uint16_t *tn)
                                             { (void)ld; (void)lc; (void)ow; (void)fo; (void)tn; }
uint16_t ICAN_TxWaitMax(void)                { return 0; }
uint8_t  ICAN_RxIrqSeen(void)                { return 0; }
uint8_t  ICAN_RxByPollSeen(void)             { return 0; }

/* ------------------------------------------------------------------------------------------------ */
/* FUNCTIONAL STORE model: enough of store.c for BEGIN/DATA/END/PROGRESS/READ to behave              */
/* ------------------------------------------------------------------------------------------------ */
static int      m_upOn;                   /* STORE_UploadOpen / STORE_Busy                       */
static uint32_t m_upLen, m_upWritten, m_upFill;
static uint8_t  m_upKind, m_upIdx;
static int      m_beginRc, m_dataRc, m_endRc;   /* forced return codes                           */
static unsigned m_aborts, m_ends, m_dataCalls, m_beginCalls;
static uint32_t m_objLen[7][4];           /* STORE_ObjLen: the READ test uses kind 3 index 0     */

int      STORE_IsReady(void)                      { return 1; }
uint8_t  STORE_ObjectMask(void)                   { return 0; }
uint8_t  STORE_PicMask(void)                      { return 0; }
uint8_t  STORE_MapCount(void)                     { return 0; }
void     STORE_DbgPrint(void)                     { }
int      STORE_Tick(void)                         { return 0; }
int      STORE_Wipe(void)                         { return 0; }
uint32_t STORE_ObjLen(uint8_t k, uint8_t i)       { return (k < 7 && i < 4) ? m_objLen[k][i] : 0; }
int      STORE_ObjRead(uint8_t k, uint8_t i, uint32_t o, uint8_t *b, uint16_t l)
{
    (void)k; (void)i;
    if (o >= 0x10000u) return -1;
    memset(b, (int)(0xA0u + (o & 0x1Fu)), l);
    return 0;
}

int STORE_Begin(uint8_t kind, uint8_t index, uint32_t len, uint32_t crc)
{
    m_beginCalls++;
    if (m_upOn) STORE_Abort();
    if (m_beginRc) return m_beginRc;
    (void)crc;
    m_upKind = kind; m_upIdx = index; m_upLen = len;
    m_upWritten = 0; m_upFill = 0; m_upOn = 1;
    return 0;
}
void STORE_SetExpectedCrc(uint32_t crc)           { (void)crc; }
int STORE_Data(const uint8_t *b, uint16_t l)
{
    uint32_t room;
    m_dataCalls++;
    if (!m_upOn) return 7;
    if (m_dataRc) return m_dataRc;
    room = m_upLen - (m_upWritten + m_upFill);
    if ((uint32_t)l > room) l = (uint16_t)room;
    m_upWritten += l;
    (void)b;
    return 0;
}
int STORE_End(void)
{
    if (!m_upOn) return 7;                        /* store.c:762 - nothing open                       */
    if (m_endRc) { m_upOn = 0; return m_endRc; }
    m_upOn = 0; m_ends++;
    return 0;
}
void STORE_Abort(void)
{
    if (m_upOn) m_aborts++;
    m_upOn = 0; m_upWritten = 0; m_upFill = 0;
}
uint32_t STORE_Uploaded(void)                     { return m_upWritten + m_upFill; }
uint8_t  STORE_UploadOpen(void)                   { return (uint8_t)(m_upOn ? 1 : 0); }
uint8_t  STORE_Busy(void)                         { return (uint8_t)(m_upOn ? 1 : 0); }

/* ------------------------------------------------------------------------------------------------ */
/* UART carrier feed (serial path through PROTO_Poll -> proto_byte), USB and the display stubs      */
/* ------------------------------------------------------------------------------------------------ */
static uint8_t  m_uartRx[32];
static unsigned m_uartRxN, m_uartRxI;

static void uart_feed(const uint8_t *b, unsigned n)
{
    if (n > sizeof m_uartRx) n = sizeof m_uartRx;
    memcpy(m_uartRx, b, n);
    m_uartRxN = n;
    m_uartRxI = 0;
}

uint16_t UART_Available(void)                     { return (uint16_t)(m_uartRxN - m_uartRxI); }
uint8_t  UART_ReadByte(void)                      { return (m_uartRxI < m_uartRxN) ? m_uartRx[m_uartRxI++] : 0; }
void     UART_SendByte(uint8_t b)                 { (void)b; }
void     UART_Send(const uint8_t *d, uint16_t len){ (void)d; (void)len; }
void     UART_SendStr(const char *s)              { (void)s; }
void     UART_Debug(const char *s)                { (void)s; }
void     UART_DebugNum(uint32_t v)                { (void)v; }
void     UART_DebugHex(uint32_t v)                { (void)v; }

uint16_t USB_WriteAll(const uint8_t *d, uint16_t len, uint32_t ms) { (void)d; (void)len; (void)ms; return len; }
void     USB_SendStr(const char *s)               { (void)s; }
uint16_t USB_Available(void)                      { return 0; }
uint8_t  USB_ReadByte(void)                       { return 0; }
void     USB_DbgPrint(void)                       { }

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

/* ------------------------------------------------------------------------------------------------ */
/* the checks and the frame helpers                                                                   */
/* ------------------------------------------------------------------------------------------------ */
static int checks, failures;

static void check(int cond, const char *what)
{
    checks++;
    if (!cond) { failures++; printf("  FAIL: %s\n", what); }
}

static void tx(const uint8_t f[8])              /* an 8-byte 0x2A0 frame on CAN, then one poll       */
{
    (void)rx_push(ID_UP, f, 8);
    PROTO_PollCan();
}

static void tx_dlc(const uint8_t f[8], uint8_t dlc)
{
    (void)rx_push(ID_UP, f, dlc);
    PROTO_PollCan();
}

static void tx_serial(const uint8_t f[8])       /* 0xA5 + 8 bytes on the UART carrier               */
{
    uint8_t b[9];
    b[0] = UART_FRAME_SYNC;
    memcpy(&b[1], f, 8);
    uart_feed(b, 9);
    PROTO_Poll();
}

static void do_target(uint32_t tag, uint8_t sid, uint16_t gen)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_TARGET;
    f[1] = (uint8_t)(tag & 0xFFu);  f[2] = (uint8_t)((tag >> 8) & 0xFFu);
    f[3] = (uint8_t)((tag >> 16) & 0xFFu); f[4] = (uint8_t)((tag >> 24) & 0xFFu);
    f[5] = (uint8_t)(sid & 0x7Fu);
    f[6] = (uint8_t)(gen & 0xFFu); f[7] = (uint8_t)((gen >> 8) & 0xFFu);
    tx(f);
}

static void do_uid(uint8_t op, uint8_t sid)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = op;
    memcpy(&f[1], OUR_UID + (op == OP_UID_LO ? 0 : 6), 6);
    f[7] = sid;
    tx(f);
}

static void do_begin(uint8_t kind, uint16_t len, uint32_t crc)
{
    uint8_t f[8];
    f[0] = OP_BEGIN; f[1] = kind;
    f[2] = (uint8_t)(len & 0xFFu); f[3] = (uint8_t)((len >> 8) & 0xFFu);
    f[4] = (uint8_t)(crc & 0xFFu); f[5] = (uint8_t)((crc >> 8) & 0xFFu);
    f[6] = (uint8_t)((crc >> 16) & 0xFFu); f[7] = (uint8_t)((crc >> 24) & 0xFFu);
    tx(f);
}

static void do_begin2(uint8_t kind, uint32_t len)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_BEGIN2; f[1] = kind;
    f[2] = (uint8_t)(len & 0xFFu); f[3] = (uint8_t)((len >> 8) & 0xFFu);
    f[4] = (uint8_t)((len >> 16) & 0xFFu); f[5] = (uint8_t)((len >> 24) & 0xFFu);
    tx(f);
}

static void do_data(uint8_t seq, uint8_t fill)
{
    uint8_t f[8];
    int k;
    f[0] = OP_DATA; f[1] = seq;
    for (k = 2; k < 8; k++) f[k] = fill;
    tx(f);
}

static void do_end(uint8_t sid)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_END; f[6] = sid;
    tx(f);
}

static void do_apply(uint8_t sid)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_APPLY; f[1] = 1; f[7] = sid;
    tx(f);
}

static void do_abort(uint8_t sid)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_ABORT; f[1] = sid;
    tx(f);
}

static void do_arm(void)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_ARM;
    tx(f);
}

static void do_ping(uint32_t tag)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_PING;
    f[1] = (uint8_t)(tag & 0xFFu);  f[2] = (uint8_t)((tag >> 8) & 0xFFu);
    f[3] = (uint8_t)((tag >> 16) & 0xFFu); f[4] = (uint8_t)((tag >> 24) & 0xFFu);
    tx(f);
}

static void do_progress(uint32_t tag)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_PROGRESS;
    f[1] = (uint8_t)(tag & 0xFFu);  f[2] = (uint8_t)((tag >> 8) & 0xFFu);
    f[3] = (uint8_t)((tag >> 16) & 0xFFu); f[4] = (uint8_t)((tag >> 24) & 0xFFu);
    tx(f);
}

static void do_read(uint8_t kind, uint8_t idx, uint32_t off, uint16_t len)
{
    uint8_t f[8];
    f[0] = OP_READ; f[1] = kind; f[2] = idx;
    f[3] = (uint8_t)((off >> 16) & 0xFFu); f[4] = (uint8_t)((off >> 8) & 0xFFu);
    f[5] = (uint8_t)(off & 0xFFu);
    f[6] = (uint8_t)(len & 0xFFu); f[7] = (uint8_t)((len >> 8) & 0xFFu);
    tx(f);
}

/* the V4.3 identity block: d2 = opcode, d3 = floor_base, d4..d7 = UID tag LE */
static int ident_ok(const uint8_t *d, uint8_t op)
{
    uint32_t t = our_tag();
    return d[2] == op && d[3] == (uint8_t)(floor_base & 0x3Fu) &&
           d[4] == (uint8_t)(t & 0xFFu) && d[5] == (uint8_t)((t >> 8) & 0xFFu) &&
           d[6] == (uint8_t)((t >> 16) & 0xFFu) && d[7] == (uint8_t)((t >> 24) & 0xFFu);
}

/* a clean node, model state reset */
static void fresh(void)
{
    m_upOn = 0; m_upLen = 0; m_upWritten = 0; m_upFill = 0; m_upKind = 0; m_upIdx = 0;
    m_beginRc = 0; m_dataRc = 0; m_endRc = 0;
    m_aborts = 0; m_ends = 0; m_dataCalls = 0; m_beginCalls = 0;
    m_genFail = 0;
    m_rate = 500;
    memset(m_objLen, 0, sizeof m_objLen);
    msTimer = 1000;
    uart_feed((const uint8_t *)"", 0);
    ring_reset();
    /* PROTO_Init clears the session and the scene.  It does NOT clear the transfer state
       (s_xferOn / s_xferCan / s_gapGate ...): every test below closes the transfer it opens. */
    PROTO_Init();
    out_reset();
}

static uint16_t g_gen = 0;
static uint16_t next_gen(void) { g_gen++; if (g_gen == 0) g_gen = 1; return g_gen; }

/* TARGET (own tag) + both UID halves -> SES_ACCEPT; 1 on success */
static int open_session(uint8_t sid, uint16_t gen)
{
    const uint8_t *a;

    do_target(our_tag(), sid, gen);
    a = out_last(0);
    if (nout < 1 || a[0] != STS_SESSION || a[1] != SES_UID)
        return 0;
    do_uid(OP_UID_LO, sid);
    do_uid(OP_UID_HI, sid);
    a = out_last(0);
    return (a[0] == STS_SESSION && a[1] == SES_ACCEPT) ? 1 : 0;
}

/* ================================================================================================ */
/* 1. identity block on ACK / NAK / 0x8B; the deferred session answer's opcode                     */
/* ================================================================================================ */
static void t_identity(void)
{
    const uint8_t *a;
    unsigned n0;

    fresh();
    floor_base = 5;                         /* d3 must be the floor - not zero */

    do_target(our_tag(), 9, next_gen());
    a = out_last(0);
    check(nout == 1 && a[0] == STS_SESSION && a[1] == SES_UID, "I1 TARGET(own tag) -> 8B 01");
    check(ident_ok(a, OP_TARGET), "I2 0x8B TARGET answer: d2=0x0B, d3=floor(5), d4..d7=tag");

    do_uid(OP_UID_LO, 9);
    check(nout == 1, "I3 a lone UID half is silent");
    do_uid(OP_UID_HI, 9);
    a = out_last(0);
    check(a[0] == STS_SESSION && a[1] == SES_ACCEPT, "I4 UID pair complete -> SES_ACCEPT");
    check(ident_ok(a, OP_UID_HI), "I5 SES_ACCEPT names the completing half: d2=0x0D (HI was second)");

    do_begin(1, 12, 0x11223344u);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0, "I6 BEGIN -> ACK 0 detail 0");
    check(ident_ok(a, OP_BEGIN), "I7 BEGIN ACK identity: d2=0x02");

    n0 = nout;
    do_data(0, 0xA5);
    check(nout == n0, "I8 DATA 0 is answered nothing (below the 64-frame ack)");

    do_end(0x7E);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_BAD_SESSION, "I9 END with a wrong sid -> NAK 11");
    check(ident_ok(a, OP_END), "I10 NAK identity: d2=0x04 (OP_END)");

    do_end(9);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0, "I11 END correct sid -> ACK 0 (committed)");
    check(ident_ok(a, OP_END), "I12 END ACK identity: d2=0x04");

    do_apply(9);
    a = out_last(0);
    check(a[0] == 0 && ident_ok(a, OP_APPLY), "I13 APPLY ACK identity: d2=0x05");

    do_begin(1, 12, 0x11223344u);           /* a fresh transfer for ARM / ABORT */
    do_arm();
    a = out_last(0);
    check(a[0] == 0 && ident_ok(a, OP_ARM), "I14 ARM ACK identity: d2=0x0A");
    do_abort(9);
    a = out_last(0);
    check(a[0] == 0 && ident_ok(a, OP_ABORT), "I15 ABORT ACK identity: d2=0x07");

    /* the other order: UID_HI first -> the completing half is 0x0C */
    do_target(our_tag(), 10, next_gen());
    do_uid(OP_UID_HI, 10);
    do_uid(OP_UID_LO, 10);
    a = out_last(0);
    check(a[0] == STS_SESSION && a[1] == SES_ACCEPT && ident_ok(a, OP_UID_LO),
          "I16 the completing half is 0x0C when UID_LO was second");

    do_target(our_tag(), 11, next_gen());
    do_uid(OP_UID_LO, 11);
    do_uid(OP_UID_HI, 11);
    a = out_last(0);
    check(a[0] == STS_SESSION && a[1] == SES_ACCEPT && ident_ok(a, OP_UID_HI),
          "I17 the completing half is 0x0D when UID_HI was second");
}

/* ================================================================================================ */
/* 2. the DATA ack / duplicate ack carry OP_DATA; the 64-frame cadence is unchanged                */
/* ================================================================================================ */
static void t_data_ack(void)
{
    const uint8_t *a;
    unsigned n0;
    int i;

    fresh();
    check(open_session(3, next_gen()), "D1 session open");
    do_begin(2, (uint16_t)(64u * 6u), 0x01020304u);
    n0 = nout;
    for (i = 0; i < 63; i++)
        do_data((uint8_t)i, (uint8_t)i);
    check(nout == n0, "D2 63 accepted frames -> no periodic ack");
    do_data(63, 63);
    check(nout == n0 + 1, "D3 the 64th accepted frame -> exactly one ack");
    a = out_last(0);
    check(a[0] == 0 && a[1] == 64, "D4 ack detail = 64 (the next sequence)");
    check(ident_ok(a, OP_DATA), "D5 DATA ack identity: d2=0x03");

    do_data(63, 63);                        /* duplicate, gate off */
    a = out_last(0);
    check(a[0] == 0 && a[1] == 64 && ident_ok(a, OP_DATA), "D6 duplicate frame -> ack(0,64), d2=0x03");
    check(m_dataCalls == 64, "D7 the duplicate was not stored (64 STORE_Data calls for 64 frames)");

    do_end(3);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_END), "D8 END after 64 frames: committed, d2=0x04");

    do_data(0, 0);                          /* the transfer is closed now */
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7 && ident_ok(a, OP_DATA), "D9 DATA into a closed transfer -> NAK 7, d2=0x03");

    do_begin(1, 6, 0);                      /* keep the transfer state clean for the next test */
    do_abort(3);
}

/* ================================================================================================ */
/* 3. PROGRESS: payload unchanged (d7 = 0), session / tag gating, storage is read-only            */
/* ================================================================================================ */
static void t_progress(void)
{
    const uint8_t *a;
    uint8_t f[8];
    unsigned n0, dc, wr;

    fresh();
    floor_base = 5;                         /* an identity block would put 5 into d3 */
    do_progress(0);
    check(nout == 0, "P1 no session, broadcast PROGRESS -> silent");
    do_progress(our_tag());
    check(nout == 0, "P2 no session, targeted PROGRESS -> silent");
    do_progress(0x11223344u);
    check(nout == 0, "P3 no session, foreign tag -> silent");

    memset(f, 0, sizeof f); f[0] = OP_PROGRESS;      /* serial: unchanged, answered without a session */
    tx_serial(f);
    a = out_last(0);
    check(nout == 1 && a[0] == 5, "P4 serial broadcast PROGRESS is answered (no session concept)");
    check(a[2] == 0 && a[3] == 0 && a[4] == 0 && a[5] == 0 && a[6] == 0 && a[7] == 0,
          "P5 PROGRESS with nothing open: uploaded 0, open 0, d7 = 0");

    check(open_session(4, next_gen()), "P6 session open");

    do_progress(0);                         /* broadcast while the session is alive */
    a = out_last(0);
    check(a[0] == 5 && a[1] == 0 && a[6] == 0 && a[7] == 0,
          "P7 broadcast PROGRESS answered with a live session: open 0, d7 = 0");
    n0 = nout;
    do_progress(our_tag());
    check(nout == n0 + 1 && out_last(0)[0] == 5, "P8 targeted PROGRESS (own tag) answered with a live session");
    n0 = nout;
    do_progress(our_tag() ^ 0x00FF00FFu);
    check(nout == n0, "P9 targeted PROGRESS with a foreign tag -> silent");

    do_begin(1, 36, 0x0A0B0C0Du);
    {   int i;
        for (i = 0; i < 6; i++)                 /* 36 bytes: STORE_Begin on frame 0, six frames stored */
            do_data((uint8_t)i, (uint8_t)i);
    }
    dc = m_dataCalls;
    wr = m_upWritten;

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == 5, "P10 PROGRESS answered while the upload is open");
    check(a[2] == 36 && a[3] == 0 && a[4] == 0 && a[5] == 0,
          "P11 uploaded = 36 LE in d2..d5 (payload unchanged)");
    check(a[6] == 1, "P12 open = 1 in d6");
    check(a[7] == 0, "P13 d7 = 0 (no identity field in status 5)");
    check(a[3] != floor_base, "P14 the status-5 frame is NOT the identity layout (d3 is not the floor)");
    check(m_dataCalls == dc && m_upWritten == wr, "P15 PROGRESS did not touch the upload storage");
    check(m_aborts == 0 && m_ends == 0, "P16 PROGRESS neither aborted nor ended the transfer");

    /* the gate is armed now (a transfer was open): a duplicate frame is NAK 9, not ack(0, want) */
    do_data(5, 5);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 9 && ident_ok(a, OP_DATA), "P17 gate armed: duplicate DATA -> NAK 9, d2=0x03");

    n0 = nout;
    do_progress(0x11223344u);
    check(nout == n0, "P18 foreign-tag PROGRESS is silent");

    do_abort(4);
}

/* ================================================================================================ */
/* 4. targeted PING; the IDENT payload is untouched                                               */
/* ================================================================================================ */
static void t_ping(void)
{
    const uint8_t *a;
    uint8_t f[8];

    fresh();
    do_ping(0);                              /* legacy broadcast */
    a = out_last(0);
    check(nout == 1 && a[0] == 2, "G1 broadcast PING (tag 0) -> IDENT");
    check(outq[0].id == ID_DOWN, "G2 the IDENT is on 0x2A1");

    do_ping(our_tag());                      /* targeted, own tag */
    check(nout == 2 && out_last(0)[0] == 2, "G3 targeted PING (own tag) -> IDENT");

    do_ping(our_tag() ^ 0x00FF00FFu);        /* another board's tag */
    check(nout == 2, "G4 targeted PING (foreign tag) -> silence");

    /* IDENT keeps its own payload: d2 = model 1, d3 = APP_VERSION_MINOR - NOT an identity block */
    floor_base = (uint8_t)((APP_VERSION_MINOR == 6) ? 7 : 6);   /* must differ from the version byte (V4.6 = 6) */
    do_ping(0);
    a = out_last(0);
    check(a[0] == 2 && a[2] == 1 && a[3] == (uint8_t)APP_VERSION_MINOR,
          "G5 IDENT payload unchanged: d2 = model 1, d3 = APP_VERSION_MINOR");
    check(a[3] != floor_base, "G6 IDENT is not an identity block (d3 is the version, not the floor)");

    /* the tag rule is CAN-only: a serial PING is answered whatever d1..d4 say */
    memset(f, 0, sizeof f); f[0] = OP_PING; f[1] = 0xFF; f[2] = 0xFF; f[3] = 0xFF; f[4] = 0xFF;
    tx_serial(f);
    check(out_last(0)[0] == 2, "G7 serial PING answered regardless of d1..d4 (CAN-only rule)");
}

/* ================================================================================================ */
/* 5. S1: a CAN node that holds no session is SILENT for every upload opcode                       */
/* ================================================================================================ */
static void t_s1_silence(void)
{
    uint8_t f[8];
    unsigned n0;

    fresh();
    n0 = nout;
    do_begin(1, 12, 0);   check(nout == n0, "S1 BEGIN is silent without a session");
    do_begin2(1, 12);     check(nout == n0, "S2 BEGIN2 is silent without a session");
    do_data(0, 0);        check(nout == n0, "S3 DATA is silent without a session");
    do_end(1);            check(nout == n0, "S4 END is silent without a session");
    do_apply(1);          check(nout == n0, "S5 APPLY is silent without a session");
    do_read(3, 0, 0, 1);  check(nout == n0, "S6 READ is silent without a session");
    do_abort(1);          check(nout == n0, "S7 ABORT is silent without a session");
    do_arm();             check(nout == n0, "S8 ARM is silent without a session");
    memset(f, 0, sizeof f); f[0] = 0x7F;
    tx(f);                check(nout == n0, "S9 an unknown opcode is silent without a session");
    do_target(our_tag() ^ 1u, 5, next_gen());
    check(nout == n0, "S10 a foreign TARGET is silent (unchanged)");
    do_uid(OP_UID_LO, 5);
    check(nout == n0, "S11 a UID half with no pending session is silent (unchanged)");

    do_ping(0);
    check(nout == n0 + 1 && out_last(0)[0] == 2, "S12 PING still answers without a session (its purpose)");

    /* the same frames from the addressed node - a live session - ARE answered */
    check(open_session(5, next_gen()), "S13 session open");
    n0 = nout;
    do_begin(1, 12, 0);
    check(nout == n0 + 1 && out_last(0)[0] == 0 && ident_ok(out_last(0), OP_BEGIN),
          "S14 BEGIN is answered once the session exists");
    n0 = nout;
    do_end(5);                               /* no DATA yet: the store was never opened -> NAK 7 */
    check(nout == n0 + 1 && out_last(0)[0] == 1 && out_last(0)[1] == 7 &&
          ident_ok(out_last(0), OP_END), "S15 END is answered (NAK 7: no upload open), d2=0x04");
    do_abort(5);
}

/* ================================================================================================ */
/* 6. TARGET matching and the E1 hand-over                                                         */
/* ================================================================================================ */
static void t_target_e1(void)
{
    const uint8_t *a;
    uint8_t f[8];
    unsigned n0;
    uint16_t gen, g2;

    /* --- matching TARGET answered, foreign TARGET silent ------------------------------------- */
    fresh();
    gen = next_gen();
    do_target(our_tag(), 7, gen);
    a = out_last(0);
    check(nout == 1 && a[0] == STS_SESSION && a[1] == SES_UID, "T1 TARGET with my tag -> 8B 01");
    n0 = nout;
    do_target(our_tag() ^ 1u, 7, (uint16_t)(gen + 1u));
    check(nout == n0, "T2 TARGET with another tag -> silent");

    /* --- E1: a valid foreign TARGET drops the session and its CAN transfer -------------------- */
    fresh();
    gen = next_gen();
    check(open_session(7, gen), "E1 session open");
    do_begin(1, 12, 0);
    do_data(0, 0x11);
    check(m_upOn == 1, "E2 the upload is open in the store");
    n0 = nout;
    do_target(our_tag() ^ 0x0000FFFFu, 5, (uint16_t)(gen + 3u));
    check(nout == n0, "E3 a foreign TARGET is never answered");
    check(m_upOn == 0 && m_aborts == 1, "E4 E1: the CAN-owned transfer was aborted");
    n0 = nout;
    do_begin(1, 12, 0);
    check(nout == n0, "E5 after the hand-over this node has no session (BEGIN silent)");

    /* --- E1: a STALE (or equal) foreign generation drops nothing ------------------------------- */
    fresh();
    gen = next_gen();
    check(open_session(7, gen), "E6 session open");
    n0 = nout;
    do_target(our_tag() ^ 0x0000FFFFu, 5, gen);                    /* equal: not newer */
    do_target(our_tag() ^ 0x0000FFFFu, 5, (uint16_t)(gen - 1u));   /* older */
    check(nout == n0, "E7 stale foreign TARGETs are silent");
    do_begin(1, 12, 0);
    check(out_last(0)[0] == 0 && ident_ok(out_last(0), OP_BEGIN),
          "E8 the session survived both stale foreign TARGETs");
    do_abort(7);

    /* --- E1: invalid foreign TARGETs (sid 0, gen 0, wrong rate) drop nothing -------------------- */
    fresh();
    gen = next_gen();
    check(open_session(7, gen), "E9 session open");
    do_target(our_tag() ^ 0x0000FFFFu, 0, (uint16_t)(gen + 5u));    /* sid 0: reserved   */
    do_target(our_tag() ^ 0x0000FFFFu, 5, 0);                       /* gen 0: not usable */
    m_rate = 250;                                                   /* wrong link rate   */
    do_target(our_tag() ^ 0x0000FFFFu, 5, (uint16_t)(gen + 6u));
    m_rate = 500;
    do_begin(1, 12, 0);
    check(out_last(0)[0] == 0 && ident_ok(out_last(0), OP_BEGIN),
          "E10 sid 0 / gen 0 / wrong rate: the session survived");
    do_abort(7);

    /* --- E1 never changes s_lastGen ------------------------------------------------------------- */
    fresh();
    gen = next_gen();
    check(open_session(7, gen), "E11 session open (s_lastGen == gen)");
    do_target(our_tag() ^ 0x0000FFFFu, 5, (uint16_t)(gen + 5u));    /* valid -> drops */
    g2 = next_gen();                                                /* = gen + 1, and tracked */
    check((uint16_t)(g2 - gen) == 1u, "E12a the next generation is one ahead");
    do_target(our_tag(), 8, g2);                                    /* must still be newer */
    a = out_last(0);
    check(a[0] == STS_SESSION && a[1] == SES_UID,
          "E12 the foreign TARGET did not advance s_lastGen (gen+1 is accepted)");
    do_uid(OP_UID_LO, 8);
    do_uid(OP_UID_HI, 8);
    check(out_last(0)[1] == SES_ACCEPT, "E13 and the session opens");
    do_target(our_tag() ^ 0x0000FFFFu, 5, (uint16_t)(gen + 5u));    /* now newer than gen+1 */
    n0 = nout;
    do_begin(1, 12, 0);
    check(nout == n0, "E14 a foreign TARGET that is newer again does drop the session");

    /* --- E1 is CAN-only: a serial TARGET for another node leaves the session alone ------------- */
    fresh();
    gen = next_gen();
    check(open_session(7, gen), "E15 session open");
    memset(f, 0, sizeof f);
    f[0] = OP_TARGET; f[1] = 0xFF; f[2] = 0xFF; f[3] = 0xFF; f[4] = 0xFF;   /* a foreign tag */
    f[5] = 5; f[6] = (uint8_t)((gen + 9u) & 0xFFu); f[7] = (uint8_t)((gen + 9u) >> 8);
    n0 = nout;
    tx_serial(f);
    check(nout == n0, "E16 a serial foreign TARGET is silent (unchanged)");
    do_begin(1, 12, 0);
    check(out_last(0)[0] == 0 && ident_ok(out_last(0), OP_BEGIN),
          "E17 the serial foreign TARGET left the CAN session alone (E1 is CAN-only)");
    do_abort(7);
}

/* ================================================================================================ */
/* 7. an ID_UP frame with DLC != 8 is rejected before any payload byte is read                    */
/* ================================================================================================ */
static void t_dlc(void)
{
    uint8_t f[8];
    unsigned n0;
    int dlc;

    fresh();
    check(open_session(2, next_gen()), "L1 session open");
    do_begin(1, 12, 0);                      /* BEGIN clears the V4.2 refusal counter ...            */
    do_abort(2);                             /* ... and ABORT keeps the transfer state clean         */

    memset(f, 0, sizeof f);
    f[0] = OP_BEGIN; f[1] = 1; f[2] = 12; f[3] = 0;      /* a VALID BEGIN if all 8 bytes were read */
    for (dlc = 0; dlc < 8; dlc++)
    {
        n0 = nout;
        tx_dlc(f, (uint8_t)dlc);
        check(nout == n0, "L2 a BEGIN frame with DLC < 8 is rejected (silent, no state change)");
    }
    /* the truncated frames did nothing: no transfer is pending, so a DATA is refused as "not open" */
    do_data(0, 0);
    check(out_last(0)[0] == 1 && out_last(0)[1] == 7 && ident_ok(out_last(0), OP_DATA),
          "L3 the short BEGIN frames had no effect (DATA -> NAK 7)");
    /* the same frame with DLC 8 is accepted */
    do_begin(1, 12, 0);
    check(out_last(0)[0] == 0 && ident_ok(out_last(0), OP_BEGIN), "L4 DLC 8: the same BEGIN is accepted");
    do_abort(2);
}

/* ================================================================================================ */
/* 8. the serial (UART / Mini-USB) carrier keeps its old answers                                  */
/* ================================================================================================ */
static void t_serial(void)
{
    const uint8_t *a;
    uint8_t f[8];

    fresh();
    memset(f, 0, sizeof f);
    f[0] = OP_BEGIN; f[1] = 1; f[2] = 12; f[3] = 0;
    tx_serial(f);
    a = out_last(0);
    check(nout == 1 && a[0] == 1 && a[1] == NAK_NO_SESSION,
          "U1 serial BEGIN without a session -> NAK 10 (unchanged)");
    check(ident_ok(a, OP_BEGIN), "U2 ... and the NAK carries the identity block (d2=0x02)");

    memset(f, 0, sizeof f); f[0] = OP_DATA; f[1] = 0;
    tx_serial(f); tx_serial(f); tx_serial(f);
    check(nout == 4, "U3 serial DATA without a transfer: every frame answered (no CAN rate limit)");
    check(out_last(0)[0] == 1 && out_last(0)[1] == 7, "U4 ... with NAK 7");

    memset(f, 0, sizeof f); f[0] = 0x7F;
    tx_serial(f);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 1 && ident_ok(a, 0x7F), "U5 serial unknown opcode -> NAK 1 naming 0x7F");
}

/* ================================================================================================ */
/* 9. an unknown opcode in session answers with the opcode it received                             */
/* ================================================================================================ */
static void t_unknown_op(void)
{
    const uint8_t *a;
    uint8_t f[8];

    fresh();
    check(open_session(2, next_gen()), "X1 session open");
    memset(f, 0, sizeof f); f[0] = 0x7F;
    tx(f);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 1, "X2 unknown opcode with a session -> NAK 1");
    check(ident_ok(a, 0x7F), "X3 NAK 1 names the opcode it received (d2=0x7F)");
    memset(f, 0, sizeof f); f[0] = 0x3C;
    tx(f);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 1 && ident_ok(a, 0x3C), "X4 d2 follows the received opcode (0x3C)");
}

/* ================================================================================================ */
/* 10. the deferred READ answer names OP_READ; the data frames keep their format                   */
/* ================================================================================================ */
static void t_read(void)
{
    const uint8_t *a;
    unsigned n0, i, n3;

    fresh();
    check(open_session(3, next_gen()), "Q1 session open");
    m_objLen[3][0] = 32;                     /* one 32-byte MAP1 object */
    n0 = nout;
    do_read(3, 0, 0, 32);
    n3 = 0;
    for (i = n0; i < nout; i++)
        if (outq[i].d[0] == 3) n3++;
    check(n3 == 6, "Q2 READ answered with 6 status-3 data frames (format unchanged)");
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0, "Q3 READ ends with ack(0,0)");
    check(ident_ok(a, OP_READ), "Q4 the deferred READ completion names OP_READ (d2=0x06)");
    n0 = nout;
    PROTO_PollCan();
    check(nout == n0, "Q5 a finished READ sends nothing on a later poll");
    do_read(3, 0, 0, 33);                    /* one byte past the object */
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7 && ident_ok(a, OP_READ), "Q6 invalid range -> NAK 7, d2=0x06");
}

/* ================================================================================================ */
/* 11. OP_BEGIN2 clears the gap gate                                                               */
/* ================================================================================================ */
static void t_begin2_gate(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(6, next_gen()), "B1 session open");
    do_begin(1, 12, 0);                      /* OP_BEGIN clears the gate (unchanged) */
    do_data(0, 1);
    do_progress(our_tag());                  /* arms the gate: the upload is open */
    a = out_last(0);
    check(a[0] == 5 && a[6] == 1, "B2 PROGRESS armed the gate with the upload open");
    do_data(0, 1);                           /* duplicate while the gate is armed */
    a = out_last(0);
    check(a[0] == 1 && a[1] == 9, "B3 armed gate: duplicate DATA -> NAK 9 (not an ack)");
    do_abort(6);                             /* the transfer goes; the gate would stay armed ... */
    do_begin2(1, 12);                        /* ... V4.3: BEGIN2 clears s_gapGate */
    do_data(0, 1);
    do_data(0, 1);                           /* the same duplicate now */
    a = out_last(0);
    check(a[0] == 0 && a[1] == 1 && ident_ok(a, OP_DATA),
          "B4 after BEGIN2 the gate is off: duplicate DATA -> ack(0,1)");
    do_abort(6);
}

/* ================================================================================================ */
/* 12. regression: the single-node flow, the gap gate, the expiry                                  */
/* ================================================================================================ */
static void t_regression(void)
{
    const uint8_t *a;
    unsigned n0;

    fresh();
    check(open_session(9, next_gen()), "R1 TARGET -> UID -> SES_ACCEPT");
    do_begin(1, 18, 0xAABBCCDDu);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_BEGIN), "R2 BEGIN acked, d2=0x02");
    do_data(0, 1);
    do_data(1, 2);
    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == 5 && a[2] == 12 && a[6] == 1 && a[7] == 0, "R3 PROGRESS: uploaded 12, open 1, d7 0");
    do_data(2, 3);
    do_end(9);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_END), "R4 END committed, d2=0x04");
    do_apply(9);
    a = out_last(0);
    check(a[0] == 0 && ident_ok(a, OP_APPLY), "R5 APPLY acked, d2=0x05");

    /* gap gate: armed by PROGRESS in this transfer -> a gap is NAK 9 and nothing is appended */
    do_begin(1, 18, 0xAABBCCDDu);
    do_data(0, 1);
    do_progress(our_tag());
    n0 = nout;
    do_data(5, 9);
    a = out_last(0);
    check(nout == n0 + 1 && a[0] == 1 && a[1] == 9 && ident_ok(a, OP_DATA),
          "R6 armed gate: a gap -> NAK 9, d2=0x03");
    do_data(1, 2);
    check(m_upWritten == 12, "R7 the retransmitted frame is stored (no shift)");
    do_end(9);
    check(out_last(0)[0] == 0, "R8 END after the repaired stream commits");

    /* session expiry: the 5 s window of silence drops the session and aborts its transfer.
       NOTE ON WHAT THIS CAN AND CANNOT PROVE.  s_gapGate is a file-static flag with no wire-visible
       echo, so no black-box test can read it: the V4.3 rule "an expiry does NOT clear the gate"
       (§4.2.1) is asserted in tests/session_data_model.js, where the flag is model state.  What IS
       observable here - and what these checks cover - is that the gate cannot be used against a later
       transfer: the expiry closes the CAN-owned transfer, nothing is answered without a new session,
       and the next BEGIN and the next BEGIN2 each start with the gate cleared. */
    do_begin(1, 12, 0);
    do_data(0, 7);
    check(m_upOn == 1, "R9 the upload is open before the expiry");
    do_progress(our_tag());                  /* arms the gate in this transfer ... */
    do_data(0, 7);                           /* ... so the duplicate is refused, not acked */
    a = out_last(0);
    check(a[0] == 1 && a[1] == 9 && ident_ok(a, OP_DATA),
          "R9b the gate was armed before the expiry (duplicate -> NAK 9, d2=0x03)");
    msTimer += 6001;
    PROTO_PollCan();
    check(m_upOn == 0 && m_aborts >= 1, "R10 the expiry aborted the CAN transfer it owned");
    n0 = nout;
    do_begin(1, 12, 0);
    do_data(0, 0);
    check(nout == n0, "R11 after the expiry BEGIN and DATA are silent (no session, no transfer)");

    check(open_session(9, next_gen()), "R12 a new session opens after the expiry");
    do_begin(1, 12, 0);                      /* the gate must be OFF from here on */
    do_data(0, 1);
    n0 = nout;
    do_data(0, 1);                           /* duplicate: an ack if the gate is off, NAK 9 if not */
    a = out_last(0);
    check(nout == n0 + 1 && a[0] == 0 && a[1] == 1 && ident_ok(a, OP_DATA),
          "R13 a new BEGIN starts with the gate cleared (duplicate -> ack(0,1), never NAK 9)");
    do_abort(9);

    do_begin2(1, 12);                        /* and so does BEGIN2 */
    do_data(0, 1);
    do_data(0, 1);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 1 && ident_ok(a, OP_DATA),
          "R14 BEGIN2 starts with the gate cleared too (duplicate -> ack(0,1))");
    do_abort(9);
}

int main(void)
{
    printf("proto_v43_test -- V4.3 identity / silence / hand-over / DLC, real proto.c + ican_ring.c\n");
    printf("  version under test: V%d.%d\n", (int)APP_VERSION_MAJOR, (int)APP_VERSION_MINOR);

    t_identity();
    t_data_ack();
    t_progress();
    t_ping();
    t_s1_silence();
    t_target_e1();
    t_dlc();
    t_serial();
    t_unknown_op();
    t_read();
    t_begin2_gate();
    t_regression();

    printf("  %d checks, %d failure(s)\n", checks, failures);
    if (failures)
    {
        printf("RESULT: %d FAILED\n", failures);
        return 1;
    }
    printf("RESULT: all pass\n");
    return 0;
}


