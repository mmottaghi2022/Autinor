#
#  Starts VisuPC in the MSI folder and waits until its main window exists.
#  Read-only apart from launching the app; logs to tools\out\start-visupc.log.
#
#  Why this script exists: the two builds answer to two different process names.
#  The installed 0.30 build runs as  visupc32.exe  in
#      C:\Program Files (x86)\Autinor\Visupc
#  while the repo copy runs as gVisupc32.exe  in
#      D:\Projects\Autinor\Visupc verjen4
#  Every other tool used to look for gVisupc32 only, so a correctly running
#  installed VisuPC still reported "app not running".
#
#      powershell -ExecutionPolicy Bypass -File tools\start-visupc.ps1
#      powershell -ExecutionPolicy Bypass -File tools\start-visupc.ps1 -Device COM1
#
param(
    [string]$AppDir  = 'C:\Program Files (x86)\Autinor\Visupc',
    [string]$Device  = '',
    [int]   $WaitSec = 15
)

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class S1 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  public static List<IntPtr> Tops(uint pid) {
    var r = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) { uint p; GetWindowThreadProcessId(h, out p); if (p == pid) r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  public static string Cls(IntPtr h) { var sb = new StringBuilder(256); GetClassNameW(h, sb, 256); return sb.ToString(); }
  public static string Txt(IntPtr h) { var sb = new StringBuilder(512); GetWindowTextW(h, sb, 512); return sb.ToString(); }
}
"@
Add-Type -TypeDefinition $code

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$log = New-Object System.Collections.Generic.List[string]
$log.Add('=== start-visupc ' + (Get-Date -Format s))

function Fail($msg) {
    $log.Add('ERROR: ' + $msg)
    Set-Content -Path (Join-Path $dir 'start-visupc.log') -Value $log -Encoding UTF8
    Write-Output ('FAILED: ' + $msg)
    exit 1
}

# The installed build is visupc32.exe; gVisupc32.exe is the name used in the repo copy.
$exe = Join-Path $AppDir 'visupc32.exe'
if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $AppDir 'gVisupc32.exe' }
if (-not (Test-Path -LiteralPath $exe)) { Fail ('no visupc32.exe / gVisupc32.exe in ' + $AppDir) }
$log.Add('exe      : ' + $exe)
$log.Add('version  : ' + [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion)

$already = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue
if ($already) {
    foreach ($p in $already) {
        $log.Add(('already running pid={0} name={1} title=[{2}]' -f $p.Id, $p.ProcessName, $p.MainWindowTitle))
    }
    Set-Content -Path (Join-Path $dir 'start-visupc.log') -Value $log -Encoding UTF8
    Write-Output ('already running: ' + (($already | ForEach-Object { $_.ProcessName + ' pid ' + $_.Id }) -join ', '))
    exit 0
}

$cliArgs = @()
if ($Device) { $cliArgs += ('/Device:' + $Device) }
$log.Add('launch   : ' + $exe + ' ' + ($cliArgs -join ' '))
try {
    $proc = Start-Process -FilePath $exe -ArgumentList $cliArgs -WorkingDirectory $AppDir -PassThru
} catch {
    Fail ('Start-Process: ' + $_.Exception.Message)
}
$log.Add('launched pid=' + $proc.Id)

$main = [IntPtr]::Zero
$last = $null
$deadline = (Get-Date).AddSeconds($WaitSec)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $last = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
    if (-not $last) { break }
    foreach ($h in [S1]::Tops([uint32]$proc.Id)) {
        if ([S1]::Cls($h) -eq 'TFPrincipale') { $main = $h }
    }
    if ($main -ne [IntPtr]::Zero) { break }
}

if (-not $last) { Fail 'process exited during startup' }
$log.Add('alive    : pid=' + $last.Id + ' threads=' + $last.Threads.Count + ' ws=' + [int]($last.WorkingSet64 / 1MB) + 'MB')

$held = $false
if ($Device) {
    try { $sp = New-Object System.IO.Ports.SerialPort $Device; $sp.Open(); $sp.Close() } catch { $held = $true }
    $log.Add('port ' + $Device + ' held by app = ' + $held)
}

$log.Add('--- windows ---')
foreach ($h in [S1]::Tops([uint32]$last.Id)) {
    if ([S1]::IsWindowVisible($h)) { $log.Add(('  {0,-24} [{1}]' -f [S1]::Cls($h), [S1]::Txt($h))) }
}
$log.Add('main window (TFPrincipale) present: ' + ($main -ne [IntPtr]::Zero))

Set-Content -Path (Join-Path $dir 'start-visupc.log') -Value $log -Encoding UTF8

if ($main -eq [IntPtr]::Zero) {
    Write-Output ('FAILED: pid ' + $last.Id + ' is alive but never created TFPrincipale - see tools\out\start-visupc.log')
    exit 1
}
Write-Output ('running: pid ' + $last.Id + '  main window [Visupc Explorer]  log tools\out\start-visupc.log')
exit 0
