@echo off
title Cognika iCAN GUI
rem `cd /D "path"` - the old line was `cd /D: "..."`, whose stray colon made cd fail silently and the
rem powershell call below then looked for tools\start-gui.ps1 in whatever directory cmd happened to be in.
cd /D "%~dp0.."
rem Pages that open by themselves after the server is up (start-gui.ps1 passes -Open -OpenPanel
rem -OpenLcd -OpenFlash -OpenCanlab -OpenDoctor to icangui-web.ps1). V2.43: one port, 8088, for all
rem of them - the lift panel is no longer on its own 8087:
rem   8088/            parameters / variables
rem   8088/panel       lift panel + button panels
rem   8088/lcdui       LCD-node designer
rem   8088/flash       LCD-node flasher
rem   8088/canlab      CAN lab
rem   8088/candoctor   CAN doctor - nodes alive + the call button each one sends
rem %* is forwarded to start-gui.ps1, so "start-gui.cmd -NoOpen" starts the server without opening
rem anything, and the pages are only ever added in start-gui.ps1 (a switch missing there = a page that
rem is served but never appears). A running server keeps the code it started with, so close it first.
rem
rem V3.6 CAN UPLOAD BACKEND (port 8092), started here so it is always there when the GUI is.
rem It is deliberately a SEPARATE server (landing_node_LCD\tools\lcd-v36-upload-server.ps1): the pack
rem upload for a V3 node needs a UID session that the V2 route in the GUI does not speak, and keeping it
rem apart leaves the serial upload path untouched. The /lcdui window "CAN upload - V3.6" talks to it.
rem   - its own window, minimised, titled "LCD V3.6 CAN upload (8092)" so it can be found in the taskbar
rem   - started only if nothing is already listening on 8092
rem   - its pid is written to %TEMP%\v36-upload.pid, and the NEXT run kills that pid before starting: a
rem     window closed with X does not run the cleanup at the bottom of this file, so without the pid file a
rem     stale instance would keep the OLD code listening on 8092 for ever.
rem   - started with Start-Process, not `start`: `start` makes the child inherit this window's output
rem     handles, so anything that pipes start-gui.cmd (a wrapper) waits for ever.
set "V36UPLOAD=%~dp0..\landing_node_LCD\tools\lcd-v36-upload-server.ps1"
set "V36PID=%TEMP%\v36-upload.pid"
if exist "%V36PID%" powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-Content -LiteralPath '%V36PID%' | ForEach-Object { Stop-Process -Id ([int]$_) -Force -ErrorAction SilentlyContinue }; Remove-Item -LiteralPath '%V36PID%' -Force -ErrorAction SilentlyContinue"
if not exist "%V36UPLOAD%" goto :no_upload
netstat -ano | findstr ":8092" | findstr "LISTENING" >nul 2>&1
if not errorlevel 1 goto :upload_running
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File','%V36UPLOAD%') -WindowStyle Minimized -PassThru; Set-Content -LiteralPath '%V36PID%' -Value $p.Id"
echo upload server 8092 started (pid in %V36PID%)
goto :upload_done
:upload_running
echo upload server 8092 is already running
goto :upload_done
:no_upload
echo WARNING: %V36UPLOAD% not found - the "CAN upload - V3.6" window will report "server not running"
:upload_done
rem Start the script by its own path, so this .cmd also works when the tree is not the current directory.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-gui.ps1" %*
rem THE GUI SERVER HAS EXITED (this window was closed or the server stopped). Take the upload server down
rem with it: it is a separate process, so without this line it would outlive this window and the next start
rem would find the OLD code still listening on 8092. tools\stop-v36-upload.ps1 matches it by command line.
set "V36STOP=%~dp0..\landing_node_LCD\tools\stop-v36-upload.ps1"
if exist "%V36STOP%" powershell -NoProfile -ExecutionPolicy Bypass -File "%V36STOP%"
echo.
echo server stopped - press a key to close
pause >nul
