//
//  crep.c -- see crep.h.
//
//  Two wires, both edges timed on PA0: TIM2_CH1 captures the falling edge, CH2 the rising one using
//  IndirectTI, so both periods are measured from the same pin and PA1 stays free for K1 (that is
//  exactly what the vendor firmware does).
//
#include "crep.h"

static volatile uint8_t  s_code;
static volatile uint8_t  s_new;
static volatile uint16_t s_tLow, s_tHigh;

void CREP_Init(void)
{
    RCC->APB2ENR |= RCC_APB2ENR_IOPAEN | RCC_APB2ENR_AFIOEN;
    RCC->APB1ENR |= RCC_APB1ENR_TIM2EN;

    /* PA0 floating input */
    GPIOA->CRL = (GPIOA->CRL & ~0xFUL) | 0x4UL;

    TIM2->PSC  = (uint16_t)((SYSCLK_HZ / 4000UL) - 1);   /* 4 kHz tick -> counts of 0.25 ms  */
    TIM2->ARR  = 0xFFFF;
    TIM2->CCMR1 = (1UL << 0)                             /* CC1S = 01: CH1 on TI1            */
                | (2UL << 8)                             /* CC2S = 10: CH2 on TI1 (indirect) */
                | (3UL << 4) | (3UL << 12);              /* both filters                     */
    TIM2->CCER  = TIM_CCER_CC1E                          /* CH1 falling                     */
                | TIM_CCER_CC2E | TIM_CCER_CC2P;         /* CH2 rising                      */

    TIM2->DIER |= TIM_DIER_CC1IE | TIM_DIER_CC2IE;
    TIM2->CR1  |= TIM_CR1_CEN;

    NVIC_EnableIRQ(TIM2_IRQn);
    NVIC_SetPriority(TIM2_IRQn, 1);

    s_new = 0;
}

void TIM2_IRQHandler(void)
{
    static uint16_t old;
    static uint16_t tLow;
    uint16_t now;

    if (TIM2->SR & TIM_SR_CC1IF)
    {
        now  = (uint16_t)TIM2->CCR1;
        tLow = (uint16_t)((now - old) / 4);              /* 4 kHz -> ms */
        old  = now;
        TIM2->SR = (uint16_t)~TIM_SR_CC1IF;
    }
    if (TIM2->SR & TIM_SR_CC2IF)
    {
        uint16_t tHigh;
        now   = (uint16_t)TIM2->CCR2;
        tHigh = (uint16_t)((now - old) / 4);
        old   = now;
        s_tLow  = tLow;
        s_tHigh = tHigh;
        TIM2->SR = (uint16_t)~TIM_SR_CC2IF;

        /* CREP1 framing, straight from crep.c: a 50-200 ms pair marks the start, then N short
           pairs each count one step; the count is the code. */
        {
            static unsigned int state = 0xFFFF;
            if ((tLow > 50) && (tLow < 200) && (tHigh > 50) && (tHigh < 200))
            {
                if (state < 60)
                {
                    s_code = (uint8_t)state;
                    s_new  = 1;
                }
                state = 0;
            }
            else if ((state < 64) && (tLow > 3) && (tLow < 20) && (tHigh > 3) && (tHigh < 20))
            {
                state++;
            }
            else
            {
                state = 0xFFFF;
            }
        }
    }
}

void CREP_Poll(void)
{
    /* nothing to do: the interrupt did it. Kept so the main loop reads the same everywhere. */
}

uint8_t CREP_NewCode(void)
{
    if (!s_new)
        return 0;
    s_new = 0;
    return (uint8_t)(s_code + 1);        /* 0 means "nothing new", so the code is offset by one */
}
