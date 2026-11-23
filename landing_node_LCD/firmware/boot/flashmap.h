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
#define APP_MAX_SIZE         (47UL * FLASH_PAGE_SIZE)
#define APP_END              (APP_BASE + APP_MAX_SIZE)

#define CONFIG_BASE_ADDR     0x0801F000UL          /* keep in sync with config.c CONFIG_BASE */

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
