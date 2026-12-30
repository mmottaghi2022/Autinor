#
#  ican-menu-record.ps1 -- record every iCAN menu screen the controller sent, while you navigate the
#  vendor tool.  Each distinct screen (7 rows + row 7) is appended with a timestamp.
#
#  It reads /api/screen on the iCAN GUI (icangui-web.ps1, port 8088): that route polls the board with
#  the 'B' command (the screen is a 'B' reply, see work\v47\ICAN_MENU_PROTOCOL_2026-12-28.md §11) and
#  decodes the rows.  Nothing is sent to the board except that read poll.
#
#      powershell -NoProfile -ExecutionPolicy Bypass -File tools\ican-menu-record.ps1 -Seconds 120
#      -> work\v47\ican-menu-recordings\menu-<timestamp>.txt
#
param(
    [int]    $Seconds = 120,
    [string] $Base    = 'http://127.0.0.1:8088'
)
$ts  = (Get-Date).ToString('yyyyMMdd-HHmmss')
$dir = Join-Path $PSScriptRoot '..\work\v47\ican-menu-recordings'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$log = Join-Path $dir ('menu-' + $ts + '.txt')
Add-Content -LiteralPath $log -Value ('# iCAN menu recording ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  (' + $Seconds + ' s, /api/screen polling)')
$end = (Get-Date).AddSeconds($Seconds)
$lastKey = ''
$n = 0
while ((Get-Date) -lt $end) {
    try {
        $r = Invoke-RestMethod -Uri ($Base + '/api/screen') -TimeoutSec 20
        $rows = @($r.rows)
        $key = ($rows -join '|') + '#' + $r.row7
        if ($key -ne $lastKey -and ($rows -join '').Trim().Length -gt 0) {
            $lastKey = $key
            $n++
            Add-Content -LiteralPath $log -Value ''
            Add-Content -LiteralPath $log -Value ('--- screen ' + $n + '  ' + (Get-Date).ToString('HH:mm:ss.fff') + '  ok=' + $r.ok + ' via=' + $r.via + '  frames=' + $r.frames)
            for ($k = 0; $k -lt 7; $k++) {
                $row = [string]$rows[$k]
                if ($row.Length -eq 0) { continue }
                Add-Content -LiteralPath $log -Value ('  |' + $row + '|')
            }
            if ($r.row7) { Add-Content -LiteralPath $log -Value ('  row7 ' + $r.row7) }
        }
    } catch { }
    Start-Sleep -Milliseconds 250
}
Add-Content -LiteralPath $log -Value ''
Add-Content -LiteralPath $log -Value ('# end ' + (Get-Date).ToString('HH:mm:ss') + ' - ' + $n + ' distinct screens')
Add-Content -LiteralPath $log -Value ('# file: ' + $log)
Write-Output $log
