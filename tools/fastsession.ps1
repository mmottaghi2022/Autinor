param([string]$Mode = 'probe', [int]$Secs = 25, [int]$Wait = 12, [string]$Dev = 'COM1')

$appDir = 'D:\Projects\Autinor\Visupc verjen4'
$outDir = 'D:\Projects\Autinor\tools\out'
$l = New-Object System.Collections.Generic.List[string]
$l.Add("=== fastsession mode=$Mode at " + (Get-Date).ToString('HH:mm:ss.fff'))

Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2

Remove-Item "$outDir\sertap.log" -ErrorAction SilentlyContinue

$exe = Join-Path $appDir 'gVisupc32.exe'
$proc = Start-Process -FilePath $exe -ArgumentList @('/Device:' + $Dev) -WorkingDirectory $appDir -PassThru
$l.Add('app started pid=' + $proc.Id + ' at ' + (Get-Date).ToString('HH:mm:ss.fff'))

Start-Process -FilePath 'D:\Projects\Autinor\tools\SerTap.exe' -ArgumentList @([string]$proc.Id, "$outDir\sertap.log", [string]$Secs, $Mode) -WindowStyle Hidden
$l.Add('tap launched at ' + (Get-Date).ToString('HH:mm:ss.fff'))

Start-Sleep -Seconds $Wait

$l.Add('app alive: ' + (-not $proc.HasExited))
Set-Content -Path "$outDir\fastsession.log" -Value $l -Encoding UTF8
Write-Output 'OK'
