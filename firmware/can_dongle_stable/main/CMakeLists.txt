idf_component_register(
    SRCS "main.c" "slcan.c" "wifi_bridge.c"
    INCLUDE_DIRS "."
    # V3.3-dongle: ESP-IDF 6.x split the peripheral drivers into their own components, so the
    # legacy names (driver/gpio.h, driver/uart.h, driver/twai.h, driver/usb_serial_jtag.h) are only
    # on the include path when the split components are required explicitly. Kept in one list so
    # the same CMakeLists still works on IDF 5.x, where the extra names resolve to nothing harmful.
    REQUIRES driver esp_driver_gpio esp_driver_uart esp_driver_twai esp_driver_usb_serial_jtag
             esp_wifi nvs_flash esp_netif lwip
)

# V3.3-dongle: IDF 6.1 emits  #warning "The legacy TWAI driver is deprecated"  and the project's
# default -Werror turns that into a build failure. The warning is informative, not an error: the
# legacy TWAI API still exists in 6.x\. Keep the warning visible, stop it failing the build.
target_compile_options(${COMPONENT_LIB} PRIVATE -Wno-error=cpp)

# Optional build-time overrides, e.g.
#   idf.py -DDONGLE_CAN_TX_GPIO=15 -DDONGLE_CAN_RX_GPIO=16 build
foreach(var DONGLE_CAN_TX_GPIO DONGLE_CAN_RX_GPIO DONGLE_CAN_BITRATE)
    if(DEFINED ${var})
        target_compile_definitions(${COMPONENT_LIB} PRIVATE ${var}=${${var}})
    endif()
endforeach()
