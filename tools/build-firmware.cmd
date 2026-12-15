@echo off
rem build-firmware.cmd -- build the dongle firmware with the ESP-IDF environment (cmd flow,
rem which is the officially supported one on Windows: export.bat then idf.py).
rem Paths are derived from this file's own location (%~dp0), so the tree can live on another drive:
rem the old version had "cd /d D:\Projects\Autinor\..." typed in and a stray "wa" before @echo off.
set ROOT=%~dp0..
set IDF=%IDF_PATH%
if "%IDF%"=="" set IDF=C:\Users\%USERNAME%\esp\esp-idf
if not exist "%IDF%\export.bat" (
    echo ESP-IDF not found at "%IDF%".
    echo Set IDF_PATH to the folder that holds export.bat, or install the IDF to the default path.
    exit /b 2
)
call "%IDF%\export.bat"
if errorlevel 1 (echo EXPORT_FAILED & exit /b 2)
cd /d "%ROOT%\firmware\can_dongle"
echo --- idf.py build ---
idf.py build
echo BUILD_EXIT=%ERRORLEVEL%
