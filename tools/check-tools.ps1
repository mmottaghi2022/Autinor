# check-tools.ps1 -- every tools script must parse, and every embedded C# helper must
# compile and actually expose the methods the PowerShell calls on it.
#
#   powershell -ExecutionPolicy Bypass -File tools\check-tools.ps1
#
# Why: most of these scripts reach into VisuPC through a small Add-Type class (W2..W8,
# C1, H1, M2, Snap, S1) and call it by name from PowerShell. A typo there is invisible
# to a syntax check -- the script parses fine and only dies seconds later, halfway
# through a run that may have already started or stopped the app. This check caught
# session.ps1 calling [W8]::Click() when the class never defined Click.
#
# Checked : PowerShell parse errors, C# compile errors, [Class]::Method( with no
#           matching member (instance/static, any overload).
# Exit code 0 = clean, 1 = at least one problem.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$tools = $PSScriptRoot
$outDir = Join-Path $tools 'out'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

$files    = @(Get-ChildItem -Path $tools -Filter *.ps1 -File)
$canDir   = Join-Path $tools 'can'
if (Test-Path $canDir) {
    # the CAN helpers sit in tools\can and must be covered too
    $files += @(Get-ChildItem -Path $canDir -Filter *.ps1 -File -ErrorAction SilentlyContinue)
}
$files    = @($files | Sort-Object FullName)
$problems = @()
$classes  = 0
$calls    = 0

foreach ($f in $files) {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors)
    if ($errors.Count) {
        $problems += ('{0}: parse error(s): {1}' -f $f.Name, (($errors | ForEach-Object { $_.Message }) -join '; '))
        continue
    }

    $text  = [IO.File]::ReadAllText($f.FullName)
    $match = [regex]::Match($text, '(?s)\$code = @"\r?\n(.*?)\r?\n"@')
    if (-not $match.Success) { continue }

    $block = $match.Groups[1].Value
    $cls   = [regex]::Match($block, 'public class (\w+)')
    if (-not $cls.Success) { $problems += ('{0}: embedded code block declares no class' -f $f.Name); continue }
    $name = $cls.Groups[1].Value
    $classes++

    # re-running this check in the same session must not hit "type already exists"
    $type = $name -as [type]
    if (-not $type) {
        try {
            Add-Type -TypeDefinition $block -ReferencedAssemblies System.Drawing, System.Windows.Forms -ErrorAction Stop
            $type = $name -as [type]
        }
        catch {
            $problems += ('{0}: [{1}] does not compile: {2}' -f $f.Name, $name, $_.Exception.Message)
            continue
        }
    }

    $defined = @($type.GetMethods() | ForEach-Object { $_.Name })
    $wanted  = @([regex]::Matches($text, ('\[' + $name + '\]::(\w+)\s*\(')) |
                 ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $calls += $wanted.Count
    $missing = @($wanted | Where-Object { $defined -notcontains $_ })
    if ($missing.Count) {
        $problems += ('{0}: [{1}] has no method {2}' -f $f.Name, $name, ($missing -join ', '))
    }
}

'{0} script(s) parsed, {1} embedded helper class(es), {2} member call(s) resolved' -f $files.Count, $classes, $calls
if ($problems.Count -gt 0) {
    $problems | ForEach-Object { Write-Host ('  FAIL  ' + $_) -ForegroundColor Red }
    '{0} problem(s)' -f $problems.Count
    exit 1
}
'  ok    every embedded helper compiles and resolves its calls'
exit 0
