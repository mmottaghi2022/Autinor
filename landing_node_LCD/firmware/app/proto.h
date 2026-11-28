//
//  proto.h -- the upload state machine and the runtime frames.
//
//  One parser, two carriers: the same 8-byte frame arrives on CAN 0x2A0 or in a 0xA5-framed UART
//  packet (docs\lcd-node-protocol.md §2 and §7). Everything below is carrier-agnostic.
//
#ifndef PROTO_H
#define PROTO_H

#include "app.h"

#define ID_UP           0x2A0       /* host -> node: commands and payload          */
#define ID_DOWN         0x2A1       /* node -> host: acks, IDENT, READ replies     */
#define ID_STOPS        0x2A2       /* controller -> node: assigned-stops bitmask  */

#define OP_PING         0x01
#define OP_BEGIN        0x02
#define OP_DATA         0x03
#define OP_END          0x04
#define OP_APPLY        0x05
#define OP_READ         0x06
#define OP_ABORT        0x07
#define OP_PROGRESS     0x09        /* V2.55: "how many bytes of the open object have you accepted?" */
#define OP_ARM          0x0A        /* V2.56: "this sender can resume - refuse frames that are not next"  */
/* BEGIN for objects larger than 65 535 B. The frame is 8 bytes, and BEGIN already spends kind + a u16
   length + a CRC-32 = exactly 7 payload bytes, so a u32 length cannot be added there. BEGIN2 therefore
   sends kind + a 32-bit length and leaves the CRC-32 to OP_END (f[1..4], f[5] = 1 marks it present). */
#define OP_BEGIN2       0x08

/* APPLY commands */
#define APPLY_MODE      1           /* activate design N in D2                     */
#define APPLY_SETTINGS  2           /* re-read config, reload fonts/designs        */
#define APPLY_RESET     3           /* soft reset                                   */
#define APPLY_WIPE      6           /* V2.54: drop every stored object (recovery)   */
#define APPLY_VENDOR    4           /* vendor picture mode (nothing stored)        */
#define APPLY_FLOOR     5           /* set the node address in D2                  */

void        PROTO_Init(void);
void        PROTO_Poll(void);                     /* drain the UART, run the machine */
/* Drain only the CAN queue. The menu and the demo call this on every pass: they run their own loop and
   never reach PROTO_Poll, so a menu left open for 12 s used to mean 12 s of frames queued and dropped. */
void        PROTO_PollCan(void);
/* ms since the last frame taken off the CAN bus, 0xFFFF before the first one. An on-panel "CAN alive"
   element wants a duration ("nothing for 3 s"), which a one-shot flag cannot express. */
uint16_t    PROTO_CanAge(void);
uint8_t     PROTO_IsBusy(void);
uint8_t     PROTO_TakeReload(void);   /* V2.52: consume the post-commit reload flag */
/* true when nothing has arrived for `ms` ms - the painter waits for this so a repaint never runs while the
   host is streaming an upload (LAYOUT_Render blocks, and the frames would be lost) */
uint8_t     PROTO_Quiet(uint16_t ms);
/* msTimer value of the last committed object (OP_END -> STORE_End ok). main.c refuses to repaint for 3 s
   after it, so a pack that is still arriving is not interrupted by a 20 s paint. */
extern volatile uint32_t g_lastCommitMs;

/* runtime */
void        PROTO_ShowFloor(uint8_t code, uint8_t arrows);
uint8_t     PROTO_LastCrep(void);
const char *PROTO_InfoLine(void);

/* the CAN side: ican.c queues received frames and PROTO_Poll drains them (never from the ISR) */
int         PROTO_OnFrame(uint16_t id, const uint8_t *data, uint8_t dlc);
void        PROTO_Apply(uint8_t cmd, uint8_t arg);

#endif
