//
//  font.h -- glyph lookup and blitting from a FNT1 object that stays in NAND.
//
//  A 40x64 floor font is 11 KB: too big for 20 KB of RAM next to a strip buffer, so only the header
//  and the code table are cached and each glyph is read from NAND when it is drawn.
//
#ifndef FONT_H
#define FONT_H

#include "app.h"

void        FONT_Load(uint8_t slot);
/* every slot in one call - main.c at boot and proto.c after APPLY_SETTINGS */
void        FONT_LoadAll(void);
FontMeta   *FONT_Meta(uint8_t slot);
/* load the code table of `slot` into the single shared table (font.c). Cheap and idempotent: call it
   once before drawing a text so the one NAND read per slot does not happen in the middle of the glyph
   loop. Returns 0 when the slot's table is in place. */
int         FONT_Prepare(uint8_t slot);
/* draw one character with its top-left at (x, y); `scale` 1..8.
   V5.0: `fg` and `bg` are 24-bit COLOUR WORDS (0x00BBGGRR - the byte order the panel takes, see board.h
   COLOR_*), not palette indices: element colours are full colour now (LYT3). COL_NONE as `bg` means
   "nothing behind the glyph" - the transparent path (the old `bg == PAL_NONE`). */
uint8_t     FONT_DrawChar(uint8_t slot, uint16_t x, uint16_t y, char c,
                          uint32_t fg, uint32_t bg, uint8_t scale);
/* does the slot carry a glyph for that character? (layout.c uses it to avoid painting the element's
   background box for a text it cannot draw at all - that showed up as a solid rectangle on the glass) */
uint8_t     FONT_HasGlyph(uint8_t slot, char c);
/* width in pixels of a string in that slot, at that scale.
   V5.0: it is the SUM OF THE GLYPH ADVANCES - `cw` per character for an FNT1/FNT2 (unchanged), the
   advance table for an FNT3. */
uint16_t    FONT_TextWidth(uint8_t slot, const char *s, uint8_t scale);
/* V5.0: the pen advance of ONE glyph at scale 1 - FNT3's table entry, or `cw` for FNT1/FNT2. */
uint16_t    FONT_Advance(uint8_t slot, char c);

#endif
