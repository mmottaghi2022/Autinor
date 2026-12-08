//
//  map.c -- see map.h.
//
#include "map.h"
#include "store.h"
#include "config.h"
#include "layout.h"
#include "font.h"

static char s_floor[12];
static char s_next[48];
static char s_info[64];

const char *MAP_FloorText(uint8_t code)
{
    const char *t = 0;
    uint8_t     design = 0;

    s_floor[0] = 0;

    /* 50 / 52 are the out-of-service codes (proto.c paints ET_OOS / ET_OOSF and leaves this box alone), so
       a stray call must never print a number under the message. */
    if (code == 50 || code == 52)
        return s_floor;

    if (!STORE_MapFind(code, &design, &t) || !t)
    {
        /* No MAP row for this CREP. The first row's label used to be shown here so the big box was never
           empty, but that turns an unknown code into somebody else's floor - a controller sending 50 showed
           "1" under an out-of-service message, and 5 showed "1" too. Print the CODE: it is the one answer
           that cannot be wrong, and it is exactly what the designer has to see to add the missing row. */
        uint8_t i = 0;

        if (code >= 10)
            s_floor[i++] = (char)('0' + (code / 10) % 10);
        s_floor[i++] = (char)('0' + (code % 10));
        s_floor[i]   = 0;
        return s_floor;
    }

    /* keep the pointer's lifetime obvious: copy into our own buffer */
    {
        uint8_t i = 0;
        while (t[i] && i < (uint8_t)(sizeof(s_floor) - 1))
        {
            s_floor[i] = t[i];
            i++;
        }
        s_floor[i] = 0;
    }
    return s_floor;
}

/* Which design (layout) the current CREP paints: the one the menu chose.
 *
 * V2.35: this function used to be clever and the cleverness was the bug. Two of its rules are gone:
 *
 *  1. "While out of service, paint a design that CARRIES the OOS box." Their live frame is code 50, so this
 *     ran on every single repaint, and it scanned the mount's designs from the even one: Cabin H (0) has an
 *     OOS box, Landing H (2) does not, so it returned 0 and the node painted the CABIN design - layout,
 *     glyphs and background - while the menu said LAND H. The OOS message is an element *inside* a design
 *     (layout.c draws an ET_OOS box only while g_scene.oos == 1); if the chosen design has no such box there
 *     is simply no message, and that is a designer decision, not a reason to swap the whole screen.
 *  2. "The map row decides cabin vs landing." This pack's rows say "design 0" for every code, so the row
 *     re-derived the cabin pair no matter what the menu said, and LAND H / LAND V could never be painted.
 *
 * The menu is the installation decision - CABIN H / CABIN V / LAND H / LAND V is exactly the four designs -
 * so its design is painted. The row survives only as a fallback for a node whose chosen design was never
 * uploaded (a pack problem), and its same-mount partner after that. */
uint8_t MAP_Design(void)
{
    uint8_t mode = (uint8_t)(CFG_Mode() & 3);
    uint8_t pair = (uint8_t)(mode ^ 2);        /* 0<->2 landscape pair, 1<->3 portrait pair */

    if (STORE_ObjLen(STORE_LAYOUT, mode) != 0)
        return mode;
    if (STORE_ObjLen(STORE_LAYOUT, pair) != 0)
        return pair;

    {
        uint8_t     design = 0;
        const char *t = 0;

        if (STORE_MapFind(g_scene.code, &design, &t) &&
            STORE_ObjLen(STORE_LAYOUT, (uint8_t)(design & 3)) != 0)
            return (uint8_t)(design & 3);
    }
    return 0;
}

const char *MAP_NextText(void)
{
    uint8_t f, b;
    uint8_t n = 0;

    s_next[0] = 0;
    if (!g_scene.stopsValid)
        return s_next;

    for (f = 0; f < 64 && n < (uint8_t)(sizeof(s_next) - 4); f++)
    {
        b = (uint8_t)((g_scene.stops[f >> 3] >> (f & 7)) & 1);
        if (!b)
            continue;
        if (n)
            s_next[n++] = ' ';
        if (f >= 10)
            s_next[n++] = (char)('0' + (f / 10));
        s_next[n++] = (char)('0' + (f % 10));
    }
    s_next[n] = 0;
    return s_next;
}

const char *MAP_InfoLine(void)
{
    uint8_t n = 0;
    uint8_t v;

    /* written by hand on purpose: a real printf is 4-6 KB of a 64 KB flash we do not have */
    s_info[n++] = 'v';
    s_info[n++] = (char)('0' + (APP_VERSION_MAJOR % 10));
    s_info[n++] = '.';
    s_info[n++] = (char)('0' + (APP_VERSION_MINOR % 10));
    s_info[n++] = ' ';

    if (STORE_IsReady())
    {
        s_info[n++] = 'o'; s_info[n++] = 'k';
    }
    else
    {
        s_info[n++] = 'N'; s_info[n++] = 'O';
    }

    s_info[n++] = ' ';
    s_info[n++] = 'r';
    v = STORE_MapCount();
    if (v >= 10) s_info[n++] = (char)('0' + (v / 10));
    s_info[n++] = (char)('0' + (v % 10));

    s_info[n++] = ' ';
    s_info[n++] = 'm';
    s_info[n++] = (char)('0' + (CFG_Mode() % 10));
    s_info[n]   = 0;
    return s_info;
}
