param(
    [string]$AppDir = 'D:\Projects\Autinor\Visupc verjen4',
    [int]$WaitMs  = 8000
)

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class W3 {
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
  public static string Txt(IntPtr h) { var sb = new StringBuilder(512); SendMessageW(h, 0x000D, (IntPtr)512, sb); return sb.ToString(); }
  public static void Click(IntPtr h) { SendMessageW(h, 0x00F5, IntPtr.Zero, IntPtr.Zero); }
}
"@
Add-Type -TypeDefinition $code
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$dir = Join-Path $PSScriptRoot 'out'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
$log = New-Object System.Collections.Generic.List[string]

$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { $log.Add('process not running'); Set-Content (Join-Path $dir 'click-start.log') $log; exit 1 }

$before = @(Get-ChildItem $AppDir -Force -File | ForEach-Object { $_.Name })

$main = [IntPtr]::Zero
foreach ($h in [W3]::Tops([uint32]$p.Id)) {
    if ([W3]::Cls($h) -eq 'TFPrincipale') { $main = $h }
}
$log.Add('main hwnd=' + $main)

$start = [IntPtr]::Zero
foreach ($c in [W3]::Kids($main)) {
    if ([W3]::Cls($c) -eq 'TButton' -and [W3]::Txt($c) -eq 'Start') { $start = $c }
}
$log.Add('start button hwnd=' + $start)
if ($start -ne [IntPtr]::Zero) {
    [W3]::Click($start)
    $log.Add('clicked Start')
}
Start-Sleep -Milliseconds $WaitMs

# screenshot
$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
$shot = Join-Path $dir 'after-start.png'
$bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
$log.Add('screenshot ' + $shot)

$log.Add('--- windows after start ---')
foreach ($h in [W3]::Tops([uint32]$p.Id)) {
    $log.Add(('{0,-28} vis={1,-5} title={2}' -f [W3]::Cls($h), [W3]::IsWindowVisible($h), [W3]::Txt($h)))
}

$after = @(Get-ChildItem $AppDir -Force -File | ForEach-Object { $_.Name })
$new = Compare-Object $before $after | Where-Object { $_.SideIndicator -eq '=>' }
if ($new) {
    $log.Add('--- new files in app dir ---')
    foreach ($n in $new) { $log.Add($n.InputObject) }
} else { $log.Add('--- no new files in app dir ---') }

$logOut = Join-Path $dir 'click-start.log'
Set-Content -Path $logOut -Value $log -Encoding UTF8
Write-Output ('OK -> ' + $logOut)
