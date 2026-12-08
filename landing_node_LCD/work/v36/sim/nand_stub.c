/*
 *  nand_stub.c -- in-RAM NAND model for the store harness (work/v36/sim).
 *
 *  Same contracts as firmware_4/app/nand.c (page 2048 B, block 64 pages, NAND_OK = 0) but the media is a
 *  small array, so the REAL store.c can be linked and run. Two fault-injection hooks are global so the
 *  harness (or gdb) can arm them without a recompile.
 */
#include "nand.h"
#include <string.h>

#define SIM_PAGES      1024u                    /* 2 MB of modelled media: pages 0, 64, 128.. all fit */
static uint8_t  s_page[SIM_PAGES][2048];
static uint8_t  s_used[SIM_PAGES];

/* fault injection: 1 = this block refuses to erase, 1 = this page refuses to program */
volatile uint32_t sim_fail_erase_block  = 0xFFFFFFFFu;
volatile uint32_t sim_fail_program_page = 0xFFFFFFFFu;
volatile uint32_t sim_fail_all_erase;       /* 1 = every block refuses to erase */
volatile uint32_t sim_erases;               /* operation log the harness can assert on */
volatile uint32_t sim_programs;

uint8_t NAND_Init(void) { memset(s_page, 0xFF, sizeof(s_page)); memset(s_used, 0, sizeof(s_used)); return NAND_OK; }
uint32_t NAND_ReadID(void) { return 0xECDA1095u; }
uint8_t NAND_ReadStatus(void) { return 0x40; }

uint8_t NAND_ReadPage(uint8_t *buf, uint32_t page, uint16_t addrInPage, uint16_t len)
{
    if (page >= SIM_PAGES || (uint32_t)addrInPage + len > 2048u) return NAND_FAIL;
    memcpy(buf, &s_page[page][addrInPage], len);
    return NAND_OK;
}

uint8_t NAND_WritePage(const uint8_t *buf, uint32_t page, uint16_t addrInPage, uint16_t len)
{
    uint16_t i;

    if (page >= SIM_PAGES || (uint32_t)addrInPage + len > 2048u) return NAND_FAIL;
    if (page == sim_fail_program_page) return NAND_FAIL;
    sim_programs++;
    for (i = 0; i < len; i++) s_page[page][addrInPage + i] &= buf[i];   /* NAND can only clear bits */
    s_used[page] = 1;
    return NAND_OK;
}

uint8_t NAND_EraseBlock(uint32_t block)
{
    uint32_t p0 = block * 64u, i;

    if (p0 + 64u > SIM_PAGES) return NAND_FAIL;
    if (block == sim_fail_erase_block) return NAND_FAIL;
    if (sim_fail_all_erase) return NAND_FAIL;
    sim_erases++;
    for (i = 0; i < 64u; i++) { memset(s_page[p0 + i], 0xFF, 2048); s_used[p0 + i] = 0; }
    return NAND_OK;
}

uint8_t NAND_IsErased(uint32_t page)
{
    uint16_t i;
    if (page >= SIM_PAGES) return 1;
    for (i = 0; i < 2048; i++) if (s_page[page][i] != 0xFF) return 0;
    return 1;
}

uint8_t NAND_StreamToLCD(uint32_t byteAddr, uint32_t len) { (void)byteAddr; (void)len; return NAND_OK; }
void    NAND_DbgPrint(void) { }
void    NAND_SelfTest(void) { }
void    NAND_SelfTestPrint(void) { }

/* direct access for the harness: bytes of a page, so an assertion can look at the media itself */
const uint8_t *sim_page(uint32_t page) { return (page < SIM_PAGES) ? s_page[page] : 0; }
