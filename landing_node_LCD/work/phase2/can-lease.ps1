#
#  can-lease.ps1 -- exclusive ownership of the dongle, with safe stale-lease recovery.
#
#  Phase 2 deliverable. HOST-SIDE ONLY: no CAN traffic, no flash, no NAND.
#
#  Contract
#    * Acquire is ATOMIC: the winner is whoever creates the file with FileMode::CreateNew. No test-then-write.
#    * A lease is STALE when its pid is gone, when its heartbeat is older than TtlSec, or when it is
#      unreadable/corrupt (a half-written file must not lock the bench for ever).
#    * Recovery is guarded: the stale record is re-read and compared with the one judged stale, and only if
#      it is the same instance is it deleted. A record that changed hands in between is left alone.
#    * Only the owner may refresh or release: the instance guid must match.
#
function Get-CANLeasePath([string]$Dir) { Join-Path $Dir 'can-lease.json' }

function Read-CANLease([string]$Path) {
    $fs = $null
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        # FileShare.ReadWrite: a reader must never be blocked by a heartbeat in progress, and a failed read
        # must mean "really unreadable", not "busy".
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open,
                                          [System.IO.FileAccess]::Read,
                                          ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $len = [int]$fs.Length
        if ($len -le 0) { return $null }
        $buf = New-Object 'byte[]' $len
        $null = $fs.Read($buf, 0, $len)
        $txt = [System.Text.Encoding]::UTF8.GetString($buf).Trim([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($txt)) { return $null }
        return ($txt | ConvertFrom-Json)
    } catch { return $null } finally { if ($fs) { try { $fs.Close(); $fs.Dispose() } catch { } } }
}

function Test-CANPidAlive([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    try { $null = Get-Process -Id $ProcessId -ErrorAction Stop; return $true } catch { return $false }
}

# Start time of a pid, UTC ISO, or $null. Two processes can share a pid over time, so "the pid exists" is not
# enough to call an owner alive: the process that owns the pid must be the SAME process.
function Get-CANProcStart([int]$ProcessId) {
    if ($ProcessId -le 0) { return $null }
    try {
        $p = [System.Diagnostics.Process]::GetProcessById($ProcessId)
        return $p.StartTime.ToUniversalTime().ToString('o')
    } catch { return $null }
}

# The owner is alive only when its pid exists AND it is the same process (start time within 2 s).
# A missing pidStart means a legacy/foreign record: fall back to "pid alive", which still blocks takeover.
function Test-CANOwnerAlive($Lease) {
    if ($null -eq $Lease) { return $false }
    $procId = [int]$Lease.pid
    if (-not (Test-CANPidAlive $procId)) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$Lease.pidStart)) { return $true }   # legacy: pid alive is enough
    $now  = Get-CANProcStart $procId
    if ($null -eq $now) { return $true }                    # cannot read it: do not steal on a guess
    try {
        $a = [datetime]::Parse([string]$Lease.pidStart).ToUniversalTime()
        $b = [datetime]::Parse($now).ToUniversalTime()
        return ([Math]::Abs(($b - $a).TotalSeconds) -le 2.0)
    } catch { return $true }
}

#
#  STALE means "provably nobody can still be using it". That is deliberately narrow:
#    * no file / unparseable        -> stale (nothing coherent to protect)
#    * owner pid gone               -> stale
#    * same pid, different process  -> stale (pid reuse after a crash)
#  THE HEARTBEAT IS NOT PART OF THIS DECISION. A live, suspended, debugger-paused or GC-stalled owner keeps
#  its lease: evicting it would let it resume and transmit while the new owner also transmits. That was the
#  review finding; this function no longer looks at TtlSec at all.
#
function Test-CANLeaseStale($Lease, [int]$TtlSec) {
    if ($null -eq $Lease) { return $true }
    $procId = [int]$Lease.pid
    if (-not (Test-CANPidAlive $procId)) { return $true }
    return (-not (Test-CANOwnerAlive $Lease))
}

# Informational only: alive but its heartbeat is older than TtlSec. The GUI may warn ("owner looks stalled");
# it must never be used to justify a takeover.
function Test-CANLeaseSuspect($Lease, [int]$TtlSec) {
    if ($null -eq $Lease) { return $false }
    if (-not (Test-CANOwnerAlive $Lease)) { return $false }
    try {
        $since = [datetime]::Parse([string]$Lease.since).ToUniversalTime()
        return (((Get-Date).ToUniversalTime() - $since).TotalSeconds -gt $TtlSec)
    } catch { return $true }
}

#
#  Returns exactly one object:
#    @{ ok=$true;  lease=<record> }
#    @{ ok=$false; error='held';      owner=<record> }   another live owner
#    @{ ok=$false; error='contended' }                   five races in a row
#
function Acquire-CANLease {
    param(
        [Parameter(Mandatory)][string]$Dir,
        [ValidateSet('maint','doctor')][string]$Mode = 'maint',
        [Parameter(Mandatory)][string]$Instance,
        [int]$TtlSec = 90,
        [switch]$ForceTakeover,          # operator action for a provably wedged owner; recorded in the lease
        [string]$ForceReason = ''
    )

    if (-not (Test-Path -LiteralPath $Dir)) { $null = New-Item -ItemType Directory -Path $Dir -Force }
    $path = Get-CANLeasePath $Dir

    [long]$seenToken = 0                                  # highest token seen in this call, across attempts
    for ($attempt = 0; $attempt -lt 8; $attempt++) {
        $prev = Read-CANLease $path
        if ($null -ne $prev -and -not [string]::IsNullOrWhiteSpace([string]$prev.token)) {
            try { $v = [long]$prev.token; if ($v -gt $seenToken) { $seenToken = $v } } catch { }
        }
        # FENCING TOKEN: strictly greater than every token seen in this call, so a takeover cannot be replayed
        # and a clock that jumps backwards cannot reuse one.
        [long]$tok = [DateTime]::UtcNow.Ticks
        if ($tok -le $seenToken) { $tok = $seenToken + 1 }
        $seenToken = $tok

        $rec = [pscustomobject]@{
            pid      = $PID
            pidStart = (Get-CANProcStart $PID)
            since    = (Get-Date).ToUniversalTime().ToString('o')
            mode     = $Mode
            instance = $Instance
            token    = ([string]$tok)
            host     = $env:COMPUTERNAME
            forced   = $(if ($ForceTakeover) { "by ${Instance}: $ForceReason" } else { '' })
        }
        $json  = $rec | ConvertTo-Json -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)

        $fs = $null
        try {
            # THE atomic step: CreateNew fails if the file exists, atomically with the create.
            $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew,
                                               [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush($true)
            return [pscustomobject]@{ ok = $true; lease = $rec }
        } catch [System.IO.IOException] {
            # The file exists and CreateNew refused. TAKEOVER HAPPENS ONLY UNDER AN EXCLUSIVE HANDLE.
            # FileShare::None is the mutex: while one process holds it, no other process can read the record as
            # stale and delete it. Without this, a racing acquirer could verify a dead record, then delete the
            # LIVE lease another process had just created - two winners (found by test 18).
            if (-not (Test-Path -LiteralPath $path)) { Start-Sleep -Milliseconds 10; continue }
            $ex = $null
            try {
                $ex = [System.IO.File]::Open($path, [System.IO.FileMode]::Open,
                                                   [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            } catch [System.IO.IOException] {
                Start-Sleep -Milliseconds 40; continue          # busy: heartbeat or another takeover
            }
            try {
                $len = [int]$ex.Length
                $buf = New-Object 'byte[]' $len
                if ($len -gt 0) { $null = $ex.Read($buf, 0, $len) }
                $txt = [System.Text.Encoding]::UTF8.GetString($buf).Trim([char]0xFEFF)
                $cur = $null
                if (-not [string]::IsNullOrWhiteSpace($txt)) { try { $cur = $txt | ConvertFrom-Json } catch { $cur = $null } }
                if ($null -ne $cur -and -not [string]::IsNullOrWhiteSpace([string]$cur.token)) {
                    try { $v = [long]$cur.token; if ($v -gt $seenToken) { $seenToken = $v } } catch { }
                }

                $takeover = $false
                if ($null -eq $cur)                    { $takeover = $true }   # unreadable/corrupt: nobody owns it
                elseif (Test-CANLeaseStale $cur $TtlSec) { $takeover = $true }
                elseif ($ForceTakeover)                 { $takeover = $true }   # recorded; the old owner self-fences
                if (-not $takeover) {
                    return [pscustomobject]@{ ok = $false; error = 'held'; owner = $cur }
                }

                # SUPERSEDE IN PLACE, still holding the exclusive handle. The file must never disappear during a
                # takeover: deleting it (even under the handle) leaves a gap in which a racing acquirer's
                # CreateNew can land, and the subsequent delete then removes THAT live lease - two winners.
                [long]$tok2 = [DateTime]::UtcNow.Ticks
                if ($tok2 -le $seenToken) { $tok2 = $seenToken + 1 }
                $seenToken = $tok2
                $rec.token = [string]$tok2
                $bytes2 = [System.Text.Encoding]::UTF8.GetBytes(($rec | ConvertTo-Json -Compress))
                $ex.SetLength(0)
                $ex.Position = 0
                $ex.Write($bytes2, 0, $bytes2.Length)
                $ex.Flush($true)
            } finally { try { $ex.Close(); $ex.Dispose() } catch { } }

            return [pscustomobject]@{ ok = $true; lease = $rec }
        } finally {
            if ($fs) { try { $fs.Close(); $fs.Dispose() } catch { } }
        }
    }
    return [pscustomobject]@{ ok = $false; error = 'contended' }
}

# Refresh the heartbeat. Refuses unless this instance AND this fencing token own it.
function Update-CANLease {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Instance,
          [string]$Token = '', [int]$TtlSec = 90)
    $path = Get-CANLeasePath $Dir
    $cur  = Read-CANLease $path
    if ($null -eq $cur -or [string]$cur.instance -ne $Instance) { return $false }
    if ($Token -and [string]$cur.token -ne $Token) { return $false }   # fenced: never touch the new owner's file
    $rec = [pscustomobject]@{
        pid      = $PID
        pidStart = (Get-CANProcStart $PID)
        since    = (Get-Date).ToUniversalTime().ToString('o')
        mode     = $cur.mode
        instance = $Instance
        token    = [string]$cur.token
        host     = $env:COMPUTERNAME
        forced   = [string]$cur.forced
    }
    $json  = $rec | ConvertTo-Json -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open,
                                           [System.IO.FileAccess]::Write,
                                           ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $fs.SetLength(0)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
        return $true
    } catch { return $false } finally { if ($fs) { try { $fs.Close(); $fs.Dispose() } catch { } } }
}

# Release. Only the owner may do it, and only with the token it was granted.
function Release-CANLease {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Instance, [string]$Token = '')
    $path = Get-CANLeasePath $Dir
    $cur  = Read-CANLease $path
    if ($null -eq $cur) { return $true }
    if ([string]$cur.instance -ne $Instance) { return $false }         # never delete another owner's lease
    if ($Token -and [string]$cur.token -ne $Token) { return $false }    # a fenced owner must not release either
    try { [System.IO.File]::Delete($path); return $true } catch { return $false }
}

#
#  THE FENCE. Called before every transmission: true only while this instance still holds the lease with the
#  token it was granted. Reading the file is what makes the check meaningful after a takeover - an in-memory
#  belief is not ownership.
#
function Test-CANLeaseOwned {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Instance, [string]$Token = '')
    $cur = Read-CANLease (Get-CANLeasePath $Dir)
    if ($null -eq $cur) { return $false }
    if ([string]$cur.instance -ne $Instance) { return $false }
    if ($Token -and [string]$cur.token -ne $Token) { return $false }
    return $true
}

# Who holds it right now (so the GUI can name the owner), or $null.
function Get-CANLeaseOwner([string]$Dir, [int]$TtlSec = 90) {
    $cur = Read-CANLease (Get-CANLeasePath $Dir)
    if (Test-CANLeaseStale $cur $TtlSec) { return $null }
    return $cur
}
