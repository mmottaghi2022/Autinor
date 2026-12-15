cmake_minimum_required(VERSION 3.16)

# ESP-IDF project for the iCAN USB-CAN dongle (ESP32-S3, TWAI + SLCAN over USB).
#
#   idf.py set-target esp32s3
#   idf.py build
#   idf.py -p COM4 flash monitor
#
# Pin override without editing any file:
#   idf.py -DDONGLE_CAN_TX_GPIO=15 -DDONGLE_CAN_RX_GPIO=16 build
#
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(can_dongle)
