#
#  run-tests.ps1 -- Phase 2 automated tests. All against the mock; no CAN hardware, no dongle.
#
#      powershell -NoProfile -ExecutionPolicy Bypass -File work\phase2\tests\run-tests.ps1
#
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
. (Join-Path $root 'can-lease.ps1')
. (Join-Path $root 'can-com.ps1')
. (Join-Path $root 'pack-select.ps1')
. (Join-Path $here 'mock-can.ps1')

$script:Pass = 0
$script:Fail = 0
$script:Failed = New-Object 'System.Collections.Generic.List[string]'

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Pass++
        Write-Host ('PASS  ' + $Name)
    } catch {
        $script:Fail++
        $script:Failed.Add($Name + ' :: ' + $_.Exception.Message)
        Write-Host ('FAIL  ' + $Name + '  -> ' + $_.Exception.Message)
    }
}
function Assert-True {
    param([bool]$Cond, [string]$Msg = 'assertion failed')
    if (-not $Cond) { throw $Msg }
}
function Assert-Equal {
    param($Expected, $Actual, [string]$Msg = '')
    if ("$Expected" -ne "$Actual") { throw ("expected '$Expected', got '$Actual' $Msg") }
}
function New-TempDir {
    $d = Join-Path ([System.IO.Path]::GetTempPath()) ('canp2_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $d -Force
    return $d
}
function New-Bytes {
    param([int]$N, [int]$Seed = 0)
    $b = New-Object 'byte[]' $N
    for ($i = 0; $i -lt $N; $i++) { $b[$i] = [byte](($i * 7 + $Seed) -band 0xFF) }
    return $b
}
function New-TestCom {
    param($Mock, [string]$Dir, [string]$Instance = '')
    if (-not $Instance) { $Instance = [guid]::NewGuid().ToString('N') }
    return (New-CanCom -Transport $Mock -LeaseDir $Dir -Instance $Instance)
}
function Get-OpCount { param($Mock, [int]$Op) return @($Mock.Sent | Where-Object { $_.op -eq $Op }).Count }
function Get-IdCount { param($Mock, [int]$Id) return @($Mock.Sent | Where-Object { $_.id -eq $Id }).Count }

$UID = '92B947543138350141323433'

# ---------------------------------------------------------------------------------------------------
Test-Case '1 single-node full graphic update' {
    $dir = New-TempDir; $mock = New-MockCan -Uid $UID -StoredGen 100
    $cc  = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease acquired'
    Assert-Equal 'MaintReady' $cc.State
    Assert-True (Open-CanSession $cc $UID 1 @(101) -TargetWaitMs 300 -AcceptWaitMs 900) 'session'
    Assert-Equal 'Session' $cc.State
    $r1 = Send-CanObject $cc 1 (New-Bytes 40 1) -BeginWaitMs 500 -EndWaitMs 900
    Assert-True $r1.ok ('obj font: ' + $r1.error)
    $r2 = Send-CanObject $cc 6 (New-Bytes 100 2) -BeginWaitMs 500 -EndWaitMs 900
    Assert-True $r2.ok ('obj picture: ' + $r2.error)
    Assert-True (Invoke-CanApply $cc 1 -WaitMs 900) 'apply'
    Assert-Equal 'Completed' $cc.State
    Assert-Equal 2 $mock.Committed.Count
    Assert-Equal 1 $mock.Applied
    Assert-True (End-CanMaintenance $cc) 'release'
    Assert-Equal 'Normal' $cc.State
    Assert-True ($null -eq (Get-CANLeaseOwner $dir 90)) 'lease file gone'
}

Test-Case '2 single-node picture-only (kind 6)' {
    $dir = New-TempDir
    $pack = Join-Path $dir 'p.bin'
    New-TestPackFile $pack @(
        @{ kind = 1; data = (New-Bytes 30 1) },
        @{ kind = 6; data = (New-Bytes 60 2) },
        @{ kind = 6; data = (New-Bytes 61 3) }
    )
    $all = Read-PackObjects $pack
    Assert-Equal 3 $all.Count
    $sel = @(Select-PackObjects $all -Kinds @(6))
    Assert-Equal 2 $sel.Count 'two pictures selected'
    $mock = New-MockCan -Uid $UID -StoredGen 10
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (Open-CanSession $cc $UID 1 @(11) -TargetWaitMs 300 -AcceptWaitMs 900) 'session'
    foreach ($o in $sel) {
        $r = Send-CanObject $cc $o.kind $o.data -BeginWaitMs 500 -EndWaitMs 900
        Assert-True $r.ok $r.error
    }
    Assert-True (Invoke-CanApply $cc 1 -WaitMs 900) 'apply'
    Assert-Equal 2 (Get-OpCount $mock 0x02) 'two BEGINs only'
    Assert-Equal 2 $mock.Committed.Count
    Assert-Equal 6 $mock.Committed[0].kind
}

Test-Case '3 single-node font-only (kind 1)' {
    $dir = New-TempDir
    $pack = Join-Path $dir 'p.bin'
    New-TestPackFile $pack @(
        @{ kind = 1; data = (New-Bytes 44 5) },
        @{ kind = 5; data = (New-Bytes 12 6) },
        @{ kind = 6; data = (New-Bytes 80 7) }
    )
    $sel = @(Select-PackObjects (Read-PackObjects $pack) -Kinds @(1))
    Assert-Equal 1 $sel.Count
    $mock = New-MockCan -Uid $UID -StoredGen 1
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (Open-CanSession $cc $UID 1 @(2) -TargetWaitMs 300 -AcceptWaitMs 900) 'session'
    $r = Send-CanObject $cc $sel[0].kind $sel[0].data -BeginWaitMs 500 -EndWaitMs 900
    Assert-True $r.ok $r.error
    Assert-True (Invoke-CanApply $cc 1 -WaitMs 900) 'apply'
    Assert-Equal 1 (Get-OpCount $mock 0x02)
    Assert-Equal 1 $mock.Committed.Count
    Assert-Equal 1 $mock.Committed[0].kind
}

Test-Case '4 single-node multiple objects, one session' {
    $dir = New-TempDir; $mock = New-MockCan -Uid $UID -StoredGen 0
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (Open-CanSession $cc $UID 1 @(1) -TargetWaitMs 300 -AcceptWaitMs 900) 'session'
    foreach ($k in 1, 2, 5, 6) {
        $r = Send-CanObject $cc $k (New-Bytes 24 $k) -BeginWaitMs 500 -EndWaitMs 900
        Assert-True $r.ok $r.error
    }
    Assert-True (Invoke-CanApply $cc 1 -WaitMs 900) 'apply'
    Assert-Equal 4 $mock.Committed.Count
    Assert-Equal 1 (Get-OpCount $mock 0x0B) 'exactly one TARGET for the session'
}

Test-Case '5 batch of three nodes is sequential' {
    $dir = New-TempDir
    $uids = @('92B947543138350141323433', 'AABBCCDDEEFF001122334455', '0102030405060708090A0B0C')
    $mock = New-MockCan -Uid $uids[0] -StoredGen 0
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    $order = New-Object 'System.Collections.Generic.List[string]'
    $gen = 1
    foreach ($u in $uids) {
        $mock.Uid = $u
        Assert-True (Open-CanSession $cc $u 1 @($gen) -TargetWaitMs 300 -AcceptWaitMs 900) ('session ' + $u)
        $r = Send-CanObject $cc 6 (New-Bytes 30 $gen) -BeginWaitMs 500 -EndWaitMs 900
        Assert-True $r.ok $r.error
        # each node reaches a terminal state (commit + APPLY) before the next node is selected
        Assert-True (Invoke-CanApply $cc 1 -WaitMs 900) 'apply per node'
        $order.Add($u)
        $gen++
    }
    Assert-Equal 3 $order.Count
    Assert-Equal $uids[0] $order[0]
    Assert-Equal $uids[2] $order[2]
    Assert-Equal 3 $mock.Committed.Count
    # sequential proof: TARGET,BEGIN,END repeated, never two TARGETs in a row
    $ops = @($mock.Sent | Where-Object { $_.op -in @(0x0B, 0x02, 0x04) } | ForEach-Object { $_.op })
    Assert-Equal '11,2,4,11,2,4,11,2,4' ($ops -join ',')
}

Test-Case '6 middle node fails, records stay independent' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    $results = New-Object 'System.Collections.Generic.List[object]'
    $gen = 1
    foreach ($n in 1, 2, 3) {
        $mock.UidReject = ($n -eq 2)                     # node 2 refuses the 96 bits
        $ok = Open-CanSession $cc $UID 1 @($gen) -TargetWaitMs 300 -AcceptWaitMs 600
        if ($ok) {
            $r = Send-CanObject $cc 1 (New-Bytes 20 $n) -BeginWaitMs 500 -EndWaitMs 900
            $ok = $r.ok
            if ($ok) { $ok = Invoke-CanApply $cc 1 -WaitMs 900 }
        }
        $results.Add([pscustomobject]@{ node = $n; ok = $ok })
        $gen++
    }
    $mock.UidReject = $false
    Assert-True $results[0].ok 'node 1 succeeded'
    Assert-True (-not $results[1].ok) 'node 2 failed'
    Assert-True $results[2].ok 'node 3 succeeded'
    Assert-Equal 1 (@($results | Where-Object { -not $_.ok }).Count) 'exactly one failure'
}

Test-Case '7 retry re-runs the failed node only' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    $mock.GenPersistFail = $true
    Assert-True (-not (Open-CanSession $cc $UID 1 @(1) -TargetWaitMs 300 -AcceptWaitMs 600)) 'first attempt fails (SES_GEN_FAIL)'
    $before = $mock.Sent.Count
    $mock.GenPersistFail = $false
    Assert-True (Open-CanSession $cc $UID 1 @(2) -TargetWaitMs 300 -AcceptWaitMs 900) 'retry succeeds'
    $r = Send-CanObject $cc 6 (New-Bytes 26 9) -BeginWaitMs 500 -EndWaitMs 900
    Assert-True $r.ok $r.error
    Assert-True ($mock.Sent.Count -gt $before) 'the retry emitted frames'
    Assert-Equal 1 $mock.Committed.Count
}

Test-Case '8 duplicate responses are preserved, applied once' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0 -DupAnswers
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (Open-CanSession $cc $UID 1 @(1) -TargetWaitMs 900 -AcceptWaitMs 900) 'session despite duplicates'
    $r = Send-CanObject $cc 6 (New-Bytes 30 3) -BeginWaitMs 700 -EndWaitMs 900
    Assert-True $r.ok $r.error
    Assert-Equal 1 $mock.Committed.Count 'committed exactly once'
    $eight = @($cc.Rx | Where-Object { $_.id -eq 0x2A1 -and $_.data[0] -eq 0x8B }).Count
    Assert-True ($eight -ge 3) ('duplicated session answers kept in the log, saw ' + $eight)
}

Test-Case '9 late responses are logged, never applied' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0 -LateMs 1200
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (-not (Open-CanSession $cc $UID 1 @(1) -TargetWaitMs 500 -AcceptWaitMs 500)) 'session fails on time'
    Assert-Equal 'Failed' $cc.State
    Start-Sleep -Milliseconds 1400                        # the answer finally turns up
    $null = Set-CanMark $cc                               # a new transaction moves the watermark
    $null = Wait-CanMatch $cc { param($f) $false } 150
    Assert-True ($cc.Unsolicited.Count -ge 1) 'late answer parked, not applied'
    Assert-True (@($cc.Unsolicited | Where-Object { $_.reason -eq 'older-than-request' }).Count -ge 1) 'reason recorded'
}

Test-Case '10 stale generation rejected then bumped' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 10
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (Open-CanSession $cc $UID 1 @(5, 11) -TargetWaitMs 400 -AcceptWaitMs 900) 'second candidate accepted'
    Assert-Equal 11 $cc.Generation
    Assert-Equal 2 (Get-OpCount $mock 0x0B) 'two TARGETs: one stale, one accepted'
}

Test-Case '11 session timeout never proceeds to BEGIN/DATA/APPLY' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0 -DropOps @(0x0B)
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (-not (Open-CanSession $cc $UID 1 @(1) -TargetWaitMs 300 -AcceptWaitMs 300)) 'no session'
    Assert-Equal 'Failed' $cc.State
    Assert-Equal 0 (@($mock.Sent | Where-Object { $_.op -in @(2, 3, 4, 5) }).Count) 'no BEGIN/DATA/END/APPLY'
    $r = Send-CanObject $cc 1 (New-Bytes 12 1) -BeginWaitMs 200 -EndWaitMs 200
    Assert-True (-not $r.ok) 'upload refused without a session'
}

Test-Case '12 exclusive ownership and stale-lease recovery' {
    $dir = New-TempDir
    $a = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-a'
    Assert-True $a.ok 'first owner gets the lease'
    $mock = New-MockCan
    $cc = New-TestCom $mock $dir 'owner-b'
    Assert-True (-not (Begin-CanMaintenance $cc)) 'second owner is refused'
    Assert-True ($cc.LastError -like '*owned by*') ('error names the owner: ' + $cc.LastError)
    Assert-Equal 0 $mock.Sent.Count 'nothing was transmitted'
    # a stale lease (dead pid) must be recovered instead of blocking the bench
    [System.IO.File]::WriteAllText((Get-CANLeasePath $dir),
        '{"pid":999999,"since":"2000-01-01T00:00:00.0000000Z","mode":"maint","instance":"dead","host":"x"}')
    $b = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-c'
    Assert-True $b.ok 'stale lease recovered'
    Assert-True (Release-CANLease -Dir $dir -Instance 'owner-c') 'released cleanly'
    # a non-owner must never release somebody else's lease
    $null = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-a'
    Assert-True (-not (Release-CANLease -Dir $dir -Instance 'owner-b')) 'non-owner release refused'
}

Test-Case '13 maintenance suppresses 0x7E0, normal mode suppresses 0x2A0' {
    $dir = New-TempDir
    $mock = New-MockCan
    $cc = New-TestCom $mock $dir
    $ping = [byte[]]@(1, 0, 0, 0, 0, 0, 0, 0)
    $doc  = [byte[]]@(0, 0, 1, 0, 0, 0, 0, 0)
    Assert-True (-not (Send-CanFrame $cc 0x2A0 $ping)) 'upload blocked outside maintenance'
    Assert-True (Send-CanFrame $cc 0x7E0 $doc) 'doctor allowed outside maintenance'
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    $mock.Sent.Clear()
    Assert-True (-not (Send-CanFrame $cc 0x7E0 $doc)) 'doctor blocked during maintenance'
    Assert-True (Send-CanFrame $cc 0x2A0 $ping) 'upload allowed during maintenance'
    Assert-Equal 1 $mock.Sent.Count 'only one frame reached the transport'
    Assert-Equal 0 (Get-IdCount $mock 0x7E0) 'no 0x7E0 on the wire'
    Assert-True ($cc.Blocked.Count -ge 2) 'both refusals recorded'
}

Test-Case '14 doctor restored after maintenance ends' {
    $dir = New-TempDir
    $mock = New-MockCan
    $cc = New-TestCom $mock $dir
    $doc = [byte[]]@(0, 0, 1, 0, 0, 0, 0, 0)
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (-not (Send-CanFrame $cc 0x7E0 $doc)) 'doctor off during maintenance'
    Assert-True (End-CanMaintenance $cc) 'release'
    Assert-Equal 'Normal' $cc.State
    Assert-True (Send-CanFrame $cc 0x7E0 $doc) 'doctor back after release'
    Assert-True (-not (Send-CanFrame $cc 0x2A0 ([byte[]]@(1, 0, 0, 0, 0, 0, 0, 0)))) 'uploads blocked again'
    Assert-True ($null -eq (Get-CANLeaseOwner $dir 90)) 'no lease left behind'
}

Test-Case '15 no firmware or out-of-protocol frames' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0
    $cc = New-TestCom $mock $dir
    Assert-True (Begin-CanMaintenance $cc) 'lease'
    Assert-True (Open-CanSession $cc $UID 1 @(1) -TargetWaitMs 400 -AcceptWaitMs 900) 'session'
    foreach ($k in 1, 6) {
        $r = Send-CanObject $cc $k (New-Bytes 30 $k) -BeginWaitMs 500 -EndWaitMs 900
        Assert-True $r.ok $r.error
    }
    Assert-True (Invoke-CanApply $cc 1 -WaitMs 900) 'apply'
    $allowed = @(1, 2, 3, 4, 5, 7, 8, 11, 12, 13)      # PING, BEGIN, DATA, END, APPLY, ABORT, BEGIN2, TARGET, UID_LO, UID_HI
    $bad = @($mock.Sent | Where-Object { $allowed -notcontains $_.op })
    Assert-Equal 0 $bad.Count ('unexpected opcodes: ' + (($bad | ForEach-Object { $_.op }) -join ','))
    Assert-Equal 0 (Get-IdCount $mock 0x7E0) 'no doctor frames anywhere'
    Assert-True (End-CanMaintenance $cc) 'release'
}

# ---- lease safety / fencing (acceptance review) ---------------------------------------------------
Test-Case '16 live owner with expired heartbeat cannot be taken over' {
    $dir = New-TempDir
    $a = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-a'
    Assert-True $a.ok 'owner-a acquired'
    # simulate a stalled owner: heartbeat ancient, process still alive
    $rec = Read-CANLease (Get-CANLeasePath $dir)
    $rec.since = '2000-01-01T00:00:00.0000000Z'
    [System.IO.File]::WriteAllText((Get-CANLeasePath $dir), ($rec | ConvertTo-Json -Compress))
    Assert-True (Test-CANLeaseSuspect $rec 90) 'reported as suspect (informational only)'
    $b = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-b'
    Assert-True (-not $b.ok) 'takeover refused while the owner is alive'
    Assert-Equal 'held' $b.error
    Assert-Equal 'owner-a' $b.owner.instance
    Assert-True (Test-CANLeaseOwned $dir 'owner-a' ([string]$a.lease.token)) 'owner-a still owns the lease'
}

Test-Case '17 paused owner resumes and keeps ownership' {
    $dir = New-TempDir
    $mock = New-MockCan -Uid $UID -StoredGen 0
    $cc = New-TestCom $mock $dir 'owner-a'
    Assert-True (Begin-CanMaintenance $cc) 'acquired'
    $rec = Read-CANLease (Get-CANLeasePath $dir)
    $rec.since = '2000-01-01T00:00:00.0000000Z'            # frozen heartbeat
    [System.IO.File]::WriteAllText((Get-CANLeasePath $dir), ($rec | ConvertTo-Json -Compress))
    $b = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-b'
    Assert-True (-not $b.ok) 'no takeover while the owner lives'
    Assert-True (Update-CanOwnership $cc) 'refresh works after resume'
    Assert-True (Send-CanFrame $cc 0x2A0 ([byte[]]@(1, 0, 0, 0, 0, 0, 0, 0))) 'still allowed to transmit'
    Assert-True (-not $cc.Fenced) 'not fenced'
}

Test-Case '18 two simultaneous stale recoveries: exactly one wins' {
    $dir = New-TempDir
    # a lease left behind by a dead process
    [System.IO.File]::WriteAllText((Get-CANLeasePath $dir),
        '{"pid":999999,"pidStart":"2000-01-01T00:00:00.0000000Z","since":"2000-01-01T00:00:00.0000000Z","mode":"maint","instance":"dead","token":"1","host":"x","forced":""}')
    $helper = Join-Path $here 'lease-race.ps1'
    $argA = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $helper, '-Root', $root, '-Dir', $dir, '-Instance', 'r1')
    $argB = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $helper, '-Root', $root, '-Dir', $dir, '-Instance', 'r2')
    $p1 = Start-Process -FilePath 'powershell.exe' -ArgumentList $argA -PassThru -WindowStyle Hidden
    $p2 = Start-Process -FilePath 'powershell.exe' -ArgumentList $argB -PassThru -WindowStyle Hidden
    $null = $p1.WaitForExit(20000)
    $null = $p2.WaitForExit(20000)
    $f1 = Join-Path $dir 'race-r1.json'
    $f2 = Join-Path $dir 'race-r2.json'
    Assert-True ((Test-Path $f1) -and (Test-Path $f2)) 'both racers reported'
    $r1 = [System.IO.File]::ReadAllText($f1) | ConvertFrom-Json
    $r2 = [System.IO.File]::ReadAllText($f2) | ConvertFrom-Json
    $wins = 0
    if ($r1.ok) { $wins++ }
    if ($r2.ok) { $wins++ }
    Assert-Equal 1 $wins 'exactly one racer acquired the lease'
    $loser = $(if ($r1.ok) { $r2 } else { $r1 })
    Assert-Equal 'held' $loser.error 'the loser is refused because the winner is still alive'
    Assert-True ($r1.token -ne $r2.token) 'each racer reports its own token'
    $owner = Read-CANLease (Get-CANLeasePath $dir)
    $winner = $(if ($r1.ok) { 'r1' } else { 'r2' })
    Assert-Equal $winner $owner.instance 'the file holds the winner'
    $winnerToken = $(if ($r1.ok) { [string]$r1.token } else { [string]$r2.token })
    Assert-Equal $winnerToken ([string]$owner.token) 'with the winner token'
    $loserToken = $(if ($r1.ok) { [string]$r2.token } else { [string]$r1.token })
    Assert-True ($loserToken -ne $winnerToken) 'the loser holds no token at all'
}

Test-Case '19 old owner cannot transmit after a takeover' {
    $dir = New-TempDir
    $mockA = New-MockCan -Uid $UID -StoredGen 0
    $ccA = New-TestCom $mockA $dir 'owner-a'
    Assert-True (Begin-CanMaintenance $ccA) 'A acquired'
    Assert-True (Open-CanSession $ccA $UID 1 @(1) -TargetWaitMs 300 -AcceptWaitMs 900) 'A has a session'
    $tokA = [string]$ccA.Token
    # a live lease can only be replaced by an explicit, recorded operator takeover (a provably wedged owner)
    $r = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-b' -ForceTakeover -ForceReason 'review test'
    Assert-True $r.ok 'takeover succeeded'
    Assert-True ([long]$r.lease.token -gt [long]$tokA) 'fencing token advanced'
    $before = $mockA.Sent.Count
    Assert-True (-not (Send-CanFrame $ccA 0x2A0 ([byte[]]@(1, 0, 0, 0, 0, 0, 0, 0)))) 'old owner refused'
    Assert-Equal $before $mockA.Sent.Count 'not one frame reached the transport'
    Assert-True $ccA.Fenced 'A is fenced'
    Assert-True ($ccA.FenceReason -like '*taken over*') ('reason: ' + $ccA.FenceReason)
    Assert-Equal 'Failed' $ccA.State
}

Test-Case '20 old owner cannot refresh or release after a takeover' {
    $dir = New-TempDir
    $ccA = New-TestCom (New-MockCan -Uid $UID -StoredGen 0) $dir 'owner-a'
    Assert-True (Begin-CanMaintenance $ccA) 'A acquired'
    $tokA = [string]$ccA.Token
    $r = Acquire-CANLease -Dir $dir -Mode maint -Instance 'owner-b' -ForceTakeover -ForceReason 'review test'
    Assert-True $r.ok 'B took over'
    # lease layer, called directly with A's own token: both must be refused
    Assert-True (-not (Update-CANLease -Dir $dir -Instance 'owner-a' -Token $tokA)) 'refresh refused'
    Assert-True (-not (Release-CANLease -Dir $dir -Instance 'owner-a' -Token $tokA)) 'release refused'
    # and through the manager
    Assert-True (-not (Update-CanOwnership $ccA)) 'manager refresh refused'
    Assert-True (-not (End-CanMaintenance $ccA)) 'manager release refused'
    Assert-True (Test-CANLeaseOwned $dir 'owner-b' ([string]$r.lease.token)) 'B still owns it'
    $cur = Read-CANLease (Get-CANLeasePath $dir)
    Assert-Equal 'owner-b' $cur.instance 'the file was not deleted by the old owner'
}

Test-Case '21 server interruption during an active transaction' {
    $dir = New-TempDir
    $mockA = New-MockCan -Uid $UID -StoredGen 0
    $ccA = New-TestCom $mockA $dir 'owner-a'
    Assert-True (Begin-CanMaintenance $ccA) 'A acquired'
    Assert-True (Open-CanSession $ccA $UID 1 @(1) -TargetWaitMs 300 -AcceptWaitMs 900) 'A is mid-transaction'
    $tokA = [string]$ccA.Token
    # the server dies mid-transfer: what remains is a lease whose pid no longer exists
    $dead = [pscustomobject]@{ pid = 999999; pidStart = '2000-01-01T00:00:00.0000000Z'
                               since = (Get-Date).ToUniversalTime().ToString('o'); mode = 'maint'
                               instance = 'crashed'; token = [string]([long]$tokA + 1); host = 'x'; forced = '' }
    [System.IO.File]::WriteAllText((Get-CANLeasePath $dir), ($dead | ConvertTo-Json -Compress))
    # the restarted server takes over
    $mockB = New-MockCan -Uid $UID -StoredGen 0
    $ccB = New-TestCom $mockB $dir 'owner-b'
    Assert-True (Begin-CanMaintenance $ccB) 'B acquires after the crash'
    # the old manager wakes up: its very first attempt fences it
    $null = Send-CanFrame $ccA 0x2A0 ([byte[]]@(1, 0, 0, 0, 0, 0, 0, 0))
    Assert-True $ccA.Fenced 'A fenced on its first attempt'
    $before = $mockA.Sent.Count
    $r = Send-CanObject $ccA 6 (New-Bytes 30 1) -BeginWaitMs 200 -EndWaitMs 200
    Assert-True (-not $r.ok) 'A cannot upload'
    Assert-Equal $before $mockA.Sent.Count 'A emitted nothing after the takeover'
    # B completes a full transaction
    Assert-True (Open-CanSession $ccB $UID 1 @(2) -TargetWaitMs 300 -AcceptWaitMs 900) 'B session'
    $r2 = Send-CanObject $ccB 6 (New-Bytes 30 2) -BeginWaitMs 500 -EndWaitMs 900
    Assert-True $r2.ok $r2.error
    Assert-True (Invoke-CanApply $ccB 1 -WaitMs 900) 'B applies'
    Assert-Equal 1 $mockB.Committed.Count
    Assert-Equal 'Completed' $ccB.State
}

Write-Host ''
Write-Host ('RESULT: ' + $script:Pass + ' passed, ' + $script:Fail + ' failed')
if ($script:Fail -gt 0) {
    foreach ($f in $script:Failed) { Write-Host ('  ' + $f) }
    exit 1
}
exit 0