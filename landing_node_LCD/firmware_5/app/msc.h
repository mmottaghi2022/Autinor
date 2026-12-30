//
//  msc.h -- USB Mass Storage (Bulk-Only Transport + the SCSI subset Windows asks for), on EP4 IN /
//  EP5 OUT of the Mini-USB port. It is a *second function* next to the CDC console, so the pack
//  protocol on the virtual COM port keeps working unchanged.
//
//  The transport moves one 512-byte sector at a time through a single RAM buffer. The packet memory
//  itself is handled in usb.c (only it knows the PMA), so this module never touches the peripheral:
//      usb.c ISR   -> MSC_RxPacket()  (64 bytes of a CBW or of a WRITE data phase)
//      usb.c poll  -> MSC_Poll()      (does the NAND work: DISK_Read/DISK_Write)
//                     MSC_TxGet()     (next 64 bytes to put in EP4)
//      usb.c ISR   -> MSC_TxDone()    (the host took that packet)
//
#ifndef MSC_H
#define MSC_H

#include "app.h"

void     MSC_Init(void);                        /* forget any transfer (bus reset / new config) */

/* main loop: performs the NAND side of the transfer */
void     MSC_Poll(void);

/* EP4 IN (data + CSW) */
uint8_t  MSC_TxPending(void);                   /* something to send right now                  */
uint16_t MSC_TxGet(const uint8_t **p);          /* 0 = nothing, else 1..64 bytes at *p           */
void     MSC_TxDone(void);                      /* the 64-byte packet has been accepted          */

/* EP5 OUT (CBW + WRITE data) */
uint8_t  MSC_RxReady(void);                     /* the state machine wants an OUT packet        */
void     MSC_RxPacket(const uint8_t *d, uint16_t n);

#endif /* MSC_H */
