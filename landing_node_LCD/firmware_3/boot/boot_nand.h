//
//  boot_nand.h -- the bootloader's read-only NAND access (Stage 1 of the V3.0 OTA work).
//
//  Kept in the bootloader on purpose: it can read the reserved block described in shared\ota_map.h without
//  any application code having run first, which is what makes the "program flash from a staged image, and
//  repeat after a power cut" design possible.
//
//  It cannot write or erase. The bootloader gets a separate, later, write path; keeping this one read-only
//  means a mistake in the read code can never destroy graphics, the FAT volume or a staged image.
//
#ifndef BOOT_NAND_H
#define BOOT_NAND_H

#include <stdint.h>
#include "ota_map.h"

#define BOOTNAND_PAGE_SIZE          OTA_NAND_PAGE_SIZE
#define BOOTNAND_PAGES_PER_BLOCK    OTA_NAND_PAGES_PER_BLOCK

#define BOOTNAND_OK                 0
#define BOOTNAND_FAIL               1

/* Bring up GPIOB/GPIOC and the shared bus from reset state, reset the chip and read its ID.
   Returns the 4-byte ID, or 0 when the chip does not answer (that is the "cannot use it" answer). */
uint32_t BOOTNAND_Probe(void);

/* Read `len` bytes of one page from byte 0 into buf (len <= 2048). No status-byte poll - see boot_nand.c. */
uint8_t  BOOTNAND_ReadPage(uint32_t page, uint8_t *buf, uint16_t len);

/* Last spare byte read by ReadSpare0 (0xFF = erased/factory good). */
uint8_t  BOOTNAND_ReadSpare0(uint32_t page);

/* Factory bad-block marker in the spare area of page 0 of the block. 1 = bad. */
uint8_t  BOOTNAND_IsBadBlock(uint32_t block);

#endif /* BOOT_NAND_H */
