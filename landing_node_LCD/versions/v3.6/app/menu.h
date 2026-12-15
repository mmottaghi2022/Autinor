//
//  menu.h -- the two-key on-panel menu (docs\lcd-node-menu.md).
//
//  K1 = next page, K2 = change the value, 12 s of silence abandons the edit, and a long K1 press is
//  what opens it (short presses cycle the four designs, see docs\lcd-node-v2-milestone.md §4).
//
#ifndef MENU_H
#define MENU_H

#include "app.h"

#define MENU_TIMEOUT_MS     12000
#define MENU_DEMO_TIMEOUT   60000

/* returns 1 when something changed and was saved */
int  MENU_Run(void);
void MENU_Demo(void);

#endif
