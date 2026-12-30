//
//  font.c -- see font.h.
//
//  FNT1 on the wire (Lcd_node_gui index.html fontObject):
//      "FNT1" u8 slot u8 cellW u8 cellH u8 bpp u16 count
//      count x u8 code            (sorted, sparse - only the glyphs the design needs)
//      count x glyph              (rowBytes = ceil(cw/8) bytes per row, MSB first, cellH rows)
//
//  V5.0 FNT3 - the same object plus ONE ADVANCE PER GLYPH:
//      "FNT3" u8 slot u16 cw u16 ch u8 bpp u16 count     (the 12-byte FNT2 header)
//      count x u8 code
//      count x u8 advance         NEW: 1..cw, the pen distance of that glyph
//      count x glyph              (cw wide - the glyph is rasterised at its OWN origin, no centring)
//  Why: FNT1/FNT2 have ONE cw for the whole slot (the widest ink + 2) and draw_text advanced by it, so a
//  narrow '1' carried the slack of the widest glyph of the slot (the 'G' of "GF") on both sides and "10"
//  read as "1 0". With the table the pen moves by the glyph's own width and text_w sums it, so a run is
//  measured and centred by what it really covers.
//
#include "font.h"
#include "store.h"
#include "lcd.h"
#include "uart.h"

static FontMeta s_font[FONT_SLOTS];

/* ONE code table, for whichever slot is being drawn. Holding one per slot would cost 8 x 128 B = 1 KB of
   a 20 KB part; a text element never changes slot in the middle of a string, so a repaint pays one NAND
   page read per text element (about 29 ms) instead. -1 = no table loaded. */
static uint8_t s_codes[FONT_CODES_MAX];
/* V5.0: the per-glyph advance table of the slot being drawn (FNT3 only). Loaded with the code table, one
   slot at a time - the same 128-byte cost the code table already pays. */
static uint8_t s_adv[FONT_CODES_MAX];
static int8_t  s_codesSlot = -1;

/* Make sure the code table of `slot` is the one in s_codes. Layout and menu call it once per text so the
   read happens where it is expected, but every glyph asks again (a no-op when nothing changed) - a glyph
   drawn from the wrong table is a wrong character, not a cosmetic problem. */
int FONT_Prepare(uint8_t slot)
{
    FontMeta *m;

    if (slot >= FONT_SLOTS)
        return -1;
    if (s_codesSlot == (int8_t)slot)
        return 0;
    m = &s_font[slot];
    if (!m->valid || m->count == 0 || m->count > FONT_CODES_MAX)
        return -1;
    /* V2.12: the code table sits just before the glyphs, whatever the header length is - FNT1 puts it at 10,
       FNT2 at 12. dataOff - count is that offset in both cases, so no extra field is needed.
       V5.0: an FNT3 keeps its advance table between the codes and the glyphs, so the CODE table moves back
       by `count` more (dataOff - 2*count) and the ADVANCES sit at dataOff - count. The offset has to be
       header-dependent, otherwise every glyph index would be looked up in the advance table. */
    if (STORE_ObjRead(STORE_FONT, slot,
                      (uint32_t)(m->dataOff - (m->hdr == 3 ? (uint32_t)m->count * 2u : (uint32_t)m->count)),
                      s_codes, m->count) != 0)
        return -1;
    if (m->hdr == 3 &&
        STORE_ObjRead(STORE_FONT, slot, (uint32_t)(m->dataOff - m->count), s_adv, m->count) != 0)
        return -1;
    s_codesSlot = (int8_t)slot;
    return 0;
}

void FONT_Load(uint8_t slot)
{
    uint8_t  hdr[12];
    FontMeta *m;

    if (slot >= FONT_SLOTS)
        return;
    m = &s_font[slot];
    m->valid = 0;
    if (s_codesSlot == (int8_t)slot)
        s_codesSlot = -1;               /* the object may have been replaced */

    if (STORE_ObjRead(STORE_FONT, slot, 0, hdr, sizeof(hdr)) != 0)
        return;
    if (hdr[0] != 'F' || hdr[1] != 'N' || hdr[2] != 'T')
        return;

    /* V2.12: FNT2 is the same object with 16-bit cell dimensions, so a 400 px floor number is stored as 400
       rows instead of being a 100-row bitmap blown up x4 - which is what made the digits blocky on the glass
       while the designer's preview (vector text) looked sharp. FNT1 still loads unchanged: its u8 cw/ch are
       the same two fields, one byte narrower each, so a pack built before V2.12 keeps working. */
    m->slot = hdr[4];
    if (hdr[3] == '2' || hdr[3] == '3')        /* V5.0: FNT3 = the FNT2 header + count x u8 advance */
    {
        m->hdr     = (uint8_t)(hdr[3] == '3' ? 3 : 2);
        m->cw      = (uint16_t)(hdr[5] | ((uint16_t)hdr[6] << 8));
        m->ch      = (uint16_t)(hdr[7] | ((uint16_t)hdr[8] << 8));
        m->bpp     = hdr[9];
        m->count   = (uint16_t)(hdr[10] | ((uint16_t)hdr[11] << 8));
        m->dataOff = (uint16_t)(12 + m->count + (m->hdr == 3 ? m->count : 0));
    }
    else
    {
        m->hdr     = 1;
        m->cw      = hdr[5];
        m->ch      = hdr[6];
        m->bpp     = hdr[7];
        m->count   = (uint16_t)(hdr[8] | ((uint16_t)hdr[9] << 8));
        m->dataOff = (uint16_t)(10 + m->count);
    }
    if (!m->cw || !m->ch || m->count == 0 || m->count > FONT_CODES_MAX)
        return;
    /* V5.0: the advance table is one byte per glyph, so an FNT3 can only describe a cell up to 255 px wide.
       A wider slot is written as FNT2 by the designer (advance = cw) - a malformed FNT3 is refused here. */
    if (m->hdr == 3 && m->cw > 255)
        return;

    /* The code table is NOT read here (FONT_Prepare does it when the slot is first drawn) - only its position
       matters, and FONT_Prepare derives it as dataOff - count. Reading the bitmaps from count+2 gave every
       glyph the two bytes belonging to the NEXT glyph: the matrix shifted two rows up and the last two rows
       of every glyph were lost. */
    m->glyphBytes = (uint16_t)((((uint16_t)m->cw + 7) / 8) * m->ch);
    if (!m->glyphBytes)
        return;
    m->valid      = 1;

    /* A valid FNT1 for slot 0 with a partial charset would break the menu silently. The designer sends the
       full printable ASCII there (index.html charset()), so say so once on the console instead. */
    if (slot == 0 && m->count < 94)
        UART_Debug("font: slot 0 carries fewer than 94 codes - the menu may miss glyphs\r\n");
}

FontMeta *FONT_Meta(uint8_t slot)
{
    if (slot >= FONT_SLOTS)
        return 0;
    return &s_font[slot];
}

/* Every slot, in slot order. The callers used to name slots 0, 1 and 2 by hand, which is exactly how the
   node ended up unable to hold more than three fonts. */
void FONT_LoadAll(void)
{
    uint8_t s;
    for (s = 0; s < FONT_SLOTS; s++)
        FONT_Load(s);
}

static int font_index(uint8_t slot, char c)
{
    FontMeta *m = &s_font[slot];
    uint16_t i;

    if (FONT_Prepare(slot) != 0)
        return -1;
    for (i = 0; i < m->count; i++)
        if (s_codes[i] == (uint8_t)c)
            return (int)i;
    return -1;
}

/* Cheap glyph-presence test (one scan of the code table FONT_Prepare already holds). layout.c uses it to
   decide whether a text is drawable at all BEFORE it paints the element's background box: a text whose
   font was missing or renumbered used to leave a solid coloured rectangle on the glass. */
uint8_t FONT_HasGlyph(uint8_t slot, char c)
{
    if (slot >= FONT_SLOTS || !s_font[slot].valid)
        return 0;
    return (uint8_t)(font_index(slot, c) >= 0);
}

/* V5.0: how far the pen moves for ONE glyph, in pixels at scale 1. An FNT3 carries the glyph's own advance
   (the width the typeface gives it, so '1' is not padded to the width of a 'G'); FNT1/FNT2 have only the
   single cell, so the advance IS `cw` - byte for byte what the node did before, which is why an old pack
   draws unchanged. 0 = the slot has no such glyph (FNT3); callers fall back to `cw` like the old code. */
uint16_t FONT_Advance(uint8_t slot, char c)
{
    FontMeta *m = FONT_Meta(slot);
    int idx;

    if (!m || !m->valid)
        return 0;
    if (m->hdr != 3)
        return m->cw;                       /* no table: one cell for every glyph */
    idx = font_index(slot, c);
    if (idx < 0)
        return 0;
    if (s_adv[idx] == 0 || s_adv[idx] > m->cw)
        return m->cw;                       /* a damaged entry: fall back to the cell */
    return (uint16_t)s_adv[idx];
}

uint16_t FONT_TextWidth(uint8_t slot, const char *s, uint8_t scale)
{
    FontMeta *m = FONT_Meta(slot);
    uint16_t w = 0;
    uint16_t a;

    if (!m || !m->valid || !s)
        return 0;
    if (!scale)
        scale = 1;
    /* V5.0: the run is the SUM OF THE GLYPH ADVANCES (FNT3). On FNT1/FNT2 FONT_Advance() is `cw` for every
       character, so this is exactly the n x cw it computed before - the centring of an old pack is
       unchanged, to the pixel. */
    while (*s)
    {
        a = FONT_Advance(slot, *s++);
        if (!a)
            a = m->cw;                      /* not in the slot: one cell, as before */
        w = (uint16_t)(w + a * scale);
    }
    return w;
}

/* V2.12: a full-resolution cell no longer fits in RAM (a 300x480 glyph is 18 KB), so the glyph is read from
   NAND a few ROWS at a time instead of whole. A NAND read costs the same ~1.4 ms whatever its length, so the
   buffer is filled as full as the biggest row allows: 512 B holds 17 rows of a 29-byte row, i.e. a 400-row
   digit costs ~24 reads (~34 ms) instead of 400. The old 1536-byte whole-glyph buffer is gone: RAM goes DOWN. */
#define FONT_ROWBUF 512
static uint8_t s_rows[FONT_ROWBUF];

/* V5.0: `fg` / `bg` are 24-bit colour words (0x00BBGGRR), COL_NONE = nothing behind the glyph. They were
   palette indices mapped here with PAL_Color(), which is what capped an element's colour at six values. */
uint8_t FONT_DrawChar(uint8_t slot, uint16_t x, uint16_t y, char c,
                      uint32_t fg, uint32_t bg, uint8_t scale)
{
    FontMeta *m = FONT_Meta(slot);
    int      idx;
    uint16_t rowBytes, rowsPer, row, done, r, col;
    uint32_t fgc, bgc;
    uint8_t  sy, sx;
    const uint8_t *rp;

    if (!m || !m->valid)
        return 0;
    idx = font_index(slot, c);
    if (idx < 0)
        return 0;
    rowBytes = (uint16_t)((m->cw + 7) / 8);
    if (!rowBytes || rowBytes > FONT_ROWBUF)
        return 0;
    rowsPer = (uint16_t)(FONT_ROWBUF / rowBytes);
    if (!scale)
        scale = 1;
    fgc = fg;                        /* V5.0: the caller passes the colour word already */
    bgc = bg;

    /* Opaque cell: one window for the whole cell, then the pixels left to right, top to bottom. The window
       is the only difference to the transparent case, so both walk the same rows. */
    if (bg != COL_NONE)
        LCD_Window(x, y, (uint16_t)(m->cw * scale), (uint16_t)(m->ch * scale));

    for (row = 0; row < m->ch; row = (uint16_t)(row + done))
    {
        done = (uint16_t)(m->ch - row);
        if (done > rowsPer)
            done = rowsPer;
        if (STORE_ObjRead(STORE_FONT, slot,
                          (uint32_t)m->dataOff + (uint32_t)idx * m->glyphBytes + (uint32_t)row * rowBytes,
                          s_rows, (uint16_t)(done * rowBytes)) != 0)
            return 0;
        /* This loop used to have no watchdog feed at all, and with a 96x128 raster one glyph was 12 288
           pixels - longer than the 1 s IWDG period on the bit-banged bus, so the node reset in the middle of
           the floor number. One feed per NAND read is a single register write. */
        IWDG->KR = 0xAAAA;

        for (r = 0; r < done; r++)
        {
            rp = &s_rows[r * rowBytes];

            if (bg != COL_NONE)
            {
                for (sy = 0; sy < scale; sy++)
                {
                    for (col = 0; col < m->cw; col++)
                    {
                        uint8_t on = (uint8_t)((rp[col >> 3] >> (7 - (col & 7))) & 1);
                        for (sx = 0; sx < scale; sx++)
                            LCD_PIXEL_INLINE(on ? fgc : bgc);
                    }
                }
                continue;
            }

            /* Transparent cell: leave the background alone, and coalesce each run of lit pixels into one
               window - a window per lit pixel is a full 0x2A/0x2B/0x2C sequence each time, which is what made
               a 32x32 glyph at scale 8 take several seconds and reset the node. */
            col = 0;
            while (col < m->cw)
            {
                uint16_t start, run;

                for (;;)
                {
                    if (col >= m->cw)
                        break;
                    if ((rp[col >> 3] >> (7 - (col & 7))) & 1)
                        break;
                    col++;
                }
                start = col;
                for (;;)
                {
                    if (col >= m->cw)
                        break;
                    if (!((rp[col >> 3] >> (7 - (col & 7))) & 1))
                        break;
                    col++;
                }
                run = (uint16_t)(col - start);
                if (!run)
                    continue;

                LCD_Window((uint16_t)(x + start * scale), (uint16_t)(y + (uint16_t)(row + r) * scale),
                           (uint16_t)(run * scale), scale);
                for (sy = 0; sy < scale; sy++)
                {
                    uint16_t px;
                    for (px = 0; px < (uint16_t)(run * scale); px++)
                        LCD_PIXEL_INLINE(fgc);
                }
            }
        }
    }
    return 1;
}
