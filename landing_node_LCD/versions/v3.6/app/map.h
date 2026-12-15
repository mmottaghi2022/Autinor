//
//  map.h -- the input side: a CREP code becomes text, and the active mode picks the design.
//
//  This is the direct descendant of the vendor's FLOOR_n=<png> table: the code the controller sends
//  selects what is shown. The difference is that the *design* is chosen by the mode (the two buttons)
//  and the *text* by the map, so four designs share one map.
//
#ifndef MAP_H
#define MAP_H

#include "app.h"

/* text for the FLOOR box, from the map; returns "" when the code has no row */
const char *MAP_FloorText(uint8_t code);
/* the design index that should be rendered right now: the active mode */
uint8_t     MAP_Design(void);
/* the NEXT box: "3 5 7" built from the 0x2A2 bitmask, or "" when nothing is assigned */
const char *MAP_NextText(void);
/* the info line for menu page 7 */
const char *MAP_InfoLine(void);

#endif
