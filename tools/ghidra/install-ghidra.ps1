# install-ghidra.ps1 -- portable (no admin, no PATH change) Ghidra + JDK for this project.
#
#   powershell -ExecutionPolicy Bypass -File tools\ghidra\install-ghidra.ps1
#   powershell ... -File install-ghidra.ps1 -Root D:\tools -KeepZips
#
# Downloads the official Ghidra release from GitHub and the matching Temurin JDK,
# unpacks both with tar.exe and prints the two paths the rest of the tooling needs.
# Re-running is cheap: an archive that is already the right size is not downloaded again.
#
# Ghidra 12.1.4 declares application.java.min=21 (Ghidra/application.properties),
# so JDK 21 LTS is used. Nothing is installed system-wide; nothing is added to PATH.
[CmdletBinding()]
param(
    [string]$Root = 'D:\tools',
    [string]$GhidraUrl = 'https://github.com/NationalSecurityAgency/ghidra/releases/download/Ghidra_12.1.4_build/ghidra_12.1.4_PUBLIC_20260921.zip',
    [string]$GhidraSizeMB = 543.3,
    [string]$JdkUrl = 'https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.12.1%2B1/OpenJDK21U-jdk_x64_windows_hotspot_21.0.12.1_1.zip',
    [string]$JdkSizeMB = 195.6,
    [switch]$KeepZips
)

$ErrorActionPreference = 'Stop'

function Get-File($url, $dest, $sizeMB) {
    $name = Split-Path $dest -Leaf
    $want = [int64]($sizeMB * 1MB)
    if ((Test-Path $dest) -and ((Get-Item $dest).Length -ge $want * 0.98)) {
        Write-Host "  $name already downloaded"
        return
    }
    Write-Host "  downloading $name ($sizeMB MB) ..."
    # curl.exe ships with Windows 10 1803+ and resumes/retries better than Invoke-WebRequest
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        & $curl.Source -L --retry 5 --retry-delay 3 --fail -o $dest $url
        if ($LASTEXITCODE -ne 0) { throw "curl failed for $url (exit $LASTEXITCODE)" }
    } else {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
    }
    $got = (Get-Item $dest).Length
    if ($got -lt $want * 0.98) { throw "$name is $([math]::Round($got/1MB,1)) MB, expected ~$sizeMB MB" }
}

$dl = Join-Path $Root '_dl'
New-Item -ItemType Directory -Force -Path $dl | Out-Null

Write-Host 'iCAN Ghidra setup'
Get-File $GhidraUrl (Join-Path $dl 'ghidra.zip') $GhidraSizeMB
Get-File $JdkUrl (Join-Path $dl 'jdk21.zip') $JdkSizeMB

# tar.exe (bsdtar) reads zip archives and is far quicker than Expand-Archive
$tar = Get-Command tar.exe -ErrorAction SilentlyContinue
if (-not $tar) { throw 'tar.exe not found (Windows 10 1803+ required)' }

Write-Host '  extracting ghidra ...'
& $tar.Source -xf (Join-Path $dl 'ghidra.zip') -C $Root
Write-Host '  extracting jdk ...'
$jdkDir = Join-Path $Root 'jdk21'
New-Item -ItemType Directory -Force -Path $jdkDir | Out-Null
& $tar.Source -xf (Join-Path $dl 'jdk21.zip') -C $jdkDir

$ghidra = (Get-ChildItem $Root -Directory | Where-Object { $_.Name -like 'ghidra_*_PUBLIC' } |
    Sort-Object Name -Descending | Select-Object -First 1).FullName
$jdk = (Get-ChildItem $jdkDir -Directory | Select-Object -First 1).FullName
if (-not $ghidra -or -not (Test-Path (Join-Path $ghidra 'support\analyzeHeadless.bat'))) {
    throw 'Ghidra extraction looks incomplete (support\analyzeHeadless.bat missing)'
}
if (-not (Test-Path (Join-Path $jdk 'bin\java.exe'))) { throw 'JDK extraction looks incomplete' }

$javaVersion = (& (Join-Path $jdk 'bin\java.exe') -version 2>&1) -join ' '
Write-Host ''
Write-Host "Ghidra : $ghidra"
Write-Host "JDK    : $jdk"
Write-Host "Java   : $javaVersion"
Write-Host ''
Write-Host 'Set these before running headless:'
Write-Host "  `$env:JAVA_HOME = '$jdk'"
Write-Host "  `$env:PATH = `"$jdk\bin;`$env:PATH`""
Write-Host ''
Write-Host "GUI: $ghidra\ghidraRun.bat"

if (-not $KeepZips) {
    Remove-Item (Join-Path $dl 'ghidra.zip'), (Join-Path $dl 'jdk21.zip') -Force -ErrorAction SilentlyContinue
}
