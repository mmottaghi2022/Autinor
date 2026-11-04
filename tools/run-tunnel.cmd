@echo off
rem run-tunnel.cmd -- the connector in the proven configuration.
rem Kept as a .cmd so it can be launched detached (WMI / Task Scheduler) and writes its own log.
cd /d D:\Projects\Autinor
"D:\Projects\Autinor\tools\bin\cloudflared.exe" tunnel ^
  --config "D:\Projects\Autinor\tools\out\cloudflared-config.yml" ^
  --no-autoupdate ^
  --protocol http2 ^
  --edge-ip-version 4 ^
  --ha-connections 1 ^
  --metrics 127.0.0.1:20241 ^
  run cognika-dongle >> "D:\Projects\Autinor\tools\out\cloudflared.log" 2>&1