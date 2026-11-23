//
//  nand.h -- the parallel NAND (U3, K9F2G08U / S34ML) on the bus it shares with the panel.
//
//  Page = 2048 B + 64 B spare, block = 64 pages. This is the *only* place content is stored, so the
//  rules are strict: one page at a time, status checked after every program and erase.
//
#ifndef NAND_H
#define NAND_H

#include "app.h"

#define NAND_PAGES(pages)   (pages)

uint8_t  NAND_Init(void);
uint32_t NAND_ReadID(void);
uint8_t  NAND_ReadPage(uint8_t *buf, uint32_t page, uint16_t addrInPage, uint16_t len);
uint8_t  NAND_WritePage(const uint8_t *buf, uint32_t page, uint16_t addrInPage, uint16_t len);
uint8_t  NAND_EraseBlock(uint32_t block);
uint8_t  NAND_ReadStatus(void);
void     NAND_DbgPrint(void);                    /* one diagnostic line on the debug UART  */
void     NAND_SelfTest(void);                    /* write/read a scratch page, record result */
void     NAND_SelfTestPrint(void);               /* print the last self-test result         */
uint8_t  NAND_IsErased(uint32_t page);

/* Read `len` bytes at a byte offset inside the NAND and stream them straight into the panel as
   RGB888 pixels. This is how a background is drawn without a framebuffer. */
uint8_t  NAND_StreamToLCD(uint32_t byteAddr, uint32_t len);

#endif
