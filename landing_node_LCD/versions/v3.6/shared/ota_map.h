//
//  ota_map.h -- ONE definition of the OTA staging area, shared by the application and the bootloader.
//
//  Both builds include this file (firmware_2\shared on the include path), because the whole point of the
//  Phase-1 audit was that two copies of the same address drift apart. There is one reserved NAND block and
//  exactly one owner of it: the bootloader for the destructive steps, the application only through OTA_*.
//
//  NAND geometry.
//    page 2048 B + 64 B spare, 64 pages per block, block = 128 KiB   (app/board.h, app/nand.c)
//    device: the node answers NAND_ReadID() = 0x9500F1EF, which is read byte by byte into a uint32, so the
//    ID sequence is  EF F1 00 95  ->  0xEF = JEDEC manufacturer "Winbond", 0xF1 = W29N01H device code.
//    That is a W29N01HV: 1 Gbit = 128 MB = 1024 blocks = 65 536 pages. It matches the physical marking and
//    the "128 MB chip" note in disk.h. (An earlier draft of this file said S34ML02G / 256 MB / 2048 blocks,
//    taken from a COMMENT in nand.h - the ID on the wire says otherwise. Corrected.)
//
//  THE RESERVED BLOCK: block 1023 (pages 65 472..65 535) - the last block of the part.
//  Every storage allocator in the firmware stays strictly below it. Verified line by line, not assumed:
//
//      owner                                  blocks          pages
//      store directory (A/B slots)            0 .. 1          0 .. 127
//      graphics objects                       2 .. 511        128 .. 32 767
//      FAT12 volume, 32 superblocks           512 .. 543      32 768 .. 34 815
//      FAT spare pool (32 blocks)             544 .. 575      34 816 .. 36 863
//      FAT metadata A/B                       576 .. 577      36 864 .. 36 991
//      NAND scratch self-test (console 'R')    900            57 600 .. 57 663
//      ------- unused -------                 578 .. 1022
//      THIS OTA IMAGE                         1023            65 472 .. 65 535
//
//  Those numbers are enforced at compile time by app/ota_layout_guard.c: if any allocator could ever reach
//  block 1023, the application stops building. Being "above the graphics region" is not the argument; the
//  argument is that DISK_LAST_BLOCK < OTA_AREA_BLOCK and DATA_LAST_PG <= 32 768, checked by the compiler.
//
//  One block = 128 KiB, which holds the current 45 KB image with room for the header and for growth to the
//  55 KB application limit. The last block is a common place for a factory bad-block marker, so the block is
//  TESTED (BOOTNAND_IsBadBlock) before anything is staged - and if it is bad the system reports it.
//
#ifndef OTA_MAP_H
#define OTA_MAP_H

// ------------------------------------------------------------- NAND geometry
#define OTA_NAND_PAGE_SIZE       2048u
#define OTA_NAND_SPARE_SIZE      64u
#define OTA_NAND_PAGES_PER_BLOCK 64u
#define OTA_NAND_BLOCK_BYTES     (OTA_NAND_PAGE_SIZE * OTA_NAND_PAGES_PER_BLOCK)   /* 131 072 */

// ------------------------------------------------------- the reserved block
#define OTA_AREA_BLOCK           1023u
#define OTA_AREA_FIRST_PAGE      (OTA_AREA_BLOCK * OTA_NAND_PAGES_PER_BLOCK)      /* 65 472 */
#define OTA_AREA_PAGES           OTA_NAND_PAGES_PER_BLOCK                          /* 64     */
#define OTA_AREA_BYTES           OTA_NAND_BLOCK_BYTES                              /* 128 KiB */

// ------------------------------------------------------------ image header
//  Stored in the first page of the reserved block. It is never overwritten in place: a new image always
//  starts by erasing the block and writing header + data, so a torn write can never look complete.
#define OTA_MAGIC                0x32464E4CUL        /* "LNF2" little-endian */

#define OTA_STATE_EMPTY          0xFFFFFFFFUL        /* erased block: nothing staged                 */
#define OTA_STATE_RECEIVING      0x52454356UL        /* "RECV" - transfer in progress               */
#define OTA_STATE_READY          0x52454159UL        /* "READY" - complete, CRC verified            */
#define OTA_STATE_PROGRAMMING    0x50524F47UL        /* "PROG" - the bootloader is writing flash    */
#define OTA_STATE_VERIFIED       0x56455249UL        /* "VERI" - flash re-read identical            */
#define OTA_STATE_FAILED         0x4641494CUL        /* "FAIL" - do not boot from this image        */

typedef struct {
    uint32_t magic;             // OTA_MAGIC
    uint32_t state;             // OTA_STATE_*
    uint32_t imageLen;          // bytes of image that follow the header page
    uint32_t imageCrc;          // CRC32 over those bytes
    uint32_t versionMajor;
    uint32_t versionMinor;
    uint32_t targetMcu;         // 0x0410 = STM32F103 medium density
    uint32_t appBase;           // must equal 0x08002000
    uint32_t buildId;           // free-form, for the bench log
    uint32_t headerCrc;         // CRC32 over the fields above
} OtaHeader;

// ------------------------------------------------------------- who may write
//  The bootloader writes the header (destroy step). The application only ever reads it, so a bug in the
//  upload path cannot mark a half-received image as READY.
//
//  The staging area is NOT reusable when flash programming finished: OTA_STATE_VERIFIED stays until the new
//  application has actually started and run (see decision 1). Only then does it become OTA_STATE_EMPTY.
#define OTA_FLAG_REUSABLE_AFTER_RUN 0x00000001UL   /* clear only once the new app reports itself running */

#endif /* OTA_MAP_H */
