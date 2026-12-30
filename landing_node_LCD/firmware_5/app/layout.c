//
//  layout.c -- see layout.h.
//
//  LYT1 on the wire (Lcd_node_gui index.html layoutObject):
//      "LYT1" u8 index u8 bg u8 count
//      count x 16-byte element    type x y w h font align valign fg bg size arrow
//      then, for every text/name element in order, a NUL-terminated string
//
#include "layout.h"
#include "disk.h"
#include "uart.h"
#include "store.h"
#include "font.h"
#include "lcd.h"
#include "config.h"          /* V2.19: CFG_OrientForDesign() - the design decides landscape vs portrait */
#include <string.h>

/* V2.15: ONE design in RAM, not four.
 *
 * `static Design s_design[DESIGN_MAX]` cost 2 440 B of a 20 KB part (12 %) and only ever one of the four is
 * on the glass - MAP_Design() names it. The active design is now read from NAND on demand (its LYT object is
 * at most DESIGN_BUF = 384 B, i.e. one page read, ~1.4 ms) when the menu key or an out-of-service code
 * switches design, and the 1 830 B that were wasted are free RAM. */
static Design  s_design;
static int16_t s_designIdx = -1;          /* which design is loaded, -1 = none */

/* ------------------------------------------------------------------ RLE ---- */
#define RLE_NONE    0
#define RLE_SOLID   0
#define RLE_LINES   1
/* format 2: a 16-entry u32 palette, then packed rows - two pixels per byte, high nibble first. Added
   because a photograph in format 1 (u16 run + u32 colour per run) needs one run per pixel: 854x480 came
   to 2 209 762 B in the GUI, while 4 bpp costs a fixed 205 440 B and is much closer to the picture. */
#define RLE_4BPP    2
/* format 3: raw 24-bit, three bytes per pixel in the node's own order (B, G, R) - exactly what the vendor
   firmware stores in its BMP pictures and exactly what NAND_StreamToLCD can push with no CPU unpacking:
   no palette, no quantisation, so the glass shows what the designer rendered. Costs 854*480*3 = 1 229 760 B
   per picture, which is why it is uploaded once and then read straight out of NAND. */
#define RLE_RAW24   3

/* chunked reader: never holds a whole background in RAM. 512 B and not 1 KB: the refill count for a
   4 bpp frame goes from 201 to 321 (one extra NAND page read per 512 B), while the 512 B saved is what
   lets font.c hold a 96x128 glyph. Format 3 does not use this reader at all - it streams through
   NAND_StreamToLCD. */
typedef struct {
    uint8_t  kind, idx;
    uint32_t off, end;
    uint8_t  buf[512];
    uint16_t pos, len;
} ObjReader;

/* file scope on purpose: the reader's 1 KB buffer must not sit on the 1-2 KB stack */
static ObjReader s_rd;

static int rd_init(ObjReader *r, uint8_t kind, uint8_t idx, uint32_t off, uint32_t len)
{
    r->kind = kind; r->idx = idx;
    r->off  = off;  r->end = off + len;
    r->pos  = 0;    r->len = 0;
    return (len != 0) ? 0 : -1;
}

static int rd_byte(ObjReader *r, uint8_t *b)
{
    if (r->pos >= r->len)
    {
        uint32_t left = r->end - r->off;
        uint16_t want = (uint16_t)((left > sizeof(r->buf)) ? sizeof(r->buf) : left);
        if (!want)
            return -1;
        if (STORE_ObjRead(r->kind, r->idx, r->off, r->buf, want) != 0)
            return -1;
        r->off += want;
        r->pos  = 0;
        r->len  = want;
    }
    *b = r->buf[r->pos++];
    return 0;
}

static int rd_u32(ObjReader *r, uint32_t *v)
{
    uint8_t a, b, c, d;
    if (rd_byte(r, &a) || rd_byte(r, &b) || rd_byte(r, &c) || rd_byte(r, &d))
        return -1;
    *v = (uint32_t)a | ((uint32_t)b << 8) | ((uint32_t)c << 16) | ((uint32_t)d << 24);
    return 0;
}

static int rd_u16(ObjReader *r, uint16_t *v)
{
    uint8_t a, b;
    if (rd_byte(r, &a) || rd_byte(r, &b))
        return -1;
    *v = (uint16_t)(a | (b << 8));
    return 0;
}

// --------------------------------------------------------------- parsing ---
static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void design_read(uint8_t index, Design *d)
{
    uint32_t len;
    uint16_t off;
    uint8_t  i, nText, ver2, ver3;

    if (index >= DESIGN_MAX)
        return;
    memset(d, 0, sizeof(Design));

    len = STORE_ObjLen(STORE_LAYOUT, index);
    if (!len || len > DESIGN_BUF)
        return;
    if (STORE_ObjRead(STORE_LAYOUT, index, 0, d->pool, (uint16_t)len) != 0)
        return;
    /* "LYT2" is the same header with 18-byte element records: p[16] = spacing (signed px), p[17] = size high
       byte. An LYT1 pack keeps working unchanged - stride 16, spacing 0, 8-bit height.
       V5.0: "LYT3" is LYT2 with 24-byte records - six more bytes carry the FULL COLOUR of the element,
       fg R,G,B at p[18..20] and bg R,G,B at p[21..23]. The panel is written three bytes a pixel (lcd.h), so
       a colour was always 24-bit on the bus; LYT1/LYT2 could only name one of the six palette entries that
       app.c PAL_Color() maps. A V4.6 node does not know LYT3: the magic does not match and design_read()
       returns with d->valid = 0 - the design draws NOTHING, so a LYT3 pack is for a V5 node only. */
    ver3 = (uint8_t)(memcmp(d->pool, "LYT3", 4) == 0);
    ver2 = (uint8_t)(ver3 || memcmp(d->pool, "LYT2", 4) == 0);
    if (!ver2 && memcmp(d->pool, "LYT1", 4) != 0)
        return;
    /* Where the element array starts. The format is documented as
          "LYT1" u8 index u8 bg u8 count      -> count at [6], elements at 7      (shape A)
       but a designer pack in the field carried two extra header bytes (a w/h pair) before the count:
          "LYT1" u8 index u8 bg u16 w u16 h u8 count -> count at [10]
       or a variant with only the u16 pair before it -> count at [8], elements at 9   (shape B)
       V2.1 hard-coded shape B (`d->pool[8]`, `off = 9`), so on a shape-A pack it read a byte of the first
       element's x as the count: 0 elements, no text, black screen, with `content: ok` and valid fonts.
       Both shapes are now accepted, chosen by whichever puts the element array inside the object. */
    d->index = d->pool[4];
    d->bg    = d->pool[5];

    {
        uint8_t cA  = (len >= 7) ? d->pool[6] : 0;
        uint8_t cB  = (len >= 9) ? d->pool[8] : 0;
        uint8_t st  = (uint8_t)(ver3 ? 24 : (ver2 ? 18 : 16));
        uint8_t okA = (cA && cA <= ELEMENT_MAX && (uint32_t)7U + (uint32_t)cA * st <= len) ? 1 : 0;
        uint8_t okB = (cB && cB <= ELEMENT_MAX && (uint32_t)9U + (uint32_t)cB * st <= len) ? 1 : 0;

        if (okA)      { d->count = cA; off = 7; }
        else if (okB) { d->count = cB; off = 9; }
        else          { d->count = 0;  off = 7; }

        UART_Debug(ver3 ? "lyt3: " : (ver2 ? "lyt2: " : "lyt1: "));
        UART_DebugNum(index);
        UART_Debug(" len=");
        UART_DebugNum((uint16_t)(len > 9999 ? 9999 : len));
        UART_Debug(" hdr=");
        for (i = 0; i < 12 && i < len; i++)
        {
            UART_DebugHex(d->pool[i]);
            UART_Debug(" ");
        }
        UART_Debug(okA ? "-> count=" : (okB ? "-> count=" : "-> count="));
        UART_DebugNum(d->count);
        UART_Debug(okA ? " (shape A, off 7)\r\n" : (okB ? " (shape B, off 9)\r\n" : " (no shape matched)\r\n"));
    }

    nText = 0;
    for (i = 0; i < d->count; i++)
    {
        const uint8_t *p = &d->pool[off];
        Element *e = &d->el[i];

        e->type   = p[0];
        e->x      = le16(&p[1]);
        e->y      = le16(&p[3]);
        e->w      = le16(&p[5]);
        e->h      = le16(&p[7]);
        e->font   = p[9];
        e->align  = p[10];
        e->valign = p[11];
        e->fg     = p[12];
        e->bg     = p[13];
        e->size   = p[14];
        e->arrow  = p[15];
        e->spacing = 0;
        if (ver2)
        {
            e->spacing = (int8_t)p[16];                 /* signed: negative tightens the run */
            e->size    = (uint16_t)(e->size | ((uint16_t)p[17] << 8));
        }
        /* V5.0: the colour. LYT3 carries R,G,B of fg (p[18..20]) and of bg (p[21..23]); the word is
           0x00BBGGRR because that is the byte order the panel takes (lcd.h). A LYT1/LYT2 record keeps the
           six-entry palette, so the whole drawing code reads ONE field either way. `bg == PAL_NONE` still
           means "nothing painted behind" in every version - bgC is COL_NONE then. */
        if (ver3)
        {
            e->fgC = (uint32_t)p[18] | ((uint32_t)p[19] << 8) | ((uint32_t)p[20] << 16);
            e->bgC = (e->bg == PAL_NONE) ? COL_NONE
                                         : ((uint32_t)p[21] | ((uint32_t)p[22] << 8) | ((uint32_t)p[23] << 16));
        }
        else
        {
            e->fgC = PAL_Color(e->fg);
            e->bgC = (e->bg == PAL_NONE) ? COL_NONE : PAL_Color(e->bg);
        }

        d->strOff[i] = 0;
        off = (uint16_t)(off + (ver3 ? 24 : (ver2 ? 18 : 16)));
        if (e->type == ET_TEXT || e->type == ET_NAME || e->type == ET_OOS || e->type == ET_OOSF)
            nText++;
    }

    /* the string pool follows the element array, in element order */
    for (i = 0; i < d->count; i++)
    {
        if (d->el[i].type == ET_TEXT || d->el[i].type == ET_NAME ||
            d->el[i].type == ET_OOS  || d->el[i].type == ET_OOSF)
        {
            d->strOff[i] = off;
            while (off < len && d->pool[off])
                off++;
            if (off < len)
                off++;                      /* skip the NUL */
        }
    }
    d->valid = 1;
}

void LAYOUT_Load(uint8_t index)
{
    if (index >= DESIGN_MAX)
        return;
    if (index == (uint8_t)s_designIdx)
        s_designIdx = -1;                 /* the cached copy is stale: re-read it on the next Get */
}

void LAYOUT_LoadAll(void)
{
    /* V2.15: nothing is read here any more. Whatever asks first (the boot paint, the menu, an OOS code)
       loads the one design it needs, so a pack that carries four designs costs no RAM and no boot time. */
    s_designIdx = -1;
}

Design *LAYOUT_Get(uint8_t index)
{
    if (index >= DESIGN_MAX)
        return 0;
    if (index != (uint8_t)s_designIdx)
    {
        design_read(index, &s_design);    /* one page read, ~1.4 ms, only when the design really changes */
        s_designIdx = (int16_t)index;
    }
    return &s_design;
}

// -------------------------------------------------------------- drawing ----
static uint8_t scale_for(const Element *e, FontMeta *m)
{
    uint8_t s = 1;
    if (!m || !m->valid)
        return 1;
    if (e->size > m->ch)
    {
        /* ROUND, not floor. `size` is scaled by the design-extent fit (fit_element), so a 255 px element
           arrives as 247 px when the design is 3 % taller than the panel, and 247/127 floors to 1 - the
           whole point of the per-element raster (drawing at the height that was asked for) would be lost
           to a rounding step. The designer sets the cell so that size/cellH is already whole. */
        s = (uint8_t)(((uint32_t)e->size + (m->ch / 2)) / m->ch);
        if (s > 8) s = 8;
    }
    return s;
}

/* The rectangle the last painted element really covered. draw_text() widens it, because a text run is
   aligned inside its box, moved to stay on the panel and may overflow the box by design - erasing by the box
   alone would leave the tail of an old number on the glass. */
static uint16_t s_lastPaint[4];

/* V2.17: the rectangles this render put the PICTURE back under. Restoring the picture under a changed
   element also wipes any other element that overlaps it - and with w = h = 0 a 400 px floor number covers
   half the panel, so the caption above it and the text below it vanished on every floor change. The repair
   pass at the end of LAYOUT_Render repaints exactly the elements that intersect one of these. */
static uint16_t s_rest[ELEMENT_MAX][4];
static uint8_t  s_nRest;

static uint8_t rect_hit(uint16_t x, uint16_t y, uint16_t w, uint16_t h, const uint16_t *r)
{
    return (uint8_t)(x < (uint16_t)(r[0] + r[2]) && r[0] < (uint16_t)(x + w) &&
                     y < (uint16_t)(r[1] + r[3]) && r[1] < (uint16_t)(y + h));
}

/* Run width with the element's letter spacing folded in: FONT_TextWidth() knows the font's cell, not the
   element. The designer's canvas uses the same rule, so preview and glass agree. */
static uint16_t text_w(const Element *e, const char *s, uint8_t scale)
{
    uint16_t n = 0;
    int32_t  w;

    if (!s || !*s || !scale)
        return 0;
    while (s[n])
        n++;
    w = (int32_t)FONT_TextWidth(e->font, s, scale) +
        (int32_t)(n - 1) * (int32_t)e->spacing * (int32_t)scale;
    return (w > 0) ? (uint16_t)w : 0;
}

/* V2.7: can `slot` draw every character of `s`? The field pack broke this: the floor element of design 0
   asked for slot 2, whose whole code table was 20 2D 41 43 47 49 4B 4E 4F 69 (" - ACGIKNOi") - not one
   digit - so a landing panel drew no floor number at all, for every code. */
static uint8_t text_covered(uint8_t slot, const char *s)
{
    FontMeta  *mm = FONT_Meta(slot);
    const char *p;

    if (!mm || !mm->valid || FONT_Prepare(slot) != 0)
        return 0;
    for (p = s; *p; p++)
        if (!FONT_HasGlyph(slot, *p))
            return 0;
    return 1;
}

static void draw_text(const Element *eIn, const char *s, uint8_t fillBox)
{
    Element        ecopy = *eIn;          /* e->font may be replaced below */
    const Element *e = &ecopy;
    FontMeta *m = FONT_Meta(e->font);
    uint16_t  tw, th, x, y;
    uint8_t   scale;

    if (!m || !m->valid || !s || !*s)
        return;

    /* V2.7: a pack can assign a font slot that cannot draw the string the node has to put in that
       element, and until now the element was then left completely alone - no background box, no text -
       which on a landing panel means the floor number silently disappears. Slot 0 is the built-in 8x16
       printable-ASCII set that every pack ships, and it is scaled by the same size rule as any other
       slot, so a wrong pack font now costs resolution instead of the number. The line on the console
       names the slot, so the pack can be fixed instead of lived with. */
    if (FONT_Prepare(e->font) != 0 || !text_covered(e->font, s))
    {
        if (!text_covered(0, s))
            return;                        /* not even ASCII: nothing honest to draw */
        UART_Debug("  text: slot ");
        UART_DebugNum(eIn->font);
        UART_Debug(" lacks this string, using slot 0 (fix the pack's fonts)\r\n");
        ecopy.font = 0;                    /* the const view `e` reads the copy, so it follows */
        m = FONT_Meta(0);
        if (!m || !m->valid)
            return;
    }
    scale = scale_for(e, m);
    tw = text_w(e, s, scale);
    th = (uint16_t)(m->ch * scale);

    /* Only the PANEL is a hard limit, and even then the run is moved before it is shrunk: past LCD_W the
       controller wraps the remainder onto the next line (that is why the tail of a number once appeared at
       the top-left corner). The element's own box is an anchor, not a clamp - shrinking until the string
       fits e->w/e->h silently dropped a 3-digit floor from scale 2 to scale 1 because 570 px is wider than
       its 420 px box, which is the "the font is scaled to fit the box" defect. The designer rasterises each
       font at height/scale, so the node draws at scale 1 or 2 and the glass matches the canvas. */
    while (scale > 1 && tw > LCD_W)
    {
        scale--;
        tw = text_w(e, s, scale);
        th = (uint16_t)(m->ch * scale);
    }

    /* V2.10: centre on the BOX, not on the part of the run that happens to fit in it.
     *
     * These two blocks used to clamp the offset at 0 (`e->w > tw ? (e->w - tw)/2 : 0`), so as soon as the
     * text was wider - or taller - than its box, "centre" silently became "left"/"top". A 360 px floor box
     * with a 400 px two-character number therefore drew from the box's left edge on the glass while the
     * designer centred it, and "middle" looked like it did nothing. The run now overflows the box
     * symmetrically, which is what centre means, and the panel clamp below still keeps it on the glass.
     */
    {
        int32_t xx = (int32_t)e->x;
        int32_t yy = (int32_t)e->y;

        if (e->w)
        {
            if (e->align == 1)      xx += ((int32_t)e->w - (int32_t)tw) / 2;
            else if (e->align == 2) xx += (int32_t)e->w - (int32_t)tw;
        }
        else if (e->align == 1)
        {
            /* V2.22: a text element WITHOUT a box (w = h = 0, the normal case since V2.13) can still be
               centre-anchored - `align = 1` then means "x IS the middle of the ink", not its left edge.
               That is what a floor number needs: the map label is "1" on one landing and "12" or "GF" on
               another, and with a left anchor the wider run grew to the right, so the digits were never
               centred on the same point. The designer writes align = 1 for the floor element and centres its
               own preview the same way, so the canvas and the glass agree for every label length.
               Packs built before this keep align = 0 for text and are drawn from the left edge exactly as
               before, so nothing moves under an old pack. */
            xx -= (int32_t)(tw / 2);
        }
        if (e->h)
        {
            if (e->valign == 1)      yy += ((int32_t)e->h - (int32_t)th) / 2;
            else if (e->valign == 2) yy += (int32_t)e->h - (int32_t)th;
        }
        x = (uint16_t)((xx < 0) ? 0 : xx);
        y = (uint16_t)((yy < 0) ? 0 : yy);
    }

    /* Keep the run on the panel by moving it, never by shrinking it (see above). A number that is wider
       than its own box simply overflows the box - it stays the height the design asked for. */
    if ((uint32_t)x + tw > LCD_W)
        x = (uint16_t)((tw <= LCD_W) ? (LCD_W - tw) : 0);
    if ((uint32_t)y + th > LCD_H)
        y = (uint16_t)((th <= LCD_H) ? (LCD_H - th) : 0);

    /* Tell the partial repaint what this run really covers, so the next change erases exactly that. */
    if (x < s_lastPaint[0]) s_lastPaint[0] = x;
    if (y < s_lastPaint[1]) s_lastPaint[1] = y;
    if ((uint32_t)x + tw > s_lastPaint[2]) s_lastPaint[2] = (uint16_t)(x + tw);
    if ((uint32_t)y + th > s_lastPaint[3]) s_lastPaint[3] = (uint16_t)(y + th);

    /* If the font carries none of these characters, draw NOTHING - not even the background box. A text
       element whose font is missing (or whose slot was renumbered) otherwise showed up as a solid
       rectangle in its `bg` colour with no text in it, which reads as a graphics fault rather than a
       font one ("a blue rectangle appeared at the bottom right"). */
    {
        const char *p = s;
        uint8_t any = 0;

        while (*p)
        {
            if (FONT_HasGlyph(e->font, *p))
            {
                any = 1;
                break;
            }
            p++;
        }
        if (!any)
        {
            UART_Debug("  text: slot ");
            UART_DebugNum(e->font);
            UART_Debug(" has none of these glyphs - box left alone\r\n");
            return;
        }
    }

    if (e->bg != PAL_NONE)
    {
        if (fillBox && e->w && e->h)
            LCD_FillArea(e->x, e->y, e->w, e->h, e->bgC);          /* V5.0: e->bgC, full colour */
        else
            /* partial repaint: only the cells this run covers need the fill colour - the rest of the band
               still has it from the previous paint. This is the difference between clearing 740x40 px for a
               two-digit number and clearing the ~50x30 px the digits actually occupy. */
            LCD_FillArea(s_lastPaint[0], s_lastPaint[1],
                         (uint16_t)(s_lastPaint[2] - s_lastPaint[0]),
                         (uint16_t)(s_lastPaint[3] - s_lastPaint[1]), e->bgC);
    }

    while (*s)
    {
        int32_t adv;

        /* V5.0: full-colour fg / bg words (COL_NONE = nothing behind the glyph), not palette indices */
        FONT_DrawChar(e->font, x, y, *s, e->fgC, e->bgC, scale);
        /* V5.0: advance = THE GLYPH'S OWN ADVANCE (FNT3) + the element's letter spacing; never zero or
           backwards, whatever the designer sets. FNT1/FNT2 return `cw` here, so an old pack is unchanged. */
        adv = ((int32_t)FONT_Advance(e->font, *s) + (int32_t)e->spacing) * (int32_t)scale;
        if (adv < (int32_t)scale)
            adv = (int32_t)scale;
        x = (uint16_t)(x + adv);
        s++;
    }
}

/* Fallback arrow: a filled triangle computed from the box, used when the pack carries no ARR1 object.
   The designer's ARR1 was never emitted by buildPack(), so an arrow element drew nothing at all - one
   of the boxes that "stays empty". A triangle costs a handful of span fills and always shows. */
static void draw_arrow_tri(const Element *e, uint8_t which, uint32_t colour)
{
    uint16_t w    = e->w ? e->w : 40;
    uint16_t h    = e->h ? e->h : 40;
    uint16_t half = (which == 2) ? (uint16_t)(h / 2) : h;
    uint16_t row;

    if (!half)
        return;

    if (which == 0 || which == 2)               /* up: narrow at the top, wide at the bottom */
    {
        for (row = 0; row < half; row++)
        {
            uint16_t span = (uint16_t)(((uint32_t)w * (row + 1)) / half);
            LCD_FillArea((uint16_t)(e->x + (uint16_t)((w - span) / 2)), (uint16_t)(e->y + row), span, 1, colour);
            if ((row & 15) == 0)
                IWDG->KR = 0xAAAA;
        }
    }
    if (which == 1 || which == 2)               /* down: the same triangle flipped */
    {
        uint16_t y0 = (which == 2) ? (uint16_t)(e->y + h - half) : e->y;
        for (row = 0; row < half; row++)
        {
            uint16_t span = (uint16_t)(((uint32_t)w * (row + 1)) / half);
            LCD_FillArea((uint16_t)(e->x + (uint16_t)((w - span) / 2)),
                         (uint16_t)(y0 + half - 1 - row), span, 1, colour);
            if ((row & 15) == 0)
                IWDG->KR = 0xAAAA;
        }
    }
}

/* the three arrow bitmaps (ARR1): 1-bit masks, drawn centred in the element's box */

static void draw_arrow(const Element *e, uint8_t arrows)
{
    static uint8_t hdr[10];
    static uint8_t s_ar[64];                 /* one ARR1 row, streamed: a 512 px row is 64 B */
    uint8_t  which;
    uint16_t w, h, rowBytes, bw, bh, dw, dh, dx, dy, ox, oy;
    uint32_t fgc;

    if (arrows == 0)
        return;
    which = (uint8_t)((arrows == 3) ? 2 : (arrows == 1 ? 0 : 1));   /* 0 up, 1 down, 2 both */

    if (STORE_ObjLen(STORE_ARROW, which) == 0)
    {
        /* no ARR1 in the pack: draw the arrow from arithmetic instead of leaving the box empty */
        draw_arrow_tri(e, which, e->fgC);
        return;
    }

    if (STORE_ObjRead(STORE_ARROW, which, 0, hdr, sizeof(hdr)) != 0)
        return;
    if (memcmp(hdr, "ARR1", 4) != 0)
        return;
    w        = le16(&hdr[5]);
    h        = le16(&hdr[7]);
    rowBytes = (uint16_t)((w + 7) / 8);
    if (!w || !h || rowBytes > sizeof(s_ar))
        return;

    /* Draw into the ELEMENT box, not at the bitmap's native size: the box is the size the designer asked for.
       Two defects lived here and both showed up as "the arrow size is fixed":
         * the whole mask was loaded into a 384-byte buffer (`static uint8_t bits[384]`) and the function
           returned silently when rowBytes*h did not fit - a real 90x110 arrow is 1 320 B and a 128x128 one is
           2 048 B, so no pack arrow was EVER drawn (only the arithmetic triangle fallback was);
         * the mask was blitted 1:1, so resizing the element changed nothing.
       Rows are streamed from NAND now, and each destination pixel samples the source with nearest-neighbour
       scaling, so the arrow follows its box (and a PNG arrow uploaded in the designer is drawn at any size).

       V5.1 (2026-12-30): FIT the mask into the box, do not stretch it. The old code scaled the mask to
       bw x bh whatever its aspect ratio was, so a square arrow uploaded into a 90x110 box came out visibly
       squashed ("the aspect ratio is different"), and a mask rasterised at the box size with margins was
       blown up to fill the box ("the quality is low"). The designer now rasters the picture's ink at the
       size it will be drawn, so a fit is normally 1:1; the tighter axis decides the scale and the result is
       centred in the box. */
    bw = (uint16_t)(e->w ? e->w : w);
    bh = (uint16_t)(e->h ? e->h : h);
    if (!bw || !bh)
        return;
    if ((uint32_t)bw * (uint32_t)h <= (uint32_t)bh * (uint32_t)w)   /* bw/w <= bh/h : width is the limit */
    {
        dw = bw;
        dh = (uint16_t)(((uint32_t)h * (uint32_t)bw) / w);
    }
    else
    {
        dh = bh;
        dw = (uint16_t)(((uint32_t)w * (uint32_t)bh) / h);
    }
    if (!dw)
        dw = 1;
    if (!dh)
        dh = 1;
    ox = (uint16_t)(e->x + (uint16_t)((bw - dw) / 2));
    oy = (uint16_t)(e->y + (uint16_t)((bh - dh) / 2));
    fgc = e->fgC;

    for (dy = 0; dy < dh; dy++)
    {
        uint16_t sy = (uint16_t)(((uint32_t)dy * (uint32_t)h) / dh);

        IWDG->KR = 0xAAAA;                   /* one source row per pass */
        if (STORE_ObjRead(STORE_ARROW, which, 10UL + (uint32_t)sy * rowBytes, s_ar, rowBytes) != 0)
            return;
        for (dx = 0; dx < dw; dx++)
        {
            uint16_t sx = (uint16_t)(((uint32_t)dx * (uint32_t)w) / dw);

            if (!((s_ar[sx >> 3] >> (7 - (sx & 7))) & 1))
                continue;
            LCD_Window((uint16_t)(ox + dx), (uint16_t)(oy + dy), 1, 1);
            LCD_PIXEL_INLINE(fgc);
        }
    }
}

// ------------------------------------------------------- partial repaint (V2.4) ---
// A floor change used to repaint the background *and* every element, and the background alone is megabytes
// out of NAND (`bg: 20236 ms` in the log) - which is why a new floor number took as long as a new picture.
// Only what changed has to be painted. The element boxes are small (the floor run is 740x40 = 29 600 px =
// ~10 ms of panel writes) and in format 2 the background rows are a fixed stride, so the picture under a box
// can be read back with ONE seek per row - no index object, no full decode, no extra RAM.
//
// State, all of it small: s_pe[] remembers what is on the glass per element (box + a hash of everything the
// element draws), s_peBg is the background/design key that was painted, and s_bgFromDisk forces the old
// full-repaint behaviour when the picture came from a FAT file (a file cannot be seeked by pixel row).
typedef struct
{
    uint16_t x, y, w, h;                 /* the rectangle the element actually occupies */
    uint32_t hash;                       /* everything that decides what it draws */
} PaintedEl;

static PaintedEl s_pe[ELEMENT_MAX];
static uint8_t   s_peCount;              /* elements painted last time */
static uint8_t   s_peValid;              /* the glass matches s_pe[] and s_peBg */
static uint8_t   s_bgFromDisk;           /* set by LAYOUT_Background(): a FAT picture, no region restore */
static uint32_t  s_peBg;                 /* background key of what is on the glass */
static uint8_t   s_rb[512];              /* one background row segment (a 740 px row is 370 B) */
static uint8_t   s_orientMode = 0xFF;    /* the MADCTL mode the glass is in (V2.19) */

static uint32_t pr_hash_str(uint32_t h, const char *s)
{
    if (!s)
        return (h ^ 0xFFFFFFFFUL) * 16777619UL;      /* "draws nothing" is a state, not an absence */
    while (*s)
    {
        h ^= (uint8_t)(*s++);
        h *= 16777619UL;
    }
    return h;
}

/* the string an element draws right now, or NULL when it draws nothing (an OOS box without an OOS code, an
   arrow with no direction, ...). Mirrors the switch in LAYOUT_Render() exactly. */
static const char *pr_text_of(const Design *d, uint8_t i, const Element *e,
                              const char *floorText, const char *nextText)
{
    switch (e->type)
    {
    case ET_TEXT:
    case ET_NAME:  return (const char *)&d->pool[d->strOff[i]];
    case ET_FLOOR: return floorText;
    case ET_NEXT:  return nextText;
    case ET_OOS:   return (g_scene.oos == 1) ? (const char *)&d->pool[d->strOff[i]] : NULL;
    case ET_OOSF:  return (g_scene.oos == 2) ? (const char *)&d->pool[d->strOff[i]] : NULL;
    default:       return NULL;
    }
}

static uint32_t pr_hash_el(const Design *d, uint8_t i, const Element *e,
                           const char *floorText, const char *nextText)
{
    uint32_t h = 2166136261UL;

    h = pr_hash_str(h, pr_text_of(d, i, e, floorText, nextText));
    h = (h ^ e->type) * 16777619UL;
    h = (h ^ e->x) * 16777619UL;
    h = (h ^ e->y) * 16777619UL;
    h = (h ^ e->w) * 16777619UL;
    h = (h ^ e->h) * 16777619UL;
    h = (h ^ e->fg) * 16777619UL;
    h = (h ^ e->bg) * 16777619UL;
    h = (h ^ e->fgC) * 16777619UL;          /* V5.0: a colour change must repaint (LYT3) */
    h = (h ^ e->bgC) * 16777619UL;
    h = (h ^ e->font) * 16777619UL;
    h = (h ^ e->size) * 16777619UL;
    h = (h ^ e->align) * 16777619UL;
    h = (h ^ e->valign) * 16777619UL;
    if (e->type == ET_ARROW)
        h = (h ^ g_scene.arrows) * 16777619UL;
    if (e->type == ET_LAMP)
        h = (h ^ (uint32_t)((g_scene.callUp ? 1U : 0U) | (g_scene.callDn ? 2U : 0U))) * 16777619UL;
    return h;
}

/* Which BGD1 object LAYOUT_Background() would actually paint for this design: its own, else design 0's
   (background inheritance), else none (0xFF = the flat design colour). This is the identity of the PICTURE,
   which is what the glass shows - not the design index. Keying on the index made every code change repaint
   the whole 20 s background even when both designs paint the same inherited picture. */
static uint8_t pr_bg_has(uint8_t index)
{
    uint8_t hdr[10];

    /* V2.23: an object with w = 0 or h = 0 is NOT a picture. The designer writes one (14 bytes, fmt 0, dims 0)
       for a design that has no background image, and taking that literally painted the panel with its colour -
       which is how "Cabin V" came out black while design 0 had its picture. It now counts as "no picture", so
       the inheritance below applies: design 0's picture, else the design's own colour. */
    return (uint8_t)(STORE_ObjLen(STORE_BG, index) >= 14 &&
                     STORE_ObjRead(STORE_BG, index, 0, hdr, sizeof(hdr)) == 0 &&
                     memcmp(hdr, "BGD1", 4) == 0 &&
                     le16(&hdr[5]) != 0 && le16(&hdr[7]) != 0);
}

/* V2.26: WHY there is no picture. Until now a rejected BGD1 was indistinguishable from a design that has
   no picture - and that is the whole "the background is black and nothing says why" story: slot 0 on the
   board held FAT debris ("KDSM..."), pr_bg_has() correctly refused it, and the renderer silently filled
   the panel with the design's flat colour. One line per repaint prints the object's length, magic, size
   and format, so the console answers it instead of a person guessing. */
static void pr_bg_diag(uint8_t index)
{
    uint8_t  hdr[10];
    uint32_t len = STORE_ObjLen(STORE_BG, index);
    char     m[5];
    uint8_t  i;

    UART_Debug("bg: BGD1[");
    UART_DebugNum(index);
    UART_Debug("] len=");
    UART_DebugNum(len);
    if (len < 10 || STORE_ObjRead(STORE_BG, index, 0, hdr, sizeof(hdr)) != 0)
    {
        UART_Debug(" unreadable - treating as no picture\r\n");
        return;
    }
    for (i = 0; i < 4; i++)
        m[i] = (char)((hdr[i] >= 32 && hdr[i] < 127) ? hdr[i] : '.');
    m[4] = 0;
    UART_Debug(" magic='");
    UART_Debug(m);
    UART_Debug("' ");
    UART_DebugNum(le16(&hdr[5]));
    UART_Debug("x");
    UART_DebugNum(le16(&hdr[7]));
    UART_Debug(" fmt=");
    UART_DebugNum(hdr[9]);
    UART_Debug(" - treating as no picture\r\n");
}

/* V2.33: the designer's explicit "this design has no picture" (BGD1 with w or h = 0), as opposed to an
   object that is simply not there. See pr_bg_obj(). */
static uint8_t pr_bg_explicit_none(uint8_t index)
{
    uint8_t hdr[10];

    if (STORE_ObjLen(STORE_BG, index) < 14 ||
        STORE_ObjRead(STORE_BG, index, 0, hdr, sizeof(hdr)) != 0)
        return 0;
    if (memcmp(hdr, "BGD1", 4) != 0)
        return 0;
    return (uint8_t)(le16(&hdr[5]) == 0 || le16(&hdr[7]) == 0);
}

/* 0 and 2 are the landscape mount, 1 and 3 the portrait one: index ^ 2 is the same-mount partner. */
static uint8_t pr_bg_mount(uint8_t index)
{
    return (uint8_t)(index ^ 2U);
}

static uint8_t pr_bg_obj(uint8_t index)
{
    /* V2.33: "no picture" comes in two shapes and they mean different things.
       - The designer writes a BGD1 with w = h = 0 for a design WITHOUT a background image. That is a
         decision, not a gap: Landing H and Landing V carry one, and borrowing Cabin H's photograph for them
         put the cabin picture on the landing screen ("the node is in Landing H but it shows Cabin H").
       - A *missing* BGD1 is a pack older than that stub, and only that case inherits.

       Inheritance is per MOUNT as well: 0 and 2 are the landscape designs, 1 and 3 the portrait ones, so a
       landscape design can only borrow a landscape picture - borrowing design 0 for design 3 was a photo in
       the wrong geometry anyway. */
    if (pr_bg_has(index))
        return index;
    if (pr_bg_explicit_none(index))
        return 0xFF;                     /* the design says it has none - paint its own colour */
    {
        uint8_t m = pr_bg_mount(index);

        if (m != index && pr_bg_has(m))
            return m;
    }
    if (index != 0 && pr_bg_has(0))
        return 0;
    return 0xFF;
}

/* Background identity: the picture object (or the flat colour) and its length. Two designs that inherit the
   same picture get the same key, so switching between them does not repaint the background at all. */
static uint32_t pr_bg_key(uint8_t index, const Design *d)
{
    uint8_t obj = pr_bg_obj(index);

    if (obj == 0xFF)
        return ((((uint32_t)d->bg) << 8) ^ 0xA5UL) | 1UL;
    return ((((uint32_t)obj << 24) ^ (STORE_ObjLen(STORE_BG, obj) * 40503UL)) | 1UL);
}

static void pr_box_begin(const Element *e, uint8_t fillBox)
{
    uint16_t w = e->w;
    uint16_t h = e->h;
    uint8_t  text = (uint8_t)(e->type == ET_TEXT || e->type == ET_NAME || e->type == ET_FLOOR ||
                              e->type == ET_NEXT || e->type == ET_OOS  || e->type == ET_OOSF);

    if (e->type == ET_LAMP && !w) w = 40;
    if (e->type == ET_LAMP && !h) h = 40;
    if (e->type == ET_LINE && !w) w = LCD_W;
    if (e->type == ET_LINE && !h) h = 2;
    if (text && !fillBox)
    {
        /* partial repaint of a text run: draw_text() reports the cells it really covers, so only those are
           erased. A full repaint still owns the whole box (it is filled with the band colour). */
        s_lastPaint[0] = s_lastPaint[1] = s_lastPaint[2] = s_lastPaint[3] = 0;
        return;
    }
    s_lastPaint[0] = e->x;
    s_lastPaint[1] = e->y;
    s_lastPaint[2] = (uint16_t)(e->x + w);
    s_lastPaint[3] = (uint16_t)(e->y + h);
}

/* V2.27: a box must never be left showing stale pixels. When the picture cannot be restored under it, the
   rule is the same one LAYOUT_Background() now guarantees for the whole frame: paint ONE colour - the
   design's background. */
static void bg_flat(uint16_t x, uint16_t y, uint16_t w, uint16_t h, const Design *d)
{
    LCD_FillArea(x, y, w, h, PAL_Color(d ? d->bg : PAL_BLACK));
}

/* Paint the picture back into one rectangle, reading only the bytes under it.
   format 2 (4 bpp, what the designer emits) is packed rows with a fixed stride, so row yy starts at
   74 + yy*rw and pixel x sits in byte x/2: one seek per row, no index object and no decode of the rows
   above. format 3 (raw 24-bit) streams a row at a time through NAND_StreamToLCD. format 1 (line RLE) has
   variable-length rows, so it walks the stream but writes only the wanted band. */
static void bg_restore(uint8_t index, const Design *d, uint16_t x, uint16_t y, uint16_t w, uint16_t h)
{
    uint8_t  hdr[10];
    uint8_t  idx = index;
    uint16_t w0, h0, pw;
    uint8_t  fmt;

    if (!w || !h || x >= LCD_W || y >= LCD_H)
        return;
    if ((uint32_t)x + w > LCD_W) w = (uint16_t)(LCD_W - x);
    if ((uint32_t)y + h > LCD_H) h = (uint16_t)(LCD_H - y);
    if (!w || !h)
        return;

    /* the same object LAYOUT_Background() would have used: the design's own, else design 0's (inheritance) */
    idx = pr_bg_obj(index);
    if (idx == 0xFF || STORE_ObjRead(STORE_BG, idx, 0, hdr, sizeof(hdr)) != 0)
    {
        bg_flat(x, y, w, h, d);
        return;
    }
    w0  = le16(&hdr[5]);
    h0  = le16(&hdr[7]);
    fmt = hdr[9];
    pw  = (uint16_t)(w0 > LCD_W ? LCD_W : w0);
    if (!pw)
    {
        bg_flat(x, y, w, h, d);
        return;
    }

    if (fmt == RLE_SOLID)
    {
        uint8_t  c[4];
        uint32_t colour;

        if (STORE_ObjRead(STORE_BG, idx, 10, c, 4) != 0)
        {
            bg_flat(x, y, w, h, d);
            return;
        }
        colour = (uint32_t)c[0] | ((uint32_t)c[1] << 8) | ((uint32_t)c[2] << 16) | ((uint32_t)c[3] << 24);
        LCD_FillArea(x, y, w, h, colour);
        return;
    }

    if (fmt == RLE_4BPP)
    {
        uint8_t  pal[64];
        uint16_t rw      = (uint16_t)((((uint16_t)(w0 + 1) / 2) + 1) & 0xFFFE);   /* row stride, as painted */
        uint16_t b0      = (uint16_t)(x / 2);                                     /* byte holding pixel x */
        uint16_t perRow  = (uint16_t)(((uint32_t)x + w + 1) / 2 - b0);            /* bytes per row */
        uint16_t yy      = y;
        /* V2.8: rows are contiguous (rowOff = 74 + yy*rw), so ONE read can carry several of them. The old
           loop paid a NAND page read per row - ~1.4 ms - which is the whole 443 ms a 360x280 floor number
           used to spend putting the picture back. Four rows at a time (4 x 428 = 1712 B) is ~4x fewer
           reads, and the buffer is the upload buffer: a paint never runs while an upload is open. */
        uint8_t *scratch = STORE_RenderScratch();
        uint8_t *buf     = scratch ? scratch : s_rb;
        uint16_t cap     = scratch ? (uint16_t)NAND_PAGE_SIZE : (uint16_t)sizeof(s_rb);

        if (STORE_ObjRead(STORE_BG, idx, 10, pal, sizeof(pal)) != 0)
        {
            bg_flat(x, y, w, h, d);
            return;
        }
        LCD_Window(x, y, w, h);
        while ((uint32_t)yy < (uint32_t)y + h && yy < h0)
        {
            uint16_t rows = (uint16_t)((uint32_t)y + h - yy);      /* rows left in the band */
            uint16_t need, r, k, px;

            if ((uint32_t)yy + rows > h0)
                rows = (uint16_t)(h0 - yy);
            if (!rows)
                break;
            while (rows > 1 && (uint32_t)(rows - 1) * rw + perRow > cap)
                rows--;                                            /* how many whole rows fit */
            need = (uint16_t)((uint32_t)(rows - 1) * rw + perRow);
            if (need > cap)
                need = cap;                                        /* one row wider than the buffer */

            IWDG->KR = 0xAAAA;                                     /* never in the dog's way */
            if (STORE_ObjRead(STORE_BG, idx, 74UL + (uint32_t)yy * rw + b0, buf, need) != 0)
                return;

            for (r = 0; r < rows; r++)
            {
                uint16_t base = (uint16_t)(r * rw);

                px = 0;
                for (k = 0; k < perRow && px < w; k++)
                {
                    uint8_t b = buf[base + k];
                    if ((uint32_t)(b0 + k) * 2U >= x)              /* skip a leading low nibble */
                    {
                        LCD_PIXEL_INLINE(le32(&pal[((uint32_t)(b >> 4)) * 4]));
                        px++;
                    }
                    if (px < w)
                    {
                        LCD_PIXEL_INLINE(le32(&pal[((uint32_t)(b & 0x0F)) * 4]));
                        px++;
                    }
                }
            }
            yy = (uint16_t)(yy + rows);
        }
        return;
    }

    if (fmt == RLE_RAW24)
    {
        uint16_t yy;

        LCD_Window(x, y, w, h);
        for (yy = y; yy < (uint16_t)(y + h) && yy < h0; yy++)
        {
            if (STORE_ObjToLCD(STORE_BG, idx, 10UL + (uint32_t)yy * pw * 3UL + (uint32_t)x * 3UL,
                               (uint32_t)w * 3UL) != 0)
            {
                if (yy == y)                     /* not a single row reached the glass */
                    bg_flat(x, y, w, h, d);
                return;
            }
        }
        return;
    }

    if (fmt != RLE_LINES)
    {
        /* unknown format: nothing above can draw it, so do not leave stale pixels in the band */
        bg_flat(x, y, w, h, d);
        return;
    }

    /* format 1: variable-length rows - no seek, so walk the stream and write only the band */
    if (rd_init(&s_rd, STORE_BG, idx, 10, STORE_ObjLen(STORE_BG, idx) - 10) != 0)
    {
        bg_flat(x, y, w, h, d);
        return;
    }
    LCD_Window(x, y, w, h);
    {
        uint16_t done;

        for (done = 0; done < h0; done++)
        {
            uint16_t xx = 0;

            IWDG->KR = 0xAAAA;
            while (xx < w0)
            {
                uint16_t n, i2;
                uint32_t colour;

                if (rd_u16(&s_rd, &n) != 0 || rd_u32(&s_rd, &colour) != 0)
                    return;
                for (i2 = 0; i2 < n && xx < w0; i2++, xx++)
                {
                    if (done >= y && done < (uint16_t)(y + h) && xx >= x && xx < (uint16_t)(x + w))
                        LCD_PIXEL_INLINE(colour);
                }
            }
        }
    }
}

/* Draw one element and leave the rectangle it really covered in s_lastPaint[]. Both the full repaint and the
   partial one use this, so the two paths cannot drift apart. */
static void paint_element(const Design *d, uint8_t i, const Element *e,
                          const char *floorText, const char *nextText, uint8_t fillBox)
{
    pr_box_begin(e, fillBox);

    switch (e->type)
    {
    case ET_TEXT:
    case ET_NAME:
        draw_text(e, (const char *)&d->pool[d->strOff[i]], fillBox);
        break;
    case ET_FLOOR:
        draw_text(e, floorText, fillBox);
        break;
    case ET_NEXT:
        draw_text(e, nextText, fillBox);
        break;
    case ET_OOS:
        /* While CREP 50 is being received the floor box keeps the last real floor and this box carries the
           message. When the code goes away the box is not "erased" here: the partial repaint gives the
           picture back under the rectangle this element covered (s_lastPaint from the previous paint). */
        if (g_scene.oos == 1)
            draw_text(e, (const char *)&d->pool[d->strOff[i]], fillBox);
        break;
    case ET_OOSF:
        if (g_scene.oos == 2)
            draw_text(e, (const char *)&d->pool[d->strOff[i]], fillBox);
        break;
    case ET_ARROW:
        draw_arrow(e, g_scene.arrows);
        break;
    case ET_LAMP:
        /* A lamp with no call in progress must leave the box alone. `bg` is 255 (PAL_NONE) for a
           transparent lamp and PAL_Color(255) returns BLACK, so an unconditional fill painted a black
           square over the background - the lamp was there, it just erased itself. */
        if (g_scene.callUp || g_scene.callDn)
            LCD_FillArea(e->x, e->y, e->w ? e->w : 40, e->h ? e->h : 40, e->fgC);
        else if (e->bg != PAL_NONE)
            LCD_FillArea(e->x, e->y, e->w ? e->w : 40, e->h ? e->h : 40, e->bgC);
        else
            s_lastPaint[0] = s_lastPaint[1] = s_lastPaint[2] = s_lastPaint[3] = 0;  /* nothing touched */
        break;
    case ET_RECT:
        LCD_FillArea(e->x, e->y, e->w, e->h, e->fgC);
        break;
    case ET_LINE:
        LCD_FillArea(e->x, e->y, e->w ? e->w : LCD_W, e->h ? e->h : 2, e->fgC);
        break;
    default:
        s_lastPaint[0] = s_lastPaint[1] = s_lastPaint[2] = s_lastPaint[3] = 0;
        break;
    }
}

void LAYOUT_Invalidate(void)
{
    /* The glass no longer matches s_pe[]/s_peBg (a new pack was committed, or the settings changed), so the
       next render must take the full path. Without this a re-uploaded picture of the same object length would
       keep the old key and never be repainted. */
    s_peValid = 0;
}

/* V2.19: one place decides the panel's orientation.
 *
 * The DESIGN carries the geometry - 0 and 2 are the landscape (854x480) mount, 1 and 3 the portrait
 * (480x854) one - and the menu's ROTATE adds the 180 degree flip on top (CFG_OrientForDesign()). So the
 * menu no longer owns a "vertical / horizontal" setting: choosing CABIN V is what makes the panel portrait.
 *
 * This also fixes "Cabin V does not load": the mode used to be cached in a function-static inside
 * LAYOUT_Render() while MENU_Run() pushed its own LCD_Orientation(orientation) on the way out. After a menu
 * visit the cache still said "already portrait" (or already landscape), so the MADCTL the menu had just
 * written was never corrected and the V design was painted into the wrong frame - sideways content mostly
 * outside the window, which reads as an empty panel.
 */
void LAYOUT_SetOrientation(uint8_t index)
{
    uint8_t want = CFG_OrientForDesign(index);

    if (want == s_orientMode)
        return;
    s_orientMode = want;
    LCD_Orientation(want);
    /* a MADCTL change scrambles whatever is already on the glass: the next paint must be a full one */
    LAYOUT_Invalidate();
    UART_Debug("render: orientation ");
    UART_DebugNum(LCD_W);
    UART_Debug("x");
    UART_DebugNum(LCD_H);
    UART_Debug((want & 2) ? " rot180\r\n" : "\r\n");
}

void LAYOUT_Background(uint8_t index)
{
    Design  *d = LAYOUT_Get(index);
    uint8_t  hdr[10];
    uint16_t w, h, done, i, x;
    uint8_t  fmt;
    uint8_t  wrote = 0;        /* V2.27: did anything at all reach the glass? */

    /* A graphic that is a *file* on the USB volume wins over anything in the store: BG0.BIN..BG3.BIN
       (raw 24-bit) is painted straight out of the FAT. Same model as the vendor's image_table ->
       ShowBitmap: drop a file on the drive with Explorer and it is on the glass at the next repaint.
       Such a picture cannot be restored by region (a FAT file has no seekable pixel rows), so it also
       switches the partial repaint off.
       V4.0: the volume only exists when the Mini-USB Mass Storage is built (disk.c carries it), so the
       whole source is compiled out with ENABLE_MINI_USB=0 and the stored BGD1 object is the only path. */
    s_bgFromDisk = 0;
#if ENABLE_MINI_USB
    if (DISK_PaintBackground(index))
    {
        s_bgFromDisk = 1;
        return;
    }
    /* A design that only defines elements has no picture of its own: keep design 0's. The CREP code is
       allowed to change the layout, not the picture - without this, a row pointing at design 1 or 2 (which
       carry no BGD1) painted a flat colour and looked like the picture had been lost. */
    if (index != 0 && DISK_PaintBackground(0))
    {
        s_bgFromDisk = 1;
        return;
    }
#endif

    if (!d || !d->valid)
    {
        LCD_FillArea(0, 0, LCD_W, LCD_H, PAL_Color(PAL_BLACK));
        return;
    }
    /* BGD1 = "BGD1" u8 designIndex u16 w u16 h u8 format, payload from byte 10. The index byte is not
       decoration: the store files an object under payload[4] (proto.c), so a BGD1 without it lands in the
       wrong slot and this function then reads w/h/fmt one byte early - which is what it used to do
       (w at [4], h at [6], fmt at [8]), silently turning every uploaded picture into a solid colour. */
    if (!pr_bg_has(index))
    {
        /* V2.36: ONE rule for the picture, the same one the partial repaint uses (pr_bg_obj): the design's
           own, else its same-mount partner - and never anything at all when the designer wrote the explicit
           0x0 "this design has no picture" stub. This block used to borrow design 0 unconditionally, which is
           how Landing H/V ended up showing the Cabin H photograph ("in Landing H it shows Cabin H") even
           after the layout selection was correct. */
        uint8_t obj = pr_bg_obj(index);

        pr_bg_diag(index);
        if (obj == 0xFF)
        {
            UART_Debug("bg: design ");
            UART_DebugNum(index);
            UART_Debug(" has no picture - painting its flat colour\r\n");
            LCD_FillArea(0, 0, LCD_W, LCD_H, PAL_Color(d->bg));
            return;
        }
        UART_Debug("bg: design ");
        UART_DebugNum(index);
        UART_Debug(" has no picture - painting design ");
        UART_DebugNum(obj);
        UART_Debug("'s\r\n");
        index = obj;
    }
    if (STORE_ObjRead(STORE_BG, index, 0, hdr, sizeof(hdr)) != 0)
    {
        LCD_FillArea(0, 0, LCD_W, LCD_H, PAL_Color(d->bg));
        return;
    }

    w   = le16(&hdr[5]);
    h   = le16(&hdr[7]);
    fmt = hdr[9];

    if (fmt == RLE_SOLID)
    {
        uint8_t  c[4];
        uint32_t colour;
        if (STORE_ObjRead(STORE_BG, index, 10, c, 4) == 0)
        {
            colour = (uint32_t)c[0] | ((uint32_t)c[1] << 8) | ((uint32_t)c[2] << 16) | ((uint32_t)c[3] << 24);
            LCD_FillArea(0, 0, LCD_W, LCD_H, colour);
            return;
        }
    }
    else if (fmt == RLE_LINES)
    {
        /* line-wise RLE: per line, (u16 runLength, u32 colour) until the line is full */
        if (rd_init(&s_rd, STORE_BG, index, 10, STORE_ObjLen(STORE_BG, index) - 10) != 0)
            goto tail;
        LCD_Window(0, 0, (uint16_t)(w > LCD_W ? LCD_W : w), (uint16_t)(h > LCD_H ? LCD_H : h));
        wrote = 1;
        for (done = 0; done < h; done++)
        {
            uint16_t n;
            uint32_t colour;
            x = 0;
            IWDG->KR = 0xAAAA;          /* one RLE line per pass through the outer loop */
            while (x < w)
            {
                if (rd_u16(&s_rd, &n) != 0 || rd_u32(&s_rd, &colour) != 0)
                    return;
                for (i = 0; i < n && x < w; i++, x++)
                    LCD_PIXEL_INLINE(colour);
            }
        }
        return;
    }

    else if (fmt == RLE_4BPP)
    {
        /* format 2: 16-entry u32 palette (the node's 0x00BBGGRR words, as in formats 0/1), then packed
           rows of two pixels per byte, high nibble = left pixel. Every row is padded to an even byte count
           by the encoder, so a byte never spans two rows.

           This branch used to ask the store for 32 bytes at a time: one NAND page read per 32 B, i.e.
           12 960 reads for one 854x480 frame, which is what made a picture take ~4 minutes ("two lines per
           second"). It now walks the row data through the 1 KB chunked reader, 201 refills for the same
           frame, and the row padding is consumed explicitly so no byte is skipped twice. */
        uint8_t  pal[64];
        uint16_t pw      = (uint16_t)(w > LCD_W ? LCD_W : w);
        uint16_t ph      = (uint16_t)(h > LCD_H ? LCD_H : h);
        uint16_t rw      = (uint16_t)((((uint16_t)(w + 1) / 2) + 1) & 0xFFFE);
        uint16_t rowData = (uint16_t)((w + 1) / 2);
        uint32_t objLen  = STORE_ObjLen(STORE_BG, index);
        uint16_t yy;

        if (!pw || !ph || !rw)
            goto tail;
        if (objLen <= 74UL)
            goto tail;                                /* header without pixels */
        if (STORE_ObjRead(STORE_BG, index, 10, pal, sizeof(pal)) != 0)
            goto tail;                                /* unreadable palette */
        if (rd_init(&s_rd, STORE_BG, index, 74UL, objLen - 74UL) != 0)
            goto tail;                                /* palette only, no pixels */

        LCD_Window(0, 0, pw, ph);
        wrote = 1;
        for (yy = 0; yy < ph; yy++)
        {
            uint16_t k;
            uint16_t x = 0;

            IWDG->KR = 0xAAAA;                        /* one row per pass through the outer loop */
            for (k = 0; k < rowData; k++)
            {
                uint8_t b;
                if (rd_byte(&s_rd, &b) != 0)
                    return;
                if (x < pw) { LCD_PIXEL_INLINE(le32(&pal[((uint32_t)(b >> 4)) * 4])); x++; }
                if (x < pw) { LCD_PIXEL_INLINE(le32(&pal[((uint32_t)(b & 0x0F)) * 4])); x++; }
            }
            for (k = rowData; k < rw; k++)            /* the encoder's even-byte row padding */
            {
                uint8_t junk;
                if (rd_byte(&s_rd, &junk) != 0)
                    return;
            }
        }
        return;
    }

    else if (fmt == RLE_RAW24)
    {
        /* format 3: 24-bit raw, three bytes per pixel, already in the order the panel wants (B, G, R).
           No palette and no unpacking, so the bytes go NAND -> LCD through the streamer, exactly like the
           vendor's ShowBitmap() does with its BMPs: one window, then whole pages of pixels. A full frame is
           ~1 s of bus time instead of minutes, and it is the only format that shows the designer's colours
           unchanged. */
        uint16_t pw      = (uint16_t)(w > LCD_W ? LCD_W : w);
        uint16_t ph      = (uint16_t)(h > LCD_H ? LCD_H : h);
        uint32_t rowByte = (uint32_t)w * 3UL;
        uint32_t objLen  = STORE_ObjLen(STORE_BG, index);

        if (!pw || !ph || !rowByte)
            goto tail;
        if (objLen < 10UL + (uint32_t)h * rowByte)
        {
            /* V2.27: THE 24-BIT HOLE. A 24-bit object whose payload is shorter than w*h*3 used to leave the
               function here without drawing a single pixel - so the glass kept whatever was on it (black),
               and "no picture", "half a picture" and "dead node" all looked the same. It now falls through
               to the flat colour like every other failure. */
            goto tail;
        }

        LCD_Window(0, 0, pw, ph);
        if (pw == w && ph == h)
        {
            if (STORE_ObjToLCD(STORE_BG, index, 10UL, (uint32_t)pw * (uint32_t)ph * 3UL) == 0)
                wrote = 1;
        }
        else
        {
            uint16_t yy;
            for (yy = 0; yy < ph; yy++)
            {
                if (STORE_ObjToLCD(STORE_BG, index, 10UL + (uint32_t)yy * rowByte, (uint32_t)pw * 3UL) != 0)
                    goto tail;
                wrote = 1;
                IWDG->KR = 0xAAAA;
            }
        }
        goto tail;
    }

tail:
    /* V2.27: the contract. When there is no usable picture the panel must be ONE colour - the design's own
       background - never "whatever was there before". Five paths fell out of this function with nothing
       drawn: a short 24-bit object, a 4bpp object with only a palette, an RLE stream that could not be
       opened, an unknown format, a header that would not read. On the board that is a black screen with a
       perfectly healthy-looking log, so this line says it out loud and the fill guarantees it. */
    if (!wrote)
    {
        UART_Debug("bg: no usable picture for design ");
        UART_DebugNum(index);
        UART_Debug(" (fmt ");
        UART_DebugNum(fmt);
        UART_Debug(", len ");
        UART_DebugNum(STORE_ObjLen(STORE_BG, index));
        UART_Debug(") - painting the flat colour\r\n");
        LCD_FillArea(0, 0, LCD_W, LCD_H, PAL_Color(d->bg));
    }
}

/* Auto-fit: a design authored for 854x480 must still be usable on a 480x854 panel (and vice versa),
   otherwise switching VERTICAL/HORIZONTAL in the menu would show a half-empty screen. Everything is
   scaled by a 1/256 fixed-point factor and centred; at 1:1 the factor is 256 and this is a plain copy. */
static void fit_element(const Element *src, Element *dst, uint16_t fit, uint16_t ox, uint16_t oy)
{
    *dst = *src;
    dst->x    = (uint16_t)(ox + (uint32_t)src->x * fit / 256UL);
    dst->y    = (uint16_t)(oy + (uint32_t)src->y * fit / 256UL);
    dst->w    = (uint16_t)((uint32_t)src->w * fit / 256UL);
    dst->h    = (uint16_t)((uint32_t)src->h * fit / 256UL);
    dst->size = (uint16_t)((uint32_t)src->size * fit / 256UL);
    dst->spacing = (int8_t)((int32_t)src->spacing * (int32_t)fit / 256);
}

void LAYOUT_Render(uint8_t index, const char *floorText, const char *nextText)
{
    Design  *d = LAYOUT_Get(index);
    uint8_t  i, full, painted = 0;
    uint16_t paintedMask = 0;
    uint32_t t0;
    uint16_t bw = 0, bh = 0;
    uint16_t fit = 256, ox = 0, oy = 0;
    Element  fe;

    /* An empty design must never leave the panel black. K1/K2 short presses cycle designs 0..3 while a
       pack normally carries only one of them, so "the next design" is usually empty - and a black panel
       is indistinguishable from a dead node (this is what made the board look broken after a key press).
       Fall back to design 0, which is the one a pack always contains. */
    if (!d || !d->valid)
    {
        index = 0;
        d = LAYOUT_Get(0);
        if (!d || !d->valid)
            return;                     /* no layout at all: main.c paints the plain background */
    }

    /* V2.19: the design decides the geometry (0 and 2 landscape, 1 and 3 portrait) and the menu's ROTATE
       adds the 180 degree flip; LAYOUT_SetOrientation() is the only writer of MADCTL and it invalidates
       s_pe[] itself when the mode really changes. The fallback above already turned an empty design into
       design 0, so `index` is the design that is really going to be painted. */
    LAYOUT_SetOrientation(index);

    t0 = msTimer;
    UART_Debug("render: enter\r\n");

    /* Is the glass already showing this picture? Then only the elements whose content changed are
       repainted - which is the whole point: a floor change is one 740x40 box plus ~15 KB of picture, not the
       20 s full repaint (bg: 20236 ms). A FAT picture or a *different picture object* forces the full path;
       a different element count does not (each element decides by its own hash, and elements that vanished
       are erased by the loop after this one). */
    full = (uint8_t)(!s_peValid || s_bgFromDisk || pr_bg_key(index, d) != s_peBg);
    UART_Debug(full ? "render: full\r\n" : "render: partial\r\n");

    /* Time the background separately from the elements: it is the one thing that reads megabytes out of
       NAND, and "how long did the picture take" was previously unanswerable from the log. */
    if (full)
    {
        uint32_t bgT0 = msTimer;
        LAYOUT_Background(index);
        UART_Debug("bg: ");
        UART_DebugNum((uint16_t)(msTimer - bgT0));
        UART_Debug(" ms\r\n");
    }

    /* The temporary 32x32 white "did we get here" marker used to be painted here. It has to stay out of
       the product image: it sits exactly on top of the design's top-left corner, so it covers whatever
       the pack puts there and reads as "the layout is wrong". The paint path is proven well enough now
       (the floor number and the text line arrive), and 'lcd: ...' / 'render: ...' on the console carry
       that information instead. */

    /* the design's own extent, to decide whether it has to be scaled down */
    for (i = 0; i < d->count; i++)
    {
        uint16_t ex = (uint16_t)(d->el[i].x + d->el[i].w);
        uint16_t ey = (uint16_t)(d->el[i].y + d->el[i].h);
        if (ex > bw) bw = ex;
        if (ey > bh) bh = ey;
    }
    if (bw && bh && (bw > LCD_W || bh > LCD_H))
    {
        uint16_t fx = (uint16_t)((uint32_t)LCD_W * 256UL / bw);
        uint16_t fy = (uint16_t)((uint32_t)LCD_H * 256UL / bh);
        fit = (fx < fy) ? fx : fy;
        if (fit < 32) fit = 32;                       /* never shrink past 1/8 */
        ox = (uint16_t)((LCD_W - (uint32_t)bw * fit / 256UL) / 2);
        oy = (uint16_t)((LCD_H - (uint32_t)bh * fit / 256UL) / 2);
    }

    /* V2.17 diagnostic: an arrow can only appear if the ACTIVE design has an ET_ARROW element. With "arrows
       never show" the two possible causes (the frame carries no direction, or the design has no arrow box)
       are invisible on the glass, so say it once per render. */
    {
        uint8_t na = 0, nk;
        for (nk = 0; nk < d->count; nk++)
            if (d->el[nk].type == ET_ARROW)
                na++;
        if (!na)
            UART_Debug("render: no ARROW element in this design\r\n");
    }

    /* What the renderer is about to draw. A black panel with count=0 means the LYT1 object parsed to no
       elements; count>0 with fonts=000 means every draw_text() returned at `!m->valid` and nothing can
       appear no matter what the layout says. */
    {
        uint8_t  s, mask = 0;
        UART_Debug("render: design=");
        UART_DebugNum(index);
        UART_Debug(" count=");
        UART_DebugNum(d->count);
        UART_Debug(" bg=");
        UART_DebugNum(d->bg);
        UART_Debug(" fit=");
        UART_DebugNum(fit);
        UART_Debug(" extent=");
        UART_DebugNum(bw);
        UART_Debug("x");
        UART_DebugNum(bh);
        /* fonts= is now a bitmask over FONT_SLOTS (8): bit0 = the node's own 8x16 UI font, bit1..7 = the
           design's per-element fonts. cells= lists slot:WxH:glyphs for the valid ones, so "the text box is
           empty" can be told apart from "the slot holds a 30 px raster but the element asks for 250 px". */
        UART_Debug(" fonts=");
        for (s = 0; s < FONT_SLOTS; s++)
        {
            FontMeta *ms = FONT_Meta(s);
            if (ms && ms->valid)
                mask = (uint8_t)(mask | (1u << s));
        }
        UART_DebugHex(mask);
        UART_Debug(" cells=");
        for (s = 0; s < FONT_SLOTS; s++)
        {
            FontMeta *ms = FONT_Meta(s);
            if (!ms || !ms->valid)
                continue;
            UART_DebugNum(s);
            UART_Debug(":");
            UART_DebugNum(ms->cw);
            UART_Debug("x");
            UART_DebugNum(ms->ch);
            UART_Debug("/");
            UART_DebugNum(ms->count);
            UART_Debug(" ");
        }
        UART_Debug("\r\n");
    }

    /* V2.17: nothing restored yet in this render, and nothing painted yet - the repair pass after the loop
       needs both. */
    s_nRest     = 0;
    paintedMask = 0;

    for (i = 0; i < d->count; i++)
    {
        Element *e = &fe;
        uint32_t h;

        IWDG->KR = 0xAAAA;              /* each element can be a full-width text run */
        fit_element(&d->el[i], &fe, fit, ox, oy);

        h = pr_hash_el(d, i, e, floorText, nextText);

        if (!full)
        {
            /* unchanged: the glass already shows exactly this - do not touch it */
            if (i < s_peCount && s_pe[i].hash == h)
                continue;

            /* changed: hand the picture back under the rectangle this element covered last time, so the old
               content (a longer number, an OOS box that has gone away) cannot stay behind */
            if (i < s_peCount && s_pe[i].w && s_pe[i].h)
            {
                uint32_t rT0 = msTimer;

                /* An element with a fill colour of its own is opaque: what it covered must go back to that
                   colour, not to the picture (the band is drawn on top of the picture). A transparent
                   element gets the picture back. */
                if (e->bg != PAL_NONE &&
                    (e->type == ET_TEXT || e->type == ET_NAME || e->type == ET_FLOOR ||
                     e->type == ET_NEXT || e->type == ET_OOS  || e->type == ET_OOSF))
                    LCD_FillArea(s_pe[i].x, s_pe[i].y, s_pe[i].w, s_pe[i].h, e->bgC);
                else
                    bg_restore(index, d, s_pe[i].x, s_pe[i].y, s_pe[i].w, s_pe[i].h);

                UART_Debug("  el ");
                UART_DebugNum(i);
                UART_Debug(" restore: ");
                UART_DebugNum((uint16_t)(msTimer - rT0));
                UART_Debug(" ms");

                /* V2.17: remember it, so the repair pass can repaint whatever this erased. */
                if (s_nRest < ELEMENT_MAX)
                {
                    s_rest[s_nRest][0] = s_pe[i].x;
                    s_rest[s_nRest][1] = s_pe[i].y;
                    s_rest[s_nRest][2] = s_pe[i].w;
                    s_rest[s_nRest][3] = s_pe[i].h;
                    s_nRest++;
                }
            }
        }

        /* Which element is being painted. If the log stops after "el N start" the painter is stuck in
           that element (a huge box, a font glyph loop or a bad store read), which is otherwise invisible:
           the main loop simply stops heartbeating and the panel keeps whatever was on it. */
        UART_Debug("  el ");
        UART_DebugNum(i);
        UART_Debug(" start type=");
        UART_DebugNum(e->type);
        UART_Debug(" box=");
        UART_DebugNum(e->x);
        UART_Debug(",");
        UART_DebugNum(e->y);
        UART_Debug(" ");
        UART_DebugNum(e->w);
        UART_Debug("x");
        UART_DebugNum(e->h);
        UART_Debug(" font=");
        UART_DebugNum(e->font);
        UART_Debug(" size=");
        UART_DebugNum(e->size);
        UART_Debug(" fg/bg=");
        UART_DebugNum(e->fg);
        UART_Debug("/");
        UART_DebugNum(e->bg);
        UART_Debug("\r\n");

        if (e->x >= LCD_W || e->y >= LCD_H)
        {
            if (i < ELEMENT_MAX)
            {
                s_pe[i].x = s_pe[i].y = s_pe[i].w = s_pe[i].h = 0;
                s_pe[i].hash = h;
            }
            continue;
        }

        /* The white element-box outlines that were drawn here were a diagnostic and are gone. The switch
           that used to live here is paint_element() now, shared with the partial path so the two cannot
           drift apart. */
        {
            uint32_t pT0 = msTimer;

            paint_element(d, i, e, floorText, nextText, full);
            painted++;
            paintedMask = (uint16_t)(paintedMask | (1u << i));
            if (!full)
            {
                /* the same line as the restore timing above, so one floor change reads
                   "el 3 restore: X ms, paint Y ms" */
                UART_Debug(", paint ");
                UART_DebugNum((uint16_t)(msTimer - pT0));
                UART_Debug(" ms\r\n");
            }
        }

        /* Remember what is now on the glass: the rectangle the painter reported plus everything that decides
           what it draws, so the next render can skip it. */
        if (i < ELEMENT_MAX)
        {
            s_pe[i].x = s_lastPaint[0];
            s_pe[i].y = s_lastPaint[1];
            s_pe[i].w = (uint16_t)(s_lastPaint[2] > s_lastPaint[0] ? (uint16_t)(s_lastPaint[2] - s_lastPaint[0]) : 0);
            s_pe[i].h = (uint16_t)(s_lastPaint[3] > s_lastPaint[1] ? (uint16_t)(s_lastPaint[3] - s_lastPaint[1]) : 0);
            s_pe[i].hash = h;
        }
    }

    /* V2.17: repair what the restores erased.
       Putting the picture back under a changed element's rectangle also wipes whatever else had been drawn
       there - a 400 px floor number covers half the panel, so the caption in the upper left and the text
       below it vanished on every floor change. Every element whose glass rectangle intersects a restored one
       is painted again, in element order, and only those: an unchanged element that does not overlap is left
       untouched, so the update still costs one restore plus two or three small runs. */
    if (!full && s_nRest)
    {
        for (i = 0; i < d->count && i < ELEMENT_MAX; i++)
        {
            Element *ej = &fe;
            uint8_t  k, hit = 0;
            uint32_t hj;

            if (paintedMask & (1u << i))
                continue;                   /* painted by the loop above: the restore did not touch it */
            if (!s_pe[i].w || !s_pe[i].h)
                continue;
            for (k = 0; k < s_nRest; k++)
            {
                if (rect_hit(s_pe[i].x, s_pe[i].y, s_pe[i].w, s_pe[i].h, s_rest[k]))
                {
                    hit = 1;
                    break;
                }
            }
            if (!hit)
                continue;

            fit_element(&d->el[i], ej, fit, ox, oy);
            hj = pr_hash_el(d, i, ej, floorText, nextText);

            UART_Debug("  el ");
            UART_DebugNum(i);
            UART_Debug(" repair\r\n");

            paint_element(d, i, ej, floorText, nextText, 0);
            s_pe[i].x = s_lastPaint[0];
            s_pe[i].y = s_lastPaint[1];
            s_pe[i].w = (uint16_t)(s_lastPaint[2] > s_lastPaint[0] ? (uint16_t)(s_lastPaint[2] - s_lastPaint[0]) : 0);
            s_pe[i].h = (uint16_t)(s_lastPaint[3] > s_lastPaint[1] ? (uint16_t)(s_lastPaint[3] - s_lastPaint[1]) : 0);
            s_pe[i].hash = hj;
        }
    }

    /* Elements the new design no longer has must not stay on the glass: give the picture back under the
       rectangle each of them covered. Safe here because the picture itself did not change (full == 0). */
    if (!full)
    {
        for (i = d->count; i < s_peCount && i < ELEMENT_MAX; i++)
        {
            if (s_pe[i].w && s_pe[i].h)
            {
                bg_restore(index, d, s_pe[i].x, s_pe[i].y, s_pe[i].w, s_pe[i].h);
                painted++;
            }
        }
    }

    /* What is on the glass now, for the next render to compare against. */
    s_peCount = (uint8_t)(d->count > ELEMENT_MAX ? ELEMENT_MAX : d->count);
    s_peValid = 1;
    s_peBg    = pr_bg_key(index, d);

    /* How long this render took, and how many elements it touched: this is the number the partial repaint
       exists for, and "0 el" means the glass already matched (nothing was painted at all). */
    UART_Debug("render: ");
    UART_DebugNum((uint16_t)(msTimer - t0));
    UART_Debug(" ms, ");
    UART_DebugNum(painted);
    UART_Debug(" el\r\n");
}

