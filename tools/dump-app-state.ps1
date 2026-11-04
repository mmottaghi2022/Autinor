param([string]$OutName = 'app-state.txt')

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class W4 {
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
    var sb = new StringBuilder(65536);
    SendMessageW(h, 0x000D, (IntPtr)65536, sb);
    if (sb.Length == 0) { GetWindowTextW(h, sb, 65536); }
    return sb.ToString();
  }
  public static int CbSel(IntPtr h) { return unchecked((int)SendMessageW(h, 0x0147, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
  public static int CbCount(IntPtr h) { return unchecked((int)SendMessageW(h, 0x0146, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
  public static string CbItem(IntPtr h, int i) { var sb = new StringBuilder(512); SendMessageW(h, 0x0148, (IntPtr)i, sb); return sb.ToString(); }
  public static int TreeCount(IntPtr h) { return unchecked((int)SendMessageW(h, 0x1004, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
}
"@
Add-Type -TypeDefinition $code

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$lines = New-Object System.Collections.Generic.List[string]

$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content (Join-Path $dir $OutName) 'process not running'; Write-Output 'not running'; exit 1 }

foreach ($top in [W4]::Tops([uint32]$p.Id)) {
    $cls = [W4]::Cls($top)
    if ($cls -notmatch '^TF|^TDevice') { continue }
    $vis = [W4]::IsWindowVisible($top)
    $lines.Add(('=== {0} vis={1} title={2}' -f $cls, $vis, [W4]::Txt($top)))
    foreach ($c in [W4]::Kids($top)) {
        $cc = [W4]::Cls($c)
        $id = [W4]::GetDlgCtrlID($c)
        $t  = [W4]::Txt($c)
        switch ($cc) {
            'TComboBox' {
                $sel = [W4]::CbSel($c)
                $items = @()
                $n = [W4]::CbCount($c)
                for ($i = 0; $i -lt $n; $i++) { $items += [W4]::CbItem($c, $i) }
                $lines.Add(('  ComboBox id={0} sel={1} items=[{2}]' -f $id, $sel, ($items -join ' | ')))
            }
            'TTreeView' { $lines.Add(('  TreeView id={0} nodes={1}' -f $id, [W4]::TreeCount($c))) }
            'TMemo'     { $lines.Add(('  Memo id={0} text:' -f $id)); $t -split "`r?`n" | ForEach-Object { $lines.Add('    | ' + $_) } }
            default     { if ($t -ne '' -or $cc -eq 'TButton' -or $cc -eq 'TCheckBox') { $lines.Add(('  {0} id={1} vis={2} text={3}' -f $cc, $id, [W4]::IsWindowVisible($c), $t)) } }
        }
    }
}

$f = Join-Path $dir $OutName
Set-Content -Path $f -Value $lines -Encoding UTF8
Write-Output ('OK -> ' + $f)
