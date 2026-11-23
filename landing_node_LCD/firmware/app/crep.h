//
//  crep.h -- the legacy two-wire CREP input, decoded by TIM2 input capture on PA0.
//
//  Kept because it is a floor source people still have installed: an existing controller that speaks
//  CREP must keep working after the firmware swap. The decode is the vendor's (crep.c), unchanged.
//
#ifndef CREP_H
#define CREP_H

#include "app.h"

void    CREP_Init(void);
void    CREP_Poll(void);        /* 0 while nothing new arrived, else the decoded code + 1 */
uint8_t CREP_NewCode(void);     /* consumes the flag                                   */

#endif
