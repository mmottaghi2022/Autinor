//
//  slcan.h -- SLCAN (LAWICEL) frame bridge between the TWAI driver and the USB port.
//
#ifndef SLCAN_H
#define SLCAN_H

#ifdef __cplusplus
extern "C" {
#endif

/* Start the SLCAN task. Call once, after usb_serial_jtag_driver_install(). */
void slcan_start(void);

#ifdef __cplusplus
}
#endif

#endif  // SLCAN_H
