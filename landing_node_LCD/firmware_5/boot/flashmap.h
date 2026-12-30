//
//  flashmap.h -- the one place that decides the memory split for the LCD node.
//
//  STM32F103R8T6: 64 KB flash, 1 KB pages, 20 KB RAM.
//
//      0x08000000  bootloader      8 KB   pages 0..7
//      0x08002000  application  <= 47 KB  pages 8..30
//      0x0801F000  config page      1 KB  page 31 (the vendor already uses this address)
//
//  The bootloader must never erase pages 0..7 or page 31, and the application must never link
//  below 0x08002000. Both sides include this header, so the two numbers cannot drift apart.
//
#ifndef FLASHMAP_H
#define FLASHMAP_H

#define FLASH_BASE_ADDR      0x08000000UL
#define FLASH_PAGE_SIZE      1024UL

#define BOOT_BASE            0x08000000UL
#define BOOT_SIZE            (8UL * FLASH_PAGE_SIZE)
#define BOOT_END             (BOOT_BASE + BOOT_SIZE)

#define APP_BASE             0x08002000UL
/* The application region runs from APP_BASE to the settings page, i.e. 0x0800FC00 - 0x08002000 = 0xDC00 = 55 KB.
   It used to say 47 KB, which made the bootloader reject a legitimate image above 47 KB while the linker happily
   produced one (linker.ld allows 55 KB). One number, one truth. Measured V2.56 app: 44 804 B, so 11 516 B of
   this region is still free. */
#define APP_MAX_SIZE         (55UL * FLASH_PAGE_SIZE)
#define APP_END              (APP_BASE + APP_MAX_SIZE)

/* The settings page. 64 KB part, 1 KB pages: the last page is 0x0800FC00, NOT 0x0801F000 - that address is past
   the end of this MCU's flash entirely (it belongs to a 128 KB part). Written as 0x0801F000 here while config.c
   used 0x0800FC00, so the bootloader read its flags from a page that does not exist: the documented "stay in
   boot" window never happened, because the flag the application set at 0x0800FC00+ was never seen at 0x0801F000.
   Found in the Phase-1 audit (firmware_2/docs/phase1-audit.md, item A). */
#define CONFIG_BASE_ADDR     0x0800FC00UL          /* keep in sync with config.c CFG_BASE */

/* where a received image is allowed to go */
#define OTA_MIN_ADDR         APP_BASE
#define OTA_MAX_ADDR         APP_END

/* ---- config page layout (word indexes, 32-bit words) -------------------- */
#define CFG_W_VENDOR         0                     /* the vendor ee_packet lives here */
#define CFG_W_MAGIC          64                    /* 'LCD0' when our fields are valid */
#define CFG_W_FLAGS          65                    /* bit0 = stay in boot */
#define CFG_W_ACTIVE_LAYOUT  66
#define CFG_W_MAP_ROWS       67
#define CFG_MAGIC_VALUE      0x3044434CUL          /* "LCD0" little-endian */

#define CFG_FLAG_STAY_BOOT   0x00000001UL

/* ---- bootloader UART protocol (see docs\lcd-node-uart-flash.md) --------- */
#define OTA_SYNC0            0x55
#define OTA_SYNC1            0xAA
#define OTA_UP   'U'                               /* 55 AA 'U' 'P' 01 len32 crc32 */
#define OTA_UP2  'P'
#define OTA_ACK  'A'                               /* 55 AA 'A' 'C' 01 */
#define OTA_ACK2 'C'
#define OTA_OK   'O'                               /* 55 AA 'O' 'K' 01 */
#define OTA_OK2  'K'
#define OTA_NAK  'N'                               /* 55 AA 'N' 'A' 01 err */
#define OTA_NAK2 'A'

#define OTA_ERR_LEN          1
#define OTA_ERR_CRC          2
#define OTA_ERR_FLASH        3
#define OTA_ERR_PAGE         4

#define OTA_BAUD             2000000UL
#define OTA_WAIT_SYNC_MS     300                   /* normal boot: how long to listen */
#define OTA_WAIT_SYNC_STAY   5000                  /* "stay in boot" flag set */

#endif /* FLASHMAP_H */
