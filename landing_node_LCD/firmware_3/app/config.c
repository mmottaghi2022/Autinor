//
//  config.c -- see config.h.
//
//  The packet is one 32-bit word: 8 bits of "valid" marker plus the fields. The page lives at
//  0x0800FC00 (1 KB page, the last one of the 64 KB flash). The application starts at 0x08002000, so
//  nothing overlaps.
//
#include "config.h"

#define CFG_BASE            0x0800FC00UL
#define CFG_WORDS           256
#define CFG_VALID           0x5A

uint8_t orientation = 0;    /* V2.19: the 180-degree ROTATE, nothing else. lcd.c turns it into MADCTL ^ 0xC0
                               so it really is a rotation (V2.21 fixed the landscape case, which used to be a
                               single mirror). The landscape/portrait base used to live here (0 portrait,
                               1 landscape, +2 mirrored) and the panel then had two sources of truth - this
                               setting and the design index - which is what left a V design painted sideways
                               after a menu visit. The base now follows the design (CFG_OrientForDesign());
                               this is only the flip. 0 = as drawn. */
uint8_t protocol    = 0;
uint8_t beeponfloor = 0;
uint8_t floor_base  = 0;
uint8_t active_mode = 0;
uint8_t input_mode  = 0;

typedef union {
    struct {
        uint32_t valid      : 8;
        uint32_t orientation: 4;
        uint32_t protocol   : 4;
        uint32_t beep       : 4;
        uint32_t floor      : 8;
        uint32_t mode       : 2;
        uint32_t input      : 1;
        uint32_t            : 1;
    } f;
    /* the scene record: same page, same log, a different `valid` byte so the settings format above is untouched
       (an update must not force the operator to re-enter the settings) */
    struct {
        uint32_t valid      : 8;
        uint32_t code       : 6;
        uint32_t arrows     : 2;
        uint32_t oos        : 2;
        uint32_t            : 14;
    } s;
    /* THE GENERATION RECORD IS NOT A BITFIELD - see GEN_* below. It is defined by shifts and masks so the
       layout is a property of this source file rather than of the compiler's bitfield allocation order,
       and because it is the one record whose integrity decides whether a replayed TARGET is accepted. */
    uint32_t v;
} CfgWord;

#define CFG_VALID_SCENE     0x5B
#define CFG_VALID_GEN       0x5C

/* ---- the generation record, bit by bit ---------------------------------------------------------
 *   bits  0.. 7   marker, always CFG_VALID_GEN (0x5C)
 *   bits  8..15   generation, LOW byte
 *   bits 16..23   generation, HIGH byte
 *   bits 24..31   check byte
 *
 * Split across the two 16-bit flash half-words the STM32 programs separately:
 *   lower half-word (bits 0..15)  = marker | gen low      <- programmed LAST
 *   upper half-word (bits 16..31) = gen high | check      <- programmed FIRST
 * That order is what makes an interrupted write harmless; §2.5 of docs/stage3-discovery-and-generation.md
 * walks through it, and cfg_write_gen implements it. */
#define GEN_VALID           0x5Cu
#define GEN_WORD(g, c)      ((uint32_t)GEN_VALID                                         | \
                             ((uint32_t)((uint16_t)(g) & 0x00FFu) << 8)                   | \
                             ((uint32_t)((uint16_t)(g) >> 8) << 16)                       | \
                             ((uint32_t)(c) << 24))
#define GEN_MARK(w)         ((uint8_t)((w) & 0xFFu))
#define GEN_VALUE(w)        ((uint16_t)(((w) >> 8) & 0xFFFFu))
#define GEN_CHK(w)          ((uint8_t)((w) >> 24))

/* The check byte: covers both bytes of the value and folds in the record marker, so a word that is not a
   generation record cannot pass by accident.
 *
 * 0xFF IS THE ERASED VALUE. The check byte lives in the half-word that is programmed FIRST, so "upper half
 * never programmed" leaves chk = 0xFF; a generation whose own xor happens to be 0xFF would then match a
 * record that was never written. Mapping 0xFF to 0xFE (writer and loader use this same function) makes
 * that state unmatchable by construction, at the cost of folding exactly two check values together. */
static uint8_t gen_chk(uint16_t gen)
{
    uint8_t c = (uint8_t)(((uint8_t)(gen & 0xFFu)) ^ ((uint8_t)(gen >> 8)) ^ GEN_VALID);

    return (c == 0xFFu) ? 0xFEu : c;
}

static uint8_t  s_sceneCode, s_sceneArrows, s_sceneOos;
static uint8_t  s_sceneValid;                  /* a scene record was found at load / has been written   */
static uint32_t s_sceneSavedMs;                /* when the last scene record was written                */
static uint16_t s_otaGen;                      /* V3.1: highest generation accepted (0 = none)         */
static uint8_t  s_otaGenValid;

/* V2.19: the ONE place the panel geometry is decided, so the menu, the renderer and the boot path cannot
   disagree. lcd.c's LCD_Orientation() numbering: 0 = portrait 480x854, 1 = landscape 854x480, +2 = the same
   frame turned 180 degrees. The design index carries the mount (the four designs are the H/V pairs the
   designer builds: 0 and 2 landscape, 1 and 3 portrait) and `orientation` carries only the flip. */
uint8_t CFG_OrientForDesign(uint8_t design)
{
    uint8_t base = (uint8_t)((design == 1 || design == 3) ? 0 : 1);
    return (uint8_t)(base | (orientation ? 2 : 0));
}

static void cfg_defaults(void)
{
    orientation = 0;                      /* V2.19: no 180-degree flip - the design decides the geometry */
    protocol    = 0;
    beeponfloor = 0;
    floor_base  = 0;
    active_mode = 0;
    input_mode  = 0;
}

void CFG_Load(void)
{
    const CfgWord *p = (const CfgWord *)CFG_BASE;
    CfgWord best;
    uint32_t i;

    best.v = 0xFFFFFFFFUL;
    for (i = 0; i < CFG_WORDS; i++)
    {
        if (p[i].f.valid == CFG_VALID)
            best = p[i];
    }

    /* The scene record is scanned before the early return below: a node whose settings were never saved must
       still restore the floor / out-of-service it was showing. */
    {
        CfgWord sc;

        sc.v = 0xFFFFFFFFUL;
        for (i = 0; i < CFG_WORDS; i++)
        {
            if (p[i].s.valid == CFG_VALID_SCENE)
                sc = p[i];
        }
        if (sc.s.valid == CFG_VALID_SCENE)
        {
            s_sceneCode   = (uint8_t)sc.s.code;
            s_sceneArrows = (uint8_t)sc.s.arrows;
            s_sceneOos    = (uint8_t)sc.s.oos;
            s_sceneValid  = 1;
        }
    }

    /* V3.1: the generation record, for the same reason - it is read even when the settings were never
       saved. A node that has only ever been targeted keeps its replay window across a power cut.
       V3.2: read with the GEN_* masks, and a record that fails the check is skipped rather than repaired -
       the last GOOD record still stands, so the window can only ever be older than the truth, never newer,
       and a torn write is not a generation. */
    {
        uint32_t bestGen = 0xFFFFFFFFUL;

        for (i = 0; i < CFG_WORDS; i++)
        {
            uint32_t w = p[i].v;
            uint16_t g;

            if (GEN_MARK(w) != GEN_VALID)
                continue;                                   /* not a generation record            */
            g = GEN_VALUE(w);
            if (g == 0)
                continue;                                   /* 0 = "never targeted"               */
            if (GEN_CHK(w) != gen_chk(g))
                continue;                                   /* torn or damaged: ignore this one   */
            bestGen = w;                                    /* later records win: it is a log     */
        }
        if (bestGen != 0xFFFFFFFFUL)
        {
            s_otaGen      = GEN_VALUE(bestGen);
            s_otaGenValid = 1;
        }
    }

    if (best.f.valid != CFG_VALID)
    {
        cfg_defaults();
        return;
    }
    orientation = (uint8_t)(((uint8_t)best.f.orientation >> 1) & 1);   /* V2.19: the stored 0..3 was
                                                        * "0 portrait, 1 landscape, +2 mirrored". Only the
                                                        * mirrored bit survives: the base now follows the
                                                        * design, so an installer who had "landscape" saved
                                                        * keeps the same way up and one who had
                                                        * "landscape mirrored" keeps his 180 degrees. */
    protocol    = (uint8_t)best.f.protocol;
    beeponfloor = (uint8_t)best.f.beep;
    floor_base  = (uint8_t)best.f.floor;
    active_mode = (uint8_t)best.f.mode;
    input_mode  = (uint8_t)best.f.input;
    if (active_mode > 3)
        active_mode = 0;
}

static int cfg_program(uint32_t addr, uint32_t v)
{
    FLASH->CR |= FLASH_CR_PG;
    *(volatile uint16_t *)addr       = (uint16_t)(v & 0xFFFF);
    while (FLASH->SR & FLASH_SR_BSY) { }
    *(volatile uint16_t *)(addr + 2) = (uint16_t)(v >> 16);
    while (FLASH->SR & FLASH_SR_BSY) { }
    FLASH->CR &= ~FLASH_CR_PG;
    return ((*(volatile uint32_t *)addr) == v) ? 0 : -1;
}

static int cfg_erase_page(uint32_t addr)
{
    FLASH->CR |= FLASH_CR_PER;
    FLASH->AR  = addr;
    FLASH->CR |= FLASH_CR_STRT;
    while (FLASH->SR & FLASH_SR_BSY) { }
    FLASH->CR &= ~(FLASH_CR_PER | FLASH_CR_STRT);
    return (*(volatile uint32_t *)addr == 0xFFFFFFFFUL) ? 0 : -1;
}

/* ---- the log, as one primitive ---------------------------------------------------------------------
 * The page is a log of 32-bit records appended at the first erased word. Three record types share it
 * (settings 0x5A, scene 0x5B, generation 0x5C), each with its own `valid` byte, so a format can change
 * without disturbing the other two. Factored out in V3.1 because the generation record made "the page is
 * full" reachable from three callers, and an erase takes the OTHER records with it: whichever caller
 * triggers it has to put back what is not its own, or a full page silently costs the node its floor
 * display or its replay window. */
static int cfg_free_slot(void)
{
    const uint32_t *p = (const uint32_t *)CFG_BASE;
    uint32_t i;

    for (i = 0; i < CFG_WORDS; i++)
        if (p[i] == 0xFFFFFFFFUL)
            return (int)i;
    return -1;
}

static int cfg_write_new(int slot, uint32_t v)
{
    __disable_irq();
    IWDG->KR = 0xAAAA;
    FLASH->KEYR = 0x45670123UL;
    FLASH->KEYR = 0xCDEF89ABUL;
    if (cfg_program(CFG_BASE + (uint32_t)slot * 4UL, v) != 0)
    {
        FLASH->CR |= FLASH_CR_LOCK;
        __enable_irq();
        return -1;
    }
    FLASH->CR |= FLASH_CR_LOCK;
    __enable_irq();
    return 0;
}

static CfgWord scene_record(void)
{
    CfgWord w;

    w.v = 0;
    w.s.valid  = CFG_VALID_SCENE;
    w.s.code   = (uint32_t)(s_sceneCode & 0x3F);
    w.s.arrows = (uint32_t)(s_sceneArrows & 0x03);
    w.s.oos    = 0;                          /* V2.6: not persisted - see CFG_GetScene() */
    return w;
}

static uint32_t gen_record(uint16_t gen)
{
    return GEN_WORD(gen, gen_chk(gen));
}

/* V3.2: write the generation record UPPER HALF-WORD FIRST.
 *
 * A generation record becomes recognisable through its `valid` byte, and `valid` lives in the LOW half-word.
 * Programming low-then-high (what cfg_program does, and what the settings record wants) means a power cut
 * between the two leaves `valid` = 0x5C already programmed with the upper half still erased: a record that
 * loads as a generation of 0xFFxx . Writing the upper half first removes that window entirely -
 *
 *      cut before the high half        -> the word is still erased, nothing is recognised
 *      cut between high and low        -> `valid` is still 0xFF, nothing is recognised
 *      both halves written             -> complete record, and cfg_program() verifies it by read-back
 *
 * The check byte is the second line of defence, for a programming glitch rather than a power cut. */
static int cfg_write_gen(int slot, uint32_t v)
{
    uint32_t addr = CFG_BASE + (uint32_t)slot * 4UL;
    int rc;

    __disable_irq();
    IWDG->KR = 0xAAAA;
    FLASH->KEYR = 0x45670123UL;
    FLASH->KEYR = 0xCDEF89ABUL;

    FLASH->CR |= FLASH_CR_PG;
    *(volatile uint16_t *)(addr + 2) = (uint16_t)(v >> 16);
    while (FLASH->SR & FLASH_SR_BSY) { }
    *(volatile uint16_t *)addr       = (uint16_t)(v & 0xFFFF);
    while (FLASH->SR & FLASH_SR_BSY) { }
    FLASH->CR &= ~FLASH_CR_PG;

    if (*(volatile uint32_t *)addr == v)
    {
        rc = 0;                                        /* read-back is the verification      */
    }
    else
    {
        /* The record did not take. POISON THE MARKER, so that a half-programmed word cannot be read back as
           a generation on the next boot. Programming only clears bits and 0x0000 is reachable from anything,
           so writing zero into the lower half-word always leaves marker 0x00 (never 0x5C) - the record is
           dead, and dead is the correct state for something that was not verified.
           This is the only place in this file that deliberately makes a record unusable, and it is why an
           interruption that the CPU survived cannot become a window. A power CUT never reaches here (the
           marker write is the step that follows, so the marker is still erased), which is the other half of
           the argument - see docs/stage3-discovery-and-generation.md §2.5. */
        FLASH->CR |= FLASH_CR_PG;
        *(volatile uint16_t *)addr = 0x0000;
        while (FLASH->SR & FLASH_SR_BSY) { }
        FLASH->CR &= ~FLASH_CR_PG;
        rc = -1;
    }

    FLASH->CR |= FLASH_CR_LOCK;
    __enable_irq();
    return rc;
}

static int scene_write_next(void)
{
    int slot = cfg_free_slot();
    return (slot < 0) ? -1 : cfg_write_new(slot, scene_record().v);
}

static int gen_write_next(uint16_t gen)
{
    int slot = cfg_free_slot();
    return (slot < 0) ? -1 : cfg_write_gen(slot, gen_record(gen));
}

int CFG_Save(void)
{
    CfgWord w;
    uint32_t *p = (uint32_t *)CFG_BASE;
    uint32_t i;
    int slot = -1;

    w.v = 0;
    w.f.valid       = CFG_VALID;
    w.f.orientation = orientation;
    w.f.protocol    = protocol;
    w.f.beep        = beeponfloor;
    w.f.floor       = floor_base;
    w.f.mode        = active_mode;
    w.f.input       = input_mode;

    for (i = 0; i < CFG_WORDS; i++)
    {
        if (p[i] == 0xFFFFFFFFUL)
        {
            slot = (int)i;
            break;
        }
    }

    __disable_irq();
    IWDG->KR = 0xAAAA;
    FLASH->KEYR = 0x45670123UL;
    FLASH->KEYR = 0xCDEF89ABUL;

    if (slot < 0)
    {
        if (cfg_erase_page(CFG_BASE) != 0) { FLASH->CR |= FLASH_CR_LOCK; __enable_irq(); return -1; }
        slot = 0;
    }
    if (cfg_program(CFG_BASE + (uint32_t)slot * 4UL, w.v) != 0)
    {
        FLASH->CR |= FLASH_CR_LOCK;
        __enable_irq();
        return -1;
    }

    FLASH->CR |= FLASH_CR_LOCK;
    __enable_irq();
    return 0;
}

// ------------------------------------------------------------------ scene ---
// Why this exists: the controller sends 0x010 only when the landing state CHANGES. A node that restarts has
// received nothing, so without a persisted scene it paints its default screen and stays there until somebody
// presses a button - "the value was on the glass before the restart and gone after it".
//
// V2.6: the FLOOR (code + arrows) is persisted, the OUT-OF-SERVICE flag is not. OOS describes the link,
// not the landing: a node that rebooted while the controller was sending 50 used to come back and claim
// "out of service" forever, even with the bus unplugged, which is worse than showing the last floor until
// the next frame (the controller repeats 0x010 about once a second). So oos is written as 0 and read as 0.
uint8_t CFG_GetScene(uint8_t *code, uint8_t *arrows, uint8_t *oos)
{
    if (!s_sceneValid)
        return 0;
    if (code)   *code   = s_sceneCode;
    if (arrows) *arrows = s_sceneArrows;
    if (oos)    *oos    = 0;                 // V2.6: never restored, see above
    return 1;
}

/* Append one scene record. When the page is full it must be erased, and that also wipes the settings and
   generation records, so CFG_Save() rewrites the settings first and the generation is put back here: a
   scene write can never cost the operator their setup, and it can never reopen the replay window either. */
static int scene_append(void)
{
    if (cfg_free_slot() < 0)
    {
        if (CFG_Save() != 0)                 /* erases the page and writes the settings record back */
            return -1;
        if (s_otaGenValid && gen_write_next(s_otaGen) != 0)
            return -1;
        if (cfg_free_slot() < 0)
            return -1;
    }
    return scene_write_next();
}

/* Called for every 0x010 frame. The floor number is written at most every 30 minutes, because the page is
   erased when it fills and the endurance is 10 000 cycles - persisting a frame per second would wear it out
   in days. V2.6: an OOS change no longer forces a write either, because oos is no longer persisted (a
   reboot must not resurrect "out of service"; see CFG_GetScene). */
void CFG_SetScene(uint8_t code, uint8_t arrows, uint8_t oos)
{
    uint8_t first      = (uint8_t)(!s_sceneValid);
    uint8_t floorMoved = (uint8_t)((code & 0x3F) != s_sceneCode || (arrows & 0x03) != s_sceneArrows);
    uint8_t due        = (uint8_t)(first || ((uint32_t)(msTimer - s_sceneSavedMs) > (30UL * 60UL * 1000UL)));

    s_sceneCode   = (uint8_t)(code & 0x3F);
    s_sceneArrows = (uint8_t)(arrows & 0x03);
    s_sceneOos    = (uint8_t)(oos & 0x03);   /* kept for the live scene, not written to flash */

    if (!(first || (floorMoved && due)))
        return;

    if (scene_append() == 0)
    {
        s_sceneValid   = 1;
        s_sceneSavedMs = msTimer;
    }
}

// -------------------------------------------------------------- generation ---
// V3.1: see config.h and gen.h. A third record type in the same log, appended once per confirmed session.
//
// Why persist at all: the generation is the only thing that makes a REPLAYED TARGET frame harmless. Kept in
// RAM (V3.0), a power cut reset the window to 0 and any non-zero generation looked newer, so a TARGET that
// had been captured two days earlier would open a session on the fresh boot. With the value in flash the
// window survives the reboot and the old TARGET is refused exactly as it was before the reboot.
//
// Cost: one 32-bit record per confirmed session, in a log that is erased only when it fills (256 records),
// i.e. the same wear model as the scene record that has been in production since V2.6 - and this one is
// written once per transfer rather than once per 30 minutes.
uint16_t CFG_GenGet(void)
{
    return s_otaGenValid ? s_otaGen : 0;
}

/* V3.2: the RAM copy is only advanced AFTER the record is on the page and has read back correctly. That is
 * what lets PROTO_ServiceSession() promise "a session is open only if its generation is persisted": if this
 * returns -1, nothing in this function has changed, so the accepted window still holds the PREVIOUS value and
 * a retry with the same generation is still a legitimate advance. */
int CFG_SetGen(uint16_t gen)
{
    int slot;

    if (gen == 0)
        return -1;                            /* 0 = "never targeted", never a record                */
    if (s_otaGenValid && s_otaGen == gen)
        return 0;                             /* already the newest: do not wear the page for it     */

    slot = cfg_free_slot();
    if (slot < 0)
    {
        /* The page is full: CFG_Save() erases it and writes the settings record back, which also takes
           the scene record - put it back, or the node returns on its default screen after the next
           reboot. (The generation itself is what we are about to write.) */
        if (CFG_Save() != 0)
            return -1;
        if (s_sceneValid && scene_write_next() != 0)
            return -1;
        if (cfg_free_slot() < 0)
            return -1;
    }

    if (gen_write_next(gen) != 0)
        return -1;                            /* RAM untouched: the old window still stands          */

    s_otaGen      = gen;
    s_otaGenValid = 1;
    return 0;
}


