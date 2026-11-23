//
//  ican.h -- CAN1 at 100 kbit/s, the same wiring and framing the vendor firmware and the CAN-IO node
//  use, so an existing controller keeps working untouched.
//
#ifndef ICAN_H
#define ICAN_H

#include "app.h"

void    ICAN_Init(void);
/* change the bit rate at run time (prescaler; 36 = 100 kbit/s, 29 = 125k, 18 = 200k, 14 = 250k, 7 = 500k) */
void    ICAN_SetBitrate(uint8_t prescaler);
/* V2.39: pin the bus rate by kbit/s - 100 / 250 / 500 as in ican.c's s_rates[] table, 0 = autobaud. Used by
   the console sweep and by the CAN_RATE_KBPS build option (a dedicated bus with no iCan controller). */
void     ICAN_SetRate(uint16_t kbps);
/* the rate the bus is actually running at, and whether autobaud chose it (the CAN doctor reports it) */
uint16_t ICAN_Rate(void);
uint8_t  ICAN_IsAutoBaud(void);
void    ICAN_Send(uint16_t id, const uint8_t data[8]);
/* frames arrive in the RX interrupt; it only queues them, PROTO_Poll does the work */
uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc);
/* the landing call buttons go out as StdId = node address, DLC 1, D0 = bitmask */
void    ICAN_SendButton(uint8_t mask);

/* ---- diagnostics (console keys) ---------------------------------------------------------------
   ICAN_Counters: rec/tec/lec straight out of CAN1->ESR - "has this node ever seen a dominant bit?"
   ICAN_LoopbackTest: transmit into the peripheral's own receiver (SILM+LBKM), so the MCU side (CAN1,
   the accept-all filter, the RX0 interrupt, the queue) is proven without a bus. If the loopback passes
   and the bus still shows nothing, the fault is outside the MCU. Both leave the bus as they found it. */
void    ICAN_Counters(uint8_t *rec, uint8_t *tec, uint8_t *lec, uint8_t *state);
uint8_t ICAN_LoopbackTest(uint16_t id, const uint8_t data[8], uint16_t *rxId, uint8_t rxData[8]);
/* transmit one frame on the real pair and report whether another node ACKed it (see ican.c) */
uint8_t ICAN_TestAck(uint8_t *tecBefore, uint8_t *tecAfter, uint32_t *tsrOut);

#endif
