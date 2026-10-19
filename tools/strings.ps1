param([string]$Path, [string]$OutName = 'strings.txt', [int]$MinLen = 3)

$outDir = 'D:\Projects\Autinor\tools\out'
$bytes = [System.IO.File]::ReadAllBytes($Path)
$res = New-Object System.Collections.Generic.List[string]
$res.Add('=== ' + $Path + '  (' + $bytes.Length + ' bytes)')

$sb = New-Object System.Text.StringBuilder
$start = 0
for ($i = 0; $i -le $bytes.Length; $i++) {
    $ok = $false
    if ($i -lt $bytes.Length) {
        $c = $bytes[$i]
        if ($c -ge 32 -and $c -lt 127) { $ok = $true }
    }
    if ($ok) {
        if ($sb.Length -eq 0) { $start = $i }
        [void]$sb.Append([char]$bytes[$i])
    } else {
        if ($sb.Length -ge $MinLen) {
            $res.Add(('{0:X5}  {1}' -f $start, $sb.ToString()))
        }
        [void]$sb.Clear()
    }
}

Set-Content -Path (Join-Path $outDir $OutName) -Value $res -Encoding UTF8
Write-Output ('OK ' + $res.Count)
