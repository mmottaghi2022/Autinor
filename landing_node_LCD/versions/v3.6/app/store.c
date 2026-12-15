//
//  store.c -- see store.h.
//
//  Layout on the NAND:
//      page 0        directory copy A      (block 0 page 0)
//      page 64       directory copy B      (block 1 page 0)
//      block 2..     object data, allocated forward
//
//  The directory holds one 20-byte entry per stored object. Committing flips to the other copy, so a
//  power cut can destroy at most the copy being written, never both.
//
#include "store.h"
#include "nand.h"
#include "crc32.h"
#include "uart.h"
#include "disk.h"               /* V2.26: DISK_FIRST_BLOCK - the store must never walk into the FAT volume */
#include <string.h>

#define DIR_MAGIC       0x32444952UL        /* "RID2"                                   */
#define ENT_MAX         24
#define SLOT_USED       0xA5
#define DIR_A_PAGE      0
#define DIR_B_PAGE      (NAND_PAGES_PER_BLK)
#define DATA_FIRST_PG   (2 * NAND_PAGES_PER_BLK)

/* V2.26: the END of the object area. The log is append-only and disk.c owns the blocks from
   DISK_FIRST_BLOCK up (BG0.BIN..BG3.BIN and the FAT that describes them), so the store has to stop at
   that boundary. It did not, and this is what it cost: after enough re-uploads the allocator reached the
   volume, erased its metadata and wrote objects over it, and - worse - an entry whose pages had been
   reused was still in the directory, so the node served somebody else's bytes for it. The read on the
   glass looked like this: BGD1 slot 0 held "KDSM\x01\xFF\xFF\xFF\x00\x02" (FAT debris, not a picture),
   pr_bg_has() rejected it as it should, and the panel was filled with the flat design colour - a black
   background with no error printed anywhere. Measured on COM5, 2026-11-22. */
#define DATA_LAST_PG    ((uint32_t)DISK_FIRST_BLOCK * NAND_PAGES_PER_BLK)

typedef struct {
    uint8_t  used;
    uint8_t  kind;
    uint8_t  index;
    uint8_t  rsv;
    uint32_t startPage;
    uint32_t pages;
    uint32_t len;
    uint32_t crc;
} DirEnt;

typedef struct {
    uint32_t magic;
    uint32_t seq;
    uint32_t nextPage;
    uint16_t count;
    uint16_t rsv;
    DirEnt   ent[ENT_MAX];
    uint32_t crc;
} Directory;

static Directory s_dir;
static uint8_t   s_slot;              /* 0 = A live, 1 = B live   */
static int       s_ready;

/* ---- diagnostics -------------------------------------------------------
 * The store is the only thing between a successful upload and a blank panel, and until now it was a
 * black box: the host was told "committed" and the node later behaved as if nothing had been stored.
 * These few bytes make it observable through STORE_DbgPrint() (one text line on the debug UART).
 *   s_dbgAok/Bok  : did directory copy A / B pass magic+CRC at the last dir_load()?
 *   s_dbgAseq/Bseq: its sequence number (which copy won)
 *   s_dbgCmCode   : last dir_commit(): 0 ok, 1 erase refused, 2 write refused, 3 read-back refused,
 *                   4 read-back differs, 0xFF never committed
 *   s_dbgCmDiff   : first differing byte offset of that read-back, -1 = none
 */
static uint8_t   s_dbgAok, s_dbgBok;
static uint32_t  s_dbgAseq, s_dbgBseq;
static uint8_t   s_dbgCmCode = 0xFF;
static uint32_t  s_dbgCmSeq;
static int16_t   s_dbgCmDiff = -1;
/* V2.28: bit i = BGD1 slot i is a picture the renderer can paint - filled by STORE_PackCheck() */
static uint8_t   s_picMask;

/* V3.6 SAFETY (R1): the object pages of BOTH directory generations are protected.
 *
 * The two copies do not have to hold the same entry set: after STORE_End commits copy B, copy A still
 * describes the previous generation (with a lower seq). After a power cut dir_load() picks the valid copy with
 * the higher seq, so normally the newest - but the older one is what a damaged newer copy falls back to, and
 * during a failed commit the copy being written may end up holding either nothing or the complete new record.
 * Anything that could still be selected during recovery must therefore not be erased.
 *
 * What the allocator needs from a generation is NOT the record, only the page ranges it names. Keeping the
 * ranges instead of a second 500-byte Directory record is what makes this fit: the build already used 86 % of
 * the 20 KB of RAM, so two extra records (-1 KB) plus a 500-byte rollback frame in STORE_End() was not
 * acceptable on an STM32F103R8T6. Two 106-byte sets cost 212 B and no stack at all.
 *
 *     s_genLive  ranges of the generation s_dir came from (the copy that is live now)
 *     s_genOld   ranges named by the OTHER copy, while that copy can still be selected     -> s_oldOk
 *     g->full    the set overflowed: we can no longer enumerate what must be protected, so nothing is handed
 *                out until the next successful commit (fail-safe, never under-reserves)
 *
 * A range is 4 bytes because the whole object area fits in 16 bits: startPage <= 32767 and pages <= 32640. */
typedef struct { uint16_t start; uint16_t pages; } BusyRange;
#define BUSY_MAX  (ENT_MAX + 2)        /* a generation differs from the previous one by at most one entry */
typedef struct { uint8_t n; uint8_t full; BusyRange r[BUSY_MAX]; } BusySet;

static BusySet   s_genA, s_genB;
static BusySet  *s_genLive = &s_genA;  /* ranges of the generation in s_dir                       */
static BusySet  *s_genOld  = &s_genB;  /* ranges of the other copy while it is still selectable    */
static uint8_t   s_oldOk;              /* 1 = s_genOld describes a copy recovery could still pick  */

/* upload session */
static uint8_t   s_upOn;
static uint8_t   s_upKind, s_upIdx;
static uint32_t  s_upLen, s_upCrc, s_upCrcRun;
static uint32_t  s_upStart, s_upPages, s_upWritten;
static uint8_t   s_upBuf[NAND_PAGE_SIZE];
static uint16_t  s_upFill;
/* V2.14: set when a page program is refused. The store is an append-only log (nextPage only ever grows,
   store.c never wraps and never looks at a bad-block marker), so after enough 1.2 MB pictures it walks into
   an area that will not program: the object dies with "NAK 1" while every small object keeps committing.
   One refused page is taken as "this region is unusable" and the NEXT upload restarts at the first data
   block, where the pages are known good. */
static uint8_t   s_needWrap;

/* ---- V3.6 R6: INCREMENTAL PREPARATION ------------------------------------------------------------
 *
 * THE DEFECT THIS REMOVES. STORE_Begin() used to erase every block the object needs before returning
 * (`for (b = 0; b < blocks; b++) NAND_EraseBlock(...)`). It is called from the FIRST DATA frame, i.e.
 * from inside a CAN frame handler (proto.c OP_DATA), so the node stopped servicing the bus for
 * blocks x 1.7-3.5 ms - 26.3 ms for a ten-block 1.2 MB background - while the host kept streaming.
 * The 31-slot receive ring covers 6.9 ms nominal / 8.1 ms worst at 500 kbit/s, so the overflow was
 * arithmetic, not bad luck: about 87 DATA frames were dropped for that object alone.
 *
 * THE FIX. STORE_Begin() now only *plans*: validate, alloc_run(), record how many blocks the plan owns
 * and how many are done, and return. The erasing is done by STORE_Tick(), which erases AT MOST ONE
 * BLOCK PER CALL and is called from exactly one place - PROTO_PollCan(), after the frame drain - so
 * every loop that receives frames also advances the plan, and no single pass blocks the bus for more
 * than one erase.
 *
 * WHY THE FIRST DATA PAYLOAD IS NEVER LOST. The 2 KB page buffer (s_upBuf) holds 341 DATA frames
 * (2048/6) = 76 ms of host time at 500 kbit/s, and DATA is accepted into it while UP_PREP runs. With
 * one erase per pass, the plan needs `blocks` passes; even in the pathological case where the ring is
 * full at every pass (31 frames = 186 B per pass) the buffer cannot fill before 11 passes have run, so
 * any object of up to 11 blocks (1.44 MB) is fully prepared before the buffer could ever overflow.
 * The largest real object is the 1.2 MB background = 10 blocks. The guard in STORE_Data() is therefore
 * a safety net for theoretical objects above 1.44 MB, not a path the protocol is expected to take.
 *
 * WHY ABORT IS STILL SAFE. STORE_Tick() is only called from the main loop, never from a frame handler,
 * so an abort or a session expiry (session_tick -> STORE_Abort) always lands BETWEEN two erase steps,
 * never inside one. STORE_Abort() issues no NAND command: blocks already erased are simply an
 * unreferenced run that alloc_run() may hand out again later, which is harmless because neither
 * directory generation names them (the R1 rule) and erasing an erased block is idempotent. */
#define UP_IDLE    0u          /* no preparation in progress                        */
#define UP_PREP    1u          /* blocks still being erased - no page may be written */
#define UP_READY   2u          /* the whole run is erased - programming may start    */

static uint8_t   s_upState;    /* UP_IDLE / UP_PREP / UP_READY (bss: 0 = UP_IDLE)    */
static uint32_t  s_upBlocks;   /* blocks the current plan owns                       */
static uint32_t  s_upErased;   /* of those, how many are erased                      */


/* the map, in RAM */
typedef struct {
    uint8_t crep;
    uint8_t design;
    char    text[MAP_TEXT_MAX + 1];
} MapRow;

static MapRow  s_map[MAP_ROWS_MAX];
static uint8_t s_mapCount;

/* re-derive everything that depends on the directory (map in RAM, "is content ready"). Defined after
   map_load() but needed by STORE_End() and STORE_Init(). */
static void store_refresh(void);
/* V2.28: declared here so STORE_End() can refresh the picture bit of the slot it just committed */
static uint8_t pack_bg_ok(uint8_t i, uint8_t *hdr, char *why);

// ------------------------------------------------------------- directory ---
/* R4: the most plausible index for each kind. store.h documents "fonts 0-8" (a pack carries FNT1 and FNT2 for
   the same slot), 4 designs, 3 arrows, one map and one settings object. */
static uint8_t kind_index_max(uint8_t kind)
{
    switch (kind)
    {
    case STORE_FONT:   return 8u;        /* store.h:52 "fonts 0-8" */
    case STORE_LAYOUT: return 3u;
    case STORE_ARROW:  return 2u;
    case STORE_BG:     return 3u;
    case STORE_MAP:    return 0u;
    case STORE_SET:    return 0u;
    default:           return 0xFFu;     /* not a kind this store knows */
    }
}

/* Does one directory image reference any page of [pg, pg+pages)? */
static uint8_t dir_img_overlaps(const Directory *d, uint32_t pg, uint32_t pages)
{
    uint16_t i;

    if (!d)
        return 0;
    for (i = 0; i < d->count && i < ENT_MAX; i++)
    {
        const DirEnt *e = &d->ent[i];

        if (e->used != SLOT_USED || !e->pages)
            continue;
        if ((uint32_t)e->startPage < pg + pages && pg < (uint32_t)e->startPage + e->pages)
            return 1;
    }
    return 0;
}

/* ---- the page ranges of a directory generation -------------------------------------------------------
 * These four helpers are the whole of the "other generation" bookkeeping. They only ever record what a
 * VALIDATED record on the media says (dir_load) or what is about to be written to it (dir_commit), so the set
 * is a statement about the media, never a convenient guess. */
static void gen_clear(BusySet *g)
{
    g->n    = 0;
    g->full = 0;
}

/* add one range; a range wider than 16 bits, or a set that would overflow, degrades to "full" */
static void gen_add(BusySet *g, uint32_t start, uint32_t pages)
{
    uint8_t i;

    if (!pages)
        return;
    if (start > 0xFFFFUL || pages > 0xFFFFUL || g->n >= BUSY_MAX)
    {
        g->full = 1;                      /* cannot enumerate -> protect everything */
        return;
    }
    for (i = 0; i < g->n; i++)            /* already covered? keep the set canonical */
        if (g->r[i].start == (uint16_t)start && g->r[i].pages == (uint16_t)pages)
            return;
    g->r[g->n].start = (uint16_t)start;
    g->r[g->n].pages = (uint16_t)pages;
    g->n++;
}

static void gen_from_dir(BusySet *g, const Directory *d)
{
    uint16_t i;

    gen_clear(g);
    for (i = 0; i < d->count && i < ENT_MAX; i++)
    {
        if (d->ent[i].used != SLOT_USED || !d->ent[i].pages)
            continue;
        gen_add(g, d->ent[i].startPage, d->ent[i].pages);
    }
}

/* union: used when a commit failed and the copy being written may hold the new generation instead of nothing */
static void gen_merge_dir(BusySet *g, const Directory *d)
{
    uint16_t i;

    for (i = 0; i < d->count && i < ENT_MAX; i++)
    {
        if (d->ent[i].used != SLOT_USED || !d->ent[i].pages)
            continue;
        gen_add(g, d->ent[i].startPage, d->ent[i].pages);
    }
}

static uint8_t gen_overlaps(const BusySet *g, uint32_t pg, uint32_t pages)
{
    uint8_t i;

    if (g->full)
        return 1;                         /* unknown extent: refuse to reuse anything */
    for (i = 0; i < g->n; i++)
        if ((uint32_t)g->r[i].start < pg + pages && pg < (uint32_t)g->r[i].start + g->r[i].pages)
            return 1;
    return 0;
}

/* R4: is this directory image structurally usable?  1 = yes, 0 = reject this copy.
 *
 * Nothing here repairs a pointer: an entry that points outside the object area, that is not block-aligned,
 * whose len/pages disagree, that overlaps another entry, or that names an index its kind does not have, makes
 * the WHOLE copy unusable. Making such an entry "valid" by clamping is what turned a BGD1 into FAT debris in
 * V2.26 (store.c:26-33) - the object then reads as somebody else's bytes and the panel goes flat with no error.
 *
 * `nextPage` is excluded from the fatal checks below because it is an allocation HINT, not a data pointer:
 * a value above DATA_LAST_PG rejects the copy (it would aim the allocator past the fence), a value below
 * DATA_FIRST_PG is clamped by dir_load() - bit-rot there cannot point at live data. */
static uint8_t dir_validate(const Directory *d)
{
    uint16_t i, k;

    if (!d)
        return 0;
    if (d->magic != DIR_MAGIC)
        return 0;
    if (d->crc != CRC32_Calc((uint8_t *)d, sizeof(Directory) - 4))
        return 0;
    if (d->count > ENT_MAX)
        return 0;
    if (d->nextPage > DATA_LAST_PG)
        return 0;

    for (i = 0; i < d->count && i < ENT_MAX; i++)
    {
        const DirEnt *e = &d->ent[i];
        uint32_t      pages;

        if (e->used != SLOT_USED)
            continue;                                        /* free slot */
        if (kind_index_max(e->kind) == 0xFFu)
            return 0;                                        /* unknown kind */
        if (e->index > kind_index_max(e->kind))
            return 0;                                        /* index outside its kind */
        if (!e->len || !e->pages)
            return 0;
        pages = (e->len + NAND_PAGE_SIZE - 1) / NAND_PAGE_SIZE;
        if (pages != e->pages)
            return 0;                                        /* len and pages disagree */
        if (e->startPage < DATA_FIRST_PG)
            return 0;                                        /* inside the directory blocks */
        if ((e->startPage % NAND_PAGES_PER_BLK) != 0)
            return 0;                                        /* must be block-aligned */
        if ((uint32_t)e->startPage + e->pages > DATA_LAST_PG)
            return 0;                                        /* would reach the FAT volume */
        for (k = 0; k < i; k++)                              /* no two live entries may overlap */
        {
            const DirEnt *o = &d->ent[k];

            if (o->used != SLOT_USED || !o->pages)
                continue;
            if ((uint32_t)o->startPage < (uint32_t)e->startPage + e->pages &&
                (uint32_t)e->startPage < (uint32_t)o->startPage + o->pages)
                return 0;
        }
    }
    return 1;
}

static int dir_load(void)
{
    Directory a, b;
    uint8_t okA = 0, okB = 0;

    memset(&a, 0, sizeof(a));              /* so the diagnostic line never prints stack garbage */
    memset(&b, 0, sizeof(b));

    /* R4: magic + CRC + STRUCTURE. The old test accepted any record whose CRC matched, so a directory whose
       entries pointed into the FAT volume or at a non-block-aligned page was "valid" and its objects were
       served as whatever lived at that address. */
    if (NAND_ReadPage((uint8_t *)&a, DIR_A_PAGE, 0, (uint16_t)sizeof(a)) == NAND_OK)
        okA = dir_validate(&a);
    if (NAND_ReadPage((uint8_t *)&b, DIR_B_PAGE, 0, (uint16_t)sizeof(b)) == NAND_OK)
        okB = dir_validate(&b);

    s_dbgAok = okA;  s_dbgAseq = a.seq;
    s_dbgBok = okB;  s_dbgBseq = b.seq;
    s_genLive = &s_genA;                 /* roles are re-established on every load */
    s_genOld  = &s_genB;

    if (!okA && !okB)
    {
        /* Neither copy is usable. Start from an empty directory: we cannot tell which pages belonged to whom,
           so nothing is reserved and nothing is served. STORE_DbgPrint (console 'Q') shows A=N B=N, which is
           the difference between "the node has no pack" and "the node lost its pack". */
        s_dir.magic    = DIR_MAGIC;
        s_dir.seq      = 1;
        s_dir.nextPage = DATA_FIRST_PG;
        s_dir.count    = 0;
        s_dir.rsv      = 0;
        s_dir.crc      = 0;
        gen_clear(s_genLive);            /* nothing recoverable -> nothing reserved */
        gen_clear(s_genOld);
        s_oldOk = 0;
        s_slot  = 0;
        return 0;
    }

    /* R1: the winner becomes the live generation, and the pages the OTHER copy names are kept as well - it is
       still valid on the media and is exactly what a power cut would fall back to if the winner were ever
       unreadable. Both sets describe bytes that were read back and validated above. */
    if (okA && (!okB || a.seq >= b.seq))
    {
        s_dir = a;  s_slot = 0;
        gen_from_dir(s_genLive, &s_dir);
        gen_from_dir(s_genOld,  &b);
        s_oldOk = okB;
    }
    else
    {
        s_dir = b;  s_slot = 1;
        gen_from_dir(s_genLive, &s_dir);
        gen_from_dir(s_genOld,  &a);
        s_oldOk = okA;
    }
    if (s_dir.nextPage < DATA_FIRST_PG)    /* a hint, not a data pointer - see dir_validate() */
        s_dir.nextPage = DATA_FIRST_PG;
    return 0;
}

/* Every way dir_commit() can fail ends here.
 *
 * A refused ERASE changes nothing: the target page still holds the record it had, so that copy is still
 * selectable during recovery. A partially completed erase leaves a record whose CRC fails. A refused PROGRAM
 * may still have landed the whole record (devices do report failure for pages they wrote), and a failed
 * read-back cannot tell us which of those happened. We therefore never know what the target page holds after
 * a failure - so the only safe answer is to keep protecting the ranges it named BEFORE this commit
 * (s_genOld) and add the ranges this commit was trying to publish (s_dir). The union is bounded by ENT_MAX,
 * because a generation differs from the previous one by at most one entry, and the next successful commit
 * collapses it again.
 *
 * This is the case where over-reserving is the correct behaviour: an object's pages must never be handed out
 * while any copy could still name them. (An earlier version cleared the set when the erase was refused, on
 * the assumption that the copy was gone; the pre-flash test that checks the media found the old record still
 * valid there - which is exactly the generation the allocator must not erase.) */
static int dir_commit_failed(uint8_t code)
{
    s_dbgCmCode = code;
    gen_merge_dir(s_genOld, &s_dir);
    s_oldOk = 1;
    return -1;
}
/* commit the directory into the *other* copy; on failure the old one stays live */
static int dir_commit(void)
{
    static Directory rb;
    uint8_t  next = (uint8_t)(s_slot ? 0 : 1);
    uint32_t page = next ? DIR_B_PAGE : DIR_A_PAGE;
    uint32_t blk  = page / NAND_PAGES_PER_BLK;
    uint16_t i;

    s_dir.seq++;
    s_dir.crc = CRC32_Calc((uint8_t *)&s_dir, sizeof(s_dir) - 4);
    s_dbgCmSeq  = s_dir.seq;
    s_dbgCmDiff = -1;

    if (NAND_EraseBlock(blk) != NAND_OK)
        return dir_commit_failed(1);                 /* block erase refused            */
    if (NAND_WritePage((uint8_t *)&s_dir, page, 0, (uint16_t)sizeof(s_dir)) != NAND_OK)
        return dir_commit_failed(2);                 /* page write refused             */

    /* Read the page straight back and compare it with what we meant to write.
       A directory we cannot read is a directory that was never committed, and reporting "committed"
       for it is exactly the lie that made a good upload look like an empty node on the next reset. */
    memset(&rb, 0, sizeof(rb));
    if (NAND_ReadPage((uint8_t *)&rb, page, 0, (uint16_t)sizeof(rb)) != NAND_OK)
        return dir_commit_failed(3);                 /* written, read-back refused     */
    for (i = 0; i < (uint16_t)sizeof(s_dir); i++)
    {
        if (((uint8_t *)&rb)[i] != ((uint8_t *)&s_dir)[i])
        {
            s_dbgCmDiff = (int16_t)i;
            return dir_commit_failed(4);             /* written, read-back differs     */
        }
    }

    s_dbgCmCode = 0;
    s_slot = next;
    /* R1: the copy just written now holds this generation (verified by the read-back above), and the copy that
       was live until now holds the previous one - which is exactly what the allocator must keep protecting.
       The two range sets swap roles; the one that becomes "live" is rebuilt from s_dir, so neither set is ever
       left describing bytes that are no longer on the media. */
    {
        BusySet *t = s_genLive;
        s_genLive = s_genOld;
        s_genOld  = t;
    }
    gen_from_dir(s_genLive, &s_dir);
    s_oldOk = 1;
    return 0;
}

static DirEnt *dir_find(uint8_t kind, uint8_t index)
{
    uint16_t i;
    for (i = 0; i < s_dir.count && i < ENT_MAX; i++)
    {
        if (s_dir.ent[i].used == SLOT_USED && s_dir.ent[i].kind == kind && s_dir.ent[i].index == index)
            return &s_dir.ent[i];
    }
    return 0;
}

static int dir_put(const DirEnt *e)
{
    DirEnt *p = dir_find(e->kind, e->index);

    if (p)
    {
        *p = *e;
        return 0;
    }
    if (s_dir.count >= ENT_MAX)
        return -1;
    s_dir.ent[s_dir.count++] = *e;
    return 0;
}

/* ---- R1 / R3: the allocator ---------------------------------------------------------------------------
 *
 * THE RULE THIS REPLACES. The old allocator aligned nextPage, and if that block-aligned slot happened to hold
 * a live object it called dir_drop_range() and committed the drop BEFORE a single byte of the new object had
 * been received. A failed upload after a wrap therefore destroyed working graphics: the entry was gone from
 * the live directory (and could never be recovered from the older copy, whose seq is lower) and the pages were
 * about to be erased. That is the hazard this patch removes.
 *
 * THE RULE NOW. Nothing is ever dropped or committed by the allocator. It searches, from nextPage forward and
 * then from the start of the area, for a block-aligned run of the size the object needs that no live entry of
 * EITHER recoverable directory copy references, and it returns that run. Only then are those blocks erased.
 * Because the chosen run holds nothing that is referenced, the erase cannot destroy a stored object, and a
 * failure later in the transfer leaves the old object - and every other object - exactly as it was.
 *
 * RECLAMATION. A previously referenced range becomes reclaimable at exactly one point: when a later allocation
 * searches over it and it is no longer referenced by any recoverable copy. That happens after STORE_End() has
 * committed the replacement entry (dir_put replaced the (kind,index) slot) AND the other copy - which still
 * carried the old entry - has been overwritten by the following commit. Until that second commit the old range
 * stays reserved: that is the price of protecting the previous generation, and it is bounded to one upload.
 *
 * GEOMETRY. NAND erases a whole block (NAND_PAGES_PER_BLK = 64 pages), so every run starts on a block boundary
 * and is a whole number of blocks long; a 1-byte object still consumes a whole block. The area is
 * [DATA_FIRST_PG, DATA_LAST_PG) = [128, 32768) pages; page DATA_LAST_PG and beyond belong to the FAT volume and
 * are never named, never erased and never read here.
 */
static uint8_t dir_busy_range(uint32_t pg, uint32_t pages)
{
    if (dir_img_overlaps(&s_dir, pg, pages))            /* the live generation              */
        return 1;
    if (s_oldOk && gen_overlaps(s_genOld, pg, pages))   /* the copy recovery could still pick */
        return 1;
    return 0;
}

/* Find `blocks` consecutive free blocks. 1 = found (*outPage set to the block-aligned first page), 0 = the area
   has no such run. A 0 return means NOTHING was erased, dropped or committed. */
static uint8_t alloc_run(uint32_t blocks, uint32_t *outPage)
{
    uint32_t need, from, cand, lap;

    if (!outPage || !blocks)
        return 0;

    need = blocks * NAND_PAGES_PER_BLK;
    if (need > DATA_LAST_PG - DATA_FIRST_PG)
        return 0;                                   /* larger than the whole object area */

    from = s_dir.nextPage;
    if (from < DATA_FIRST_PG || from > DATA_LAST_PG)
        from = DATA_FIRST_PG;
    from = (from + NAND_PAGES_PER_BLK - 1) / NAND_PAGES_PER_BLK * NAND_PAGES_PER_BLK;
    if (from + need > DATA_LAST_PG)
        from = DATA_FIRST_PG;                       /* the tail has no room: start the search at the beginning */
    if (s_needWrap)
        from = DATA_FIRST_PG;                       /* V2.14 hint after a refused page program; the search below
                                                       still refuses to touch a live range */

    for (lap = 0; lap < 2; lap++)
    {
        cand = (lap == 0) ? from : DATA_FIRST_PG;
        for (; cand + need <= DATA_LAST_PG; cand += NAND_PAGES_PER_BLK)
        {
            if (lap == 1 && cand >= from)
                break;                              /* the second lap only covers what the first one skipped */
            if (!dir_busy_range(cand, need))
            {
                *outPage = cand;
                return 1;
            }
        }
    }
    return 0;
}

// ------------------------------------------------------------- upload ------
int STORE_Begin(uint8_t kind, uint8_t index, uint32_t len, uint32_t crc)
{
    if (s_upOn)
        STORE_Abort();
    if (!len || kind < STORE_FONT || kind > STORE_BG)
        return 2;

    s_upKind    = kind;
    s_upIdx     = index;
    s_upLen     = len;
    s_upCrc     = crc;
    s_upCrcRun  = 0xFFFFFFFFUL;          /* running CRC, finalised at the end */
    s_upWritten = 0;
    s_upFill    = 0;
    s_upPages   = (len + NAND_PAGE_SIZE - 1) / NAND_PAGE_SIZE;

    /* NAND can only program bits 1 -> 0. A page that already holds data cannot be rewritten: it has to
       be erased first, and the erase granularity is a whole block (NAND_PAGES_PER_BLK pages). Allocation
       is therefore block-aligned and every block the object needs is erased here, so an object never
       shares a block with a live one and never lands on a page that still holds an older image.
       Without this, a re-upload to pages that had been written once (which is what happens after an
       aborted upload: the committed directory still points at the old nextPage) programmed AND-ed
       garbage. The host's bytes arrived intact and the CRC matched - "ACK (committed)" - and the object
       then read back as rubbish: IDENT "map=0 rows", no lyt1: lines, a blank panel. That was never a
       protocol bug, it was a missing erase. */
    /* R1 / R3: FIND A FREE RUN - NOTHING DESTRUCTIVE HAPPENS HERE ANY MORE.
     *
     * The old code aligned the append pointer, wrapped it to the first data block when it reached the fence,
     * and then - if that slot happened to hold a live object - dropped those entries and COMMITTED the drop
     * before a single byte of the replacement had arrived. After a wrap, an upload that later failed left the
     * node with neither the old object nor a new one, and the older directory copy could not help because its
     * sequence number is lower.
     *
     * alloc_run() replaces all of that. It searches for a block-aligned run of the size this object needs that
     * no live entry of either recoverable directory copy references, starting at nextPage and wrapping to the
     * first data block when needed. Its answer is either a run that is safe to erase, or "no" - and "no"
     * returns 9 with the directory, both sequence numbers, every entry and every stored byte untouched, so the
     * pack that is on the glass keeps painting. nextPage and s_needWrap are only hints about where to start
     * looking now, never a reason to overwrite anything.
     *
     * (The V2.26 fence lives inside alloc_run(): it never returns a run that ends past DATA_LAST_PG, so the
     * store still cannot walk into the FAT volume. The V2.14 s_needWrap restart is honoured as a start position
     * for the search, which is all it ever needed to be.) */
    {
        uint32_t blocks = (s_upPages + NAND_PAGES_PER_BLK - 1) / NAND_PAGES_PER_BLK;

        if (!alloc_run(blocks, &s_upStart))
        {
            s_upOn = 0;
            s_upState = UP_IDLE;
            UART_Debug("store: no free run of ");
            UART_DebugNum((uint16_t)blocks);
            UART_Debug(" block(s) - the stored pack is untouched\r\n");
            return 9;                    /* clean allocation failure: nothing erased, dropped or committed */
        }
        s_needWrap = 0;                  /* the search has done the wrapping */

        /* V3.6 R6: RECORD THE PLAN, DO NOT RUN IT.
         *
         * These blocks are provably unreferenced (alloc_run consults both directory generations), so
         * erasing them cannot destroy a stored object - and deferring the erase does not change that:
         * the run stays reserved by s_upStart/s_upPages for the life of the transfer, and alloc_run()
         * cannot hand it to another transfer because STORE_Begin() aborts any previous upload first.
         *
         * The loop that used to live here erased `blocks` blocks in a row inside the caller, which is
         * the CAN frame handler. It moved to STORE_Tick(), one block per pass. */
        s_upBlocks = blocks;
        s_upErased = 0;
        s_upState  = UP_PREP;
    }
    s_upOn      = 1;
    return 0;
}

/* V3.6 R6: ONE BOUNDED PREPARATION STEP. The only place a block of an upload is ever erased.
 *
 * Called from PROTO_PollCan() after the frame drain - one call site, so every loop that can receive a
 * frame (main, menu, demo) advances the plan and no path can forget it.
 *
 * Returns 1 = one block was erased, 0 = nothing to do (idle, or the plan is complete),
 *         9 = the erase failed and the upload has been abandoned (same code STORE_Begin() used).
 *
 * AT MOST ONE BLOCK PER CALL is the whole point: the caller's pass is then bounded by one erase
 * (1.7-3.5 ms derived), which the 31-slot ring covers with 15 frames to spare at 500 kbit/s. */
int STORE_Tick(void)
{
    if (s_upState != UP_PREP)
        return 0;

    if (s_upErased >= s_upBlocks)     /* defensive: never walk past the plan */
    {
        s_upState = UP_READY;
        return 0;
    }

    if (NAND_EraseBlock((s_upStart / NAND_PAGES_PER_BLK) + s_upErased) != NAND_OK)
    {
        /* Same contract as the old synchronous loop: the upload is abandoned, nothing was committed,
           and every stored object plus both directory generations are untouched. The blocks erased so
           far are an unreferenced run - alloc_run() may reuse them, and erasing an erased block is
           idempotent, so a retry costs time rather than correctness. */
        s_upOn     = 0;
        s_upState  = UP_IDLE;
        s_upFill   = 0;
        s_upBlocks = 0;
        s_upErased = 0;
        UART_Debug("store: block erase failed - upload abandoned, stored pack untouched\r\n");
        return 9;
    }

    s_upErased++;
    if (s_upErased >= s_upBlocks)
        s_upState = UP_READY;
    return 1;
}

int STORE_Data(const uint8_t *buf, uint16_t len)
{
    uint16_t i;
    uint32_t room;

    if (!s_upOn)
        return 7;

    /* The wire frame is a fixed 6 payload bytes, so the host zero-pads the last frame of an object
       whose length is not a multiple of 6. Those pad bytes are not part of the object: take only what
       the announced length still leaves room for, so they never reach the running CRC and the final
       byte count matches s_upLen (without this every font failed with error 5 at END). */
    room = s_upLen - (s_upWritten + s_upFill);
    if ((uint32_t)len > room)
        len = (uint16_t)room;

    /* V3.6 R6: THE ONLY NEW REFUSAL, AND IT INTRODUCES NO PROTOCOL CODE.
     *
     * While UP_PREP runs, a page program is not allowed (the block it would land in may not be erased
     * yet). The page buffer is what makes that invisible: it holds 341 frames = 76 ms of host time at
     * 500 kbit/s, and one block is erased per loop pass, so a plan of up to 11 blocks completes long
     * before the buffer can fill (see the note above s_upState). This test therefore guards a case
     * that cannot arise for any object the product actually sends - it exists so that a theoretical
     * object above 1.44 MB is refused cleanly instead of programming an erased-but-unprepared block.
     *
     * The check is BEFORE the copy loop on purpose: a refused frame must not consume its bytes, must
     * not enter the running CRC and must not advance anything, so the host can simply re-send it.
     * Code 6 is the existing "the store could not take these bytes" answer (proto.c:598-607 turns it
     * into ack(1,6)); no new NAK is invented, because the current host treats every NAK as "retry the
     * whole object" and a new code would buy nothing. */
    if ((uint32_t)(s_upFill + len) > NAND_PAGE_SIZE && s_upState != UP_READY)
        return 6;

    for (i = 0; i < len; i++)
    {
        uint8_t b = buf[i];
        uint8_t k;
        s_upCrcRun ^= b;
        for (k = 0; k < 8; k++)
            s_upCrcRun = (s_upCrcRun & 1UL) ? ((s_upCrcRun >> 1) ^ 0xEDB88320UL) : (s_upCrcRun >> 1);

        s_upBuf[s_upFill++] = b;
        if (s_upFill >= NAND_PAGE_SIZE)
        {
            uint32_t page = s_upStart + (s_upWritten / NAND_PAGE_SIZE);
            if (NAND_WritePage(s_upBuf, page, 0, NAND_PAGE_SIZE) != NAND_OK)
            {
                s_needWrap = 1;          /* V2.14: this region will not program - restart at the data start */
                return 6;
            }
            s_upWritten += NAND_PAGE_SIZE;
            s_upFill = 0;
        }
    }
    return 0;
}

/* Late CRC: OP_BEGIN2 has no room for a CRC-32 (the upload frame is 8 bytes), so the host sends it in
   OP_END, immediately before the commit. Without this every object above 64 KB would fail with error 5. */
void STORE_SetExpectedCrc(uint32_t crc)
{
    if (s_upOn)
        s_upCrc = crc;
}

int STORE_End(void)
{
    DirEnt   e;
    DirEnt   prev;                       /* R3 rollback: the entry as the media still has it   */
    uint8_t  hadPrev;
    uint16_t count0;
    uint32_t nextPage0;

    if (!s_upOn)
        return 7;
    if (s_upState != UP_READY)
    {
        /* V3.6 R6: an object may only be finalised once its whole run is erased. Reaching here means the
           loop did not run enough passes to finish the plan (or a block failed mid-plan), so the tail
           page must not be programmed and nothing may be committed. Same code 6 the store already uses
           for "could not take the bytes"; the previous generation stays exactly as it is. */
        s_upOn    = 0;
        s_upState = UP_IDLE;
        s_upFill  = 0;
        return 6;
    }
    if (s_upWritten + s_upFill != s_upLen)
    {
        s_upOn = 0;
        return 5;
    }
    if ((s_upCrcRun ^ 0xFFFFFFFFUL) != s_upCrc)
    {
        s_upOn = 0;
        return 5;
    }
    if (s_upFill &&
        NAND_WritePage(s_upBuf, s_upStart + (s_upWritten / NAND_PAGE_SIZE), 0, s_upFill) != NAND_OK)
    {
        s_upOn = 0;
        return 6;
    }

    e.used      = SLOT_USED;
    e.kind      = s_upKind;
    e.index     = s_upIdx;
    e.rsv       = 0;
    e.startPage = s_upStart;
    e.pages     = s_upPages;
    e.len       = s_upLen;
    e.crc       = s_upCrc;

    s_upOn = 0;
    s_upState = UP_IDLE;               /* V3.6 R6: the plan is finished with the object */

    /* R3 rollback state. A whole Directory copy (500 B on the stack) was used here first; the build has only
       ~2 KB of RAM to spare, so what is recorded is exactly what dir_put() is able to change: one entry, the
       count and the allocation hint - 30 bytes. */
    {
        DirEnt *p0 = dir_find(s_upKind, s_upIdx);

        hadPrev = (uint8_t)(p0 != 0);
        prev    = hadPrev ? *p0 : e;     /* e only silences the compiler; prev is read only when hadPrev */
        count0    = s_dir.count;
        nextPage0 = s_dir.nextPage;
    }

    if (dir_put(&e) != 0)
        return 8;                        /* directory full: s_dir was not touched */
    s_dir.nextPage = s_upStart + s_upPages;
    if (dir_commit() != 0)
    {
        /* Neither directory copy is known to name the new entry, and the store must not serve it either:
           put back what the media still has - the previous entry, or no entry at all if the object was new.
           Without this the RAM directory described an object the media did not have, and a later read of this
           (kind,index) returned bytes the store had never committed. The old object's pages were never
           touched, so the old object is intact. */
        if (hadPrev)
        {
            DirEnt *q = dir_find(s_upKind, s_upIdx);

            if (q)
                *q = prev;
        }
        else if (s_dir.count > count0)
        {
            s_dir.count = count0;        /* the entry dir_put() appended is uncommitted: drop it */
        }
        s_dir.nextPage = nextPage0;
        return 6;                        /* the old directory is still live */
    }
    store_refresh();                     /* the directory changed: IDENT, the map and "ready" follow */
    if (s_upKind == STORE_BG && s_upIdx < 4)
    {
        /* V2.28: keep the IDENT picture bits honest without re-running the whole audit */
        uint8_t hdr[10];
        char    why[14];

        if (pack_bg_ok(s_upIdx, hdr, why))
            s_picMask |= (uint8_t)(1U << s_upIdx);
        else
            s_picMask &= (uint8_t)~(1U << s_upIdx);
    }
    return 0;
}

void STORE_Abort(void)
{
    s_upOn   = 0;
    s_upFill = 0;
    /* V3.6 R6: the plan dies with the transfer. No NAND command is issued here, and none is needed:
       a partly erased run is unreferenced by both directory generations, so it is harmless and will
       simply be found again by a later alloc_run(). This is what makes abort safe to call from
       session_tick() between two erase steps - which is the only place it can land, because
       STORE_Tick() runs from the main loop and never from a frame handler. */
    s_upState  = UP_IDLE;
    s_upBlocks = 0;
    s_upErased = 0;
}

/* V2.51: wipe the pack. This is the recovery path for a store the renderer cannot use - a pack that was only
   half uploaded, an object from a foreign pack, or a board whose content has to be proven clean before the next
   upload. The data pages are simply released (the directory stops naming them; they are reused by the next
   upload), the directory is committed twice-safe through dir_commit(), and store_refresh() drops the RAM map,
   the picture mask and the "content ready" flag - so the node goes back to the vendor look instead of serving
   something broken. */
int STORE_Wipe(void)
{
    uint16_t i;

    for (i = 0; i < ENT_MAX; i++)
    {
        s_dir.ent[i].used = 0;
        s_dir.ent[i].kind = 0;
        s_dir.ent[i].index = 0;
        s_dir.ent[i].pages = 0;
        s_dir.ent[i].len = 0;
    }
    s_dir.count    = 0;
    s_dir.nextPage = DATA_FIRST_PG;

    if (dir_commit() != 0)
    {
        /* The wipe was refused, and s_dir has already been emptied in RAM. The copy that is still live on the
           media carries the pre-wipe entries, and s_genLive still describes exactly those ranges - so move them
           into the "other copy" slot, which is where the allocator looks for anything it must not erase. The
           copy the commit was writing is erased or ambiguous: do not trust it. */
        s_genOld->n    = s_genLive->n;
        s_genOld->full = s_genLive->full;
        memcpy(s_genOld->r, s_genLive->r, sizeof(s_genOld->r));
        s_oldOk = (uint8_t)((s_genOld->n || s_genOld->full) ? 1 : 0);
        return -1;
    }

    /* R1: the wiped directory carries the higher sequence number and is what recovery selects, so the pre-wipe
       ranges in the other copy can never be selected again - stop reserving them. RAM only: no extra NAND
       write, no format change. */
    gen_clear(s_genOld);
    s_oldOk = 0;
    gen_from_dir(s_genLive, &s_dir);

    store_refresh();
    return 0;
}

/* V2.55: how much of the object now being received the node has actually accepted. This is the number that
   makes a CAN upload resumable: the host asks, and continues from where the node really is, instead of
   guessing. It counts what is in NAND (s_upWritten) plus what is in the page buffer (s_upFill), i.e. exactly
   the bytes the running CRC has covered. */
uint32_t STORE_Uploaded(void)
{
    return (uint32_t)(s_upWritten + s_upFill);
}

uint8_t STORE_UploadOpen(void)
{
    return (uint8_t)(s_upOn ? 1 : 0);
}


/* V2.8: a 2 KB scratch for the renderer, valid ONLY while no upload is open.
 *
 * The partial repaint used to read one background row per STORE_ObjRead, and every call costs a NAND page
 * read (~1.4 ms) whatever its length: a 360x280 floor number needed 319 of them, i.e. the 443 ms the
 * console reports as "el 1 restore". Four rows fit in one page (4 x 428 B = 1712 B), so one read can carry
 * four rows - but there is no spare 2 KB anywhere in a 20 KB part.
 *
 * s_upBuf is exactly that size and is idle unless an upload is being written, and a paint never runs while
 * one is: main.c gates the paint on PROTO_Quiet() and PROTO_IsBusy(). The accessor refuses rather than
 * lies, so if that contract is ever broken the renderer falls back to the slow per-row path instead of
 * scribbling over an upload.
 */
uint8_t *STORE_RenderScratch(void)
{
    return s_upOn ? 0 : s_upBuf;
}

uint8_t STORE_Busy(void)
{
    return s_upOn;
}

// -------------------------------------------------------------- reading ----
uint32_t STORE_ObjLen(uint8_t kind, uint8_t index)
{
    DirEnt *e = dir_find(kind, index);
    return e ? e->len : 0;
}

int STORE_ObjRead(uint8_t kind, uint8_t index, uint32_t off, uint8_t *buf, uint16_t len)
{
    DirEnt  *e = dir_find(kind, index);
    uint32_t base;

    if (!e || off >= e->len)
        return -1;
    if (off + len > e->len)
        len = (uint16_t)(e->len - off);
    base = e->startPage * NAND_PAGE_SIZE + off;

    while (len)
    {
        uint32_t pageNo = base / NAND_PAGE_SIZE;
        uint16_t addr   = (uint16_t)(base % NAND_PAGE_SIZE);
        uint16_t chunk  = (uint16_t)(NAND_PAGE_SIZE - addr);

        if (chunk > len)
            chunk = len;
        if (NAND_ReadPage(buf, pageNo, addr, chunk) != NAND_OK)
            return -1;
        buf  += chunk;
        base += chunk;
        len  -= chunk;
    }
    return 0;
}

int STORE_ObjToLCD(uint8_t kind, uint8_t index, uint32_t off, uint32_t len)
{
    DirEnt *e = dir_find(kind, index);

    if (!e || off + len > e->len)
        return -1;
    return NAND_StreamToLCD(e->startPage * NAND_PAGE_SIZE + off, len);
}

// ------------------------------------------------------------------ map ----
static int map_load(void)
{
    /* No whole-object buffer: MAP1 is parsed with three small reads per row. The 1 KB buffer this used
       to keep was 768 B of RAM for an object that is 5 B + rows, and when it was cut to 256 B a real
       map no longer fitted - IDENT then reported "map=0 rows" and every floor box went blank. Streaming
       costs two NAND reads per row and cannot overflow, whatever the designer sends. */
    uint8_t  hdr[5];
    uint32_t len;
    uint16_t off;
    uint8_t  i, cnt;

    s_mapCount = 0;
    len = STORE_ObjLen(STORE_MAP, 0);
    if (len < 5 || len > 8192UL)
        return -1;
    if (STORE_ObjRead(STORE_MAP, 0, 0, hdr, 5) != 0)
        return -1;
    if (memcmp(hdr, "MAP1", 4) != 0)
        return -1;

    cnt = hdr[4];
    off = 5;
    for (i = 0; i < cnt && i < MAP_ROWS_MAX && off + 3 <= len; i++)
    {
        uint8_t row[3];
        uint8_t cpy;

        if (STORE_ObjRead(STORE_MAP, 0, off, row, 3) != 0)
            break;
        if ((uint32_t)off + 3U + row[2] > len)
            break;
        cpy = (uint8_t)((row[2] > MAP_TEXT_MAX) ? MAP_TEXT_MAX : row[2]);
        if (cpy && STORE_ObjRead(STORE_MAP, 0, (uint32_t)(off + 3), (uint8_t *)s_map[i].text, cpy) != 0)
            break;
        s_map[i].crep   = (uint8_t)(row[0] & 0x3F);
        s_map[i].design = (uint8_t)(row[1] & 3);
        s_map[i].text[cpy] = 0;
        off = (uint16_t)(off + 3 + row[2]);
        s_mapCount++;
    }
    return 0;
}

uint8_t STORE_MapCount(void)
{
    return s_mapCount;
}

/* Recompute the derived state after ANY change to the directory.
 *
 * This is the bug that made a successful upload look like an empty node: s_ready and s_mapCount were
 * only ever computed once, in STORE_Init(), so after a live upload (dir_put + dir_commit inside
 * STORE_End) they still described the blank device from power-up - IDENT kept answering
 * "objects 0, maps 0" while the six objects were sitting in NAND with a valid directory. */
static void store_refresh(void)
{
    map_load();                                        /* re-parses MAP1, sets s_mapCount */
    s_ready = (dir_find(STORE_FONT, 0) != 0 && s_mapCount) ? 1 : 0;
}

uint8_t STORE_ObjectMask(void)
{
    uint8_t m = 0;

    if (dir_find(STORE_FONT, 0))   m |= 0x01;
    if (dir_find(STORE_LAYOUT, 0)) m |= 0x02;
    if (dir_find(STORE_MAP, 0))    m |= 0x04;
    return m;
}

int STORE_MapGet(uint8_t row, uint8_t *crep, uint8_t *design, char *text, uint8_t maxLen)
{
    if (row >= s_mapCount)
        return 0;
    if (crep)   *crep   = s_map[row].crep;
    if (design) *design = s_map[row].design;
    if (text)
    {
        strncpy(text, s_map[row].text, (size_t)(maxLen - 1));
        text[maxLen - 1] = 0;
    }
    return 1;
}

int STORE_MapSet(uint8_t row, uint8_t crep, uint8_t design, const char *text)
{
    if (row >= s_mapCount)
        return 0;
    s_map[row].crep   = (uint8_t)(crep & 0x3F);
    s_map[row].design = (uint8_t)(design & 3);
    if (text)
    {
        strncpy(s_map[row].text, text, MAP_TEXT_MAX);
        s_map[row].text[MAP_TEXT_MAX] = 0;
    }
    return 1;
}

int STORE_MapFind(uint8_t crep, uint8_t *design, const char **text)
{
    uint8_t i;
    for (i = 0; i < s_mapCount; i++)
    {
        if (s_map[i].crep == (uint8_t)(crep & 0x3F))
        {
            if (design) *design = s_map[i].design;
            if (text)   *text   = s_map[i].text;
            return 1;
        }
    }
    return 0;
}

int STORE_MapSave(void)
{
    static uint8_t buf[1024];
    uint16_t n = 0;
    uint8_t  i;
    uint32_t crc;

    memcpy(buf, "MAP1", 4);
    n = 5;
    buf[4] = s_mapCount;
    for (i = 0; i < s_mapCount; i++)
    {
        uint8_t l = (uint8_t)strlen(s_map[i].text);
        if (l > MAP_TEXT_MAX)
            l = MAP_TEXT_MAX;
        if (n + 3 + l > (uint16_t)sizeof(buf))
            break;
        buf[n++] = s_map[i].crep;
        buf[n++] = s_map[i].design;
        buf[n++] = l;
        memcpy(&buf[n], s_map[i].text, l);
        n = (uint16_t)(n + l);
    }
    crc = CRC32_Calc(buf, n);
    if (STORE_Begin(STORE_MAP, 0, n, crc) != 0)
        return -1;
    /* V3.6 R6: this path (the panel menu saving the CREP map) runs no protocol loop, so nothing would
       ever call STORE_Tick() for it. It finishes its own preparation here, exactly as synchronously as
       it used to: the map is at most 1 KB = one page = one block. The CAN path is unaffected because
       it never comes through here. */
    {
        int prep;
        while ((prep = STORE_Tick()) == 1)
            ;
        if (prep != 0)
        {
            STORE_Abort();
            return -1;
        }
    }
    if (STORE_Data(buf, n) != 0)
    {
        STORE_Abort();
        return -1;
    }
    return (STORE_End() == 0) ? 0 : -1;
}

// --------------------------------------------------------------- startup ---
int STORE_Init(void)
{
    s_ready = 0;
    if (NAND_Init() != NAND_OK)
        return -1;

    dir_load();

    if (!dir_find(STORE_FONT, 0) && !dir_find(STORE_MAP, 0))
        dir_commit();                      /* blank device: publish an empty directory */

    store_refresh();                       /* map in RAM + s_ready, from one place */
    return 0;
}

int STORE_IsReady(void)
{
    return s_ready;
}

// ------------------------------------------------------------ diagnostics ---
static uint16_t dbg_put_s(char *p, const char *s)
{
    uint16_t n = 0;
    while (*s)
        p[n++] = *s++;
    return n;
}

static uint16_t dbg_put_u(char *p, uint32_t v)
{
    char     t[10];
    uint8_t  n = 0, i;

    if (!v)
    {
        p[0] = '0';
        return 1;
    }
    while (v && n < 10)
    {
        t[n++] = (char)('0' + (v % 10));
        v /= 10;
    }
    for (i = 0; i < n; i++)
        p[i] = t[n - 1 - i];
    return n;
}

/* V2.28: THE BOOT AUDIT. The firmware used to start blind: `content: ok` only meant that a map and font 0
   existed, so a picture slot holding FAT debris was indistinguishable from a design that has no picture,
   and the panel simply stayed black while every log line looked healthy. This walks the objects the
   renderer actually needs, checks the magic the reader will check, and prints two short lines:
 *
 *   pack: fonts 9/9  layouts 4/4  map 4 rows  set y  arrows 3/3
 *   pack: pictures 1/4 - bg0 junk 'KDSM' 65535x255  bg2 empty  bg3 empty
 *
 * A "bgN junk" entry is the one that matters for a black/blue background: the object exists, so nothing
 * is missing from the directory, but what is stored there is not a BGD1 and cannot be painted. */
/* 1 = a BGD1 the renderer can actually paint; 0 = not, and `why` says why in <= 12 characters.
   This is deliberately the same rule pr_bg_has() + LAYOUT_Background() apply, so the audit can never
   promise something the painter will refuse. */
static uint8_t pack_bg_ok(uint8_t i, uint8_t *hdr, char *why)
{
    uint16_t w, h;
    uint8_t  fmt;
    uint32_t len  = STORE_ObjLen(STORE_BG, i);
    uint32_t need = 0;

    why[0] = 0;
    if (!len)
    {
        memcpy(why, "empty", 6);
        return 0;
    }
    if (len < 10 || STORE_ObjRead(STORE_BG, i, 0, hdr, 10) != 0)
    {
        memcpy(why, "unreadable", 11);
        return 0;
    }
    w   = (uint16_t)(hdr[5] | ((uint16_t)hdr[6] << 8));
    h   = (uint16_t)(hdr[7] | ((uint16_t)hdr[8] << 8));
    fmt = hdr[9];

    if (memcmp(hdr, "BGD1", 4) != 0)
    {
        uint8_t k;
        memcpy(why, "junk '", 6);
        for (k = 0; k < 4; k++)
            why[6 + k] = (char)((hdr[k] >= 32 && hdr[k] < 127) ? hdr[k] : '.');
        why[10] = '\'';
        why[11] = 0;
        return 0;
    }
    if (!w || !h)
    {
        memcpy(why, "0x0", 4);          /* the designer's "this design has no picture" stub */
        return 0;
    }
    if (fmt == 0)      need = 14;
    else if (fmt == 1) need = 10;
    else if (fmt == 2) need = 74UL + (uint32_t)h * (((((uint32_t)w + 1) / 2) + 1) & 0xFFFEUL);
    else if (fmt == 3) need = 10UL + (uint32_t)w * (uint32_t)h * 3UL;

    if (!need)
    {
        memcpy(why, "bad fmt", 8);
        return 0;
    }
    if (len < need)
    {
        memcpy(why, "truncated", 10);
        return 0;
    }
    return 1;
}

void STORE_PackCheck(void)
{
    uint8_t  hdr[12];
    uint8_t  i, n;
    uint16_t f = 0, l = 0, a = 0, p = 0;
    char     why[14];

    for (i = 0; i < 9; i++)                       /* fonts  */
    {
        if (STORE_ObjLen(STORE_FONT, i) < 10 || STORE_ObjRead(STORE_FONT, i, 0, hdr, 10) != 0)
            continue;
        if (memcmp(hdr, "FNT1", 4) == 0 || memcmp(hdr, "FNT2", 4) == 0)
            f++;
    }
    for (i = 0; i < 4; i++)                       /* designs */
    {
        if (STORE_ObjLen(STORE_LAYOUT, i) < 8 || STORE_ObjRead(STORE_LAYOUT, i, 0, hdr, 8) != 0)
            continue;
        if (memcmp(hdr, "LYT1", 4) == 0 || memcmp(hdr, "LYT2", 4) == 0)
            l++;
    }
    for (i = 0; i < 3; i++)                       /* arrows  */
    {
        if (STORE_ObjLen(STORE_ARROW, i) < 10 || STORE_ObjRead(STORE_ARROW, i, 0, hdr, 10) != 0)
            continue;
        if (memcmp(hdr, "ARR1", 4) == 0)
            a++;
    }

    UART_Debug("pack: fonts ");
    UART_DebugNum(f);
    UART_Debug("/9  layouts ");
    UART_DebugNum(l);
    UART_Debug("/4  map ");
    UART_DebugNum(STORE_MapCount());
    UART_Debug(" rows  set ");
    UART_Debug(STORE_ObjLen(STORE_SET, 0) ? "y" : "n");
    UART_Debug("  arrows ");
    UART_DebugNum(a);
    UART_Debug("/3\r\n");

    s_picMask = 0;
    for (i = 0; i < 4; i++)
        if (pack_bg_ok(i, hdr, why))
        {
            s_picMask |= (uint8_t)(1U << i);
            p++;
        }

    UART_Debug("pack: pictures ");
    UART_DebugNum(p);
    UART_Debug("/4");
    for (i = 0, n = 0; i < 4 && n < 3; i++)
    {
        if (pack_bg_ok(i, hdr, why))
            continue;
        UART_Debug("  bg");
        UART_DebugNum(i);
        UART_Debug(" ");
        UART_Debug(why);
        n++;
    }
    if (!p)
        UART_Debug("  -> background = the design's flat colour");
    UART_Debug("\r\n");
}

uint8_t STORE_PicMask(void)
{
    return s_picMask;
}

/* One line, on the debug UART, describing exactly what the store believes. It is printed at boot
     - did the directory survive the reset?          (dir A=/B= + its sequence number)
     - did the last commit write something readable? (cm=0..4, at= first bad byte)
     - did the map parse and is the node "ready"?    (cnt=, map=, ready=)
   Deliberately text, not protocol: it must stay readable even when the protocol path is the suspect. */
void STORE_DbgPrint(void)
{
    static char line[128];
    uint16_t n = 0;

    n += dbg_put_s(&line[n], "STORE dir A=");
    line[n++] = s_dbgAok ? 'Y' : 'n';
    line[n++] = '(';
    n += dbg_put_u(&line[n], s_dbgAseq);
    line[n++] = ')';
    n += dbg_put_s(&line[n], " B=");
    line[n++] = s_dbgBok ? 'Y' : 'n';
    line[n++] = '(';
    n += dbg_put_u(&line[n], s_dbgBseq);
    line[n++] = ')';
    n += dbg_put_s(&line[n], " live=");
    line[n++] = s_slot ? 'B' : 'A';
    n += dbg_put_s(&line[n], " cnt=");
    n += dbg_put_u(&line[n], s_dir.count);
    n += dbg_put_s(&line[n], " cm=");
    if (s_dbgCmCode == 0xFF)
    {
        line[n++] = '-';
        line[n++] = '-';
    }
    else
    {
        n += dbg_put_u(&line[n], s_dbgCmCode);
    }
    if (s_dbgCmDiff >= 0)
    {
        n += dbg_put_s(&line[n], " at=");
        n += dbg_put_u(&line[n], (uint32_t)s_dbgCmDiff);
    }
    n += dbg_put_s(&line[n], " seq=");
    n += dbg_put_u(&line[n], s_dbgCmSeq);
    n += dbg_put_s(&line[n], " next=");
    n += dbg_put_u(&line[n], s_dir.nextPage);
    n += dbg_put_s(&line[n], " lim=");
    n += dbg_put_u(&line[n], DATA_LAST_PG);
    n += dbg_put_s(&line[n], " map=");
    n += dbg_put_u(&line[n], s_mapCount);
    n += dbg_put_s(&line[n], " ready=");
    n += dbg_put_u(&line[n], (uint32_t)s_ready);
    line[n++] = '\r';
    line[n++] = '\n';
    line[n]   = 0;

    UART_Debug(line);
}


