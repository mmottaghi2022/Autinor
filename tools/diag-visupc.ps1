#
#  Reports where the VisuPC binary actually is, which build it is, and whether
#  something (Defender / MSI repair) removed it.  Read-only.
#
#      powershell -ExecutionPolicy Bypass -File tools\diag-visupc.ps1
#
param(
    [string]$Install = 'C:\Program Files (x86)\Autinor\Visupc',
    [string]$Source  = 'D:\Projects\Autinor\Visupc verjen4',
    [string]$Out     = (Join-Path $PSScriptRoot 'out\diag-visupc.txt')
)

$lines = New-Object System.Collections.Generic.List[string]
function Add($s) { $lines.Add([string]$s) }

foreach ($dir in @($Install, $Source)) {
    Add ('=== ' + $dir)
    if (-not [System.IO.Directory]::Exists($dir)) { Add '  (missing folder)'; continue }

    $exes = [System.IO.Directory]::GetFiles($dir, '*.exe')
    if ($exes.Count -eq 0) { Add '  (no .exe)' }
    foreach ($f in $exes) {
        $fi = New-Object System.IO.FileInfo($f)
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($f)
        Add ('  {0,-22} {1,10}  {2}  ver={3}  product={4}' -f $fi.Name, $fi.Length, $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $vi.FileVersion, $vi.ProductVersion)
    }

    foreach ($n in @('visupc.vpc', 'iCan.vpc', 'PcCan2.par')) {
        $p = Join-Path $dir $n
        $ok = [System.IO.File]::Exists($p)
        Add ('  {0,-22} {1}' -f $n, $(if ($ok) { 'present' } else { 'MISSING' }))
    }
    $vpc = Join-Path $dir 'visupc.vpc'
    if ([System.IO.File]::Exists($vpc)) {
        $ican = Select-String -LiteralPath $vpc -Pattern '^\s*ICAN\s*=' -Encoding Default | Select-Object -First 1
        Add ('  [Fichiers] ICAN      ' + $(if ($ican) { $ican.Line.Trim() } else { 'MISSING -> "Identification unknown"' }))
    }
}

Add '=== running processes'
$procs = Get-Process -Name visupc32, gVisupc32 -ErrorAction SilentlyContinue
if (-not $procs) { Add '  none' } else { foreach ($p in $procs) { Add ('  pid {0}  {1}  start {2}' -f $p.Id, $p.ProcessName, $p.StartTime) } }

Add '=== Defender detections (newest 8)'
try {
    $t = Get-MpThreatDetection -ErrorAction Stop
    if (-not $t) { Add '  none' }
    else {
        foreach ($d in ($t | Sort-Object InitialDetectionTime -Descending | Select-Object -First 8)) {
            Add ('  {0}  id={1}  {2}' -f $d.InitialDetectionTime.ToString('yyyy-MM-dd HH:mm'), $d.ThreatID, (($d.Resources) -join '; '))
        }
    }
} catch { Add ('  query failed: ' + $_.Exception.Message) }

Add '=== Defender exclusions'
try {
    $pref = Get-MpPreference -ErrorAction Stop
    Add ('  paths: ' + $(if ($pref.ExclusionPath) { $pref.ExclusionPath -join '; ' } else { '(none)' }))
    Add ('  procs: ' + $(if ($pref.ExclusionProcess) { $pref.ExclusionProcess -join '; ' } else { '(none)' }))
} catch { Add ('  query failed: ' + $_.Exception.Message) }

$lines | Set-Content -LiteralPath $Out -Encoding UTF8
$lines | ForEach-Object { Write-Host $_ }
