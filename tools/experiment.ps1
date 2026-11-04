param(
    [string]$Simulation = 'TP314',
    [int]$Trace = 1,
    [int]$TjVisible = 1,
    [string]$Device = '',
    [int]$SelectDevice = 0,
    [string]$AppDir = 'D:\Projects\Autinor\Visupc verjen4',
    [int]$WaitSec = 4
)

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class W5 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, StringBuilder lp);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);

  public static List<IntPtr> Tops(uint pid) {
    var r = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) { uint p; GetWindowThreadProcessId(h, out p); if (p == pid) r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  public static List<IntPtr> Kids(IntPtr parent) {
    var r = new List<IntPtr>();
    EnumChildWindows(parent, delegate(IntPtr h, IntPtr l) { r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  public static string Cls(IntPtr h) { var sb = new StringBuilder(256); GetClassNameW(h, sb, 256); return sb.ToString(); }
  public static string Txt(IntPtr h) {
    var sb = new StringBuilder(131072);
    SendMessageW(h, 0x000D, (IntPtr)131072, sb);
    if (sb.Length == 0) { GetWindowTextW(h, sb, 131072); }
    return sb.ToString();
  }
  public static long Msg(IntPtr h, uint msg) { return SendMessageW(h, msg, IntPtr.Zero, IntPtr.Zero).ToInt64(); }
  public static long Msg2(IntPtr h, uint msg, IntPtr wp) { return SendMessageW(h, msg, wp, IntPtr.Zero).ToInt64(); }
  public static int TreeCount(IntPtr h) { return unchecked((int)SendMessageW(h, 0x1004, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
}
"@
Add-Type -TypeDefinition $code

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$log = New-Object System.Collections.Generic.List[string]

try {
    if ($Simulation -eq 'NONE') { $Simulation = '' }
    Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 1

    $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('software\autinor\Visupc', $true)
    $rk.SetValue('Simulation', $Simulation, $rk.GetValueKind('Simulation'))
    $rk.SetValue('Trace', $Trace, $rk.GetValueKind('Trace'))
    $rk.SetValue('TjVisible', $TjVisible, $rk.GetValueKind('TjVisible'))
    $log.Add('registry Simulation=[' + $Simulation + '] Trace=' + $Trace + ' TjVisible=' + $TjVisible)
    $rk.Close()

    $exe = Join-Path $AppDir 'gVisupc32.exe'
    $cliArgs = @()
    if ($Device) { $cliArgs += ('/Device:' + $Device) }
    if ($cliArgs.Count -gt 0) {
        Start-Process -FilePath $exe -ArgumentList $cliArgs -WorkingDirectory $AppDir
    } else {
        Start-Process -FilePath $exe -WorkingDirectory $AppDir
    }
    Start-Sleep -Seconds $WaitSec

    $p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { throw 'app not running' }

    $main = [IntPtr]::Zero
    foreach ($h in [W5]::Tops([uint32]$p.Id)) { if ([W5]::Cls($h) -eq 'TFPrincipale') { $main = $h } }
    $log.Add('main=' + $main)

    foreach ($c in [W5]::Kids($main)) {
        $cc = [W5]::Cls($c)
        if ($cc -eq 'TComboBox') {
            $id = [W5]::GetDlgCtrlID($c)
            $log.Add('  main combo id=' + $id + ' sel=' + [W5]::Msg($c, 0x0147) + ' text=' + [W5]::Txt($c))
            if ($SelectDevice -ge 0) {
                [W5]::Msg2($c, 0x014E, [IntPtr]$SelectDevice) | Out-Null          # CB_SETCURSEL
                $wp = [IntPtr]((1 -shl 16) -bor $id)                             # CBN_SELCHANGE = 1
                [W5]::SendMessageW($main, 0x0111, $wp, $c) | Out-Null            # WM_COMMAND
                $log.Add('  -> selected index ' + $SelectDevice + ' sel now=' + [W5]::Msg($c, 0x0147) + ' text=' + [W5]::Txt($c))
            }
        }
    }

    Start-Sleep -Milliseconds 500

    foreach ($c in [W5]::Kids($main)) {
        $cc = [W5]::Cls($c)
        if ($cc -eq 'TButton') {
            $log.Add('  button text=[' + [W5]::Txt($c) + '] enabled=' + [W5]::IsWindowEnabled($c))
            if ([W5]::Txt($c) -eq 'Start') {
                [W5]::Msg($c, 0x00F5) | Out-Null
                $log.Add('  -> BM_CLICK sent')
            }
        }
    }

    Start-Sleep -Seconds 3

    $held = $false
    try { $sp = New-Object System.IO.Ports.SerialPort 'COM1'; $sp.Open(); $sp.Close() } catch { $held = $true }
    $log.Add('COM1 held=' + $held)

    $log.Add('--- windows ---')
    foreach ($h in [W5]::Tops([uint32]$p.Id)) {
        $log.Add(('  {0,-24} vis={1,-5} [{2}]' -f [W5]::Cls($h), [W5]::IsWindowVisible($h), [W5]::Txt($h)))
    }

    $log.Add('--- TFPrincipale memo ---')
    foreach ($c in [W5]::Kids($main)) {
        if ([W5]::Cls($c) -eq 'TMemo') {
            ([W5]::Txt($c)) -split "`r?`n" | ForEach-Object { $log.Add('  | ' + $_) }
        }
        if ([W5]::Cls($c) -eq 'TTreeView') { $log.Add('  tree nodes=' + [W5]::TreeCount($c)) }
    }
}
catch { $log.Add('ERROR: ' + $_.Exception.Message) }

Set-Content -Path (Join-Path $dir 'experiment.log') -Value $log -Encoding UTF8
Write-Output 'OK'
