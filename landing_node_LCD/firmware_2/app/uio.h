//
//  uio.h -- keys, the landing call buttons, the two lamps, the buzzer and the heartbeat LED.
//
//  Active-low buttons, 60 ms debounce, and the K1 short/long distinction the V2.0 mode selection
//  needs: short = next design, long = open the menu.
//
#ifndef UIO_H
#define UIO_H

#include "app.h"

#define EV_K1_SHORT     0x01
#define EV_K2_SHORT     0x02
#define EV_K1_LONG      0x04
#define EV_K2_LONG      0x08

#define KEY_LONG_MS     1500           /* K1 held this long = "long" (ms, not polls - V2.23)      */
#define KEY_DEBOUNCE_MS 25             /* a level has to hold this long before it is believed      */
#define CALL_DEBOUNCE_MS 60            /* the landing call buttons, same rule                     */

void    UIO_Init(void);
void    UIO_Poll(void);                  /* call every few ms from the main loop */
uint8_t UIO_Events(void);                /* consumes the pending events          */

uint8_t UIO_CallMask(void);              /* bit0 up, bit1 down                   */
void    UIO_Led(uint8_t which, uint8_t on);
void    UIO_LedRun(uint8_t on);          /* DS2 (blue, PA15) held steady         */
void    UIO_Heartbeat(void);
void    UIO_Beep(uint16_t ms);

#endif
