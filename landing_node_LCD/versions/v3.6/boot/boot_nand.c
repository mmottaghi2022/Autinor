//
//  boot_nand.c -- the bootloader's own, independent access to the parallel NAND (U3, S34ML02G).
//
//  WHY THIS EXISTS
//  The OTA design (firmware_2/docs/v3-protocol-design.md, Option A) stages the new application image in NAND
//  and lets the BOOTLOADER program internal flash from it. That only works if the bootloader can bring the
//  NAND up on its own, before any application code has run - including the shared LCD/NAND data bus on
//  PC0-PC7, whose direction and control lines the application normally owns.
//
//  So this file is deliberately a copy of the *proven* sequence from app/nand.c (same commands, same five
//  address cycles, same bus macros), with three differences:
//
//    1. no CMSIS and no board.h: the bootloader must build with nothing but the compiler;
//    2. it only ever READS - it cannot erase or program, so a bug here cannot destroy graphics or the image;
//    3. GPIOB/GPIOC are set up here, from the reset state, not inherited from the application.
//
//  MEASURED CAVEAT CARRIED OVER (app/nand.c, V2.16): on this board the chip's R/B pin does not read back -
//  it is a floating input that only drifts high after ~33 ms, while the data is valid after tR (~40 us for
//  the S34ML). A read must therefore wait a fixed tR and NOT poll R/B, or every page read costs 33 ms and a
//  45 KB image needs 540 pages = 18 s of pure waiting.
//
#include "boot_nand.h"

// ---------------------------------------------------------------- registers
#define REG32(a)            (*(volatile uint32_t *)(a))

#define RCC_APB2ENR          REG32(0x40021018)
#define GPIOB_CRL            REG32(0x40010C00)
#define GPIOB_CRH            REG32(0x40010C04)
#define GPIOC_CRL            REG32(0x40011000)
#define GPIOB_BSRR           REG32(0x40010C10)
#define GPIOB_IDR            REG32(0x40010C08)
#define GPIOC_IDR            REG32(0x40011008)
#define GPIOC_BSRR           REG32(0x40011010)

#define RCC_APB2_GPIOB       (1u << 3)
#define RCC_APB2_GPIOC       (1u << 4)

// the bus, exactly as board.h has it: data PC0-PC7, control PORTB
#define BUS_DATA_MASK        0x00FFUL
#define PIN_NAND_RE          1
#define PIN_NAND_WP          2
#define PIN_NAND_CE          4
#define PIN_NAND_RB          5
#define PIN_NAND_WE          10
#define PIN_NAND_CLE         11
#define PIN_NAND_ALE         12

#define LO(p)                (1UL << (p))
#define HI(p)                (1UL << ((p) + 16))

#define NAND_CE_L            GPIOB_BSRR = HI(PIN_NAND_CE)
#define NAND_CE_H            GPIOB_BSRR = LO(PIN_NAND_CE)
#define NAND_CLE_H           GPIOB_BSRR = LO(PIN_NAND_CLE)
#define NAND_CLE_L           GPIOB_BSRR = HI(PIN_NAND_CLE)
#define NAND_ALE_H           GPIOB_BSRR = LO(PIN_NAND_ALE)
#define NAND_ALE_L           GPIOB_BSRR = HI(PIN_NAND_ALE)
#define NAND_WE_H            GPIOB_BSRR = LO(PIN_NAND_WE)
#define NAND_WE_L            GPIOB_BSRR = HI(PIN_NAND_WE)
#define NAND_RE_H            GPIOB_BSRR = LO(PIN_NAND_RE)
#define NAND_RE_L            GPIOB_BSRR = HI(PIN_NAND_RE)
#define NAND_WP_L            GPIOB_BSRR = HI(PIN_NAND_WP)      /* protected (vendor idle state) */

#define BUS_OUT(x)           GPIOC_BSRR = (BUS_DATA_MASK << 16) | ((x) & BUS_DATA_MASK)
#define BUS_DIR_OUT()        GPIOC_CRL = 0x33333333
#define BUS_DIR_IN()         GPIOC_CRL = 0x44444444

#define CMD_READ             0x00
#define CMD_READ_TRUE        0x30
#define CMD_READID           0x90
#define CMD_RESET            0xFF
#define CMD_STATUS           0x70

// ---------------------------------------------------------------- bus helpers
static uint8_t nand_read_byte(void)
{
    uint8_t v;
    NAND_RE_L; NAND_RE_L;
    v = (uint8_t)(GPIOC_IDR & BUS_DATA_MASK);
    NAND_RE_H;
    return v;
}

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

/* fixed tR wait - see the note at the top: this board's R/B cannot be polled */
static void nand_wait_tr(void)
{
    volatile uint32_t n = 800;              /* ~44 us at 72 MHz; the S34ML's tR is 40 us max */
    BUS_DIR_OUT();
    while (n--) { }
}

uint32_t BOOTNAND_Probe(void)
{
    uint32_t id = 0;

    /* clocks and pins, from reset state */
    RCC_APB2ENR |= (RCC_APB2_GPIOB | RCC_APB2_GPIOC);

    GPIOB_CRL = (GPIOB_CRL & 0xFF000000UL) | 0x00333333UL;   /* PB0..PB7  output PP, 50 MHz */
    GPIOB_CRH = (GPIOB_CRH & 0xFF00000FUL) | 0x33333330UL;   /* PB8..PB14 output, PB15 keep  */
    BUS_DIR_OUT();

    NAND_CE_H; NAND_CLE_L; NAND_ALE_L; NAND_WP_L; NAND_RE_H; NAND_WE_H;

    NAND_CE_L;
    nand_cmd(CMD_RESET);
    {
        volatile uint32_t n = 40000;        /* tRST ~5 ms */
        while (n--) { }
    }
    NAND_CE_H;

    NAND_CE_L;
    nand_cmd(CMD_READID);
    nand_addr(0x00);
    BUS_DIR_IN();
    id  = (uint32_t)nand_read_byte();
    id |= (uint32_t)nand_read_byte() << 8;
    id |= (uint32_t)nand_read_byte() << 16;
    id |= (uint32_t)nand_read_byte() << 24;
    BUS_DIR_OUT();
    NAND_CE_H;

    if (id == 0 || id == 0xFFFFFFFFUL) return 0;
    return id;
}

uint8_t BOOTNAND_ReadPage(uint32_t page, uint8_t *buf, uint16_t len)
{
    uint16_t i;

    if (!buf) return BOOTNAND_FAIL;
    if (len > BOOTNAND_PAGE_SIZE) len = BOOTNAND_PAGE_SIZE;

    NAND_CE_L;
    nand_cmd(CMD_READ);
    nand_addr(0x00);                            /* column low: always a whole page from byte 0 */
    nand_addr(0x00);                            /* column high                                   */
    nand_addr((uint8_t)(page & 0xFF));          /* row 0                                         */
    nand_addr((uint8_t)((page >> 8) & 0xFF));   /* row 1                                         */
    nand_addr((uint8_t)((page >> 16) & 0xFF));  /* row 2                                         */
    nand_cmd(CMD_READ_TRUE);

    nand_wait_tr();

    BUS_DIR_IN();
    for (i = 0; i < len; i++)
        buf[i] = nand_read_byte();
    BUS_DIR_OUT();
    NAND_CE_H;
    return BOOTNAND_OK;
}

uint8_t BOOTNAND_ReadSpare0(uint32_t page)
{
    uint16_t i;
    uint8_t  v = 0xFF;

    NAND_CE_L;
    nand_cmd(CMD_READ);
    nand_addr((uint8_t)(BOOTNAND_PAGE_SIZE & 0xFF));         /* column = 2048 -> first spare byte */
    nand_addr((uint8_t)((BOOTNAND_PAGE_SIZE >> 8) & 0x0F));
    nand_addr((uint8_t)(page & 0xFF));
    nand_addr((uint8_t)((page >> 8) & 0xFF));
    nand_addr((uint8_t)((page >> 16) & 0xFF));
    nand_cmd(CMD_READ_TRUE);

    nand_wait_tr();

    BUS_DIR_IN();
    for (i = 0; i < 16; i++)            /* 16 spare bytes is plenty to see a bad-block marker */
        v = nand_read_byte();
    BUS_DIR_OUT();
    NAND_CE_H;

    return v;
}

uint8_t BOOTNAND_IsBadBlock(uint32_t block)
{
    /* A factory bad-block marker is any byte other than 0xFF in the spare area of page 0.
       This firmware never writes the spare area, so 0xFF means "factory good". */
    uint8_t m = BOOTNAND_ReadSpare0(block * BOOTNAND_PAGES_PER_BLOCK);

    return (uint8_t)(m != 0xFF);
}
