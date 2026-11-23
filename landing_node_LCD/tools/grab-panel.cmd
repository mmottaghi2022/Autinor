@echo off
rem  grab-panel.cmd -- DOUBLE-CLICK THIS FILE to take a picture of the LCD over COM5.
rem  It bypasses the PowerShell execution policy (which is what blocked the .ps1 when run directly),
rem  saves D:\Projects\Autinor\tools\out\panel.png, and unfreezes the node afterwards.
rem
rem  Steps scale:  4 = 213x120 (default, ~7 s)   8 = 106x60 (~2 s, pass it as the argument)
set STEP=%1
if "%STEP%"=="" set STEP=4
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0lcd-grab.ps1" -Port COM5 -Step %STEP%
pause
