param([int]$Clicks = 2, [int]$GapMs = 3500)

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class W7 {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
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
  public static string Txt(IntPtr h) { var sb = new StringBuilder(4096); GetWindowTextW(h, sb, 4096); return sb.ToString(); }
  public static void Click(IntPtr h) { SendMessageW(h, 0x00F5, IntPtr.Zero, IntPtr.Zero); }
}
"@
Add-Type -TypeDefinition $code

$dir = Join-Path $PSScriptRoot 'out'
$log = New-Object System.Collections.Generic.List[string]
$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content (Join-Path $dir 'touch.log') 'app not running'; exit }

$main = [IntPtr]::Zero
foreach ($h in [W7]::Tops([uint32]$p.Id)) { if ([W7]::Cls($h) -eq 'TFPrincipale') { $main = $h } }

for ($i = 1; $i -le $Clicks; $i++) {
    $btn = [IntPtr]::Zero
    foreach ($c in [W7]::Kids($main)) { if ([W7]::Cls($c) -eq 'TButton') { $btn = $c } }
    if ($btn -eq [IntPtr]::Zero) { $log.Add("click $i : button not found"); break }
    $cap = [W7]::Txt($btn)
    [W7]::Click($btn)
    $log.Add("click $i : [$cap] sent at " + (Get-Date).ToString('HH:mm:ss.fff'))
    Start-Sleep -Milliseconds $GapMs
    $log.Add('   visible windows now:')
    foreach ($h in [W7]::Tops([uint32]$p.Id)) {
        if ([W7]::IsWindowVisible($h)) { $log.Add('     ' + [W7]::Cls($h) + ' [' + [W7]::Txt($h) + ']') }
    }
    foreach ($c in [W7]::Kids($main)) { if ([W7]::Cls($c) -eq 'TButton') { $log.Add('   button now=[' + [W7]::Txt($c) + ']') } }
}

Set-Content -Path (Join-Path $dir 'touch.log') -Value $log -Encoding UTF8
Write-Output 'OK'
