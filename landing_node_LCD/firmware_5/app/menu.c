//
//  menu.c -- see menu.h.
//
//  Deliberately close to the vendor's ShowSetting(): the same keys, the same habits, the same 12 s
//  abandon. The pages differ because the map now lives in the node (pages 6 and 7).
//
#include "menu.h"
#include "lcd.h"
#include "font.h"
#include "store.h"
#include "config.h"
#include "uio.h"
#include "proto.h"
#include "map.h"
#include "layout.h"
#include "uid.h"                    /* V3.0: the NODE ID page shows the factory UID */

#define PAGE_MAX        8           /* V3.0: pages 0..7, page 7 = NODE ID (read-only) */

static uint8_t  s_page;
static uint8_t  s_row;              /* the map row being edited on page 6 */
static uint8_t  s_changed;

/* ------------------------------------------------------------------ text ---- */
/* V2.20: scale 3, not 4.
 *
 * The menu draws with the 8x16 system raster, whose strokes are 1 px. At scale 4 those strokes are 4 px and
 * the text reads BOLD; at 3 the glyphs are 24x48 px with 3 px strokes - still legible at a metre on this
 * glass, but the normal weight the vendor menu has. Every offset below is spaced for a 48 px line, and the
 * 18-character hint is 432 px wide, so it now fits the 480 px portrait panel on ONE line (at scale 4 it was
 * 576 px and its tail was cut). */
#define MENU_SCALE      3
#define MENU_LINE       48              /* one text line: the 16 px cell x MENU_SCALE */

static void txt(uint16_t x, uint16_t y, const char *s, uint8_t fg)
{
    FontMeta *m = FONT_Meta(0);
    if (!m || !m->valid)
        return;
    while (*s)
    {
        /* V5.0: FONT_DrawChar takes colour words now - the menu still names a palette entry, so it maps
           it here; COL_NONE = nothing behind the glyph. */
        FONT_DrawChar(0, x, y, *s, PAL_Color(fg), COL_NONE, MENU_SCALE);
        x = (uint16_t)(x + m->cw * MENU_SCALE);
        s++;
    }
}

static void txt_num(uint16_t x, uint16_t y, uint8_t v, uint8_t fg)
{
    char b[4];
    b[0] = (char)('0' + (v / 10) % 10);
    b[1] = (char)('0' + v % 10);
    b[2] = 0;
    txt(x, y, b, fg);
}

/* ------------------------------------------------------------------ pages --- */
static const char *page_caption(uint8_t p)
{
    switch (p)
    {
    case 0: return "NODE FLOOR";
    case 1: return "INPUT";
    case 2: return "ROTATE";
    case 3: return "BEEP";
    case 4: return "DESIGN";
    case 5: return "CREP MAP";
    case 7: return "NODE ID";
    default: return "INFO";
    }
}

static void page_value(uint8_t p, char *out)
{
    static const char *inp[4]  = { "AUTO ", "CREP1", "CREP2", "CAN  " };
    static const char *beep[4] = { "OFF  ", "T1   ", "T2   ", "T3   " };
    /* V2.19: the orientation is no longer a choice of four - the DESIGN decides the mount (landscape for
       0 and 2, portrait for 1 and 3), so the only thing left to adjust by hand is the 180-degree flip for an
       upside-down install. */
    static const char *rot[2]  = { "0 DEG  ", "180 DEG" };
    static const char *mode[4] = { "CABIN H", "CABIN V", "LAND H ", "LAND V " };
    uint8_t crep = 0, des = 0;
    char    t[9];
    uint8_t i, n = 0;

    out[0] = 0;
    switch (p)
    {
    case 0:
        out[n++] = (char)('0' + (floor_base / 10) % 10);
        out[n++] = (char)('0' + floor_base % 10);
        break;
    case 1:
        for (i = 0; inp[protocol & 3][i]; i++) out[n++] = inp[protocol & 3][i];
        break;
    case 2:
        /* the 180-degree flip only; the design below decides landscape vs portrait */
        for (i = 0; rot[orientation & 1][i]; i++) out[n++] = rot[orientation & 1][i];
        break;
    case 3:
        for (i = 0; beep[beeponfloor & 3][i]; i++) out[n++] = beep[beeponfloor & 3][i];
        break;
    case 4:
        for (i = 0; mode[CFG_Mode() & 3][i]; i++) out[n++] = mode[CFG_Mode() & 3][i];
        break;
    case 5:
        if (STORE_MapGet(s_row, &crep, &des, t, sizeof(t)))
        {
            out[n++] = 'c';
            out[n++] = (char)('0' + (crep / 10) % 10);
            out[n++] = (char)('0' + crep % 10);
            out[n++] = ' ';
            out[n++] = 'd';
            out[n++] = (char)('0' + (des % 3));
            out[n++] = ' ';
            for (i = 0; i < 8 && t[i]; i++) out[n++] = t[i];
        }
        else
        {
            out[n++] = '-';
            out[n++] = '-';
        }
        break;
    default:
        for (i = 0; PROTO_InfoLine()[i] && i < 18; i++) out[n++] = PROTO_InfoLine()[i];
        break;
    }
    out[n] = 0;
}

static void draw(void)
{
    char v[22];

    LCD_FillArea(0, 0, LCD_W, LCD_H, PAL_Color(PAL_BLACK));
    /* 18 characters at 24 px = 432 px, so the hint fits both mounts (854 landscape, 480 portrait) on one
       line; the two-line fallback the scale-4 menu needed is gone with the narrower glyphs. */
    txt(16, 16, "K1 NEXT   K2 CHANGE", PAL_WHITE);

    /* V3.0: the NODE ID page. Three groups of eight hex characters, one per line: 8 x 24 px = 192 px, so the
       widest group still fits the 480 px portrait mount, and an installer reads the UID the same way the
       console prints it (id: uid=AABBCCDDEEFF001122334455). Read-only - K2 does nothing here. */
    if (s_page == 7)
    {
        char hex[25];
        char grp[9];
        uint8_t i, k;

        UID_Hex(hex);
        txt(16, 96, page_caption(7), PAL_AMBER);
        for (i = 0; i < 3; i++)
        {
            for (k = 0; k < 8; k++) grp[k] = hex[i * 8 + k];
            grp[8] = 0;
            txt(16, (uint16_t)(96 + MENU_LINE * (i + 1)), grp, PAL_GREEN);
        }
        txt(16, 300, "LONG K1 = EXIT", PAL_WHITE);
        return;
    }

    page_value(s_page, v);
    txt(16, 96, page_caption(s_page), PAL_AMBER);
    txt(16, 96 + MENU_LINE, v, PAL_GREEN);

    /* V2.20: K1 long is now the way out, so the panel says so instead of the old "row 0..6" footnote. */
    txt(16, 300, "LONG K1 = EXIT", PAL_WHITE);
}

/* ------------------------------------------------------------------ change -- */
static void page_change(int8_t d)
{
    uint8_t crep = 0, des = 0;
    char    t[9];

    switch (s_page)
    {
    case 0:
        floor_base = (uint8_t)((floor_base + (d > 0 ? 1 : 63)) % 64);
        s_changed = 1;
        break;
    case 1:
        protocol = (uint8_t)((protocol + (d > 0 ? 1 : 3)) % 4);
        s_changed = 1;
        break;
    case 2:
        /* V2.19: flip the panel 180 degrees. The geometry comes from the design that is active, so this
           only toggles the flip and the renderer applies base|flip on the next paint. */
        orientation = (uint8_t)((orientation ^ 1) & 1);
        LAYOUT_SetOrientation(CFG_Mode());
        g_scene.dirty = 1;
        s_changed = 1;
        break;
    case 3:
        beeponfloor = (uint8_t)((beeponfloor + (d > 0 ? 1 : 3)) % 4);
        s_changed = 1;
        break;
    case 4:
        CFG_SetMode((uint8_t)((CFG_Mode() + (d > 0 ? 1 : 3)) % 4));
        g_scene.mode  = CFG_Mode();
        g_scene.dirty = 1;
        s_changed = 1;
        break;
    case 5:
        if (STORE_MapGet(s_row, &crep, &des, t, sizeof(t)))
        {
            des = (uint8_t)((des + (d > 0 ? 1 : 2)) % 3);
            STORE_MapSet(s_row, crep, des, t);
            g_scene.dirty = 1;
            s_changed = 1;
        }
        break;
    default:
        break;
    }
}

// -------------------------------------------------------------------- main ---
int MENU_Run(void)
{
    uint32_t last;
    uint8_t  ori0;                      /* the flip on entry: an abandoned edit must put it back */

    s_page    = 0;
    s_row     = 0;
    s_changed = 0;
    ori0      = orientation;
    last      = msTimer;

    draw();

    while (1)
    {
        uint8_t ev;

        UIO_Poll();
        /* V2.6: drain the bus too. This loop never reaches PROTO_Poll, so before this line a menu left
           open (12 s, or as long as someone kept touching a key) meant every CAN frame was queued and
           dropped - and the panel came back showing the scene from before the menu, not the live one. */
        PROTO_PollCan();
        ev = UIO_Events();

        if (ev)
            last = msTimer;

        /* V2.20: the two keys now do what a two-key menu is expected to do.
         *
         * K1 SHORT = next page, and it WRAPS (6 -> 0). It used to break out of the loop at the last page
         * instead of scrolling back, and because the menu screen stayed on the glass the panel looked
         * stuck/frozen - "the LCD shows something strange at the end of the menu, I had to unplug it". On the
         * CREP MAP page the rows are walked first and the page only advances after the last row, so page 6 is
         * still reachable.
         *
         * K1 LONG = LEAVE the menu (symmetric with the long press that opens it). It used to mean "next
         * page", which is what made the end of the list a dead end. */
        if (ev & EV_K1_LONG)
        {
            break;
        }
        else if (ev & EV_K1_SHORT)
        {
            if (s_page == 5 && STORE_MapCount() && (uint8_t)(s_row + 1) < STORE_MapCount())
            {
                s_row = (uint8_t)(s_row + 1);
            }
            else
            {
                s_page = (uint8_t)((s_page + 1) % PAGE_MAX);      /* V2.20: wrap, never fall off the end */
                if (s_page == 5)
                    s_row = 0;                        /* entering the map page always starts at row 0, so
                                                         the next visit does not silently skip the first rows */
            }
            draw();
        }

        if (ev & EV_K2_SHORT)
        {
            page_change(1);
            draw();
        }

        if ((msTimer - last) > MENU_TIMEOUT_MS)
        {
            /* V2.19: ROTATE is applied live (the installer has to see it), so an abandoned edit has to put the
               panel back - the vendor did the same with CONFIG_Load() on abort. Only the flip is ever touched
               here; the design is applied by the renderer. */
            if (orientation != ori0)
            {
                orientation = ori0;
                LAYOUT_SetOrientation(CFG_Mode());
            }
            return 0;                        /* abandon: nothing is saved */
        }

        IWDG->KR = 0xAAAA;
    }

    if (s_changed)
    {
        CFG_Save();
        if (STORE_MapCount())
            STORE_MapSave();                 /* fold the RAM map back into the MAP1 object */
        LAYOUT_LoadAll();
        FONT_Load(0); FONT_Load(1); FONT_Load(2);
        /* V2.19: the geometry follows the design (0/2 landscape, 1/3 portrait) plus the ROTATE flip, so the
           panel is put right here as well - the previous LCD_Orientation(orientation) wrote a raw 0..3 that
           could disagree with the design that is about to be painted ("Cabin V does not load"). */
        LAYOUT_SetOrientation(CFG_Mode());
        g_scene.mode  = CFG_Mode();
        g_scene.dirty = 1;
        return 1;
    }
    return 0;
}

void MENU_Demo(void)
{
    uint8_t  f = 0, arrows = 3;
    uint32_t last = msTimer;
    uint32_t tick = msTimer;

    while (1)
    {
        uint8_t ev;

        UIO_Poll();
        PROTO_PollCan();     /* V2.6: the demo paints its own frames; the bus still must not be ignored */
        ev = UIO_Events();
        if (ev & EV_K1_SHORT)
            return;
        if (ev & EV_K2_SHORT)
        {
            f = (uint8_t)((f + 1) % 64);
            last = msTimer;
            g_scene.code = f;
            g_scene.dirty = 1;
        }
        if ((msTimer - tick) > 5000)
        {
            tick = msTimer;
            arrows = (uint8_t)((arrows + 1) % 4);
            g_scene.arrows = arrows;
            g_scene.dirty = 1;
        }
        if ((msTimer - last) > MENU_DEMO_TIMEOUT)
            return;

        LAYOUT_Render(MAP_Design(), MAP_FloorText(f), MAP_NextText());
        g_scene.dirty = 0;

        IWDG->KR = 0xAAAA;
        {
            uint32_t t = msTimer;
            while ((msTimer - t) < 20) { IWDG->KR = 0xAAAA; }
        }
    }
}

