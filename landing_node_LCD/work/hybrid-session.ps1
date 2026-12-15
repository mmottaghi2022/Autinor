#
#  hybrid-session.ps1 -- open the session on the UART carrier, then do the transfer over CAN.
#
#  Measured 2026-11-29: over CAN the node answers TARGET (0x0B) with SES_UID and prints "target: tag hit,
#  uid halves wanted", but UID_LO (0x0C) and UID_HI (0x0D) never complete the pair, so a session can never
#  open from the bus. Over UART the same three frames open it immediately and BEGIN is ACKed.
#
#  s_ses is global, not per carrier (proto.c:84-93), so the session can be opened on COM5 and the transfer
#  run on COM4 - which is what this proves: BEGIN, one whole small object, END -> committed.
#
param([string] $UartCom = 'COM5', [int] $UartBaud = 921600,
      [string] $CanCom = 'COM4', [int] $CanBaud = 115200,
      [string] $Uid = '92B947543138350141323433', [int] $Sid = 1, [int] $Gen = 45000,
      [string] $Pack = 'D:/Projects/Autinor/tools/out/lcd-pack-123601.bin',
      [string] $Out = 'C:/Temp/hybrid.txt')
$ErrorActionPreference = 'Continue'
$log = New-Object System.Collections.Generic.List[string]
function W([string]$s) { $log.Add($s); $log | Set-Content -LiteralPath $Out -Encoding utf8 }

# ---- pack: pick the smallest object, so the CAN leg is a short, real transfer ----
$b = [System.IO.File]::ReadAllBytes($Pack)
$count = [int]$b[4]; $p = 5; $objs = @()
for ($i = 0; $i -lt $count; $i++) {
    $id = [int]$b[$p]; $len = [int][BitConverter]::ToUInt32($b, $p + 1)
    $data = New-Object 'byte[]' $len
    [Array]::Copy($b, ($p + 5), $data, 0, $len)
    $objs += [pscustomobject]@{ id = $id; data = $data }
    $p = $p + 5 + $len
}
$obj = $objs | Sort-Object { $_.data.Length } | Select-Object -First 1
$crcTab = New-Object 'uint32[]' 256
for ($i = 0; $i -lt 256; $i++) {
    [uint32]$cv = [uint32]$i
    for ($k = 0; $k -lt 8; $k++) { if ($cv -band 1) { $cv = [uint32]([uint32]3988292384 -bxor ($cv -shr 1)) } else { $cv = [uint32]($cv -shr 1) } }
    $crcTab[$i] = $cv
}
[uint32]$crc = [uint32]::MaxValue
foreach ($by in $obj.data) { $crc = [uint32]($crcTab[($crc -bxor $by) -band 0xFF] -bxor ($crc -shr 8)) }
$crc = [uint32]($crc -bxor [uint32]::MaxValue)
W ('object under test: kind ' + $obj.id + ', ' + $obj.data.Length + ' B, crc ' + ('{0:X8}' -f $crc))

# ---- the CAN side ----
$can = New-Object System.IO.Ports.SerialPort $CanCom, $CanBaud, 'None', 8, 'One'
$can.ReadTimeout = 60; $can.WriteTimeout = 1500
$can.DtrEnable = $false; $can.RtsEnable = $false
try { $can.Open() } catch { W ('cannot open ' + $CanCom + ': ' + $_.Exception.Message); exit 2 }
$script:crx = ''
function CIn { try { $script:crx += [string]$can.ReadExisting() } catch { } }
function CPump([int]$ms) { $t0 = Get-Date; while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) { CIn; Start-Sleep -Milliseconds 5 } }
function CWrite([string]$s) { $can.Write($s) }
function CAcks {
    $o = @()
    while ($true) {
        $m = [regex]::Match($script:crx, 't2A1[0-9A-Fa-f]([0-9A-Fa-f]{16})')
        if (-not $m.Success) { break }
        $h = $m.Groups[1].Value
        $o += [pscustomobject]@{ status = [Convert]::ToInt32($h.Substring(0, 2), 16); detail = [Convert]::ToInt32($h.Substring(2, 2), 16) }
        $script:crx = $script:crx.Substring($m.Index + $m.Length)
    }
    return $o
}
function CWait([int]$ms) {
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) { CIn; $a = CAcks; if ($a.Count) { return $a[0] }; Start-Sleep -Milliseconds 10 }
    return $null
}
foreach ($cmd in @('C', 'S6', 'O')) { CWrite ($cmd + "`r"); CPump 220 }
W 'bus opened at S6 (500 kbit/s)'

# ---- the UART side: open the session ----
$uat = New-Object System.IO.Ports.SerialPort $UartCom, $UartBaud, 'None', 8, 'One'
$uat.ReadTimeout = 60; $uat.WriteTimeout = 1500
$uat.DtrEnable = $true; $uat.RtsEnable = $false
try { $uat.Open() } catch { W ('cannot open ' + $UartCom + ': ' + $_.Exception.Message); exit 2 }
function UGrab([int]$ms) {
    $acc = New-Object System.Collections.Generic.List[byte]; $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) {
        try { $n = $uat.BytesToRead; if ($n -gt 0) { $tmp = New-Object byte[] $n; $k = $uat.Read($tmp, 0, $n); for ($i = 0; $i -lt $k; $i++) { $acc.Add($tmp[$i]) } } } catch { }
        Start-Sleep -Milliseconds 15
    }
    return ,$acc.ToArray()
}
function USend([byte[]]$f) {
    $buf = New-Object 'System.Collections.Generic.List[byte]'; $buf.Add(0xA5)
    foreach ($x in $f) { $buf.Add($x) }
    $uat.Write($buf.ToArray(), 0, $buf.Count)
}
$u = New-Object 'byte[]' 12
for ($i = 0; $i -lt 12; $i++) { $u[$i] = [Convert]::ToByte($Uid.Substring($i * 2, 2), 16) }

USend ([byte[]]@(0x0B, $u[0], $u[1], $u[2], $u[3], [byte]$Sid, [byte]($Gen -band 0xFF), [byte](($Gen -shr 8) -band 0xFF)))
[void](UGrab 700)
USend ([byte[]]@(0x0C, $u[0], $u[1], $u[2], $u[3], $u[4], $u[5], [byte]$Sid))
Start-Sleep -Milliseconds 120
USend ([byte[]]@(0x0D, $u[6], $u[7], $u[8], $u[9], $u[10], $u[11], [byte]$Sid))
$r2 = UGrab 2500
$hex = ($r2 | ForEach-Object { '{0:X2}' -f $_ }) -join ''
$txt = -join ($r2 | ForEach-Object { if ($_ -eq 13 -or $_ -eq 10 -or ($_ -ge 32 -and $_ -lt 127)) { [char]$_ } else { '.' } })
foreach ($m in [regex]::Matches($hex, 'A58B..')) { W ('   session answer: A5 ' + $m.Value.Substring(0, 2) + ' ' + $m.Value.Substring(2, 2) + ' detail ' + $m.Value.Substring(4, 2)) }
if ([regex]::IsMatch($hex, 'A58B00')) { W 'session ACCEPTED over UART (A5 8B 00)' }
else {
    W 'no ACCEPT over UART'
    W ('   console text: ' + (($txt -replace "`r", ' ') -replace "`n", ' '))
    exit 3
}

# ---- the transfer over CAN, inside the 5 s session window ----
$beg = [byte[]]@(0x02, $obj.id, ($obj.data.Length -band 255), (($obj.data.Length -shr 8) -band 255),
                 ($crc -band 255), (($crc -shr 8) -band 255), (($crc -shr 16) -band 255), (($crc -shr 24) -band 255))
$script:crx = ''
CWrite ('t2A0' + '8' + (([BitConverter]::ToString($beg)) -replace '-', '') + "`r")
$a = CWait 1500
W ('BEGIN over CAN -> ' + $(if ($a) { 'status ' + $a.status + ' detail ' + $a.detail } else { 'no answer' }))

if ($a -and $a.status -eq 0) {
    [int]$seq = 0
    for ($off = 0; $off -lt $obj.data.Length; $off += 6) {
        $f = New-Object 'byte[]' 8
        $f[0] = 0x03; $f[1] = [byte]$seq
        for ($k = 0; $k -lt 6 -and ($off + $k) -lt $obj.data.Length; $k++) { $f[2 + $k] = $obj.data[$off + $k] }
        CWrite ('t2A0' + '8' + (([BitConverter]::ToString($f)) -replace '-', '') + "`r")
        $seq = ($seq + 1) -band 255
        CPump 12
    }
    W ('sent ' + $seq + ' DATA frame(s) over CAN')
    CPump 300
    # END with the session id in f[6] (proto.c:659) - a zero id is refused over CAN
    $end = [byte[]]@(0x04, 0, 0, 0, 0, 0, [byte]$Sid, 0)
    $script:crx = ''
    CWrite ('t2A0' + '8' + (([BitConverter]::ToString($end)) -replace '-', '') + "`r")
    $e = CWait 4000
    if ($e) {
        W ('END over CAN -> status ' + $e.status + ' detail ' + $e.detail + $(if ($e.status -eq 0) { '   (COMMITTED)' } else { '' }))
    } else {
        W 'END over CAN -> no answer'
    }
}

CWrite "C`r"; CPump 150
try { $can.Close() } catch { }
try { $uat.Close() } catch { }

