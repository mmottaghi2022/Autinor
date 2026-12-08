//
//  boot.c -- UART bootloader for the 5" LCD landing node (STM32F103R8T6).
//
//  Job: listen on USART1 (PA9/PA10) for 300 ms after reset; if an image arrives, write it to
//  APP_BASE and verify the CRC; otherwise start the application. With the "stay in boot" flag in
//  the config page it listens for 5 s instead, which is how a CAN-side APPLY asks for an update.
//
//  Deliberately register-level: no StdPeriph, no CMSIS. A bootloader must compile with nothing
//  but the compiler, and 8 KB is plenty for ~250 lines.
//
//      build (Keil, ARMCC or GCC): -mcpu=cortex-m3 -mthumb, link at 0x08000000, 8 KB max
//      protocol / wiring:          ../docs/lcd-node-uart-flash.md
//
#include <stdint.h>
#include "flashmap.h"
#ifdef STAGE1_NAND_SELFTEST
#include "boot_nand.h"                  /* stage-1 bench build only */
#endif

// ---------------------------------------------------------------- registers
#define REG(a)              (*(volatile uint32_t *)(a))

#define RCC_CR              REG(0x40021000)
#define RCC_CFGR            REG(0x40021004)
#define RCC_APB2ENR         REG(0x40021018)
#define FLASH_ACR           REG(0x40022000)
#define FLASH_KEYR          REG(0x40022004)
#define FLASH_SR            REG(0x4002200C)
#define FLASH_CR            REG(0x40022010)
#define FLASH_AR            REG(0x40022014)
#define GPIOA_CRH           REG(0x40010804)
#define USART1_SR           REG(0x40013800)
#define USART1_DR           REG(0x40013804)
#define USART1_BRR          REG(0x40013808)
#define USART1_CR1          REG(0x4001380C)
#define SCB_VTOR            REG(0xE000ED08)

#define RCC_CR_HSEON        (1u << 16)
#define RCC_CR_HSERDY       (1u << 17)
#define RCC_CR_PLLON        (1u << 24)
#define RCC_CR_PLLRDY       (1u << 25)
#define RCC_CFGR_PLLSRC_HSE (1u << 16)
#define RCC_CFGR_PLLMUL9    (7u << 18)
#define RCC_CFGR_SW_PLL     (2u)

#define FLASH_SR_BSY        (1u << 0)
#define FLASH_SR_EOP        (1u << 5)
#define FLASH_SR_PGERR      (1u << 2)
#define FLASH_SR_WRPRTERR   (1u << 4)
#define FLASH_CR_PG         (1u << 0)
#define FLASH_CR_PER        (1u << 1)
#define FLASH_CR_STRT       (1u << 6)
#define FLASH_CR_LOCK       (1u << 7)

#define USART_SR_RXNE       (1u << 5)
#define USART_SR_TXE        (1u << 7)
#define USART_CR1_UE        (1u << 13)
#define USART_CR1_TE        (1u << 3)
#define USART_CR1_RE        (1u << 2)

#define IRQ_DISABLE()       __asm volatile ("cpsid i")
#define IRQ_ENABLE()        __asm volatile ("cpsie i")

static uint32_t g_core_hz = 8000000u;          // 72 MHz when the 8 MHz crystal starts

// ---------------------------------------------------------------- tiny delay
static void spin(volatile uint32_t n) { while (n--) { __asm volatile ("nop"); } }
static void delay_ms(uint32_t ms) { while (ms--) { spin(g_core_hz / 8000u); } }

// ---------------------------------------------------------------- clock
static int clock_72_from_hse(void)
{
    uint32_t guard;

    /* Step back to HSI and stop the PLL before re-programming it. If we were entered from the ROM
       loader or from a soft reset the PLL may already be the system clock, and writing PLLMUL while
       running from the PLL is not allowed: the switch at the end then never completes and the node
       hangs here forever - dark LED, silent UART, working flash. Every wait below is bounded and any
       failure falls back to 8 MHz HSI, because a node that runs slowly is still a node that runs. */
    RCC_CFGR = RCC_CFGR & ~3u;                             // SW = HSI
    for (guard = 0; guard < 200000u; guard++) { if ((RCC_CFGR & 0x0Cu) == 0x00u) break; }
    RCC_CR &= ~RCC_CR_PLLON;
    for (guard = 0; guard < 200000u; guard++) { if (!(RCC_CR & RCC_CR_PLLRDY)) break; }

    RCC_CR |= RCC_CR_HSEON;
    for (guard = 0; guard < 200000u; guard++) {          // ~10 ms, no crystal -> give up
        if (RCC_CR & RCC_CR_HSERDY) break;
    }
    if (!(RCC_CR & RCC_CR_HSERDY)) {
        RCC_CR &= ~RCC_CR_HSEON;
        return 0;
    }

    FLASH_ACR = 0x12;                                     // 2 wait states, prefetch on
    RCC_CFGR = (RCC_CFGR & ~0x003C0000u) | RCC_CFGR_PLLSRC_HSE | RCC_CFGR_PLLMUL9;
    RCC_CR |= RCC_CR_PLLON;
    for (guard = 0; guard < 200000u; guard++) {
        if (RCC_CR & RCC_CR_PLLRDY) break;
    }
    if (!(RCC_CR & RCC_CR_PLLRDY)) { RCC_CR &= ~RCC_CR_PLLON; return 0; }

    RCC_CFGR |= RCC_CFGR_SW_PLL;
    for (guard = 0; guard < 200000u; guard++) { if ((RCC_CFGR & 0x0Cu) == 0x08u) break; }
    if ((RCC_CFGR & 0x0Cu) != 0x08u) {                    // never hang: run at HSI instead
        RCC_CR &= ~RCC_CR_PLLON;
        return 0;
    }

    g_core_hz = 72000000u;
    return 1;
}

// ---------------------------------------------------------------- USART1
static void usart1_init(uint32_t baud)
{
    RCC_APB2ENR |= (1u << 14) | (1u << 2);                // USART1EN | IOPAEN
    GPIOA_CRH = (GPIOA_CRH & ~((0xFu << 4) | (0xFu << 8)))
              | (0xBu << 4)                                // PA9  = AF push-pull (TX)
              | (0x4u << 8);                               // PA10 = floating input (RX)
    USART1_CR1 = 0;
    USART1_BRR = (g_core_hz + baud / 2u) / baud;           // 16x oversampling
    USART1_CR1 = USART_CR1_UE | USART_CR1_TE | USART_CR1_RE;
}

static void u_putc(uint8_t c)
{
    uint32_t guard = 0;
    while (!(USART1_SR & USART_SR_TXE)) { if (++guard > 200000u) return; }
    USART1_DR = c;
}

static int u_getc(uint32_t ms)                            // -1 on timeout
{
    while (ms--) {
        uint32_t guard = g_core_hz / 8000u;
        while (guard--) {
            if (USART1_SR & USART_SR_RXNE) return (int)(USART1_DR & 0xFFu);
        }
    }
    return -1;
}

static void u_write(const uint8_t *b, uint32_t n) { while (n--) u_putc(*b++); }
static void u_str(const char *s) { while (*s) u_putc((uint8_t)*s++); }

// ---------------------------------------------------------------- CRC-32
static uint32_t crc32_update(uint32_t crc, uint8_t b)
{
    int k;
    crc ^= b;
    for (k = 0; k < 8; k++) crc = (crc & 1u) ? ((crc >> 1) ^ 0xEDB88320u) : (crc >> 1);
    return crc;
}

// ---------------------------------------------------------------- flash
static void flash_unlock(void)
{
    if (FLASH_CR & FLASH_CR_LOCK) {
        FLASH_KEYR = 0x45670123u;
        FLASH_KEYR = 0xCDEF89ABu;
    }
}

static int flash_wait(void)
{
    uint32_t guard = 2000000u;
    while ((FLASH_SR & FLASH_SR_BSY) && --guard) { }
    if (FLASH_SR & (FLASH_SR_PGERR | FLASH_SR_WRPRTERR)) return 0;
    return 1;
}

static int flash_erase_page(uint32_t addr)
{
    if (!flash_wait()) return 0;
    FLASH_CR |= FLASH_CR_PER;
    FLASH_AR = addr;
    FLASH_CR |= FLASH_CR_STRT;
    if (!flash_wait()) { FLASH_CR &= ~FLASH_CR_PER; return 0; }
    FLASH_CR &= ~FLASH_CR_PER;
    return 1;
}

static int flash_write_halfword(uint32_t addr, uint16_t hw)
{
    if (!flash_wait()) return 0;
    FLASH_CR |= FLASH_CR_PG;
    *(volatile uint16_t *)addr = hw;
    if (!flash_wait()) { FLASH_CR &= ~FLASH_CR_PG; return 0; }
    FLASH_CR &= ~FLASH_CR_PG;
    return 1;
}

// ---------------------------------------------------------------- config page
static uint32_t cfg_word(uint32_t index)
{
    uint32_t magic = *(volatile uint32_t *)(CONFIG_BASE_ADDR + CFG_W_MAGIC * 4u);
    if (magic != CFG_MAGIC_VALUE) return 0xFFFFFFFFu;
    return *(volatile uint32_t *)(CONFIG_BASE_ADDR + index * 4u);
}

// ---------------------------------------------------------------- OTA
static uint8_t g_page[FLASH_PAGE_SIZE];

static void reply(uint8_t a, uint8_t b, uint8_t v)
{
    uint8_t r[5];
    r[0] = OTA_SYNC0; r[1] = OTA_SYNC1; r[2] = a; r[3] = b; r[4] = v;
    u_write(r, 5);
}

static uint32_t get_le32(void)
{
    uint32_t v = 0;
    int i;
    for (i = 0; i < 4; i++) {
        int c = u_getc(300);
        if (c < 0) return 0;
        v |= ((uint32_t)(uint8_t)c) << (8 * i);
    }
    return v;
}

// sync_seen = 1 when the caller already consumed the first 0x55
static int ota_receive(int sync_seen)
{
    uint32_t len, want_crc, got_crc, done = 0, addr = APP_BASE;
    uint32_t page_fill = 0;
    int c;

    if (!sync_seen) {
        if (u_getc(50) != OTA_SYNC0) return 0;
    }
    if (u_getc(50) != OTA_SYNC1) return 0;
    if (u_getc(50) != OTA_UP)    return 0;
    if (u_getc(50) != OTA_UP2)   return 0;
    if (u_getc(50) != 0x01)      return 0;

    len = get_le32();
    want_crc = get_le32();
    if (len == 0 || len > APP_MAX_SIZE) { reply(OTA_NAK, OTA_NAK2, OTA_ERR_LEN); return 0; }

    reply(OTA_ACK, OTA_ACK2, 0x01);
    flash_unlock();

    got_crc = 0xFFFFFFFFu;
    while (done < len) {
        c = u_getc(1500);
        if (c < 0) { reply(OTA_NAK, OTA_NAK2, OTA_ERR_LEN); return 0; }
        got_crc = crc32_update(got_crc, (uint8_t)c);
        g_page[page_fill++] = (uint8_t)c;
        done++;
        if (page_fill == FLASH_PAGE_SIZE || done == len) {
            uint32_t i;
            if (page_fill & 1u) g_page[page_fill++] = 0xFFu;      // pad to half-words
            if (!flash_erase_page(addr)) { reply(OTA_NAK, OTA_NAK2, OTA_ERR_PAGE); return 0; }
            for (i = 0; i < page_fill; i += 2) {
                uint16_t hw = (uint16_t)g_page[i] | ((uint16_t)g_page[i + 1] << 8);
                if (!flash_write_halfword(addr + i, hw)) { reply(OTA_NAK, OTA_NAK2, OTA_ERR_FLASH); return 0; }
            }
            addr += FLASH_PAGE_SIZE;
            page_fill = 0;
        }
    }

    got_crc ^= 0xFFFFFFFFu;
    if (got_crc != want_crc) { reply(OTA_NAK, OTA_NAK2, OTA_ERR_CRC); return 0; }

    reply(OTA_OK, OTA_OK2, 0x01);
    return 1;
}

// ---------------------------------------------------------------- jump
#ifdef STAGE1_NAND_SELFTEST
//  Stage 1 of the V3.0 OTA work: prove FROM THE BOOTLOADER, before any application code has run, that the
//  NAND can be brought up and read - which also proves the shared LCD/NAND bus (PC0-PC7) can be driven here.
//  Bench build only: build-boot.ps1 -Define STAGE1_NAND_SELFTEST. It reads; it never writes.
static void st1_put(const char *s)
{
    const uint8_t *p = (const uint8_t *)s;
    uint32_t n = 0;
    while (p[n]) n++;
    u_write(p, n);
}

static void st1_hex(uint32_t v, int digits)
{
    static const char hx[] = "0123456789ABCDEF";
    char b[9];
    int i;
    for (i = 0; i < digits; i++) b[i] = hx[(v >> (4 * (digits - 1 - i))) & 0x0F];
    b[digits] = 0;
    st1_put(b);
}

static void stage1_nand_report(void)
{
    uint8_t  buf[32];
    uint32_t i;
    uint32_t id = BOOTNAND_Probe();

    st1_put("\r\nboot nand: id=");
    st1_hex(id, 8);
    if (!id) {
        st1_put(" -> NO ANSWER: the bootloader cannot reach the NAND\r\n");
        return;
    }
    st1_put(" reserved_block=");
    st1_hex(OTA_AREA_BLOCK, 4);
    st1_put(" bad_block=");
    st1_put(BOOTNAND_IsBadBlock(OTA_AREA_BLOCK) ? "1" : "0");
    st1_put(" page0=");
    if (BOOTNAND_ReadPage(OTA_AREA_FIRST_PAGE, buf, (uint16_t)sizeof buf) == BOOTNAND_OK) {
        for (i = 0; i < 8; i++) { st1_hex(buf[i], 2); st1_put(" "); }
    } else {
        st1_put("READ FAILED");
    }
    st1_put("\r\n");
}
#endif

static void jump_to_app(void)
{
    uint32_t sp = *(volatile uint32_t *)APP_BASE;
    uint32_t pc = *(volatile uint32_t *)(APP_BASE + 4);
    void (*app)(void);

    // a real image has its initial stack in SRAM and a reset vector inside the app region
    if (sp < 0x20000000u || sp > 0x20005000u) return;
    if (pc < APP_BASE || pc >= APP_END) return;

    SCB_VTOR = APP_BASE;
    __asm volatile ("msr msp, %0" : : "r" (sp));
    app = (void (*)(void))pc;
    app();
    for (;;) { }
}

// ---------------------------------------------------------------- main
int main(void)
{
    uint32_t flags, t;
    int success = 0;

    IRQ_DISABLE();
    if (!clock_72_from_hse()) g_core_hz = 8000000u;      // no crystal: 115200 instead of 2 Mbaud
    usart1_init(g_core_hz >= 48000000u ? OTA_BAUD : 115200u);

#ifdef STAGE1_NAND_SELFTEST
    stage1_nand_report();                                 // bench build only (decision 6 of the V3.0 plan)
#endif

    flags = cfg_word(CFG_W_FLAGS);
    t = (flags & CFG_FLAG_STAY_BOOT) ? OTA_WAIT_SYNC_STAY : OTA_WAIT_SYNC_MS;

    // Listen for the sync byte. Nothing -> start the app immediately (a normal power-up is not
    // delayed), so the 5 s window only happens when somebody asked for an update.
    if (u_getc(t) == OTA_SYNC0) success = ota_receive(1);

    IRQ_ENABLE();
    jump_to_app();                                        // valid image written -> run it

    for (;;) { }                                          // nothing valid: stay in the bootloader
}
