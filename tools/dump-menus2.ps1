param([string]$OutName = 'menus2.txt')

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class M2 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr m);
  [DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr m, int pos);
  [DllImport("user32.dll")] public static extern uint GetMenuState(IntPtr m, uint id, uint flags);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetMenuStringW(IntPtr m, uint id, StringBuilder s, int n, uint flags);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);

  public static List<IntPtr> Tops(uint pid) {
    var r = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) { uint p; GetWindowThreadProcessId(h, out p); if (p == pid) r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  public static string Cls(IntPtr h) { var sb = new StringBuilder(256); GetClassNameW(h, sb, 256); return sb.ToString(); }
  public static string Txt(IntPtr h) { var sb = new StringBuilder(1024); GetWindowTextW(h, sb, 1024); return sb.ToString(); }
  public static string MenuText(IntPtr m, uint id) {
    var sb = new StringBuilder(256);
    int n = GetMenuStringW(m, id, sb, 256, 0x400); // MF_BYPOSITION
    return (n > 0) ? sb.ToString() : null;
  }
}
"@
Add-Type -TypeDefinition $code

$dir = Join-Path $PSScriptRoot 'out'
$log = New-Object System.Collections.Generic.List[string]
$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content (Join-Path $dir $OutName) 'app not running'; exit }

foreach ($top in [M2]::Tops([uint32]$p.Id)) {
    if (-not [M2]::IsWindowVisible($top)) { continue }
    $cn = [M2]::Cls($top)
    $m = [M2]::GetMenu($top)
    if ($m -eq [IntPtr]::Zero) { continue }
    $log.Add('=== ' + $cn + ' [' + [M2]::Txt($top) + '] menu')
    $n = [M2]::GetMenuItemCount($m)
    for ($i = 0; $i -lt $n; $i++) {
        $sub = [M2]::GetSubMenu($m, $i)
        $label = [M2]::MenuText($m, [uint32]$i)
        if ($sub -eq [IntPtr]::Zero) { $log.Add(('  - ' + $label)); continue }
        $log.Add('  ' + $label)
        $sn = [M2]::GetMenuItemCount($sub)
        for ($j = 0; $j -lt $sn; $j++) {
            $txt = [M2]::MenuText($sub, [uint32]$j)
            $state = [M2]::GetMenuState($sub, [uint32]$j, 0x400)
            if ($null -eq $txt) { $txt = '<sep>' }
            $mid = $state -band 0xFFFF
            $sx = '{0:X4}' -f $state
            $log.Add('      [' + $j + '] ' + $txt + '  (id=' + $mid + ' state=0x' + $sx + ')')
        }
    }
}
Set-Content -Path (Join-Path $dir $OutName) -Value $log -Encoding UTF8
Write-Output 'OK'
