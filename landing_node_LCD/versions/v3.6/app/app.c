//
//  app.c -- the small shared bits: the palette, the type test, and the two globals every module
//  looks at (the millisecond tick and the current scene).
//
#include "app.h"

volatile uint32_t msTimer = 0;
volatile uint8_t  g_grab  = 0;      /* a console 'G'/'H' requests a frame grab; main.c paints, then reads */
Scene g_scene;

uint32_t PAL_Color(uint8_t index)
{
    switch (index)
    {
    case PAL_WHITE: return COLOR_WHITE;
    case PAL_AMBER: return COLOR_AMBER;
    case PAL_GREEN: return COLOR_GREEN;
    case PAL_RED:   return COLOR_RED;
    case PAL_BLUE:  return COLOR_BLUE;
    case PAL_BLACK: return COLOR_BLACK;
    default:        return COLOR_BLACK;
    }
}

uint8_t APP_IsText(uint8_t type)
{
    return (uint8_t)((type == ET_TEXT) || (type == ET_NAME) ||
                     (type == ET_FLOOR) || (type == ET_NEXT));
}
