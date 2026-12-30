//
//  ican.h -- CAN1 at 100 kbit/s, the same wiring and framing the vendor firmware and the CAN-IO node
//  use, so an existing controller keeps working untouched.
//
#ifndef ICAN_H
#define ICAN_H

#include "app.h"

/* V3.3: returns 0 when the cell came up, non-zero = the init step that failed (1 could not enter init
   mode, 2 could not leave it, 3 could not pin the rate). The boot continues either way - see ican.c. */
uint8_t ICAN_Init(void);
/* 0 = the last init sequence completed; otherwise the failing step. Console/diagnostic only. */
uint8_t ICAN_InitFault(void);
/* V3.5: retry a failed init transition (bounded, at most every ICAN_RETRY_MS). Called on every pass by
   ICAN_Service(); returns 1 when the cell is in normal mode - able to acknowledge and to transmit. */
uint8_t ICAN_EnsureReady(void);
/* change the bit rate at run time (prescaler; 36 = 100 kbit/s, 29 = 125k, 18 = 200k, 14 = 250k, 7 = 500k).
   V3.3: 1 = programmed, 0 = the cell refused the transition (BTR is then NOT written). */
uint8_t ICAN_SetBitrate(uint8_t prescaler);
/* V2.39: pin the bus rate by kbit/s - 100 / 250 / 500 as in ican.c's s_rates[] table, 0 = autobaud. Used by
   the console sweep and by the CAN_RATE_KBPS build option (a dedicated bus with no iCan controller).
   V3.3: 1 = the rate is now really programmed, 0 = unknown rate or the transition failed. */
uint8_t  ICAN_SetRate(uint16_t kbps);
/* the rate the bus is actually running at, and whether autobaud chose it (the CAN doctor reports it) */
uint16_t ICAN_Rate(void);
uint8_t  ICAN_IsAutoBaud(void);
void    ICAN_Send(uint16_t id, const uint8_t data[8]);
/* frames arrive in the RX interrupt; it only queues them, PROTO_Poll does the work */
uint8_t ICAN_Pop(uint16_t *id, uint8_t data[8], uint8_t *dlc);
/* V3.3: move whatever the hardware FIFO0 holds into the queue. Called by the RX interrupt AND by the
   main loop, so a frame is received even on a board whose receive interrupt never fires. */
void    ICAN_Service(void);
/* V3.3: which receive path has seen traffic since boot - the interrupt (bit 4 of the doctor's flags
   byte) or the main-loop drain (bit 5)? */
uint8_t ICAN_RxIrqSeen(void);
uint8_t ICAN_RxByPollSeen(void);
/* V3.4: classified receive-queue losses (bulk DATA / session control / overwrites) and the always-on
   FIFO0-overrun and TX-no-mailbox counters, read through one call. Any pointer may be NULL. The counters
   exist in the release build; only the DIAG build prints them. */
void    ICAN_RingStats(uint16_t *lostData, uint16_t *lostControl, uint16_t *overwrote,
                       uint16_t *fifoOverruns, uint16_t *txNoMailbox);
/* V3.6 R6: the longest CAN transmit-mailbox wait ever observed, in poll iterations (~8 cycles each at
   72 MHz). Bounded by ican_tx_budget() - one worst-case frame at the current rate - so this reading is
   the bench evidence for whether that bound is realistic. Diagnostic only. */
uint16_t ICAN_TxWaitMax(void);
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

/* V3.2 diagnostic build only (-Define DIAG_TRACE=1): the RX interrupt stores bounded records instead of
   printing, and this drains them from the MAIN LOOP. Declared only when the trace is compiled in, so a
   normal build has neither the function nor the call. */
#ifdef DIAG_TRACE
void    ICAN_DiagDump(void);
/* V4.1 diagnostic-only FIFO0 hold-off (console W / X / Y = k 1 / 2 / 3). Masks interrupts with the
   project PRIMASK helpers, waits (read-only, DWT-bounded guard <= 250 ms) for FMP0 >= k, records
   [ARM] in the DIAG ring, restores the saved PRIMASK; the pending RX0 interrupt then runs the
   unchanged fifo_drain(). Returns 1 when armed, 0 on refusal or timeout. Never writes RF0R.
   See work\v36\V41_HOLD_OFF_MECHANISM_SAFETY_REVIEW.md (C1-C16). */
uint8_t ICAN_DiagHoldOff(uint8_t k);
#endif

#endif
