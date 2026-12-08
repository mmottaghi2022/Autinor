//
//  uart.h -- USART1 on the PROGRAM header: the flashing lead and the content carrier.
//
//  PA9 = TX, PA10 = RX, 2 000 000 baud 8N1 (the vendor firmware's UART_SPEED, so the same lead and
//  the same rate work before and after this firmware is flashed). Received bytes go into a ring
//  buffer; proto.c drains it and looks for 0xA5-framed 0x2A0 frames (docs\lcd-node-protocol.md §7).
//
#ifndef UART_H
#define UART_H

#include "board.h"

/* The PROGRAM lead runs at the application rate.
 *
 * 921 600, not 115 200: a full-screen 24-bit picture is 1.2 MB, which is 10 minutes at 115 200 and ~20 s
 * here. Safe on this hardware because received bytes go through an interrupt and a ring buffer
 * (uart.c: USART1_IRQHandler + s_rx), never a polled DR - at 921 600 a byte arrives every 10.9 us and the
 * ISR needs ~0.4 us. BRR = 72 000 000 / 921 600 = 78, i.e. an actual 923 077 baud (+0.16 %, well inside
 * the ~2 % a UART tolerates).
 *
 * Recoverable by construction: the ST ROM loader still speaks 115 200 8E1, which is the rate ftdi-flash.ps1
 * and stm32flash use, so a wrong application baud can never lock the board - it can always be reflashed.
 *
 * A one-off build can still pick any rate:  build.ps1 -Define UART_BAUD=115200 */
#ifndef UART_BAUD
#define UART_BAUD           921600UL
#endif
/* V2.13: 1024 bytes = 11 ms of buffering at 921 600. 512 was enough while the painter and the beacon were
   the only things that could keep the main loop away from the ring - but STORE_Data() programs a 2 KB NAND
   page every 2 KB received, and that write blocks for ~4-10 ms. During it the ring of 512 B overflows, one
   frame is lost, the node answers NAK 3 and the object dies: "NAK 3 at frame 3680 of object 1" on a 166 KB
   font, twice, while every object under 2 KB went through untouched. Doubling the ring covers a whole page
   program with margin, and proto.c no longer kills an object on a single sequence gap. */
#define UART_RX_SIZE        1024
#define UART_FRAME_SYNC     0xA5

void    UART_Init(void);
void    UART_SendByte(uint8_t b);
void    UART_Send(const uint8_t *d, uint16_t len);
void    UART_SendStr(const char *s);
/* debug output: compiled in only when DBG_UART is 1, and only when nothing is uploading */
void    UART_Debug(const char *s);
void    UART_DebugNum(uint32_t v);
void    UART_DebugHex(uint32_t v);

uint16_t UART_Available(void);
uint8_t  UART_ReadByte(void);          /* 0 when empty; check UART_Available first */

#endif
