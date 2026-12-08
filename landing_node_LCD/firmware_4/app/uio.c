//
//  uio.c -- see uio.h. PA1 = K1, PA4 = K2, PA6/PA3 = the call buttons, PA5/PA2 = their lamps,
//  PA7 = buzzer, PA15 = heartbeat. All from uio.c of the vendor firmware.
//
#include "uio.h"
#include "ican.h"
#include "config.h"

static uint8_t  s_events;
static uint8_t  s_callMask;

/* V2.23: the key timers are milliseconds, not poll counts.
 *
 * The debounce and the long-press threshold used to be counted in UIO_Poll() CALLS: 6 calls of debounce and
 * KEY_LONG_MS/10 = 150 calls for "long". That is only true where the poll really happens every 10 ms - the main
 * loop. MENU_Run() polls in a tight loop (thousands of times a second), so inside the menu ANY press reached
 * 150 counts in a few milliseconds and came out as EV_K1_LONG: the long press that opens the menu was followed
 * by "the next push jumps straight back out". With msTimer the meaning no longer depends on who is polling, so
 * short = advance, long = leave, at the same speed in the menu as outside it. */
static uint8_t  s_k1Raw, s_k2Raw;          /* the last sample, for the debounce window */
static uint32_t s_k1Edge, s_k2Edge;        /* msTimer when that sample changed         */
static uint32_t s_k1DownMs, s_k2DownMs;    /* msTimer when the debounced press started */
static uint8_t  s_k1Low, s_k2Low;          /* the debounced level                      */
static uint8_t  s_k1LongDone;              /* the long event has already been sent     */
static uint32_t s_beepUntil;

void UIO_Init(void)
{
    RCC->APB2ENR |= RCC_APB2ENR_IOPAEN;

    /* PA2, PA5, PA7, PA15 outputs (50 MHz push-pull) */
    GPIOA->CRL = (GPIOA->CRL & ~((0xFUL << 8) | (0xFUL << 20) | (0xFUL << 28)))
               |  (0x3UL << 8) | (0x3UL << 20) | (0x3UL << 28);
    GPIOA->CRH = (GPIOA->CRH & ~(0xFUL << 28)) | (0x3UL << 28);

    /* PA1, PA3, PA4, PA6 inputs with pull-up: the buttons switch to ground */
    GPIOA->CRL = (GPIOA->CRL & ~((0xFUL << 4) | (0xFUL << 12) | (0xFUL << 16) | (0xFUL << 24)))
               |  (0x8UL << 4) | (0x8UL << 12) | (0x8UL << 16) | (0x8UL << 24);
    GPIOA->BSRR = LO(PIN_KEY1) | LO(PIN_KEY2) | LO(PIN_BTN_UP) | LO(PIN_BTN_DN);

    GPIOA->BRR = LO(PIN_BUZZER);

    /* V2.23: start both time bases now, so a key already held at boot is measured from here */
    s_k1Edge = s_k2Edge = msTimer;
    s_k1DownMs = s_k2DownMs = msTimer;
}

static uint8_t pin_low(uint8_t pin)
{
    return (GPIOA->IDR & LO(pin)) ? 0 : 1;
}

void UIO_Poll(void)
{
    /* ---- K1: debounce in ms, then short or long (see the note on the timers above) ---- */
    {
        uint8_t raw = pin_low(PIN_KEY1);

        if (raw != s_k1Raw)
        {
            s_k1Raw  = raw;
            s_k1Edge = msTimer;
        }
        if (raw != s_k1Low && (uint32_t)(msTimer - s_k1Edge) >= KEY_DEBOUNCE_MS)
        {
            s_k1Low = raw;
            if (raw)
            {
                s_k1LongDone = 0;
                s_k1DownMs   = msTimer;
            }
            else if (!s_k1LongDone)
            {
                s_events |= EV_K1_SHORT;         /* released before the long threshold */
            }
        }
        if (s_k1Low && !s_k1LongDone && (uint32_t)(msTimer - s_k1DownMs) >= KEY_LONG_MS)
        {
            s_k1LongDone = 1;
            s_events |= EV_K1_LONG;
        }
    }

    /* ---- K2: the same debounce, short only ---- */
    {
        uint8_t raw = pin_low(PIN_KEY2);

        if (raw != s_k2Raw)
        {
            s_k2Raw  = raw;
            s_k2Edge = msTimer;
        }
        if (raw != s_k2Low && (uint32_t)(msTimer - s_k2Edge) >= KEY_DEBOUNCE_MS)
        {
            s_k2Low = raw;
            if (raw)
            {
                s_k2DownMs = msTimer;
            }
            else
            {
                s_events |= EV_K2_SHORT;
            }
        }
    }


    /* ---- the landing call buttons: a level has to hold for CALL_DEBOUNCE_MS, then one CAN frame ----
       V2.23: this used to count 6 polls. In the menu (polled in a tight loop) that is a tenth of a
       millisecond, so a bouncy contact could send a call the operator never made. */
    {
        static uint8_t  last = 0;
        static uint8_t  rawUp, rawDn;
        static uint32_t edgeUp, edgeDn;
        uint8_t m = 0;

        {
            uint8_t r = pin_low(PIN_BTN_UP);
            if (r != rawUp) { rawUp = r; edgeUp = msTimer; }
        }
        {
            uint8_t r = pin_low(PIN_BTN_DN);
            if (r != rawDn) { rawDn = r; edgeDn = msTimer; }
        }
        if (rawUp && (uint32_t)(msTimer - edgeUp) >= CALL_DEBOUNCE_MS) m |= 1;
        if (rawDn && (uint32_t)(msTimer - edgeDn) >= CALL_DEBOUNCE_MS) m |= 2;

        s_callMask = m;
        if (m != last)
        {
            last = m;
            ICAN_SendButton(m);
        }
    }

    /* ---- buzzer and heartbeat ---- */
    if (s_beepUntil && (int32_t)(msTimer - s_beepUntil) >= 0)
    {
        GPIOA->BRR = LO(PIN_BUZZER);
        s_beepUntil = 0;
    }
}

uint8_t UIO_Events(void)
{
    uint8_t e = s_events;
    s_events = 0;
    return e;
}

uint8_t UIO_CallMask(void)
{
    return s_callMask;
}

void UIO_Led(uint8_t which, uint8_t on)
{
    uint8_t pin = which ? PIN_LED_DN : PIN_LED_UP;
    if (on) GPIOA->BSRR = LO(pin);
    else    GPIOA->BRR  = LO(pin);
}

void UIO_LedRun(uint8_t on)
{
    /* DS2, the blue LED on PA15 (schematic: net "LED" -> MCU pin 50). Held here rather than toggled by
       the heartbeat, so the firmware can say "the image started and the self-check passed" with a solid
       light instead of a pattern that has to be counted. */
    if (on) GPIOA->BSRR = LO(PIN_LED_RW);
    else    GPIOA->BRR  = LO(PIN_LED_RW);
}

void UIO_Heartbeat(void)
{
    static uint8_t on;
    on = (uint8_t)!on;
    if (on) GPIOA->BSRR = LO(PIN_LED_RW);
    else    GPIOA->BRR  = LO(PIN_LED_RW);
}

void UIO_Beep(uint16_t ms)
{
    GPIOA->BSRR = LO(PIN_BUZZER);
    s_beepUntil = msTimer + ms;
}
