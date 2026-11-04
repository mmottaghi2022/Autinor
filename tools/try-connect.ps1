param(
    [string]$Simulation = '',
    [string]$Device = 'COM1',
    [string]$AppDir = 'D:\Projects\Autinor\Visupc verjen4',
    [int]$WaitSec = 6
)

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$log = New-Object System.Collections.Generic.List[string]

try {
# installed build = visupc32.exe, repo copy = gVisupc32.exe
Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 1

$rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('software\autinor\Visupc', $true)
$rk.SetValue('Simulation', $Simulation, $rk.GetValueKind('Simulation'))
$rk.SetValue('Trace', 1, $rk.GetValueKind('Trace'))
$log.Add('Simulation=[' + $rk.GetValue('Simulation') + '] Trace=' + $rk.GetValue('Trace'))
$rk.Close()

$exe = Join-Path $AppDir 'gVisupc32.exe'
$cliArgs = @()
if ($Device) { $cliArgs += ('/Device:' + $Device) }
$log.Add('launch: ' + $exe + ' ' + ($cliArgs -join ' '))
Start-Process -FilePath $exe -ArgumentList $cliArgs -WorkingDirectory $AppDir
Start-Sleep -Seconds $WaitSec

$held = $false
try { $sp = New-Object System.IO.Ports.SerialPort $Device; $sp.Open(); $sp.Close() } catch { $held = $true }
$log.Add('port ' + $Device + ' held by app = ' + $held)

$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if ($p) { $log.Add('pid=' + $p.Id) } else { $log.Add('NOT RUNNING') }

$log.Add('--- files modified in last 2 min ---')
Get-ChildItem $AppDir -Force -File | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) } | ForEach-Object { $log.Add($_.Name + ' ' + $_.Length) }
}
catch { $log.Add('ERROR: ' + $_.Exception.Message) }

Set-Content -Path (Join-Path $dir 'try-connect.log') -Value $log -Encoding UTF8
Write-Output 'OK'

