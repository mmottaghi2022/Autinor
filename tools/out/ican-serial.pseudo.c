/* =====================================================================
 * iCAN firmware - pseudo-C reconstruction of the serial stack
 * image : VERJEN 4.23\iCan.hex  (Cortex-M, Thumb-2, linked at 0x00000000)
 * build : ICAN-V4.23 190130   (board under test runs 4.29 191025)
 *
 * Hand-reconstructed from tools\out\ican-fw.linear.dis.
 * NOT compiler output: registers were folded into expressions, names and
 * types are ours. Each function carries its flash address. Comments marked
 * VERIFIED are read straight off the instructions; the rest is structural
 * inference. The file is documentation, not a buildable source tree
 * (`for (each port in {...})` and the union-style casts are pseudo syntax).
 * ===================================================================== */

#include <stdint.h>

#define RAM_BASE        0x20000000u
#define UART1           0x4000D000u
#define UART2           0x4000E000u
#define HEXDIGITS       0x00026462u          /* "0123456789ABCDEF" in flash */

/* ---- RAM map used by the link layer (serial address = offset) -------- */
#define RXBUF_PORT1     0x20001D8Fu          /* serial 0x1D8F */
#define RXBUF_PORT2     0x20001E5Cu          /* serial 0x1E5C */
#define RXWR_PORT1      0x20000A6C           /* u32 write pointer */
#define RXWR_PORT2      0x20000A74
#define RXDONE_PORT1    0x20000A69           /* bit0 frame ready, bit1 reply pending */
#define RXDONE_PORT2    0x20000A71
#define VERSION_PTR     0x20000A58           /* u32 -> prebuilt identify frame */
#define HIST_BASE       0x20001CE9           /* 21-byte records */
#define PAGE_DIRTY      0x200011DA           /* u16 bitmap, +4 = page word */

/* ---- flash-resident prebuilt frames (already STX..ETX) -------------- */
/* 0x26FF1: 02 "ICAN-V4.23 190130" 03   (19 B, pointer stored at 0x25FF8) */
/* 0x1F034: 02 "ICAN-V#.## ******" 03   (template, '#' patched at run time) */

/* 0x15412  uart_read_byte(port, *c) -> int
 * VERIFIED: called with UART1 at 0x1490C and UART2 at 0x14942. */

/* ------------------------------------------------------------------ */
/* 0x148FC  serial_rx_poll_ports()                                     */
/* VERIFIED: 0x02/0x03 framing, per-port write pointers.               */
/* ------------------------------------------------------------------ */
void serial_rx_poll_ports(void)
{
    for (each port in {UART1, UART2}) {
        uint8_t c;
        if (!(port->flags & 1) && uart_read_byte(port->base, &c)) {
            if (c == 0x02) {                 /* STX : restart frame  */
                port->wr = port->buf;
            } else if (c == 0x03) {          /* ETX : frame complete */
                port->flags |= 1;
            } else {
                if (port->wr) *port->wr++ = c;
            }
        }
    }
}

/* ------------------------------------------------------------------ */
/* 0x14A04  hex_to_bin(src, dst, n) -> 0 ok / 1 bad                    */
/* VERIFIED: only '0'-'9' and 'A'-'F' are accepted (no lowercase).     */
/* ------------------------------------------------------------------ */
int hex_to_bin(const uint8_t *src, uint8_t *dst, int n)
{
    for (int i = 0; i < n; i++) {
        uint8_t hi = src[0] - '0';
        if (hi > 9) {
            if (src[0] - 'A' > 5) return 1;
            hi = src[0] - 0x37;              /* 'A'..'F' -> 10..15 */
        }
        uint8_t lo = src[1] - '0';
        if (lo > 9) {
            if (src[1] - 'A' > 5) return 1;
            lo = src[1] - 0x37;
        }
        dst[i] = (uint8_t)((hi << 4) | lo);
        src += 2;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* 0x14A62  bin_to_hex(src, dst, n) -> dst + 2n                        */
/* VERIFIED: two uppercase chars per byte, table at 0x26462.           */
/* ------------------------------------------------------------------ */
uint8_t *bin_to_hex(const uint8_t *src, uint8_t *dst, int n)
{
    for (int i = 0; i < n; i++) {
        *dst++ = ((const uint8_t *)HEXDIGITS)[src[i] >> 4];
        *dst++ = ((const uint8_t *)HEXDIGITS)[src[i] & 0x0F];
    }
    return dst;
}


/* ------------------------------------------------------------------ */
/* 0x14C02  ican_exec_command(buf, *lenOut, internal) -> reply ptr     */
/* VERIFIED dispatch; handler bodies annotated.                        */
/*   buf[0] = STX (0x02) from the received frame, reused in the reply  */
/*   buf[1] = command character                                        */
/*   lenOut gets the TOTAL reply length, STX and ETX included          */
/* ------------------------------------------------------------------ */
uint8_t *ican_exec_command(uint8_t *buf, uint8_t *lenOut, int internal)
{
    uint8_t cmd = internal ? ((const uint8_t *)HEXDIGITS)[buf[0] >> 4] : buf[1];
    uint32_t addr = 0;

    switch (cmd) {
    case '0':                                   /* 0x150FE */
        *(uint32_t *)buf = 0x03303002u;         /* 02 '0' '0' 03 */
        if (lenOut) *lenOut = 4;
        return buf;

    case '5':                                   /* 0x14C66 : identify */
        *(uint8_t *)0x2000111C = 3;
        if (lenOut) *lenOut = 0x13;             /* 19 = 2 + 17 chars */
        return (uint8_t *)*(uint32_t *)VERSION_PTR;

    case '2':
    case '3':                                   /* 0x14CB0 -> 0x14D8A */
        if (internal) {
            addr = ((uint32_t)buf[1] << 8) | buf[2];   /* 0x14D60 path */
        }
        hex_to_bin(buf + 3, ((uint8_t *)&addr) + 1, 1);   /* hi byte */
        hex_to_bin(buf + 5, ((uint8_t *)&addr) + 0, 1);   /* lo byte */
        if (buf[1] == '2') {
            /* 0x14DD0: length forced to 2 instead of 16 */
            return buf;
        }
        {
            uint8_t *p = bin_to_hex((const uint8_t *)(RAM_BASE + addr), buf + 1, 16);
            *(uint16_t *)p = 0x0003;            /* ETX at buf[33] */
            if (lenOut) *lenOut = 0x22;         /* 34 = 2 + 32     */
        }
        return buf;

    case '4':                                   /* 0x14DD8 : write */
        /* packs the decimal pairs in buf[0],[2],[4],[6],[8],[10] into a
         * 32-bit word at bits 20/16/11/6/0, stores it at 0x200008EC and
         * buf[12] at 0x200008F0.                                        */
        if (lenOut) *lenOut = 1;
        return buf;

    case '8':                                   /* 0x14EAC : block read  */
        /* addr = buf[2]<<8 | buf[1];  count = buf[3];  then hex dump     */
        return buf;

    case 'B':                                   /* 0x14FB8 : history     */
        /* 21-byte records from 0x20001CE9, index taken from [fp+2]       */
        return buf;
    }
    if (lenOut) *lenOut = 0;
    return 0;
}

/* ------------------------------------------------------------------ */
/* 0x15124  serial_task()   (called from the main loop)                */
/* VERIFIED: one command per pass per port; reply pointer kept in RAM. */
/* ------------------------------------------------------------------ */
void serial_task(void)
{
    radio_helper();                 /* 0x149A4 */
    serial_rx_poll_ports();         /* 0x148FC */

    if (*(uint8_t *)RXDONE_PORT1 & 1) {
        *(uint8_t *)RXDONE_PORT1 &= ~1;
        *(uint32_t *)RXWR_PORT1 = (uint32_t)ican_exec_command((uint8_t *)RXBUF_PORT1, 0, 0);
        if (*(uint32_t *)RXWR_PORT1) *(uint8_t *)RXDONE_PORT1 |= 2;
    }
    if (*(uint8_t *)RXDONE_PORT2 & 1) {
        *(uint8_t *)RXDONE_PORT2 &= ~1;
        *(uint32_t *)RXWR_PORT2 = (uint32_t)ican_exec_command((uint8_t *)RXBUF_PORT2, 0, 0);
        if (*(uint32_t *)RXWR_PORT2) *(uint8_t *)RXDONE_PORT2 |= 2;
    }
    /* the transmit side then consumes the pointer plus the stored length */
}

/* ------------------------------------------------------------------ */
/* 0x1B9DA  param_page_dirty(ptr, last)                                */
/* VERIFIED: only offsets < 0x800 (parameters) are page-tracked.       */
/* ------------------------------------------------------------------ */
void param_page_dirty(void *ptr, uint32_t last)
{
    uint32_t off = (uint32_t)ptr - RAM_BASE;
    if (off >= 0x800) return;
    if (!(*(uint8_t *)0x2000081A & 0x40)) return;
    for (uint32_t page = off >> 8; page <= ((last - 1) >> 8); page++)
        *(uint16_t *)(PAGE_DIRTY + 4) |= (uint16_t)(1u << page);
}

/* EOF */
