//
//  bridge_api.h -- the UART bridge, shared by the USB transport (slcan.c) and the WiFi
//  transport (wifi_bridge.c).
//
//  Only one transport may own the iCAN UART at a time: the USB-Serial/JTAG link (SLCAN "B")
//  or a TCP client that connected over WiFi. The owner is a plain enum so each side can bail
//  out politely instead of interleaving two half-duplex streams.
//
#ifndef BRIDGE_API_H
#define BRIDGE_API_H

#include <stdbool.h>
#include <stdint.h>

typedef enum {
    DONGLE_OWNER_NONE = 0,
    DONGLE_OWNER_USB  = 1,
    DONGLE_OWNER_NET  = 2,
} dongle_owner_t;

bool     dongle_bridge_open(void);                 // UART up, 9600 8N1, pins from dongle_config.h
void     dongle_bridge_close(void);
bool     dongle_bridge_is_open(void);
int      dongle_bridge_read(uint8_t *buf, int len);        // 0 = nothing yet
int      dongle_bridge_write(const uint8_t *buf, int len);
dongle_owner_t dongle_bridge_owner(void);
bool     dongle_bridge_take(dongle_owner_t who);            // false if someone else owns it
void     dongle_bridge_release(dongle_owner_t who);
uint32_t dongle_bridge_idle_ms(void);                       // ms since the last USB bridge byte

#endif  // BRIDGE_API_H
