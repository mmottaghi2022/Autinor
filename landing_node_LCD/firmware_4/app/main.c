//
//  main.c -- LCD node V2.0.
//
//  Boot order matters: the clock first (everything else is a divisor of it), then the tick, then the
//  panel (which needs a delay), then the content, then the bus. If the NAND or the content is missing
//  the node still paints a plain background and keeps servicing CAN - a blank display is a fault, a
//  silent node is an outage.
//
#include "app.h"
#include "lcd.h"
#include "nand.h"
#include "store.h"
#include "font.h"
#include "layout.h"
#include "map.h"
#include "menu.h"
#include "uio.h"
#include "crep.h"
#include "ican.h"
#include "proto.h"
#include "uart.h"
#if ENABLE_MINI_USB
#include "usb.h"                                 /* Mini-USB: CDC console + Mass Storage, V4.0 switch */
#include "disk.h"                                /* the FAT12 volume behind the Mass Storage, same switch */
#endif
#include "config.h"
#include "uid.h"

// ----------------------------------------------------------------- clock ----
// What the clock tree actually achieved (see board.h). 72 MHz from the 8 MHz crystal, or 8 MHz from
// the internal HSI when the crystal does not start - in which case the node still runs and can be
// talked to, instead of spinning forever in the HSE-ready wait and looking dead.
uint32_t g_core_hz = APB2_HZ;
uint32_t g_apb2_hz = APB2_HZ;

static void clock_init(void)
{
    uint32_t guard = 0;

#ifdef SAFE_CLOCK
    /* Diagnostic build (-SafeClock): no crystal, no PLL - 8 MHz HSI straight to the core, APB1 /2 so
       TIMxCLK stays at the core rate. The UART then runs at BRR = 4 for 2 Mbaud and the banner leaves
       within microseconds of reset. If this build is still silent, the image is not being started at
       all and the clock tree was never the problem. */
    g_core_hz = 8000000UL;
    g_apb2_hz = 8000000UL;
    RCC->CFGR = RCC_CFGR_HPRE_DIV1 | RCC_CFGR_PPRE1_DIV2 | RCC_CFGR_PPRE2_DIV1;
    return;
#endif

    /* V2.1b: step back to HSI and stop the PLL before re-programming it. The bootloader normally hands
       over at 72 MHz, and writing PLLMUL while running *from* the PLL is not allowed - the switch at
       the end of this function then never completes and the node hangs before it prints a single byte.
       Every wait is bounded: a node that runs at 8 MHz is still a node that runs. */
    RCC->CFGR = RCC->CFGR & ~RCC_CFGR_SW;                  /* SW = HSI */
    for (guard = 0; guard < 400000UL; guard++)
    {
        if ((RCC->CFGR & RCC_CFGR_SWS) == RCC_CFGR_SWS_HSI)
            break;
    }
    RCC->CR &= ~RCC_CR_PLLON;
    for (guard = 0; guard < 400000UL; guard++)
    {
        if (!(RCC->CR & RCC_CR_PLLRDY))
            break;
    }

    guard = 0;
    RCC->CR |= RCC_CR_HSEON;
    while (!(RCC->CR & RCC_CR_HSERDY) && guard < 400000UL)
        guard++;

    if (!(RCC->CR & RCC_CR_HSERDY))
    {
        /* no crystal: stay on HSI 8 MHz, APB1 /2 (so TIMxCLK = 8 MHz = core) and report it */
        g_core_hz = 8000000UL;
        g_apb2_hz = 8000000UL;
        RCC->CFGR = RCC_CFGR_HPRE_DIV1 | RCC_CFGR_PPRE1_DIV2 | RCC_CFGR_PPRE2_DIV1;
        for (guard = 0; guard < 400000UL; guard++)
        {
            if ((RCC->CFGR & RCC_CFGR_SWS) == RCC_CFGR_SWS_HSI)
                break;
        }
        return;
    }

    FLASH->ACR = FLASH_ACR_LATENCY_2 | FLASH_ACR_PRFTBE;
    while ((FLASH->ACR & FLASH_ACR_LATENCY) != FLASH_ACR_LATENCY_2) { }

    RCC->CFGR = RCC_CFGR_HPRE_DIV1              /* AHB  = 72 MHz */
              | RCC_CFGR_PPRE1_DIV2             /* APB1 = 36 MHz */
              | RCC_CFGR_PPRE2_DIV1             /* APB2 = 72 MHz */
              | RCC_CFGR_PLLSRC_HSE             /* 8 MHz / 1 * 9 = 72 MHz */
              | RCC_CFGR_PLLMULL9;
    /* USBPRE (CFGR bit 22) must stay 0: 0 = the PLL is divided by 1.5 (72 / 1.5 = the 48 MHz USB
       needs), 1 = the PLL goes to USB undivided (72 MHz, out of spec). It is the clear default, so
       nothing is written here - usb.c verifies the bit before it touches the peripheral. */

    RCC->CR |= RCC_CR_PLLON;
    guard = 0;
    while (!(RCC->CR & RCC_CR_PLLRDY) && guard < 400000UL)
        guard++;

    if (!(RCC->CR & RCC_CR_PLLRDY))
    {
        RCC->CR &= ~RCC_CR_PLLON;                          /* no PLL: HSI, USB stays off */
        g_core_hz = 8000000UL;
        g_apb2_hz = 8000000UL;
        RCC->CFGR = RCC_CFGR_HPRE_DIV1 | RCC_CFGR_PPRE1_DIV2 | RCC_CFGR_PPRE2_DIV1;
        return;
    }

    RCC->CFGR |= RCC_CFGR_SW_PLL;
    guard = 0;
    while (((RCC->CFGR & RCC_CFGR_SWS) != RCC_CFGR_SWS_PLL) && guard < 400000UL)
        guard++;

    if ((RCC->CFGR & RCC_CFGR_SWS) != RCC_CFGR_SWS_PLL)
    {
        RCC->CR &= ~RCC_CR_PLLON;
        g_core_hz = 8000000UL;
        g_apb2_hz = 8000000UL;
        RCC->CFGR = RCC_CFGR_HPRE_DIV1 | RCC_CFGR_PPRE1_DIV2 | RCC_CFGR_PPRE2_DIV1;
        return;
    }

    g_core_hz = 72000000UL;
    g_apb2_hz = 72000000UL;
}

// -------------------------------------------------------------- board IO ----
// This board is not a standard pinout, and the vendor uses two pins that belong to the debug port by
// default:
//     PA15 = JTDI   -> the blue LED DS2 (the net called "LED")
//     PB4  = NJTRST -> the NAND chip enable (CE#)
// While the SWJ-DP is enabled those pins are not GPIO at all: writing CRH/BSRR does nothing. That is
// the fault we chased for a long time - the LED never lit, and the NAND never answered its ID request
// (id=0x00000000, R/B stuck low) because CE# was never actually driven. The vendor firmware resets the
// whole SWJ-DP (its main.c:403 GPIO_Remap_SWJ_Disable) and, being their board, we do the same.
// Consequence: SWD is off. Programming still works because it goes through the ST ROM loader on BOOT0,
// which is completely independent of the debug port.
static void board_io_init(void)
{
    RCC->APB2ENR |= RCC_APB2ENR_AFIOEN | RCC_APB2ENR_IOPAEN
                  | RCC_APB2ENR_IOPBEN | RCC_APB2ENR_IOPCEN;
    AFIO->MAPR    = (AFIO->MAPR & ~(0x7UL << 24)) | (0x4UL << 24);   /* SWJ_CFG = 100: JTAG + SWD off */
}

// ------------------------------------------------------------------ tick ----
static void tim4_init(void)
{
    RCC->APB1ENR |= RCC_APB1ENR_TIM4EN;
    TIM4->PSC = (uint16_t)((g_core_hz / 1000000UL) - 1);    /* 1 MHz, whatever the core runs at */
    TIM4->ARR = 1000 - 1;                                   /* 1 ms         */
    TIM4->DIER |= TIM_DIER_UIE;
    TIM4->CR1  |= TIM_CR1_CEN;
    NVIC_EnableIRQ(TIM4_IRQn);
    NVIC_SetPriority(TIM4_IRQn, 3);
}

void TIM4_IRQHandler(void)
{
    if (TIM4->SR & TIM_SR_UIF)
    {
        TIM4->SR = (uint16_t)~TIM_SR_UIF;
        msTimer++;
    }
}

static void iwdg_init(void)
{
    IWDG->KR  = 0x5555;                 /* unlock            */
    IWDG->PR  = 3;                      /* /32 -> 1.25 kHz   */
    IWDG->RLR = 1250;                   /* 1 s               */
    IWDG->KR  = 0xAAAA;                 /* reload            */
    IWDG->KR  = 0xCCCC;                 /* start             */
}

// ------------------------------------------------------------------ main ----
// ---- boot stage reporter ------------------------------------------------------------------------
// Blinks DS2 `n` times after a gap, so the boot says how far it got with no UART, no USB and no scope.
// This exists because the board cannot be debugged on Mini-USB power alone: on VBUS the rail sags, the
// MCU resets, and the LED simply stays lit - "on, frozen" told us nothing at all.
//     1 = clock + tick up   2 = UART up   3 = USB bring-up returned
//     4 = panel init done   5 = NAND + content store up
// then the clock code (7 blinks = 72 MHz) and the 3 s "everything is up" hold.
// Build a fast production image with:  build.ps1 -Define BOOT_STAGE_BLINKS=0
#ifndef BOOT_STAGE_BLINKS
#define BOOT_STAGE_BLINKS 1
#endif

static void boot_stage(uint8_t n)
{
    static const char *const names[6] = { 0, "clock+tick", "uart", "usb", "panel", "nand+store" };

#if BOOT_STAGE_BLINKS
    uint32_t t0;
    uint8_t  i;

    UIO_LedRun(1);
    t0 = msTimer;
    while ((msTimer - t0) < 350) { }        /* a gap, so the groups can be told apart */
    for (i = 0; i < n; i++)
    {
        UIO_LedRun(0);
        t0 = msTimer;
        while ((msTimer - t0) < 90) { }
        UIO_LedRun(1);
        t0 = msTimer;
        while ((msTimer - t0) < 160) { }
    }
#endif

    /* the same information on the wire: a stamped trace line per stage. Stage 1 runs before the UART
       is configured, so its line is lost - everything from stage 2 on is readable. */
    UART_Debug("[");
    UART_DebugNum(msTimer);
    UART_Debug("] stage ");
    UART_DebugNum(n);
    UART_Debug(" ok: ");
    UART_Debug((n >= 1 && n <= 5) ? names[n] : "?");
    UART_Debug("\r\n");
}

int main(void)
{
    uint32_t hb = 0;
    uint32_t io = 0;
    uint32_t beacon = 0;
    uint8_t  lastMode;

    // The application lives at 0x08002000 (the bootloader owns the first 8 KB), so the vector table
    // must move with it BEFORE any interrupt is enabled. The vendor's system_stm32f10x-.c hardcodes
    // VECTAB_OFFSET to 0x0, which is why this is done here explicitly rather than by a -D flag.
    SCB->VTOR = 0x08002000UL;

    // ---- the LED proof, before anything else -----------------------------------------------------
    // DS2 lights within microseconds of the first instruction - on the 8 MHz HSI, with no PLL, no
    // timer, no UART and no watchdog configured. So on a cold power-up the blue LED alone answers the
    // question that has cost us days:
    //     dark                 -> this image was never entered (BOOT0 strap sends the MCU to the ROM
    //                             loader, or reset is held) - no firmware change can help
    //     on, then N blinks     -> main() ran and the clock came up: 7 blinks = 72 MHz, 1 = 8 MHz
    RCC->APB2ENR |= RCC_APB2ENR_IOPAEN | RCC_APB2ENR_AFIOEN;
    AFIO->MAPR = (AFIO->MAPR & ~0x07000000UL) | 0x04000000UL;   /* SWJ_CFG = 100: PA15 is GPIO */
    GPIOA->CRH = (GPIOA->CRH & ~(0xFUL << 28)) | (0x3UL << 28);
    GPIOA->BSRR = LO(PIN_LED_RW);

    clock_init();
    board_io_init();        /* release PA15 (blue LED) and PB4 (NAND CE#) from the debug port */

    // ---- the very first thing this image does: light DS2 --------------------------------
    // V2.1 bring-up marker. The LED comes on the instant the application executes - before the
    // UART, the panel, the NAND and the USB. "Dark LED after a flash" therefore means *this image
    // never started* (boot jump, clock, or a bad image), which is a different fault from "it started
    // and hung or crashed somewhere". It is the first thing to look at on a bench, and it costs two
    // register writes.
    GPIOA->CRH  = (GPIOA->CRH & ~(0xFUL << 28)) | (0x3UL << 28);   /* PA15 = output push-pull */
    GPIOA->BSRR = LO(PIN_LED_RW);

    tim4_init();
    boot_stage(1);          /* the tick runs */

    // The UART is the first thing that talks, so it is set up before anything slow (panel, NAND):
    // a node that can say "alive" but cannot paint is diagnosable; one that says nothing is not.
    UART_Init();
    boot_stage(2);          /* the console runs */

    // The banner goes out BEFORE the Mini-USB is brought up. If the USB peripheral ever misbehaves,
    // the node must still be able to say "I am running" on the PROGRAM lead: the old silent-node
    // problem must not be able to come back through a new door.
    //
    // The number comes from APP_VERSION_MAJOR/MINOR, never from a literal. This line was hard-coded
    // "V2.1" and stayed that way through the V2.2 and V2.3 builds, so the one line a bench reads first
    // said V2.1 while the chip answered "v2.3 ok ..." - and "there is no V2.3" was the reasonable
    // conclusion. One source of truth: app.h.
    UART_Debug("\r\nLCD node V");
    UART_DebugNum(APP_VERSION_MAJOR);
    UART_Debug(".");
    UART_DebugNum(APP_VERSION_MINOR);
    UART_Debug(" alive\r\n");

    /* V3.0: the board says WHO it is, not just what it is running. The UID is factory ROM, so this line is the
       answer to "which physical board am I holding?" without a tool, a folder number or a label - and it is the
       same value the CAN identity answer carries. Printed here, before USB, for the same reason the banner is:
       the console must work on a node whose peripherals are unhappy. */
    UID_Read();
    {
        char uidHex[25];
        UID_Hex(uidHex);
        UART_Debug("id: uid=");
        UART_Debug(uidHex);
        UART_Debug("\r\n");
    }

    UART_Debug("clock: ");
    UART_DebugNum(g_core_hz / 1000UL);
    UART_Debug(" kHz\r\n");
    UART_Debug("boot: rcc+tick done, usb next\r\n");

#if ENABLE_MINI_USB
    USB_Init();

    UART_Debug("usb: ");
    if (USB_IsUp())
        UART_Debug("ready (Mini-USB CDC, 48 MHz)\r\n");
    else
        UART_Debug("off (no 48 MHz - the crystal did not start)\r\n");
#else
    /* V4.0: the Mini-USB is a compile-time option and the production build does not carry it.
       Nothing is clocked, no pin is touched, no interrupt is armed - see app.h. */
    UART_Debug("usb: off (ENABLE_MINI_USB=0)\r\n");
#endif

    boot_stage(3);          /* USB bring-up returned */

    CFG_Load();

    LCD_Init();
    boot_stage(4);          /* panel init returned */
    LCD_SelfTest();         /* and prove what the pins are doing */
    /* V2.19: the geometry is the design's (0/2 landscape, 1/3 portrait) plus the ROTATE flip. Going through
       LAYOUT_SetOrientation() rather than LCD_Orientation(orientation) matters now that `orientation` means
       "flipped" and nothing else - the raw call would start the boot fills in portrait. */
    LAYOUT_SetOrientation(CFG_Mode());

    // ---- does the bus reach the glass at all? ---------------------------------------------------
    // Three full-screen fills, one per channel. If the panel stays black through these, the fault is
    // below the renderer (init sequence, data bus, panel supply), not in the layout - and no amount of
    // content debugging will help. If the colours appear, the bus and the init are fine and any
    // remaining blankness is geometry (orientation/window) or the scene.
    UART_Debug("lcd: ");
    UART_DebugNum(LCD_W);
    UART_Debug("x");
    UART_DebugNum(LCD_H);
    UART_Debug(" design=");                 /* V2.19: which design decides the geometry ... */
    UART_DebugNum(CFG_Mode());
    UART_Debug(" orient=");                 /* ... and the MADCTL mode it produced (0 portrait, 1 landscape, +2 flipped) */
    UART_DebugNum(CFG_OrientForDesign(CFG_Mode()));
    UART_Debug("\r\n");
    {
        static const uint32_t cyc[3] = { 0xFF0000UL, 0x00FF00UL, 0x0000FFUL };
        uint8_t i;
        for (i = 0; i < 3; i++)
        {
            uint32_t t0 = msTimer;
            LCD_FillArea(0, 0, LCD_W, LCD_H, cyc[i]);
            while ((msTimer - t0) < 220) { }     /* visible but short: R, G, B, then the design */
        }
    }

    if (STORE_Init() == 0 && STORE_IsReady())
    {
        FONT_LoadAll();
        LAYOUT_LoadAll();
        UART_Debug("content: ok\r\n");
    }
    else
    {
        UART_Debug("content: none (flash it over the pack channel)\r\n");
    }

    /* V2.28: audit the pack BEFORE anything is painted. A picture slot holding FAT debris used to look
       exactly like a design that has no picture, so the node started with a black/blue panel and a log
       where every line was healthy. Two short lines now name the component and the reason. */
    STORE_PackCheck();

    boot_stage(5);          /* NAND + content store ok */

    /* V2.45: name every step between the store and the heartbeat. On a board whose NAND carried vendor
       content the console went silent right here - stage 5 printed, then nothing, no heartbeat, and the node
       could not take a pack because it never reached the loop. "Silence after stage 5" was three candidates
       at once (DISK_Init / the CAN init / the panel), so each now says it started and it finished. */
    UART_Debug("boot: next=disk\r\n");
    /* The FAT12 volume the Mini-USB exposes as a removable drive (msc.c + disk.c). Mounting reads the
       two metadata blocks; on a fresh chip it formats the volume and says so on the console.
       V4.0: with ENABLE_MINI_USB=0 there is no USB Mass Storage, so there is no volume either - and
       no NAND block 512+ read, erased or formatted at boot. */
#if ENABLE_MINI_USB
    DISK_Init();
    UART_Debug("disk: ok\r\n");
#else
    UART_Debug("disk: off (ENABLE_MINI_USB=0) - no USB volume\r\n");
#endif

    PROTO_Init();
    {
        /* V3.3: this used to say "can: ok" unconditionally, right after a call whose init transitions
           could have failed silently (a BTR write outside init mode is ignored by the hardware, which is
           how a cell ends up "hearing everything and answering nothing"). The line now reports the truth,
           and ICAN_Init() leaves the cell in init mode - not acknowledging, not driving - when a step
           fails, so a mis-initialised node cannot disturb a live pair. */
        uint8_t can = ICAN_Init();

        if (can == 0)
            UART_Debug("can: ok\r\n");
        else
        {
            UART_Debug("can: NOT READY (init step ");
            UART_DebugNum(can);
            UART_Debug(") - see the line above; the boot continues on purpose\r\n");
        }
    }
    /* V3.1: the generation window, checked EXHAUSTIVELY on this board rather than argued about in a comment.
       It is the only thing that stops a replayed TARGET from reopening a session, so it is tested on every
       boot: for all 65 535 possible stored values, +1 / +32767 accepted, +32768 and the same value refused.
       A few tens of milliseconds, no RAM, no NAND - and a FAIL here is an unmissable line on the console. */
    PROTO_SelfTest();
    CREP_Init();
    UIO_Init();
    UART_Debug("uio: ok\r\n");

    g_scene.mode  = CFG_Mode();
    g_scene.dirty = 1;
    lastMode      = CFG_Mode();

    /* Apply the last scene that was persisted, BEFORE the first paint. The controller sends 0x010 only when the
       landing state changes, so after a reset nothing arrives until the next change: without this the glass
       showed the default screen while the landing was, for example, out of service. */
    {
        uint8_t c, a, o;

        if (CFG_GetScene(&c, &a, &o))
        {
            g_scene.code   = c;
            g_scene.arrows = a;
            g_scene.oos    = o;
            UART_Debug("scene: restored code=");
            UART_DebugNum(c);
            UART_Debug(" arrows=");
            UART_DebugNum(a);
            UART_Debug(" oos=");
            UART_DebugNum(o);
            UART_Debug("\r\n");
        }
    }

    // ---- who reset us, and what did the store find? ---------------------------------------------
    // One line per boot. This is the answer to "the upload said committed but the objects are gone":
    // if the node is being reset in the middle of an upload the next capture says "boot: IWDG"
    // instead of "boot: power"/"boot: pin", and the STORE line says whether the commit that the host
    // was told about is still readable. Cleared immediately so the next boot's cause is unambiguous.
    UART_Debug("boot: ");
    {
        uint32_t csr = RCC->CSR;
        if (csr & RCC_CSR_PORRSTF)  UART_Debug("power ");
        if (csr & RCC_CSR_PINRSTF)  UART_Debug("pin ");
        if (csr & RCC_CSR_IWDGRSTF) UART_Debug("IWDG ");
        if (csr & RCC_CSR_WWDGRSTF) UART_Debug("WWDG ");
        if (csr & RCC_CSR_SFTRSTF)  UART_Debug("soft ");
        if (csr & RCC_CSR_LPWRRSTF) UART_Debug("lowpower ");
        RCC->CSR |= RCC_CSR_RMVF;
    }
    UART_Debug("\r\n");
    NAND_DbgPrint();
    NAND_SelfTest();                 /* scratch page write+read: e/w/r/d and the first bytes */
    NAND_SelfTestPrint();
    STORE_DbgPrint();
#if ENABLE_MINI_USB
    DISK_DbgPrint();
#endif

    // ---- boot code on the blue LED ---------------------------------------------------------------
    // The blink count IS the clock the node achieved, so a bench with no UART still answers the one
    // question that decides whether the Mini-USB can work at all:
    //     7 blinks  -> 72 MHz (crystal + PLL): USB has its 48 MHz
    //     1 blink   -> 8 MHz  (HSI fallback, no crystal): USB is impossible, and the panel timings
    //                  are suspect too
    // then SOLID for three seconds once clocks, UART, config, panel and the NAND store have come up,
    // then the 1 Hz heartbeat. One glance separates: dark = never started, steady = stuck before the
    // self-check finished, N blinks + 3 s = everything came up.
    // It runs BEFORE iwdg_init(), because the watchdog would otherwise reset us during the pause.
    {
        uint32_t t0;
        volatile uint32_t guard;
        uint8_t  n = (uint8_t)(g_core_hz / 10000000UL);     /* 72 MHz -> 7, 8 MHz -> 0 */
        uint8_t  i;

        if (!n)
            n = 1;                                          /* the HSI fallback gets one short blink */

        /* This block spins on msTimer. If the millisecond tick ever stops, the boot stops HERE - after the
           STORE line and before "ready" - with no beacon, no reset and no message, which looks exactly
           like a dead node. The guards turn that into a bounded wait plus a printed verdict. */
        UART_Debug("blink start t=");
        UART_DebugNum((uint16_t)(msTimer & 0xFFFFUL));
        UART_Debug("\r\n");

        for (i = 0; i < n; i++)
        {
            UIO_LedRun(0);
            t0 = msTimer;
            guard = 0;
            while (((msTimer - t0) < 180) && (++guard < 20000000UL)) { }
            UIO_LedRun(1);
            t0 = msTimer;
            guard = 0;
            while (((msTimer - t0) < 320) && (++guard < 20000000UL)) { }
        }
        t0 = msTimer;
        guard = 0;
        while (((msTimer - t0) < 3000) && (++guard < 200000000UL)) { }

        UART_Debug("blink done t=");
        UART_DebugNum((uint16_t)(msTimer & 0xFFFFUL));
        UART_Debug("\r\n");
    }
    UIO_LedRun(0);

    // The watchdog is started only now: LCD_Init and STORE_Init (NAND timeouts) can take longer than
    // its 1 s period, and starting it earlier turned a slow boot into a reset loop.
    iwdg_init();
    UART_Debug("ready\r\n");

    while (1)
    {
        uint8_t ev;
        uint8_t crep;
        static uint8_t trace = 2;                /* trace the first two passes only */

        IWDG->KR = 0xAAAA;

        if (trace) UART_Debug("loop: enter\r\n");
        PROTO_Poll();
        if (trace) UART_Debug("loop: proto ok\r\n");
#if ENABLE_MINI_USB
        USB_Poll();                              /* keep the Mini-USB IN pipe busy (V2.1) */
        if (trace) UART_Debug("loop: usb ok\r\n");
#endif

        /* the panel inputs are polled at 10 ms, which is what their debounce assumes */
        if ((msTimer - io) >= 10)
        {
            io = msTimer;
            UIO_Poll();
        }

        ev = UIO_Events();
        if (ev & EV_K1_LONG)
        {
            MENU_Run();                                  /* 12 s of silence abandons  */
            g_scene.mode = CFG_Mode();
            /* V2.20: the menu painted its own screen over the design, so the glass is NOT what s_pe[]
               describes any more: invalidate, and repaint right here instead of arming g_scene.dirty and
               waiting for the quiet gate. On a live bus that gate is almost never open (a 0x010 frame arrives
               about once a second and PROTO_Quiet() wants 1500 ms of silence), so the menu screen used to stay
               on the glass until the next floor change - and that change then repainted ONE element over it:
               "the LCD shows something strange after the menu, I had to unplug it".
               Same pattern as the grab path below: render synchronously, then clear the flag. A menu visit is
               a deliberate, rare, local event (nobody uploads a pack while standing at the panel), so the
               quiet gate is deliberately bypassed only here. */
            LAYOUT_Invalidate();
            LAYOUT_Render(MAP_Design(), MAP_FloorText(g_scene.code), MAP_NextText());
            {
                /* a node with no pack (or a map that points at an empty design) makes LAYOUT_Render() return
                   without drawing, which would leave the MENU on the glass for ever - so fall back to the plain
                   background here rather than waiting for a paint that never comes */
                Design *d0 = LAYOUT_Get(0);
                if (!d0 || !d0->valid)
                    LCD_FillArea(0, 0, LCD_W, LCD_H, PAL_Color(PAL_BLACK));
            }
            g_scene.dirty = 0;
        }
        else if (ev & EV_K1_SHORT)
        {
            CFG_SetMode((uint8_t)((CFG_Mode() + 1) & 3));   /* V2.0: K1 cycles designs */
            CFG_Save();
            g_scene.dirty = 1;
        }
        else if (ev & EV_K2_SHORT)
        {
            CFG_SetMode((uint8_t)((CFG_Mode() + 3) & 3));
            CFG_Save();
            g_scene.dirty = 1;
        }

        if (CFG_Mode() != lastMode)
        {
            lastMode      = CFG_Mode();
            g_scene.mode  = lastMode;
            g_scene.dirty = 1;
        }

        /* the legacy wire, when the protocol selection allows it */
        crep = CREP_NewCode();
        if (crep && (protocol == 0 || protocol == 1 || protocol == 2))
            PROTO_ShowFloor((uint8_t)(crep - 1), g_scene.arrows);

/* The quiet gate keeps the upload alive: a paint blocks for hundreds of ms on the bit-banged 8080 bus and
   no frame is parsed while it runs. 200 ms of silence was not enough - the host's inter-object gap (acks,
   logging, the browser's own bookkeeping) can be longer than that, and then a repaint starts in the middle
   of the pack. V2.9 raised it to 1500 ms and the reason is in the field log of 2026-11-21: a 18 587 B font
   object was rejected with "NAK 3" (dropped DATA frames) twice while the node was repainting the panel, so
   the pack was left half-applied - new layout, old font - and the floor number came out in the wrong face
   and the wrong size.

   V2.25: the gate is for the UPLOAD, not for the repaint. It used to be unconditional, and a live line
   carries a 0x010 frame about once a second, so 1.5 s of silence almost never happens - after a pack was
   committed the new picture simply never appeared ("I uploaded the 24-bit picture and the background is
   still black") and the panel kept the old glass until a power cycle. The rule is now: while an object is
   being received, or within 3 s of the last commit, still wait for silence; once the transfer is over,
   repaint at once. The paint itself is fast - a 24-bit 854x480 background measured 490 ms on this board. */
        {
            uint8_t uploading = (uint8_t)(PROTO_IsBusy() ||
                                (uint32_t)(msTimer - g_lastCommitMs) <= 3000U);

            /* V3.4: PROTO_ServiceSession() USED TO BE CALLED HERE. It now lives at the end of
               PROTO_PollCan(), which is the function that drained the frames that created the pending
               session - and which both this loop AND the panel menu loop call. Calling it here as well
               would be harmless (it returns unless the state is SES_PENDING) but it would leave two call
               sites for one state transition, and the menu would still be unable to complete a session.
               One call site, at the drain: see proto.c, PROTO_PollCan(). */

            /* V2.52: the post-commit reload, moved here from OP_END. FONT_Load/LAYOUT_LoadAll read the newly
               committed objects back out of NAND; doing that inside the END handler meant the next object's
               BEGIN arrived during the reload and was never acknowledged - measured on a 2.7 MB pack as
               "BEGIN not acked (try 1..6) for object 1 (107 769 B)", so the pack could never proceed. Same
               rule as the ack: nothing that touches the NAND may sit between a received frame and its answer,
               and it must not sit in the path that accepts the *next* frame either. */
            if (!uploading && PROTO_TakeReload())
            {
                FONT_Load(0); FONT_Load(1); FONT_Load(2);
                LAYOUT_LoadAll();
                LAYOUT_Invalidate();
                g_scene.dirty = 1;
            }

            if (g_scene.dirty && !lcd_freeze && (!uploading || PROTO_QuietAll(1500)))
            {
                if (trace) UART_Debug("loop: paint\r\n");
                LAYOUT_Render(MAP_Design(), MAP_FloorText(g_scene.code), MAP_NextText());
                if (trace) UART_Debug("loop: paint ok\r\n");
                g_scene.dirty = 0;
            }
        }
        if (trace)
            trace--;

        /* A grab must photograph a COMPLETE frame. The painter can take seconds on an element, so reading
           GRAM when the request arrives captures a half-painted screen - which is what made the first two
           grabs show "boxes in place but empty". Repaint synchronously, then read. */
        if (g_grab)
        {
            uint8_t step = g_grab;
            g_grab = 0;
            LAYOUT_Render(MAP_Design(), MAP_FloorText(g_scene.code), MAP_NextText());
            g_scene.dirty = 0;
            LCD_Grab(step);
        }

        if ((msTimer - hb) >= 1000)
        {
            hb = msTimer;
            UIO_Heartbeat();
            UIO_Led(0, g_scene.callUp);
            UIO_Led(1, g_scene.callDn);
        }

        // A once-a-second beacon on the debug UART. It costs about 11 bytes per second, and it makes "is
        // the node alive on this wire?" answerable at any moment instead of only in the few milliseconds
        // after a reset - which is what we could not do while chasing a silent board.
        //
        // It must NOT print while the host is streaming, and that is not cosmetic: UART_Debug blocks until
        // the byte is shifted out, 13 bytes at 115 200 take 1.13 ms, and a 0xA5 frame is 0.78 ms. The STM32F1
        // USART has a one-byte receive register and no FIFO, so a beacon in the middle of an upload drops a
        // frame - which the host sees as "NAK 3 (sequence mismatch)" a few frames later, on objects long
        // enough to straddle the once-per-second tick (5015 B = 836 frames = 651 ms). Same gate as the paint.
        //
        // The version is derived, not typed: this line said "V2.1 alive" through the V2.2 and V2.3 builds, so
        // the only thing a bench could read off the wire disagreed with the chip. The word "alive" stays,
        // because that is what tools\*.ps1 match on to tell our firmware from noise.
        if ((msTimer - beacon) >= 1000 && PROTO_Quiet(150))
        {
            beacon = msTimer;
            UART_Debug("v");
            UART_DebugNum(APP_VERSION_MAJOR);
            UART_Debug(".");
            UART_DebugNum(APP_VERSION_MINOR);
            UART_Debug(" alive\r\n");
        }
    }
}

// ------------------------------------------------------------- last resort ---
void HardFault_Handler(void)
{
    /* a fault must not leave the panel showing a stale floor: reset and come back clean */
    NVIC_SystemReset();
}
