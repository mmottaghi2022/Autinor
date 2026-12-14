#
#  stop-v36-upload.ps1 -- stop the V3.6 CAN-upload backend (port 8092), whatever started it.
#
#      powershell -ExecutionPolicy Bypass -File tools\stop-v36-upload.ps1
#
#  Why by command line and not by port: the server is an HttpListener, which is served by HTTP.sys, so
#  Get-NetTCPConnection reports the owner as pid 4 (System) and Stop-Process on the port owner does nothing -
#  that mistake once left an old server answering while a new one silently failed to bind.
#
param([switch]$Quiet)
$ErrorActionPreference = 'SilentlyContinue'
$me = $PID
$procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
           Where-Object { $_.CommandLine -and $_.CommandLine -like '*lcd-v36-upload-server*' -and $_.ProcessId -ne $me })
if (-not $procs.Count) {
    if (-not $Quiet) { Write-Host 'stop-v36-upload: no upload server was running' }
    exit 0
}
foreach ($p in $procs) {
    if (-not $Quiet) { Write-Host ('stop-v36-upload: stopping pid ' + $p.ProcessId) }
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 600
$left = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
          Where-Object { $_.CommandLine -and $_.CommandLine -like '*lcd-v36-upload-server*' -and $_.ProcessId -ne $me })
if (-not $Quiet) {
    if ($left.Count) { Write-Host 'stop-v36-upload: STILL RUNNING - stop it by hand' }
    else { Write-Host 'stop-v36-upload: stopped, port 8092 is free' }
}
exit 0
