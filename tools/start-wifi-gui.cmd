@echo off
rem start-wifi-gui.cmd -- start the GUI wired straight to the dongle over WiFi (TCP 8089).
rem The dongle address is remembered in tools\out\ican-wifi.txt, so no "Use WiFi link" click
rem is needed after a restart. Writes are enabled (drop -AllowWrite / add -ReadOnly to lock).
rem   optional arguments are passed straight through, e.g.: start-wifi-gui.cmd -Auth ican:pass
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0icangui-web.ps1" -BoardVia net -Dongle COM4 %*
