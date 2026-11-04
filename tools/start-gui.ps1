# start-gui.ps1 -- stop any running instance and start the iCAN GUI server.
# The dongle transport is used (iCAN through the dongle's serial pins on GPIO13/14).
# Close the window, or press Ctrl+C, to stop it.
$ErrorActionPreference = 'Continue'

$old = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
       Where-Object { $_.CommandLine -like '*icangui-web.ps1*' }
foreach ($p in $old) {
    Write-Host ("stopping previous server pid " + $p.ProcessId)
    try { Stop-Process -Id $p.ProcessId -Force } catch { }
}
Start-Sleep -Seconds 2

Write-Host 'starting Cognika iCAN GUI on http://127.0.0.1:8088/'
& powershell.exe -NoProfile -ExecutionPolicy Bypass `
    -File (Join-Path $PSScriptRoot 'icangui-web.ps1') -Dongle COM4 -BoardVia dongle -Open
