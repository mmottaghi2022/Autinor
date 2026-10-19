# export-decomp.ps1 -- dump the Ghidra decompiler output of the recovered iCAN functions.
#
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\export-decomp.ps1
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\export-decomp.ps1 -Out C:\tmp\iCan.c
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\export-decomp.ps1 -Reimport
#
# Needs the project from `run-headless.ps1 -KeepProject` (D:\tools\ghidra_projects\iCan).
# Writes plain C text from Ghidra's decompiler -- one block per recovered function, with
# the CSV address/name/confidence/evidence as a header comment. -Reimport rebuilds the
# project first (import + apply names + export) when there is no project yet.
[CmdletBinding()]
param(
    [string]$Out = 'D:\Projects\Autinor\tools\out\ghidra\iCan.decompiled.c',
    [string]$Program = 'iCan.hex',
    [string]$ProjectDir = 'D:\tools\ghidra_projects',
    [string]$ProjectName = 'iCan',
    [string]$Ghidra,
    [string]$Jdk,
    [switch]$Reimport
)

$ErrorActionPreference = 'Stop'
$runner = Join-Path $PSScriptRoot 'run-headless.ps1'

$common = @{ ProjectDir = $ProjectDir; ProjectName = $ProjectName
             LogDir = 'D:\Projects\Autinor\tools\out\ghidra' }
if ($Ghidra) { $common.Ghidra = $Ghidra }
if ($Jdk) { $common.Jdk = $Jdk }

if ($Reimport -or -not (Test-Path (Join-Path $ProjectDir "$ProjectName.gpr"))) {
    Write-Host '--- import + apply names (project) ---'
    & $runner @common -KeepProject
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

Write-Host '--- decompile ---'
& $runner @common -Process $Program -NoAnalysis `
    -ScriptName 'IcanExportDecomp.java' -ScriptArgs @($Out)
$code = $LASTEXITCODE

if (Test-Path $Out) {
    $lines = (Get-Content $Out).Count
    Write-Host "decompiled file: $Out  ($lines lines)"
} else {
    Write-Host "no output file at $Out"
}
exit $code
