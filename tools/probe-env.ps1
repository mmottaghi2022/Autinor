$out = 'D:\Projects\Autinor\tools\out\probe.txt'
$l = New-Object System.Collections.Generic.List[string]

$l.Add('csc x86: ' + (Test-Path 'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'))
$l.Add('csc x64: ' + (Test-Path 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'))
$l.Add('powershell is64: ' + [Environment]::Is64BitProcess)

# installed build = visupc32.exe, repo copy = gVisupc32.exe
$p = Get-Process visupc32, gVisupc32 -ErrorAction SilentlyContinue | Select-Object -First 1
if ($p) {
    $l.Add('pid=' + $p.Id + ' threads=' + $p.Threads.Count + ' ws=' + [int]($p.WorkingSet64/1MB) + 'MB')
    $l.Add('--- modules ---')
    foreach ($m in $p.Modules) { $l.Add(('  {0,-22} {1:x8} size={2:x}' -f $m.ModuleName, $m.BaseAddress.ToInt64(), $m.ModuleMemorySize)) }
    $l.Add('--- threads ---')
    foreach ($t in $p.Threads) {
        $st = '?'
        try { $st = $t.ThreadState } catch {}
        $l.Add(('  tid={0,-7} state={1,-12} pri={2} wait={3}' -f $t.Id, $st, $t.CurrentPriority, $t.WaitReason))
    }
    $l.Add('--- handles to COM1? ---')
} else { $l.Add('gVisupc32 not running') }

$l.Add('--- who holds COM1 (probe open) ---')
try { $sp = New-Object System.IO.Ports.SerialPort 'COM1'; $sp.Open(); $sp.Close(); $l.Add('COM1 is FREE') }
catch { $l.Add('COM1 busy: ' + $_.Exception.Message) }

Set-Content -Path $out -Value $l -Encoding UTF8
Write-Output 'OK'
