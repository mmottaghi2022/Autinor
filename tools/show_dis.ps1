param(
    [Parameter(Mandatory=$true)][string[]]$Addr,
    [int]$Before = 25,
    [int]$After = 60,
    [string]$Dis = 'D:\Projects\Autinor\tools\out\ican-fw.dis',
    [string]$Out
)
$lines = Get-Content -LiteralPath $Dis
$res = New-Object System.Collections.Generic.List[string]
foreach ($a in $Addr) {
    $pat = '^\s*' + $a.TrimStart('0','x','X').ToUpper() + ':'
    $idx = @()
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match $pat) { $idx += $i; break } }
    if ($idx.Count -eq 0) { $res.Add("=== 0x$a : not found in $Dis") ; continue }
    $i = $idx[0]
    $s = [Math]::Max(0, $i - $Before)
    $e = [Math]::Min($lines.Count - 1, $i + $After)
    $res.Add("=== around 0x$a (line $($i+1)) ===")
    for ($j = $s; $j -le $e; $j++) { $res.Add($lines[$j]) }
}
if ($Out) { $res | Set-Content -LiteralPath $Out -Encoding UTF8 }
$res | ForEach-Object { Write-Host $_ }
