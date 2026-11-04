param(
    [string]$ProcName = '',
    [string]$OutFile  = ''
)

if (-not $OutFile) { $OutFile = Join-Path $PSScriptRoot 'out\visupc-controls.txt' }

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class W2 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, StringBuilder lp);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);

  public static List<IntPtr> Tops(uint pid) {
    var res = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) { uint p; GetWindowThreadProcessId(h, out p); if (p == pid) res.Add(h); return true; }, IntPtr.Zero);
    return res;
  }
  public static List<IntPtr> Kids(IntPtr parent) {
    var res = new List<IntPtr>();
    EnumChildWindows(parent, delegate(IntPtr h, IntPtr l) { res.Add(h); return true; }, IntPtr.Zero);
    return res;
  }
  public static string Txt(IntPtr h) {
    var sb = new StringBuilder(1024);
    SendMessageW(h, 0x000D, (IntPtr)1024, sb);
    if (sb.Length == 0) { GetWindowTextW(h, sb, 1024); }
    return sb.ToString();
  }
  public static string Cls(IntPtr h) { var sb = new StringBuilder(256); GetClassNameW(h, sb, 256); return sb.ToString(); }
  public static int CbCount(IntPtr h) { return unchecked((int)SendMessageW(h, 0x0146, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
  public static string CbItem(IntPtr h, int i) {
    var sb = new StringBuilder(512);
    SendMessageW(h, 0x0148, (IntPtr)i, sb);
    return sb.ToString();
  }
  public static int LbCount(IntPtr h) { return unchecked((int)SendMessageW(h, 0x018B, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
  public static string LbItem(IntPtr h, int i) {
    var sb = new StringBuilder(512);
    SendMessageW(h, 0x0189, (IntPtr)i, sb);
    return sb.ToString();
  }
}
"@

Add-Type -TypeDefinition $code

# installed build = visupc32.exe, repo copy = gVisupc32.exe
$names = if ($ProcName) { @($ProcName) } else { @('visupc32', 'gVisupc32') }
$p = Get-Process -Name $names -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Write-Output ('process not running (' + ($names -join ', ') + ')'); exit 1 }

$lines = New-Object System.Collections.Generic.List[string]

foreach ($top in [W2]::Tops([uint32]$p.Id)) {
    $cls = [W2]::Cls($top)
    if ($cls -notmatch '^TF|^TDevice|^TPUtil') { continue }
    $lines.Add(("=== {0}  (hwnd=0x{1:X})" -f $cls, [int64]$top))
    foreach ($c in [W2]::Kids($top)) {
        $cc = [W2]::Cls($c)
        $id = [W2]::GetDlgCtrlID($c)
        $v  = [W2]::IsWindowVisible($c)
        $e  = [W2]::IsWindowEnabled($c)
        $t  = [W2]::Txt($c)
        $lines.Add(("  {0,-22} id={1,-6} vis={2,-5} en={3,-5} '{4}'" -f $cc, $id, $v, $e, $t))
        if ($cc -like '*Combo*') {
            $n = [W2]::CbCount($c)
            for ($i = 0; $i -lt $n; $i++) { $lines.Add(("        item[{0}] = {1}" -f $i, [W2]::CbItem($c, $i))) }
        }
        if ($cc -like '*ListBox*') {
            $n = [W2]::LbCount($c)
            for ($i = 0; $i -lt $n; $i++) { $lines.Add(("        item[{0}] = {1}" -f $i, [W2]::LbItem($c, $i))) }
        }
    }
}

$dir = Split-Path $OutFile -Parent
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
Set-Content -Path $OutFile -Value $lines -Encoding UTF8
Write-Output ("OK {0} lines -> {1}" -f $lines.Count, $OutFile)
