//
//  crc32.c -- see crc32.h. Must match tools/lcd-upload.js and Lcd_node_gui/index.html byte for byte:
//  a mismatch here is the difference between "committed" and "NAK 5" on every upload.
//
#include "crc32.h"

uint32_t CRC32_Calc(const uint8_t *data, uint32_t len)
{
    uint32_t crc = 0xFFFFFFFFUL;
    uint32_t i;
    uint8_t  k;

    for (i = 0; i < len; i++)
    {
        crc ^= data[i];
        for (k = 0; k < 8; k++)
        {
            if (crc & 1UL)
                crc = (crc >> 1) ^ 0xEDB88320UL;
            else
                crc >>= 1;
        }
    }
    return crc ^ 0xFFFFFFFFUL;
}
