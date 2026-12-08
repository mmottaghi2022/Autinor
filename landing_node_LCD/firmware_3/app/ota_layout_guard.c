//
//  ota_layout_guard.c -- proves AT COMPILE TIME that the OTA reservation cannot collide with any allocator.
//
//  This file exists because "block 1023 is above the graphics area" is an argument, not a guarantee. The
//  Flash map is now checked by the compiler: if any storage owner could ever reach the reserved block, the
//  application stops building. A silent overlap is exactly how a graphics pack was once overwritten by the
//  FAT volume (V2.26, store.c DATA_LAST_PG) - so the boundary is enforced, not documented.
//
//  It costs nothing at run time: everything here is preprocessor work plus one unreferenced function.
//
#include "app.h"            /* board.h: NAND_PAGES_PER_BLK                                        */
#include "disk.h"           /* DISK_FIRST_BLOCK, DISK_SUPERBLOCKS, DISK_SPARE_BLOCKS, DISK_LAST_BLOCK */
#include "ota_map.h"        /* OTA_AREA_*                                                        */

/* ---- the object store: pages 0 .. 32767, i.e. blocks 0 .. 511 (store.c DATA_LAST_PG) --------------
   NOTE: no casts here. A C cast such as (uint32_t) is not a preprocessor expression, and the compiler
   reports it as "missing binary operator" at whichever header the macro came from - which is how this
   first failed, pointing at disk.h instead of here. */
#define GUARD_STORE_LAST_PAGE   (DISK_FIRST_BLOCK * NAND_PAGES_PER_BLK)      /* 32 768 */

/* ---- the NAND scratch self-test (console 'R') writes block 900 - it must stay below the reservation --- */
#define GUARD_SELFTEST_BLOCK    900

#if (OTA_AREA_FIRST_PAGE % OTA_NAND_PAGES_PER_BLOCK) != 0
#  error "OTA reservation must start on a block boundary"
#endif

#if (OTA_AREA_BLOCK * OTA_NAND_PAGES_PER_BLOCK) != OTA_AREA_FIRST_PAGE
#  error "OTA_AREA_BLOCK and OTA_AREA_FIRST_PAGE disagree"
#endif

#if OTA_AREA_PAGES != OTA_NAND_PAGES_PER_BLOCK
#  error "the OTA reservation must be exactly one erase block"
#endif

/* the two storage owners, in blocks */
#if (GUARD_STORE_LAST_PAGE / OTA_NAND_PAGES_PER_BLOCK) > OTA_AREA_BLOCK
#  error "the graphics store reaches into the OTA reservation"
#endif

#if DISK_LAST_BLOCK >= OTA_AREA_BLOCK
#  error "disk.c can allocate the OTA reserved block"
#endif

#if GUARD_SELFTEST_BLOCK >= OTA_AREA_BLOCK
#  error "the NAND self-test block is inside the OTA reservation"
#endif

/* the reservation must also be inside the part it lives on (W29N01HV: 1024 blocks of 64 pages) */
#if OTA_AREA_BLOCK > 1023u
#  error "OTA_AREA_BLOCK does not exist on a 128 MB W29N01HV (1024 blocks)"
#endif

/* and it must be big enough for the largest application the linker may produce */
#if (OTA_AREA_BYTES - OTA_NAND_PAGE_SIZE) < (55u * 1024u)
#  error "the OTA reservation cannot hold a 55 KB application image plus its header page"
#endif

/* one real symbol so the translation unit is not empty; never called */
unsigned int OTA_LayoutGuard(unsigned int x)
{
    return x + (GUARD_STORE_LAST_PAGE & 0u) + (OTA_AREA_FIRST_PAGE & 0u) + DISK_LAST_BLOCK + GUARD_SELFTEST_BLOCK;
}
