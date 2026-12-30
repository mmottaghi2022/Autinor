//
//  uart.c -- see uart.h. Register level: USART1 is on APB2 (72 MHz), so BRR = 36 for 2 Mbaud exactly
//  (72000000 / 2000000 = 36, no fractional error at all).
//
#include "uart.h"
#include "proto.h"
#if ENABLE_MINI_USB
#include "usb.h"                                 /* the Mini-USB second console sink, V4.0 switch */
#endif

#ifndef DBG_UART
#define DBG_UART 1          /* set to 0 for a silent production build */
#endif

static volatile uint8_t  s_rx[UART_RX_SIZE];
static volatile uint16_t s_head, s_tail;

void UART_Init(void)
{
    /* PA9 = TX (AF push-pull 50 MHz), PA10 = RX (input pull-up) */
    RCC->APB2ENR |= RCC_APB2ENR_IOPAEN | RCC_APB2ENR_USART1EN;
    GPIOA->CRH = (GPIOA->CRH & ~((0xFUL << 4) | (0xFUL << 8)))
               |  (0xBUL << 4)              /* PA9  = AF PP, 50 MHz  */
               |  (0x8UL << 8);             /* PA10 = input, pull-up */

    /* V2.1b: disable the USART before re-programming it. The bootloader has already been talking on
       this port, so UE/TE/RE are set and a stale frame can hold TXE/TC - the application used to hang
       here (its trace stopped right after "stage 1"). Disable, then configure from a clean state. */
    USART1->CR1 = 0;

    /* BRR from the clock that was actually achieved: 72 MHz / 115200 = 625, and 8 MHz / 115200 = 69
       on the no-crystal fallback - so the rate is right either way. */
    USART1->BRR = (uint16_t)(g_apb2_hz / UART_BAUD);
    USART1->CR1 = USART_CR1_UE | USART_CR1_TE | USART_CR1_RE | USART_CR1_RXNEIE;
    NVIC_EnableIRQ(USART1_IRQn);
    NVIC_SetPriority(USART1_IRQn, 2);
}

void USART1_IRQHandler(void)
{
    if (USART1->SR & USART_SR_RXNE)
    {
        uint8_t b = (uint8_t)(USART1->DR & 0xFF);
        uint16_t next = (uint16_t)((s_head + 1) % UART_RX_SIZE);
        if (next != s_tail)                 /* drop on overflow, never block the ISR */
        {
            s_rx[s_head] = b;
            s_head = next;
        }
    }
    if (USART1->SR & USART_SR_ORE)          /* overrun: clear it and carry on */
    {
        (void)USART1->DR;
    }
}

void UART_SendByte(uint8_t b)
{
    while (!(USART1->SR & USART_SR_TXE)) { }
    USART1->DR = b;
}

void UART_Send(const uint8_t *d, uint16_t len)
{
    uint16_t i;
    for (i = 0; i < len; i++)
        UART_SendByte(d[i]);
    /* V2.1b: bounded. Waiting forever for TC turned a stale USART state into a dead node - the boot
       trace stopped right after its first line because of exactly this loop. TXE above already
       guarantees the bytes reached the shift register, which is all a console line needs. */
    {
        uint32_t guard = 200000UL;
        while (!(USART1->SR & USART_SR_TC) && guard--)
            ;
    }
}

void UART_SendStr(const char *s)
{
    while (*s)
        UART_SendByte((uint8_t)*s++);
}

void UART_Debug(const char *s)
{
#if DBG_UART
#ifndef DIAG_TRACE
    if (PROTO_IsBusy())                      /* never talk over an upload */
        return;
#else
    /* DIAG build only: PROTO_IsBusy() is true for the whole transfer, which muted every
       [RX]/[DISP]/[DIAG]/[TX] line of an upload (measured 2026-12-16).  Keep the trace on. */
#endif
    UART_SendStr(s);
#if ENABLE_MINI_USB
    USB_SendStr(s);                          /* V2.1: the same line on the Mini-USB console */
#endif
#else
    (void)s;
#endif
}

void UART_DebugNum(uint32_t v)
{
#if DBG_UART
    char b[11];
    int  i = 10;
#if ENABLE_MINI_USB
    uint32_t keep = v;                       /* the digit loop consumes v; USB_SendNum() needs the copy */
#endif

#ifndef DIAG_TRACE                         /* DIAG build: see UART_Debug */
    if (PROTO_IsBusy())
        return;
#endif
    b[i] = 0;
    if (!v)
        b[--i] = '0';
    while (v && i)
    {
        b[--i] = (char)('0' + (v % 10));
        v /= 10;
    }
    UART_SendStr(&b[i]);
#if ENABLE_MINI_USB
    USB_SendNum(keep);
#endif
#else
    (void)v;
#endif
}

void UART_DebugHex(uint32_t v)
{
#if DBG_UART
    char b[12];
    int  i = 11;

#ifndef DIAG_TRACE                         /* DIAG build: see UART_Debug */
    if (PROTO_IsBusy())
        return;
#endif
    b[i] = 0;
    do
    {
        uint32_t d = v & 0xFu;
        b[--i] = (char)((d < 10) ? ('0' + d) : ('A' + (d - 10)));
        v >>= 4;
    } while (v && i);
    b[--i] = 'x';
    b[--i] = '0';
    UART_SendStr(&b[i]);
#if ENABLE_MINI_USB
    USB_SendStr(&b[i]);
#endif
#else
    (void)v;
#endif
}

uint16_t UART_Available(void)
{
    return (uint16_t)((s_head + UART_RX_SIZE - s_tail) % UART_RX_SIZE);
}

uint8_t UART_ReadByte(void)
{
    uint8_t b;
    if (s_head == s_tail)
        return 0;
    b = s_rx[s_tail];
    s_tail = (uint16_t)((s_tail + 1) % UART_RX_SIZE);
    return b;
}
