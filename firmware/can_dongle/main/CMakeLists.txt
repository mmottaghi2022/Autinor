idf_component_register(
    SRCS "main.c" "slcan.c" "wifi_bridge.c"
    INCLUDE_DIRS "."
    REQUIRES driver esp_wifi nvs_flash esp_netif lwip
)

# Optional build-time overrides, e.g.
#   idf.py -DDONGLE_CAN_TX_GPIO=15 -DDONGLE_CAN_RX_GPIO=16 build
foreach(var DONGLE_CAN_TX_GPIO DONGLE_CAN_RX_GPIO DONGLE_CAN_BITRATE)
    if(DEFINED ${var})
        target_compile_definitions(${COMPONENT_LIB} PRIVATE ${var}=${${var}})
    endif()
endforeach()
