//
//  uid.c -- read the STM32F103 factory unique device ID.
//
//  Address check (this matters, and the milestone asked for it explicitly): the STM32F103 reference manual
//  places the 96-bit unique device ID at 0x1FFFF7E8 for the medium-density family, which is what the
//  STM32F103R8T6 is - three consecutive 32-bit words at 0x1FFFF7E8 / 0x1FFFF7EC / 0x1FFFF7F0. It is NOT at
//  0x1FFF7A10 (that is the F4 address) and it is not the 0x1FFFF7F4 "flash size" word.
//
//  Read-only: nothing here writes flash or NAND. The value is latched once because it can never change.
//
#include "uid.h"

#define UID_BASE_ADDR   0x1FFFF7E8UL

static uint8_t  s_uid[UID_BYTES];
static uint8_t  s_read;

void UID_Read(void)
{
    const volatile uint32_t *p = (const volatile uint32_t *)UID_BASE_ADDR;
    uint8_t i, b;

    for (i = 0; i < UID_WORDS; i++)
    {
        uint32_t w = p[i];
        for (b = 0; b < 4; b++)
            s_uid[i * 4 + b] = (uint8_t)((w >> (8 * b)) & 0xFF);
    }
    s_read = 1;
}

const uint8_t *UID_Bytes(void)
{
    if (!s_read) UID_Read();
    return s_uid;
}

uint32_t UID_Word(uint8_t i)
{
    const uint8_t *u = UID_Bytes();

    if (i >= UID_WORDS) return 0;
    return (uint32_t)u[i * 4] | ((uint32_t)u[i * 4 + 1] << 8) |
           ((uint32_t)u[i * 4 + 2] << 16) | ((uint32_t)u[i * 4 + 3] << 24);
}

uint32_t UID_Tag(void)
{
    return UID_Word(0);
}

void UID_Hex(char *out25)
{
    static const char hex[] = "0123456789ABCDEF";
    const uint8_t *u = UID_Bytes();
    uint8_t i;

    if (!out25) return;
    for (i = 0; i < UID_BYTES; i++)
    {
        out25[i * 2]     = hex[(u[i] >> 4) & 0x0F];
        out25[i * 2 + 1] = hex[u[i] & 0x0F];
    }
    out25[UID_BYTES * 2] = 0;
}

int UID_Matches(const uint8_t *want12)
{
    const uint8_t *u = UID_Bytes();
    uint8_t i;

    if (!want12) return 0;
    for (i = 0; i < UID_BYTES; i++)
        if (u[i] != want12[i]) return 0;
    return 1;
}
