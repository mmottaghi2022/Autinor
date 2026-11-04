//
//  main.c -- iCAN USB-CAN dongle: ESP32-S3 + TWAI (CAN 2.0) + SLCAN over USB-Serial/JTAG.
//
//  Why USB-Serial/JTAG and not TinyUSB: it is the ESP32-S3's own USB device controller, it
//  needs no extra stack, it is what esptool already uses on the same connector - so flashing
//  keeps working with automatic reset and the dongle cannot lock itself out of the USB port.
//  The console is routed to UART0 (unpopulated pins) so that only SLCAN traffic reaches USB.
//
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "driver/usb_serial_jtag.h"
#include "esp_chip_info.h"
#include "esp_log.h"
#include "esp_system.h"

#include "dongle_config.h"
#include "slcan.h"

static const char *TAG = "dongle";

void app_main(void)
{
    esp_chip_info_t chip;
    esp_chip_info(&chip);
    ESP_LOGI(TAG, "%s rev v%d.%d, %d core(s), CAN dongle fw " DONGLE_FW_VERSION,
             CONFIG_IDF_TARGET, chip.revision / 100, chip.revision % 100, chip.cores);

    usb_serial_jtag_driver_config_t cfg = USB_SERIAL_JTAG_DRIVER_CONFIG_DEFAULT();
    cfg.tx_buffer_size = 2048;
    cfg.rx_buffer_size = 1024;
    ESP_ERROR_CHECK(usb_serial_jtag_driver_install(&cfg));
    ESP_LOGI(TAG, "USB-Serial/JTAG driver ready");

    slcan_start();
}
