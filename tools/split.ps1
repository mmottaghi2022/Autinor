$ErrorActionPreference = 'Stop'
$p = 'D:\Projects\Autinor\tools\out\sertap.log'
$o = 'D:\Projects\Autinor\tools\out'
try {
    $lines = Get-Content $p
    "read $($lines.Count) lines" | Set-Content "$o\s1.txt"
    $tx = @($lines | Where-Object { $_.Contains(' TX h=') })
    $rx = @($lines | Where-Object { $_.Contains(' RX h=') })
    "tx=$($tx.Count) rx=$($rx.Count)" | Add-Content "$o\s1.txt"
    $tx | Set-Content "$o\tx.txt"
    $rx | Set-Content "$o\rx.txt"
    $lines | Select-Object -Last 8 | Set-Content "$o\tail.txt"
    "done" | Add-Content "$o\s1.txt"
} catch {
    $_ | Out-String | Add-Content "$o\s1.txt"
}
