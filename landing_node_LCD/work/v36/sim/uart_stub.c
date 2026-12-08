/*
 *  uart_stub.c / harness.c helpers for the store harness (work/v36/sim).
 *
 *  The console is captured into a ring instead of a UART, so the harness can show what the REAL store.c
 *  printed ("store: no free run of N block(s) ...") next to its own assertions.
 */
#include "uart.h"
#include <string.h>

static char     s_txt[2048];
static uint16_t s_n;

static void put(const char *s) { while (*s && s_n < sizeof(s_txt) - 1) s_txt[s_n++] = *s++; s_txt[s_n] = 0; }

void UART_Init(void) { s_n = 0; s_txt[0] = 0; }
void UART_SendByte(uint8_t b) { char c[2]; c[0] = (char)b; c[1] = 0; put(c); }
void UART_Send(const uint8_t *d, uint16_t len) { uint16_t i; for (i = 0; i < len; i++) UART_SendByte(d[i]); }
void UART_SendStr(const char *s) { put(s); }
void UART_Debug(const char *s) { put(s); }
void UART_DebugNum(uint32_t v)
{
    char b[12]; int i = 11;
    b[i] = 0;
    if (!v) b[--i] = '0';
    while (v) { b[--i] = (char)('0' + (v % 10u)); v /= 10u; }
    put(&b[i]);
}
void UART_DebugHex(uint32_t v)
{
    static const char *h = "0123456789ABCDEF";
    UART_SendByte((uint8_t)h[(v >> 4) & 0xF]);
    UART_SendByte((uint8_t)h[v & 0xF]);
}
uint16_t UART_Available(void) { return 0; }
uint8_t  UART_ReadByte(void) { return 0; }

const char *sim_console(void) { return s_txt; }
