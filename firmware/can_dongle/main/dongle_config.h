//
//  dongle_config.h -- hardware description of the iCAN USB-CAN dongle.
//
//  Every value can be overridden at build time, no file edit needed:
//
//      idf.py -DDONGLE_CAN_TX_GPIO=15 -DDONGLE_CAN_RX_GPIO=16 -DDONGLE_CAN_BITRATE=100000 build
//
//  Wiring (from the board schematic, D:\Projects\ki cad ...\Dongle):
//
//      ESP32-S3 GPIO10 -> transceiver TXD   (net CAN_TX, module pad 18)
//      ESP32-S3 GPIO9  <- transceiver RXD   (net CAN_RX, module pad 17)
//      ESP32-S3 GND    <-> transceiver GND
//      transceiver: SO8 CAN part (TJA1042T / ISO1050 style pinout), VCC from the board 3V3
//      transceiver CANH -> bus CANH, CANL -> bus CANL
//
//  Keep GPIO19/GPIO20 free: they are the native USB D+/D- of the dongle connector.
//  GPIO26..GPIO32 are the SPI flash, GPIO33..GPIO37 do not exist on the S3 module.
//
#ifndef DONGLE_CONFIG_H
#define DONGLE_CONFIG_H

// --- TWAI pins -------------------------------------------------------------
// Taken from the board schematic/PCB (Dongle_kicad, Altium import):
//   U? ESP32-S3-WROOM pad 18 = net CAN_TX = IO10   -> transceiver TXD
//   U? ESP32-S3-WROOM pad 17 = net CAN_RX = IO9    -> transceiver RXD
#ifndef DONGLE_CAN_TX_GPIO
#define DONGLE_CAN_TX_GPIO 10
#endif

#ifndef DONGLE_CAN_RX_GPIO
#define DONGLE_CAN_RX_GPIO 9
#endif

// --- bus ------------------------------------------------------------------
// The iCAN image asks for 100 kbit/s on both channels (docs\ican-can-buses.md 1.3).
// The host can change it at run time with the SLCAN "S<n>" command; this is only the
// power-on default.
#ifndef DONGLE_CAN_BITRATE
#define DONGLE_CAN_BITRATE 100000
#endif

// TWAI driver queues.
#define DONGLE_RX_QUEUE_LEN 32
#define DONGLE_TX_QUEUE_LEN 8

// --- serial bridge ---------------------------------------------------------
// "B" turns the dongle into a transparent USB <-> UART0 bridge, so an iCAN wired to the
// dongle's own serial pins can be driven from the same COM port as SLCAN (no second cable,
// The serial pair actually wired on this board is the M_ pair (nets M_TXD / M_RXD):
// module pad 21 = GPIO13 = TX, module pad 22 = GPIO14 = RX. The Phoenix 4-pin header's
// RXD/TXD (module pads 35/37 = GPIO42/43) is a different pair - it was tried first and the
// bridge never reached the outside world through it.
// Leave the bridge with ESC followed by 'b' - ESC never appears in the iCAN ASCII frames.
#ifndef DONGLE_BRIDGE_UART
#define DONGLE_BRIDGE_UART 0
#endif

#ifndef DONGLE_BRIDGE_TX_GPIO
#define DONGLE_BRIDGE_TX_GPIO 13
#endif

#ifndef DONGLE_BRIDGE_RX_GPIO
#define DONGLE_BRIDGE_RX_GPIO 14
#endif

#ifndef DONGLE_BRIDGE_BAUD
#define DONGLE_BRIDGE_BAUD 9600
#endif

// --- firmware -------------------------------------------------------------
// Reported by the SLCAN "V" command (real adapters answer V + 4 digits).
#define DONGLE_FW_VERSION "1013"

// Task and buffers.
#define DONGLE_TASK_STACK   4096
#define DONGLE_TASK_PRIO    10
#define DONGLE_OUT_BUF      1024
#define DONGLE_IN_BUF       256

// Candidate pins for the "A" (auto-detect) command live in slcan.c: every ESP32-S3 GPIO that
// is safe to drive - no strapping pins 0/3/45/46, no flash 26..32, no USB 19/20.

#endif  // DONGLE_CONFIG_H
