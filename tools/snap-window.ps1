param(
    [string]$ProcName = '',
    [string]$OutDir = (Join-Path $PSScriptRoot 'out')
)

# Captures every visible top-level window of a process with PrintWindow,
# so the result is correct even when another window covers it.

Add-Type -AssemblyName System.Drawing

$code = @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class Snap {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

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
}
"@

Add-Type -TypeDefinition $code -ReferencedAssemblies System.Drawing

# installed build = visupc32.exe, repo copy = gVisupc32.exe
$names = if ($ProcName) { @($ProcName) } else { @('visupc32', 'gVisupc32') }
$p = Get-Process -Name $names -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Write-Output ('process not running (' + ($names -join ', ') + ')'); exit 1 }

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir | Out-Null }

$made = New-Object System.Collections.Generic.List[string]
foreach ($h in [Snap]::TopWindows([uint32]$p.Id)) {
    if (-not [Snap]::IsWindowVisible($h)) { continue }
    $title = [Snap]::Text($h)
    $r = New-Object Snap+RECT
    [void][Snap]::GetWindowRect($h, [ref]$r)
    $w = $r.Right - $r.Left; $hgt = $r.Bottom - $r.Top
    if ($w -le 0 -or $hgt -le 0) { continue }

    $bmp = New-Object System.Drawing.Bitmap($w, $hgt)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $hdc = $g.GetHdc()
    # 2 = PW_RENDERFULLCONTENT (Vista+), needed for GDI+ / themed windows
    [void][Snap]::PrintWindow($h, $hdc, 2)
    $g.ReleaseHdc($hdc)
    $g.Dispose()

    $safe = ($title -replace '[^\w\- ]', '_').Trim()
    if (-not $safe) { $safe = 'notitle' }
    $file = Join-Path $OutDir ('snap-{0}-{1}.png' -f [int64]$h, $safe)
    $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    $made.Add(('{0}  {1}x{2}  title="{3}"' -f $file, $w, $hgt, $title))
}

if ($made.Count -eq 0) { Write-Output 'no visible window captured' } else { $made | ForEach-Object { Write-Output $_ } }
