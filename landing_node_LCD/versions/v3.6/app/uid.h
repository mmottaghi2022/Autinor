//
//  uid.h -- the permanent identity of the board: the STM32 factory 96-bit unique device ID.
//
//  The UID is READ-ONLY ROM inside the MCU (wafer X/Y, lot, serial). It is the identity of the physical
//  controller, so:
//
//      UID     = who this board IS        (never written, survives every flash and every wipe)
//      floor   = where it is installed    (config page, reassignable)
//      name    = what the installer calls it
//
//  A replacement board therefore arrives as a NEW UID even when it is fitted on the same floor, which is
//  exactly what the commissioning milestone asks for.
//
#ifndef UID_H
#define UID_H

#include <stdint.h>

#define UID_WORDS   3
#define UID_BYTES   12

/* Latch the 96 bits once, early in main(). Reading it later is unnecessary: the value cannot change. */
void            UID_Read(void);

/* The 12 bytes exactly as the silicon presents them (little-endian words). Never NULL. */
const uint8_t  *UID_Bytes(void);

/* One of the three 32-bit words, 0..2. */
uint32_t        UID_Word(uint8_t i);

/* Low 32 bits. Short enough for a CAN frame; NOT unique by itself - the host must treat a tag collision as
   "ask both nodes for their full UID", which is why the full UID is what the protocol carries. */
uint32_t        UID_Tag(void);

/* "AABBCCDDEEFF001122334455" + NUL. The buffer must hold 25 characters. */
void            UID_Hex(char *out25);

/* Full 96-bit compare against a 12-byte blueprint (used by UID-targeted commands). */
int             UID_Matches(const uint8_t *want12);

#endif /* UID_H */
