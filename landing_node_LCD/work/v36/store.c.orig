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
static int dir_load(void)
{
    Directory a, b;
    int okA = 0, okB = 0;

    memset(&a, 0, sizeof(a));              /* so the diagnostic line never prints stack garbage */
    memset(&b, 0, sizeof(b));

    if (NAND_ReadPage((uint8_t *)&a, DIR_A_PAGE, 0, (uint16_t)sizeof(a)) == NAND_OK)
        okA = (a.magic == DIR_MAGIC) && (a.crc == CRC32_Calc((uint8_t *)&a, sizeof(a) - 4));
    if (NAND_ReadPage((uint8_t *)&b, DIR_B_PAGE, 0, (uint16_t)sizeof(b)) == NAND_OK)
        okB = (b.magic == DIR_MAGIC) && (b.crc == CRC32_Calc((uint8_t *)&b, sizeof(b) - 4));

    s_dbgAok = (uint8_t)okA;  s_dbgAseq = a.seq;
    s_dbgBok = (uint8_t)okB;  s_dbgBseq = b.seq;

    if (!okA && !okB)
    {
        /* first boot with this firmware: an empty directory in slot A */
        s_dir.magic    = DIR_MAGIC;
        s_dir.seq      = 1;
        s_dir.nextPage = DATA_FIRST_PG;
        s_dir.count    = 0;
        s_dir.rsv      = 0;
        s_dir.crc      = 0;
        s_slot = 0;
        return 0;
    }
    if (okA && (!okB || a.seq >= b.seq)) { s_dir = a; s_slot = 0; }
    else                                 { s_dir = b; s_slot = 1; }
    if (s_dir.nextPage < DATA_FIRST_PG)
        s_dir.nextPage = DATA_FIRST_PG;
    return 0;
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
    {
        s_dbgCmCode = 1;                             /* block erase refused            */
        return -1;
    }
    if (NAND_WritePage((uint8_t *)&s_dir, page, 0, (uint16_t)sizeof(s_dir)) != NAND_OK)
    {
        s_dbgCmCode = 2;                             /* page write refused             */
        return -1;
    }

    /* Read the page straight back and compare it with what we meant to write.
       A directory we cannot read is a directory that was never committed, and reporting "committed"
       for it is exactly the lie that made a good upload look like an empty node on the next reset. */
    memset(&rb, 0, sizeof(rb));
    if (NAND_ReadPage((uint8_t *)&rb, page, 0, (uint16_t)sizeof(rb)) != NAND_OK)
    {
        s_dbgCmCode = 3;                             /* written, read-back refused     */
        return -1;
    }
    for (i = 0; i < (uint16_t)sizeof(s_dir); i++)
    {
        if (((uint8_t *)&rb)[i] != ((uint8_t *)&s_dir)[i])
        {
            s_dbgCmCode = 4;                         /* written, read-back differs     */
            s_dbgCmDiff = (int16_t)i;
            return -1;
        }
    }

    s_dbgCmCode = 0;
    s_slot = next;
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

/* V2.26: how many live entries overlap [pg, pg+pages). */
static uint8_t dir_overlaps(uint32_t pg, uint32_t pages)
{
    uint16_t i;

    for (i = 0; i < s_dir.count && i < ENT_MAX; i++)
    {
        DirEnt *e = &s_dir.ent[i];

        if (e->used != SLOT_USED || !e->pages)
            continue;
        if ((uint32_t)e->startPage < pg + pages && pg < (uint32_t)e->startPage + e->pages)
            return 1;
    }
    return 0;
}

/* V2.26: take out of the directory every entry whose pages are about to be erased. A page can only be
   programmed once, so reusing a block destroys whatever lived in it; an entry left behind then serves the
   *next* occupant's bytes under the old name. That is not a theoretical hazard - it is how a 24-bit
   BGD1 turned into FAT debris and a black background. Dropping the entries is safe because a pack
   re-sends every object it names. */
static uint8_t dir_drop_range(uint32_t pg, uint32_t pages)
{
    uint16_t i;
    uint8_t  dropped = 0;

    for (i = 0; i < s_dir.count && i < ENT_MAX; i++)
    {
        DirEnt *e = &s_dir.ent[i];

        if (e->used != SLOT_USED || !e->pages)
            continue;
        if ((uint32_t)e->startPage >= pg + pages || pg >= (uint32_t)e->startPage + e->pages)
            continue;

        UART_Debug("store: pages reused, dropping object ");
        UART_DebugNum(e->kind);
        UART_Debug("[");
        UART_DebugNum(e->index);
        UART_Debug("]\r\n");
        e->used = 0;
        dropped = 1;
    }
    return dropped;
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
    s_upStart   = (s_dir.nextPage + NAND_PAGES_PER_BLK - 1) / NAND_PAGES_PER_BLK * NAND_PAGES_PER_BLK;
    /* V2.14: the append pointer only ever grew, so a region that refuses a page program (worn / bad block)
       made every later big object fail at that page - "NAK 1 at frame 480" on a 166 KB font, and the 1.2 MB
       picture never landed at all. After one refusal the next upload restarts at the first data block. A
       full pack re-uploads every object, so nothing live is lost; the blocks there are erased below. */
    if (s_needWrap)
    {
        s_upStart  = DATA_FIRST_PG;
        s_needWrap = 0;
        UART_Debug("store: wrapping to the first data block\r\n");
    }
    {
        uint32_t blocks = (s_upPages + NAND_PAGES_PER_BLK - 1) / NAND_PAGES_PER_BLK;
        uint32_t b;

        /* V2.26: the fence. Without it the log walked past the end of the object area and into the FAT
           volume (disk.c, block 512 = 64 MB), where it erased the disk's metadata and read FAT bytes back
           as an object. Wrap instead - and if the object cannot fit even from the first data block, say so
           here rather than write half of it over the volume. */
        if (s_upStart + blocks * NAND_PAGES_PER_BLK > DATA_LAST_PG)
        {
            s_upStart = DATA_FIRST_PG;
            UART_Debug("store: object area full, wrapping to the first data block\r\n");
            if (blocks * NAND_PAGES_PER_BLK > DATA_LAST_PG - DATA_FIRST_PG)
            {
                s_upOn = 0;
                return 9;                /* the object is larger than the whole object area */
            }
        }

        /* These pages are about to be erased, so anything the directory still points at in them is dead.
           Take the entries out first and commit that, so a failed upload cannot leave the node serving
           bytes that are no longer the object's. */
        if (dir_overlaps(s_upStart, blocks * NAND_PAGES_PER_BLK))
        {
            (void)dir_drop_range(s_upStart, blocks * NAND_PAGES_PER_BLK);
            if (dir_commit() != 0)
            {
                s_upOn = 0;
                return 9;                /* keep the old picture rather than erase into a stale directory */
            }
            store_refresh();             /* the map / "ready" may have just lost an object */
        }

        for (b = 0; b < blocks; b++)
            if (NAND_EraseBlock((s_upStart / NAND_PAGES_PER_BLK) + b) != NAND_OK)
            {
                s_upOn = 0;
                return 9;                /* cannot erase the target block */
            }
    }
    s_upOn      = 1;
    return 0;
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
    DirEnt e;

    if (!s_upOn)
        return 7;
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

    if (dir_put(&e) != 0)
        return 8;                        /* directory full */
    s_dir.nextPage = s_upStart + s_upPages;
    if (dir_commit() != 0)
        return 6;                        /* the old directory is still live */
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
        return -1;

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


