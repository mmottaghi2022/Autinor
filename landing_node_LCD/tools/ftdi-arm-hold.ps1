#
#  ftdi-arm-hold.ps1 -- arm the target and KEEP the D2XX handle open.
#
#  FT_Close() glitches DTR/RTS, which can reset the chip again and lose the loader. Closing is
#  therefore avoided: this script arms the chip and then simply holds the handle, so BOOT0 stays where
#  we put it while another process does the programming over COM5 (this FT232R accepts a D2XX handle
#  and the virtual COM port at the same time - that is how the vendor programmer runs while COM5 works).
#
param([int]$HoldSec = 90)

$p = 'D:\Projects\Autinor\tools\out\ftdi-hold.txt'
Set-Content -LiteralPath $p -Value ('=== ' + (Get-Date).ToString('HH:mm:ss'))

Add-Type -Namespace FtdiH -Name N -MemberDefinition @'
[DllImport("ftd2xx.dll")] public static extern int FT_Open(int i, out IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Close(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ResetDevice(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetFlowControl(IntPtr h, ushort flow, byte xon, byte xoff);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBaudRate(IntPtr h, uint baud);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDataCharacteristics(IntPtr h, byte wl, byte sb, byte par);
[DllImport("ftd2xx.dll")] public static extern int FT_SetTimeouts(IntPtr h, uint rd, uint wr);
[DllImport("ftd2xx.dll")] public static extern int FT_SetBitMode(IntPtr h, byte mask, byte mode);
[DllImport("ftd2xx.dll")] public static extern int FT_SetDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrDtr(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_SetRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_ClrRts(IntPtr h);
[DllImport("ftd2xx.dll")] public static extern int FT_Purge(IntPtr h, uint mask);
'@

$h = [IntPtr]::Zero
$rc = [FtdiH.N]::FT_Open(0, [ref]$h)
if ($rc -ne 0) { Add-Content -LiteralPath $p -Value ('FT_Open rc=' + $rc); exit 1 }

[void][FtdiH.N]::FT_ResetDevice($h)
[void][FtdiH.N]::FT_SetBitMode($h, 0, 0)
[void][FtdiH.N]::FT_SetFlowControl($h, 0, 0, 0)
[void][FtdiH.N]::FT_SetBaudRate($h, 115200)
[void][FtdiH.N]::FT_SetDataCharacteristics($h, 8, 0, 2)
[void][FtdiH.N]::FT_SetTimeouts($h, 100, 500)
[void][FtdiH.N]::FT_Purge($h, 3)

[void][FtdiH.N]::FT_ClrRts($h)          # BOOT0 = 1
Start-Sleep -Milliseconds 50
[void][FtdiH.N]::FT_ClrDtr($h)          # RESET = 0
Start-Sleep -Milliseconds 60
[void][FtdiH.N]::FT_SetDtr($h)          # RESET = 1 -> the chip samples BOOT0 = 1, ROM loader runs
[void][FtdiH.N]::FT_Purge($h, 3)
Add-Content -LiteralPath $p -Value ('armed at ' + (Get-Date).ToString('HH:mm:ss') + ', holding the handle for ' + $HoldSec + ' s')

Start-Sleep -Seconds $HoldSec
[void][FtdiH.N]::FT_Close($h)
Add-Content -LiteralPath $p -Value ('released at ' + (Get-Date).ToString('HH:mm:ss'))
