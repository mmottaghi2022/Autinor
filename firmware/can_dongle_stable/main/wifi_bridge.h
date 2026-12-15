//
//  wifi_bridge.h -- WiFi transport for the iCAN dongle.
//
//  The dongle joins the local network as a station and serves the *same* byte stream as the
//  USB bridge on TCP port 8089: connect, and the iCAN protocol is spoken end to end. Only one
//  transport owns the iCAN UART at a time (see bridge_api.h).
//
//  Credentials live in NVS and are set over the SLCAN link:
//      WS<hex ssid>   store the SSID   (hex so spaces and any characters survive)
//      WP<hex pass>   store the password
//      WC             save + connect
//      W0             disconnect and forget the link
//      W?             status: "W<state>,<ip>,<port>\r\n"
//
#ifndef WIFI_BRIDGE_H
#define WIFI_BRIDGE_H

#include <stddef.h>

// Load saved credentials and start the station if there are any. Safe to call once at boot.
void wifi_bridge_init(void);

// Handle a "W..." SLCAN command and render the reply text into out (always NUL terminated).
void wifi_bridge_command(const char *cmd, int len, char *out, size_t outLen);

#endif  // WIFI_BRIDGE_H
