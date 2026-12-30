//
//  usb.c -- the Mini-USB port of the LCD node (V2.1).  See docs\lcd-node-v2.1-milestone.md.
//
//  This is a USB full-speed *device* on the STM32F103's own controller (D- = PA11, D+ = PA12)
//  speaking CDC-ACM, so the node appears on a PC as a virtual COM port with no driver install, no
//  adapter and no BOOT0/RESET lines involved. It carries three things:
//      * the console text      - UART_Debug()'s second sink (boot log, 1 Hz beacon, "U OK")
//      * the 0xA5 protocol     - the same frames as proto.c sends on the PROGRAM lead
//      * therefore a pack upload, with the tools unchanged
//
//  Two things here are the usual reason a CDC device "enumerates but never moves a byte":
//   1. EPnR is a *toggle* register: STAT_TX / STAT_RX / DTOG_* change only for bits written as 1, so
//      every status write below is computed as (current ^ desired) - the pattern of the vendor's
//      _SetEPTxStatus (Libraries\STM32_USB-FS-Device_Driver\inc\usb_regs.h:271). Writing back the
//      value just read clears the status instead of setting it.
//   2. The packet memory (PMA) is separate 512-byte RAM inside the peripheral, accessible **only**
//      with 16-bit reads/writes, and the addresses in its buffer descriptors are **half-word
//      indices into that RAM**, not byte offsets (see the layout below and the vendor's usb_conf.h).
//
//  The peripheral shares ONE interrupt vector with CAN1 RX0 on this part (USB_LP_CAN1_RX0_IRQn = 20),
//  so ican.c calls USB_IrqHandler() from inside its own handler. Nothing here touches the NAND or
//  the panel bus: the ISR only moves bytes between PMA and the two rings.
//
#include "usb.h"
#include "app.h"
#include "uart.h"
#include "msc.h"
#include <string.h>

// ---------------------------------------------------------------- registers ---
typedef struct { volatile uint16_t r; uint16_t pad; } UsbEpReg;

typedef struct {
    volatile UsbEpReg EPR[8];       /* 0x00-0x1F, one 16-bit register every 4 bytes */
    volatile uint16_t RSV0[16];     /* 0x20-0x3F                                     */
    volatile uint16_t CNTR;         /* 0x40                                          */
    volatile uint16_t RSV1;
    volatile uint16_t ISTR;         /* 0x44                                          */
    volatile uint16_t RSV2;
    volatile uint16_t FNR;          /* 0x48                                          */
    volatile uint16_t RSV3;
    volatile uint16_t DADDR;        /* 0x4C                                          */
    volatile uint16_t RSV4;
    volatile uint16_t BTABLE;       /* 0x50                                          */
    volatile uint16_t RSV5;
} UsbRegs;

#define UREG        ((UsbRegs *)0x40005C00UL)
#define UPMA        ((volatile uint16_t *)0x40006000UL)   /* packet memory: 16-bit access only */

/* The two Mini-USB pins live in board.h next to the rest of the pin-out (PA11 = D-, PA12 = D+).
   GPIOA->CRH covers PA8..PA15 with four bits per pin, so the field of pin N starts at (N - 8) * 4. */
#define USB_DM_CRH  ((PIN_USB_DM - 8) * 4)
#define USB_DP_CRH  ((PIN_USB_DP - 8) * 4)

/* CNTR */
#define CNTR_FRES       0x0001
#define CNTR_RESETM     0x0400
#define CNTR_SUSPM      0x0800
#define CNTR_WKUPM      0x1000
#define CNTR_ERRM       0x2000
#define CNTR_CTRM       0x8000

/* ISTR */
#define ISTR_CTR        0x8000
#define ISTR_ERR        0x2000
#define ISTR_WKUP       0x1000
#define ISTR_SUSP       0x0800
#define ISTR_RESET      0x0400
#define ISTR_DIR        0x0010
#define ISTR_EPID       0x000F

/* FNR: the raw state of the two data lines, as the peripheral samples them */
#define FNR_RXDP        0x8000          /* status of D+ */
#define FNR_RXDM        0x4000          /* status of D- */
#define FNR_FN          0x07FF          /* frame number */

/* EPnR */
#define EP_CTR_RX       0x8000
#define EP_DTOG_RX      0x4000
#define EP_RX_STAT      0x3000
#define EP_SETUP        0x0800
#define EP_T_FIELD      0x0600
#define EP_KIND         0x0100
#define EP_CTR_TX       0x0080
#define EP_DTOG_TX      0x0040
#define EP_TX_STAT      0x0030
#define EP_ADDR         0x000F

#define EP_TX_DIS       0x0000
#define EP_TX_STALL     0x0010
#define EP_TX_NAK       0x0020
#define EP_TX_VALID     0x0030
#define EP_RX_DIS       0x0000
#define EP_RX_STALL     0x1000
#define EP_RX_NAK       0x2000
#define EP_RX_VALID     0x3000

#define EP_BULK         0x0000
#define EP_CONTROL      0x0200
#define EP_INTERRUPT    0x0600

/* ------------------------------------------------------------ packet memory ---
   Buffer table at offset 0; each endpoint owns four halves: TX addr, TX count, RX addr, RX count.

   The addresses below are **half-word indices into the 512-byte PMA**, not byte offsets - that is
   what the F103 hardware expects in the descriptor, and it is what the vendor's own proven layout
   uses (USB\usb_conf.h: BTABLE 0x00, ENDP0_RXADDR 0x18, ENDP0_TXADDR 0x58, ENDP1_TXADDR 0x98,
   ENDP2_RXADDR 0xD8). Reading them as bytes would put EP0's buffer on top of the table itself.

   Layout here: table 0x00-0x0F, EP0 RX 0x10-0x2F, EP0 TX 0x30-0x4F, EP1 TX 0x50-0x6F,
   EP2 RX 0x70-0x8F, EP3 TX 0x90-0x93, EP4 TX 0x94-0xB3, EP5 RX 0xB4-0xD3  -> 212 of 256 half-words. */
#define PMA_EP0_RX      0x10            /* control OUT: SETUP packets, 64 B  */
#define PMA_EP0_TX      0x30            /* control IN:  descriptors,    64 B  */
#define PMA_EP1_TX      0x50            /* bulk IN  - console + protocol, 64 B */
#define PMA_EP2_RX      0x70            /* bulk OUT - host -> node,       64 B */
#define PMA_EP3_TX      0x90            /* interrupt IN - CDC notification, 8 B */
#define PMA_EP4_TX      0x94            /* bulk IN  - mass storage data + CSW, 64 B */
#define PMA_EP5_RX      0xB4            /* bulk OUT - mass storage CBW + data, 64 B */

static void btable_set(uint8_t ep, uint8_t idx, uint16_t v)
{
    UPMA[(uint16_t)(ep * 4 + idx)] = v;
}

static uint16_t btable_get(uint8_t ep, uint8_t idx)
{
    return UPMA[(uint16_t)(ep * 4 + idx)];
}

static void pma_write(uint16_t off, const uint8_t *src, uint16_t len)
{
    volatile uint16_t *p = &UPMA[off];
    uint16_t i;

    for (i = 0; i < len; i = (uint16_t)(i + 2))
    {
        uint16_t v = src[i];
        if ((uint16_t)(i + 1) < len)
            v = (uint16_t)(v | ((uint16_t)src[i + 1] << 8));
        p[i >> 1] = v;
    }
}

static void pma_read(uint16_t off, uint8_t *dst, uint16_t len)
{
    volatile uint16_t *p = &UPMA[off];
    uint16_t i;

    for (i = 0; i < len; i = (uint16_t)(i + 2))
    {
        uint16_t v = p[i >> 1];
        dst[i] = (uint8_t)(v & 0xFF);
        if ((uint16_t)(i + 1) < len)
            dst[i + 1] = (uint8_t)(v >> 8);
    }
}

// -------------------------------------------------------------- endpoints ---
/* The plain bits are written back as they are; CTR_RX/CTR_TX and SETUP are "write 0 to clear", so a 1
   leaves them alone; the STAT/DTOG fields only change where the written bit differs (toggle). */
#define EP_PLAIN        (EP_T_FIELD | EP_KIND | EP_ADDR | EP_CTR_RX | EP_CTR_TX | EP_SETUP)

static uint16_t ep_read(uint8_t ep)
{
    return UREG->EPR[ep].r;
}

static void ep_tx_status(uint8_t ep, uint16_t status)
{
    uint16_t r = ep_read(ep);
    uint16_t w = (uint16_t)(r & EP_PLAIN);

    w = (uint16_t)(w | (EP_TX_STAT & (r ^ status)));
    UREG->EPR[ep].r = w;
}

static void ep_rx_status(uint8_t ep, uint16_t status)
{
    uint16_t r = ep_read(ep);
    uint16_t w = (uint16_t)(r & EP_PLAIN);

    w = (uint16_t)(w | (EP_RX_STAT & (r ^ status)));
    UREG->EPR[ep].r = w;
}

/* Clear BOTH CTR bits of an endpoint, always.
   Writing 0 clears CTR_RX/CTR_TX/SETUP, writing 0 to STAT/DTOG leaves them alone. Clearing only the
   direction we *think* the event was for is a trap: if the direction ever disagrees with what the code
   expects (a leftover flag after a bus reset, a notification endpoint, an event we did not arm), the
   real CTR bit stays set, the interrupt re-fires immediately, and the node spends all its time in the
   ISR - which a host sees as "device descriptor request failed". */
static void ep_clear_ctr_both(uint8_t ep)
{
    uint16_t r = ep_read(ep);

    UREG->EPR[ep].r = (uint16_t)(r & (EP_T_FIELD | EP_KIND | EP_ADDR));
}

static void ep_open(uint8_t ep, uint16_t type)
{
    UREG->EPR[ep].r = (uint16_t)(type | ep | EP_CTR_RX | EP_CTR_TX);
}

static void ep_clear_dtog(uint8_t ep, uint8_t in)
{
    uint16_t r = ep_read(ep);
    uint16_t bit = in ? EP_DTOG_TX : EP_DTOG_RX;

    if (r & bit)
        UREG->EPR[ep].r = (uint16_t)((r & (EP_T_FIELD | EP_KIND | EP_ADDR)) |
                                     EP_CTR_RX | EP_CTR_TX | bit);
}

static void ep_tx_buffer(uint8_t ep, uint16_t off, uint16_t bytes)
{
    btable_set(ep, 0, off);
    btable_set(ep, 1, bytes);
}

static void ep_rx_buffer(uint8_t ep, uint16_t off, uint16_t bytes)
{
    uint16_t cnt;

    /* RX counts above 62 are encoded as 0x8000 | blocks, one block being 32 bytes (64 B -> 0x8800) */
    if (bytes > 62)
        cnt = (uint16_t)(0x8000 | (((bytes >> 5) & 0x1F) << 10));
    else
        cnt = bytes;

    btable_set(ep, 2, off);
    btable_set(ep, 3, cnt);
}

// ------------------------------------------------------------------- state ---
#define RING    512

static uint8_t  s_up;                   /* peripheral started (48 MHz was available)  */
static uint8_t  s_cfg;                  /* the host has configured us                 */
static uint8_t  s_tx_busy;              /* a bulk IN transfer is in flight            */
static uint8_t  s_msc_busy;             /* a mass-storage IN packet is in flight      */
static uint8_t  s_dtr;                  /* host asserted DTR (nothing depends on it)  */
static uint8_t  s_addr_pending;         /* SET_ADDRESS, applied after the status stage */

static volatile uint8_t  s_rx[RING];
static volatile uint16_t s_rxHead, s_rxTail;
static volatile uint8_t  s_tx[RING];
static volatile uint16_t s_txHead, s_txTail;

static const uint8_t *s_ctl_ptr;        /* EP0 IN data still to send        */
static uint16_t       s_ctl_len;
static uint8_t        s_ctl_rx;         /* waiting for SET_LINE_CODING data */
static uint8_t        s_ctl_stalled;    /* the request was refused with a protocol STALL */
static volatile uint16_t s_irq_count;   /* ISR entries since the main loop last ran */
static uint8_t        s_dead;           /* the ISR stormed: masks off, waiting for a retry */
static uint32_t       s_cfg_since;      /* when we started waiting for SET_CONFIGURATION */
static uint8_t        s_line_coding[7];
static uint8_t        s_strbuf[2 + 2 * 32];

// ------------------------------------------------------------- descriptors ---
/* VID/PID 0x0483:0x5740 is the id Windows already binds to a CDC virtual COM port, so a bench laptop
   needs no .inf at all (docs\lcd-node-v2.1-milestone.md §8.1). bcdDevice says V2.1. */
static const uint8_t s_dev_desc[18] = {
    18, 0x01,                   /* bLength, DEVICE                          */
    0x10, 0x01,                 /* bcdUSB 1.10                              */
    0x00, 0x00, 0x00,           /* class/subclass/protocol: per interface   */
    64,                         /* bMaxPacketSize0                          */
    0x83, 0x04,                 /* idVendor  = 0x0483                       */
    0x40, 0x57,                 /* idProduct = 0x5740                       */
    0x01, 0x02,                 /* bcdDevice = 2.01                         */
    1, 2, 3,                    /* iManufacturer, iProduct, iSerial         */
    1                           /* bNumConfigurations                       */
};

static const uint8_t s_cfg_desc[90] = {
    /* configuration: three interfaces (CDC console, CDC data, mass storage), 100 mA */
    9, 0x02, 90, 0x00, 3, 1, 0, 0x80, 0x32,
    /* interface 0 = CDC communication, notification on EP3 IN */
    9, 0x04, 0, 0, 1, 0x02, 0x02, 0x01, 0,
    5, 0x24, 0x00, 0x10, 0x01,          /* header functional   */
    5, 0x24, 0x01, 0x00, 0x01,          /* call management     */
    4, 0x24, 0x02, 0x02,                /* ACM                 */
    5, 0x24, 0x06, 0x00, 0x01,          /* union: 0 controls 1 */
    7, 0x05, 0x83, 0x03, 0x08, 0x00, 0x10,
    /* interface 1 = CDC data, EP1 IN and EP2 OUT bulk 64 */
    9, 0x04, 1, 0, 2, 0x0A, 0x00, 0x00, 0,
    7, 0x05, 0x81, 0x02, 0x40, 0x00, 0x00,
    7, 0x05, 0x02, 0x02, 0x40, 0x00, 0x00,
    /* interface 2 = mass storage (SCSI transparent, bulk-only), EP4 IN and EP5 OUT bulk 64.
       This is what makes Windows show the node as a removable drive; the class is 0x08 with
       subclass 0x06 / protocol 0x50, which usbstor.sys binds to with no .inf (vendor's usb_desc.c). */
    9, 0x04, 2, 0, 2, 0x08, 0x06, 0x50, 0,
    7, 0x05, 0x84, 0x02, 0x40, 0x00, 0x00,
    7, 0x05, 0x05, 0x02, 0x40, 0x00, 0x00
};

static uint16_t build_string(uint8_t idx)
{
    static const char *const names[4] = { 0, "Autinor", "Autinor LCD node V2.1", "LCDNODE-V21" };
    uint16_t n = 0;

    if (idx == 0)                                   /* language id descriptor */
    {
        s_strbuf[0] = 4;
        s_strbuf[1] = 3;
        s_strbuf[2] = 0x09;
        s_strbuf[3] = 0x04;
        return 4;
    }
    if (idx > 3)
        return 0;

    while (names[idx][n] && n < 32)
    {
        s_strbuf[2 + 2 * n] = (uint8_t)names[idx][n];
        s_strbuf[3 + 2 * n] = 0;
        n++;
    }
    s_strbuf[0] = (uint8_t)(2 + 2 * n);
    s_strbuf[1] = 3;
    return (uint16_t)(2 + 2 * n);
}

// -------------------------------------------------------------------- EP0 ----
static void ep0_send(void);
static void ep0_status_in(void);
static void usb_configure(void);
static void usb_tx_kick(void);
static void usb_endpoints_reset(void);
static void usb_msc_kick(void);
static void usb_msc_rx_arm(void);

static void ep0_send(void)
{
    uint16_t n = (s_ctl_len > 64) ? 64 : s_ctl_len;

    if (n)
        pma_write(PMA_EP0_TX, s_ctl_ptr, n);
    btable_set(0, 1, n);
    ep_tx_status(0, EP_TX_VALID);
    if (s_ctl_ptr)
        s_ctl_ptr += n;
    s_ctl_len = (uint16_t)(s_ctl_len - n);
}

/* the zero-length status stage of a control write */
static void ep0_status_in(void)
{
    s_ctl_ptr = 0;
    s_ctl_len = 0;
    ep0_send();
}

static void ep0_request(void)
{
    uint8_t  st[8];
    uint8_t  bmRequestType, bRequest;
    uint16_t wValue, wLength;

    pma_read(PMA_EP0_RX, st, 8);
    bmRequestType = st[0];
    bRequest      = st[1];
    wValue        = (uint16_t)(st[2] | ((uint16_t)st[3] << 8));
    wLength       = (uint16_t)(st[6] | ((uint16_t)st[7] << 8));

    s_ctl_ptr     = 0;
    s_ctl_len     = 0;
    s_ctl_rx      = 0;
    s_ctl_stalled = 0;

    if ((bmRequestType & 0x60) == 0x00)                  /* standard requests */
    {
        switch (bRequest)
        {
        case 0x06:                                      /* GET_DESCRIPTOR */
            switch ((uint8_t)(wValue >> 8))
            {
            case 0x01: s_ctl_ptr = s_dev_desc; s_ctl_len = (uint16_t)sizeof(s_dev_desc); break;
            case 0x02: s_ctl_ptr = s_cfg_desc; s_ctl_len = (uint16_t)sizeof(s_cfg_desc); break;
            case 0x03: s_ctl_len = build_string((uint8_t)(wValue & 0xFF)); s_ctl_ptr = s_strbuf; break;
            default:   s_ctl_len = 0; s_ctl_ptr = 0; break;
            }
            if (s_ctl_len)
            {
                if (s_ctl_len > wLength)
                    s_ctl_len = wLength;
                ep0_send();
                return;
            }
            break;

        case 0x05:                                      /* SET_ADDRESS: after the status stage */
            s_addr_pending = (uint8_t)(0x80 | (wValue & 0x7F));
            ep0_status_in();
            return;

        case 0x09:                                      /* SET_CONFIGURATION */
            if ((wValue & 0xFF) == 0)
            {
                s_cfg = 0;
                usb_endpoints_reset();
            }
            else
            {
                usb_configure();
            }
            ep0_status_in();
            return;

        case 0x08:                                      /* GET_CONFIGURATION */
            s_strbuf[0] = s_cfg ? 1 : 0;
            s_ctl_ptr = s_strbuf;
            s_ctl_len = 1;
            ep0_send();
            return;

        case 0x0A:                                      /* GET_INTERFACE */
            s_strbuf[0] = 0;
            s_ctl_ptr = s_strbuf;
            s_ctl_len = 1;
            ep0_send();
            return;

        case 0x0B:                                      /* SET_INTERFACE */
            ep0_status_in();
            return;

        case 0x00:                                      /* GET_STATUS */
            s_strbuf[0] = 0;
            s_strbuf[1] = 0;
            s_ctl_ptr = s_strbuf;
            s_ctl_len = 2;
            ep0_send();
            return;

        case 0x01:                                      /* CLEAR_FEATURE */
        case 0x03:                                      /* SET_FEATURE   */
            ep0_status_in();
            return;

        default:
            break;
        }
    }
    else if ((bmRequestType & 0x60) == 0x20)             /* class requests */
    {
        if (bmRequestType == 0xA1 && bRequest == 0xFE)   /* MSC GET_MAX_LUN          */
        {
            s_strbuf[0] = 0;                             /* LUN 0 only               */
            s_ctl_ptr = s_strbuf;
            s_ctl_len = 1;
            ep0_send();
            return;
        }
        if (bmRequestType == 0x21 && bRequest == 0xFF)   /* MSC BULK_ONLY_RESET     */
        {
            MSC_Init();
            s_msc_busy = 0;
            ep0_status_in();
            return;
        }

        switch (bRequest)
        {
        case 0x20:                                      /* SET_LINE_CODING: 7 bytes OUT, then status */
            s_ctl_rx = 1;
            ep_rx_status(0, EP_RX_NAK);
            ep_rx_status(0, EP_RX_VALID);
            return;

        case 0x21:                                      /* GET_LINE_CODING */
            s_ctl_ptr = s_line_coding;
            s_ctl_len = 7;
            ep0_send();
            return;

        case 0x22:                                      /* SET_CONTROL_LINE_STATE */
        {
            uint8_t dtr = (uint8_t)(wValue & 1);

            if (dtr != s_dtr)
            {
                s_dtr = dtr;
                USB_SendStr(dtr ? "\r\nusb: host opened the port\r\n"
                                : "\r\nusb: host closed the port\r\n");
            }
            ep0_status_in();
            return;
        }

        case 0x23:                                      /* SEND_BREAK */
            ep0_status_in();
            return;

        default:
            break;
        }
    }

    /* unknown request: stall EP0 in both directions, which is what the spec asks for */
    s_ctl_stalled = 1;
    ep_tx_status(0, EP_TX_STALL);
    ep_rx_status(0, EP_RX_STALL);
}

/* A SETUP is answered by the request handler; the endpoint itself has to be re-armed afterwards,
   because the hardware leaves STAT_RX at NAK once it has taken the SETUP packet. Without this the
   status stage of every control read is NAKed forever, which looks exactly like a device that
   enumerates and then stops answering. A stalled request must NOT be re-armed (STALL -> VALID is not
   a legal transition); the next SETUP restores the endpoint by itself. */
static void ep0_setup(void)
{
    ep0_request();

    if (s_ctl_stalled)
        return;

    ep_rx_status(0, EP_RX_NAK);
    ep_rx_status(0, EP_RX_VALID);
}

static void ep0_out(void)
{
    if (s_ctl_rx)
    {
        uint8_t  buf[8];
        uint16_t n = (uint16_t)(btable_get(0, 3) & 0x03FF);

        if (n > 7)
            n = 7;
        pma_read(PMA_EP0_RX, buf, n);
        memset(s_line_coding, 0, sizeof(s_line_coding));
        memcpy(s_line_coding, buf, n);
        s_ctl_rx = 0;
        ep0_status_in();
        return;
    }

    /* the zero-length OUT that closes a control read: just re-arm EP0 RX */
    ep_rx_status(0, EP_RX_NAK);
    ep_rx_status(0, EP_RX_VALID);
}

static void ep0_in(void)
{
    if (s_ctl_len)
    {
        ep0_send();
        return;
    }
    if (s_addr_pending)
    {
        UREG->DADDR = s_addr_pending;
        s_addr_pending = 0;
    }
}

// ------------------------------------------------------- the data endpoints ---
static void usb_endpoints_reset(void)
{
    ep_tx_status(1, EP_TX_DIS);
    ep_rx_status(1, EP_RX_DIS);
    ep_tx_status(2, EP_TX_DIS);
    ep_rx_status(2, EP_RX_DIS);
    ep_tx_status(3, EP_TX_DIS);
    ep_rx_status(3, EP_RX_DIS);
    ep_tx_status(4, EP_TX_DIS);
    ep_rx_status(4, EP_RX_DIS);
    ep_tx_status(5, EP_TX_DIS);
    ep_rx_status(5, EP_RX_DIS);
}

static void usb_configure(void)
{
    /* EP1 IN: bulk, console + protocol (this is the "ACK" direction of the link) */
    ep_open(1, EP_BULK);
    ep_tx_buffer(1, PMA_EP1_TX, 0);
    ep_clear_dtog(1, 1);
    ep_tx_status(1, EP_TX_NAK);

    /* EP2 OUT: bulk, host -> node */
    ep_open(2, EP_BULK);
    ep_rx_buffer(2, PMA_EP2_RX, 64);
    ep_clear_dtog(2, 0);
    ep_rx_status(2, EP_RX_NAK);
    ep_rx_status(2, EP_RX_VALID);

    /* EP3 IN: the CDC notification endpoint. The descriptor promises it, nothing sends on it. */
    ep_open(3, EP_INTERRUPT);
    ep_tx_buffer(3, PMA_EP3_TX, 0);
    ep_clear_dtog(3, 1);
    ep_tx_status(3, EP_TX_NAK);

    /* EP4 IN / EP5 OUT: the mass storage function (see msc.c). The host sees a removable drive. */
    ep_open(4, EP_BULK);
    ep_tx_buffer(4, PMA_EP4_TX, 0);
    ep_clear_dtog(4, 1);
    ep_tx_status(4, EP_TX_NAK);

    ep_open(5, EP_BULK);
    ep_rx_buffer(5, PMA_EP5_RX, 64);
    ep_clear_dtog(5, 0);
    ep_rx_status(5, EP_RX_NAK);

    s_msc_busy = 0;
    MSC_Init();

    s_tx_busy = 0;
    s_cfg     = 1;
    usb_tx_kick();
    usb_msc_rx_arm();                   /* ready for the first CBW */
}

/* move the next ring chunk into EP1 and hand it to the host */
static void usb_tx_kick(void)
{
    uint8_t  chunk[64];
    uint16_t avail, n, i;

    if (!s_cfg || s_tx_busy)
        return;

    avail = (uint16_t)((uint16_t)(s_txHead + RING - s_txTail) % RING);
    if (!avail)
    {
        ep_tx_status(1, EP_TX_NAK);
        return;
    }

    n = (avail > 64) ? 64 : avail;
    for (i = 0; i < n; i++)
    {
        chunk[i] = s_tx[s_txTail];
        s_txTail = (uint16_t)((s_txTail + 1) % RING);
    }
    pma_write(PMA_EP1_TX, chunk, n);
    btable_set(1, 1, n);
    s_tx_busy = 1;
    ep_tx_status(1, EP_TX_VALID);
}

/* --------------------------------------------------- mass storage plumbing ---
   EP4 IN: hand MSC the next 64-byte packet. Everything that touches the NAND happens in MSC_TxGet() /
   MSC_Poll(), which are only ever called from the main loop - never from the interrupt. */
static void usb_msc_kick(void)
{
    const uint8_t *p;
    uint16_t n;

    if (!s_cfg || s_msc_busy)
        return;

    n = MSC_TxGet(&p);
    if (!n)
        return;

    pma_write(PMA_EP4_TX, p, n);
    btable_set(4, 1, n);
    s_msc_busy = 1;
    ep_tx_status(4, EP_TX_VALID);
}

/* EP5 OUT: only armed when the state machine has room for another packet. NAKing the rest of the time is
   the back-pressure that keeps a 512-byte NAND program out of the interrupt handler. */
static void usb_msc_rx_arm(void)
{
    if (!s_cfg)
        return;

    ep_rx_status(5, EP_RX_NAK);
    if (MSC_RxReady())
        ep_rx_status(5, EP_RX_VALID);
}

/* EP2 OUT completed: PMA -> ring, then re-arm (the NAK/VALID pair is what re-enables reception) */
static void usb_ep2_out(void)
{
    uint8_t  buf[64];
    uint16_t n = (uint16_t)(btable_get(2, 3) & 0x03FF);
    uint16_t i;

    if (n > 64)
        n = 64;
    pma_read(PMA_EP2_RX, buf, n);
    for (i = 0; i < n; i++)
    {
        uint16_t next = (uint16_t)((s_rxHead + 1) % RING);

        if (next != s_rxTail)                   /* drop on overflow, like the UART ring */
        {
            s_rx[s_rxHead] = buf[i];
            s_rxHead = next;
        }
    }
    ep_rx_status(2, EP_RX_NAK);
    ep_rx_status(2, EP_RX_VALID);
}

/* bus reset: the host is re-enumerating us from scratch */
static void usb_bus_reset(void)
{
    s_cfg          = 0;
    s_tx_busy      = 0;
    s_addr_pending = 0;
    s_ctl_rx       = 0;
    s_ctl_ptr      = 0;
    s_ctl_len      = 0;

    UREG->BTABLE = 0;
    UREG->DADDR  = 0x0080;                      /* address 0, function enabled */

    /* a bus reset can leave CTR/SETUP bits set on any endpoint: clear them all first, or the first
       interrupt after re-enumeration can never be acknowledged */
    ep_clear_ctr_both(0);
    ep_clear_ctr_both(1);
    ep_clear_ctr_both(2);
    ep_clear_ctr_both(3);
    ep_clear_ctr_both(4);
    ep_clear_ctr_both(5);

    ep_open(0, EP_CONTROL);
    ep_tx_buffer(0, PMA_EP0_TX, 0);
    ep_rx_buffer(0, PMA_EP0_RX, 64);
    ep_tx_status(0, EP_TX_NAK);
    ep_rx_status(0, EP_RX_NAK);
    ep_rx_status(0, EP_RX_VALID);

    usb_endpoints_reset();
}

// -------------------------------------------------------------------- ISR ----
/* Last resort: if the USB peripheral ever produces interrupts faster than the main loop can run
   (a bus that never settles, a mis-clocked device, a stuck flag), give the port up instead of
   starving the panel, the CAN handling and the watchdog feed. The vector itself stays enabled -
   it is shared with CAN1 RX0 - only the USB interrupt masks are cleared. */
static void usb_shutdown(void)
{
    UREG->CNTR  = 0;
    (void)UREG->ISTR;               /* acknowledge whatever is pending, or the vector re-enters */
    s_dead      = 1;
    s_cfg       = 0;
    s_tx_busy   = 0;
    s_ctl_ptr   = 0;
    s_ctl_len   = 0;
    s_ctl_rx    = 0;
    s_addr_pending = 0;
}

/* re-run the power-up sequence of the peripheral. Used when the host never configures us: if a
   register write was dropped while the USB clock was starting up, the block sits powered down and
   the host reports "device descriptor request failed" (Windows error 43). */
static void usb_restart(void)
{
    volatile uint32_t d;

    UREG->CNTR = CNTR_FRES;
    for (d = 0; d < 4000; d++)
        ;
    UREG->CNTR = 0;
    (void)UREG->ISTR;
    UREG->BTABLE = 0;
    usb_bus_reset();
    UREG->CNTR = (uint16_t)(CNTR_CTRM | CNTR_RESETM);
}

/* Called from ican.c's USB_LP_CAN1_RX0_IRQHandler: CAN1 RX0 and the USB low-priority events are the
   same vector on this part, so whoever owns the symbol has to serve both. Reading ISTR clears the
   flags that are set, so it is read exactly once per entry. */
void USB_IrqHandler(void)
{
    uint16_t istr;

    if (!s_up || s_dead)
    {
        /* Still acknowledge: the interrupt flag lives in ISTR and is cleared by reading it. Returning
           with it set makes the NVIC re-enter this handler immediately, for ever - the main loop then
           never runs, which on the bench looks like "the LED came on and froze, no blinks, no
           heartbeat, no UART" the moment the Mini-USB cable is plugged in. */
        (void)UREG->ISTR;
        return;
    }

    if (++s_irq_count > 20000u)         /* ~no progress from the main loop: stop, do not spin */
    {
        usb_shutdown();
        return;
    }

    istr = UREG->ISTR;
    if (!istr)
        return;

    if (istr & ISTR_RESET)
    {
        usb_bus_reset();
        return;
    }

    if (istr & ISTR_CTR)
    {
        uint8_t ep = (uint8_t)(istr & ISTR_EPID);
        uint8_t in = (istr & ISTR_DIR) ? 1 : 0;
        uint8_t setup;

        /* latch the SETUP flag first: acknowledging the CTR bits clears SETUP as well */
        setup = (uint8_t)((ep == 0) && ((ep_read(0) & EP_SETUP) != 0));

        /* acknowledge BOTH directions before doing any work, so no CTR bit can survive this entry */
        if (ep < 8u)
            ep_clear_ctr_both(ep);

        if (ep == 0)
        {
            if (setup)
                ep0_setup();
            else if (in)
                ep0_in();
            else
                ep0_out();
        }
        else if (ep == 1 && in)
        {
            s_tx_busy = 0;
            usb_tx_kick();
        }
        else if (ep == 2 && !in)
        {
            usb_ep2_out();
        }
        else if (ep == 4 && in)
        {
            s_msc_busy = 0;
            MSC_TxDone();
        }
        else if (ep == 5 && !in)
        {
            uint8_t  mbuf[64];
            uint16_t mn = (uint16_t)(btable_get(5, 3) & 0x03FF);

            if (mn > 64)
                mn = 64;
            pma_read(PMA_EP5_RX, mbuf, mn);
            MSC_RxPacket(mbuf, mn);
            ep_rx_status(5, EP_RX_NAK);     /* USB_Poll re-arms it once the NAND work is done */
        }
        /* EP3 (the notification endpoint) and anything else: acknowledged above, nothing to do */
    }
}

// ------------------------------------------------------------- public API ----
void USB_Init(void)
{
    uint32_t cfgr = RCC->CFGR;
    volatile uint32_t d;

    s_up = 0;

    /* 48 MHz for the USB: the core runs at 72 MHz from the PLL, and USBPRE (CFGR bit 22) must be 0,
       which divides the PLL by 1.5. USBPRE = 1 would hand USB the undivided 72 MHz, which is out of
       spec - so a wrong bit is treated exactly like "no PLL": do not start. */
    if (((cfgr & RCC_CFGR_SWS) != RCC_CFGR_SWS_PLL) || (cfgr & RCC_CFGR_USBPRE))
        return;

    RCC->APB1ENR |= RCC_APB1ENR_USBEN;
    (void)RCC->APB1ENR;                     /* read back: the write has to land before the USB
                                               registers are touched (a dropped write leaves the
                                               peripheral in power-down = "descriptor request failed") */
    for (d = 0; d < 4000; d++)              /* and give APB1 a few microseconds to clock the block */
        ;

    /* PA11/PA12 must be handed to the USB peripheral, exactly as the vendor's hw_config.c does it:
       open-drain outputs driving BOTH lines low (SE0 - a clean "disconnect" the host notices), then
       released, then switched to alternate-function push-pull, which is the mode in which the USB
       block drives the bus.
       V2.1 first used floating inputs, and that cannot work: in input mode the transceiver's output
       driver is disconnected, so the board presented its 1.5k pull-up on D+ (the host therefore saw a
       device) but never transmitted a single bit - Windows reports that as error 43, "device
       descriptor request failed", and the line status read back as the impossible SE1.
       V4.0: the pin numbers come from board.h (PIN_USB_DM = PA11, PIN_USB_DP = PA12 - the Mini-USB
       port, docs\hw\pinout-hardware-vs-firmware.md §2.3); CRH holds PA8..PA15, four bits per pin. */
    GPIOA->CRH = (GPIOA->CRH & ~((0xFUL << USB_DM_CRH) | (0xFUL << USB_DP_CRH)))
               |  (0x7UL << USB_DM_CRH) | (0x7UL << USB_DP_CRH);  /* D-/D+: open-drain output, 50 MHz */
    GPIOA->BRR = LO(PIN_USB_DM) | LO(PIN_USB_DP);                     /* SE0: force a disconnect         */
    for (d = 0; d < 20000; d++)
        ;
    GPIOA->CRH = (GPIOA->CRH & ~((0xFUL << USB_DM_CRH) | (0xFUL << USB_DP_CRH)))
               |  (0xBUL << USB_DM_CRH) | (0xBUL << USB_DP_CRH);  /* D-/D+: AF push-pull, 50 MHz     */

    /* force a peripheral reset, then start from a known state */
    UREG->CNTR = CNTR_FRES;
    for (d = 0; d < 4000; d++)
        ;
    UREG->CNTR = 0;
    (void)UREG->ISTR;                       /* reading clears whatever the reset left pending */
    UREG->BTABLE = 0;

    usb_bus_reset();
    s_up = 1;

    UREG->CNTR = (uint16_t)(CNTR_CTRM | CNTR_RESETM);   /* no ERRM: an error interrupt buys nothing
                                                           here and is one more way to storm the CPU */
    NVIC_SetPriority(USB_LP_CAN1_RX0_IRQn, 1);
    NVIC_EnableIRQ(USB_LP_CAN1_RX0_IRQn);
}

uint8_t USB_IsUp(void)
{
    return s_up;
}

uint8_t USB_IsConfigured(void)
{
    return s_cfg;
}

void USB_Poll(void)
{
    static uint8_t  retries;

    s_irq_count = 0;                    /* the main loop runs: the ISR is not starving us */

    if (!s_up)
        return;

    /* The ISR gave the port up because it kept re-entering. Try to bring it back a few times (three
       seconds apart) instead of leaving the node's USB dead until the next power cycle. */
    if (s_dead)
    {
        if (!s_cfg_since)
            s_cfg_since = msTimer;

        if ((retries < 3u) && ((uint32_t)(msTimer - s_cfg_since) > 3000u))
        {
            retries++;
            s_cfg_since = msTimer;
            s_dead = 0;
            usb_restart();
        }
        return;
    }

    if (!s_cfg)
        return;

    if (!s_tx_busy)
        usb_tx_kick();

    /* the mass storage function: program what the host sent, then keep both pipes fed */
    MSC_Poll();
    usb_msc_kick();
    usb_msc_rx_arm();
}

/* best effort: whatever does not fit is dropped. The console must never stall a paint. */
uint16_t USB_Write(const uint8_t *d, uint16_t len)
{
    uint16_t i = 0;

    if (!s_up)
        return 0;

    while (i < len)
    {
        uint16_t next = (uint16_t)((s_txHead + 1) % RING);

        if (next == s_txTail)
            break;
        s_tx[s_txHead] = d[i++];
        s_txHead = next;
    }
    usb_tx_kick();
    return i;
}

/* bounded wait for space: used by the protocol acks, where a dropped byte means a retransmit */
uint16_t USB_WriteAll(const uint8_t *d, uint16_t len, uint32_t ms)
{
    uint16_t done = 0;
    uint32_t t0   = msTimer;

    if (!s_up)
        return 0;

    while (done < len)
    {
        uint16_t next = (uint16_t)((s_txHead + 1) % RING);

        if (next == s_txTail)
        {
            usb_tx_kick();
            if (!s_cfg || (uint32_t)(msTimer - t0) >= ms)
                break;                      /* no host, or it stopped reading: give up */
            continue;
        }
        s_tx[s_txHead] = d[done++];
        s_txHead = next;
    }
    usb_tx_kick();
    return done;
}

void USB_SendByte(uint8_t b)
{
    USB_Write(&b, 1);
}

void USB_SendStr(const char *s)
{
    uint16_t n = 0;

    if (!s_up)
        return;
    while (s[n])
        n++;
    USB_Write((const uint8_t *)s, n);
}

void USB_SendNum(uint32_t v)
{
    char b[11];
    int  i = 10;

    b[i] = 0;
    if (!v)
        b[--i] = '0';
    while (v && i)
    {
        b[--i] = (char)('0' + (v % 10));
        v /= 10;
    }
    USB_SendStr(&b[i]);
}

uint16_t USB_Available(void)
{
    return (uint16_t)((uint16_t)(s_rxHead + RING - s_rxTail) % RING);
}

uint8_t USB_ReadByte(void)
{
    uint8_t b;

    if (s_rxHead == s_rxTail)
        return 0;
    b = s_rx[s_rxTail];
    s_rxTail = (uint16_t)((s_rxTail + 1) % RING);
    return b;
}

void USB_FlushInput(void)
{
    s_rxTail = s_rxHead;
}

/* What the peripheral itself can see, printed on the debug carriers on demand (PING). The line state
   is the useful part when Windows says "device not recognised": the board's 1.5 kOhm pull-up on D+
   is hard-wired, so the host sees *something* even when the MCU is not answering at all -
   "J idle" means the cable really reaches the transceiver and the bus is idle,
   "SE0" means a reset is being held, or the cable/VBUS is not reaching the board. */
void USB_DbgPrint(void)
{
    uint16_t fnr;

    UART_Debug("usb: ");
    if (!s_up)
    {
        UART_Debug("off (no 48 MHz - the crystal did not start)\r\n");
        return;
    }

    fnr = UREG->FNR;
    UART_Debug("on");
    if (s_dead)
        UART_Debug(" (STORM-OFF, retrying)");
    UART_Debug(" cfg=");
    UART_DebugNum(s_cfg);
    UART_Debug(" addr=");
    UART_DebugHex((uint32_t)(UREG->DADDR & 0x7F));
    UART_Debug(" line=");
    if ((fnr & (FNR_RXDP | FNR_RXDM)) == (FNR_RXDP | FNR_RXDM))
        UART_Debug("SE1");
    else if (!(fnr & (FNR_RXDP | FNR_RXDM)))
        UART_Debug("SE0");
    else if (fnr & FNR_RXDP)
        UART_Debug("J idle");
    else
        UART_Debug("K");
    UART_Debug(" fn=");
    UART_DebugNum((uint32_t)(fnr & FNR_FN));
    UART_Debug("\r\n");
}





