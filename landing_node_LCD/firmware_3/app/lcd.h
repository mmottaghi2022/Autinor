//
//  lcd.h -- ILI9806 panel on the shared 8-bit bus.
//
//  The init sequence is the vendor's, register for register: it is the only known-good sequence for
//  this glass (854x480, 18-bit colour, so 3 bytes per pixel on the wire).
//
//  NOTE the include guard: it must NOT be "LCD_H", because that is the name of the exported height
//  variable - the guard would preprocess the variable away and every use of it becomes a syntax error.
//
#ifndef LCD_PANEL_H
#define LCD_PANEL_H

#include "app.h"

extern uint16_t LCD_W;      /* current orientation, in pixels */
extern uint16_t LCD_H;

void     LCD_Init(void);
void     LCD_Orientation(uint8_t mode);      /* 0 portrait, 1 landscape, +2 mirrored */
uint32_t LCD_ReadID(void);

/* Pin-level self test: writes patterns on the 8-bit bus and reads the pads back, reports the level of
   every LCD control pin and reads the panel ID. Prints on the debug carriers (UART + Mini-USB), so it
   answers "does V2.1 actually drive the panel's pins?" with measurements instead of assumptions.
   Triggered at boot and on demand by the character 'L' on the console. */
void     LCD_SelfTest(void);

void     LCD_Window(uint16_t x, uint16_t y, uint16_t w, uint16_t h);
void     LCD_FillArea(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint32_t colour);
void     LCD_Pixel(uint32_t colour);         /* inside a window, order left-right, top-bottom */

/* One pixel as three byte writes, expanded AT THE CALL SITE. The firmware's own bench measures the panel at
   "fill = 84 cycles/pixel" inline (1.17 us/px at 72 MHz), while a transparent-element restore measured
   ~4 us/px through LCD_Pixel() - the CALL, not the bus, was the cost. Use this in per-pixel loops (background
   decode, glyph blitter, box restore); LCD_Pixel() stays for one-off writes. BUS_OUT / LCD_WR_* come from
   board.h via app.h. */
#define LCD_PIXEL_INLINE(c) do { uint32_t _px = (uint32_t)(c);   \
        BUS_OUT((uint8_t)(_px >> 16)); LCD_WR_L; LCD_WR_H;       \
        BUS_OUT((uint8_t)(_px >> 8));  LCD_WR_L; LCD_WR_H;       \
        BUS_OUT((uint8_t)_px);         LCD_WR_L; LCD_WR_H; } while (0)

/* Console-driven panel pattern. 1 = red, 2 = green, 3 = blue, 4 = white, 5 = eight colour bars,
   0 = back to the live scene. Any pattern except 0 sets `lcd_freeze`, which the main loop honours by
   not repainting, so the pattern stays on the glass until 'N' is sent. This turns "the screen is
   black" into "which of these is on the glass", with no instrument and no re-flash. */
void     LCD_TestPattern(uint8_t id);
extern uint8_t lcd_freeze;      /* set by LCD_TestPattern(1..5), cleared by LCD_TestPattern(0) */

/* Colour pipeline check, on demand ('C' on the console). Answers "is RGB decoded correctly?" with
   measurements instead of a photo:
     1. reads back COLMOD (0x0C) and MADCTL (0x0B) - COLMOD must be 0x77 (18-bit, 3 B/px) and MADCTL
        bit 3 must be set (BGR), which is the order LCD_Pixel() puts on the bus and the order the designer
        writes (B, G, R);
     2. paints six bars, each one in two halves: left through LCD_Pixel() (the path every element and the
        16-colour background use), right through LCD_FillArea() (the padded-strobe path). Equal colours on
        the glass mean the strobe is not the problem; a visible seam means it is;
     3. freezes the paint loop so the bars stay until 'N'. */
void     LCD_ColourTest(void);

/* Re-run the panel init with a padded WR strobe (on=1) or the vendor's tight one (on=0) and paint white.
   The workaround for a panel that does not latch writes whose pulse is only ~40 ns. Console 'S'. */
void     LCD_SlowMode(uint8_t on);
extern uint8_t lcd_slow;

/* Read the panel's own GRAM back over the debug UART: "GRAB <w> <h> 3\r\n", then w*h*3 raw bytes (R,G,B),
   then "\r\nENDGRAB\r\n". `step` downsamples (4 -> 213x120, 8 -> 106x60). Console 'G' / 'H'. */
void     LCD_Grab(uint8_t step);

#endif /* LCD_PANEL_H */
