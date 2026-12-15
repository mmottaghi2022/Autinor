#
#  can-com.ps1 -- the one CAN communication manager (Phase 2, host side only).
#
#  HOST-SIDE ONLY. No physical transmission happens here: the transport is injected, and the tests use a
#  mock. Nothing in this file flashes, writes NAND, or changes firmware.
#
#  Verified against firmware_2/app/{proto.h,proto.c} before writing:
#    TARGET  0x0B tag[4] sid|op<<7 gen[2]  -> 0x2A1 data[0]=0x8B, detail = SES_*
#    UID_LO  0x0C uid[0..5] sid            -> (silent; a half alone never answers)
#    UID_HI  0x0D uid[6..11] sid           -> 0x2A1 8B 00 (sent only after the generation is persisted)
#    BEGIN   0x02 kind len16 crc32         -> 00 00 | NAK 10 no session | NAK 7 not the owner
#    DATA    0x03 seq + 6 bytes            -> every 16th frame ack(0, nextSeq); NAK 9 gap; NAK 3 store
#    END     0x04 0 0 0 0 0 sid 0          -> 00 00 committed; over CAN a zero sid is NAK 11
#    APPLY   0x05 01 mode 0 0 0 0 0        -> 00 00
#    NAK codes: 3 seq/store, 5/6 storage, 7 transfer not open, 9 gap (resumable), 10 no session,
#               11 bad session, 12 stale generation, 13 uid mismatch
#
#  THE RULE THIS FILE EXISTS FOR: a response is never accepted because it is "the next frame". Every wait
#  scans forward from a watermark taken when the request was sent, and matches on real protocol fields only.
#  Frames that arrive and match nothing are kept in $cc.Unsolicited, never discarded.
#

$script:CAN_ID_UP   = 0x2A0
$script:CAN_ID_DOWN = 0x2A1
$script:CAN_ID_DISC = 0x7E0

$script:STS_SESSION   = 0x8B
$script:SES_ACCEPT    = 0
$script:SES_UID       = 1
$script:SES_UID_BAD   = 2
$script:SES_STALE_GEN = 3
$script:SES_NET       = 4
$script:SES_BAD_ID    = 5
$script:SES_GEN_FAIL  = 6

$script:NAK_NO_SESSION   = 10
$script:NAK_BAD_SESSION  = 11
$script:NAK_STALE_GEN    = 12
$script:NAK_UID_MISMATCH = 13

# ---- states ---------------------------------------------------------------------------------------
$script:CAN_STATES = @('Normal','Acquiring','MaintReady','Identifying','Session','Uploading',
                       'Verifying','Applying','Completed','Failed','Aborting','Releasing')

# Allowed transitions. Anything not listed is a programming error and is refused, not silently allowed.
$script:CAN_TRANSITIONS = @{
    'Normal'      = @('Acquiring')
    'Acquiring'   = @('MaintReady','Failed','Normal')
    'MaintReady'  = @('Identifying','Releasing','Failed')
    'Identifying' = @('Session','Failed','Aborting','Releasing')
    'Session'     = @('Uploading','Failed','Aborting','Releasing')
    'Uploading'   = @('Verifying','Failed','Aborting')
    'Verifying'   = @('Applying','Completed','Failed','Aborting')
    'Applying'    = @('Completed','Failed','Aborting')
    'Completed'   = @('Identifying','Releasing')
    'Failed'      = @('Identifying','Releasing')
    'Aborting'    = @('Releasing','Failed')
    'Releasing'   = @('Normal')
    'Retry'       = @('Identifying')
}

function Format-Slcan {
    param([int]$Id, [byte[]]$Data)
    $hex = ($Data | ForEach-Object { '{0:X2}' -f $_ }) -join ''
    return ('t{0:X3}{1}{2}' -f $Id, $Data.Length, $hex)
}

function New-CanCom {
    param(
        [Parameter(Mandatory)]$Transport,          # object with SendFrame(int,byte[]) and ReceiveFrames()
        [Parameter(Mandatory)][string]$LeaseDir,
        [Parameter(Mandatory)][string]$Instance,
        [int]$TtlSec = 90
    )
    $cc = [pscustomobject]@{
        Transport   = $Transport
        LeaseDir    = $LeaseDir
        Instance    = $Instance
        TtlSec      = $TtlSec
        Lease       = $null
        Token       = ''
        Fenced      = $false
        FenceReason = ''
        State       = 'Normal'
        PrevState   = ''
        History     = New-Object 'System.Collections.Generic.List[string]'
        Rx          = New-Object 'System.Collections.Generic.List[object]'
        RxCursor    = 0
        Mark        = 0
        Unsolicited = New-Object 'System.Collections.Generic.List[object]'
        Sent        = New-Object 'System.Collections.Generic.List[object]'
        Blocked     = New-Object 'System.Collections.Generic.List[object]'
        Sid         = 0
        Generation  = 0
        Uid         = ''
        LastError   = ''
        StartMs     = [Environment]::TickCount
    }
    return $cc
}

function Get-CanNow([string]$cc) { return ([Environment]::TickCount - $cc.StartMs) }

# ---- the transmit policy: this is the only door to the transport -----------------------------------
function Test-CanEmit {
    param($cc, [int]$Id)
    if ($null -eq $cc.Lease) { return ($Id -ne $script:CAN_ID_UP) }        # normal: no uploads at all
    if ($cc.Lease.mode -eq 'maint') { return ($Id -eq $script:CAN_ID_UP) }  # maintenance: 0x2A0 only
    return $true
}

function Send-CanFrame {
    param($cc, [int]$Id, [byte[]]$Data)

    # FENCE FIRST. A manager that has been superseded must not put a single byte on the bus, whatever its
    # in-memory state believes. This reads the lease file on purpose: the FILE is the ownership truth, and an
    # in-memory belief survives a pause that outlived a takeover.
    if ($cc.Fenced) {
        $cc.Blocked.Add([pscustomobject]@{ t = (Get-CanNow $cc); id = $Id; hex = (($Data | ForEach-Object { '{0:X2}' -f $_ }) -join ''); reason = 'fenced' })
        return $false
    }
    if ($null -ne $cc.Lease) {
        if (-not (Test-CANLeaseOwned $cc.LeaseDir $cc.Instance $cc.Token)) {
            Set-CanFenced $cc 'lease taken over by another owner'
            $cc.Blocked.Add([pscustomobject]@{ t = (Get-CanNow $cc); id = $Id; hex = (($Data | ForEach-Object { '{0:X2}' -f $_ }) -join ''); reason = 'fenced' })
            return $false
        }
    }
    if (-not (Test-CanEmit $cc $Id)) {
        $cc.Blocked.Add([pscustomobject]@{ t = (Get-CanNow $cc); id = $Id; hex = (($Data | ForEach-Object { '{0:X2}' -f $_ }) -join ''); reason = 'policy' })
        return $false
    }
    $cc.Transport.SendFrame($Id, $Data)
    $cc.Sent.Add([pscustomobject]@{ t = (Get-CanNow $cc); id = $Id;
                                    hex = (($Data | ForEach-Object { '{0:X2}' -f $_ }) -join ''); slcan = (Format-Slcan $Id $Data) })
    return $true
}

# ---- receive: append-only log, monotonic cursor, watermark per request -----------------------------
function Pump-CanRx {
    param($cc)
    $frames = $cc.Transport.ReceiveFrames()
    if ($null -eq $frames) { return 0 }
    $n = 0
    foreach ($f in $frames) {
        $data = [byte[]]$f.data
        $hex  = ($data | ForEach-Object { '{0:X2}' -f $_ }) -join ''
        $cc.Rx.Add([pscustomobject]@{ i = $cc.Rx.Count; t = (Get-CanNow $cc); id = [int]$f.id; hex = $hex; data = $data })
        $n++
    }
    return $n
}

# Take the watermark BEFORE the request goes out. Only frames at or after it may answer that request.
function Set-CanMark {
    param($cc)
    Pump-CanRx $cc | Out-Null
    $cc.Mark = $cc.Rx.Count
    return $cc.Mark
}

#
#  Wait for the first frame AFTER the watermark that satisfies $Pred. Frames older than the watermark are
#  never matched: they are moved to Unsolicited as 'older-than-request'. Nothing is ever cleared.
#
function Wait-CanMatch {
    param($cc, [scriptblock]$Pred, [int]$TimeoutMs)

    $start = Get-CanNow $cc
    while (((Get-CanNow $cc) - $start) -lt $TimeoutMs) {
        Pump-CanRx $cc | Out-Null
        for ($i = $cc.RxCursor; $i -lt $cc.Mark -and $i -lt $cc.Rx.Count; $i++) {
            $cc.Unsolicited.Add([pscustomobject]@{ frame = $cc.Rx[$i]; reason = 'older-than-request' })
        }
        if ($cc.RxCursor -lt $cc.Mark) { $cc.RxCursor = [Math]::Min($cc.Mark, $cc.Rx.Count) }
        for ($i = $cc.RxCursor; $i -lt $cc.Rx.Count; $i++) {
            $f = $cc.Rx[$i]
            if (& $Pred $f) { $cc.RxCursor = $i + 1; return $f }
        }
        Start-Sleep -Milliseconds 5
    }
    Pump-CanRx $cc | Out-Null
    return $null
}

# Predicates use protocol fields only, never "is it the next frame".
# TARGET and the 96-bit confirm both answer with status 0x8B, so the detail byte is what separates them:
#   TARGET may only answer SES_UID(1) or an error (2..6) - never ACCEPT(0), V3.3 does not do that;
#   the confirm may only answer ACCEPT(0) or an error (2,4,6) - never SES_UID(1).
# Without this split a DUPLICATED TARGET answer (SES_UID) is happily read as "session accepted", which is
# exactly the mis-binding the spec forbids, and the bench showed duplicates are real on this dongle.
$script:PredSession = { param($f) ($f.id -eq 0x2A1) -and ($f.data[0] -eq 0x8B) }
$script:PredTarget  = { param($f) ($f.id -eq 0x2A1) -and ($f.data[0] -eq 0x8B) -and (($f.data[1] -band 0xFF) -ge 1) -and (($f.data[1] -band 0xFF) -le 6) }
$script:PredAccept  = { param($f) ($f.id -eq 0x2A1) -and ($f.data[0] -eq 0x8B) -and (($f.data[1] -band 0xFF) -in @(0, 2, 4, 6)) }
$script:PredAck     = { param($f) ($f.id -eq 0x2A1) -and ($f.data[0] -eq 0) }
$script:PredNak     = { param($f) ($f.id -eq 0x2A1) -and ($f.data[0] -eq 1) }
$script:PredIdent   = { param($f) ($f.id -eq 0x2A1) -and ($f.data[0] -eq 2) }

function Add-CanUnsolicited {
    param($cc, $Frame, [string]$Reason)
    $cc.Unsolicited.Add([pscustomobject]@{ frame = $Frame; reason = $Reason })
}

# ---- state machine ---------------------------------------------------------------------------------
function Set-CanState {
    param($cc, [string]$New, [string]$Why = '')
    if ($cc.State -eq $New) { return $true }
    $allowed = $script:CAN_TRANSITIONS[$cc.State]
    if ($null -eq $allowed -or ($allowed -notcontains $New)) {
        $cc.LastError = "illegal transition $($cc.State) -> $New ($Why)"
        return $false
    }
    $cc.PrevState = $cc.State
    $cc.State = $New
    $cc.History.Add((("{0}->{1}" -f $cc.PrevState, $New) + $(if ($Why) { " [$Why]" } else { '' })))
    return $true
}

# Latch a manager out of the bus for good. Not a warning: once fenced, every Send-CanFrame returns false until
# a fresh Begin-CanMaintenance grants a new token.
function Set-CanFenced {
    param($cc, [string]$Why)
    if ($cc.Fenced) { return }
    $cc.Fenced      = $true
    $cc.FenceReason = $Why
    $cc.LastError   = "fenced: $Why"
    $cc.Lease       = $null
    $cc.Token       = ''
    if ($cc.State -ne 'Normal') {
        $allowed = $script:CAN_TRANSITIONS[$cc.State]
        if ($null -ne $allowed -and ($allowed -contains 'Failed')) {
            Set-CanState $cc 'Failed' 'fenced' | Out-Null
        }
    }
}

# ---- maintenance lease through the manager ----------------------------------------------------------
function Begin-CanMaintenance {
    param($cc, [string]$Mode = 'maint')
    if (-not (Set-CanState $cc 'Acquiring' 'begin')) { return $false }
    $r = Acquire-CANLease -Dir $cc.LeaseDir -Mode $Mode -Instance $cc.Instance -TtlSec $cc.TtlSec
    if (-not $r.ok) {
        if ($r.error -eq 'held') { $cc.LastError = ("dongle owned by pid {0} (instance {1})" -f $r.owner.pid, $r.owner.instance) }
        else { $cc.LastError = 'lease contended' }
        Set-CanState $cc 'Failed' 'lease refused' | Out-Null
        return $false
    }
    $cc.Lease       = $r.lease
    $cc.Token       = [string]$r.lease.token
    $cc.Fenced      = $false
    $cc.FenceReason = ''
    Set-CanState $cc 'MaintReady' 'lease acquired' | Out-Null
    return $true
}

# Refresh the heartbeat through the fence: if the lease has moved on, this latches the manager out.
function Update-CanOwnership {
    param($cc)
    if ($null -eq $cc.Lease -or $cc.Fenced) { return $false }
    $ok = Update-CANLease -Dir $cc.LeaseDir -Instance $cc.Instance -Token $cc.Token -TtlSec $cc.TtlSec
    if (-not $ok) { Set-CanFenced $cc 'heartbeat refused - ownership changed' }
    return $ok
}

function End-CanMaintenance {
    param($cc)
    if ($cc.State -ne 'Releasing') { Set-CanState $cc 'Releasing' 'release' | Out-Null }
    $ok = $false
    if (-not $cc.Fenced) { $ok = Release-CANLease -Dir $cc.LeaseDir -Instance $cc.Instance -Token $cc.Token }
    $cc.Lease = $null
    $cc.Token = ''
    Set-CanState $cc 'Normal' 'released' | Out-Null
    return $ok
}

# ---- host-owned generation, persisted before use ----------------------------------------------------
function Get-HostGeneration {
    param([string]$Dir)
    $p = Join-Path $Dir 'gen.txt'
    try {
        $t = ([System.IO.File]::ReadAllText($p)).Trim()
        if ($t -match '^\d+$') { return [int]$t }
    } catch { }
    return 0
}

function Set-HostGeneration {
    param([string]$Dir, [int]$Gen)
    $p = Join-Path $Dir 'gen.txt'
    [System.IO.File]::WriteAllText($p, ([string]($Gen -band 0xFFFF)))
}

function Next-HostGeneration {
    param([string]$Dir)
    $g = ((Get-HostGeneration $Dir) + 1) -band 0xFFFF
    if ($g -eq 0) { $g = 1 }                 # 0 means "never targeted" (gen.h)
    Set-HostGeneration $Dir $g
    return $g
}

# ---- session: TARGET -> UID_LO/UID_HI -> SES_ACCEPT (verified against proto.c:863-1071) -------------
function Open-CanSession {
    param(
        $cc,
        [Parameter(Mandatory)][string]$UidHex,
        [int]$Sid = 1,
        [int[]]$Gens = @(),
        [int]$TargetWaitMs = 900,
        [int]$AcceptWaitMs = 8000
    )

    $UidHex = $UidHex.ToUpper()
    if ($UidHex.Length -ne 24) { $cc.LastError = 'uid must be 24 hex characters'; return $false }
    if ($Sid -lt 1 -or $Sid -gt 127) { $cc.LastError = 'sid must be 1..127 (0 is reserved)'; return $false }
    if ($null -eq $cc.Lease -or $cc.Lease.mode -ne 'maint') { $cc.LastError = 'session refused: no maintenance lease'; return $false }
    if (-not (Set-CanState $cc 'Identifying' 'session start')) { return $false }

    $u = New-Object 'byte[]' 12
    for ($i = 0; $i -lt 12; $i++) { $u[$i] = [Convert]::ToByte($UidHex.Substring($i * 2, 2), 16) }
    $cc.Uid = $UidHex
    $cc.Sid = $Sid
    if ($null -eq $Gens -or $Gens.Count -eq 0) { $Gens = @( (Next-HostGeneration $cc.LeaseDir) ) }

    foreach ($g in $Gens) {
        $gen = [int]$g -band 0xFFFF
        if ($gen -eq 0) { continue }
        $tgt = [byte[]]@(0x0B, $u[0], $u[1], $u[2], $u[3], [byte]($Sid -band 0x7F),
                         [byte]($gen -band 0xFF), [byte](($gen -shr 8) -band 0xFF))

        Set-CanMark $cc | Out-Null
        if (-not (Send-CanFrame $cc 0x2A0 $tgt)) { $cc.LastError = 'TARGET blocked by policy'; return $false }

        $ans = Wait-CanMatch $cc $script:PredTarget $TargetWaitMs
        if ($null -eq $ans) { $cc.LastError = "TARGET gen ${gen}: no answer"; continue }
        $detail = [int]$ans.data[1]

        if ($detail -eq $script:SES_ACCEPT) {
            # TARGET never answers ACCEPT in V3.3, but accept it if a build ever does.
            $cc.Generation = $gen
            Set-CanState $cc 'Session' "target accepted gen $gen" | Out-Null
            return $true
        }
        elseif ($detail -eq $script:SES_UID) {
            Set-CanMark $cc | Out-Null
            $lo = [byte[]]@(0x0C, $u[0], $u[1], $u[2], $u[3], $u[4], $u[5], [byte]$Sid)
            if (-not (Send-CanFrame $cc 0x2A0 $lo)) { $cc.LastError = 'UID_LO blocked'; return $false }
            Start-Sleep -Milliseconds 80
            $hi = [byte[]]@(0x0D, $u[6], $u[7], $u[8], $u[9], $u[10], $u[11], [byte]$Sid)
            if (-not (Send-CanFrame $cc 0x2A0 $hi)) { $cc.LastError = 'UID_HI blocked'; return $false }

            $acc = Wait-CanMatch $cc $script:PredAccept $AcceptWaitMs
            if ($null -eq $acc) {
                # The session state is UNKNOWN. Do not proceed; a guessed state is how a transfer starts
                # against a node that will refuse every frame.
                $cc.LastError = "uid halves sent for gen $gen but no ACCEPT within $AcceptWaitMs ms (state unknown)"
                Set-CanState $cc 'Failed' 'accept unknown' | Out-Null
                return $false
            }
            $ad = [int]$acc.data[1]
            if ($ad -eq $script:SES_ACCEPT) {
                $cc.Generation = $gen
                Set-CanState $cc 'Session' "uid accepted gen $gen" | Out-Null
                return $true
            }
            if ($ad -eq $script:SES_UID_BAD) {
                $cc.LastError = 'uid mismatch (SES_UID_BAD) - the 96 bits are not this node'
                Set-CanState $cc 'Failed' 'uid mismatch' | Out-Null
                return $false
            }
            if ($ad -eq $script:SES_NET) {
                $cc.LastError = 'not the 500 kbit/s programming bus (SES_NET)'
                Set-CanState $cc 'Failed' 'wrong bus' | Out-Null
                return $false
            }
            if ($ad -eq $script:SES_GEN_FAIL) {
                $cc.LastError = 'generation not persistable (SES_GEN_FAIL)'
                Set-CanState $cc 'Failed' 'gen not persisted' | Out-Null
                return $false
            }
            $cc.LastError = "uid halves: unexpected SES $ad"
            continue
        }
        elseif ($detail -eq $script:SES_STALE_GEN) {
            $cc.LastError = "gen $gen stale - trying the next candidate"
            continue
        }
        elseif ($detail -eq $script:SES_NET) {
            $cc.LastError = 'TARGET refused: not the 500 kbit/s programming bus (SES_NET)'
            Set-CanState $cc 'Failed' 'wrong bus' | Out-Null
            return $false
        }
        elseif ($detail -eq $script:SES_BAD_ID) {
            $cc.LastError = 'TARGET refused: session id 0 is reserved (SES_BAD_ID)'
            Set-CanState $cc 'Failed' 'bad sid' | Out-Null
            return $false
        }
        else {
            $cc.LastError = "TARGET gen ${gen}: unexpected SES $detail"
        }
    }

    Set-CanState $cc 'Failed' 'no generation accepted' | Out-Null
    return $false
}

# ---- CRC-32 (same polynomial as the node and tools/lcd-upload.js) -----------------------------------
$script:CrcTable = $null
function Get-PrtCrc32 {
    param([byte[]]$Data)
    if ($null -eq $script:CrcTable) {
        $t = New-Object 'uint32[]' 256
        for ($i = 0; $i -lt 256; $i++) {
            [uint32]$cv = [uint32]$i
            for ($k = 0; $k -lt 8; $k++) {
                if ($cv -band 1) { $cv = [uint32]([uint32]3988292384 -bxor ($cv -shr 1)) } else { $cv = [uint32]($cv -shr 1) }
            }
            $t[$i] = $cv
        }
        $script:CrcTable = $t
    }
    [uint32]$crc = [uint32]::MaxValue
    foreach ($b in $Data) { $crc = [uint32]($script:CrcTable[($crc -bxor $b) -band 0xFF] -bxor ($crc -shr 8)) }
    return [uint32]($crc -bxor [uint32]::MaxValue)
}

# ---- one object: BEGIN/BEGIN2 -> DATA (6 bytes/frame) -> END carrying the sid -----------------------
function Send-CanObject {
    param(
        $cc,
        [int]$Kind,
        [byte[]]$Data,
        [int]$Burst = 12,
        [int]$GapMs = 4,
        [int]$BeginWaitMs = 1500,
        [int]$EndWaitMs = 4000
    )

    $res = [pscustomobject]@{ ok = $false; kind = $Kind; len = $Data.Length; crc = 0; committed = $false
                              frames = 0; lastAck = -1; naks = @(); error = '' }

    if ($cc.State -ne 'Session' -and $cc.State -ne 'Uploading') {
        $res.error = "upload refused: state $($cc.State) - no open session"
        return $res
    }
    if ($Data.Length -eq 0) { $res.error = 'empty object refused'; return $res }

    $crc = Get-PrtCrc32 $Data
    $res.crc = $crc
    $big = ($Data.Length -gt 0xFFFF)

    if ($big) {
        $beg = [byte[]]@(0x08, ($Kind -band 0xFF), ($Data.Length -band 0xFF), (($Data.Length -shr 8) -band 0xFF),
                         (($Data.Length -shr 16) -band 0xFF), (($Data.Length -shr 24) -band 0xFF), 0, 0)
    } else {
        $beg = [byte[]]@(0x02, ($Kind -band 0xFF), ($Data.Length -band 0xFF), (($Data.Length -shr 8) -band 0xFF),
                         ($crc -band 0xFF), (($crc -shr 8) -band 0xFF), (($crc -shr 16) -band 0xFF), (($crc -shr 24) -band 0xFF))
    }

    Set-CanMark $cc | Out-Null
    if (-not (Send-CanFrame $cc 0x2A0 $beg)) { $res.error = 'BEGIN blocked by policy'; return $res }
    $a = Wait-CanMatch $cc { param($f) ($f.id -eq 0x2A1) -and (($f.data[0] -eq 0) -or ($f.data[0] -eq 1)) } $BeginWaitMs
    if ($null -eq $a) { $res.error = 'BEGIN not answered'; return $res }
    if ($a.data[0] -eq 1) {
        $d = [int]$a.data[1]
        $why = switch ($d) { 10 { 'no session (NAK 10)' } 7 { 'transfer not open (NAK 7)' } default { "NAK $d" } }
        $res.error = "BEGIN refused: $why"
        return $res
    }

    if ($cc.State -eq 'Session') { Set-CanState $cc 'Uploading' "object $Kind" | Out-Null }

    [int]$seq = 0
    for ($off = 0; $off -lt $Data.Length; $off += 6) {
        $d = New-Object 'byte[]' 8
        $d[0] = 0x03
        $d[1] = [byte]$seq
        for ($k = 0; $k -lt 6 -and ($off + $k) -lt $Data.Length; $k++) { $d[2 + $k] = $Data[$off + $k] }
        if (-not (Send-CanFrame $cc 0x2A0 $d)) { $res.error = 'DATA blocked by policy'; return $res }
        $seq = ($seq + 1) -band 0xFF
        $res.frames++

        if (($res.frames % $Burst) -eq 0) {
            Start-Sleep -Milliseconds $GapMs
            Pump-CanRx $cc | Out-Null
            # Ack window is 16 frames (proto.c:597-602); its detail byte is the next expected sequence.
            for ($i = $cc.RxCursor; $i -lt $cc.Rx.Count; $i++) {
                $f = $cc.Rx[$i]
                if ($f.id -eq 0x2A1) {
                    if ($f.data[0] -eq 0) { $res.lastAck = [int]$f.data[1] }
                    elseif ($f.data[0] -eq 1) { $res.naks += [int]$f.data[1] }
                }
            }
            $cc.RxCursor = $cc.Rx.Count
            if ($res.naks.Count) {
                $res.error = "DATA NAK $($res.naks[0]) at frame $($res.frames)"
                return $res
            }
        }
    }

    Start-Sleep -Milliseconds 120
    if ($big) {
        $end = [byte[]]@(0x04, ($crc -band 0xFF), (($crc -shr 8) -band 0xFF), (($crc -shr 16) -band 0xFF),
                         (($crc -shr 24) -band 0xFF), 1, [byte]$cc.Sid, 0)
    } else {
        $end = [byte[]]@(0x04, 0, 0, 0, 0, 0, [byte]$cc.Sid, 0)
    }
    Set-CanMark $cc | Out-Null
    if (-not (Send-CanFrame $cc 0x2A0 $end)) { $res.error = 'END blocked by policy'; return $res }
    $e = Wait-CanMatch $cc { param($f) ($f.id -eq 0x2A1) -and (($f.data[0] -eq 0) -or ($f.data[0] -eq 1)) } $EndWaitMs
    if ($null -eq $e) { $res.error = 'END not answered (commit unknown)'; return $res }
    if ($e.data[0] -eq 1) {
        $d = [int]$e.data[1]
        $why = switch ($d) { 11 { 'bad session (NAK 11) - sid missing or wrong' } 3 { 'store/seq (NAK 3)' }
                             5 { 'storage (NAK 5)' } 6 { 'storage (NAK 6)' } default { "NAK $d" } }
        $res.error = "END refused: $why"
        return $res
    }
    $res.ok = $true
    $res.committed = $true
    return $res
}

# ---- APPLY, only after a committed object ----------------------------------------------------------
function Invoke-CanApply {
    param($cc, [int]$Mode = 1, [int]$WaitMs = 1500)

    if ($cc.State -eq 'Uploading') {
        if (-not (Set-CanState $cc 'Verifying' 'objects committed')) { return $false }
    }
    if ($cc.State -ne 'Verifying') { $cc.LastError = "APPLY refused: state $($cc.State)"; return $false }
    if (-not (Set-CanState $cc 'Applying' 'apply requested')) { return $false }

    Set-CanMark $cc | Out-Null
    if (-not (Send-CanFrame $cc 0x2A0 ([byte[]]@(0x05, 0x01, [byte]($Mode -band 0x03), 0, 0, 0, 0, 0)))) {
        $cc.LastError = 'APPLY blocked by policy'; return $false
    }
    $a = Wait-CanMatch $cc { param($f) ($f.id -eq 0x2A1) -and (($f.data[0] -eq 0) -or ($f.data[0] -eq 1)) } $WaitMs
    if ($null -eq $a) {
        $cc.LastError = 'APPLY not answered'
        Set-CanState $cc 'Failed' 'apply timeout' | Out-Null
        return $false
    }
    if ($a.data[0] -eq 1) {
        $cc.LastError = "APPLY NAK $($a.data[1])"
        Set-CanState $cc 'Failed' 'apply nak' | Out-Null
        return $false
    }
    Set-CanState $cc 'Completed' 'applied' | Out-Null
    return $true
}

# ---- ABORT: release a transfer we own, with our sid (proto.c:803-837) -------------------------------
function Invoke-CanAbort {
    param($cc, [int]$WaitMs = 1000)
    if ($null -eq $cc.Lease -or $cc.Sid -le 0) { return $false }
    Set-CanMark $cc | Out-Null
    $null = Send-CanFrame $cc 0x2A0 ([byte[]]@(0x07, [byte]$cc.Sid, 0, 0, 0, 0, 0, 0))
    $a = Wait-CanMatch $cc { param($f) ($f.id -eq 0x2A1) -and (($f.data[0] -eq 0) -or ($f.data[0] -eq 1)) } $WaitMs
    return ($null -ne $a -and $a.data[0] -eq 0)
}