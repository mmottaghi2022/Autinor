param([string]$Mode = 'both', [int]$Secs = 30, [int]$AfterClick = 10)

$appDir = 'D:\Projects\Autinor\Visupc verjen4'
$outDir = 'D:\Projects\Autinor\tools\out'
$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class W8 {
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
  public static void SelCombo(IntPtr form, IntPtr combo, int index) {
    SendMessageW(combo, 0x014E, (IntPtr)index, IntPtr.Zero);          // CB_SETCURSEL
    int id = GetDlgCtrlID(combo);
    IntPtr wp = (IntPtr)((1 << 16) | (id & 0xFFFF));                   // CBN_SELCHANGE
    SendMessageW(form, 0x0111, wp, combo);                             // WM_COMMAND to form
  }
  public static void Click(IntPtr h) { SendMessageW(h, 0x00F5, IntPtr.Zero, IntPtr.Zero); }   // BM_CLICK
  public static int GetSel(IntPtr combo) { return unchecked((int)SendMessageW(combo, 0x0147, IntPtr.Zero, IntPtr.Zero).ToInt64()); }
  public static int GetParentH(IntPtr h) { return GetParent(h).ToInt32(); }
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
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
$l.Add("=== session mode=$Mode secs=$Secs at " + (Get-Date).ToString('HH:mm:ss'))

Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 800

Start-Process -FilePath (Join-Path $appDir 'gVisupc32.exe') -WorkingDirectory $appDir
Start-Sleep -Seconds 3

$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { $l.Add('app failed to start'); Set-Content "$outDir\session.log" $l; exit }
$l.Add('app pid=' + $p.Id)

Remove-Item "$outDir\sertap.log" -ErrorAction SilentlyContinue
Start-Process -FilePath 'D:\Projects\Autinor\tools\SerTap.exe' -ArgumentList @([string]$p.Id, "$outDir\sertap.log", [string]$Secs, $Mode) -WindowStyle Hidden
Start-Sleep -Seconds 3

$main = [IntPtr]::Zero
$btn = [IntPtr]::Zero
$combo = [IntPtr]::Zero
foreach ($h in [W8]::Tops([uint32]$p.Id)) { if ([W8]::Cls($h) -eq 'TFPrincipale') { $main = $h } }
if ($main -ne [IntPtr]::Zero) {
    foreach ($c in [W8]::Kids($main)) {
        $cc = [W8]::Cls($c)
        if ($cc -eq 'TButton') { $btn = $c }
        if ($cc -eq 'TComboBox') { $combo = $c }
    }
}
if ($combo -ne [IntPtr]::Zero) {
    $l.Add('combo parent class=' + [W8]::Cls([IntPtr][W8]::GetParentH($combo)) + ' form class=' + [W8]::Cls($main))
    for ($try = 1; $try -le 3; $try++) {
        [W8]::SelCombo($main, $combo, 0)
        Start-Sleep -Milliseconds 400
        $l.Add("attempt $try : combo sel=" + [W8]::GetSel($combo))
        [W8]::Click($btn)
        $l.Add('  clicked at ' + (Get-Date).ToString('HH:mm:ss.fff'))
        Start-Sleep -Seconds 4
        $state = [W8]::Txt($btn)
        $hasGrille = $false
        foreach ($h in [W8]::Tops([uint32]$p.Id)) { if ([W8]::Cls($h) -eq 'TFGrille') { $hasGrille = $true } }
        $l.Add("  after: button=[$state] grille=$hasGrille")
        if ($state -ne 'Start' -or $hasGrille) { break }
    }
} else { $l.Add('combo not found') }

Start-Sleep -Seconds $AfterClick

$l.Add('--- windows after ---')
foreach ($h in [W8]::Tops([uint32]$p.Id)) {
    if ([W8]::IsWindowVisible($h)) { $l.Add('  ' + [W8]::Cls($h) + ' [' + [W8]::Txt($h) + ']') }
}
foreach ($c in [W8]::Kids($main)) {
    $cc = [W8]::Cls($c)
    if ($cc -eq 'TButton') { $l.Add('button after=[' + [W8]::Txt($c) + ']') }
    if ($cc -match 'memo') { $l.Add('memo:'); foreach ($ln in ([W8]::All($c) -split "`r?`n")) { $l.Add('  |' + $ln) } }
}
$l.Add('--- sertap tail ---')
Get-Content "$outDir\sertap.log" -ErrorAction SilentlyContinue | Select-Object -Last 25 | ForEach-Object { $l.Add('  ' + $_) }

Set-Content -Path "$outDir\session.log" -Value $l -Encoding UTF8
Write-Output 'OK'
