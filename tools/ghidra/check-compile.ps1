# check-compile.ps1 -- compile the Ghidra scripts against the installed jars.
#
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\check-compile.ps1
#   ... -File check-compile.ps1 -Script IcanVerifyNames.java
#
# Catches Ghidra API drift (e.g. getListing() was removed from FlatProgramAPI in 12.x)
# in a second instead of waiting for a full headless import. Class files go to a temp
# dir outside the repo.
[CmdletBinding()]
param(
    [string]$Ghidra,
    [string]$Jdk,
    [string[]]$Script,
    [string]$OutDir = 'D:\tools\_jcheck'
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not $Ghidra) {
    $Ghidra = (Get-ChildItem 'D:\tools' -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'ghidra_*_PUBLIC' } |
        Sort-Object Name -Descending | Select-Object -First 1).FullName
}
if (-not $Ghidra) { throw 'Ghidra not found -- run tools\ghidra\install-ghidra.ps1 first' }
if (-not $Jdk) {
    $Jdk = (Get-ChildItem 'D:\tools\jdk21' -Directory -ErrorAction SilentlyContinue |
        Select-Object -First 1).FullName
}
if (-not $Jdk) { throw 'JDK not found -- run tools\ghidra\install-ghidra.ps1 first' }

$javac = Join-Path $Jdk 'bin\javac.exe'
if (-not (Test-Path $javac)) { throw "missing $javac" }

# every <module>/lib directory, as java classpath wildcards ("dir\*" expands to its jars)
$libDirs = Get-ChildItem (Join-Path $Ghidra 'Ghidra') -Recurse -Directory -Filter lib -ErrorAction SilentlyContinue
$cp = ($libDirs | ForEach-Object { "$($_.FullName)\*" }) -join ';'
if (-not $cp) { throw 'no Ghidra lib directories found' }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Get-ChildItem $OutDir -Filter *.class -Recurse -ErrorAction SilentlyContinue | Remove-Item -Force

if (-not $Script -or $Script.Count -eq 0) {
    $Script = @(Get-ChildItem $scriptDir -Filter *.java | ForEach-Object { $_.Name })
}
$targets = $Script | ForEach-Object { Join-Path $scriptDir $_ }
foreach ($t in $targets) { if (-not (Test-Path $t)) { throw "missing $t" } }

Write-Host "javac   : $javac"
Write-Host "cp dirs : $($libDirs.Count)"
foreach ($t in $targets) { Write-Host "script  : $t" }

& $javac -nowarn -d $OutDir -cp $cp $targets
if ($LASTEXITCODE -eq 0) {
    Write-Host 'COMPILE OK'
} else {
    Write-Host "COMPILE FAILED (exit $LASTEXITCODE)"
}
exit $LASTEXITCODE
