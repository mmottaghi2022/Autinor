//
//  proto_v46_test.c -- the V4.6 batch protocol (temporary SID, TARGET_SID, slotted broadcast answers,
//  OP_BATCH) PLUS every V4.4 case of proto_v44_test.c as regression, driven through the REAL
//  proto.c + ican_ring.c.
//
//  V4.6 cases (see work\v46\V46_SHORT_ID_HANDSHAKE_MILESTONE.md):
//    W1  SID_LO/SID_HI/SID_SET with the complete 96-bit UID -> SID_ACK (SID + uid[0..3])
//    W2  wrong UID half / out-of-order / stage expiry -> silent, SID unchanged
//    W3  SID_SET 0 clears; SID > BATCH_MAX_NODES refused; SID_* ignored at 500 kbit/s
//    W4  TARGET_SID: session open in ONE frame; wrong SID silent; 100 kbit/s SES_NET; sid 0;
//        stale generation; ACCEPT only after PROTO_ServiceSession persisted the generation
//    W5  periodic DATA ACK after 64 accepted DATA frames (DATA_ACK_EVERY), sent in the SID slot
//    W6  DATA NAK is slotted too, and a pending NAK is sent before a pending periodic ACK
//    W7  END2 result (status 7/8) in the SID slot; byte for byte the V4.4 answer
//    W8  OP_BATCH ping/progress/status answers (STS_BATCH), round+token echoed, SID, st per op
//    W9  OP_BATCH: same (round, token) answered once; round 0 / unknown op / 100 kbit/s / no SID silent
//    W10 SID invalidation: APPLY, session expiry, reboot (PROTO_Init)
//    W11 no SID = V4.4/V4.5 behaviour unchanged: no slot, answers at once
//    W12 broadcast DATA: two identical DATA frames are accepted once each per node state, and the
//        ACK/NAK of a node with SID 1 is sent immediately (slot 0)
//
//  Built and run by tests/run-c-tests-qemu.ps1 (test name: proto_v44_test), on mps2-an385, like
//  proto_v43_test.c, whose structure this file follows:
//
//      ican_ring_push() -> ICAN_Pop() -> PROTO_PollCan() -> PROTO_OnFrame() -> handle_frame()
//          -> send_frame() -> ICAN_Send()   (every answer is captured, in order)
//
//  REAL: app/proto.c, app/ican_ring.c.   STUB: UART, USB, CFG, MAP, FONT, LAYOUT, LCD, MENU, NAND,
//  ICAN_Service/Pop (the ring stands in for ican.c) - and a small FUNCTIONAL model of STORE_* (upload
//  open / uploaded / end / abort), of the UID (a fixed 12-byte board) and of the persisted generation.
//
//  Cases: identified BEGIN2 + high-water, duplicate BEGIN2 no-op after DATA, same id different
//  kind/length, foreign ids, legacy BEGIN/BEGIN2(0)/END/ABORT/APPLY while locked, READ while locked,
//  PROGRESS status 6 vs status 5, END2 wrong id / id 0 / wrong session / success / duplicate / failed,
//  ABORT2 matching / wrong id / id 0, high-water across ABORT2+expiry+E1+TARGET, legacy transfers
//  unchanged, serial BEGIN2 with an id, the END2 answer echo, and "no refusal touches the store".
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

/* application globals */
volatile uint32_t msTimer;
uint8_t           floor_base;
Scene             g_scene;
uint32_t          g_core_hz   = 72000000UL;
uint32_t          g_apb2_hz   = 72000000UL;
uint16_t          LCD_W = 854, LCD_H = 480;
uint8_t           lcd_freeze, lcd_slow;
uint8_t           orientation, protocol, beeponfloor, active_mode, input_mode;
volatile uint8_t  g_grab;

/* every answer the protocol asks ICAN_Send() to put on the bus, in order */
#define MAX_OUT 512
static struct { uint16_t id; uint8_t d[8]; } outq[MAX_OUT];
static unsigned nout;

static void out_reset(void) { nout = 0; memset(outq, 0, sizeof outq); }
static const uint8_t *out_last(int back)
{
    static const uint8_t zero[8] = { 0 };
    if ((unsigned)(back + 1) > nout)
        return zero;
    return outq[nout - 1 - (unsigned)back].d;
}

/* receive queue: the REAL ican_ring.c */
static IcanRing g_ring;
static void ring_reset(void) { ican_ring_init(&g_ring); }

static uint8_t rx_push(uint16_t id, const uint8_t *data, uint8_t dlc)
{
    CanFrame f;
    memset(&f, 0, sizeof f);
    f.id = id;
    f.dlc = dlc;
    if (data && dlc) memcpy(f.data, data, dlc > 8 ? 8 : dlc);
    return ican_ring_push(&g_ring, &f);
}

void ICAN_Service(void) { }

uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc)
{
    CanFrame f;
    if (!ican_ring_pop(&g_ring, &f)) return 0;
    *id = f.id; *dlc = f.dlc;
    memcpy(data, f.data, 8);
    return 1;
}

void ICAN_Send(uint16_t id, const uint8_t data[8])
{
    if (nout < MAX_OUT) { outq[nout].id = id; memcpy(outq[nout].d, data, 8); nout++; }
    else nout++;
}

/* the UID of this board */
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

/* persisted generation, link rate, ican.c surface */
static uint16_t m_genStored;
static int      m_genFail;
static uint16_t m_rate = 500;

uint16_t CFG_GenGet(void)                    { return m_genStored; }
int      CFG_SetGen(uint16_t g)              { if (m_genFail) return 1; m_genStored = g; return 0; }
void     CFG_Load(void)                      { }
int      CFG_Save(void)                      { return 0; }
void     CFG_SetScene(uint8_t c, uint8_t a, uint8_t o) { (void)c; (void)a; (void)o; }

/* V4.6b: the rate switch can fail (bxCAN enters init mode only after 11 recessive bits - a busy or
   error-flagged bus misses the 20 ms wait).  m_rateFail fails the next N calls, m_rateApply makes a
   successful call really change m_rate (only the W12 test sets it, so no other test is affected). */
static int      m_rateFail;
static int      m_rateApply;
static unsigned m_rateCalls;

uint16_t ICAN_Rate(void)                     { return m_rate; }
uint8_t  ICAN_SetRate(uint16_t k)
{
    m_rateCalls++;
    if (m_rateFail > 0) { m_rateFail--; return 0; }
    if (m_rateApply) m_rate = k;
    return 1;
}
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

/* FUNCTIONAL STORE model: enough of store.c for BEGIN2/DATA/END2/PROGRESS/READ to behave */
static int      m_upOn;
static uint32_t m_upLen, m_upWritten, m_upFill;
static uint8_t  m_upKind, m_upIdx;
static int      m_beginRc, m_dataRc, m_endRc;
static unsigned m_aborts, m_ends, m_dataCalls, m_beginCalls;
static uint32_t m_objLen[7][4];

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
    if (!m_upOn) return 7;                        /* store.c:762 - nothing open */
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

/* UART carrier feed, USB and the display stubs */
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
uint8_t  MAP_Design(void)                         { return 0; }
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

/* checks and frame helpers */
static int checks, failures;

static void check(int cond, const char *what)
{
    checks++;
    if (!cond) { failures++; printf("  FAIL: %s\n", what); }
}

static void tx(const uint8_t f[8])
{
    (void)rx_push(ID_UP, f, 8);
    PROTO_PollCan();
}

static void tx_serial(const uint8_t f[8])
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

/* BEGIN2 with an explicit attempt id (0 = legacy) */
static void do_begin2_id(uint8_t kind, uint32_t len, uint16_t att)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_BEGIN2; f[1] = kind;
    f[2] = (uint8_t)(len & 0xFFu); f[3] = (uint8_t)((len >> 8) & 0xFFu);
    f[4] = (uint8_t)((len >> 16) & 0xFFu); f[5] = (uint8_t)((len >> 24) & 0xFFu);
    f[6] = (uint8_t)(att & 0xFFu); f[7] = (uint8_t)((att >> 8) & 0xFFu);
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

/* END2: d1..d4 CRC-32 LE, d5..d6 attempt id LE, d7 session id */
static void do_end2(uint16_t att, uint8_t sid, uint32_t crc)
{
    uint8_t f[8];
    f[0] = OP_END2;
    f[1] = (uint8_t)(crc & 0xFFu);         f[2] = (uint8_t)((crc >> 8) & 0xFFu);
    f[3] = (uint8_t)((crc >> 16) & 0xFFu); f[4] = (uint8_t)((crc >> 24) & 0xFFu);
    f[5] = (uint8_t)(att & 0xFFu);         f[6] = (uint8_t)((att >> 8) & 0xFFu);
    f[7] = sid;
    tx(f);
}

/* ABORT2: d1..d2 attempt id LE, d3 session id */
static void do_abort2(uint16_t att, uint8_t sid)
{
    uint8_t f[8];
    memset(f, 0, sizeof f);
    f[0] = OP_ABORT2;
    f[1] = (uint8_t)(att & 0xFFu); f[2] = (uint8_t)((att >> 8) & 0xFFu);
    f[3] = sid;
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

/* END2 answer: d0 = 7 (ok) / 8 (fail), d1/d2 = attempt id LE, d3 = code, d4..d7 = tag LE */
static int end2_ok(const uint8_t *d, uint16_t att)
{
    uint32_t t = our_tag();
    return d[0] == STS_END2_OK && d[1] == (uint8_t)(att & 0xFFu) &&
           d[2] == (uint8_t)((att >> 8) & 0xFFu) && d[3] == 0 &&
           d[4] == (uint8_t)(t & 0xFFu) && d[5] == (uint8_t)((t >> 8) & 0xFFu) &&
           d[6] == (uint8_t)((t >> 16) & 0xFFu) && d[7] == (uint8_t)((t >> 24) & 0xFFu);
}

static int end2_fail(const uint8_t *d, uint16_t att, uint8_t code)
{
    uint32_t t = our_tag();
    return d[0] == STS_END2_FAIL && d[1] == (uint8_t)(att & 0xFFu) &&
           d[2] == (uint8_t)((att >> 8) & 0xFFu) && d[3] == code &&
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
    /* PROTO_Init clears the session, the scene, the transfer state and the V4.4 attempt state
       (s_attId / s_attHigh / s_attFailed) - a boot has none of them. */
    PROTO_Init();
    out_reset();
}

static uint16_t g_gen = 0;
static uint16_t next_gen(void) { g_gen++; if (g_gen == 0) g_gen = 1; return g_gen; }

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

/* what a refusal must not have changed: store state, uploaded bytes, store call counts */
static struct { uint32_t uploaded; int open; unsigned aborts, ends, begins, datas; } snap;

static void snap_take(void)
{
    snap.uploaded = STORE_Uploaded();
    snap.open     = (int)STORE_UploadOpen();
    snap.aborts   = m_aborts;
    snap.ends     = m_ends;
    snap.begins   = m_beginCalls;
    snap.datas    = m_dataCalls;
}

static int snap_same(void)
{
    return STORE_Uploaded() == snap.uploaded && (int)STORE_UploadOpen() == snap.open &&
           m_aborts == snap.aborts && m_ends == snap.ends &&
           m_beginCalls == snap.begins && m_dataCalls == snap.datas;
}

/* ================================================================================================ */
/* 1. identified BEGIN2, the high-water, PROGRESS status 6                                          */
/* ================================================================================================ */
static void t_begin2_accept(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "A1 session open");

    do_begin2_id(1, 120, 100);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_BEGIN2),
          "A2 identified BEGIN2 -> ACK 0 with the V4.3 identity block (d2=0x08)");
    check(STORE_UploadOpen() == 0, "A3 BEGIN2 alone opens no store (the store opens on the first DATA)");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS_ID, "A4 PROGRESS while an identified attempt is open -> status 6");
    check(a[1] == 100 && a[7] == 0, "A5 status 6 carries the id low in d1 and high in d7");
    check(a[2] == 0 && a[3] == 0 && a[4] == 0 && a[5] == 0, "A6 uploaded = 0 before DATA");
    check(a[6] == 0, "A7 open = 0 before DATA");

    do_data(0, 0x11);
    check(STORE_Uploaded() == 6, "A8 the first DATA opens the store: 6 bytes accepted");
    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS_ID && a[6] == 1 && a[2] == 6 && a[3] == 0,
          "A9 status 6: uploaded 6, open 1");

    do_abort2(100, 1);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_ABORT2), "A10 matching ABORT2 -> ACK 0 (d2=0x0F)");
    check(STORE_UploadOpen() == 0, "A11 ABORT2 closed the store");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS && a[1] == 0 && a[7] == 0,
          "A12 with no identified attempt open PROGRESS is the unchanged status 5 (d1=0, d7=0)");

    do_begin2_id(1, 120, 50);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_BEGIN2),
          "A13 an id below the boot-lifetime high-water (50 < 100) -> NAK 14");
    do_begin2_id(1, 120, 100);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "A14 an accepted id is never reused (100) -> NAK 14");
    do_begin2_id(1, 120, 101);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0, "A15 a higher id (101) is accepted");
    do_abort2(101, 1);
}

/* ================================================================================================ */
/* 2. duplicate BEGIN2 is a no-op (before and after DATA); same id with other content is refused   */
/* ================================================================================================ */
static void t_duplicate_begin2(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "B1 session open");
    do_begin2_id(1, 120, 200);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0, "B2 BEGIN2 200 accepted");

    snap_take();
    do_begin2_id(1, 120, 200);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_BEGIN2),
          "B3 duplicate BEGIN2 before DATA -> ACK 0");
    check(snap_same() && STORE_UploadOpen() == 0,
          "B4 the duplicate changed nothing (still pending, no store call)");

    do_data(0, 0x22);
    check(STORE_Uploaded() == 6, "B5 DATA 0 accepted (6 bytes)");

    snap_take();
    do_begin2_id(1, 120, 200);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_BEGIN2),
          "B6 duplicate BEGIN2 AFTER DATA -> ACK 0");
    check(snap_same(), "B7 the duplicate after DATA changed nothing: uploaded, store, STORE_* call counts");
    check(STORE_UploadOpen() == 1, "B8 the store is still open after the duplicate");
    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS_ID && a[1] == 200 && a[2] == 6 && a[6] == 1,
          "B9 PROGRESS after the duplicate still reports id 200, 6 bytes, open");

    do_end2(200, 1, 0x12345678u);
    a = out_last(0);
    check(end2_ok(a, 200), "B10 the attempt still commits normally after the duplicate");
    check(m_ends == 1, "B11 exactly one commit");
}

static void t_same_id_other_content(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "C1 session open");
    do_begin2_id(1, 120, 300);
    check(out_last(0)[0] == 0, "C2 BEGIN2 300 accepted");
    do_data(0, 0x33);
    snap_take();

    do_begin2_id(1, 240, 300);                /* same id, other length */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "C3 same id, different length -> NAK 14");
    check(snap_same(), "C4 nothing changed by the refused BEGIN2 (length)");

    do_begin2_id(2, 120, 300);                /* same id, other kind */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "C5 same id, different kind -> NAK 14");
    check(snap_same(), "C6 nothing changed by the refused BEGIN2 (kind)");

    do_begin2_id(1, 120, 299);                /* lower id */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "C7 lower id while locked -> NAK 14");
    check(snap_same(), "C8 nothing changed by the refused lower id");

    do_begin2_id(1, 120, 301);                /* higher id */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "C9 higher id while locked -> NAK 14");
    check(snap_same(), "C10 nothing changed by the refused higher id");

    do_begin2_id(1, 120, 0);                  /* legacy id 0 while locked */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "C11 legacy BEGIN2 (id 0) while locked -> NAK 14");
    check(snap_same(), "C12 nothing changed by the refused legacy BEGIN2");
}

/* ================================================================================================ */
/* 3. legacy commands while an identified attempt is locked (S-B1 issue A)                         */
/* ================================================================================================ */
static void t_legacy_guards(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "D1 session open");
    do_begin2_id(1, 120, 500);
    check(out_last(0)[0] == 0, "D2 BEGIN2 500 accepted");
    do_data(0, 0x44);
    check(STORE_Uploaded() == 6, "D3 DATA accepted");
    snap_take();

    do_begin(1, 12, 0x11223344u);             /* legacy BEGIN */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_BEGIN),
          "D4 legacy BEGIN while locked -> NAK 14 (d2=0x02)");
    check(snap_same(), "D5 BEGIN: no STORE_Abort, uploaded bytes and open state unchanged");

    do_end(1);                                /* legacy END, correct session id */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_END),
          "D6 legacy END (correct sid) while locked -> NAK 14, d2=0x04");
    check(snap_same(), "D7 END: STORE_End not called (m_ends unchanged), store still open");

    do_abort(1);                              /* legacy ABORT, correct session id */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_ABORT),
          "D8 legacy ABORT (correct sid) while locked -> NAK 14, d2=0x07");
    check(snap_same(), "D9 ABORT: STORE_Abort not called, store still open");

    do_apply(1);                              /* APPLY (would wipe / reset) */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_APPLY),
          "D10 APPLY while locked -> NAK 14, d2=0x05");
    check(snap_same(), "D11 APPLY: nothing touched");

    do_arm();                                 /* ARM carries no attempt id and is non-destructive */
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_ARM), "D12 ARM while locked is still answered ACK 0");
    check(snap_same(), "D13 ARM changed nothing");

    do_ping(our_tag());                       /* PING is always answered */
    a = out_last(0);
    check(a[0] == 2, "D14 a targeted PING still answers IDENT while an attempt is locked");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS_ID && a[1] == (uint8_t)(500 & 0xFF) && a[7] == (uint8_t)(500 >> 8) &&
          a[2] == 6 && a[6] == 1,
          "D15 the attempt is still open and still reports id 500 (d1=0xF4, d7=0x01), 6 bytes");

    do_end2(500, 1, 0x0BADF00Du);
    a = out_last(0);
    check(end2_ok(a, 500), "D16 the correctly identified END2 still commits");
    check(m_ends == 1 && m_aborts == 0, "D17 one commit, no abort at all");
}

static void t_read_locked(void)
{
    const uint8_t *a;
    unsigned n0;

    fresh();
    check(open_session(1, next_gen()), "E1 session open");
    do_begin2_id(1, 120, 600);
    do_data(0, 0x55);
    m_objLen[3][0] = 32;
    snap_take();
    n0 = nout;
    do_read(3, 0, 0, 32);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7 && ident_ok(a, OP_READ), "E2 READ while locked -> NAK 7 (d2=0x06)");
    check(nout == n0 + 1, "E3 no status-3 data frame was emitted");
    check(snap_same(), "E4 the refused READ changed nothing");
}

/* ================================================================================================ */
/* 4. END2: wrong id, id 0, wrong session, success, duplicate                                      */
/* ================================================================================================ */
static void t_end2_refusals(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "F1 session open");
    do_begin2_id(1, 120, 700);
    do_data(0, 0x66);
    check(STORE_Uploaded() == 6, "F2 DATA accepted");
    snap_take();

    do_end2(701, 1, 0xDEADBEEFu);             /* wrong id, right session */
    a = out_last(0);
    check(end2_fail(a, 701, NAK_ATTEMPT), "F3 END2 with a wrong id -> status 8, code 14, id echoed");
    check(snap_same(), "F4 the wrong-id END2 did not touch the store (STORE_End not called)");
    check(STORE_UploadOpen() == 1, "F5 the store is still open");

    do_end2(0, 1, 0);                         /* attempt id 0 */
    a = out_last(0);
    check(end2_fail(a, 0, NAK_ATTEMPT), "F6 END2 with attempt id 0 -> status 8, code 14");
    check(snap_same(), "F7 END2 id 0 did not touch the store");

    do_end2(700, 9, 0);                       /* right id, wrong session */
    a = out_last(0);
    check(end2_fail(a, 700, NAK_BAD_SESSION), "F8 END2 right id, wrong sid -> status 8, code 11");
    check(snap_same(), "F9 the wrong-session END2 did not touch the store");

    do_end2(700, 0, 0);                       /* right id, sid not supplied */
    a = out_last(0);
    check(end2_fail(a, 700, NAK_BAD_SESSION), "F10 END2 right id, sid 0 -> status 8, code 11");
    check(snap_same(), "F11 sid 0 END2 did not touch the store");

    do_end2(700, 1, 0xCAFEBABEu);             /* the correct one */
    a = out_last(0);
    check(end2_ok(a, 700), "F12 the correct END2 -> status 7, id echoed, code 0, tag");
    check(m_ends == 1, "F13 exactly one commit");

    snap_take();
    do_end2(700, 1, 0xCAFEBABEu);             /* duplicate after the commit */
    a = out_last(0);
    check(end2_fail(a, 700, NAK_ATTEMPT), "F14 a duplicate END2 after the commit -> status 8, code 14");
    check(snap_same(), "F15 the duplicate could not commit again (m_ends unchanged)");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS && a[1] == 0 && a[7] == 0,
          "F16 after the commit PROGRESS is status 5 again");
}

/* ================================================================================================ */
/* 5. a failed END2 leaves the attempt failed/closed - not re-openable                             */
/* ================================================================================================ */
static void t_end2_failed(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "G1 session open");
    do_begin2_id(1, 120, 1100);
    do_data(0, 0x77);
    check(STORE_Uploaded() == 6, "G2 DATA accepted");
    m_endRc = 5;                              /* the CRC / length failure of store.c */
    do_end2(1100, 1, 0x11111111u);
    a = out_last(0);
    check(end2_fail(a, 1100, 5), "G3 failed END2 -> status 8, code 5, id echoed");
    check(STORE_UploadOpen() == 0 && m_ends == 0, "G4 the store is closed and nothing was committed");

    snap_take();
    do_begin2_id(1, 120, 1100);               /* the duplicate must NOT reopen the attempt */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "G5 duplicate BEGIN2 after a failed END2 -> NAK 14 (no ACK)");
    check(snap_same(), "G6 the duplicate changed nothing");

    do_begin2_id(1, 120, 1101);               /* a higher id does not pre-empt it either */
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "G7 a new id while the failed attempt is held -> NAK 14");
    check(snap_same(), "G8 nothing changed");

    do_data(0, 0x78);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7, "G9 DATA after the failed END2 -> NAK 7 (no transfer open)");
    check(snap_same(), "G10 the refused DATA was not stored");

    do_end2(1100, 1, 0x11111111u);
    a = out_last(0);
    check(end2_fail(a, 1100, NAK_ATTEMPT), "G11 a second END2 -> status 8, code 14");
    check(snap_same(), "G12 the second END2 could not commit");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS_ID && a[1] == (uint8_t)(1100 & 0xFF) && a[7] == (uint8_t)(1100 >> 8) &&
          a[6] == 0 && a[2] == 0,
          "G13 PROGRESS: id 1100 still held (d1=0x4C, d7=0x04), open 0, uploaded 0");

    m_objLen[3][0] = 32;
    do_read(3, 0, 0, 32);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7, "G14 READ is still refused while the failed attempt is held");

    do_abort2(1100, 1);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_ABORT2), "G15 matching ABORT2 releases the failed attempt");
    check(STORE_UploadOpen() == 0 && m_aborts == 0, "G16 nothing was open to abort, nothing committed");

    do_read(3, 0, 0, 32);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_READ),
          "G17 READ is permitted again after the identified transfer was released");
}

/* ================================================================================================ */
/* 6. ABORT2 cases                                                                                  */
/* ================================================================================================ */
static void t_abort2_cases(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "H1 session open");
    do_begin2_id(1, 120, 1200);
    do_data(0, 0x88);
    snap_take();

    do_abort2(1201, 1);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_ABORT2), "H2 ABORT2 wrong id -> NAK 14");
    check(snap_same(), "H3 wrong-id ABORT2 changed nothing (store still open)");

    do_abort2(0, 1);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "H4 ABORT2 with id 0 -> NAK 14");
    check(snap_same(), "H5 id-0 ABORT2 changed nothing");

    do_abort2(1200, 9);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_BAD_SESSION, "H6 ABORT2 wrong session -> NAK 11");
    check(snap_same(), "H7 wrong-session ABORT2 changed nothing");

    do_abort2(1200, 1);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_ABORT2), "H8 matching ABORT2 -> ACK 0");
    check(STORE_UploadOpen() == 0, "H9 the store was aborted");

    do_abort2(1200, 1);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT, "H10 a second matching ABORT2 -> NAK 14 (nothing open)");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS && a[1] == 0 && a[7] == 0, "H11 PROGRESS is status 5 again");
}

/* ================================================================================================ */
/* 7. the high-water survives ABORT2, session expiry, E1 and TARGET pre-emption                    */
/* ================================================================================================ */
static void t_high_water(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "I1 session open");
    do_begin2_id(1, 120, 2000);
    do_data(0, 0x99);

    /* ABORT2 keeps it */
    do_abort2(2000, 1);
    check(out_last(0)[0] == 0, "I2 ABORT2 accepted");
    do_begin2_id(1, 120, 1999);
    check(out_last(0)[0] == 1 && out_last(0)[1] == NAK_ATTEMPT, "I3 1999 refused after ABORT2");
    do_begin2_id(1, 120, 2000);
    check(out_last(0)[0] == 1 && out_last(0)[1] == NAK_ATTEMPT, "I4 2000 refused after ABORT2");

    /* session expiry keeps it */
    do_begin2_id(1, 120, 2001);
    check(out_last(0)[0] == 0, "I5 BEGIN2 2001 accepted");
    do_data(0, 0x9A);
    msTimer += 6001;
    PROTO_PollCan();
    check(STORE_UploadOpen() == 0, "I6 the expiry aborted the identified transfer");
    check(open_session(1, next_gen()), "I7 a new session opens");
    do_begin2_id(1, 120, 2000);
    check(out_last(0)[0] == 1 && out_last(0)[1] == NAK_ATTEMPT, "I8 2000 refused after the expiry");

    /* E1 (a valid foreign TARGET with a newer generation) keeps it */
    do_begin2_id(1, 120, 2002);
    check(out_last(0)[0] == 0, "I9 BEGIN2 2002 accepted");
    do_data(0, 0x9B);
    do_target(0xDEADBEEFu, 1, next_gen());
    check(open_session(1, next_gen()), "I10 a new session opens after E1");
    do_begin2_id(1, 120, 2001);
    check(out_last(0)[0] == 1 && out_last(0)[1] == NAK_ATTEMPT, "I11 2001 refused after E1");

    /* the node's own TARGET with a newer generation pre-empts - and keeps it */
    do_begin2_id(1, 120, 2003);
    check(out_last(0)[0] == 0, "I12 BEGIN2 2003 accepted");
    do_data(0, 0x9C);
    do_target(our_tag(), 1, next_gen());
    a = out_last(0);
    check(a[0] == STS_SESSION && a[1] == SES_UID,
          "I13 TARGET with a newer generation pre-empted the transfer");
    do_uid(OP_UID_LO, 1);
    do_uid(OP_UID_HI, 1);
    a = out_last(0);
    check(a[0] == STS_SESSION && a[1] == SES_ACCEPT, "I14 the new session is open");
    do_begin2_id(1, 120, 2002);
    check(out_last(0)[0] == 1 && out_last(0)[1] == NAK_ATTEMPT, "I15 2002 refused after the TARGET pre-emption");
    do_begin2_id(1, 120, 2004);
    check(out_last(0)[0] == 0 && out_last(0)[1] == 0, "I16 2004 accepted (the high-water is 2003)");
    do_abort2(2004, 1);
}

/* ================================================================================================ */
/* 8. legacy transfers are unchanged while no identified attempt is open                            */
/* ================================================================================================ */
static void t_legacy_unchanged(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "J1 session open");

    do_begin(1, 12, 0x11223344u);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_BEGIN), "J2 legacy BEGIN -> ACK 0");
    do_data(0, 0xEE);
    check(STORE_Uploaded() == 6, "J3 legacy DATA accepted");
    do_end(1);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_END), "J4 legacy END -> ACK 0 (committed)");
    check(m_ends == 1, "J5 one legacy commit");

    do_begin2_id(1, 120, 0);                  /* legacy BEGIN2 (id 0) */
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_BEGIN2), "J6 legacy BEGIN2 (id 0) -> ACK 0");
    do_data(0, 0xEF);
    check(STORE_Uploaded() == 6, "J7 legacy BEGIN2 DATA accepted");
    do_begin2_id(1, 120, 0);                  /* legacy pre-emption still works */
    check(out_last(0)[0] == 0, "J8 a second legacy BEGIN2 pre-empts, as in V4.3");
    check(STORE_UploadOpen() == 0, "J9 the legacy pre-emption aborted the open store");
    do_data(0, 0xF0);
    check(STORE_Uploaded() == 6, "J10 the new legacy object starts from 0");
    do_abort(1);
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0 && ident_ok(a, OP_ABORT), "J11 legacy ABORT -> ACK 0");

    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS && a[1] == 0 && a[7] == 0,
          "J12 PROGRESS is the unchanged status 5 for a legacy transfer");
}

/* ================================================================================================ */
/* 9. serial: an identified BEGIN2 is refused; the carrier boundary is unchanged                   */
/* ================================================================================================ */
static void t_serial(void)
{
    const uint8_t *a;
    uint8_t f[8];

    fresh();
    check(open_session(1, next_gen()), "K1 session open");

    memset(f, 0, sizeof f);
    f[0] = OP_BEGIN2; f[1] = 1;
    f[2] = 120; f[3] = 0; f[4] = 0; f[5] = 0;
    f[6] = 42; f[7] = 0;                      /* attempt id 42 on the serial carrier */
    tx_serial(f);
    a = out_last(0);
    check(a[0] == 1 && a[1] == NAK_ATTEMPT && ident_ok(a, OP_BEGIN2),
          "K2 serial BEGIN2 with an attempt id -> NAK 14");
    check(STORE_UploadOpen() == 0, "K3 nothing opened");

    memset(f, 0, sizeof f);
    f[0] = OP_BEGIN2; f[1] = 1;
    f[2] = 120;
    tx_serial(f);                             /* id 0 */
    a = out_last(0);
    check(a[0] == 0 && a[1] == 0, "K4 serial BEGIN2 without an id is the unchanged legacy command");
    memset(f, 0, sizeof f);
    f[0] = OP_ABORT; f[1] = 1;
    tx_serial(f);
    check(out_last(0)[0] == 0, "K5 serial ABORT closes it");

    /* a CAN-owned identified attempt: the serial carrier cannot touch it (owner gate) */
    do_begin2_id(1, 120, 4500);
    check(out_last(0)[0] == 0, "K6 CAN BEGIN2 4500 accepted");
    do_data(0, 0x5A);
    snap_take();
    memset(f, 0, sizeof f);
    f[0] = OP_END; f[6] = 1;
    tx_serial(f);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7, "K7 serial END while a CAN transfer is open -> NAK 7 (owner gate)");
    memset(f, 0, sizeof f);
    f[0] = OP_ABORT; f[1] = 1;
    tx_serial(f);
    a = out_last(0);
    check(a[0] == 1 && a[1] == 7, "K8 serial ABORT while a CAN transfer is open -> NAK 7");
    check(snap_same(), "K9 neither serial frame touched the store");
    do_abort2(4500, 1);
    check(out_last(0)[0] == 0, "K10 the matching CAN ABORT2 still releases it");
}

/* ================================================================================================ */
/* 10. the END2 answer echo (full 16-bit id + node tag), success and failure                       */
/* ================================================================================================ */
static void t_echo(void)
{
    const uint8_t *a;

    fresh();
    check(open_session(1, next_gen()), "L1 session open");
    do_begin2_id(1, 120, 0x1234);
    check(out_last(0)[0] == 0, "L2 BEGIN2 0x1234 accepted");
    do_data(0, 0xAB);
    do_progress(our_tag());
    a = out_last(0);
    check(a[0] == STS_PROGRESS_ID && a[1] == 0x34 && a[7] == 0x12,
          "L3 status 6 splits 0x1234: d1 = 0x34, d7 = 0x12");
    do_end2(0x1234, 1, 0xD00DFEEDu);
    a = out_last(0);
    check(end2_ok(a, 0x1234), "L4 END2 success echoes 0x1234 (d1 0x34, d2 0x12), code 0, node tag");
    check(m_ends == 1, "L5 committed once");
    do_end2(0xBEEF, 1, 0);
    a = out_last(0);
    check(end2_fail(a, 0xBEEF, NAK_ATTEMPT), "L6 END2 failure echoes the request's id 0xBEEF");
}

/* ================================================================================================ */
/* V4.6: temporary SID, TARGET_SID, slotted answers, OP_BATCH                                      */
/* ================================================================================================ */

static void tx_disc(const uint8_t f[8])
{
    (void)rx_push(ID_DISC, f, 8);
    PROTO_PollCan();
}

static void sid_frame(uint8_t sub, uint16_t sid, int bad)
{
    uint8_t f[8];

    memset(f, 0, sizeof f);
    f[0] = SID_CHAR;
    f[1] = sub;
    if (sub == SID_REQ_LO)      { memcpy(&f[2], OUR_UID, 6);     if (bad) f[2] ^= 0xFFu; }
    else if (sub == SID_REQ_HI) { memcpy(&f[2], OUR_UID + 6, 6); if (bad) f[2] ^= 0xFFu; }
    else { f[2] = (uint8_t)(sid & 0xFFu); f[3] = (uint8_t)((sid >> 8) & 0xFFu); }
    tx_disc(f);
}

/* the 'S' channel is accepted at the field rate only; the test stubs the rate */
static int assign_sid(uint16_t sid)
{
    const uint8_t *a;

    m_rate = 100;
    sid_frame(SID_REQ_LO, 0, 0);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, sid, 0);
    m_rate = 500;
    a = out_last(0);
    return nout >= 1 && a[0] == SID_CHAR && a[1] == SID_ANS &&
           a[2] == (uint8_t)(sid & 0xFFu) && a[3] == (uint8_t)((sid >> 8) & 0xFFu) &&
           a[4] == OUR_UID[0] && a[5] == OUR_UID[1] && a[6] == OUR_UID[2] && a[7] == OUR_UID[3];
}

static void tick_ms(uint16_t ms)
{
    msTimer = (uint16_t)(msTimer + ms);
    PROTO_PollCan();
}

static void do_target_sid(uint16_t sid, uint8_t ses, uint16_t gen)
{
    uint8_t f[8];

    memset(f, 0, sizeof f);
    f[0] = OP_TARGET_SID;
    f[1] = (uint8_t)(sid & 0xFFu); f[2] = (uint8_t)((sid >> 8) & 0xFFu);
    f[3] = (uint8_t)(ses & 0x7Fu);
    f[4] = (uint8_t)(gen & 0xFFu); f[5] = (uint8_t)((gen >> 8) & 0xFFu);
    tx(f);
}

static void do_batch(uint8_t bop, uint8_t round, uint16_t token)
{
    uint8_t f[8];

    memset(f, 0, sizeof f);
    f[0] = OP_BATCH; f[1] = bop; f[2] = round;
    f[3] = (uint8_t)(token & 0xFFu); f[4] = (uint8_t)((token >> 8) & 0xFFu);
    tx(f);
}

/* STS_BATCH: [9, op, round, sid lo, sid hi, token lo, token hi, st] */
static int batch_ok(const uint8_t *a, uint8_t bop, uint8_t round, uint16_t sid, uint16_t token, uint8_t st)
{
    return a[0] == STS_BATCH && a[1] == bop && a[2] == round &&
           a[3] == (uint8_t)(sid & 0xFFu) && a[4] == (uint8_t)((sid >> 8) & 0xFFu) &&
           a[5] == (uint8_t)(token & 0xFFu) && a[6] == (uint8_t)((token >> 8) & 0xFFu) &&
           a[7] == st;
}

static int open_sid_session(uint16_t sid, uint8_t ses, uint16_t gen)
{
    do_target_sid(sid, ses, gen);
    return out_last(0)[0] == STS_SESSION && out_last(0)[1] == SES_ACCEPT;
}

static void t_sid(void)
{
    const uint8_t *a;

    fresh();
    check(assign_sid(3), "W1 SID_LO/HI/SET -> SID_ACK with SID 3 and uid[0..3]");
    a = out_last(0);
    check(nout == 1 && a[0] == SID_CHAR && a[1] == SID_ANS, "W1 exactly one answer (SID_ACK) for the trio");

    /* W2: wrong UID half -> silent, the stage is cleared */
    fresh();
    m_rate = 100;
    sid_frame(SID_REQ_LO, 0, 1);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, 7, 0);
    check(nout == 0, "W2 wrong LO half: the trio is silent");
    sid_frame(SID_REQ_LO, 0, 0);
    sid_frame(SID_REQ_HI, 0, 1);
    sid_frame(SID_REQ_SET, 7, 0);
    check(nout == 0, "W2 wrong HI half: the trio is silent");
    sid_frame(SID_REQ_LO, 0, 0);
    sid_frame(SID_REQ_HI, 0, 0);
    msTimer = (uint16_t)(msTimer + 600);
    sid_frame(SID_REQ_SET, 7, 0);
    check(nout == 0, "W2 SID_SET after the 500 ms stage window: silent");
    sid_frame(SID_REQ_LO, 0, 0);
    msTimer = (uint16_t)(msTimer + 300);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, 7, 0);
    check(nout == 0, "W2 SID_HI 300 ms after SID_LO: stage expired, silent");
    m_rate = 500;
    check(assign_sid(5), "W2 a good trio after the refusals still assigns (SID 5)");

    m_rate = 100;
    sid_frame(SID_REQ_LO, 0, 1);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, 9, 0);
    m_rate = 500;
    check(nout == 1, "W2 a failed re-assignment is silent (still only the SID_ACK)");
    out_reset();
    do_batch(BATCH_OP_PING, 1, 0x1111);
    tick_ms(60);
    check(nout == 1 && batch_ok(out_last(0), BATCH_OP_PING, 1, 5, 0x1111, 0), "W2 the old SID 5 is still the node's SID");

    /* W3: SID_SET 0 clears, SID > BATCH_MAX_NODES refused, 500 kbit/s ignores 'S' */
    fresh();
    check(assign_sid(4), "W3 SID 4 assigned");
    m_rate = 100;
    sid_frame(SID_REQ_LO, 0, 0);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, 0, 0);
    m_rate = 500;
    check(nout == 1, "W3 SID_SET 0 clears without an answer");
    out_reset();
    do_batch(BATCH_OP_PING, 1, 0x2222);
    tick_ms(60);
    check(nout == 0, "W3 after SID_SET 0 the node no longer answers OP_BATCH");

    fresh();
    m_rate = 100;
    sid_frame(SID_REQ_LO, 0, 0);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, (uint16_t)(BATCH_MAX_NODES + 1u), 0);
    check(nout == 0, "W3 SID 65 refused (silent)");
    m_rate = 500;
    sid_frame(SID_REQ_LO, 0, 0);
    sid_frame(SID_REQ_HI, 0, 0);
    sid_frame(SID_REQ_SET, 2, 0);
    check(nout == 0, "W3 SID_* at 500 kbit/s is ignored");
}

static void t_target_sid(void)
{
    uint16_t gen;

    fresh();
    check(assign_sid(3), "W4 SID 3 assigned");
    out_reset();
    gen = next_gen();
    do_target_sid(3, 1, gen);
    check(out_last(0)[0] == STS_SESSION && out_last(0)[1] == SES_ACCEPT,
          "W4 TARGET_SID with the right SID: one frame -> ACCEPT");
    check(nout == 1, "W4 the ACCEPT is the only frame (no SES_UID, no UID halves)");
    check(out_last(0)[2] == OP_TARGET_SID, "W4 the ACCEPT names OP_TARGET_SID in d2");
    check(m_genStored == gen, "W4 the generation was persisted before the ACCEPT");

    fresh();
    check(assign_sid(3), "W4 SID 3 re-assigned");
    gen = next_gen();
    do_target_sid(4, 1, gen);
    check(nout == 1, "W4 TARGET_SID for another SID: silent");
    check(out_last(0)[0] == SID_CHAR, "W4 ... the last frame is still the SID_ACK, no session answer");

    do_target_sid(3, 0, gen);
    check(out_last(0)[0] == STS_SESSION && out_last(0)[1] == SES_BAD_ID, "W4 session id 0 refused (SES_BAD_ID)");

    do_target_sid(3, 1, gen);
    check(out_last(0)[0] == STS_SESSION && out_last(0)[1] == SES_ACCEPT, "W4 first open accepted");
    do_target_sid(3, 1, gen);
    check(out_last(0)[0] == STS_SESSION && out_last(0)[1] == SES_STALE_GEN, "W4 same generation refused (SES_STALE_GEN)");

    m_rate = 100;
    do_target_sid(3, 1, next_gen());
    check(out_last(0)[0] == STS_SESSION && out_last(0)[1] == SES_NET, "W4 TARGET_SID at 100 kbit/s refused (SES_NET)");
    m_rate = 500;
}

static void t_slot_ack(void)
{
    int k;
    const uint8_t *a;

    fresh();
    check(assign_sid(2), "W5 SID 2 assigned (slot 1 = 3 ms)");
    check(open_sid_session(2, 1, next_gen()), "W5 session open by SID");
    out_reset();
    do_begin2_id(1, 64u * 6u, 0x0042);
    check(nout == 0, "W5 BEGIN2 ACK is slotted too (Phase A: not immediate with a SID)");
    tick_ms((uint16_t)RESP_SLOT_MS);
    check(nout == 1 && out_last(0)[0] == 0 && out_last(0)[2] == OP_BEGIN2 && ident_ok(out_last(0), OP_BEGIN2),
          "W5 3 ms later: the BEGIN2 ACK, identity block op=BEGIN2");
    out_reset();
    for (k = 0; k < 63; k++) do_data((uint8_t)k, 0x5A);
    check(nout == 0, "W5 63 accepted DATA frames: no periodic ACK yet (DATA_ACK_EVERY = 64)");
    do_data(63, 0x5A);
    check(nout == 0, "W5 the 64th ACK is delayed by the SID slot (not sent at once)");
    tick_ms((uint16_t)RESP_SLOT_MS);
    a = out_last(0);
    check(nout == 1 && a[0] == 0 && ident_ok(a, OP_DATA), "W5 3 ms later: one ACK, identity block op=DATA");
    check(a[1] == 64, "W5 ACK detail = the next expected seq (64)");

    fresh();
    check(assign_sid(1), "W12 SID 1 assigned (slot 0)");
    check(open_sid_session(1, 1, next_gen()), "W12 session open");
    do_begin2_id(1, 64u * 6u, 0x0043);
    out_reset();
    for (k = 0; k < 64; k++) do_data((uint8_t)k, 0x5A);
    check(nout == 1 && out_last(0)[0] == 0 && out_last(0)[1] == 64,
          "W12 SID 1: the 64th ACK is sent at once (slot 0 = no delay)");
}

static void t_slot_nak(void)
{
    int k;

    fresh();
    check(assign_sid(2), "W6 SID 2 assigned (slot 1)");
    check(open_sid_session(2, 1, next_gen()), "W6 session open");
    do_begin2_id(1, 64u * 6u, 0x0051);
    out_reset();
    for (k = 0; k < 64; k++) do_data((uint8_t)k, 0x11);
    check(nout == 0, "W6 the periodic ACK is pending in the slot");
    m_upOn = 0;                              /* the store closes: the next DATA is refused */
    do_data(64, 0x11);
    check(nout == 0, "W6 the NAK is slotted too");
    tick_ms((uint16_t)RESP_SLOT_MS);
    check(nout == 2, "W6 both answers are sent when the slot arrives");
    check(out_last(1)[0] == 1 && out_last(1)[1] == 7 && ident_ok(out_last(1), OP_DATA),
          "W6 the NAK (status 1, code 7) goes FIRST");
    check(out_last(0)[0] == 0 && out_last(0)[1] == 64, "W6 the periodic ACK follows - not lost behind the NAK");
}

static void t_slot_end2(void)
{
    fresh();
    check(assign_sid(3), "W7 SID 3 assigned (slot 2 = 6 ms)");
    check(open_sid_session(3, 1, next_gen()), "W7 session open");
    do_begin2_id(1, 12u, 0x0061);
    tick_ms((uint16_t)(2u * RESP_SLOT_MS));        /* flush the slotted BEGIN2 ACK */
    do_data(0, 0xAA);
    do_data(1, 0xAA);
    out_reset();
    do_end2(0x0061, 1, 0xDEADBEEFu);
    check(nout == 0, "W7 the END2 result is slotted (SID 3 -> 6 ms)");
    tick_ms((uint16_t)(2u * RESP_SLOT_MS));
    check(nout == 1 && end2_ok(out_last(0), 0x0061), "W7 6 ms later: status 7 echoing the attempt id (V4.4 format)");
    check(m_ends == 1, "W7 committed once");
}

static void t_batch_ops(void)
{
    fresh();
    check(assign_sid(2), "W8 SID 2 assigned");

    out_reset();
    do_batch(BATCH_OP_PING, 5, 0x1234);
    check(nout == 0, "W8 OP_BATCH answer waits for the slot (SID 2 = 3 ms)");
    tick_ms((uint16_t)RESP_SLOT_MS);
    check(nout == 1 && batch_ok(out_last(0), BATCH_OP_PING, 5, 2, 0x1234, 0),
          "W8 PING -> STS_BATCH op=1 round=5 SID=2 token=0x1234 st=0");

    out_reset();
    do_batch(BATCH_OP_PING, 5, 0x1234);
    tick_ms(60);
    check(nout == 0, "W9 the same (round, token) is answered once");
    do_batch(BATCH_OP_PING, 6, 0x5678);
    tick_ms((uint16_t)RESP_SLOT_MS);
    check(nout == 1 && batch_ok(out_last(0), BATCH_OP_PING, 6, 2, 0x5678, 0), "W9 a new round answers");

    check(open_sid_session(2, 1, next_gen()), "W8 session open for STATUS");
    do_batch(BATCH_OP_STATUS, 7, 0x0001); tick_ms((uint16_t)RESP_SLOT_MS);
    check(batch_ok(out_last(0), BATCH_OP_STATUS, 7, 2, 0x0001, 1), "W8 STATUS: 1 = session open, no upload");
    do_batch(BATCH_OP_PROGRESS, 8, 0x0002); tick_ms((uint16_t)RESP_SLOT_MS);
    check(batch_ok(out_last(0), BATCH_OP_PROGRESS, 8, 2, 0x0002, 0xFF), "W8 PROGRESS without an upload: 0xFF");

    do_begin2_id(1, 60u, 0x0071);
    tick_ms((uint16_t)RESP_SLOT_MS);                /* flush the slotted BEGIN2 ACK */
    out_reset();
    do_data(0, 1); do_data(1, 1); do_data(2, 1); do_data(3, 1); do_data(4, 1);
    do_batch(BATCH_OP_PROGRESS, 9, 0x0003); tick_ms((uint16_t)RESP_SLOT_MS);
    check(batch_ok(out_last(0), BATCH_OP_PROGRESS, 9, 2, 0x0003, 50), "W8 PROGRESS: 30 of 60 bytes -> 50 %");
    do_batch(BATCH_OP_STATUS, 10, 0x0004); tick_ms((uint16_t)RESP_SLOT_MS);
    check(batch_ok(out_last(0), BATCH_OP_STATUS, 10, 2, 0x0004, 2), "W8 STATUS: 2 = uploading");

    do_end2(0x0071, 1, 0x11111111u); tick_ms((uint16_t)RESP_SLOT_MS);
    out_reset();
    do_batch(BATCH_OP_STATUS, 11, 0x0005); tick_ms((uint16_t)RESP_SLOT_MS);
    check(batch_ok(out_last(0), BATCH_OP_STATUS, 11, 2, 0x0005, 3), "W8 STATUS: 3 = committed after END2");

    out_reset();
    do_batch(BATCH_OP_PING, 0, 0x9999); tick_ms(60);
    check(nout == 0, "W9 round 0 is refused (silent)");
    do_batch(9, 12, 0x9999); tick_ms(60);
    check(nout == 0, "W9 unknown op is refused (silent)");
    m_rate = 100;
    do_batch(BATCH_OP_PING, 13, 0x9999); tick_ms(60);
    m_rate = 500;
    check(nout == 0, "W9 OP_BATCH at 100 kbit/s is silent");
    fresh();
    do_batch(BATCH_OP_PING, 14, 0x9999); tick_ms(60);
    check(nout == 0, "W9 a node without a SID does not answer OP_BATCH");
}

static void t_sid_lifecycle(void)
{
    fresh();
    check(assign_sid(4), "W10 SID 4 assigned");
    check(open_sid_session(4, 1, next_gen()), "W10 session open");
    do_begin2_id(1, 6u, 0x0081);
    do_data(0, 0x33);
    do_end2(0x0081, 1, 0x22222222u);
    tick_ms((uint16_t)(3u * RESP_SLOT_MS));
    out_reset();
    do_apply(1);
    check(nout == 0, "W10 APPLY: the answer is slotted (SID 4 -> 9 ms) and the SID is cleared at once");
    tick_ms((uint16_t)(3u * RESP_SLOT_MS));
    check(nout == 1 && out_last(0)[0] == 0 && out_last(0)[2] == OP_APPLY, "W10 APPLY accepted, answer in the slot");
    out_reset();
    do_batch(BATCH_OP_PING, 20, 0xAAAA);
    tick_ms(60);
    check(nout == 0, "W10 APPLY cleared the SID: no OP_BATCH answer any more");

    fresh();
    check(assign_sid(4), "W10 SID re-assigned");
    check(open_sid_session(4, 1, next_gen()), "W10 session open again");
    msTimer = (uint16_t)(msTimer + 5001);
    PROTO_PollCan();
    out_reset();
    do_batch(BATCH_OP_PING, 21, 0xBBBB);
    tick_ms(60);
    check(nout == 0, "W10 session expiry cleared the SID");

    fresh();
    out_reset();
    do_batch(BATCH_OP_PING, 22, 0xCCCC);
    tick_ms(60);
    check(nout == 0, "W10 a boot has no SID");
}

static void t_no_sid_legacy(void)
{
    int k;

    fresh();
    check(open_session(1, next_gen()), "W11 the V4.5 3-frame session still opens without a SID");
    do_begin2_id(1, 64u * 6u, 0x0091);
    out_reset();
    for (k = 0; k < 64; k++) do_data((uint8_t)k, 0x77);
    check(nout == 1 && out_last(0)[0] == 0 && out_last(0)[1] == 64,
          "W11 without a SID the 64th ACK is sent at once (V4.5 behaviour unchanged)");
}


/* ================================================================================================ */
/* W12  V4.6b: a rate switch that fails once is retried                                            */
/* ================================================================================================ */
/* Bench: after a V4.4 upload the node did not answer the 'S' trio nor a PING at 100 kbit/s at all -
   it was still at 500 kbit/s.  Cause: prog_rate_tick() cleared the request BEFORE ICAN_SetRate() and,
   on failure, gave up for ever (and cleared s_progOn at the same time) - so one missed 20 ms INAK wait
   left the node on the wrong rate until it was power-cycled. */
static void do_prog_wake(void)
{
    uint8_t f[8];
    uint32_t t = our_tag();

    memset(f, 0, sizeof f);
    f[0] = PROG_CHAR;
    f[1] = (uint8_t)(t & 0xFFu);  f[2] = (uint8_t)((t >> 8) & 0xFFu);
    f[3] = (uint8_t)((t >> 16) & 0xFFu); f[4] = (uint8_t)((t >> 24) & 0xFFu);
    tx_disc(f);
}

static void t_rate_retry(void)
{
    const uint8_t *a;

    /* drain any rate request an earlier test left behind, then start clean */
    fresh();
    m_rateApply = 0; m_rateFail = 0;
    tick_ms(31000);
    fresh();
    out_reset();
    m_rateApply = 1;
    m_rate = 100;

    /* 1. the wake: 100 -> 500, the first switch fails */
    m_rateFail = 1;
    m_rateCalls = 0;
    do_prog_wake();
    a = out_last(0);
    check(nout == 1 && a[0] == PROG_CHAR && a[1] == 0 && a[2] == 0xF4 && a[3] == 0x01,
          "W12 the wake request is answered at the old rate (P 0 500)");
    tick_ms(10);
    check(m_rateCalls == 1 && m_rate == 100,
          "W12 a failed switch is not given up (the node is still at 100 kbit/s, retry armed)");
    tick_ms(5);
    check(m_rateCalls == 1, "W12 the retry waits 20 ms (no busy loop)");
    m_rateFail = 0;
    tick_ms(30);
    check(m_rateCalls == 2 && m_rate == 500, "W12 the retry takes: the node is at 500 kbit/s");

    /* 2. the way back: the 30 s window expires and the return to 100 also fails once */
    m_rateFail = 1;
    tick_ms(30010);
    check(m_rate == 500 && m_rateCalls == 3,
          "W12 a failed return to 100 kbit/s after the window is retried, not dropped");
    m_rateFail = 0;
    tick_ms(30);
    check(m_rate == 100, "W12 the node returns to 100 kbit/s (it is never left at 500)");
}

/* ================================================================================================ */
/* main                                                                                             */
/* ================================================================================================ */
int main(void)
{
    printf("proto_v46_test -- V4.6 batch protocol + V4.4 regression, real proto.c + ican_ring.c\n");
    printf("  version under test: V%d.%d\n", (int)APP_VERSION_MAJOR, (int)APP_VERSION_MINOR);

    t_begin2_accept();
    t_duplicate_begin2();
    t_same_id_other_content();
    t_legacy_guards();
    t_read_locked();
    t_end2_refusals();
    t_end2_failed();
    t_abort2_cases();
    t_high_water();
    t_legacy_unchanged();
    t_serial();
    t_echo();

    /* V4.6 */
    t_sid();
    t_target_sid();
    t_slot_ack();
    t_slot_nak();
    t_slot_end2();
    t_batch_ops();
    t_sid_lifecycle();
    t_no_sid_legacy();
    t_rate_retry();

    printf("  %d checks, %d failure(s)\n", checks, failures);
    if (failures)
    {
        printf("RESULT: %d FAILED\n", failures);        return 1;
    }
    printf("RESULT: all pass\n");
    return 0;
}








