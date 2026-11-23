#
#  ftdi-lines-scan.ps1 -- find out which BOOT0/RESET state makes the APPLICATION run.
#
#      powershell -File tools\ftdi-lines-scan.ps1 [-Port COM5]
#
#  Why: the application is the only thing that proves which line state is "released". For each of the
#  four combinations this resets the chip over D2XX, lets go of the adapter, then listens on the COM
#  port at 2 Mbaud 8N1 for the "V2.0 alive" beacon. The combination that produces traffic is the one
#  that boots normally - no assumptions about polarity at all.
#
#  Also tells us where a dim DS2 comes from: PA15 is left as JTDI (pull-up) by the ROM loader and by
#  any code that has not run UIO_Init(), so a dim blue LED = "our application is not running".
#
param([string]$Port = 'COM5', [int]$ListenMs = 1800)

$log = 'D:\Projects\Autinor\tools\out\ftdi-lines-scan.txt'
Set-Content -LiteralPath $log -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))
function W([string]$s) { Add-Content -LiteralPath $log $s; Write-Host $s }

Add-Type -Namespace FtdiS -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wl, byte sb, byte par);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
'@

# rtsLow = BOOT0 high (loader), dtrReleaseSet = the DTR call that RELEASES reset
foreach ($c in @(@($true, $false), @($true, $true), @($false, $false), @($false, $true))) {
    $boot0High = $c[0]; $releaseSet = $c[1]
    $label = 'RTS=' + $(if ($boot0High) { 'ClrRts(BOOT0 high)' } else { 'SetRts(BOOT0 low)' }) +
             ', RESET released by ' + $(if ($releaseSet) { 'SetDtr' } else { 'ClrDtr' })

    $h = [IntPtr]::Zero
    if ([FtdiS.N]::FT_Open(0, [ref]$h) -ne 0) { W 'RESULT: FT_Open failed (adapter busy?)'; exit 1 }
    [void][FtdiS.N]::FT_ResetDevice($h)
    [void][FtdiS.N]::FT_SetBitMode($h, 0, 0)
    [void][FtdiS.N]::FT_SetFlowControl($h, 0, 0, 0)
    [void][FtdiS.N]::FT_SetBaudRate($h, 115200)
    [void][FtdiS.N]::FT_SetDataCharacteristics($h, 8, 0, 2)

    if ($boot0High) { [void][FtdiS.N]::FT_ClrRts($h) } else { [void][FtdiS.N]::FT_SetRts($h) }
    Start-Sleep -Milliseconds 40
    if ($releaseSet) { [void][FtdiS.N]::FT_ClrDtr($h); Start-Sleep -Milliseconds 45; [void][FtdiS.N]::FT_SetDtr($h) }
    else             { [void][FtdiS.N]::FT_SetDtr($h); Start-Sleep -Milliseconds 45; [void][FtdiS.N]::FT_ClrDtr($h) }
    Start-Sleep -Milliseconds 120
    [void][FtdiS.N]::FT_Close($h)

    # listen for the application now
    $sp = $null
    $bytes = New-Object 'System.Collections.Generic.List[byte]'
    try {
        $sp = New-Object System.IO.Ports.SerialPort $Port, 2000000, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
        $sp.ReadTimeout = 80
        $sp.Open()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt $ListenMs) {
            if ($sp.BytesToRead -gt 0) {
                $tmp = New-Object byte[] 256
                $n = $sp.Read($tmp, 0, 256)
                for ($i = 0; $i -lt $n; $i++) { $bytes.Add($tmp[$i]) }
            }
            Start-Sleep -Milliseconds 20
        }
    } catch { }
    finally { if ($sp) { try { $sp.Close(); $sp.Dispose() } catch { } } }

    if ($bytes.Count -gt 0) {
        $txt = -join ($bytes | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } elseif ($_ -eq 10) { '\n' } elseif ($_ -eq 13) { '\r' } else { '.' } })
        if ($txt.Length -gt 60) { $txt = $txt.Substring(0, 60) }
        W ('  ' + $label + '  -> ' + $bytes.Count + ' B : ' + $txt) 
    } else {
        W ('  ' + $label + '  -> silent')
    }
    Start-Sleep -Milliseconds 300
}
W 'RESULT: the combination that printed V2.0 alive is the one that runs the application'
