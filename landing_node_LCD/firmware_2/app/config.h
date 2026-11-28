//
//  config.h -- the handful of settings that must survive a power cut, in the last flash page.
//
//  Same trick as the vendor's config.c: the page is a log of one-word packets, each stamped with a
//  valid marker; loading takes the last valid one, saving appends. That gives wear levelling for free
//  and never loses the previous value to a power cut.
//
#ifndef CONFIG_H
#define CONFIG_H

#include "app.h"

extern uint8_t orientation;      /* V2.19: 0 = the design's own way up, 1 = rotated 180 degrees (a real
                                  * rotation: lcd.c writes MADCTL ^ 0xC0 for it, not a single mirror - see
                                  * LCD_Orientation()). The landscape/portrait base is NOT a setting any
                                  * more - it follows the design index (0 and 2 landscape, 1 and 3
                                  * portrait), see CFG_OrientForDesign(). */
extern uint8_t protocol;         /* 0 AUTO, 1 CREP1, 2 CREP2, 3 CAN               */
extern uint8_t beeponfloor;      /* 0..3                                          */
extern uint8_t floor_base;       /* node address 0..63                            */
extern uint8_t active_mode;      /* 0..3, the design shown right now              */
extern uint8_t input_mode;       /* 0 digital call lines, 1 analogue ladder       */

#define CFG_Mode()          active_mode
#define CFG_SetMode(m)      do { active_mode = (uint8_t)((m) & 3); } while (0)

/* V2.19: resolve the panel mode for a design. lcd.c's numbering: 0 portrait (480x854), 1 landscape
   (854x480), +2 = the same frame upside down. The design decides the base - the four designs are the
   H/V pairs the designer builds, 0 and 2 landscape, 1 and 3 portrait - and the menu's ROTATE decides
   the 180-degree flip, so an installer never has to set the orientation separately from the design. */
uint8_t CFG_OrientForDesign(uint8_t design);

void CFG_Load(void);
int  CFG_Save(void);

/* The last CREP scene, in a second record type inside the same flash page (its own `valid` byte, so the
   settings record keeps its exact format). Needed because the controller sends 0x010 only when the landing
   state CHANGES: without this, a restart leaves the node on its default screen until the next change. */
void    CFG_SetScene(uint8_t code, uint8_t arrows, uint8_t oos);
uint8_t CFG_GetScene(uint8_t *code, uint8_t *arrows, uint8_t *oos);   /* 1 when a saved scene exists */

/* V3.1: the OTA transaction generation, in a THIRD record type in the same page (again its own `valid`
   byte, so neither of the two formats above changes). It is persisted because the generation is what
   makes a replayed TARGET frame harmless: kept in RAM only, a reboot reset the window and any old
   generation looked newer again. 0 = never targeted. See gen.h and docs/stage3-discovery-and-generation.md.
     CFG_GenGet()  the highest generation accepted so far, 0 if none
     CFG_SetGen()  append it; returns 0 on success. Blocks for a flash program (tens of ms) - never call
                   it from the frame path, main.c calls it from the loop. */
uint16_t CFG_GenGet(void);
int      CFG_SetGen(uint16_t gen);

#endif
