//
//  proto.c -- see proto.h.
//
//  Two things to know before reading:
//
//  1. The pack identifies objects by id, but there are three fonts, four designs, three arrows and
//     four backgrounds - and every object of the same kind arrives with the *same* id. The index is
//     inside the payload, at byte offset 4 ("FNT1"<slot>, "LYT1"<index>, "ARR1"<index>, "BGD1"<index>).
//     So BEGIN only records length/CRC and the session opens when the first DATA frame reveals byte 4.
//  2. Acks mirror the host's pacing exactly (one per 4 DATA frames, plus BEGIN/END/APPLY/PING), because
//     both host senders drain one ack per BEGIN and per 4 frames; any other pacing would make them read
//     a stale ack as the result of END.
//
#include "proto.h"
#include "store.h"
#include "nand.h"
#include "layout.h"
#include "font.h"
#include "map.h"
#include "config.h"
#include "uart.h"
#include "ican.h"
#include "usb.h"
#include "lcd.h"
#include <string.h>

static uint8_t  s_crep;
/* V2.52: set by OP_END, consumed by main.c when the bus is quiet (see PROTO_TakeReload) */
static uint8_t  s_reloadPending;
/* see app.h - counted by PROTO_OnFrame(), read by the 'B' bit-rate sweep */
volatile uint16_t g_canFrames;
/* V2.6: when the last CAN frame came off the bus, and whether one ever did. Kept as a *time*, not a
   flag, so PROTO_CanAge() can say "nothing for 3 s" without the scene changing on every frame. */
static volatile uint16_t s_canLastMs;
static volatile uint8_t  s_canSeen;
static uint8_t  s_pendKind, s_pendOn;
static uint32_t s_pendLen, s_pendCrc;
static uint8_t  s_seqExpect;
static uint8_t  s_gapGate;          /* V2.56: set once this transfer's sender has asked OP_PROGRESS */
static uint8_t  s_dataCount;

/* msTimer of the last commit; see proto.h. Zero at boot, i.e. old enough for the first paint. */
volatile uint32_t g_lastCommitMs;

// -------------------------------------------------------------- answering ---
static void send_frame(uint8_t status, uint8_t detail, const uint8_t *payload)
{
    uint8_t wire[9];
    uint8_t f[8];
    uint8_t i;

    f[0] = status;
    f[1] = detail;
    for (i = 0; i < 6; i++)
        f[2 + i] = payload ? payload[i] : 0;

    UART_SendByte(UART_FRAME_SYNC);          /* 0xA5 + the 8-byte frame */
    UART_Send(f, 8);

    /* V2.1: the same frame on the Mini-USB. WriteAll and not Write, because a dropped byte here
       costs the host a retransmit of the whole object. */
    wire[0] = UART_FRAME_SYNC;
    for (i = 0; i < 8; i++)
        wire[1 + i] = f[i];
    USB_WriteAll(wire, 9, 50);

    ICAN_Send(ID_DOWN, f);                   /* and on the bus, for a CAN host */
}

static void ack(uint8_t status, uint8_t detail)
{
    send_frame(status, detail, 0);
}

// ------------------------------------------------------------------ apply ---
void PROTO_Apply(uint8_t cmd, uint8_t arg)
{
    switch (cmd)
    {
    case APPLY_MODE:
        if (arg < DESIGN_MAX)
        {
            CFG_SetMode(arg);
            CFG_Save();
            g_scene.mode  = arg;
            g_scene.dirty = 1;
        }
        break;
    case APPLY_SETTINGS:
        CFG_Load();
        FONT_LoadAll();
        LAYOUT_LoadAll();
        LAYOUT_Invalidate();               /* the design/background may have changed under the glass */
        /* V2.25: this used to be LCD_Orientation(orientation). Since V2.19 `orientation` is only the
           180-degree flip (0/1), so a raw write put the panel in PORTRAIT (0x08) whatever the design was -
           right after a pack was applied the design was then painted into the wrong frame and the glass went
           black. The geometry comes from the design, through the one resolver. */
        LAYOUT_SetOrientation(CFG_Mode());
        g_scene.mode  = CFG_Mode();
        g_scene.dirty = 1;
        break;
    case APPLY_RESET:
        NVIC_SystemReset();
        break;
    case APPLY_VENDOR:
        g_scene.dirty = 1;                   /* nothing stored: the renderer falls back */
        break;
    case APPLY_FLOOR:
        floor_base = (uint8_t)(arg & 0x3F);
        CFG_Save();
        break;
    case APPLY_WIPE:
        /* V2.54: wipe the pack over CAN. The store is copy-on-write and never reclaims pages, so every pack
           attempt consumes ~1 350 pages (2.7 MB / 2 KB) and the allocation counter eventually reaches its
           limit - after which writes fail with NAK 5 / NAK 7 and objects stop committing. STORE_Wipe() clears
           the directory AND resets nextPage, so the next upload starts from the first data page again. This
           makes the recovery reachable without a console lead (the board is often only on CAN). */
        (void)STORE_Wipe();
        g_scene.dirty = 1;
        break;
    default:
        break;
    }
}

// -------------------------------------------------------- the state machine ---
static void handle_frame(const uint8_t *f)
{
    uint8_t op = f[0];

    switch (op)
    {
    case OP_PING:
    {
        /* V2.50: ANSWER FIRST. This used to print the clock, the panel id, the USB state, the store report,
           the NAND bus AND run a NAND scratch write/read test *before* send_frame() - so on a board whose NAND
           is slow or busy the IDENT never came out at all: the uploader reported "no answer to PING" while the
           node was demonstrably receiving 0x2A0 (an unknown opcode on the same id was NAKed within a
           millisecond) and the doctor's 0x7E0 was answered normally. Measured 2026-11-24 at 500 kbit/s:
             tx 0x2A0 opcode EE -> rx t2A1 8 01 01 00...   (the frame arrives, the node answers)
             tx 0x2A0 PING  x3  -> nothing, and the console went silent too (the main loop was inside this case)
           Same rule as OP_DATA: nothing that touches the NAND may sit between a received frame and its
           answer. The self-report is a console diagnostic - press 'Q' for it. */
        uint8_t ident[8];

        ident[0] = 1;                                        /* model: LCD node      */
        ident[1] = APP_VERSION_MINOR;                        /* one byte: 50 for 2.50 */
        ident[2] = 3;                                        /* font slots           */
        ident[3] = (uint8_t)(STORE_ObjectMask() | (uint8_t)(STORE_PicMask() << 3));   /* V2.28: bits 3..6 = BGD1 0..3 usable */
        ident[4] = STORE_MapCount();
        ident[5] = CFG_Mode();
        ident[6] = 0;
        ident[7] = 0;                                        /* V2.50: was 2 bytes past the end of ident[6] */
        send_frame(2, 0, ident);                             /* status 2 = IDENT - before any console work */
        break;
    }

    case OP_BEGIN:
        s_pendOn    = 1;
        s_pendKind  = f[1];
        s_pendLen   = (uint32_t)f[2] | ((uint32_t)f[3] << 8);
        s_pendCrc   = (uint32_t)f[4] | ((uint32_t)f[5] << 8) |
                      ((uint32_t)f[6] << 16) | ((uint32_t)f[7] << 24);
        s_seqExpect = 0;
        s_dataCount = 0;
        s_gapGate   = 0;                /* V2.56: off until this sender proves it can ask for progress */
        STORE_Abort();
        ack(0, 0);
        break;

    case OP_DATA:
    {
        uint8_t seq = f[1];
        uint8_t payload[6];
        uint8_t rc;

        memcpy(payload, &f[2], 6);

        if (s_pendOn)
        {
            /* The object's index arrives in byte 4 of the first DATA frame, because BEGIN has no free
               byte for it. That byte is the index ONLY for the kinds that carry one there:
                   FNT1 -> the font slot (0..2)        LYT1 -> the design index (0..3)
                   ARR1 -> the arrow index (0..2)      BGD1 -> the design index (0..3)
               MAP1 and SET1 have no index field at all - byte 4 is the row count and the orientation -
               and there is exactly one of each, so they are always stored as index 0.
               Reading payload[4] blindly stored the map as "MAP1 index 4" (its row count), which is
               why IDENT reported objects=0x03 with maps=0 while the map was sitting in NAND. */
            uint8_t objIdx = payload[4];

            if (s_pendKind == STORE_MAP || s_pendKind == STORE_SET)
                objIdx = 0;

            rc = (uint8_t)STORE_Begin(s_pendKind, objIdx, s_pendLen, s_pendCrc);
            s_pendOn = 0;
            if (rc)
            {
                ack(1, rc);
                return;
            }
        }
        if (!STORE_Busy())
        {
            ack(1, 7);                                       /* transfer not open   */
            return;
        }
        if (seq != s_seqExpect)
        {
            /* V2.13 kept one lost frame from killing the whole object by resyncing, but that only moved the
               failure to OP_END (NAK 5): the stream is a plain byte sequence with no offsets, so every frame
               after a loss lands 6 bytes early and no CRC can ever match. Measured consequence: 15/18 and
               14/18 "committed" on every run, always the same large objects - a 1 229 770 B background is
               204 962 frames, and one loss in that many is near-certain.

               V2.56 fixes it at the only place where it can be fixed: a frame that is not next is NOT STORED.
               The store's own accepted count is authoritative, and both senders number DATA frames
               (offset / 6) & 0xFF, so the expected sequence is derivable from it. Rejecting the frame leaves
               the accepted prefix contiguous - nothing is shifted, nothing has to be un-written from NAND -
               and OP_PROGRESS then reports that exact offset, so the host resends the lost frame and
               continues. A loss now costs one frame, not the object.

               This gate is armed only after the sender has asked OP_PROGRESS in THIS transfer (s_gapGate), so a
               sender that cannot resume - the old UART path, for instance - still gets the V2.13 behaviour
               instead of stalling on a resend it has no way to interpret. */
            if (!s_gapGate)
            {
                s_seqExpect = seq;
            }
            else
            {
                uint8_t want = (uint8_t)((STORE_Uploaded() / 6u) & 0xFFu);

                if (seq != want)
                {
                    s_seqExpect = seq;
                    ack(1, 9);                   /* 9 = gap: ask OP_PROGRESS, resend from that offset */
                    return;
                }
            }
        }
        /* V2.49: ACK FIRST, then store - and ack CAN every 16 frames, not 64.
           Why: STORE_Data programs a 2 KB NAND page when its buffer fills (tPROG ~1 ms, sometimes more), and it
           used to do that *before* the ack. At 500 kbit/s a 2 KB page is 341 frames = ~80 ms of wire, so a page
           program inside one frame's handler overflowed the 32-deep RX queue: BEGIN was dropped, the host kept
           streaming, and the node answered NAK 7 ("transfer not open") half an object later.
           The bytes are checked in RAM already (store.c keeps s_upCrcRun over exactly the payload it accepted),
           so "received" and "verified" are separate facts: this ack says received, OP_END's CRC says verified.
           NAND is never allowed to pace CAN - the only cost of acking early is that a length overflow is then
           reported at OP_END instead of here, and STORE_Data's overflow is deterministic from BEGIN's length. */
        s_seqExpect = (uint8_t)(s_seqExpect + 1);
        s_dataCount++;
        if (s_dataCount >= 16)
        {
            s_dataCount = 0;
            ack(0, s_seqExpect);
        }
        rc = (uint8_t)STORE_Data(payload, 6);
        if (rc)
        {
            STORE_Abort();
            ack(1, rc);
            return;
        }
        break;
    }

    case OP_BEGIN2:
        /* Same as OP_BEGIN but the length is 32-bit and the CRC-32 follows in OP_END. The object index
           still arrives in byte 4 of the first DATA frame, exactly as for OP_BEGIN. */
        s_pendOn    = 1;
        s_pendKind  = f[1];
        s_pendLen   = (uint32_t)f[2] | ((uint32_t)f[3] << 8) |
                      ((uint32_t)f[4] << 16) | ((uint32_t)f[5] << 24);
        s_pendCrc   = 0;                                     /* OP_END supplies it */
        s_seqExpect = 0;
        s_dataCount = 0;
        STORE_Abort();
        ack(0, 0);
        break;

    case OP_END:
    {
        uint8_t rc;
        /* Big objects could not fit a CRC-32 into their BEGIN frame, so it arrives here: f[1..4] = CRC-32
           and f[5] = 1 when present. Hosts that declare the CRC in BEGIN send zeros here, which is why
           this is conditional rather than unconditional. */
        if (f[5] == 1)
        {
            STORE_SetExpectedCrc((uint32_t)f[1] | ((uint32_t)f[2] << 8) |
                                 ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 24));
        }
        rc = (uint8_t)STORE_End();
        if (rc)
        {
            ack(1, rc);
            break;
        }
        /* V2.52: ACK FIRST, RELOAD LATER. FONT_Load(0..2) + LAYOUT_LoadAll() read the object that was just
           committed back out of NAND - hundreds of milliseconds for a 100 KB font - and doing that here meant
           the next object's BEGIN arrived while the loop was inside the reload: it was never acknowledged
           ("BEGIN not acked (try 1..6) for object 1 (107769 B)"), so a 2.7 MB pack stalled on its second
           object. The reload is now a flag that main.c honours when the bus is quiet. */
        s_reloadPending = 1;
        /* Tell main.c that an object was just committed: it will hold the repaint back for 3 s, because
           in a pack the next object is already on the wire and a 20 s paint would swallow it. */
        g_lastCommitMs = msTimer;
        ack(0, 0);
        break;
    }

    case OP_APPLY:
        PROTO_Apply(f[1], f[2]);
        ack(0, 0);
        break;

    case OP_READ:
    {
        uint8_t  kind = f[1];
        uint8_t  idx  = f[2];
        uint32_t off  = ((uint32_t)f[3] << 16) | ((uint32_t)f[4] << 8) | (uint32_t)f[5];
        uint32_t len  = (uint32_t)f[6] | ((uint32_t)f[7] << 8);
        uint8_t  buf[6];
        uint32_t done = 0;

        while (done < len)
        {
            uint16_t n = 6;
            if ((len - done) < 6)
                n = (uint16_t)(len - done);                  /* zero-pad the last reply frame */
            memset(buf, 0, sizeof(buf));
            if (STORE_ObjRead(kind, idx, off + done, buf, n) != 0)
                break;
            send_frame(3, 0, buf);                           /* status 3 = DATA reply */
            done += 6;
        }
        ack(0, 0);                                           /* end of the read      */
        break;
    }

    case OP_ABORT:
        STORE_Abort();
        s_pendOn = 0;
        ack(0, 0);
        break;

    case OP_ARM:
        /* V2.56: the sender says it can resume (it will ask OP_PROGRESS and resend from the answer), so from here
           a DATA frame that is not next is refused instead of shifting the stream. Senders that never send this -
           the old UART path, any older tool - keep the V2.13 resync behaviour exactly as before. */
        s_gapGate   = 1;
        s_seqExpect = 0;
        ack(0, 0);
        break;

    case OP_PROGRESS:
    {
        /* V2.55: "how far did you get?" - the answer that makes a CAN upload resumable.
           Answer on 0x2A1: status 5 = PROGRESS, detail 0, D2..D5 = bytes accepted (little endian), D6 = 1 while
           a transfer is open. A single lost frame over CAN used to cost the whole object (the stream shifts and
           only END's CRC notices). Now the host sends a window, asks this, and continues from the byte the node
           really has - so loss costs one window, never the object. Large objects (1.2 MB backgrounds) only
           become possible this way. */
        uint8_t  p[8];
        uint32_t n = STORE_Uploaded();

        /* asking for progress is what arms the V2.56 gap gate for this transfer: only a sender that can resume
           may have frames refused */
        if (STORE_UploadOpen())
            s_gapGate = 1;

        /* no transfer open: report 0 and open=0, so the host can tell "nothing yet" from "in progress" */
        if (!STORE_UploadOpen())
            n = 0;

        p[0] = (uint8_t)(n & 0xFF);
        p[1] = (uint8_t)((n >> 8) & 0xFF);
        p[2] = (uint8_t)((n >> 16) & 0xFF);
        p[3] = (uint8_t)((n >> 24) & 0xFF);
        p[4] = STORE_UploadOpen();
        p[5] = 0;
        p[6] = 0;
        p[7] = 0;
        send_frame(5, 0, p);
        break;
    }

    default:
        ack(1, 1);                                           /* bad opcode           */
        break;
    }
}

// ---------------------------------------------------------------- runtime ---
void PROTO_ShowFloor(uint8_t code, uint8_t arrows)
{
    code &= 0x3F;
    if (g_scene.code == code && g_scene.arrows == arrows)
        return;
    g_scene.code   = code;
    g_scene.arrows = arrows;
    g_scene.dirty  = 1;
}

uint8_t PROTO_LastCrep(void)
{
    return s_crep;
}

const char *PROTO_InfoLine(void)
{
    return MAP_InfoLine();
}

int PROTO_OnFrame(uint16_t id, const uint8_t *data, uint8_t dlc)
{
    /* V2.6: EVERY frame that comes off the bus counts, the alive frame included. Until now the 0x7E0
       branch returned first, so a segment that only carried "NODE ALIVE" counted zero frames and the
       'B' sweep reported "0 frame(s)" at the very rate that was working. */
    g_canFrames++;
    s_canLastMs = (uint16_t)msTimer;
    s_canSeen   = 1;

    /* V2.43: 0x7E0 is the doctor's OWN address - request and answer both travel on it, because a dedicated
       id names the function, not the direction (0x7E0 is not an iCan address, so the controller ignores
       everything sent or received there). Request: d0 = 0, d2 bit0 = 1, d3 = floor (0 = every node).
       Answer: d0 = 'N'. The d0 test is required, not cosmetic: d2 of an answer carries the version major,
       whose bit0 is set for an odd minor/major pair, so without it a node would answer another node's
       answer and two nodes on the bench would echo each other forever. */
    if (id == 0x7E0 && dlc == 8 && data[0] != 0x4E && (data[2] & 0x01))   /* v2.4 bench: NODE ALIVE */
    {
        /* V2.40: CAN DOCTOR. Until now this branch only printed to the console - a node proved "something on
           the bus is alive" and nothing else. Now it ANSWERS on the SAME address with what the shaft
           diagnosis needs:

               data[3] of the request = the floor to interrogate, 0 = every node
               reply: d0 'N', d1 floor (menu "node address", 0..63), d2 version major, d3 version minor,
                      d4 flags (1 = content ready, 2 = pictures present, 4 = out of service now,
                                8 = CAN is not at 100 kbit/s), d5 uptime/5 s, d6 TEC, d7 REC

           One floor at a time, so two nodes can never collide on the answer and "floor 7 did not reply" is a
           statement about floor 7 and not about arbitration. A broadcast (d3 = 0) is for "who is there" only:
           two nodes answering the same id can lose an arbitration, which is why the scan asks floor by floor.
           A node with floor_base = 0 stays silent on purpose - that is "not configured", not a fault. */
        uint8_t want = data[3];
        uint8_t fl   = floor_base;

        UART_Debug("can 7E0: NODE ALIVE (want floor ");
        UART_DebugNum(want);
        UART_Debug(", this node ");
        UART_DebugNum(fl);
        UART_Debug(")\r\n");

        if (want == 0 || want == fl)
        {
            uint8_t  r[8];
            uint32_t esr = CAN1->ESR;

            r[0] = 0x4E;                                     /* 'N' - a node answer */
            r[1] = fl;
            r[2] = (uint8_t)APP_VERSION_MAJOR;
            r[3] = (uint8_t)APP_VERSION_MINOR;
            r[4] = (uint8_t)((STORE_IsReady() ? 1 : 0) |
                             (STORE_PicMask() ? 2 : 0) |
                             (g_scene.oos ? 4 : 0) |
                             ((ICAN_Rate() != 100) ? 8 : 0));
            r[5] = (uint8_t)(msTimer / 5000UL);
            r[6] = (uint8_t)((esr >> 16) & 0xFF);            /* TEC */
            r[7] = (uint8_t)((esr >> 24) & 0xFF);            /* REC */
            ICAN_Send(0x7E0, r);                             /* V2.43: the answer goes back on the same id */
        }
        return 1;
    }

    if (id == ID_UP)
    {
        handle_frame(data);
        return 1;
    }
    if (id == 0x010 && dlc == 8)                             /* the controller's floor frame */
    {
        uint8_t code   = (uint8_t)((data[1] & 0x3F) | ((data[4] & 0x30) << 2));
        uint8_t arrows = (uint8_t)((data[4] >> 4) & 0x03);
        uint8_t floorc = (uint8_t)(data[1] & 0x3F);           /* the 6-bit code alone */
        uint8_t k;
        s_crep = floorc;
        /* TRACE: every floor frame the node takes off the bus, raw and decoded. The glass's number comes
           from nowhere else, so "does the node see the frame?" is answered here instead of guessed from the
           panel. A real bus carries this ~0.6 times a second, so it is not a flood. */
        UART_Debug("can 010:");
        for (k = 0; k < 8; k++)
        {
            UART_Debug(" ");
            UART_DebugHex(data[k]);
        }
        UART_Debug(" -> code=");
        UART_DebugNum(code);
        UART_Debug(" arrows=");
        UART_DebugNum(arrows);
        if (code == 50)
            UART_Debug("  -> OUT OF SERVICE (50)");
        else if (code == 52)
            UART_Debug("  -> OUT OF SERVICE - F (52)");
        UART_Debug("\r\n");

        /* V2.9: 50 and 52 are the two out-of-service codes again - the pack's designer types the wording
         * into the ET_OOS / ET_OOSF elements and the floor box keeps the last real floor underneath.
         *
         *   50  -> ET_OOS   ("Out of Service")
         *   52  -> ET_OOSF  ("Out of Service - F"); 52 + (3<<6) is the vendor's NOSIGNAL_FLOOR and lands
         *         in the same state, so no-signal and oos-f share one box on purpose.
         *
         * V2.8 briefly gave 50 to the map instead; a controller that sends 50 then showed a floor number
         * where the panel must say out-of-service, which is what the field saw.
         */
        if (floorc == 50)
        {
            if (g_scene.oos != 1) { g_scene.oos = 1; g_scene.dirty = 1; }
        }
        else if (floorc == 52)
        {
            if (g_scene.oos != 2) { g_scene.oos = 2; g_scene.dirty = 1; }
        }
        else
        {
            if (g_scene.oos) { g_scene.oos = 0; g_scene.dirty = 1; }
            PROTO_ShowFloor(code, arrows);
        }
        /* Persist what the landing is showing: the controller only sends this frame when the state CHANGES,
           so a restart would otherwise paint the default screen and wait for the next change. */
        CFG_SetScene(g_scene.code, g_scene.arrows, g_scene.oos);
        return 1;
    }
    if ((id == 0x02C || id == 0x02D) && dlc == 8)            /* this landing's call lamps */
    {
        uint8_t idx  = (uint8_t)(floor_base & 0x3F);
        uint8_t mask = (uint8_t)(1U << (idx % 8));
        uint8_t on   = (uint8_t)((data[idx / 8] & mask) ? 1 : 0);
        if (id == 0x02C)
        {
            if (g_scene.callUp != on)
            {
                g_scene.callUp = on;
                g_scene.dirty = 1;
                UART_Debug(on ? "can 02C: call lamp UP on\r\n" : "can 02C: call lamp UP off\r\n");
            }
        }
        else
        {
            if (g_scene.callDn != on)
            {
                g_scene.callDn = on;
                g_scene.dirty = 1;
                UART_Debug(on ? "can 02D: call lamp DOWN on\r\n" : "can 02D: call lamp DOWN off\r\n");
            }
        }
        return 1;
    }
    if (id == ID_STOPS && dlc == 8)                          /* assigned stops bitmask */
    {
        if (memcmp(g_scene.stops, data, 8) != 0)
        {
            memcpy(g_scene.stops, data, 8);
            g_scene.stopsValid = 1;
            g_scene.dirty = 1;
        }
        return 1;
    }

    /* TRACE: a frame the node takes off the bus but does not act on. Printed so that "the bus is alive but
       the display ignores the frame" can be told apart from "nothing arrives at all" - every other line of
       this function only speaks when it *does* something. The real bus carries a handful of these per
       second (0x023 door, 0x031/0x033 panel, 0x0B0/0x0E0 ...), which is nothing at 921 600 baud. */
    {
        uint8_t k;
        UART_Debug("can ");
        /* one call: UART_DebugHex() emits the "0x" itself, so splitting the id in two bytes printed
           "0x00x23" and made the log harder to read than the bus */
        UART_DebugHex(id);
        UART_Debug(" [");
        UART_DebugNum(dlc);
        UART_Debug("]");
        for (k = 0; k < dlc && k < 8; k++)
        {
            UART_Debug(" ");
            UART_DebugHex(data[k]);
        }
        UART_Debug("  (not for this node)\r\n");
    }
    return 0;
}

// ------------------------------------------------------- the byte parser ---
// One parser, both serial carriers. V2.1 added the Mini-USB as a second source of the same bytes:
// proto_byte() does not care whether the byte came from USART1 or from the CDC endpoint, so a frame
// sent over USB is handled exactly like one that arrived on the PROGRAM lead.
static uint8_t  s_inFrame;
static uint8_t  s_count;
static uint8_t  s_buf[8];
static uint32_t s_lastByte;

// ------------------------------------------------------------------ start ---
void PROTO_Init(void)
{
    memset(&g_scene, 0, sizeof(g_scene));
    g_scene.mode = CFG_Mode();
    s_pendOn  = 0;
    s_crep    = 0xFF;
    s_inFrame = 0;
    s_count   = 0;
}

static void proto_byte(uint8_t b)
{
    s_lastByte = msTimer;

    if (!s_inFrame)
    {
        if (b == UART_FRAME_SYNC)
        {
            s_inFrame = 1;
            s_count   = 0;
        }
        else if (b == 'U')
        {
            /* One-byte link test. A single 'U' that comes back as "U OK" proves the wire in both
               directions without knowing anything about frames. Answered on both carriers, because
               which one the host is watching is not something the node needs to know. */
            UART_SendStr("U OK\r\n");
            USB_SendStr("U OK\r\n");
        }
        else if (b == 'L')
        {
            LCD_SelfTest();              /* pin-level LCD report on demand (V2.1) */
        }
        else if (b == 'T')
        {
            /* cycle the bench patterns 1..6 (R, G, B, white, black, colour bars) and freeze the paint
               loop, so "is anything on the glass?" is answered without a re-flash or an instrument */
            static uint8_t pat = 1;
            LCD_TestPattern(pat);
            pat = (uint8_t)(pat >= 6 ? 1 : pat + 1);
        }
        else if (b == 'S')
        {
            /* toggle the padded WR strobe and repaint: if the screen lights up here, the panel needed
               longer write pulses than the vendor's tight loop gives it */
            LCD_SlowMode(lcd_slow ? 0 : 1);
        }
        else if (b == 'N')
        {
            /* Bench test of the cheap path: cycles real floor CODES (2,3,4,5,2,...) through the same entry a
               bus frame uses - a code with no map row keeps the design, so this is a pure number change. The
               render log then says whether it took the partial path and how many ms it cost. Nothing goes on
               the CAN bus, so it is safe next to a live controller. */
            static uint8_t nstep = 0;
            uint8_t frame[8];
            uint8_t code = (uint8_t)(2 + (nstep % 4));

            nstep++;
            memset(frame, 0, sizeof(frame));
            frame[1] = code;                       /* d[1] bits 0-5 = the CREP code */
            UART_Debug("inject 0x010 floor=");
            UART_DebugNum(code);
            UART_Debug("\r\n");
            PROTO_OnFrame(0x010, frame, 8);
            g_scene.dirty = 1;
        }
        else if (b == 'A')
        {
            /* Arrows-only test: keep the floor code, cycle the arrows 0 -> up -> down -> both through the same
               entry a bus frame uses (PROTO_ShowFloor), so the arrow boxes can be watched on their own. On the
               bench this is the quickest way to see that the arrows element paints and that a change to it
               repaints only its own box. */
            static uint8_t astep = 0;
            uint8_t code = g_scene.code ? g_scene.code : 2;

            astep = (uint8_t)((astep + 1) & 3);
            UART_Debug("inject 0x010 arrows=");
            UART_DebugNum(astep);
            UART_Debug(" (floor ");
            UART_DebugNum(code);
            UART_Debug(")\r\n");
            PROTO_ShowFloor(code, astep);
            g_scene.dirty = 1;
        }
        else if (b == 'F')
        {
            /* LCD write-rate probe: fill a known area and print the time, so "how fast can this panel be
               written" becomes a measurement instead of a cycle-count guess. 20 000 px is small enough to
               stay inside the watchdog period (LCD_FillArea feeds it) and large enough to time in ms. */
            uint32_t fT0 = msTimer;
            uint16_t fMs;

            LCD_FillArea(0, 0, 200, 100, 0x00102030UL);
            fMs = (uint16_t)(msTimer - fT0);
            UART_Debug("lcd fill: 20000 px in ");
            UART_DebugNum(fMs);
            UART_Debug(" ms = ");
            UART_DebugNum((uint16_t)(((uint32_t)fMs * 1000UL) / 20000UL));
            UART_Debug(" us/px\r\n");
            g_scene.dirty = 1;                    /* put the picture back on the next pass */
        }
        else if (b == 'R')
        {
            /* NAND call-cost probe. The render log showed ~50 ms per STORE_ObjRead whatever its length;
               this splits that into a call that carries no page read at all (ReadID) and real reads of 64 B
               and 512 B, so "is it the tR wait, the byte loop or the directory" becomes measurable. */
            static uint8_t  nbuf[512];
            uint32_t t0, idT, r64T, r512T, r10T;
            uint16_t i;
            uint8_t  bad = 0;

            t0 = msTimer; (void)NAND_ReadID();                       idT   = msTimer - t0;
            t0 = msTimer; if (STORE_ObjRead(STORE_BG, 0, 0, nbuf, 64) != 0) bad |= 1;  r64T  = msTimer - t0;
            t0 = msTimer; for (i = 0; i < 10; i++) { if (STORE_ObjRead(STORE_BG, 0, 0, nbuf, 64) != 0) bad |= 2; } r10T = msTimer - t0;
            t0 = msTimer; if (STORE_ObjRead(STORE_BG, 0, 0, nbuf, 512) != 0) bad |= 4;  r512T = msTimer - t0;

            UART_Debug("nand: id=");
            UART_DebugNum(idT);
            UART_Debug(" ms  64B=");
            UART_DebugNum(r64T);
            UART_Debug(" ms  x10=");
            UART_DebugNum(r10T);
            UART_Debug(" ms  512B=");
            UART_DebugNum(r512T);
            UART_Debug(" ms  bad=");
            UART_DebugNum(bad);
            UART_Debug("\r\n");
        }
        else if (b == 'Z')
        {
            /* V2.51: wipe the pack. The recovery key for a node whose content is unusable or incomplete - the
               directory is cleared, the pages are released and the node falls back to the vendor look, so the
               next upload starts from a known state instead of on top of a half pack.
                   Z  -> "store wipe: ok (pack removed)", content: none, pack: fonts 0/9 ... */
            int rc = STORE_Wipe();
            UART_Debug("store wipe: ");
            UART_Debug(rc == 0 ? "ok (pack removed)\r\n" : "FAILED (the directory did not commit)\r\n");
            g_scene.dirty = 1;
        }
        else if (b == 'Q')
        {
            /* V2.50: this is the self-report OP_PING used to run BEFORE answering - clock, panel id, USB, the
               store report and a NAND scratch write/read test. It is a console diagnostic, so it lives on the
               console now: pressing Q is the only thing that pays for a NAND test, and a PING on the bus is
               answered immediately instead of after it. */
            UART_Debug("clock: ");
            UART_DebugNum(g_core_hz / 1000UL);
            UART_Debug(" kHz core, ");
            UART_DebugNum(g_apb2_hz / 1000UL);
            UART_Debug(" kHz apb2\r\n");
            UART_Debug("panel: id=");
            UART_DebugHex(LCD_ReadID());
            UART_Debug("\r\n");
            USB_DbgPrint();
            STORE_DbgPrint();
            NAND_DbgPrint();
            /* V2.52: NAND_SelfTestPrint() used to be here too. It writes and reads a scratch page, and with the
               console ring flushed by the main loop that meant Q printed nothing at all (measured: 0 bytes in
               9 s). Q is a diagnostic and must never block; the scratch test stays on its own key ('R'). */
            UART_Debug("Q: done (NAND scratch test is 'R')\r\n");
        }
        else if (b == 'B')
        {
            /* Bit-rate sweep. The node hears edges but decodes no frame, so before blaming the wire:
               program each plausible rate for 1.2 s and count the frames that decode. The rate at which
               frames appear IS the bus rate; if no rate decodes anything, the waveform is not CAN at all
               (transceiver / pair / level) and no register setting will help.
               prescaler = APB1(36 MHz) / (10 tq * bitrate):  36 = 100k, 29 = 125k, 18 = 200k,
               14 = 250k, 7 = 500k */
            static const uint8_t  presets[5] = { 36, 29, 18, 14, 7 };
            static const uint16_t kbps[5]    = { 100, 125, 200, 250, 500 };
            uint8_t i;

            UART_Debug("can sweep: listening 1.2 s at each rate\r\n");
            for (i = 0; i < 5; i++)
            {
                uint16_t n0;
                uint16_t id;
                uint8_t  d[8], l;
                uint32_t t0;

                ICAN_SetBitrate(presets[i]);
                n0 = g_canFrames;
                t0 = msTimer;
                while ((uint32_t)(msTimer - t0) < 1200U)
                {
                    IWDG->KR = 0xAAAA;
                    while (ICAN_Pop(&id, d, &l))      /* the queue is ours while this runs */
                        PROTO_OnFrame(id, d, l);
                }
                UART_Debug("can ");
                UART_DebugNum(kbps[i]);
                UART_Debug("k: ");
                UART_DebugNum((uint16_t)(g_canFrames - n0));
                UART_Debug(" frame(s)\r\n");
            }
            ICAN_SetBitrate(36);
            UART_Debug("can sweep: back to 100 kbit/s\r\n");
        }
        else if (b == 'J')
        {
            /* V2.41: fire a landing call without a button, so the whole path can be checked on the bench with
               only a dongle on the pair:
                   J  -> sends StdId 0x040 + floor, DLC 1, data 3 (up | down)
               What to look for: the frame on the bus (tools\lcd-can-doctor.js / a trace), and - with the
               controller connected - the registration echo 0x02C/0x02D that main.c turns into PA5/PA2, i.e.
               the button lamp. If floor_base is 0 nothing is sent, which is the "not configured" case. */
            UART_Debug("call: floor ");
            UART_DebugNum(floor_base);
            UART_Debug(" -> id ");
            UART_DebugHex((uint32_t)(0x40 + (floor_base & 0x3F)));   /* DebugHex prints its own 0x */
            UART_Debug(" mask 3");
            if (!floor_base)
                UART_Debug("  (floor not configured - nothing sent; set the node address in the menu)");
            else
                ICAN_SendButton(3);
            UART_Debug("\r\n");
        }
        else if (b == 'K')
        {
            /* CAN self test. Two answers in one line each:
                 1. the error counters - has this node EVER seen a dominant bit on CANH/CANL?
                      rec=0 tec=0 lec=0   -> no: the fault is the wire/transceiver, not the decoder
                      rec>0 lec!=0        -> it hears a bus it cannot decode (bit rate or polarity)
                      tec>0 / "bus off"   -> it transmitted with nobody acknowledging
                 2. an internal loopback (SILM+LBKM) of the floor frame 0x010 code 2: TX into its own RX,
                    with the transceiver disconnected from the pin. Passing proves CAN1, the accept-all
                    filter, the RX0 interrupt and the queue are all working. */
            uint8_t rec, tec, lec, state;
            uint8_t frame[8], back[8];
            uint16_t rid = 0;
            uint8_t  ok;

            ICAN_Counters(&rec, &tec, &lec, &state);
            UART_Debug("can: rec=");
            UART_DebugNum(rec);
            UART_Debug(" tec=");
            UART_DebugNum(tec);
            UART_Debug(" lec=");
            UART_DebugNum(lec);
            UART_Debug(" ");
            UART_Debug((state & 0x04) ? "BUS-OFF" : ((state & 0x02) ? "error-passive" : ((state & 0x01) ? "warning" : "ok")));
            UART_Debug("\r\n");

            /* The RX pin itself, because "rec=255 and nothing is delivered" has two very different
               causes: an idle line (transceiver not driving RXD at all) or a line full of edges
               (floating pin picking up the LCD bus, or a real bus at the wrong bit rate). 20 ms is
               ~200 bit times at 100 kbit/s, so a live bus shows tens of edges and an idle line 0.
               The vendor's ican.c has nothing like this; it is only for our own diagnosis. */
            {
                uint8_t  lvl = (uint8_t)((GPIOB->IDR >> 8) & 1U);
                uint8_t  prev = lvl;
                uint16_t edges = 0, frames = 0;
                uint16_t id2;
                uint8_t  d2[8], l2;
                uint32_t t0 = msTimer;

                /* TWO SECONDS, not 20 ms. One frame at 100 kbit/s lasts ~130 us, so a bus that sends a frame per
                   second lands inside a 20 ms window only about 1 % of the time - the old window could not tell a
                   quiet bus from a sparse one, and that is exactly how "the node is deaf" was mis-diagnosed.
                   Frames arriving during the window are decoded too, so nothing is lost and the trace prints. */
                while ((uint32_t)(msTimer - t0) < 2000U)
                {
                    uint8_t v = (uint8_t)((GPIOB->IDR >> 8) & 1U);
                    if (v != prev) { edges++; prev = v; }
                    while (ICAN_Pop(&id2, d2, &l2))
                    {
                        frames++;
                        PROTO_OnFrame(id2, d2, l2);
                    }
                    IWDG->KR = 0xAAAA;
                }
                UART_Debug("can rx  : PB8=");
                UART_DebugNum(lvl);
                UART_Debug("  edges in 2 s=");
                UART_DebugNum(edges);
                UART_Debug("  frames received=");
                UART_DebugNum(frames);
                UART_Debug("\r\n");
            }

            memset(frame, 0, sizeof(frame));
            frame[1] = 0x02;                      /* floor "2", no arrows */
            ok = ICAN_LoopbackTest(0x010, frame, &rid, back);
            UART_Debug(ok ? "can loopback: TX+RX ok, id=" : "can loopback: NO RETURN, id=");
            UART_DebugHex(rid);
            UART_Debug(" code=");
            UART_DebugNum(back[1]);
            UART_Debug("\r\n");

            /* The loopback above runs in SILENT mode, so it says nothing about the wire. This transmits one
               frame on the real pair: ACK means another node is there (so a deaf receiver is an RX-path fault),
               no ACK means the controller is not on this segment. */
            {
                uint8_t  tb = 0, ta = 0;
                uint32_t tsrBits = 0;
                uint8_t  acked = ICAN_TestAck(&tb, &ta, &tsrBits);

                UART_Debug("can ack  : ");
                if (acked)
                {
                    UART_Debug("ACKed by another node - the pair is alive, so a deaf receiver is the RX path\r\n");
                }
                else
                {
                    UART_Debug("NO ACK - nobody else answering on this pair (tec ");
                    UART_DebugNum(tb);
                    UART_Debug("->");
                    UART_DebugNum(ta);
                    UART_Debug(") tsr=");
                    UART_DebugHex(tsrBits);
                    UART_Debug("\r\n");
                }
            }

            /* Put the cell back into a clean normal-mode receive. The loopback above switches SILM/LBKM on and
               off and the ack test loads a mailbox; without this re-init the cell could stay deaf afterwards -
               which is exactly how "K says frames=0" and "the sweep decodes code=50 two seconds later" were
               both measured on the same bus. ICAN_SetBitrate() rewrites BTR (clearing SILM/LBKM) and cycles
               INRQ, and the RX interrupt is re-armed below. */
            ICAN_SetBitrate((uint8_t)CAN_BAUD_PRESCALER);
            CAN1->IER |= CAN_IER_FMPIE0;
            UART_Debug("can: receiver re-armed\r\n");
            if (ok)
                UART_Debug("can: the MCU side receives; if no \"can 0x...\" line appears, suspect the lead before "
                           "the pair - DTR is BOOT0, and with it released this chip runs ST's ROM loader where "
                           "ICAN_Init() never runs (see docs\\lcd-node-usb-and-boot-trace.md 3.1)\r\n");
        }
        else if (b == 'O')
        {
            /* Bench test of the "out of service" path with no bus and no wire: each press injects ONE
               synthetic 0x010 frame through the same entry point a real frame uses (PROTO_OnFrame) and
               then prints what the scene became, plus whether the active layout even carries the boxes.
               50 -> "out of service", 52 -> "out of service - F", 2 -> a real floor (clears the message).
               Nothing goes on the CAN bus: this only feeds the decoder, so it is safe next to a live
               controller (the vendor firmware has no equivalent; it exists because our RX is unproven). */
            static uint8_t step = 0;
            uint8_t frame[8];
            uint8_t code = (uint8_t)((step == 0) ? 50 : ((step == 1) ? 52 : 2));
            Design *d;
            uint8_t i, hasOos = 0, hasOosF = 0;

            memset(frame, 0, sizeof(frame));
            frame[1] = code;                       /* d[1] bits 0-5 = the CREP code, d[4] bits 4-5 = 0 */
            UART_Debug("inject 0x010 code=");
            UART_DebugNum(code);
            UART_Debug("\r\n");
            PROTO_OnFrame(0x010, frame, 8);
            g_scene.dirty = 1;

            UART_Debug("scene: floor=");
            UART_DebugNum(g_scene.code);
            UART_Debug(" arrows=");
            UART_DebugNum(g_scene.arrows);
            UART_Debug(" oos=");
            UART_DebugNum(g_scene.oos);
            UART_Debug("\r\n");

            d = LAYOUT_Get(MAP_Design());        /* the layout the code actually paints (map row) */
            if (d && d->valid)
            {
                for (i = 0; i < d->count; i++)
                {
                    if (d->el[i].type == ET_OOS)  hasOos  = 1;
                    if (d->el[i].type == ET_OOSF) hasOosF = 1;
                }
            }
            UART_Debug("layout boxes: ET_OOS ");
            UART_Debug(hasOos ? "present" : "MISSING");
            UART_Debug(", ET_OOSF ");
            UART_Debug(hasOosF ? "present" : "MISSING");
            UART_Debug("   (MISSING = add it in the designer and re-send the pack)\r\n");

            step = (uint8_t)((step + 1) % 3);
        }
        else if (b == 'C')
        {
            /* Colour pipeline check. Bars on the glass (two paint paths) plus, on the console, the panel's
               own COLMOD/MADCTL and the first 16 bytes of the stored design-0 background - "BGD1", the
               index/w/h/format and then the first pixel as B, G, R, so the bytes on the glass can be
               compared with the bytes in the pack. */
            uint8_t hd[16];
            uint8_t q;

            LCD_ColourTest();
            if (STORE_ObjRead(STORE_BG, 0, 0, hd, sizeof(hd)) == 0)
            {
                UART_Debug("colour: bg0 stored = ");
                for (q = 0; q < 16; q++)
                {
                    UART_DebugHex(hd[q]);
                    UART_Debug(" ");
                }
                UART_Debug("  (BGD1 idx w h fmt then pixel 0 as B G R)\r\n");
            }
            else
            {
                UART_Debug("colour: no BGD1 stored for design 0 (the glass keeps whatever was there)\r\n");
            }
        }
        else if (b == 'G')
        {
            g_grab = 4;                  /* main loop repaints, then grabs at 1/4 scale (213x120) */
        }
        else if (b == 'H')
        {
            g_grab = 8;                  /* 1/8 scale (106x60) */
        }
        else if (b == 'N')
        {
            LCD_TestPattern(0);          /* unfreeze; the loop repaints the scene on the next pass */
            g_scene.dirty = 1;
            UART_SendStr("normal\r\n");
        }
        return;
    }

    s_buf[s_count++] = b;
    if (s_count == 8)
    {
        s_inFrame = 0;
        handle_frame(s_buf);
    }
}

/* V2.6: the CAN half of PROTO_Poll(), on its own.
 *
 * The menu (MENU_Run/MENU_Demo) draws its own pages and never reaches PROTO_Poll. For as long as it was
 * open every frame the bus sent went into the 8-slot queue and was overwritten - one frame is ~130 us at
 * 100 kbit/s - so a 12 s menu meant a scene minutes old, and the first thing on the glass after leaving
 * the menu was whatever had been there when it was entered. The menu now calls this on every pass.
 */
void PROTO_PollCan(void)
{
    uint16_t id;
    uint8_t  data[8], dlc;

    while (ICAN_Pop(&id, data, &dlc))
        PROTO_OnFrame(id, data, dlc);
}

/* ms since the last frame taken off the bus; 0xFFFF before the first one. */
uint16_t PROTO_CanAge(void)
{
    if (!s_canSeen)
        return 0xFFFFU;
    return (uint16_t)(msTimer - s_canLastMs);
}

void PROTO_Poll(void)
{
    /* A frame is 0xA5 + 8 bytes on a 2 Mbaud line, so it arrives in well under a millisecond. If a
       partial frame goes quiet for 50 ms the sync byte was stray (a lone 0xA5 after a cable glitch, for
       instance): drop it and hunt for the next one, otherwise one lost byte desynchronises the parser
       for every frame that follows, which is exactly how an upload ends in sequence errors. */
    if (s_inFrame && (msTimer - s_lastByte) > 50)
    {
        s_inFrame = 0;
        s_count   = 0;
    }

    /* carrier 1: USART1, 0xA5 then the 8-byte frame of §2 */
    while (UART_Available())
        proto_byte(UART_ReadByte());

    /* carrier 2 (V2.1): the Mini-USB CDC ring, same bytes, same parser */
    while (USB_Available())
        proto_byte(USB_ReadByte());

    /* the bus carrier: ican.c queued whatever arrived, we do the work here (never in the ISR,
       because a frame can trigger a NAND write) */
    PROTO_PollCan();
}

uint8_t PROTO_IsBusy(void)
{
    return (uint8_t)(STORE_Busy() || s_pendOn);
}

/* V2.52: consume the "an object was committed, reload the content" flag. main.c calls this when the bus is
   quiet, so the NAND reads that reloading costs never delay the answer to a frame. */
uint8_t PROTO_TakeReload(void)
{
    uint8_t r = s_reloadPending;
    s_reloadPending = 0;
    return r;
}

/* Has the line been quiet for `ms` milliseconds?
 *
 * The painter needs this. LAYOUT_Render() blocks for seconds on this bit-banged bus, and while it runs
 * PROTO_Poll() is never called - so every frame the host streams meanwhile is lost, which is how an upload
 * ends in "END -> NAK 7 (transfer not open)" or in a silent node: the first DATA frame of the next object
 * was dropped, so STORE_Begin() never ran. Gating the paint on a gap in the traffic keeps the renderer out
 * of the host's way without changing what is painted - the commit still marks the scene dirty, it is simply
 * drawn once the upload has finished (which is what the protocol promises anyway: content changes on APPLY).
 */
uint8_t PROTO_Quiet(uint16_t ms)
{
    return (uint8_t)((uint32_t)(msTimer - s_lastByte) > (uint32_t)ms);
}


