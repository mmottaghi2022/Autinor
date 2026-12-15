#
#  session-hammer.ps1 -- open a V3.x session and show every raw byte the node answers.
#
#  State of play (measured):
#    * TARGET with a newer generation -> SES_UID (1) : the 32-bit tag matches.
#    * UID_LO/UID_HI -> nothing at all, so uidHave never reaches 3 and the state never becomes
#      SES_PENDING; PROTO_ServiceSession then never runs, and BEGIN answers NAK 10.
#    * proto.c:1002 drops UID frames SILENTLY when state != SES_NONE or f[7] != s_ses.id;
#      proto.c:1011 drops them silently when the 5 s deadline (SESSION_MS) has passed.
#  So: send the two halves more than once, back to back, and print the raw stream instead of guessing.
#
param([string] $Com = 'COM4', [int] $Baud = 115200,
      [string] $Uid = '92B947543138350141323433', [int] $Sid = 1,
      [int[]]  $Gens = @(40000, 50000, 60000, 35000, 45000, 55000), [string] $Out = 'C:/Temp/hammer.txt')
$ErrorActionPreference = 'Continue'

$log = New-Object System.Collections.Generic.List[string]
function W([string]$s) { $log.Add($s); $log | Set-Content -LiteralPath $Out -Encoding utf8 }

$sp = New-Object System.IO.Ports.SerialPort $Com, $Baud, 'None', 8, 'One'
$sp.ReadTimeout = 60; $sp.WriteTimeout = 1500
$sp.DtrEnable = $false; $sp.RtsEnable = $false
$sp.Open()

$script:rx = ''
function In { try { $script:rx += [string]$sp.ReadExisting() } catch { } }
function Pump([int]$ms) { $t0 = Get-Date; while (((Get-Date) - $t0).TotalMilliseconds -lt $ms) { In; Start-Sleep -Milliseconds 5 } }
function Raw([string]$s) { $sp.Write($s) }
function TakeAcks {
    $o = @()
    while ($true) {
        $m = [regex]::Match($script:rx, 't2A1[0-9A-Fa-f]([0-9A-Fa-f]{16})')
        if (-not $m.Success) { break }
        $h = $m.Groups[1].Value
        $o += [pscustomobject]@{ status = [Convert]::ToInt32($h.Substring(0, 2), 16); detail = [Convert]::ToInt32($h.Substring(2, 2), 16); data = $h }
        $script:rx = $script:rx.Substring($m.Index + $m.Length)
    }
    return $o
}
function Vis([string]$s) { if (-not $s) { return '(nothing)' } return (($s -replace "`a", '\a') -replace "`r", '\r' -replace "`n", '\n') }

W ('=== ' + (Get-Date).ToString('HH:mm:ss') + '  ' + $Com)
foreach ($c in @('C', 'S6', 'O')) { Raw ($c + "`r"); Pump 250 }
Raw "P`r"; Pump 300
$m = [regex]::Match($script:rx, 'P([0-9A-Fa-f]{21})')
W ('  P -> ' + $(if ($m.Success) { $m.Value } else { '?' }))

# PING until IDENT (the answer is lossy on this lead)
$ident = $false
for ($t = 1; $t -le 6 -and -not $ident; $t++) {
    $script:rx = ''
    Raw ('t2A0' + '8' + '0100000000000000' + "`r"); Pump 700
    foreach ($a in (TakeAcks)) { if ($a.status -eq 2) { $ident = $true } }
}
W ('  PING -> IDENT: ' + $ident)

$tagHex = $Uid.Substring(0, 8)
$sidHex = ('{0:X2}' -f ($Sid -band 0x7F))
$lo = 't2A08' + '0C' + $Uid.Substring(0, 12) + $sidHex + "`r"
$hi = 't2A08' + '0D' + $Uid.Substring(12, 12) + $sidHex + "`r"

foreach ($g in $Gens) {
    $g16 = $g -band 0xFFFF
    $gl = '{0:X2}' -f ($g16 -band 0xFF); $gh = '{0:X2}' -f (($g16 -shr 8) -band 0xFF)
    W ''
    W ('-- gen ' + $g + ' (' + $gh + $gl + ')')
    $script:rx = ''
    Raw ('t2A08' + '0B' + $tagHex + $sidHex + $gl + $gh + "`r")
    Pump 900
    $acks = TakeAcks
    if (-not $acks.Count) { W '   TARGET -> no answer'; continue }
    $a = $acks[0]
    W ('   TARGET -> status ' + $a.status + ' detail ' + $a.detail + '  [' + $a.data + ']')
    if ($a.status -ne 0x8B -or $a.detail -ne 1) { continue }

    # The pair must not be lost: the node's CAN RX queue keeps the NEWEST frame when it is busy (see the
    # note in tools/lcd-upload.js), so two halves arriving close together leave only one. Space them out and
    # repeat - a stale duplicate is harmless once uidHave is 3 (state != SES_NONE drops it silently).
    $script:rx = ''
    for ($r = 1; $r -le 6; $r++) { Raw $lo; Pump 350; Raw $hi; Pump 350 }
    Pump 5000
    $acks = TakeAcks
    W ('   halves x2 -> ' + $(if ($acks.Count) { ($acks | ForEach-Object { 'status ' + $_.status + ' detail ' + $_.detail + ' [' + $_.data + ']' }) -join ' | ' } else { 'nothing' }))
    if ($script:rx.Length) { W ('   raw        -> ' + (Vis $script:rx)) }
    if ($acks.Count -and $acks[0].status -eq 0x8B -and $acks[0].detail -eq 0) {
        W ('   SESSION OPEN with gen ' + $g)
        break
    }
}

Raw "C`r"; Pump 150
try { $sp.Close() } catch { }
