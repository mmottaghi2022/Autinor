<#
    Upgrades the installed VisuPC (C:\Program Files (x86)\Autinor\Visupc) to the
    iCAN-capable 0.30.0.62 build.

    Why: the MSI "VISUPC for Windows [0.11.0.20].msi" ships a 2003 program plus a
    2003 visupc.vpc whose [Fichiers] section has no ICAN key, and it does not ship
    iCan.vpc at all. VisuPC resolves the identity string it gets from the
    controller through visupc.vpc -> [Fichiers] -> <device>.vpc, so an iCAN board
    (firmware banner "ICAN-V4.29 191025") cannot be identified and VisuPC shows
    message #1: Identification "%s" unknown !
    Copying iCan.vpc alone is NOT enough - the [Fichiers] entry must exist as well,
    and the 2003 exe cannot run outside its MSI-installed folder (EOleSysError).
    Re-running the MSI restores the 2003 visupc.vpc, which is why a reinstall undoes
    a manual fix.

    Usage (self-elevates, UAC prompt):
        powershell -ExecutionPolicy Bypass -File tools\install-visupc-030.ps1
#>
param(
    [string]$Source = 'D:\Projects\Autinor\Visupc verjen4',
    [string]$Target = 'C:\Program Files (x86)\Autinor\Visupc'
)

$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Not elevated - relaunching with a UAC prompt ...'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'),
                 '-Source', ('"' + $Source + '"'), '-Target', ('"' + $Target + '"'))
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs
    return
}

# The elevated console closes on exit, so every outcome is also written here.
$summary = Join-Path $env:ProgramData 'Visupc-install-result.txt'
trap { ('ERROR: ' + $_.Exception.Message) | Out-File -FilePath $summary -Encoding UTF8 -Append; exit 1 }
('elevated run ' + (Get-Date -Format s)) | Out-File -FilePath $summary -Encoding UTF8

# Only these files differ between the 2003 install and the 0.30 build; everything
# else in the folder is left alone.
$map = [ordered]@{
    'gVisupc32.exe' = 'visupc32.exe'   # 0.30.0.62 binary (kept under the installed name)
    'visupc.vpc'    = 'visupc.vpc'     # [Fichiers] with ICAN=iCan.Vpc, 85 mappings
    'iCan.vpc'      = 'iCan.vpc'       # ICAN device definition ([Visupc] ID=iCAN, EcrAdr16=1)
    'iCan.sim'      = 'iCan.sim'       # offline simulation of the same board
    'visupc.en'     = 'visupc.en'      # UI/message strings (incl. message #1)
    'visupc.de'     = 'visupc.de'
    'Visupc.ch'     = 'Visupc.ch'
}

foreach ($src in $map.Keys) {
    $p = Join-Path $Source $src
    if (-not (Test-Path -LiteralPath $p)) { throw "missing source file: $p" }
}
if (-not (Test-Path -LiteralPath $Target)) { throw "target folder not found: $Target" }

$running = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue
if ($running) {
    Write-Host ('stopping VisuPC (pid {0})' -f (($running | ForEach-Object { $_.Id }) -join ','))
    $running | Stop-Process -Force
    Start-Sleep -Seconds 2
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = Join-Path $env:ProgramData ('Visupc-backup-' + $stamp)
New-Item -ItemType Directory -Path $backup -Force | Out-Null
foreach ($dst in $map.Values) {
    $p = Join-Path $Target $dst
    if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination $backup -Force }
}
Write-Host ('backup of the previous files: {0}' -f $backup)

foreach ($src in $map.Keys) {
    Copy-Item -LiteralPath (Join-Path $Source $src) -Destination (Join-Path $Target $map[$src]) -Force
    Write-Host ('  copied {0} -> {1}' -f $src, $map[$src])
}

# --- verification -------------------------------------------------------------
$exe = Join-Path $Target 'visupc32.exe'
$vpc = Join-Path $Target 'visupc.vpc'
$ver = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion
$ican = (Select-String -LiteralPath $vpc -Pattern '^\s*ICAN\s*=' -Encoding Default | Select-Object -First 1).Line
$maps = (Select-String -LiteralPath $vpc -Pattern '\.vpc\s*$' -Encoding Default | Measure-Object).Count
$defn = Test-Path -LiteralPath (Join-Path $Target 'iCan.vpc')

$result = @(
    ('source  : {0}' -f $Source),
    ('target  : {0}' -f $Target),
    ('backup  : {0}' -f $backup),
    ('exe     : {0}  (expected 0.30.0.62)' -f $ver),
    ('ICAN    : {0}' -f ($(if ($ican) { $ican.Trim() } else { 'MISSING' }))),
    ('mappings: {0}  (expected 85)' -f $maps),
    ('iCan.vpc: {0}' -f $defn)
)

$ok = ($ver -eq '0.30.0.62' -and $ican -and $maps -eq 85 -and $defn)
$result += ('RESULT  : {0}' -f $(if ($ok) { 'OK' } else { 'INCOMPLETE' }))
$result | Tee-Object -FilePath $summary -Append | ForEach-Object { Write-Host $_ }

if (-not $ok) { exit 2 }

