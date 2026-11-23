#
#  listen-2m.ps1 -- listen on the PROGRAM header at the application's rate and print whatever arrives.
#
#      powershell -File tools\out\listen-2m.ps1 -Port COM5 -Sec 25
#
#  The vendor firmware prints a boot banner at 2 000 000 baud 8N1 every time it starts
#  ("CONFIG_Load: OK(...)", "LCD_Init: OK", "MEM_Init: ...", "operation mode!"). So if a button makes
#  text appear, that button is RESET - which is exactly what we need to know, and it also proves the
#  board->PC direction of the lead.
#
#  Read-only: the port is opened, nothing is written.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 115200,
    [int]$Sec = 25
)

$ErrorActionPreference = 'Continue'
$f = 'D:\Projects\Autinor\tools\out\listen-2m.txt'
Set-Content -LiteralPath $f -Value ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Port + ' @ ' + $Baud + ' 8N1 for ' + $Sec + ' s') -Encoding utf8

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 200
    $sp.DtrEnable = $true            # DTR = BOOT0 on this lead: assert it (pin LOW) or opening the
                                     # port parks BOOT0 high and the next reset lands in the loader
    $sp.RtsEnable = $false           # RTS = RESET, released
    $sp.Open()
} catch {
    Add-Content -LiteralPath $f ('cannot open: ' + $_.Exception.Message)
    Write-Output 'cannot open'; exit 3
}

$start = Get-Date
$total = 0
$burst = New-Object System.Collections.Generic.List[byte]
$lastByte = Get-Date

while (((Get-Date) - $start).TotalSeconds -lt $Sec) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $burst.Add($tmp[$i]) }
        $total += $n
        $lastByte = Get-Date
    } else {
        # a gap of 150 ms closes the burst, so each button press shows up separately
        if ($burst.Count -and ((Get-Date) - $lastByte).TotalMilliseconds -gt 150) {
            $hex = (($burst | Select-Object -First 64 | ForEach-Object { $_.ToString('X2') }) -join ' ')
            $asc = -join ($burst | Select-Object -First 120 | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
            Add-Content -LiteralPath $f ('+' + [int]((Get-Date) - $start).TotalSeconds + 's  ' + $burst.Count + ' B')
            Add-Content -LiteralPath $f ('   ' + $hex)
            Add-Content -LiteralPath $f ('   ' + $asc)
            if ($asc -match 'CONFIG_Load|LCD_Init|operation mode|MEM_Init') {
                Add-Content -LiteralPath $f '   >>> that is the vendor firmware boot banner: this press was RESET'
            }
            $burst.Clear()
        }
        Start-Sleep -Milliseconds 10
    }
}

if ($burst.Count) {
    $asc = -join ($burst | Select-Object -First 120 | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
    Add-Content -LiteralPath $f ('end  ' + $burst.Count + ' B')
    Add-Content -LiteralPath $f ('   ' + $asc)
}
$sp.Close()
Add-Content -LiteralPath $f ('total ' + $total + ' byte(s)')
if ($total -eq 0) {
    Add-Content -LiteralPath $f 'nothing arrived: either no reset happened, or the board->PC wire is not carrying'
}
Write-Output ('total ' + $total + ' bytes - see ' + $f)
