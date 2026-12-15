@echo off
rem run-tunnel.cmd -- the connector in the proven configuration.
rem Kept as a .cmd so it can be launched detached (WMI / Task Scheduler) and writes its own log.
rem Paths come from this file's own location (%~dp0), so the tree can live on another drive.
set ROOT=%~dp0..
cd /d "%ROOT%"
"%ROOT%\tools\bin\cloudflared.exe" tunnel ^
  --config "%ROOT%\tools\out\cloudflared-config.yml" ^
  --no-autoupdate ^
  --protocol http2 ^
  --edge-ip-version 4 ^
  --ha-connections 1 ^
  --metrics 127.0.0.1:20241 ^
  run cognika-dongle >> "%ROOT%\tools\out\cloudflared.log" 2>&1