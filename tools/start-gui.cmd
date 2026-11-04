@echo off
title Cognika iCAN GUI
cd /d "%~dp0.."
powershell -NoProfile -ExecutionPolicy Bypass -File "tools\start-gui.ps1"
echo.
echo server stopped - press a key to close
pause >nul
