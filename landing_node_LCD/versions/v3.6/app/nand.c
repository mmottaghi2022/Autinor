//
//  nand.c -- see nand.h. The command sequence is the vendor's (MEM_* in lcd_mem.c), reproduced on
//  the BSRR macros of board.h: CLE for a command, ALE for the address, RE/WE pulses for the data.
//
#include "nand.h"
#include "lcd.h"
#include "uart.h"

#define CMD_READ        0x00
#define CMD_READ_TRUE   0x30
#define CMD_WRITE       0x80
#define CMD_WRITE_TRUE  0x10
#define CMD_ERASE0      0x60
#define CMD_ERASE1      0xD0
#define CMD_READID      0x90
#define CMD_STATUS      0x70
#define CMD_RESET       0xFF

#define ST_ERROR        0x01
#define ST_READY        0x40

#define NAND_TIMEOUT    200000UL

static void nand_cmd(uint8_t c)
{
    NAND_CLE_H;
    BUS_OUT(c);
    NAND_WE_L; NAND_WE_H;
    NAND_CLE_L;
}

static void nand_addr(uint8_t a)
{
    NAND_ALE_H;
    BUS_OUT(a);
    NAND_WE_L; NAND_WE_H;
    NAND_ALE_L;
}

static void nand_write(uint8_t d)
{
    BUS_OUT(d);
    NAND_WE_L; NAND_WE_H;
}

static uint8_t nand_read(void)
{
    uint8_t v;
    NAND_RE_L; NAND_RE_L;
    v = (uint8_t)(BUS_DATA_PORT->IDR & BUS_DATA_MASK);
    NAND_RE_H;
    return v;
}

/* wait for R/B with a budget, then confirm through the status byte.
 *
 * V2.16: the R/B input does NOT read back on this board - it is a floating input that only drifts high
 * after ~33 ms - so this spin is a plain fixed delay and its length must match the OPERATION:
 *   tPROG  ~700 us (page program)      tBERS ~3.5 ms (block erase)      tRST ~5 ms (reset)
 * It used to use NAND_TIMEOUT = 200 000 iterations (~33 ms) for all three, so every page program cost 33 ms
 * while a 1.2 MB picture needs 600 of them: 20 s of pure waiting, and any jitter past the budget turned
 * into NAND_FAIL -> STORE_Data error 6 -> the host saw "NAK 1" and lost the object. */
static uint8_t nand_wait(uint32_t loops)
{
    uint32_t t = loops;

    BUS_DIR_OUT();
    while (!NAND_RB && t--)
        ;

    nand_cmd(CMD_STATUS);
    BUS_DIR_IN();
    {
        uint8_t st = nand_read();
        BUS_DIR_OUT();
        if (st & ST_ERROR)
            return NAND_FAIL;
        if (!(st & ST_READY))
            return NAND_FAIL;
    }
    return NAND_OK;
}

/* Wait for R/B only - deliberately WITHOUT the status command.
 * nand_wait() above sends 0x70 to read the status byte, and doing that between the 0x30 read command and
 * the data reads leaves the chip in status-output mode: every data byte then reads back as the status
 * register (a page read came back as 60 60 60 60 ..., the status value). Program and erase do want the
 * status byte; a read must not touch it. */
static uint8_t nand_wait_ready(void)
{
    /* Measured on this board (console 'R'): a page read costs a FIXED 33 ms whatever its length
       (64 B = 34 ms, 512 B = 33 ms, 10 x 64 B = 334 ms), and the data is always correct. That is this loop
       spinning all NAND_TIMEOUT (200 000) iterations because the chip's R/B pin does not read back here -
       the floating input only drifts high after ~33 ms, long after the data is valid. So: wait tR (40 us
       max for the S34ML) unconditionally, then keep a SHORT bounded poll for anything genuinely slower
       (a read right after an erase), and let the data speak. Program and erase still verify the status byte
       through nand_wait(), which is the authority for those. */
    /* V2.16: no dead poll. tR is all a page read needs (40 us max for the S34ML) and the R/B input never
       reads back here, so the 5 000-iteration spin that used to follow it was pure waste on EVERY read - it
       was ~0.35 ms of the ~1.4 ms a page read cost, i.e. the "NAND lag" on every glyph row and every
       background row of a repaint. */
    volatile uint32_t n = 800;          /* ~800 x 4 cycles = 3 200 cycles = ~44 us at 72 MHz */

    BUS_DIR_OUT();
    while (n--)
        ;
    return NAND_OK;
}

uint8_t NAND_Init(void)
{
    BUS_DIR_OUT();
    NAND_CE_H; NAND_CLE_L; NAND_ALE_L; NAND_WP_L; NAND_RE_H; NAND_WE_H;

    NAND_CE_L;
    nand_cmd(CMD_RESET);
    nand_wait(40000);                   /* V2.16: tRST ~5 ms, not the old fixed ~33 ms */
    NAND_CE_H;

    return (NAND_ReadID() != 0 && NAND_ReadID() != 0xFFFFFFFFUL) ? NAND_OK : NAND_FAIL;
}

uint32_t NAND_ReadID(void)
{
    uint32_t id = 0;

    NAND_CE_L;
    nand_cmd(CMD_READID);
    nand_addr(0x00);
    BUS_DIR_IN();
    id  = (uint32_t)nand_read();
    id |= (uint32_t)nand_read() << 8;
    id |= (uint32_t)nand_read() << 16;
    id |= (uint32_t)nand_read() << 24;
    BUS_DIR_OUT();
    NAND_CE_H;
    return id;
}

// ------------------------------------------------------------- self test ----
/* Writes a known pattern into a scratch block and reads it back, so a storage failure can be read off
 * the UART instead of guessed:
 *     e / w / r : erase, program and read results (0 = OK)
 *     d         : how many of the 32 compared bytes differ
 *     want/got  : the first four bytes each way
 * A "got" that equals "want" shifted by one position means the read cycle samples the bus before the
 * chip has driven the byte; garbage means the address cycles are wrong; d=0 means the page is perfect.
 * Block 900 is far above anything the store allocates (it starts at block 2 and grows upward). */
#define NAND_TEST_BLOCK 900

static uint8_t  s_sftE = 0xFF, s_sftW = 0xFF, s_sftR = 0xFF, s_sftD = 0xFF;
static uint32_t s_sftWant, s_sftGot;

static uint16_t nand_put_s(char *p, const char *s)
{
    uint16_t n = 0;
    while (*s)
        p[n++] = *s++;
    return n;
}

static uint16_t nand_put_hex(char *p, uint32_t v)
{
    uint8_t shift, i;

    for (i = 0; i < 8; i++)
    {
        shift = (uint8_t)((7 - i) * 4);
        p[i] = (char)((((v >> shift) & 0x0F) < 10) ? ('0' + ((v >> shift) & 0x0F))
                                                   : ('A' + ((v >> shift) & 0x0F) - 10));
    }
    return 8;
}

void NAND_SelfTest(void)
{
    static uint8_t tw[32], tr[32];
    uint32_t page = (uint32_t)NAND_TEST_BLOCK * NAND_PAGES_PER_BLK;
    uint8_t  i;

    for (i = 0; i < (uint8_t)sizeof(tw); i++)
        tw[i] = (uint8_t)(0xA5 ^ (uint8_t)(i * 0x11));
    for (i = 0; i < (uint8_t)sizeof(tr); i++)
        tr[i] = 0;

    s_sftE = NAND_EraseBlock(NAND_TEST_BLOCK);
    s_sftW = NAND_WritePage(tw, page, 0, (uint16_t)sizeof(tw));
    s_sftR = NAND_ReadPage(tr, page, 0, (uint16_t)sizeof(tr));

    s_sftD = 0;
    for (i = 0; i < (uint8_t)sizeof(tw); i++)
        if (tw[i] != tr[i])
            s_sftD++;

    s_sftWant = ((uint32_t)tw[0] << 24) | ((uint32_t)tw[1] << 16) | ((uint32_t)tw[2] << 8) | tw[3];
    s_sftGot  = ((uint32_t)tr[0] << 24) | ((uint32_t)tr[1] << 16) | ((uint32_t)tr[2] << 8) | tr[3];
}

/* print the result of the last NAND_SelfTest() - no bus traffic, so it is safe inside a reply */
void NAND_SelfTestPrint(void)
{
    static char line[96];
    uint16_t n = 0;

    n += nand_put_s(&line[n], "nand test e=");
    line[n++] = (char)('0' + (s_sftE & 0x0F));
    n += nand_put_s(&line[n], " w=");
    line[n++] = (char)('0' + (s_sftW & 0x0F));
    n += nand_put_s(&line[n], " r=");
    line[n++] = (char)('0' + (s_sftR & 0x0F));
    n += nand_put_s(&line[n], " d=");
    line[n++] = (char)('0' + ((s_sftD / 10) % 10));
    line[n++] = (char)('0' + (s_sftD % 10));
    n += nand_put_s(&line[n], " want=");
    n += nand_put_hex(&line[n], s_sftWant);
    n += nand_put_s(&line[n], " got=");
    n += nand_put_hex(&line[n], s_sftGot);
    line[n++] = '\r';
    line[n++] = '\n';
    line[n]   = 0;

    UART_Debug(line);
}

/* Diagnostics: what the NAND bus actually reads. Printed once at boot, next to the store line.
   Distinguishes the three very different failures that all look like "NAND_Init failed":
     id=0x00000000  bus reads low   - chip absent, unpowered, or no pull-ups on PC0..PC7
     id=0xFFFFFFFF  bus reads high  - chip absent (pull-ups) or CE/ALE/CLE never asserted
     a real id      chip answers     - the sequence is right, the ID check was the problem
   rb is the R/B pin as sampled, st is the status byte (0x40 = ready, bit0 = error). */
void NAND_DbgPrint(void)
{
    static char line[64];
    uint16_t n = 0;
    uint32_t id = NAND_ReadID();
    uint8_t  st = NAND_ReadStatus();
    uint8_t  shift;

    n += (uint16_t)0;
    line[n++] = 'n'; line[n++] = 'a'; line[n++] = 'n'; line[n++] = 'd';
    line[n++] = ' ';
    line[n++] = 'i'; line[n++] = 'd'; line[n++] = '=';
    line[n++] = '0'; line[n++] = 'x';
    for (shift = 32; shift > 0; shift -= 4)
    {
        uint8_t v = (uint8_t)((id >> (shift - 4)) & 0x0F);
        line[n++] = (char)(v < 10 ? ('0' + v) : ('A' + v - 10));
    }
    line[n++] = ' ';
    line[n++] = 'r'; line[n++] = 'b'; line[n++] = '=';
    line[n++] = NAND_RB ? '1' : '0';
    line[n++] = ' ';
    line[n++] = 's'; line[n++] = 't'; line[n++] = '=';
    line[n++] = '0'; line[n++] = 'x';
    line[n++] = (char)(((st >> 4) < 10) ? ('0' + (st >> 4)) : ('A' + (st >> 4) - 10));
    line[n++] = (char)(((st & 0x0F) < 10) ? ('0' + (st & 0x0F)) : ('A' + (st & 0x0F) - 10));
    line[n++] = '\r';
    line[n++] = '\n';
    line[n]   = 0;

    UART_Debug(line);
}

uint8_t NAND_ReadStatus(void)
{
    uint8_t st;
    NAND_CE_L;
    nand_cmd(CMD_STATUS);
    BUS_DIR_IN();
    st = nand_read();
    BUS_DIR_OUT();
    NAND_CE_H;
    return st;
}

uint8_t NAND_ReadPage(uint8_t *buf, uint32_t page, uint16_t addrInPage, uint16_t len)
{
    uint16_t i;

    NAND_CE_L;
    nand_cmd(CMD_READ);
    nand_addr((uint8_t)(addrInPage & 0xFF));
    nand_addr((uint8_t)((addrInPage >> 8) & 0x0F));
    nand_addr((uint8_t)(page & 0xFF));
    nand_addr((uint8_t)((page >> 8) & 0xFF));
    nand_addr((uint8_t)((page >> 16) & 0xFF));
    nand_cmd(CMD_READ_TRUE);

    if (nand_wait_ready() != NAND_OK) { NAND_CE_H; return NAND_FAIL; }

    BUS_DIR_IN();
    for (i = 0; i < len; i++)
        buf[i] = nand_read();
    BUS_DIR_OUT();
    NAND_CE_H;
    return NAND_OK;
}

uint8_t NAND_WritePage(const uint8_t *buf, uint32_t page, uint16_t addrInPage, uint16_t len)
{
    uint16_t i;
    uint8_t  rc;

    NAND_CE_L;
    NAND_WP_H;                                 /* the vendor raises WP only for program/erase */
    nand_cmd(CMD_WRITE);
    nand_addr((uint8_t)(addrInPage & 0xFF));
    nand_addr((uint8_t)((addrInPage >> 8) & 0x0F));
    nand_addr((uint8_t)(page & 0xFF));
    nand_addr((uint8_t)((page >> 8) & 0xFF));
    nand_addr((uint8_t)((page >> 16) & 0xFF));
    for (i = 0; i < len; i++)
        nand_write(buf[i]);
    nand_cmd(CMD_WRITE_TRUE);

    rc = nand_wait(8000);               /* V2.16: tPROG ~700 us, not ~33 ms - a 1.2 MB picture is 600 of these */
    NAND_CE_H;
    NAND_WP_L;                                 /* back to protected, like the vendor's idle state */
    return rc;
}

uint8_t NAND_EraseBlock(uint32_t block)
{
    uint8_t  rc;
    uint32_t page = block * NAND_PAGES_PER_BLK;

    NAND_CE_L;
    NAND_WP_H;                                 /* erase needs WP released, as the vendor does */
    nand_cmd(CMD_ERASE0);
    nand_addr((uint8_t)(page & 0xFF));
    nand_addr((uint8_t)((page >> 8) & 0xFF));
    nand_addr((uint8_t)((page >> 16) & 0xFF));
    nand_cmd(CMD_ERASE1);

    rc = nand_wait(30000);              /* V2.16: tBERS ~3.5 ms; an object's blocks are erased one by one */
    NAND_CE_H;
    NAND_WP_L;
    return rc;
}

uint8_t NAND_IsErased(uint32_t page)
{
    static uint8_t buf[512];
    uint16_t off;
    uint16_t i;

    for (off = 0; off < NAND_PAGE_SIZE; off += (uint16_t)sizeof(buf))
    {
        if (NAND_ReadPage(buf, page, off, (uint16_t)sizeof(buf)) != NAND_OK)
            return 0;
        for (i = 0; i < sizeof(buf); i++)
            if (buf[i] != 0xFF)
                return 0;
    }
    return 1;
}

/* Stream bytes from NAND straight into the panel: one read command per 512 bytes, 3-byte pixels out.
   The caller must have set the panel window first (LCD_Window). Backgrounds are far too big for
   20 KB of RAM, so this is how they are drawn. */
/* Stream bytes from NAND straight into the panel: 3 bytes per pixel in the node's own order
   (0x00BBGGRR, so B, G, R on the wire), no delays on the bus, one NAND read per up-to-1 KB chunk.
 *
 * Pixel alignment is the whole point here. A chunk ends wherever the NAND page ends, and 2048 (or 512)
 * is not a multiple of 3: the old loop wrote only whole pixels of each chunk and DROPPED the 1-2 trailing
 * bytes, so the next chunk started mid-pixel and every pixel after the first page boundary was shifted by
 * one byte - i.e. a raw picture came out with scrambled colours from row 3 onward. The leftovers are now
 * carried into the next chunk, so the byte stream is contiguous across page boundaries.
 */
uint8_t NAND_StreamToLCD(uint32_t byteAddr, uint32_t len)
{
    /* Verbatim the vendor's MEM_Direct_LCD (5inch display ips/.../lcd_mem.c:1050-1133).
       On this board the Winbond NAND and the ILI9806 share the data bus, so a NAND read cycle IS a panel
       write cycle: pulling NAND RE low puts the byte on the bus and pulling LCD WR low latches it - both
       in ONE BSRR write - and the second write raises both again, which advances the NAND and ends the
       strobe. Two register writes per byte, no data-port write, no RAM buffer.

       This replaces "read the page into a 2 KB buffer with NAND_ReadPage, then write every byte out with
       BUS_OUT + WR_L + WR_H" (four bus writes plus a copy, per byte). That is why a picture crawled: the
       vendor pushes a whole 854x480x3 frame straight from NAND to glass. */
    while (len)
    {
        uint32_t pageNo = byteAddr / NAND_PAGE_SIZE;
        uint16_t off    = (uint16_t)(byteAddr % NAND_PAGE_SIZE);
        uint16_t chunk  = (uint16_t)(NAND_PAGE_SIZE - off);
        uint16_t i;

        if ((uint32_t)chunk > len)
            chunk = (uint16_t)len;

        NAND_CE_L;
        nand_cmd(CMD_READ);
        nand_addr((uint8_t)(off & 0xFF));
        nand_addr((uint8_t)((off >> 8) & 0x0F));
        nand_addr((uint8_t)(pageNo & 0xFF));
        nand_addr((uint8_t)((pageNo >> 8) & 0xFF));
        nand_addr((uint8_t)((pageNo >> 16) & 0xFF));
        nand_cmd(CMD_READ_TRUE);

        if (nand_wait_ready() != NAND_OK)
        {
            NAND_CE_H;
            return NAND_FAIL;
        }

        BUS_DIR_IN();                      /* the NAND drives the shared bus; the panel only latches */
        for (i = 0; i < chunk; i++)
        {
            BUS_CTRL_PORT->BSRR = HI(PIN_NAND_RE) | HI(PIN_LCD_WR);   /* RE low  + WR low  */
            BUS_CTRL_PORT->BSRR = LO(PIN_NAND_RE) | LO(PIN_LCD_WR);   /* RE high + WR high */
        }
        BUS_DIR_OUT();
        NAND_CE_H;

        byteAddr += chunk;
        len      -= chunk;
        IWDG->KR = 0xAAAA;
    }
    return NAND_OK;
}

