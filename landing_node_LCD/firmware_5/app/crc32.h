//
//  crc32.h -- CRC-32, the exact polynomial the designer and the host tools use
//  (reflected 0xEDB88320, init/final 0xFFFFFFFF). Bitwise on purpose: it costs 1 ms on a 16 KB
//  object and saves the 1 KB table in a 64 KB flash.
//
#ifndef CRC32_H
#define CRC32_H

#include <stdint.h>

uint32_t CRC32_Calc(const uint8_t *data, uint32_t len);

#endif
