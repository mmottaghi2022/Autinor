param([string]$Dir = 'D:\Projects\Autinor\Visupc verjen4', [string]$OutName = 'vpcflash.txt')

# Report, for every .vpc in $Dir, whether it references the flash-monitor form (TFFlash)
# and what ID / device text / pages it declares.
$out = New-Object System.Collections.Generic.List[string]
$out.Add('file | ID | Texte | TFFlash | pages')
$files = Get-ChildItem $Dir -File | Where-Object { $_.Name -match '\.(vpc|VPC)$' }
foreach ($f in ($files | Sort-Object Name)) {
    $txt = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($f.FullName))
    $txt = $txt -replace "`0", ''
    $id = ''
    $tex = ''
    $m = [regex]::Match($txt, '(?im)^\s*ID=([^\r\n]*)')
    if ($m.Success) { $id = $m.Groups[1].Value.Trim() }
    $m = [regex]::Match($txt, '(?im)^\s*Texte=([^\r\n]*)')
    if ($m.Success) { $tex = $m.Groups[1].Value.Trim() }
    $flash = if ($txt -match 'TFFlash') { 'YES' } else { '-' }
    $pages = ([regex]::Matches($txt, '(?im)^\s*(%[A-Za-z]+)\s*=\s*([0-9A-Fa-f]+),([0-9A-Fa-f]+)') | ForEach-Object { $_.Groups[1].Value + '=' + $_.Groups[2].Value + '-' + $_.Groups[3].Value }) -join ' '
    $out.Add(('{0} | {1} | {2} | {3} | {4}' -f $f.Name, $id, $tex, $flash, $pages))
}
Set-Content -Path (Join-Path 'D:\Projects\Autinor\tools\out' $OutName) -Value $out -Encoding UTF8
Write-Output ('OK ' + $files.Count)
