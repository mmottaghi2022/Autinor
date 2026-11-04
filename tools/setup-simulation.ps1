param(
    [string]$Simulation = 'TP314',
    [int]$Trace = 1,
    [string]$AppDir = 'D:\Projects\Autinor\Visupc verjen4'
)

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$logFile = Join-Path $dir 'setup-simulation.log'
$log = New-Object System.Collections.Generic.List[string]
$log.Add('=== start ' + (Get-Date -Format 'HH:mm:ss'))

try {
    $log.Add('stopping running instances')
    Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2

    $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('software\autinor\Visupc', $true)
    if (-not $rk) { throw 'registry key HKCU\software\autinor\Visupc not found' }
    $log.Add('kind Trace=' + $rk.GetValueKind('Trace') + '  kind Simulation=' + $rk.GetValueKind('Simulation'))
    $rk.SetValue('Trace', $Trace, $rk.GetValueKind('Trace'))
    $rk.SetValue('Simulation', $Simulation, $rk.GetValueKind('Simulation'))
    $log.Add('set Trace=' + $rk.GetValue('Trace') + ' Simulation=' + $rk.GetValue('Simulation'))
    $rk.Close()

    $exe = Join-Path $AppDir 'gVisupc32.exe'
    $log.Add('exe exists=' + (Test-Path $exe))
    Start-Process -FilePath $exe -WorkingDirectory $AppDir
    Start-Sleep -Seconds 6

    $p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { $log.Add('running pid=' + $p.Id + ' title=' + $p.MainWindowTitle) } else { $log.Add('NOT RUNNING') }
}
catch {
    $log.Add('ERROR: ' + $_.Exception.Message)
    $log.Add($_.ScriptStackTrace)
}

$log.Add('=== end')
Set-Content -Path $logFile -Value $log -Encoding UTF8
Write-Output ('OK -> ' + $logFile)

