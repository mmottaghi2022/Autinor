//
//  disk.h -- the FAT12 volume the Mini-USB exposes to Windows, stored in the NAND.
//
//  This is the vendor's idea (USB Mass Storage over the NAND, see docs\lcd-node-pack-upload-findings.md):
//  the node appears as a removable drive and graphics are copied onto it as ordinary files. The vendor
//  exposes the *whole* chip as the volume with 2 KB blocks; we expose a 4 MB FAT12 volume with 512-byte
//  sectors, because that is what Windows mounts without argument, and we keep the node's own object store
//  (store.c) untouched in the low blocks.
//
//  FAT12 and not FAT16: Windows ignores the FS-type string and decides from the cluster count, and below
//  4085 clusters it reads a 12-bit FAT. 128 clusters of 32 KB is 4 MB, so the FAT is 195 bytes - which
//  also means the whole volume description still fits in RAM.
//
//  Layout of the volume (all numbers of 512-byte sectors):
//      sector 0        boot sector (BPB, label "AUTINOR LCD")
//      sector 1        FAT #1          (128 clusters, 12-bit entries)
//      sector 2        FAT #2          (mirror)
//      sector  3       root directory  (16 entries of 32 bytes)
//      sectors 4..     clusters 2..    (one cluster = 32 KB = 64 sectors)
//
//  The three metadata sectors are held in RAM (2 KB) and written to a dedicated NAND block whenever they
//  change; two such blocks alternate with a sequence byte, so a power cut during a metadata update leaves
//  the previous copy intact.
//
//  The cluster area is mapped in 128 KB *superblocks* (256 sectors = 64 NAND pages). A superblock lives
//  in one physical NAND block; writing a page that is already programmed means the host is re-using an
//  area, so the superblock is relocated: a fresh block is erased, its other 63 pages are copied over
//  512 bytes at a time, and the new page is programmed last. That is the same guarantee the vendor gets
//  from NAND_WriteToNewBlock's copy-back, done with RAM we already have.
//
#ifndef DISK_H
#define DISK_H

#include "app.h"

#define DISK_SECTOR         512
/* 128 clusters x 32 KB = 4 MB. The volume description lives in RAM (boot sector + FAT + root directory
   = 1.5 KB), and the node has 20 KB total, so this is the size that still leaves the stack room to
   breathe. A 854x480 24-bit picture is 1.2 MB, i.e. three of them fit. */
#define DISK_CLUSTERS       128
#define DISK_SEC_PER_CLUS   64                      /* 64 x 512 B = 32 KB           */
#define DISK_RSVD           4                       /* boot + 2 FATs + root dir      */
#define DISK_FAT_SECTORS    1                       /* 128 clusters -> 195 B         */
#define DISK_ROOT_SECTORS   1                       /* 16 entries                    */
#define DISK_DATA_START     DISK_RSVD
#define DISK_SECTOR_COUNT   (DISK_RSVD + (uint32_t)DISK_CLUSTERS * DISK_SEC_PER_CLUS)

#define DISK_SUPER_SECTORS  256                     /* 128 KB superblock             */
#define DISK_SUPERBLOCKS    ((DISK_CLUSTERS * DISK_SEC_PER_CLUS) / DISK_SUPER_SECTORS)

/* the NAND blocks this module owns. 512 is far above anything the object store uses (it is a few MB
   from block 0), and low enough to exist on the 128 MB chip as well as the 256 MB one. */
#define DISK_FIRST_BLOCK    512
#define DISK_SPARE_BLOCKS   32                      /* the relocation pool (was a literal 32 in disk.c) */
/* The highest block this module can EVER touch:
       superblocks   DISK_FIRST_BLOCK + 0 .. DISK_SUPERBLOCKS-1
       spare pool    DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + 0 .. DISK_SPARE_BLOCKS-1
       metadata two  DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + DISK_SPARE_BLOCKS + 0 .. 1
   = 512 + 32 + 32 + 2 - 1 = 577. Checked against the OTA reservation by app/ota_layout_guard.c. */
#define DISK_LAST_BLOCK     (DISK_FIRST_BLOCK + DISK_SUPERBLOCKS + DISK_SPARE_BLOCKS + 1)
#define DISK_META_SEQ       0x4D53444BUL            /* "MDSK" in the metadata header */

int      DISK_Init(void);                           /* mount, or format when there is nothing */
uint8_t  DISK_IsMounted(void);
uint32_t DISK_SectorCount(void);

/* one sector at a time is all the MSC transport asks for, but the SCSI layer may run them back to back */
int      DISK_Read(uint32_t lba, uint8_t *buf);
int      DISK_Write(uint32_t lba, const uint8_t *buf);
void     DISK_Flush(void);                          /* persist the metadata block now */

/* Paint BG<design>.BIN from the volume as the background (raw 24-bit, B/G/R). Returns 1 when a file was
   found and painted, 0 when there is none - the caller then falls back to the stored BGD1 object.
   This is the vendor's image_table/ShowBitmap path: a graphic is a file on the drive. */
uint8_t  DISK_PaintBackground(uint8_t design);

/* print "disk: ..." on the debug UART: geometry, and the files Windows put in the root directory */
void     DISK_DbgPrint(void);
void     DISK_DirList(void);

#endif /* DISK_H */
