$ErrorActionPreference = 'Stop'
$out = 'D:\Projects\Autinor\tools\out\health.txt'
$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class H1 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, StringBuilder lp);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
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
  public static string Txt(IntPtr h) { var sb = new StringBuilder(8192); GetWindowTextW(h, sb, 8192); return sb.ToString(); }
  public static string All(IntPtr h) { var sb = new StringBuilder(65536); SendMessageW(h, 0x000D, (IntPtr)65536, sb); return sb.ToString(); }
}
"@
Add-Type -TypeDefinition $code

$l = New-Object System.Collections.Generic.List[string]
# installed build = visupc32.exe, repo copy = gVisupc32.exe
$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content $out 'app not running'; exit }
$l.Add('pid=' + $p.Id)

$grille = [IntPtr]::Zero
$main = [IntPtr]::Zero
foreach ($h in [H1]::Tops([uint32]$p.Id)) {
    $c = [H1]::Cls($h)
    if ($c -eq 'TFGrille') { $grille = $h }
    if ($c -eq 'TFPrincipale') { $main = $h }
    if ([H1]::IsWindowVisible($h)) { $l.Add('  vis: ' + $c + ' [' + [H1]::Txt($h) + ']') }
}
if ($main -ne [IntPtr]::Zero) {
    foreach ($c in [H1]::Kids($main)) {
        $cc = [H1]::Cls($c)
        if ($cc -eq 'TButton') { $l.Add('main button=[' + [H1]::Txt($c) + ']') }
        if ($cc -eq 'Tmemo' -or $cc -eq 'TMemo') { $l.Add('memo:'); foreach ($ln in ([H1]::All($c) -split "`r?`n")) { $l.Add('  |' + $ln) } }
    }
}
$l.Add('grille present: ' + ($grille -ne [IntPtr]::Zero))
Set-Content -Path $out -Value $l -Encoding UTF8
Write-Output 'OK'
