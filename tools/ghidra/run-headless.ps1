# run-headless.ps1 -- import the iCAN firmware into Ghidra and apply the recovered names.
#
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\run-headless.ps1
#   ... -File run-headless.ps1 -Image "..\VERJEN 4.23\iCan.hex" -KeepProject
#   ... -File run-headless.ps1 -Process iCan.hex -NoAnalysis -ScriptName IcanVerifyNames.java
#   ... -File run-headless.ps1 -Process iCan.hex -NoAnalysis `
#           -ScriptName IcanExportDecomp.java -ScriptArgs 'C:\tmp\iCan.c'
#
# Creates (or reuses) a Ghidra project outside the repo, imports the image with the
# ARM Cortex-M language, runs the post-script IcanApplyNames.java and prints the log
# lines the script emits ("iCan: ...").
#
# Notes
#  * default project dir is D:\tools\ghidra_projects so the repo stays clean
#  * -Process <program> skips the import and re-runs a script on a program that is
#    already in the project (that is how IcanVerifyNames checks an earlier run)
#  * -NoAnalysis is passed straight through for quick retries
#  * the RAM block at 0x20000000 is created by the script (CREATE_RAM_BLOCK in the .java)
[CmdletBinding()]
param(
    [string]$Image = 'D:\Projects\Autinor\VERJEN 4.23\iCan.hex',
    [string]$Process,
    [string]$ProjectDir = 'D:\tools\ghidra_projects',
    [string]$ProjectName = 'iCan',
    [string]$Ghidra,
    [string]$Jdk,
    [string]$Processor = 'ARM:LE:32:Cortex',
    [string]$ScriptName = 'IcanApplyNames.java',
    [string[]]$ScriptArgs = @(),
    [string]$LogDir = 'D:\Projects\Autinor\tools\out\ghidra',
    [switch]$NoAnalysis,
    [switch]$KeepProject
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# --- locate Ghidra and a JDK 21+ -------------------------------------------------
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
if (-not $Jdk) {
    foreach ($cand in @($env:JAVA_HOME, (Split-Path -Parent (Split-Path -Parent (Get-Command java.exe -ErrorAction SilentlyContinue).Source)))) {
        if ($cand -and (Test-Path (Join-Path $cand 'bin\java.exe'))) { $Jdk = $cand; break }
    }
}
if (-not $Jdk) { throw 'No JDK found -- run tools\ghidra\install-ghidra.ps1 first' }

$env:JAVA_HOME = $Jdk
$env:PATH = "$Jdk\bin;$env:PATH"
$headless = Join-Path $Ghidra 'support\analyzeHeadless.bat'
if (-not (Test-Path $headless)) { throw "missing $headless" }
if (-not $Process -and -not (Test-Path $Image)) { throw "missing image $Image" }

New-Item -ItemType Directory -Force -Path $ProjectDir, $LogDir | Out-Null
$log = Join-Path $LogDir 'headless.log'
$scriptLog = Join-Path $LogDir 'headless.script.log'
Remove-Item $log, $scriptLog -Force -ErrorAction SilentlyContinue

$hlArgs = @($ProjectDir, $ProjectName)
if ($Process) {
    $hlArgs += @('-process', $Process)
} else {
    $hlArgs += @('-import', $Image, '-processor', $Processor)
}
$hlArgs += @(
    '-log', $log,
    '-scriptlog', $scriptLog,
    '-analysisTimeoutPerFile', '1800'
)
if ($NoAnalysis) { $hlArgs += '-noanalysis' }
if (-not $KeepProject -and -not $Process) { $hlArgs += '-deleteProject' }

# -postScript and its arguments must come last: analyzeHeadless parses the tokens that
# follow the script name as script arguments (e.g. the output path of IcanExportDecomp).
$hlArgs += @('-scriptPath', $scriptDir, '-postScript', $ScriptName)
if ($ScriptArgs.Count -gt 0) { $hlArgs += $ScriptArgs }

Write-Host "Ghidra : $Ghidra"
Write-Host "JDK    : $Jdk"
Write-Host "Import : $(if ($Process) { "none (processing $Process)" } else { $Image })"
Write-Host "Script : $ScriptName"
Write-Host "Log    : $log"
Write-Host '--- headless ---'

& $headless @hlArgs
$code = $LASTEXITCODE

Write-Host '--- iCan: lines ---'
if (Test-Path $scriptLog) { Select-String -Path $scriptLog -Pattern 'iCan:|ERROR|Exception' | ForEach-Object { $_.Line } }
if (Test-Path $log) { Select-String -Path $log -Pattern 'iCan:' | ForEach-Object { $_.Line } }

Write-Host "analyzeHeadless exit code: $code"
exit $code
