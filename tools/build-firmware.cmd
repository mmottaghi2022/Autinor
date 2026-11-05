wa@echo off
rem build-firmware.cmd -- build the dongle firmware with the ESP-IDF environment (cmd flow,
rem which is the officially supported one on Windows: export.bat then idf.py).
call C:\Users\User\esp\esp-idf\export.bat
if errorlevel 1 (echo EXPORT_FAILED & exit /b 2)
cd /d D:\Projects\Autinor\firmware\can_dongle
echo --- idf.py build ---
idf.py build
echo BUILD_EXIT=%ERRORLEVEL%
