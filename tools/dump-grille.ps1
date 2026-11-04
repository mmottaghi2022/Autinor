param([string]$AppDir = 'D:\Projects\Autinor\Visupc verjen4')

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class W6 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, StringBuilder lp);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }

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
  public static string Txt(IntPtr h) { var sb = new StringBuilder(32768); GetWindowTextW(h, sb, 32768); return sb.ToString(); }
  public static string AllText(IntPtr h) { var sb = new StringBuilder(65536); SendMessageW(h, 0x000D, (IntPtr)65536, sb); return sb.ToString(); }
  public static string Shot(IntPtr h, string path) {
    RECT r; if (!GetWindowRect(h, out r)) return "no rect";
    int w = r.R - r.L, ht = r.B - r.T;
    if (w <= 0 || ht <= 0) return "bad size";
    using (var bmp = new System.Drawing.Bitmap(w, ht))
    using (var g = System.Drawing.Graphics.FromImage(bmp)) {
      IntPtr dc = g.GetHdc();
      bool ok = PrintWindow(h, dc, 0);
      g.ReleaseHdc(dc);
      bmp.Save(path, System.Drawing.Imaging.ImageFormat.Png);
      return ok ? ("ok " + w + "x" + ht) : ("pw failed " + w + "x" + ht);
    }
  }
}
"@
Add-Type -TypeDefinition $code -ReferencedAssemblies System.Drawing

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$log = New-Object System.Collections.Generic.List[string]

$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content (Join-Path $dir 'grille.txt') 'app not running'; exit }
$log.Add('pid=' + $p.Id)

foreach ($top in [W6]::Tops([uint32]$p.Id)) {
    $cn = [W6]::Cls($top)
    if (-not [W6]::IsWindowVisible($top)) { continue }
    $log.Add('=== ' + $cn + ' [' + [W6]::Txt($top) + ']')
    if ($cn -eq 'TFGrille') { $log.Add('  screenshot: ' + [W6]::Shot($top, (Join-Path $dir 'grille.png'))) }
    foreach ($c in [W6]::Kids($top)) {
        $cc = [W6]::Cls($c)
        if ($cc -match 'Tmemo') { continue }
        $t = [W6]::Txt($c)
        if ($cc -eq 'TEdit' -or $cc -eq 'TComboBox' -or $cc -eq 'TButton' -or $cc -eq 'TLabel' -or $cc -eq 'TCheckBox' -or $cc -eq 'TStaticText') {
            $log.Add(('  {0,-12} id={1,-7} [{2}]' -f $cc, [W6]::GetDlgCtrlID($c), $t))
        } else {
            $log.Add(('  {0,-12} id={1,-7} [{2}]' -f $cc, [W6]::GetDlgCtrlID($c), ($t -replace "`r?`n", ' / ')))
        }
    }
}
Set-Content -Path (Join-Path $dir 'grille.txt') -Value $log -Encoding UTF8
Write-Output 'OK'
