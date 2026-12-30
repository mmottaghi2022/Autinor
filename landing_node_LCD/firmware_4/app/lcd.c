//
//  lcd.c -- see lcd.h. Register level, no library: the panel is written at ~3.5 MB/s and every
//  layer of indirection shows up as flicker on a floor change.
//
#include "lcd.h"
#include "uart.h"
#if ENABLE_MINI_USB
#include "usb.h"                                 /* the Mini-USB console line, V4.0 switch (app.h) */
#endif
#include "config.h"

/* Write-timing knob. 0 = the vendor's tight strobe (~40 ns at 72 MHz, the code that works on the
   vendor's own board), 1 = padded (a few hundred ns per strobe). Selectable from the console ('S'),
   because the read-back test in LCD_SelfTest is what decides whether the panel needs it: if a fast
   write does not latch but a padded one does, the pulse is too short and every write in this file has
   to be padded - including the init table and the pixel loop. */
uint8_t lcd_slow = 0;

#define LCD_NOP4()          do { __NOP(); __NOP(); __NOP(); __NOP(); } while (0)
#define LCD_BUS_DELAY()     do { if (lcd_slow) { LCD_NOP4(); LCD_NOP4(); } } while (0)

uint16_t LCD_W = PANEL_W_LANDSCAPE;
uint16_t LCD_H = PANEL_H_LANDSCAPE;

/* one init script entry: command, then n data bytes; n = 0xFE delays, n = 0xFF ends */
typedef struct {
    uint8_t cmd;
    uint8_t n;
    uint8_t d[24];                     /* 0xBC needs 21 - d[17] silently truncated the GIP setup,
                                          which left the gate driver unconfigured: backlight on, panel
                                          black (the vendor sends all 21 bytes, lcd_mem.c:353-374) */
} InitCmd;

static const InitCmd s_init[] = {
    { 0xFF, 3, { 0xFF, 0x98, 0x06 } },                      /* EXTC enable             */
    { 0xBA, 1, { 0xE0 } },                                  /* SPI interface setting   */
    { 0xBC, 21,{ 0x03,0x0F,0x63,0x69,0x01,0x01,0x1B,0x11,0x70,0x73,0xFF,0xFF,0x08,0x09,0x05,0x00,0xEE,0xE2,0x01,0x00,0xC1 } },
    { 0xBD, 8, { 0x01,0x23,0x45,0x67,0x01,0x23,0x45,0x67 } },
    { 0xBE, 9, { 0x00,0x22,0x27,0x6A,0xBC,0xD8,0x92,0x22,0x22 } },
    { 0xC7, 1, { 0x1E } },                                  /* VCOM                    */
    { 0xED, 3, { 0x7F,0x0F,0x00 } },                        /* EN_volt_reg             */
    { 0xC0, 3, { 0xE3,0x0B,0x00 } },                        /* power control 1         */
    { 0xFC, 1, { 0x08 } },
    { 0xDF, 6, { 0x00,0x00,0x00,0x00,0x00,0x02 } },         /* engineering setting     */
    { 0xF3, 1, { 0x74 } },                                  /* DVDD voltage            */
    { 0xB4, 3, { 0x00,0x00,0x00 } },                        /* inversion control       */
    { 0xF7, 1, { 0x81 } },                                  /* 480x854                 */
    { 0xB1, 3, { 0x00,0x10,0x14 } },                        /* frame rate              */
    { 0xF1, 3, { 0x29,0x8A,0x07 } },                        /* panel timing            */
    { 0xF2, 4, { 0x40,0xD2,0x50,0x28 } },
    { 0xC1, 4, { 0x17,0x85,0x85,0x20 } },                   /* power control 2         */
    { 0xE0, 16,{ 0x00,0x0C,0x15,0x0D,0x0F,0x0C,0x07,0x05,0x07,0x0B,0x10,0x10,0x0D,0x17,0x0F,0x00 } },
    { 0xE1, 16,{ 0x00,0x0D,0x15,0x0E,0x10,0x0D,0x08,0x06,0x07,0x0C,0x11,0x11,0x0E,0x17,0x0F,0x00 } },
    { 0x34, 0, { 0 } },                                     /* tearing effect off      */
    /* The two commands that actually switch the glass on are sent as REAL commands and the waits are
       separate entries. V2.1 wrote them as `{ 0x11, 0xFE, {120} }`, and 0xFE means "this entry is only a
       delay" to the loop below - so 0x11 and 0x29 were consumed as 120 ms and 10 ms of waiting and the
       panel stayed in sleep with the display off, while every other register latched normally. That is
       why the ID answered, the init read back 0x77, and the screen stayed black. */
    { 0x11, 0, { 0 } },                                     /* sleep out               */
    { 0x00, 0xFE, { 120 } },                                /* ... wait 120 ms         */
    { 0x3A, 1, { 0x77 } },                                  /* 18-bit colour: 3 B/px   */
    { 0x13, 0, { 0 } },                                     /* normal display mode on  */
    { 0x29, 0, { 0 } },                                     /* display on              */
    { 0x00, 0xFE, { 20 } },                                 /* ... settle              */
    { 0x00, 0xFF, { 0 } }
};

/* Write timing taken verbatim from the vendor (lcd_mem.c:207-228). The `BSRR = 0` write before each
   strobe is not decoration: it is a write to the SAME port as WR, which orders the bus value onto the
   pins before WR falls. Without it the data write and the strobe can retire back-to-back at 72 MHz and
   the ILI9806 latches the previous byte - the init table and the 0xD3 ID read both come out wrong, and
   the panel looks dead although it is not. */
static void lcd_cmd(uint8_t c)
{
    LCD_CS_L;                           /* asserted once, as the vendor does, and kept low */
    LCD_DC_L; LCD_WR_H; LCD_RD_H;
    BUS_OUT(c);
    BUS_CTRL_PORT->BSRR = 0;            /* flush: data settled before WR falls */
    LCD_BUS_DELAY();
    LCD_WR_L;
    LCD_BUS_DELAY();
    LCD_WR_H;
    LCD_DC_H;
}

static void lcd_data(uint8_t d)
{
    LCD_DC_H; LCD_WR_H; LCD_RD_H;
    BUS_OUT(d);
    BUS_CTRL_PORT->BSRR = 0;            /* same flush for data bytes */
    LCD_BUS_DELAY();
    LCD_WR_L;
    LCD_BUS_DELAY();
    LCD_WR_H;
}

static uint8_t lcd_read(void);          /* defined below: LCD_Init verifies the wake-up with it */

static void busy_ms(uint16_t ms)
{
    uint32_t end = msTimer + ms;
    while ((int32_t)(msTimer - end) < 0) { IWDG->KR = 0xAAAA; }
}

void LCD_Init(void)
{
    const InitCmd *p;

    /* Control pins on PORTB: outputs 50 MHz push-pull, except the two inputs.
       V2.1a: the first version wrote CRL = CRH = 0x33333333 blindly, which also made
         - PB8/PB9 (CAN_RX/CAN_TX after the CAN1 remap) push-pull outputs driven LOW, i.e. the node
           held the CAN bus DOMINANT from here until ICAN_Init() ran about a second later; and
         - PB7 (BL_PWM, the backlight enable) an output at 0, while the vendor firmware never touches
           PB7 at all - a known-good board simply leaves that pin as it comes out of reset.
       So: PB8/PB9 are masked out and left to ican.c, and PB7 stays an input like on the vendor board.
       PB5 (FL_RB, the NAND ready/busy) is the one input in this port that the LCD needs to respect. */
    RCC->APB2ENR |= RCC_APB2ENR_IOPBEN | RCC_APB2ENR_IOPCEN | RCC_APB2ENR_AFIOEN;
    BUS_CTRL_PORT->CRH = (BUS_CTRL_PORT->CRH & ~0xFFFFFF00UL)   /* PB8/PB9 untouched: CAN owns them */
                       |  0x33333300UL;                         /* PB10-PB15 outputs               */
    /* PB3 is left a FLOATING INPUT, exactly as the vendor leaves it: after GPIO_Remap_SWJ_Disable it is a
       plain GPIO still in its reset state (input floating), and the vendor never writes its CRL nibble
       (lcd_mem.c:320-332 only touches PB15,13,0,14,6 / PB1,2,4,5,10,11,12). V2.1 wrote 3 there, i.e. a
       push-pull output driven LOW - the only firmware on this board that drives that net. */
    BUS_CTRL_PORT->CRL = 0x43834333UL;  /* PB0-PB2 out, PB3 IN (vendor leaves it alone), PB4 out,
                                           PB5 in pull-up (vendor: Pin_Config(MEM_PIN_RB,8)),
                                           PB6 out, PB7 in (BL_PWM, unused)                        */
    BUS_DIR_OUT();
    /* Idle state, checked line by line against the vendor's LCD_Init() (lcd_mem.c:315-316):
         LCD : CS# LOW, DC high, RD# high, WR# high, RST high
         NAND: CE# HIGH (deselected - it shares PC0-PC7 with the panel), RE#/WE# high,
               WP# LOW (protected), ALE/CLE low
       READ THE MACRO NAMES CAREFULLY (board.h:47-48): HI(p) writes the BSRR *clear* half, i.e. it
       drives the pin LOW; LO(p) writes the set half, i.e. HIGH. They name BSRR halves, not levels -
       so HI(PIN_NAND_CE) would SELECT the NAND and put it on the bus we are clocking. That mistake was
       made once while re-reading the vendor code; the line below is the correct one. */
    BUS_CTRL_PORT->BSRR = HI(PIN_LCD_CS)                        /* CS# LOW, as the vendor */
                        | LO(PIN_LCD_DC) | LO(PIN_LCD_RD)
                        | LO(PIN_LCD_WR) | LO(PIN_LCD_RST)
                        | LO(PIN_NAND_CE) | LO(PIN_NAND_RE) | LO(PIN_NAND_WE)
                        | HI(PIN_NAND_WP) | HI(PIN_NAND_ALE) | HI(PIN_NAND_CLE);

    LCD_RST_L;
    busy_ms(150);
    LCD_RST_H;
    busy_ms(250);

    for (p = s_init; p->n != 0xFF; p++)
    {
        uint8_t i;
        if (p->n == 0xFE)
        {
            busy_ms(p->d[0]);
            continue;
        }
        lcd_cmd(p->cmd);
        for (i = 0; i < p->n; i++)
            lcd_data(p->d[i]);
    }

    /* Prove the wake-up took effect instead of assuming it. RDDPM (0x0A) returns its payload on the
       second byte after the command (the first is a dummy): bit3 = sleep out, bit4 = display on.
       0x08 = awake but display off, which is what a panel with 0x11/0x29 never sent looks like. */
    {
        uint8_t pm;
        lcd_cmd(0x0A);
        lcd_read();                          /* dummy */
        pm = lcd_read();
        UART_Debug("lcd: power mode 0x");
        UART_DebugHex(pm);
        UART_Debug("  sleep_out=");
        UART_DebugNum((pm >> 3) & 1);
        UART_Debug(" display_on=");
        UART_DebugNum((pm >> 4) & 1);
        UART_Debug(((pm >> 4) & 1) ? "\r\n" : "  <-- the panel is NOT displaying\r\n");
    }
}

/* MADCTL, and what "+180 degrees" really is.
 *
 *   MV 0x20 row/column exchange, MX 0x40 column order, MY 0x80 row order, BGR 0x08
 *
 * A 180-degree rotation of the *visible image* is the product of the two mirrors, so the mode for "the same
 * frame the other way up" is the mode XOR (MX|MY) = XOR 0xC0:
 *
 *   portrait  0x08 -> 0xC8   (MV=0: the mirrors commute, this one was always right)
 *   landscape 0x68 -> 0xA8   (MV=1: MX|MV -> MY|MV)
 *
 * V2.21: the landscape case used to write 0x28. That is 0x68 with MX cleared, i.e. a MIRROR of the landscape
 * frame, not a rotation - the whole design came out mirrored left-right when ROTATE was on ("by rotate 180 I
 * meant the node loaded upside down, now it is mirrored"). 0x28 is the 180-degree of 0xE8, not of 0x68.
 * Sanity check against the common driver tables for this controller family: their rotation 0 = MX (0x48) and
 * rotation 2 = MY (0x88); 0x48 ^ 0xC0 = 0x88, the same rule, and rotation 1 = MV (0x28) pairs with
 * MX|MY|MV (0xE8) = 0x28 ^ 0xC0. */
void LCD_Orientation(uint8_t mode)
{
    lcd_cmd(0x36);                              /* MADCTL */
    switch (mode & 3)
    {
    case 0:  lcd_data(0x08); LCD_W = PANEL_W_PORTRAIT;  LCD_H = PANEL_H_PORTRAIT;  break;
    case 1:  lcd_data(0x68); LCD_W = PANEL_W_LANDSCAPE; LCD_H = PANEL_H_LANDSCAPE; break;
    case 2:  lcd_data(0xC8); LCD_W = PANEL_W_PORTRAIT;  LCD_H = PANEL_H_PORTRAIT;  break;
    default: lcd_data(0xA8); LCD_W = PANEL_W_LANDSCAPE; LCD_H = PANEL_H_LANDSCAPE; break;   /* V2.21: was 0x28 = mirror */
    }
}

/* One byte read from the panel, exactly as the vendor's LCD_ReadData() does it: bus to input, DC high
   (data), a read strobe with settling NOPs, sample, release, bus back to output. The settling time
   matters: the ILI9806 needs the data valid before RD rises. */
static uint8_t lcd_read(void)
{
    uint8_t d;

    BUS_DIR_IN();
    LCD_DC_H; LCD_WR_H; LCD_RD_H;
    __NOP(); __NOP(); __NOP(); __NOP();
    LCD_RD_L; LCD_RD_L;
    __NOP(); __NOP(); __NOP(); __NOP();
    __NOP(); __NOP(); __NOP(); __NOP();
    d = (uint8_t)(BUS_DATA_PORT->IDR & BUS_DATA_MASK);
    LCD_RD_H;
    __NOP(); __NOP(); __NOP(); __NOP();
    BUS_DIR_OUT();
    return d;
}

/* Generic register read: command, two dummies (the vendor's shape), then two bytes. Used to answer the
   one question the ID read cannot: "does the panel LATCH what we write?" - the ID register answers even
   when no write has ever reached the controller, so a dead WR strobe looks exactly like a healthy bus. */
static uint16_t lcd_readReg(uint8_t cmd)
{
    uint16_t v;

    lcd_cmd(cmd);
    lcd_read();                         /* dummy 1 */
    lcd_read();                         /* dummy 2 */
    v = (uint16_t)(lcd_read() << 8);
    v |= (uint16_t)lcd_read();
    return v;
}

/* The same data write with a padded strobe: if the ILI9806 needs a longer WR pulse / data setup than
   the tight loop in lcd_data() gives it at 72 MHz, this is the variant that will latch. Comparing the
   two read-backs separates "timing" from "not connected". */
static void lcd_data_slow(uint8_t d)
{
    LCD_DC_H; LCD_WR_H; LCD_RD_H;
    BUS_OUT(d);
    BUS_CTRL_PORT->BSRR = 0;
    __NOP(); __NOP(); __NOP(); __NOP();
    LCD_WR_L;
    __NOP(); __NOP(); __NOP(); __NOP(); __NOP(); __NOP();
    LCD_WR_H;
    __NOP(); __NOP(); __NOP(); __NOP();
}

uint32_t LCD_ReadID(void)
{
    uint32_t id1, id2;

    /* Copied read for read from the vendor's LCD_ReadID() (lcd_mem.c:273-284): command 0xD3, then TWO
       dummy reads, then two bytes. Its own boot log prints this as "LCD_READ_CODE: 009806", i.e. 0x98
       0x06 after the two dummies. V2.1 did one dummy and two bytes, which returned [dummy,dummy,0x98]
       and dropped the 0x06 - the ID was misaligned by a byte even when the panel answered. */
    lcd_cmd(0xD3);
    lcd_read();                         /* dummy 1 */
    lcd_read();                         /* dummy 2 */
    id1 = lcd_read();                   /* 0x98    */
    id2 = lcd_read();                   /* 0x06    */

    return (id1 << 8) | id2;
}

void LCD_SelfTest(void)
{
    static const uint8_t pat[2] = { 0x55, 0xAA };
    uint32_t b;
    uint8_t  i;

    /* 1. the 8 data lines: what we write, what the output register holds, what the PAD reads back */
    UART_Debug("lcdtest: data bus (PC0-7)\r\n");
    for (i = 0; i < 2; i++)
    {
        uint8_t odr, pad;

        BUS_DIR_OUT();
        BUS_OUT(pat[i]);
        odr = (uint8_t)(BUS_DATA_PORT->ODR & BUS_DATA_MASK);
        pad = (uint8_t)(BUS_DATA_PORT->IDR & BUS_DATA_MASK);

        UART_Debug("  wrote ");
        UART_DebugHex(pat[i]);
        UART_Debug(" reg ");
        UART_DebugHex(odr);
        UART_Debug((odr == pat[i]) ? " ok" : " FAIL");
        UART_Debug("  pad ");
        UART_DebugHex(pad);
        UART_Debug((pad == pat[i]) ? " ok\r\n" : " (pad differs from what we drive)\r\n");
    }

    /* 2. the control lines: the level actually present on the pad while we drive it high */
    LCD_CS_H; LCD_DC_H; LCD_WR_H; LCD_RD_H; LCD_RST_H;
    b = BUS_CTRL_PORT->IDR;
    UART_Debug("lcdtest: control pads  CS=");
    UART_DebugNum((b >> PIN_LCD_CS) & 1);
    UART_Debug(" DC/RS=");
    UART_DebugNum((b >> PIN_LCD_DC) & 1);
    UART_Debug(" WR=");
    UART_DebugNum((b >> PIN_LCD_WR) & 1);
    UART_Debug(" RD=");
    UART_DebugNum((b >> PIN_LCD_RD) & 1);
    UART_Debug(" RST=");
    UART_DebugNum((b >> PIN_LCD_RST) & 1);
    UART_Debug("  (NAND R/B=");
    UART_DebugNum((b >> PIN_NAND_RB) & 1);
    UART_Debug(")\r\n");

    /* 3. does the controller answer at all? */
    b = LCD_ReadID();
    UART_Debug("lcdtest: panel id ");
    UART_DebugHex(b);
    UART_Debug(b ? " (answering)\r\n" : " (0000 -> the panel is not driving the bus)\r\n");

    /* 4. Where does a register's payload actually sit, and did the init table latch?
       Every read here used TWO dummies because that is what the 4-byte ID register 0xD3 needs; a 1-byte
       register such as 0x0B/0x0C/0x0A may answer on an earlier byte, and a wrong-shaped read prints
       00 00 for a perfectly latched value. So: dump six raw bytes per register.
         0x0C (COLMOD) must read back 0x77 - that is what the init table wrote, so it proves the init
         was received. 0x0B (MADCTL) is then rewritten on purpose and read again. */
    UART_Debug("lcdtest: raw register dump (6 bytes, no filtering)\r\n");
    {
        static const uint8_t rc[4] = { 0x0C, 0x0B, 0x0A, 0x0D };
        uint8_t k;

        for (i = 0; i < 4; i++)
        {
            uint8_t b[6];
            lcd_cmd(rc[i]);
            for (k = 0; k < 6; k++)
                b[k] = lcd_read();
            UART_Debug("  reg 0x");
            UART_DebugHex(rc[i]);
            UART_Debug(" :");
            for (k = 0; k < 6; k++)
            {
                UART_Debug(" 0x");
                UART_DebugHex(b[k]);
            }
            UART_Debug("\r\n");
        }

        /* writes: set MADCTL to 0x28, then to 0x00, and dump 0x0B after each (the second read must
           differ from the first if the write path works at all) */
        for (i = 0; i < 2; i++)
        {
            static const uint8_t w[2] = { 0x28, 0x00 };
            uint8_t b[6];
            lcd_cmd(0x36);
            lcd_data(w[i]);
            lcd_cmd(0x0B);
            for (k = 0; k < 6; k++)
                b[k] = lcd_read();
            UART_Debug("  wrote 0x36=0x");
            UART_DebugHex(w[i]);
            UART_Debug(" -> 0x0B :");
            for (k = 0; k < 6; k++)
            {
                UART_Debug(" 0x");
                UART_DebugHex(b[k]);
            }
            UART_Debug("\r\n");
        }
    }

    /* --- what does one bus write and one pixel actually cost? -------------------------------------
       The 8080 bus has no stall line: a pixel is nine register writes and should be well under a
       microsecond. On the glass a full-screen fill measured ~46 us per pixel (19 s), i.e. ~3300 cycles,
       which cannot be the loop itself. These two numbers - cycles per register write, cycles per pixel -
       are printed once per boot and settle whether the cost is the CPU clock, an interrupt storm, or
       something else. DWT is used because msTimer has 1 ms resolution and the fast case is below that. */
    {
        /* this CMSIS copy does not define DWT, so address the debug block directly */
        volatile uint32_t *const DEMCR_R    = (volatile uint32_t *)0xE000EDFCUL;
        volatile uint32_t *const DWT_CTRL_R = (volatile uint32_t *)0xE0001000UL;
        volatile uint32_t *const DWT_CYCCNT_R = (volatile uint32_t *)0xE0001004UL;
        uint32_t c0, c1, bi, per;

        *DEMCR_R    |= (1UL << 24);             /* TRCENA */
        *DWT_CTRL_R |= 1UL;                     /* CYCCNT enable */
        *DWT_CYCCNT_R = 0;

        c0 = *DWT_CYCCNT_R;
        for (bi = 0; bi < 20000UL; bi++)
        {
            BUS_CTRL_PORT->BSRR = LO(PIN_LCD_RD);
            BUS_CTRL_PORT->BSRR = HI(PIN_LCD_RD);
        }
        c1  = *DWT_CYCCNT_R - c0;
        per = c1 / 20000UL;                     /* 20000 iterations, 2 writes each */
        UART_Debug("bench: ctrl write = ");
        UART_DebugNum((uint16_t)(per > 9999UL ? 9999UL : per));
        UART_Debug(" cycles/write\r\n");

        c0 = *DWT_CYCCNT_R;
        LCD_FillArea(0, 0, 199, 99, COLOR_BLUE);    /* 20 000 pixels */
        c1  = *DWT_CYCCNT_R - c0;
        per = c1 / 20000UL;
        UART_Debug("bench: fill = ");
        UART_DebugNum((uint16_t)(per > 9999UL ? 9999UL : per));
        UART_Debug(" cycles/pixel\r\n");
    }

    LCD_Orientation(orientation);       /* put MADCTL back the way the scene expects it */
}

void LCD_Window(uint16_t x, uint16_t y, uint16_t w, uint16_t h)
{
    uint16_t x1, y1;

    /* Clamp the window to the panel. An unclamped window that runs past the last column makes the
       controller WRAP the remaining pixels to the next line, which is how "the bottom-right corner of the
       floor number" ends up printed at the TOP-LEFT of the screen: an element scaled wider than 854 px.
       Nothing may be written outside the glass. */
    if (!w || !h || x >= LCD_W || y >= LCD_H)
        return;
    if (w > (uint16_t)(LCD_W - x))
        w = (uint16_t)(LCD_W - x);
    if (h > (uint16_t)(LCD_H - y))
        h = (uint16_t)(LCD_H - y);

    x1 = (uint16_t)(x + w - 1);
    y1 = (uint16_t)(y + h - 1);

    lcd_cmd(0x2A);                              /* CASET */
    lcd_data((uint8_t)(x >> 8)); lcd_data((uint8_t)x);
    lcd_data((uint8_t)(x1 >> 8)); lcd_data((uint8_t)x1);

    lcd_cmd(0x2B);                              /* PASET */
    lcd_data((uint8_t)(y >> 8)); lcd_data((uint8_t)y);
    lcd_data((uint8_t)(y1 >> 8)); lcd_data((uint8_t)y1);

    lcd_cmd(0x2C);                              /* RAMWR: data follows */
}

void LCD_Pixel(uint32_t colour)
{
    BUS_OUT((uint8_t)(colour >> 16));           /* the panel word is 0xBBGGRR */
    LCD_WR_L; LCD_WR_H;
    BUS_OUT((uint8_t)(colour >> 8));
    LCD_WR_L; LCD_WR_H;
    BUS_OUT((uint8_t)colour);
    LCD_WR_L; LCD_WR_H;
}

void LCD_FillArea(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint32_t colour)
{
    uint32_t count = (uint32_t)w * (uint32_t)h;
    uint8_t  b = (uint8_t)(colour >> 16);
    uint8_t  g = (uint8_t)(colour >> 8);
    uint8_t  r = (uint8_t)colour;

    if (!w || !h)
        return;
    /* Clamp the box to the panel. An element whose w/h came out of the pack garbled (a parse one field
       off does exactly that) can ask for up to 65535 x 65535 pixels - hours on this bus, and because the
       watchdog is fed inside this loop the node would HANG instead of resetting. Clamping makes a bad
       element a visible sliver, not a dead node. */
    if (x >= LCD_W || y >= LCD_H)
        return;
    if (w > (uint16_t)(LCD_W - x))
        w = (uint16_t)(LCD_W - x);
    if (h > (uint16_t)(LCD_H - y))
        h = (uint16_t)(LCD_H - y);
    count = (uint32_t)w * (uint32_t)h;
    LCD_Window(x, y, w, h);
    {
        uint32_t n = 0;
        while (count--)
        {
            BUS_OUT(b); LCD_BUS_DELAY(); LCD_WR_L; LCD_BUS_DELAY(); LCD_WR_H;
            BUS_OUT(g); LCD_BUS_DELAY(); LCD_WR_L; LCD_BUS_DELAY(); LCD_WR_H;
            BUS_OUT(r); LCD_BUS_DELAY(); LCD_WR_L; LCD_BUS_DELAY(); LCD_WR_H;

            /* A full-screen fill is ~410 k pixels x 3 bytes, i.e. long enough to outlast the IWDG
               period, and it is the first thing the paint loop does. Feeding it here keeps a slow
               design from looking like a crash: without this the node reset in the middle of the
               first paint, which reads as "the LCD reboots continuously".
               1024 and not 0x2000 pixels: the measured fill rate is ~46 us per pixel, so 8192 pixels
               is 0.38 s between two feeds - too close to the dog for comfort. 1024 is 47 ms. */
            if ((++n & 0x3FF) == 0)
                IWDG->KR = 0xAAAA;
        }
    }
}

/* ------------------------------------------------------------- colour test ---
   'C' on the console: is the colour pipeline honest? Two measurements, no photo needed. */
void LCD_ColourTest(void)
{
    static const uint32_t bar[6] = { COLOR_BLUE, COLOR_GREEN, COLOR_RED, COLOR_WHITE, COLOR_AMBER, COLOR_GREY };
    static const char *const name[6] = { "blue", "green", "red", "white", "amber", "grey" };
    uint8_t  cm[6], md[6];
    uint8_t  k, bgr;
    uint16_t i, x, y, bw;

    /* 1. what the panel says it is set to */
    lcd_cmd(0x0C);
    for (k = 0; k < 6; k++)
        cm[k] = lcd_read();
    lcd_cmd(0x0B);
    for (k = 0; k < 6; k++)
        md[k] = lcd_read();

    bgr = 0;
    for (k = 0; k < 6; k++)
        if (md[k] & 0x08)
            bgr = 1;

    UART_Debug("colour: COLMOD(0x0C) =");
    for (k = 0; k < 3; k++)
    {
        UART_Debug(" 0x");
        UART_DebugHex(cm[k]);
    }
    UART_Debug("   MADCTL(0x0B) =");
    for (k = 0; k < 3; k++)
    {
        UART_Debug(" 0x");
        UART_DebugHex(md[k]);
    }
    UART_Debug(bgr ? "  -> BGR set (B,G,R on the bus, as the designer writes it)\r\n"
                   : "  -> BGR CLEAR: red and blue are swapped\r\n");
    UART_Debug("colour: expect COLMOD 0x77 (18-bit, 3 B/px); anything else and every pixel is mis-framed\r\n");

    /* 2. six bars, each in two halves: LCD_Pixel (elements, 16-colour background) vs LCD_FillArea */
    bw = (uint16_t)(LCD_W / 6);
    for (i = 0; i < 6; i++)
    {
        uint16_t x0 = (uint16_t)(i * bw);
        uint16_t w  = (uint16_t)((i == 5) ? (LCD_W - x0) : bw);
        uint16_t half = (uint16_t)(w / 2);

        if (half)
        {
            LCD_Window(x0, 0, half, LCD_H);
            for (y = 0; y < LCD_H; y++)
            {
                for (x = 0; x < half; x++)
                    LCD_Pixel(bar[i]);
                IWDG->KR = 0xAAAA;
            }
        }
        LCD_FillArea((uint16_t)(x0 + half), 0, (uint16_t)(w - half), LCD_H, bar[i]);

        UART_Debug("colour: bar ");
        UART_Debug(name[i]);
        UART_Debug("\r\n");
    }

    lcd_freeze = 1;
    UART_Debug("colour: left half of each bar = LCD_Pixel, right half = LCD_FillArea;\r\n");
    UART_Debug("colour: seam or hue difference between the halves points at the strobe, not the data\r\n");
    UART_Debug("colour: paint loop frozen - send N to return to the scene\r\n");
}

// ------------------------------------------------------------- console pattern ---
// A bench pattern the renderer cannot overwrite: the boot fills (R, G, B for 220 ms each) are far too
// short to be sure about, and the live scene is mostly black when no content has been uploaded - which
// looks exactly like "the display does not work". 'T' on the console paints one of these and freezes the
// paint loop; 'N' hands the glass back to the scene.
uint8_t lcd_freeze = 0;

/* Re-run the whole init with the strobe paddle on or off, then paint white so the result is visible.
   Console 'S' calls this: it is the workaround that needs no rebuild if the read-back proves the panel
   only accepts padded writes. */
void LCD_SlowMode(uint8_t on)
{
    lcd_slow = on ? 1 : 0;
    UART_Debug(on ? "lcd: padded strobe (slow WR)\r\n" : "lcd: vendor strobe (fast WR)\r\n");

    LCD_Init();                          /* the init table goes out again at the new speed */
    LCD_Orientation(orientation);
    lcd_freeze = 1;
    LCD_FillArea(0, 0, LCD_W, LCD_H, 0xFFFFFFUL);

    UART_Debug("lcd: white fill written, ");
    UART_DebugNum(LCD_W);
    UART_Debug("x");
    UART_DebugNum(LCD_H);
    UART_Debug(" (send N to return to the scene)\r\n");
#if ENABLE_MINI_USB
    USB_SendStr("slow-mode done\r\n");
#endif
}

/* --------------------------------------------------------------- GRAM grab ---
   Read the panel's own memory back and stream it over the debug UART, so the PC can see exactly what is
   on the glass instead of trusting a photo. The controller exposes GRAM through RD_GRAM (0x2E) after a
   window is set; in the 18-bit mode the init table selects each pixel is three bytes, and the first read
   after the command is a dummy.

   Only every `step`-th pixel and every `step`-th line is transmitted (a full frame is 1.2 MB, ~110 s at
   115 200), but the whole line is still clocked out because GRAM reads are sequential.

   Wire format:  "GRAB <w> <h> 3\r\n" followed by w*h*3 raw bytes (R,G,B), then "\r\nENDGRAB\r\n". */
static void grab_num(uint16_t v)
{
    char    b[6];
    uint8_t n = 0;

    if (!v)
    {
        UART_SendByte('0');
        return;
    }
    while (v && n < 5)
    {
        b[n++] = (char)('0' + (v % 10));
        v = (uint16_t)(v / 10);
    }
    while (n)
        UART_SendByte((uint8_t)b[--n]);
}

void LCD_Grab(uint8_t step)
{
    static uint8_t row[3 * 256];
    uint16_t outW, outH, x, y;
    uint16_t last;

    if (!step)
        step = 1;
    outW = (uint16_t)(LCD_W / step);
    outH = (uint16_t)(LCD_H / step);
    if (outW > 256)
        return;                                  /* row[] must hold one whole sampled line */

    lcd_freeze = 1;                              /* stop the paint loop repainting under the grab */

    UART_SendStr("GRAB ");
    grab_num(outW); UART_SendByte(' ');
    grab_num(outH); UART_SendStr(" 3\r\n");

    last = (uint16_t)(LCD_W - 1);

    for (y = 0; y < LCD_H; y = (uint16_t)(y + step))
    {
        uint16_t n = 0;
        uint8_t  dummy;

        IWDG->KR = 0xAAAA;

        lcd_cmd(0x2A);                           /* CASET: the whole line */
        lcd_data((uint8_t)(last >> 8)); lcd_data((uint8_t)last);
        lcd_data(0); lcd_data(0);
        lcd_cmd(0x2B);                           /* PASET: this line only */
        lcd_data((uint8_t)(y >> 8)); lcd_data((uint8_t)y);
        lcd_data((uint8_t)(y >> 8)); lcd_data((uint8_t)y);
        lcd_cmd(0x2E);                           /* RD_GRAM */

        dummy = lcd_read();                      /* first read after RD_GRAM is a dummy */
        (void)dummy;

        for (x = 0; x < LCD_W; x++)
        {
            uint8_t r = lcd_read();
            uint8_t g = lcd_read();
            uint8_t b = lcd_read();

            if ((x % step) == 0 && (n + 3) <= sizeof(row))
            {
                row[n++] = r;
                row[n++] = g;
                row[n++] = b;
            }
        }
        UART_Send(row, n);
    }

    UART_SendStr("\r\nENDGRAB\r\n");
}

void LCD_TestPattern(uint8_t id)
{
    static const uint32_t solid[5] = { 0x000000UL, 0xFF0000UL, 0x00FF00UL, 0x0000FFUL, 0xFFFFFFUL };
    static const uint32_t bars[8]  = { 0xFFFFFFUL, 0xFFFF00UL, 0x00FFFFUL, 0x00FF00UL,
                                       0xFF00FFUL, 0xFF0000UL, 0x0000FFUL, 0x000000UL };
    uint16_t w = LCD_W, h = LCD_H;
    uint8_t  i;

    lcd_freeze = (id != 0) ? 1 : 0;

    if (id == 0)
        return;                          /* the caller repaints the scene */

    if (id >= 1 && id <= 5)
    {
        LCD_FillArea(0, 0, w, h, solid[id - 1]);
    }
    else if (id == 6)                    /* eight vertical bars: proves x geometry, not just "lit" */
    {
        for (i = 0; i < 8; i++)
            LCD_FillArea((uint16_t)((uint32_t)i * (w / 8)), 0, (uint16_t)(w / 8), h, bars[i]);
    }

    UART_Debug("pattern ");
    UART_DebugNum(id);
    UART_Debug(" on ");
    UART_DebugNum(w);
    UART_Debug("x");
    UART_DebugNum(h);
    UART_Debug(" (frozen - send N to return to the scene)\r\n");
#if ENABLE_MINI_USB
    USB_SendStr("pattern ok\r\n");
#endif
}


