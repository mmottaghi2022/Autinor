#
#  reset-listen.ps1 -- pulse RESET through the FTDI's modem lines, then listen on COM5 at 2 Mbaud.
#
#  After flashing, BOOT0 is low so a reset starts the application (not the loader). The reset has to
#  come from D2XX (only it can drive DTR/RTS on this cable) and the D2XX handle must be released before
#  COM5 can be opened, so the pulse happens first and the listener opens straight afterwards.
#
param(
    [string]$Port = 'COM5',
    [int]$Baud = 2000000,
    [int]$Sec = 10
)

$log = 'D:\Projects\Autinor\tools\out\reset-listen.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

Add-Type -Namespace FtdiR -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
'@

# ---- pulse RESET, keeping BOOT0 low so the application is what starts ----
$h = [IntPtr]::Zero
$rc = [FtdiR.N]::FT_Open(0, [ref]$h)
if ($rc -eq 0) {
    [void][FtdiR.N]::FT_SetBitMode($h, 0, 0)
    [void][FtdiR.N]::FT_SetFlowControl($h, 0, 0, 0)
    [void][FtdiR.N]::FT_SetRts($h)          # BOOT0 = 0  -> run the application, not the loader
    Start-Sleep -Milliseconds 40
    [void][FtdiR.N]::FT_ClrDtr($h)          # RESET = 0
    Start-Sleep -Milliseconds 60
    [void][FtdiR.N]::FT_SetDtr($h)          # RESET = 1
    W 'reset pulsed over D2XX (BOOT0 low)'
    Start-Sleep -Milliseconds 30
    [void][FtdiR.N]::FT_Close($h)
} else {
    W ('D2XX open failed rc=' + $rc + ' - press RESET on the board instead')
}

# ---- listen on the application rate ----
Start-Sleep -Milliseconds 60
$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort($Port, $Baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
    $sp.ReadTimeout = 200
    $sp.DtrEnable = $false
    $sp.RtsEnable = $false
    $sp.Open()
    W ('listening ' + $Port + ' @ ' + $Baud + ' 8N1 for ' + $Sec + ' s')
} catch {
    W ('cannot open ' + $Port + ': ' + $_.Exception.Message)
    exit 3
}

$buf = New-Object System.Collections.Generic.List[byte]
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt $Sec) {
    if ($sp.BytesToRead -gt 0) {
        $tmp = New-Object byte[] $sp.BytesToRead
        $n = $sp.Read($tmp, 0, $tmp.Length)
        for ($i = 0; $i -lt $n; $i++) { $buf.Add($tmp[$i]) }
    } else { Start-Sleep -Milliseconds 20 }
}
$sp.Close()

$bytes = $buf.ToArray()
W ('received ' + $bytes.Length + ' byte(s)')
if ($bytes.Length -gt 0) {
    $txt = [System.Text.Encoding]::ASCII.GetString($bytes)
    foreach ($line in ($txt -split "`r?`n")) {
        if ($line.Trim().Length -gt 0) { W ('  | ' + $line.Trim()) }
    }
    W ('hex: ' + ((@($bytes) | Select-Object -First 96 | ForEach-Object { $_.ToString('X2') }) -join ' '))
} else {
    W '  (silence - the app may already have started before the listener opened; press RESET again or resend a command)'
}
W 'done'
