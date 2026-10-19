$ErrorActionPreference = 'Stop'
$o = 'D:\Projects\Autinor\tools\out'
$res = New-Object System.Collections.Generic.List[string]

# ---- unique TX payloads ----
try {
    $counts = @{}
    $total = 0
    foreach ($l in (Get-Content "$o\tx.txt")) {
        $i = $l.IndexOf(' : ')
        if ($i -lt 0) { continue }
        $payload = $l.Substring($i + 3)
        $j = $payload.IndexOf('   |')
        if ($j -ge 0) { $payload = $payload.Substring(0, $j) }
        if ($counts.ContainsKey($payload)) { $counts[$payload]++ } else { $counts[$payload] = 1 }
        $total++
    }
    $res.Add("TX total=$total distinct=$($counts.Count)")
    $res.Add('--- by count ---')
    $counts.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 40 | ForEach-Object {
        $res.Add(('{0,7} x  {1}' -f $_.Value, $_.Key))
    }
} catch { $res.Add('tx error: ' + $_) }
