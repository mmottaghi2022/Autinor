//
//  layout.h -- a design (LYT1) parsed and drawn.
//
//  An element is 16 bytes on the wire and carries exactly what the milestone promised: a type, a
//  size and a position, plus font/alignment/colours. The firmware turns that into pixels; nothing on
//  the screen is a bitmap sent from the PC except the arrows and the background.
//
#ifndef LAYOUT_H
#define LAYOUT_H

#include "app.h"

void    LAYOUT_Load(uint8_t index);
void    LAYOUT_LoadAll(void);
Design *LAYOUT_Get(uint8_t index);

/* fill the panel with the design's background (solid colour or the BGD1 strip stream) */
void    LAYOUT_Background(uint8_t index);
/* draw every element of the design; floorText/nextText feed the FLOOR and NEXT boxes */
void    LAYOUT_Render(uint8_t index, const char *floorText, const char *nextText);
/* forget what is on the glass: the next render repaints everything. Call it when the pack or the settings
   changed, so a re-uploaded picture of the same length is not skipped by the partial repaint. */
void    LAYOUT_Invalidate(void);

/* V2.19: put the panel in the geometry this design was drawn for (0/2 landscape 854x480, 1/3 portrait
   480x854) plus the menu's 180-degree ROTATE, and force a full repaint when the mode really changes.
   The only writer of MADCTL: call it from the menu and from the renderer, never LCD_Orientation(). */
void    LAYOUT_SetOrientation(uint8_t index);

#endif
