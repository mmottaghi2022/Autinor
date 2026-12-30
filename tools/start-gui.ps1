# start-gui.ps1 -- stop any running instance and start the iCAN GUI server.
# The dongle transport is used (iCAN through the dongle's serial pins on GPIO13/14).
# V2.43: ONE port (8088). The parameter GUI, the lift panel (/panel), the LCD-node designer
# (/lcdui), the flasher (/flash), the CAN lab (/canlab) and the CAN doctor (/candoctor) are all
# routes of the same server on the same origin, so a link, a fetch or a bookmark never crosses
# ports. -PanelPort only re-opens the old 8087 socket as an alias for an old shortcut/tunnel.
# Every page is opened in the browser unless -NoOpen is given; that switch list and the -Open*
# switches of icangui-web.ps1 must stay in step, or a page is served but never shows up
# (that is why /canlab and /candoctor used to stay closed: no -OpenCanlab / -OpenDoctor here).
# Close the window, or press Ctrl+C, to stop it.
#
#   powershell -File tools\start-gui.ps1              all pages, both open in the browser
#   powershell -File tools\start-gui.ps1 -NoOpen      start only
#   powershell -File tools\start-gui.ps1 -PanelPort 8087   also listen on the old alias port
param(
    [switch] $NoOpen,
    [switch] $NoBoard,          # do not try any board link (GUI pages only)
    [string] $Dongle   = '',    # '' = the GUI finds the ESP32 dongle's USB port itself
    [string] $BoardVia = '',    # '' = 'dongle' when the ESP32 is on USB, else the GUI's own fallback
    [int]    $HttpPort = 8088,  # ONE port for every page: /, /panel, /lcdui, /flash, /canlab, /candoctor
    [int]    $PanelPort = 0     # 0 = no second port. The dongle's SLCAN server is 8090 and is NOT ours
)
$ErrorActionPreference = 'Continue'

# V4.7: the window is the session. It carries one name (Cognika iCAN GUI), it takes down whatever a
# previous session left behind, and everything it starts stops when it stops - including the upload
# server on 8092, which is started HERE (with -OwnerPid) and watches that pid.
$sessionName = 'Cognika iCAN GUI'
try { $Host.UI.RawUI.WindowTitle = $sessionName } catch { }
$uploadSrv  = Join-Path $PSScriptRoot '..\landing_node_LCD\tools\lcd-v36-upload-server.ps1'
$uploadStop = Join-Path $PSScriptRoot '..\landing_node_LCD\tools\stop-v36-upload.ps1'
$uploadPidF = Join-Path $env:TEMP 'v36-upload.pid'

# --- no addresses here on purpose -------------------------------------------------------------
#  This launcher used to pass "-Dongle COM4 -BoardVia dongle", which is one machine's port. The GUI
#  now finds the ESP32 dongle's USB port itself (VID_303A) and discovers its WiFi address through
#  tools\can\dongle-ip.ps1, so the same command works on any bench. -Dongle/-BoardVia still pass
#  through if you want to force them.
$old = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
       Where-Object { $_.CommandLine -like '*icangui-web.ps1*' }
foreach ($p in $old) {
    Write-Host ("stopping previous server pid " + $p.ProcessId)
    try { Stop-Process -Id $p.ProcessId -Force } catch { }
}
# the upload server of that session and any node sender it had started (found by command line: an
# HttpListener's port owner is HTTP.sys/pid 4, so a pid file is not enough - and after an X-close
# there is no pid file at all)
if (Test-Path -LiteralPath $uploadStop) {
    try { & powershell -NoProfile -ExecutionPolicy Bypass -File $uploadStop -Quiet | Out-Null } catch { }
    Remove-Item -LiteralPath $uploadPidF -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Seconds 2

Write-Host 'starting Cognika iCAN GUI'
Write-Host ('  parameters  http://127.0.0.1:' + $HttpPort + '/')
Write-Host ('  lift panel  http://127.0.0.1:' + $HttpPort + '/panel')
Write-Host ('  LCD designer http://127.0.0.1:' + $HttpPort + '/lcdui')
Write-Host ('  LCD flash   http://127.0.0.1:' + $HttpPort + '/flash')
Write-Host ('  CAN doctor  http://127.0.0.1:' + $HttpPort + '/candoctor')
Write-Host ('  canlab      http://127.0.0.1:' + $HttpPort + '/canlab')
Write-Host ('  (the dongle''s SLCAN server is its own port 8090 - it is not part of this server)')

$cli = @('-NoProfile', '-ExecutionPolicy', 'Bypass',
         '-File', (Join-Path $PSScriptRoot 'icangui-web.ps1'),
         '-HttpPort', $HttpPort, '-OwnerPid', $PID)
# One port for every page. A second port is only opened when -PanelPort is passed on purpose, and it
# then serves the same routes as an alias (nothing links to it).
if ($PanelPort -gt 0) { $cli += @('-PanelPort', $PanelPort) }
if ($Dongle)   { $cli += @('-Dongle', $Dongle) }
if ($BoardVia) { $cli += @('-BoardVia', $BoardVia) }
elseif (-not $NoBoard) {
    # the bench default: with the ESP32 on USB, iCAN is reached through its UART bridge. Without it the
    # GUI keeps its own fallback (serial auto-detect, then the WiFi link once it has discovered one).
    $esp = @(Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue |
             Where-Object { $_.InstanceId -like 'USB\VID_303A*' -or $_.FriendlyName -match 'ESP32|USB-Serial.*JTAG' })
    if ($esp.Count) { $cli += @('-BoardVia', 'dongle') }
}
if ($NoBoard) { $cli += '-NoDongle' }
if (-not $NoOpen) { $cli += @('-Open', '-OpenPanel', '-OpenLcd', '-OpenFlash', '-OpenCanlab', '-OpenDoctor') }

# --- the V3.6 CAN upload server (port 8092) ------------------------------------------------------
# Deliberately a separate server (landing_node_LCD\tools\lcd-v36-upload-server.ps1): the V3.6 pack
# upload needs a UID session the V2 route in the GUI does not speak.  It is started HERE now, with
# -OwnerPid = this PowerShell's pid: the server checks that pid once a second and, when it is gone
# (this window was closed, Ctrl+C, crash), stops its senders and exits by itself.  Started with
# Start-Process, not `start`: a child that inherits this console's handles makes anything that pipes
# start-gui.ps1 wait for ever.
if (Test-Path -LiteralPath $uploadSrv) {
    $busy = $false
    try { $busy = [bool](Get-NetTCPConnection -LocalPort 8092 -State Listen -ErrorAction SilentlyContinue) } catch { $busy = $false }
    if ($busy) {
        Write-Host 'upload server 8092 already running (stopped first by the session guard above)'
    } else {
        # -NoGuiRelease: the GUI server holds the dongle itself and hands it over inside its own proxy
        # (Invoke-UploadProxy) - the backend's call-back /api/can/close could not be served while the
        # GUI is blocked waiting for this backend's answer.
        $up = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Minimized -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $uploadSrv, '-OwnerPid', $PID, '-NoGuiRelease')
        Set-Content -LiteralPath $uploadPidF -Value $up.Id -Encoding ascii
        Write-Host ('upload server 8092 started (pid ' + $up.Id + ', stops with this window)')
    }
}

try {
    & powershell.exe @cli
} finally {
    # the GUI server is gone: take the upload server (and any sender it started) down with it
    if (Test-Path -LiteralPath $uploadStop) {
        try { & powershell -NoProfile -ExecutionPolicy Bypass -File $uploadStop -Quiet | Out-Null } catch { }
    }
    Remove-Item -LiteralPath $uploadPidF -Force -ErrorAction SilentlyContinue
    try { $Host.UI.RawUI.WindowTitle = $sessionName + ' - stopped' } catch { }
}
