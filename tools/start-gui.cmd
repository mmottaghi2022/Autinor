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
rem V3.6 CAN UPLOAD BACKEND (port 8092). It is started by start-gui.ps1 (with -OwnerPid = that
rem PowerShell's own pid), NOT here: the server watches its owner and stops itself the moment the
rem window that started it is gone.  Closing this window with X used to leave the upload server (and
rem any sender it had started) alive for ever - the next start then printed
rem "upload server 8092 is already running" and kept the OLD code listening, because an HttpListener
rem is served by HTTP.sys: the port owner is pid 4 and there is no pid to kill unless a pid file
rem exists.  tools\stop-v36-upload.ps1 matches the server (and its senders) by COMMAND LINE instead,
rem so it finds them with or without a pid file.
set "V36STOP=%~dp0..\landing_node_LCD\tools\stop-v36-upload.ps1"
rem ONE SESSION ONLY: take down whatever an earlier session left behind (upload server 8092, its
rem node senders, their run/stop flags and the shared upload lock) before anything new starts.
if exist "%V36STOP%" powershell -NoProfile -ExecutionPolicy Bypass -File "%V36STOP%" -Quiet
rem Start the script by its own path, so this .cmd also works when the tree is not the current directory.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-gui.ps1" %*
rem THE GUI SERVER HAS EXITED: start-gui.ps1 stops the upload server in its own finally block; this
rem is the belt-and-braces pass for the case where only this window survived.
if exist "%V36STOP%" powershell -NoProfile -ExecutionPolicy Bypass -File "%V36STOP%" -Quiet
echo.
echo server stopped - press a key to close
pause >nul
