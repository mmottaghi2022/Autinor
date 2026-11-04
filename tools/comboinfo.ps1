$out = 'D:\Projects\Autinor\tools\out\comboinfo.txt'
$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class C1 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, StringBuilder lp);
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
  public static string Txt(IntPtr h) { var sb = new StringBuilder(4096); GetWindowTextW(h, sb, 4096); return sb.ToString(); }
  public static int Cnt(IntPtr h) { return unchecked((int)SendMessageW(h, 0x0146, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
  public static string Item(IntPtr h, int i) {
    var sb = new StringBuilder(512);
    SendMessageW(h, 0x0148, (IntPtr)i, sb);
    return sb.ToString();
  }
}
"@
Add-Type -TypeDefinition $code
$l = New-Object System.Collections.Generic.List[string]
$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content $out 'not running'; exit }
$l.Add('pid=' + $p.Id)
foreach ($h in [C1]::Tops([uint32]$p.Id)) {
    if ([C1]::Cls($h) -ne 'TFPrincipale') { continue }
    foreach ($c in [C1]::Kids($h)) {
        $cc = [C1]::Cls($c)
        if ($cc -eq 'TComboBox') {
            $n = [C1]::Cnt($c)
            $l.Add('combo id=' + $c.ToInt32() + ' count=' + $n + ' text=[' + [C1]::Txt($c) + ']')
            for ($i = 0; $i -lt $n; $i++) { $l.Add('   [' + $i + '] ' + [C1]::Item($c, $i)) }
        }
        if ($cc -eq 'TButton') { $l.Add('button=[' + [C1]::Txt($c) + ']') }
    }
}
Set-Content -Path $out -Value $l -Encoding UTF8
Write-Output 'OK'
