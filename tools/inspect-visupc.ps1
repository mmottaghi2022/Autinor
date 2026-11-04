param([string]$ProcName = '')

Add-Type -AssemblyName System.Windows.Forms

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class Win {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr m);
  [DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr m, int pos);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetMenuStringW(IntPtr m, int item, StringBuilder s, int max, uint flags);
  [DllImport("user32.dll")] public static extern uint GetMenuItemID(IntPtr m, int pos);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr h, int id);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, StringBuilder lp);

  public static List<IntPtr> TopWindows(uint pid) {
    var res = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid) res.Add(h);
      return true;
    }, IntPtr.Zero);
    return res;
  }

  public static string Text(IntPtr h) {
    var sb = new StringBuilder(512);
    GetWindowTextW(h, sb, 512);
    return sb.ToString();
  }

  public static string Cls(IntPtr h) {
    var sb = new StringBuilder(256);
    GetClassNameW(h, sb, 256);
    return sb.ToString();
  }

  public static List<string> Dump(IntPtr m, string ind) {
    var o = new List<string>();
    int n = GetMenuItemCount(m);
    for (int i = 0; i < n; i++) {
      var sb = new StringBuilder(512);
      GetMenuStringW(m, i, sb, 512, 0x400);
      uint id = GetMenuItemID(m, i);
      o.Add(ind + "[" + i + "] id=" + id + "\t" + sb.ToString());
      IntPtr sub = GetSubMenu(m, i);
      if (sub != IntPtr.Zero) o.AddRange(Dump(sub, ind + "     "));
    }
    return o;
  }
}
"@

Add-Type -TypeDefinition $code -ReferencedAssemblies System.Windows.Forms

# installed build = visupc32.exe, repo copy = gVisupc32.exe
$names = if ($ProcName) { @($ProcName) } else { @('visupc32', 'gVisupc32') }
$p = Get-Process -Name $names -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Write-Output ('process not running (' + ($names -join ', ') + ')'); exit 1 }

$pid32 = [uint32]$p.Id
$wins = [Win]::TopWindows($pid32)
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add(("windows of pid {0}: {1}" -f $p.Id, $wins.Count))

foreach ($h in $wins) {
    $txt = [Win]::Text($h)
    $cls = [Win]::Cls($h)
    $vis = [Win]::IsWindowVisible($h)
    $lines.Add(("--- hwnd=0x{0:X} class={1} visible={2} title='{3}'" -f [int64]$h, $cls, $vis, $txt))
    $m = [Win]::GetMenu($h)
    if ($m -ne [IntPtr]::Zero) {
        [Win]::Dump($m, '   ') | ForEach-Object { $lines.Add($_) }
    }
}

$outDir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
$outFile = Join-Path $outDir 'visupc-menus.txt'
Set-Content -Path $outFile -Value $lines -Encoding UTF8
Write-Output ("OK {0} lines -> {1}" -f $lines.Count, $outFile)
