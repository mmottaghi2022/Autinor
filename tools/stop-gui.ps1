#
# stop-gui.ps1 -- stop every running iCAN GUI server (icangui-web.ps1)
#
#   powershell -ExecutionPolicy Bypass -File tools\stop-gui.ps1
#
# Matching is done on the process command line, not the window title: the servers are
# started minimised, so their title is just "Windows PowerShell" and taskkill /FI
# "WINDOWTITLE eq *icangui-web*" finds nothing.
param([switch] $Quiet)

# V4.7: the GUI is closing - let the server write the final state of the project's LCD nodes first
# (/api/ident/offline marks them "not available"; the rows stay in the database - append only).
try {
    $wr = [System.Net.WebRequest]::Create('http://127.0.0.1:8088/api/ident/offline')
    $wr.Timeout = 6000
    $wr.Proxy = $null
    $resp = $wr.GetResponse()
    $resp.Close()
    if (-not $Quiet) { Write-Host 'identification: nodes marked not available' }
} catch { }

$k = 0
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | ForEach-Object {
    if ($_.CommandLine -and $_.CommandLine -like '*icangui-web.ps1*') {
        try {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop
            if (-not $Quiet) { Write-Host ('stopped pid ' + $_.ProcessId) }
            $k++
        } catch { }
    }
}

if (-not $Quiet) {
    Write-Host ('GUI servers stopped: ' + $k)
    $busy = $false
    try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', 8088); $busy = $c.Connected; $c.Close() } catch { }
    Write-Host ('port 8088 still in use: ' + $busy)
}
