//
//  msc.c -- see msc.h. One state machine, one 512-byte buffer, no dynamic memory.
//
#include "msc.h"
#include "disk.h"
#include "uart.h"
#include <string.h>

#define S_IDLE      0
#define S_DATA_IN   1
#define S_DATA_OUT  2
#define S_STATUS    3

#define CSW_OK      0x00
#define CSW_FAILED  0x01

static uint8_t  s_state;
static uint8_t  s_cbw[31];
static uint8_t  s_cbwLen;
static uint8_t  s_csw[13];
static uint16_t s_staPos;
static uint32_t s_tag;

static uint8_t  s_sec[512];                 /* the sector being sent or received */
static const uint8_t *s_txPtr;
static uint16_t s_txLen;
static uint16_t s_txPos;
static uint32_t s_xferRemain;               /* bytes still to move in this data phase */
static uint32_t s_lba;
static uint16_t s_outFill;
static uint8_t  s_outFlush;                 /* a sector is complete and waits for MSC_Poll */
static uint8_t  s_outDiscard;

static uint8_t  s_reply[36];                /* INQUIRY / sense / capacity live here */
static uint8_t  s_senseKey;
static uint8_t  s_flushReq;                 /* SYNCHRONIZE CACHE seen: flush + list the directory */

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

void MSC_Init(void)
{
    s_state       = S_IDLE;
    s_cbwLen      = 0;
    s_staPos      = 0;
    s_xferRemain  = 0;
    s_outFill     = 0;
    s_outFlush    = 0;
    s_outDiscard  = 0;
    s_txPtr       = 0;
    s_txLen       = 0;
    s_txPos       = 0;
    s_senseKey    = 0;
}

/* build the 13-byte CSW and switch to the status phase */
static void msc_status(uint8_t status, uint32_t residue)
{
    s_csw[0] = 0x55;
    s_csw[1] = 0x53;
    s_csw[2] = 0x42;
    s_csw[3] = 0x53;                        /* "USBS" */
    put32(&s_csw[4], s_tag);
    put32(&s_csw[8], residue);
    s_csw[12] = status;
    s_staPos = 0;
    s_state  = S_STATUS;
}

/* send the small reply buffer (INQUIRY, sense, capacity, ...) */
static void msc_reply(uint32_t len)
{
    s_txPtr = s_reply;
    s_txLen = (uint16_t)len;
    s_txPos = 0;
    if (s_xferRemain < len)
        s_txLen = (uint16_t)s_xferRemain;
    if (!s_txLen)
    {
        msc_status(CSW_OK, s_xferRemain);
        return;
    }
    s_state = S_DATA_IN;
}

static void msc_read(uint8_t *cb)
{
    uint32_t lba = get32(&cb[2]);
    uint32_t n = ((uint32_t)cb[7] << 8) | cb[8];

    if (!n || (lba + n) > DISK_SectorCount())
    {
        s_senseKey = 0x21;                  /* LBA out of range */
        msc_status(CSW_FAILED, s_xferRemain);
        return;
    }
    s_lba        = lba;
    s_txPtr      = 0;                       /* 0 = read sectors as we go */
    s_txLen      = 0;
    s_txPos      = 0;
    s_xferRemain = n * 512u;
    s_state      = S_DATA_IN;
}

static void msc_write(uint8_t *cb)
{
    uint32_t lba = get32(&cb[2]);
    uint32_t n = ((uint32_t)cb[7] << 8) | cb[8];

    if (!n || (lba + n) > DISK_SectorCount())
    {
        s_senseKey = 0x21;
        msc_status(CSW_FAILED, s_xferRemain);
        return;
    }
    s_lba        = lba;
    s_xferRemain = n * 512u;
    s_outFill    = 0;
    s_outFlush   = 0;
    s_outDiscard = 0;
    s_state      = S_DATA_OUT;
}

static void msc_inquiry(void)
{
    static const char vid[8] = { 'A', 'U', 'T', 'I', 'N', 'O', 'R', ' ' };
    static const char pid[16] = { 'L', 'C', 'D', ' ', 'N', 'O', 'D', 'E', ' ',
                                  'D', 'I', 'S', 'K', ' ', ' ', ' ' };
    static const char rev[4] = { '1', '.', '0', '0' };
    uint8_t i;

    memset(s_reply, 0, sizeof s_reply);
    s_reply[0] = 0x00;                      /* direct-access block device */
    s_reply[1] = 0x80;                      /* removable medium           */
    s_reply[2] = 0x04;                      /* SPC-2                      */
    s_reply[3] = 0x02;                      /* response data format       */
    s_reply[4] = 31;                        /* additional length          */
    for (i = 0; i < 8; i++)
        s_reply[8 + i] = (uint8_t)vid[i];
    for (i = 0; i < 16; i++)
        s_reply[16 + i] = (uint8_t)pid[i];
    for (i = 0; i < 4; i++)
        s_reply[32 + i] = (uint8_t)rev[i];
    msc_reply(36);
}

static void msc_capacity(void)
{
    put32(&s_reply[0], DISK_SectorCount() - 1);
    put32(&s_reply[4], DISK_SECTOR);
    msc_reply(8);
}

static void msc_format_capacities(void)
{
    memset(s_reply, 0, 12);
    s_reply[3] = 8;                         /* capacity list length */
    put32(&s_reply[4], DISK_SectorCount());
    s_reply[8] = 0x02;                      /* formatted media      */
    s_reply[9]  = (uint8_t)(DISK_SECTOR >> 16);
    s_reply[10] = (uint8_t)(DISK_SECTOR >> 8);
    s_reply[11] = (uint8_t)DISK_SECTOR;
    msc_reply(12);
}

static void msc_sense(void)
{
    memset(s_reply, 0, 18);
    s_reply[0] = 0x70;                      /* current error, fixed format */
    s_reply[2] = s_senseKey;
    s_reply[7] = 10;                        /* additional sense length     */
    msc_reply(18);
    s_senseKey = 0;
}

/* a CBW has just been assembled: decide what the data phase is */
static void msc_cbw(void)
{
    uint8_t *cb;

    if (s_cbw[0] != 0x55 || s_cbw[1] != 0x53 || s_cbw[2] != 0x42 || s_cbw[3] != 0x53)
    {
        s_state = S_IDLE;                   /* not a CBW: wait for a real one */
        return;
    }

    s_tag        = get32(&s_cbw[4]);
    s_xferRemain = get32(&s_cbw[8]);
    cb           = &s_cbw[15];

    switch (cb[0])
    {
    case 0x00:                              /* TEST UNIT READY        */
        msc_status(CSW_OK, s_xferRemain);
        break;

    case 0x03:                              /* REQUEST SENSE          */
        msc_sense();
        break;

    case 0x12:                              /* INQUIRY                */
        msc_inquiry();
        break;

    case 0x1A:                              /* MODE SENSE(6)          */
        s_reply[0] = 3;
        s_reply[1] = 0;
        s_reply[2] = 0;
        s_reply[3] = 0;
        msc_reply(4);
        break;

    case 0x23:                              /* READ FORMAT CAPACITIES */
        msc_format_capacities();
        break;

    case 0x25:                              /* READ CAPACITY(10)      */
        msc_capacity();
        break;

    case 0x28:                              /* READ(10)               */
        msc_read(cb);
        break;

    case 0x2A:                              /* WRITE(10)              */
        msc_write(cb);
        break;

    case 0x1B:                              /* START STOP UNIT        */
    case 0x1E:                              /* PREVENT ALLOW MEDIUM   */
    case 0x2F:                              /* VERIFY(10)             */
        msc_status(CSW_OK, s_xferRemain);
        break;

    case 0x35:                              /* SYNCHRONIZE CACHE(10): the host is done writing */
        s_flushReq = 1;                     /* the NAND work is deferred to MSC_Poll, not done here */
        msc_status(CSW_OK, s_xferRemain);
        break;

    case 0x15:                              /* MODE SELECT(6): swallow the data */
    case 0x55:                              /* MODE SELECT(10)                  */
        s_outFill    = 0;
        s_outFlush   = 0;
        s_outDiscard = 1;
        if (s_xferRemain)
            s_state = S_DATA_OUT;
        else
            msc_status(CSW_OK, 0);
        break;

    default:                                /* illegal request */
        s_senseKey = 0x20;
        msc_status(CSW_FAILED, s_xferRemain);
        break;
    }
}

// ------------------------------------------------------------- the transport ---
void MSC_Poll(void)
{
    /* SYNCHRONIZE CACHE asked for the volume to be made durable: do it here, in thread context, and put
       the resulting directory on the console - that line is the proof that Windows' files really landed
       in the NAND. */
    if (s_flushReq)
    {
        s_flushReq = 0;
        DISK_Flush();
        DISK_DirList();
    }

    /* a completed sector is programmed here, in the main loop - never in the interrupt */
    if (s_outFlush)
    {
        if (!s_outDiscard && DISK_Write(s_lba, s_sec) != 0)
        {
            s_outFlush = 0;
            s_outDiscard = 0;
            msc_status(CSW_FAILED, s_xferRemain);
            return;
        }
        s_outFlush = 0;
        s_lba++;
    }

    if (s_state == S_DATA_OUT && !s_outFlush && s_xferRemain == 0)
    {
        if (!s_outDiscard && s_outFill)
        {
            /* the host ended mid-sector: pad, so the tail of the last cluster is defined */
            memset(&s_sec[s_outFill], 0, (size_t)(512 - s_outFill));
            DISK_Write(s_lba, s_sec);
        }
        s_outFill    = 0;
        s_outDiscard = 0;
        msc_status(CSW_OK, 0);
    }
}

uint8_t MSC_TxPending(void)
{
    if (s_state == S_STATUS)
        return (s_staPos < 13) ? 1 : 0;
    if (s_state == S_DATA_IN)
        return (s_xferRemain || s_txPos < s_txLen) ? 1 : 0;
    return 0;
}

uint16_t MSC_TxGet(const uint8_t **p)
{
    uint16_t n;

    if (s_state == S_STATUS)
    {
        if (s_staPos >= 13)
            return 0;
        n = (uint16_t)(13 - s_staPos);
        if (n > 64)
            n = 64;
        *p = &s_csw[s_staPos];
        s_staPos = (uint16_t)(s_staPos + n);
        return n;
    }

    if (s_state != S_DATA_IN)
        return 0;

    /* the small reply buffer ran out before dCBWDataTransferLength: send the short packet, then status */
    if (s_txPtr && s_txPos >= s_txLen)
    {
        uint32_t rest = s_xferRemain;

        s_xferRemain = 0;
        msc_status(CSW_OK, rest);
        return 0;
    }

    if (s_xferRemain == 0)
        return 0;

    if (s_txPos >= s_txLen)
    {
        if (DISK_Read(s_lba, s_sec) != 0)
        {
            msc_status(CSW_FAILED, s_xferRemain);
            return 0;
        }
        s_lba++;
        s_txPtr = s_sec;
        s_txLen = 512;
        s_txPos = 0;
    }

    n = (uint16_t)(s_txLen - s_txPos);
    if (n > 64)
        n = 64;
    if (n > s_xferRemain)
        n = (uint16_t)s_xferRemain;

    *p = s_txPtr + s_txPos;
    s_txPos = (uint16_t)(s_txPos + n);
    s_xferRemain -= n;
    return n;
}

void MSC_TxDone(void)
{
    if (s_state == S_STATUS)
    {
        if (s_staPos >= 13)
        {
            s_state  = S_IDLE;              /* the host has the CSW: next CBW */
            s_cbwLen = 0;
        }
        return;
    }

    /* the last data packet has been taken: the CSW goes next */
    if (s_state == S_DATA_IN && s_xferRemain == 0 && s_txPos >= s_txLen && !s_txPtr)
        msc_status(CSW_OK, 0);
    else if (s_state == S_DATA_IN && s_xferRemain == 0 && s_txPtr && s_txPos >= s_txLen)
        msc_status(CSW_OK, 0);
}

uint8_t MSC_RxReady(void)
{
    if (s_state == S_IDLE)
        return 1;
    if (s_state == S_DATA_OUT && !s_outFlush)
        return 1;
    return 0;
}

void MSC_RxPacket(const uint8_t *d, uint16_t n)
{
    uint16_t total = n;

    if (s_state == S_IDLE)
    {
        uint16_t i;

        for (i = 0; i < n && s_cbwLen < 31; i++)
            s_cbw[s_cbwLen++] = d[i];
        if (s_cbwLen >= 31)
        {
            s_cbwLen = 0;
            msc_cbw();
        }
        return;
    }

    if (s_state != S_DATA_OUT)
        return;

    while (n && !s_outFlush)
    {
        uint16_t space = (uint16_t)(512 - s_outFill);
        uint16_t take = (n < space) ? n : space;

        if (!s_outDiscard)
            memcpy(&s_sec[s_outFill], d, take);
        s_outFill = (uint16_t)(s_outFill + take);
        d = (const uint8_t *)(d + take);
        n = (uint16_t)(n - take);

        if (s_outFill >= 512)
            s_outFlush = 1;                 /* MSC_Poll programs it, then we re-arm */
    }

    s_xferRemain = (s_xferRemain > total) ? (s_xferRemain - total) : 0;
}
