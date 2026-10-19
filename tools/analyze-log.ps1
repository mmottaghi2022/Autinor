$log = 'D:\Projects\Autinor\tools\out\sertap.log'
$out = 'D:\Projects\Autinor\tools\out\analyze.txt'
$lines = Get-Content $log
$r = New-Object System.Collections.Generic.List[string]

$r.Add('total lines: ' + $lines.Count)
$tx = $lines | Where-Object { $_ -match ' TX ' }
$rx = $lines | Where-Object { $_ -match ' RX ' }
$r.Add('TX lines: ' + $tx.Count + '   RX lines: ' + $rx.Count)

$r.Add('')
$r.Add('=== unique TX payloads ===')
$tx | ForEach-Object { ($_ -split ' : ')[1] } | Group-Object | Sort-Object Count -Descending | ForEach-Object {
    $r.Add(('{0,7} x  {1}' -f $_.Count, $_.Name))
}

$r.Add('')
$r.Add('=== unique RX payloads ===')
$rx | ForEach-Object { ($_ -split ' : ')[1] } | Group-Object | Sort-Object Count -Descending | ForEach-Object {
    $r.Add(('{0,7} x  {1}' -f $_.Count, $_.Name))
}

$r.Add('')
$r.Add('=== first 40 non-flood lines (transitions) ===')
$prev = ''
$n = 0
foreach ($l in $lines) {
    if ($l -match ' TX ') { $key = ((($l -split ' : ')[1])) }
    elseif ($l -match ' RX ') { $key = 'RX' + ((($l -split ' : ')[1])) }
    else { $key = $l }
    $t = ($l -split ' ')[0]
    if ($key -ne $prev) {
        $r.Add($l)
        $prev = $key
        $n++
        if ($n -ge 40) { break }
    }
}

$r.Add('')
$r.Add('=== last 10 lines ===')
$lines | Select-Object -Last 10 | ForEach-Object { $r.Add($_) }

$r.Add('')
$r.Add('=== first/last timestamp ===')
$r.Add('first: ' + ($lines | Select-Object -First 1))
$r.Add('last : ' + ($lines | Select-Object -Last 1))

Set-Content -Path $out -Value $r -Encoding UTF8
Write-Output 'OK'
