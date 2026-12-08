#
#  link-cmsis.ps1 -- (re)create firmware\vendor-cmsis as a junction to the vendor CMSIS tree.
#
#      powershell -File landing_node_LCD\firmware\link-cmsis.ps1
#      powershell -File landing_node_LCD\firmware\link-cmsis.ps1 -Check      # exit 1 if the link is dead
#
#  Why a junction at all: the vendor headers live under a path with spaces
#  ("5inch display ips\Display5inch-Firmware 1398-11-08\Libraries\CMSIS"), which make cannot carry
#  comfortably (firmware\app\Makefile says the same), so both builds reach them through
#  firmware\vendor-cmsis.
#
#  Why this script exists: a directory junction is a filesystem object, NOT a file. It does not survive
#  a copy, a ZIP, a git clone or a new PC - the folder arrives empty and every build then stops with
#
#      board.h:13:10: fatal error: stm32f10x.h: No such file or directory
#
#  That is exactly what happened on the first build after the tree moved machines. build.ps1 and
#  build-boot.ps1 call this script themselves when the link is missing, so a fresh copy only needs the
#  vendor tree present - but running it once by hand is the quickest way to check the setup.
#
#  -Target <dir>  point the link at something else (default: the first Display5inch-Firmware*\Libraries\CMSIS)
#
param(
    [string]$Target = '',
    [switch]$Check
)

$ErrorActionPreference = 'Stop'

$fw    = $PSScriptRoot                                   # ...\landing_node_LCD\firmware
$link  = Join-Path $fw 'vendor-cmsis'
$probe = 'CM3\DeviceSupport\ST\STM32F10x\stm32f10x.h'    # the one header every source includes

function Is-LinkOk([string]$path) {
    return (Test-Path -LiteralPath (Join-Path $path $probe))
}

# --- where the vendor tree is -------------------------------------------------
#  It sits beside `firmware` (landing_node_LCD\5inch display ips\Display5inch-Firmware ...\Libraries\CMSIS),
#  but a bench copy sometimes puts it inside firmware\, so both levels are searched.
if (-not $Target) {
    $roots = @($fw, (Split-Path $fw -Parent))
    foreach ($r in $roots) {
        foreach ($c in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -like 'Display5inch-Firmware*' -or $_.Name -like '*display ips*' })) {
            $bases = if ($c.Name -like '*display ips*') {
                         @(Get-ChildItem -LiteralPath $c.FullName -Directory -ErrorAction SilentlyContinue |
                           Where-Object { $_.Name -like 'Display5inch-Firmware*' })
                     } else { @($c) }
            foreach ($b in $bases) {
                $t = Join-Path $b.FullName 'Libraries\CMSIS'
                if (Is-LinkOk $t) { $Target = $t; break }
            }
            if ($Target) { break }
        }
        if ($Target) { break }
    }
}

if ($Check) {
    if (Is-LinkOk $link) { Write-Host ('ok: ' + $link + ' -> ' + (Get-Item -LiteralPath $link).Target); exit 0 }
    Write-Host ('MISSING: ' + $link + ' is empty or absent - run this script without -Check')
    exit 1
}

if (Is-LinkOk $link) {
    $tgt = (Get-Item -LiteralPath $link -Force).Target
    Write-Host ('ok: already linked' + $(if ($tgt) { ' -> ' + ($tgt -join '; ') } else { '' }))
    exit 0
}

if (-not $Target -or -not (Is-LinkOk $Target)) {
    Write-Host 'cannot find the vendor CMSIS tree (CM3\CoreSupport, CM3\DeviceSupport, startup\)'
    Write-Host ('  looked in ' + ((@($fw, (Split-Path $fw -Parent))) -join ' and '))
    Write-Host ('           under Display5inch-Firmware*\Libraries\CMSIS (also through a "5inch display ips" folder)')
    Write-Host '  pass -Target <...>\Libraries\CMSIS if it lives somewhere else'
    exit 1
}

# --- replace the empty folder with the junction ------------------------------
# A copy leaves an EMPTY directory here. Anything with content is not ours to delete.
if (Test-Path -LiteralPath $link) {
    $item = Get-Item -LiteralPath $link -Force
    $kids = @(Get-ChildItem -LiteralPath $link -Force -ErrorAction SilentlyContinue)
    if ($kids.Count -gt 0) {
        Write-Host ('refusing to touch ' + $link + ': it has ' + $kids.Count + ' entries and is not a junction')
        exit 1
    }
    Remove-Item -LiteralPath $link -Recurse -Force
    Write-Host ('removed the empty placeholder ' + $link)
}

try {
    New-Item -ItemType Junction -Path $link -Target $Target | Out-Null
} catch {
    # older shells: mklink /J needs no elevation, only the quoting has to be right
    $rc = cmd /c ('mklink /J "' + $link + '" "' + $Target + '"') 2>&1
    if (-not (Is-LinkOk $link)) {
        Write-Host ('FAILED to create the junction: ' + ($_ | Out-String) + ' ' + ($rc | Out-String))
        exit 1
    }
}

Write-Host ('linked: ' + $link + ' -> ' + $Target)
Write-Host ('  probe: ' + (Test-Path -LiteralPath (Join-Path $link $probe)))
exit 0
