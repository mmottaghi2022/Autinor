//
//  disk.c -- see disk.h. FAT16 in the NAND, so Windows can copy files onto the node like a USB stick.
//
#include "disk.h"
#include "nand.h"
#include "lcd.h"
#include "uart.h"
#include <string.h>

#define PAGES_PER_BLOCK     64
#define SUPER_PAGES         (DISK_SUPER_SECTORS / 4)        /* 256 sectors = 64 pages */
#define META_A              (DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + 32)
#define META_B              (META_A + 1)
#define DISK_HEADER_LEN     (8 + DISK_SUPERBLOCKS * 2)      /* magic, seq, map        */
#define SPARE_BLOCKS        DISK_SPARE_BLOCKS               /* declared in disk.h, so the guard can see it */

static uint8_t  s_boot[DISK_SECTOR];
static uint8_t  s_fat[DISK_FAT_SECTORS * DISK_SECTOR];
static uint8_t  s_dir[DISK_SECTOR];
/* one 512-byte scratch sector: the metadata header when saving, a page chunk when relocating */
static uint8_t  s_scratch[DISK_SECTOR];

static uint16_t s_map[DISK_SUPERBLOCKS];
static uint8_t  s_mounted;
static uint8_t  s_dirty;
static uint16_t s_metaBlock;
static uint8_t  s_metaSeq;
static uint16_t s_spareUsed;

/* The superblock we have programmed since the last mount/erase, and which of its 64 pages are occupied.
   This is what turns "the host wrote this sector a second time" into a relocation instead of a second
   program of a page that is already programmed (which would silently corrupt it). */
static int32_t  s_touchSb = -1;
static uint32_t s_touchLo, s_touchHi;

static void put16(uint8_t *p, uint32_t off, uint16_t v)
{
    p[off] = (uint8_t)(v & 0xFF);
    p[off + 1] = (uint8_t)(v >> 8);
}

static void put32(uint8_t *p, uint32_t off, uint32_t v)
{
    p[off] = (uint8_t)(v & 0xFF);
    p[off + 1] = (uint8_t)((v >> 8) & 0xFF);
    p[off + 2] = (uint8_t)((v >> 16) & 0xFF);
    p[off + 3] = (uint8_t)((v >> 24) & 0xFF);
}

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// ------------------------------------------------------------------ format ---
static void disk_format(void)
{
    uint32_t i;

    memset(s_boot, 0, sizeof s_boot);
    s_boot[0] = 0xEB;
    s_boot[1] = 0x3C;
    s_boot[2] = 0x90;
    memcpy(&s_boot[3], "MSDOS5.0", 8);
    put16(s_boot, 11, DISK_SECTOR);                 /* bytes per sector         */
    s_boot[13] = DISK_SEC_PER_CLUS;                 /* 64 -> 32 KB clusters     */
    put16(s_boot, 14, 1);                           /* reserved: the boot sector alone - the two FATs
                                                       and the root directory follow it, so 4 here (which
                                                       DISK_RSVD means for *our* address arithmetic) would
                                                       point Windows' FAT driver at the wrong sector */
    s_boot[16] = 2;                                 /* two FATs                 */
    put16(s_boot, 17, DISK_ROOT_SECTORS * 16);      /* 16 root entries          */
    put16(s_boot, 19, 0);                           /* totsec16: use the 32-bit */
    s_boot[21] = 0xF8;                              /* fixed disk               */
    put16(s_boot, 22, DISK_FAT_SECTORS);
    put16(s_boot, 24, 63);                          /* sectors per track        */
    put16(s_boot, 26, 255);                         /* heads                    */
    put32(s_boot, 28, 0);                           /* hidden sectors           */
    put32(s_boot, 32, DISK_SECTOR_COUNT);
    s_boot[36] = 0x80;                              /* drive number             */
    s_boot[38] = 0x29;                              /* extended boot signature  */
    put32(s_boot, 39, 0x4C43444CUL);                /* volume id 'LCDC'         */
    memcpy(&s_boot[43], "AUTINOR LCD", 11);
    /* FAT12, not FAT16: Windows picks the flavour from the cluster count (below 4085 = FAT12), whatever
       this string says. 128 clusters of 32 KB is a 4 MB volume, so the FAT is 12-bit and only 195 bytes. */
    memcpy(&s_boot[54], "FAT12   ", 8);
    s_boot[510] = 0x55;
    s_boot[511] = 0xAA;

    memset(s_fat, 0, sizeof s_fat);
    s_fat[0] = 0xF8;                                /* media byte + end marker (FAT12: 0xFF8, 0xFFF) */
    s_fat[1] = 0xFF;
    s_fat[2] = 0xFF;

    memset(s_dir, 0, sizeof s_dir);

    for (i = 0; i < DISK_SUPERBLOCKS; i++)
        s_map[i] = (uint16_t)(DISK_FIRST_BLOCK + i);
    s_spareUsed = 0;
    s_touchSb = -1;
    s_dirty = 1;
}

// ---------------------------------------------------------------- metadata ---
/* Two blocks alternate, so the previous volume description survives a power cut in the middle of an
   update. The header page carries the magic, a sequence byte and the superblock map; the next three
   pages are the boot sector, the FAT and the root directory. */
static void meta_save(void)
{
    uint16_t target = (s_metaBlock == META_A) ? META_B : META_A;
    uint32_t base;
    uint16_t i;

    memset(s_scratch, 0xFF, DISK_HEADER_LEN);
    put32(s_scratch, 0, DISK_META_SEQ);
    for (i = 0; i < DISK_SUPERBLOCKS; i++)
        put16(s_scratch, (uint32_t)(8 + i * 2), s_map[i]);

    s_metaSeq++;
    s_scratch[4] = s_metaSeq;

    UART_Debug("disk: meta erase\r\n");
    if (NAND_EraseBlock(target) != NAND_OK)
    {
        UART_Debug("disk: metadata erase failed\r\n");
        return;
    }
    base = (uint32_t)target * PAGES_PER_BLOCK;
    NAND_WritePage(s_scratch, base + 0, 0, (uint16_t)DISK_HEADER_LEN);
    NAND_WritePage(s_boot, base + 1, 0, DISK_SECTOR);
    NAND_WritePage(s_fat, base + 2, 0, (uint16_t)(DISK_FAT_SECTORS * DISK_SECTOR));
    NAND_WritePage(s_dir, base + 3, 0, DISK_SECTOR);
    UART_Debug("disk: meta written\r\n");

    s_metaBlock = target;
    s_dirty = 0;
}

static uint8_t meta_try(uint16_t block, uint8_t *seqOut)
{
    uint32_t base = (uint32_t)block * PAGES_PER_BLOCK;
    uint16_t i;

    if (NAND_ReadPage(s_scratch, base + 0, 0, (uint16_t)DISK_HEADER_LEN) != NAND_OK)
        return 0;
    if (get32(s_scratch) != DISK_META_SEQ)
        return 0;

    for (i = 0; i < DISK_SUPERBLOCKS; i++)
        s_map[i] = (uint16_t)(s_scratch[8 + i * 2] | ((uint16_t)s_scratch[9 + i * 2] << 8));

    if (NAND_ReadPage(s_boot, base + 1, 0, DISK_SECTOR) != NAND_OK)
        return 0;
    if (NAND_ReadPage(s_fat, base + 2, 0, (uint16_t)(DISK_FAT_SECTORS * DISK_SECTOR)) != NAND_OK)
        return 0;
    if (NAND_ReadPage(s_dir, base + 3, 0, DISK_SECTOR) != NAND_OK)
        return 0;

    *seqOut = s_scratch[4];
    return 1;
}

int DISK_Init(void)
{
    uint8_t seqA = 0, seqB = 0, okA, okB;

    s_mounted = 0;
    s_metaSeq = 0;
    s_metaBlock = META_A;
    s_spareUsed = 0;
    s_touchSb = -1;

    /* V2.45: each NAND step says so. A board with vendor content on its NAND went silent inside this
       function and "disk: no volume, formatting" never appeared, so the possibilities - read meta A, read
       meta B, erase a metadata block, write it back - have to be told apart on the console. */
    UART_Debug("disk: meta A\r\n");
    okA = meta_try(META_A, &seqA);
    if (okA)
    {
        s_metaBlock = META_A;
        s_metaSeq = seqA;
    }
    UART_Debug("disk: meta B\r\n");
    okB = meta_try(META_B, &seqB);
    if (okB && (!okA || seqB >= seqA))
    {
        s_metaBlock = META_B;
        s_metaSeq = seqB;
        if (!meta_try(META_B, &seqB))
            okB = 0;
    }

    if (!okA && !okB)
    {
        UART_Debug("disk: no volume, formatting\r\n");
        disk_format();
        s_metaBlock = META_B;           /* save() writes the other one, A */
        s_metaSeq = 0;
        meta_save();
    }

    s_mounted = 1;
    return 0;
}

uint8_t DISK_IsMounted(void)
{
    return s_mounted;
}

uint32_t DISK_SectorCount(void)
{
    return DISK_SECTOR_COUNT;
}

void DISK_Flush(void)
{
    if (s_mounted && s_dirty)
        meta_save();
}

// ------------------------------------------------------------ sector access ---
/* The volume description is RAM: boot (0), FAT1 (1..3), FAT2 (4..6, same RAM as FAT1), root dir (7). */
static uint8_t *meta_sector(uint32_t lba)
{
    uint32_t fatFirst = 1;
    uint32_t fatLast = fatFirst + DISK_FAT_SECTORS;

    if (lba == 0)
        return s_boot;
    if (lba >= fatFirst && lba < fatLast)
        return &s_fat[(lba - fatFirst) * DISK_SECTOR];
    if (lba >= fatLast && lba < fatLast + DISK_FAT_SECTORS)
        return &s_fat[(lba - fatLast) * DISK_SECTOR];
    if (lba == DISK_DATA_START - DISK_ROOT_SECTORS)
        return s_dir;
    return 0;
}

int DISK_Read(uint32_t lba, uint8_t *buf)
{
    uint8_t *p;
    uint32_t d, sb, off, phys, page, soff;

    if (!s_mounted || lba >= DISK_SECTOR_COUNT)
        return -1;

    p = meta_sector(lba);
    if (p)
    {
        memcpy(buf, p, DISK_SECTOR);
        return 0;
    }

    d = lba - DISK_DATA_START;
    sb = d / DISK_SUPER_SECTORS;
    off = d % DISK_SUPER_SECTORS;
    if (sb >= DISK_SUPERBLOCKS)
        return -1;

    phys = s_map[sb];
    page = phys * PAGES_PER_BLOCK + off / 4;
    soff = (off % 4) * DISK_SECTOR;
    return (NAND_ReadPage(buf, page, (uint16_t)soff, DISK_SECTOR) == NAND_OK) ? 0 : -1;
}

static uint32_t alloc_block(void)
{
    uint32_t b;

    if (s_spareUsed >= SPARE_BLOCKS)
    {
        UART_Debug("disk: out of spare blocks\r\n");
        s_spareUsed = 0;
    }
    b = (uint32_t)DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + s_spareUsed;
    s_spareUsed++;
    return b;
}

/* A fresh block gets the other pages copied into it 512 bytes at a time, then the host's page last.
   Cost is ~63 pages of read+program (~100 ms); it only happens when the host re-uses an area. */
static int relocate(uint32_t sb, uint32_t oldPhys, uint32_t pageInBlock,
                    const uint8_t *data, uint16_t soff)
{
    uint32_t newBlk = alloc_block();
    uint32_t q, c;

    if (NAND_EraseBlock(newBlk) != NAND_OK)
    {
        UART_Debug("disk: relocate erase failed\r\n");
        return -1;
    }

    for (q = 0; q < PAGES_PER_BLOCK; q++)
    {
        if (q == pageInBlock)
            continue;
        for (c = 0; c < 4; c++)
        {
            if (NAND_ReadPage(s_scratch, oldPhys * PAGES_PER_BLOCK + q,
                              (uint16_t)(c * DISK_SECTOR), DISK_SECTOR) != NAND_OK)
                return -1;
            if (NAND_WritePage(s_scratch, newBlk * PAGES_PER_BLOCK + q,
                               (uint16_t)(c * DISK_SECTOR), DISK_SECTOR) != NAND_OK)
                return -1;
        }
        IWDG->KR = 0xAAAA;              /* a full relocation is far longer than the watchdog period */
    }

    if (NAND_WritePage(data, newBlk * PAGES_PER_BLOCK + pageInBlock, soff, DISK_SECTOR) != NAND_OK)
        return -1;

    s_map[sb] = (uint16_t)newBlk;
    s_touchSb = (int32_t)sb;
    s_touchLo = 0xFFFFFFFFUL;
    s_touchHi = 0xFFFFFFFFUL;
    s_dirty = 1;
    meta_save();                        /* the map must be durable before we rely on it */
    return 0;
}

int DISK_Write(uint32_t lba, const uint8_t *buf)
{
    uint8_t *p;
    uint32_t d, sb, off, phys, page, soff;
    uint32_t bit, busy;

    if (!s_mounted || lba >= DISK_SECTOR_COUNT)
        return -1;

    p = meta_sector(lba);
    if (p)
    {
        memcpy(p, buf, DISK_SECTOR);
        s_dirty = 1;
        meta_save();
        return 0;
    }

    d = lba - DISK_DATA_START;
    sb = d / DISK_SUPER_SECTORS;
    off = d % DISK_SUPER_SECTORS;
    if (sb >= DISK_SUPERBLOCKS)
        return -1;

    phys = s_map[sb];
    page = off / 4;
    soff = (off % 4) * DISK_SECTOR;

    if (s_touchSb == (int32_t)sb)
    {
        busy = (page < 32) ? ((s_touchLo >> page) & 1u) : ((s_touchHi >> (page - 32)) & 1u);
        if (busy)
            return relocate(sb, phys, page, buf, (uint16_t)soff);
    }
    else if (!NAND_IsErased(phys * PAGES_PER_BLOCK + page))
    {
        return relocate(sb, phys, page, buf, (uint16_t)soff);
    }
    else
    {
        s_touchSb = (int32_t)sb;
        s_touchLo = 0;
        s_touchHi = 0;
    }

    if (NAND_WritePage(buf, phys * PAGES_PER_BLOCK + page, (uint16_t)soff, DISK_SECTOR) != NAND_OK)
    {
        s_touchSb = -1;
        return -1;
    }

    bit = 1UL << (page & 31);
    if (page < 32)
        s_touchLo |= bit;
    else
        s_touchHi |= bit;
    return 0;
}

// ------------------------------------------------------------------ console ---
void DISK_DbgPrint(void)
{
    uint32_t i;

    UART_Debug("disk: ");
    if (!s_mounted)
    {
        UART_Debug("not mounted\r\n");
        return;
    }
    UART_DebugNum(DISK_SECTOR_COUNT * DISK_SECTOR / (1024UL * 1024UL));
    UART_Debug(" MB FAT12, ");
    UART_DebugNum(DISK_CLUSTERS);
    UART_Debug(" clusters x 32 KB, meta seq ");
    UART_DebugNum(s_metaSeq);
    UART_Debug(", spares ");
    UART_DebugNum(s_spareUsed);
    UART_Debug("\r\n");
    for (i = 0; i < 4; i++)
    {
        UART_Debug("  sb");
        UART_DebugNum(i);
        UART_Debug(" -> blk ");
        UART_DebugNum(s_map[i]);
        if (i == 3)
            UART_Debug("\r\n");
    }
}

// ------------------------------------------------------------ a file on glass ---
/* the FAT12 chain of a cluster, or 0xFFFF at the end of the file */
static uint16_t fat_next(uint16_t cluster)
{
    uint32_t off = (uint32_t)cluster + ((uint32_t)cluster / 2);
    uint16_t v;

    if (off + 1 >= (uint32_t)DISK_FAT_SECTORS * DISK_SECTOR)
        return 0xFFFF;

    if (cluster & 1u)
        v = (uint16_t)((s_fat[off] >> 4) | ((uint16_t)s_fat[off + 1] << 4));
    else
        v = (uint16_t)(s_fat[off] | ((uint16_t)(s_fat[off + 1] & 0x0F) << 8));
    return v;
}

/* find "BG<n>.BIN" in the root directory; returns the entry index, or -1 */
static int find_bg(uint8_t design)
{
    char want[11];
    uint32_t e, k;

    for (k = 0; k < 11; k++)
        want[k] = ' ';
    want[0] = 'B';
    want[1] = 'G';
    want[2] = (char)('0' + (design % 10));
    want[8] = 'B';
    want[9] = 'I';
    want[10] = 'N';

    for (e = 0; e < DISK_ROOT_SECTORS * 16; e++)
    {
        const uint8_t *p = &s_dir[e * 32];

        if (p[0] == 0x00)
            break;
        if (p[0] == 0xE5 || p[11] == 0x0F || (p[11] & 0x10))
            continue;
        for (k = 0; k < 11; k++)
            if ((char)p[k] != want[k])
                break;
        if (k == 11)
            return (int)e;
    }
    return -1;
}

/* Paint BG<design>.BIN from the volume as the background: raw 24-bit pixels, B, G, R on the wire, the
   same order the pack's RLE_RAW24 uses. This is the vendor's model (image_table -> ShowBitmap): the
   graphic is a file, so putting a new one on the drive with Explorer is all it takes.
   Returns 1 when a file was found and painted, 0 when there is none (the caller falls back to BGD1). */
uint8_t DISK_PaintBackground(uint8_t design)
{
    uint8_t carry[3];
    uint8_t cn = 0;
    uint32_t need, left, i;
    uint32_t e, size, cluster;
    const uint8_t *ent;

    if (!s_mounted)
        return 0;

    e = (uint32_t)find_bg(design);
    if ((int)e < 0)
        return 0;

    ent     = &s_dir[e * 32];
    size    = get32(&ent[28]);
    cluster = (uint32_t)(ent[26] | ((uint16_t)ent[27] << 8));
    need    = (uint32_t)LCD_W * LCD_H * 3u;

    if (size < need || cluster < 2)
        return 0;

    UART_Debug("bg: file BG");
    UART_DebugNum(design);
    UART_Debug(".BIN ");
    UART_DebugNum(size);
    UART_Debug(" B\r\n");

    LCD_Window(0, 0, LCD_W, LCD_H);

    left = need;
    while (left >= 3 && cluster >= 2 && cluster < 0xFFF8u)
    {
        uint32_t s;

        for (s = 0; s < DISK_SEC_PER_CLUS && left >= 3; s++)
        {
            uint32_t lba = (uint32_t)DISK_DATA_START + (cluster - 2) * DISK_SEC_PER_CLUS + s;

            if (DISK_Read(lba, s_scratch) != 0)
                return 1;                   /* painted what we could; do not fall back mid-screen */

            for (i = 0; i < DISK_SECTOR && left >= 3; i++)
            {
                carry[cn++] = s_scratch[i];
                if (cn == 3)
                {
                    uint32_t c = (uint32_t)carry[0] | ((uint32_t)carry[1] << 8) |
                                 ((uint32_t)carry[2] << 16);

                    LCD_PIXEL_INLINE(c);           /* 0x00BBGGRR: B, G, R - the node's own order */
                    cn    = 0;
                    left -= 3;
                }
            }
            IWDG->KR = 0xAAAA;
        }
        cluster = fat_next((uint16_t)cluster);
    }

    return 1;
}

/* "dir:" - the files Windows left in the root directory (8.3 names, as they are stored) */
void DISK_DirList(void)
{
    uint32_t e;

    if (!s_mounted)
    {
        UART_Debug("dir: no volume\r\n");
        return;
    }

    UART_Debug("dir: ");
    for (e = 0; e < DISK_ROOT_SECTORS * 16; e++)
    {
        const uint8_t *p = &s_dir[e * 32];
        char name[13];
        int n = 0, k;

        if (p[0] == 0x00)
            break;
        if (p[0] == 0xE5 || p[11] == 0x0F)
            continue;

        for (k = 0; k < 8 && p[k] != ' '; k++)
            name[n++] = (char)p[k];
        if (p[8] != ' ')
        {
            name[n++] = '.';
            for (k = 8; k < 11 && p[k] != ' '; k++)
                name[n++] = (char)p[k];
        }
        name[n] = 0;
        if (!(p[11] & 0x10))
        {
            UART_Debug(name);
            UART_Debug(" ");
            UART_DebugNum(get32(&p[28]));
            UART_Debug(" B  ");
        }
    }
    UART_Debug("\r\n");
}
