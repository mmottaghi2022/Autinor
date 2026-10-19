# check-docs.ps1 -- every relative link in the repo's markdown must point at a *tracked* file.
#
#   pwsh -NoProfile -File tools/check-docs.ps1
#
# Why tracked and not merely present: docs\ cites the analysis scripts, and until the
# .gitignore allow list was fixed those links pointed at files that only existed on the
# author's disk (tools\ghidra\* and tools\disasm\* were ignored wholesale). A clone, a
# Codespace and GitHub's own file view all showed broken links. This check reads
# `git ls-files`, so that class of mistake fails the build instead of shipping.
#
# Checked : [text](relative/path.md) -- any link whose target is not a URL or an anchor.
# Skipped : http(s)/mailto links, pure anchors, and targets that do not name a file
#           (a directory link is not verifiable this way and is not used in docs\).
# Exit code 0 = every link resolves to a tracked file, 1 = at least one is broken.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
while ($root -and -not (Test-Path (Join-Path $root 'docs'))) { $root = Split-Path $root }
if (-not $root) { throw "cannot locate the repo root above $PSScriptRoot" }

$tracked = @()      # lowercase, forward slashes -- for membership tests
$files   = @()      # as recorded by git -- for opening files
$gitOk = $false
Push-Location $root
try {
    $ls = git ls-files 2>$null
    if ($LASTEXITCODE -eq 0) {
        $gitOk = $true
        $files   = @($ls)
        $tracked = @($ls | ForEach-Object { $_.ToLower() })
    }
}
finally { Pop-Location }

if (-not $gitOk) { Write-Host 'not a git checkout -- falling back to the working tree (ignored files will pass)' }

if ($gitOk) {
    # only files git knows about: generated and ignored scratch markdown must not be audited
    $md = @($files | Where-Object { $_ -like '*.md' } |
            ForEach-Object { Get-Item (Join-Path $root ($_ -replace '/', [IO.Path]::DirectorySeparatorChar)) } |
            Sort-Object FullName)
}
else {
    $md = @(Get-ChildItem -Path $root -Filter *.md -Recurse -File |
            Where-Object { $_.FullName -notmatch '[\\/](\.git|can)[\\/]' } |
            Sort-Object FullName)
}
if ($md.Count -eq 0) { Write-Host 'no markdown found'; exit 1 }

$rx = [regex]'\]\(\s*([^)\s#]+)'
$links = 0
$broken = @()
foreach ($f in $md) {
    $rel = $f.FullName.Substring($root.Length + 1)
    foreach ($m in $rx.Matches([IO.File]::ReadAllText($f.FullName))) {
        $target = $m.Groups[1].Value
        if ($target -match '^[a-z][a-z0-9+.-]*:') { continue }
        if ($target -match '^/') { $broken += ('{0} -> {1} (absolute path)' -f $rel, $target); continue }
        $links++
        $sep  = [IO.Path]::DirectorySeparatorChar
        $full = [IO.Path]::GetFullPath((Join-Path (Split-Path $f.FullName) ($target -replace '/', $sep)))
        $inside = $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
        if (-not $inside) { $broken += ('{0} -> {1} (outside the repo)' -f $rel, $target); continue }
        $want = ($full.Substring($root.Length + 1) -replace '\\', '/').ToLower()
        if ($gitOk) {
            if ($tracked -notcontains $want) { $broken += ('{0} -> {1} (not tracked)' -f $rel, $target) }
        }
        elseif (-not (Test-Path $full)) { $broken += ('{0} -> {1} (missing)' -f $rel, $target) }
    }
}

'{0} markdown file(s), {1} relative link(s) checked' -f $md.Count, $links
if ($broken.Count -gt 0) {
    $broken | ForEach-Object { Write-Host ('  FAIL  ' + $_) -ForegroundColor Red }
    '{0} broken link(s)' -f $broken.Count
    exit 1
}
'  ok    every link resolves to a tracked file'
