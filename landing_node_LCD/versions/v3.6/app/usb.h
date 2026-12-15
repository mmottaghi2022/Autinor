//
//  usb.h -- the Mini-USB port of the LCD node V2.1: a CDC-ACM virtual COM port on PA11/PA12.
//
//  It is a *second carrier* for what the node already says and receives; the PROGRAM header (USART1,
//  2 Mbaud, the flashing lead) is untouched. See docs\lcd-node-v2.1-milestone.md.
//
#ifndef USB_H
#define USB_H

#include "board.h"

/* Bring the device up. Returns quietly when 48 MHz is not available (no crystal -> HSI fallback),
   so a node without a working crystal keeps behaving exactly like V2.0. */
void     USB_Init(void);

uint8_t  USB_IsUp(void);            /* peripheral started (48 MHz was available)   */
uint8_t  USB_IsConfigured(void);    /* the host has issued SET_CONFIGURATION       */

/* housekeeping from the main loop: keeps the bulk IN pipe busy */
void     USB_Poll(void);

/* called from the shared USB_LP_CAN1_RX0 vector in ican.c */
void     USB_IrqHandler(void);

/* transmit: Write() copies what fits (console text must never block a paint); WriteAll() waits up
   to `ms` for space, which is what the protocol acks need. */
uint16_t USB_Write(const uint8_t *d, uint16_t len);
uint16_t USB_WriteAll(const uint8_t *d, uint16_t len, uint32_t ms);
void     USB_SendByte(uint8_t b);
void     USB_SendStr(const char *s);
void     USB_SendNum(uint32_t v);

/* receive ring, drained by proto.c exactly like the UART ring */
uint16_t USB_Available(void);
uint8_t  USB_ReadByte(void);
void     USB_FlushInput(void);

/* one line on the debug carriers describing what the USB peripheral itself sees: whether it is
   running, whether the host has configured it, the assigned address and - the interesting one for a
   "Windows does not recognise it" - the raw state of D+/D- read straight from the transceiver. */
void     USB_DbgPrint(void);

#endif /* USB_H */
