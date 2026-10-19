param([string]$OutName = 'ports.txt')

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('--- System.IO.Ports ---')
$lines.Add(([System.IO.Ports.SerialPort]::GetPortNames() -join ', '))

$lines.Add('--- Win32_SerialPort ---')
foreach ($sp in (Get-CimInstance Win32_SerialPort -ErrorAction SilentlyContinue)) {
    $lines.Add(('{0}  name={1}  desc={2}  pnp={3}' -f $sp.DeviceID, $sp.Name, $sp.Description, $sp.PNPDeviceID))
}

$lines.Add('--- Win32_PnPEntity (COM) ---')
foreach ($d in (Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\(COM\d+\)' })) {
    $lines.Add(('{0}  status={1}  class={2}' -f $d.Name, $d.Status, $d.PNPClass))
}

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
Set-Content -Path (Join-Path $dir $OutName) -Value $lines -Encoding UTF8
Write-Output 'OK'
