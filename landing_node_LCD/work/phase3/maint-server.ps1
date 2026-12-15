#
#  maint-server.ps1 -- Phase 3: the GUI server's maintenance integration.
#
#  What lives here and why:
#
#    * ONE communication manager for the whole server (work/phase2/can-com.ps1). Every maintenance route,
#      the batch engine and the automation tests drive that single object. There is no second path to the bus.
#    * ONE SLCAN connection. The dongle accepts exactly one client, so the socket itself is part of the
#      ownership boundary: claimed at acquire, verified, held for the whole operation, closed on
#      completion/failure/cancellation, and the lease released only after the closure is confirmed.
#    * The transport adapter is the physical fence. Its write checks BOTH the maintenance hold flag and the
#      lease token before it puts a byte on the wire, and a write/read failure latches the manager out
#      (Set-CanFenced) instead of reconnecting into a live session.
#    * Background CAN activity (/api/monitor, /api/cantrace, canlab, doctor polling, discovery) is suspended
#      for as long as the transport is held: the server's own doors are closed - $script:CanBusyUntil stops
#      Drain-Can, and Open-CanLink / Send-CanFrame / Lab-Ping refuse while the hold is set.
#
#  Dot-sourced by tools/icangui-web.ps1 (one line, so the routes share its script scope) and by
#  work/phase3/tests/run-phase3.ps1, which injects a fake socket through OpenHook/CloseHook.
#
#  No firmware behaviour is asserted here that Phase 2 did not already establish, and hardware readiness is
#  still NOT claimed (see PHASE3_REPORT.md).
#

$script:MaintRoot    = Split-Path -Parent $PSScriptRoot              # ...\landing_node_LCD\work
$script:MaintNodeDir = Split-Path -Parent $script:MaintRoot          # ...\landing_node_LCD

. (Join-Path $script:MaintRoot 'phase2\can-lease.ps1')
. (Join-Path $script:MaintRoot 'phase2\can-com.ps1')
. (Join-Path $script:MaintRoot 'phase2\pack-select.ps1')

$script:Maint = [pscustomobject]@{
    # ---- ownership ----
    Com        = $null        # the ONE CanCom instance
    Instance   = ''           # this server's lease instance name
    LeaseDir   = (Join-Path $script:MaintRoot 'phase2\state')
    Hold       = $false       # TRUE = this server physically owns the SLCAN connection
    # ---- transport ----
    Sock       = $null        # the byte stream (server: $script:CanStream; tests: a fake)
    Open       = $false       # a connection exists
    Verified   = $false       # it accepted a frame and read back without error
    Lost       = ''           # why it closed, when that was not a clean release
    Partial    = ''           # half an SLCAN line left over between reads
    OpenHook   = $null        # { } -> $null ok, else reason. Must set $script:Maint.Sock
    CloseHook  = $null        # { } -> $true when the connection is demonstrably closed
    WriteHook  = $null        # { param($slcanLine) } replaces the socket write (tests: fault injection)
    ReadHook   = $null        # { } -> the bytes available as text (tests: replay a node)
    # ---- operation ----
    Log        = (New-Object 'System.Collections.Generic.List[string]')
    LastError  = ''
    Token      = ''           # the lease token as granted at acquire, kept even after the manager is fenced
    Batch      = $null
    PackPath   = (Join-Path $script:MaintRoot 'phase2\pack\maint.pack')
    StartedAt  = ''
}

function Add-MaintLog {
    param([string]$Text)
    $line = ((Get-Date).ToString('HH:mm:ss.fff') + '  ' + $Text)
    $script:Maint.Log.Add($line)
    while ($script:Maint.Log.Count -gt 400) { $script:Maint.Log.RemoveAt(0) }
    return $line
}

function Test-MaintActive {
    # "maintenance is running" for the rest of the server: the hold is set, or a lease is still attached.
    if ($script:Maint.Hold) { return $true }
    if ($null -ne $script:Maint.Com -and $null -ne $script:Maint.Com.Lease) { return $true }
    return $false
}

# ---------------------------------------------------------------------------------------------------
#  Background activity suspension (section 3 of the authorisation)
#
#  Everything the server does on the bus funnels through four doors: Open-CanLink (opening the socket),
#  Drain-Can (consuming from it), Send-CanFrame and Lab-Ping (writing to it). The hold closes all four, and
#  $script:CanBusyUntil - the server's existing "somebody else owns the dongle" switch - is set as well, so
#  a path written later inherits the suspension without having to know about maintenance at all.
# ---------------------------------------------------------------------------------------------------
function Suspend-BackgroundCan {
    if ($script:Maint.Hold) { return }
    $script:Maint.Hold = $true
    try { $script:CanBusyUntil = [datetime]::MaxValue } catch { }
    Add-MaintLog 'background CAN activity suspended (monitor, cantrace, canlab, doctor, discovery)' | Out-Null
}

function Restore-BackgroundCan {
    if (-not $script:Maint.Hold) { return }
    $script:Maint.Hold = $false
    try { $script:CanBusyUntil = [datetime]::MinValue } catch { }
    Add-MaintLog 'background CAN activity restored' | Out-Null
}

# ---------------------------------------------------------------------------------------------------
#  The transport adapter: the only place that writes bytes for maintenance
# ---------------------------------------------------------------------------------------------------
function New-MaintTransportObject {
    # The two member names CanCom calls: SendFrame(int, byte[]) and ReceiveFrames().
    #
    # The bodies read $args and declare NO param block on purpose. A scripted method with a param block
    # re-binds its arguments at every invocation and failed here with "Argument types do not match", which the
    # manager - correctly - reported as a lost transport. With $args there is no binding step to fail, and the
    # ownership checks stay in Maint-Write/Maint-Read where they belong.
    $t = New-Object psobject
    $t | Add-Member ScriptMethod SendFrame { Maint-Write ([int]$args[0]) ([byte[]]$args[1]) }
    $t | Add-Member ScriptMethod ReceiveFrames { Maint-Read }
    return $t
}

function Maint-Write {
    param([int]$Id, [byte[]]$Data)

    # 1. physical ownership: no hold, no byte. This is the first statement for the same reason the fence is
    #    the first statement in Phase 2's Send-CanFrame - a paused owner must not transmit on a stale belief.
    $stage = 'guards'
    if (-not $script:Maint.Hold) { throw 'transport refused: the SLCAN connection is not held by maintenance' }
    if (-not $script:Maint.Open) {
        throw 'transport refused: the SLCAN connection is closed'
    }
    if ($null -eq $script:Maint.Sock -and $null -eq $script:Maint.WriteHook) {
        throw 'transport refused: there is no connection'
    }

    # 2. logical ownership: the lease file is the truth, and it can have moved while we were paused.
    $stage = 'lease'
    $cc = $script:Maint.Com
    if ($null -ne $cc) {
        if ($null -eq $cc.Lease -or -not (Test-CANLeaseOwned $cc.LeaseDir $cc.Instance $cc.Token)) {
            if ($null -ne $cc.Lease) { Set-CanFenced $cc 'lease taken over by another owner' }
            Set-MaintTransportLost 'lease taken over - transport closed' | Out-Null
            throw 'transport refused: the maintenance lease is no longer ours'
        }
    }

    $stage = 'format'
    $line = (Format-Slcan $Id $Data) + "`r"
    $stage = 'write'
    try {
        $hook = $script:Maint.WriteHook
        if ($null -ne $hook) {
            & ([scriptblock]$hook) $line        # cast: a property value arrives wrapped, and '&' needs a real scriptblock
        } else {
            $b = [Text.Encoding]::ASCII.GetBytes($line)
            $script:Maint.Sock.Write($b, 0, $b.Length)
        }
    } catch {
        $msg = $_.Exception.Message
        Set-MaintTransportLost ('write failed [' + $stage + ']: ' + $msg) | Out-Null
        throw ('transport lost [' + $stage + ']: ' + $msg)
    }
}

function Maint-Read {
    # Non-blocking: returns whatever complete SLCAN lines are available now. A read error is a lost socket,
    # which fences the manager - it never triggers a reconnect, because a reconnect mid-session would be a
    # silent second owner on the bus.
    $out = New-Object 'System.Collections.Generic.List[object]'
    if (-not $script:Maint.Open) { return $out }
    try {
        $text = ''
        $rHook = $script:Maint.ReadHook           # same reason as the write hook
        if ($null -ne $rHook) {
            $text = [string](& ([scriptblock]$rHook))
        } else {
            if ($null -eq $script:Maint.Sock) { return $out }
            if ($script:Maint.Sock.Available -le 0) { return $out }
            $buf = New-Object byte[] 4096
            $n = $script:Maint.Sock.Read($buf, 0, 4096)
            if ($n -le 0) { return $out }
            $text = [Text.Encoding]::ASCII.GetString($buf, 0, $n)
        }
        if (-not $text) { return $out }
        $text  = $script:Maint.Partial + $text
        $parts = [regex]::Split($text, "[\r\n]+")
        $script:Maint.Partial = $parts[$parts.Length - 1]
        for ($i = 0; $i -lt ($parts.Length - 1); $i++) {
            $t = $parts[$i].Trim()
            if ($t.Length -lt 6) { continue }
            if ($t[0] -ceq 'z') { continue }                    # dongle status line, not a frame
            $m = [regex]::Match($t, '^[tT]([0-9A-Fa-f]{3})([0-9A-Fa-f])([0-9A-Fa-f]*)$')
            if (-not $m.Success) { continue }                    # 'S3', BEL, echoes of our own text: not frames
            $id  = [Convert]::ToInt32($m.Groups[1].Value, 16)
            $dlc = [Convert]::ToInt32($m.Groups[2].Value, 16)
            if ($dlc -lt 0 -or $dlc -gt 8) { continue }
            $hex = $m.Groups[3].Value
            if ($hex.Length -lt ($dlc * 2)) { continue }         # short line: drop it rather than guess
            $data = New-Object byte[] $dlc
            for ($k = 0; $k -lt $dlc; $k++) { $data[$k] = [Convert]::ToByte($hex.Substring($k * 2, 2), 16) }
            $out.Add([pscustomobject]@{ id = $id; data = $data })
        }
    } catch {
        Set-MaintTransportLost ('read failed: ' + $_.Exception.Message) | Out-Null
    }
    return $out
}

function Set-MaintTransportLost {
    param([string]$Why)
    $script:Maint.Lost     = $Why
    $script:Maint.Open     = $false
    $script:Maint.Verified = $false
    # Attempt the close BEFORE dropping the reference: a read/write failure must not leave the OS handle (and
    # therefore the dongle's single client slot) open until the garbage collector happens to finalise it.
    $s = $script:Maint.Sock
    if ($null -ne $s) {
        try { $s.Close() } catch { }
    }
    $script:Maint.Sock     = $null
    try { Set-Variable -Name CanStream -Value $null -Scope Script -ErrorAction SilentlyContinue } catch { }
    try { Set-Variable -Name CanClient -Value $null -Scope Script -ErrorAction SilentlyContinue } catch { }
    Add-MaintLog ('TRANSPORT LOST: ' + $Why) | Out-Null
    $cc = $script:Maint.Com
    if ($null -ne $cc -and $null -ne $cc.Lease) { Set-CanFenced $cc ('slcan transport lost: ' + $Why) }
}

# ---------------------------------------------------------------------------------------------------
#  Connection lifecycle: close (confirmed) then open (exclusive). Never the other way round.
# ---------------------------------------------------------------------------------------------------
function Close-MaintSocket {
    # Returns $true only when the connection is demonstrably gone: our reference cleared and the close
    # reported success. The lease is never released before this returns true.
    $s = $script:Maint.Sock
    $script:Maint.Open     = $false
    $script:Maint.Verified = $false
    $script:Maint.Partial  = ''
    $closed = $false
    if ($null -ne $script:Maint.CloseHook) {
        try { $closed = [bool](& $script:Maint.CloseHook) } catch { $closed = $false }
    } elseif ($null -ne $s) {
        try { $s.Close(); $closed = $true } catch { $closed = $false }
    } else {
        $closed = $true
    }
    # The server keeps its own references in $script:CanStream / $script:CanClient. Drop them too, so no
    # polling path can write to a closed socket and blame the bus for the failure.
    try { Set-Variable -Name CanStream -Value $null -Scope Script -ErrorAction SilentlyContinue } catch { }
    try { Set-Variable -Name CanClient -Value $null -Scope Script -ErrorAction SilentlyContinue } catch { }
    $script:Maint.Sock = $null
    if ($closed) { Add-MaintLog 'SLCAN connection closed and confirmed' | Out-Null }
    else         { Add-MaintLog 'SLCAN connection could NOT be confirmed closed' | Out-Null }
    return $closed
}

function Open-MaintSocket {
    # Establishes the exclusive connection. Returns $null on success, else the reason.
    if ($script:Maint.Open -and $null -ne $script:Maint.Sock) { return $null }
    if ($null -ne $script:Maint.OpenHook) {
        try { $e = & $script:Maint.OpenHook } catch { return ('open failed: ' + $_.Exception.Message) }
        if ($e) { return [string]$e }
    } else {
        # Server path: the same Open-CanLink the polling routes use, so there is exactly one socket in the
        # process. It refuses while the hold is set to anybody else, so it opens for us only.
        $fn = Get-Command Open-CanLink -ErrorAction SilentlyContinue
        if ($null -eq $fn) { return 'no SLCAN opener in this host' }
        $e = Open-CanLink -Maintenance          # the one door this module is allowed to open
        if ($e) { return [string]$e }
        $script:Maint.Sock = $script:CanStream
    }
    if ($null -eq $script:Maint.Sock -and $null -eq $script:Maint.WriteHook) {
        return 'the opener returned no connection'
    }
    $script:Maint.Open = $true
    Add-MaintLog 'SLCAN connection established' | Out-Null
    return $null
}

function Confirm-MaintTransport {
    # Section 2.3: the transport must be usable before any maintenance transmission. Usable means the socket
    # accepted a frame and read back without error - NOT that a node answered. An unanswered PING is a fact
    # about the node; conflating the two is exactly the mistake the V3.3 audit called out.
    $cc = $script:Maint.Com
    if ($null -eq $cc) { return 'no manager' }
    Set-CanMark $cc | Out-Null
    try {
        $ping = [byte[]]@(0x01, 0, 0, 0, 0, 0, 0, 0)
        if (-not (Send-CanFrame $cc 0x2A0 $ping)) { return ('PING refused: ' + $cc.LastError) }
        Start-Sleep -Milliseconds 120
        Pump-CanRx $cc | Out-Null
    } catch {
        return ('transport not usable: ' + $_.Exception.Message)
    }
    if (-not $script:Maint.Open) { return ('transport lost: ' + $script:Maint.Lost) }
    $answered = 0
    for ($i = $cc.RxCursor; $i -lt $cc.Rx.Count; $i++) { if ($cc.Rx[$i].id -eq 0x2A1) { $answered++ } }
    $cc.RxCursor = $cc.Rx.Count
    $script:Maint.Verified = $true
    Add-MaintLog ('transport verified as usable; PING answers: ' + $answered) | Out-Null
    return $null
}

# ---------------------------------------------------------------------------------------------------
#  Acquire / release / abort -- the ordered lifecycle of section 2
#
#      1. logical lease   2. exclusive connection   3. verify   4. transmissions allowed
#      5. stop + close     6. release the lease, only once the closure is confirmed
# ---------------------------------------------------------------------------------------------------
function Invoke-MaintAcquire {
    param([string]$Instance = '')

    if (-not $Instance) { $Instance = 'gui-' + $PID }
    if ($script:Maint.Hold -and $null -ne $script:Maint.Com -and $null -ne $script:Maint.Com.Lease) {
        return [pscustomobject]@{ ok = $true; already = $true; state = $script:Maint.Com.State
                                  lease = (Get-MaintLeaseInfo); transport = (Get-MaintTransportInfo) }
    }

    $script:Maint.Instance  = $Instance
    $script:Maint.LastError = ''
    $script:Maint.StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    if (-not (Test-Path -LiteralPath $script:Maint.LeaseDir)) {
        $null = New-Item -ItemType Directory -Path $script:Maint.LeaseDir -Force
    }

    # 0. Background first: nothing may poll the socket between closing it and taking it.
    Suspend-BackgroundCan

    # The previous connection must be demonstrably gone before a new one is opened.
    if (-not (Close-MaintSocket)) {
        Restore-BackgroundCan
        $script:Maint.LastError = 'the previous SLCAN connection could not be confirmed closed'
        return [pscustomobject]@{ ok = $false; error = $script:Maint.LastError }
    }

    # 1. logical lease through the ONE manager
    if ($null -eq $script:Maint.Com -or $script:Maint.Com.Fenced -or $null -eq $script:Maint.Com.Lease) {
        $tr = New-MaintTransportObject
        $script:Maint.Com = New-CanCom -Transport $tr -LeaseDir $script:Maint.LeaseDir -Instance $Instance
    }
    $cc = $script:Maint.Com
    if (-not (Begin-CanMaintenance $cc)) {
        Restore-BackgroundCan
        $script:Maint.LastError = $cc.LastError
        return [pscustomobject]@{ ok = $false; error = $cc.LastError
                                  owner = (Get-CANLeaseOwner $script:Maint.LeaseDir $cc.TtlSec) }
    }
    Add-MaintLog ('lease acquired (instance ' + $Instance + ', token ' + $cc.Token + ')') | Out-Null
    $script:Maint.Token = [string]$cc.Token          # kept even if the manager is fenced later

    # 2. exclusive connection
    $e = Open-MaintSocket
    if ($e) {
        $null = Close-MaintSocket                 # close first ...
        $null = End-CanMaintenance $cc            # ... then release, never the other way round
        $null = Invoke-MaintLeaseRelease          # ... and give the lease back even if the manager got fenced
        Restore-BackgroundCan
        $script:Maint.LastError = ('SLCAN connection refused: ' + $e)
        return [pscustomobject]@{ ok = $false; error = $script:Maint.LastError }
    }

    # 3. verify before anything else is transmitted
    $e = Confirm-MaintTransport
    if ($e) {
        $null = Close-MaintSocket                 # close first ...
        $null = End-CanMaintenance $cc            # ... then release, never the other way round
        $null = Invoke-MaintLeaseRelease          # a failed verification fences us: release by token
        Restore-BackgroundCan
        $script:Maint.LastError = $e
        return [pscustomobject]@{ ok = $false; error = $e }
    }

    return [pscustomobject]@{ ok = $true; state = $cc.State; fenced = $cc.Fenced
                              lease = (Get-MaintLeaseInfo); transport = (Get-MaintTransportInfo) }
}

function Invoke-MaintRelease {
    param([string]$Why = 'released by operator')

    $cc = $script:Maint.Com
    if ($null -eq $cc) {
        Restore-BackgroundCan
        return [pscustomobject]@{ ok = $true; note = 'nothing was held'; state = 'Normal' }
    }

    # 5a. stop transmitting: close the transfer we still own, while we still own the socket
    $aborted = $false
    if (-not $cc.Fenced -and ($cc.State -eq 'Session' -or $cc.State -eq 'Uploading' -or $cc.State -eq 'Identifying')) {
        try { $aborted = [bool](Invoke-CanAbort $cc 800) } catch { $aborted = $false }
        if ($aborted) { Add-MaintLog 'ABORT acknowledged before release' | Out-Null }
    }

    # 5b. close the connection and confirm it
    $closed = Close-MaintSocket

    if ($closed) {
        # 6. the lease goes only after the closure is confirmed
        $released = $false
        if (-not $cc.Fenced) {
            try { $released = [bool](End-CanMaintenance $cc) } catch { $released = $false }
        }
        if (-not $released) {
            # A fenced manager cannot release through the state machine, but the lease may still be ours:
            # give it back by token, or it is stranded until this process exits.
            $released = Invoke-MaintLeaseRelease
        }
        $script:Maint.Token = ''
        Restore-BackgroundCan
        Add-MaintLog ('maintenance released (' + $Why + ')') | Out-Null
        return [pscustomobject]@{ ok = $true; state = 'Normal'; transport = 'closed'; aborted = $aborted
                                  leaseReleased = $released
                                  note = $(if ($released) { '' } else { 'the lease was not ours to release (fenced or taken over)' }) }
    }

    # The closure could not be confirmed: keep the hold AND the lease. Releasing here would hand a live
    # socket to the next owner - the exact failure this phase exists to prevent.
    $script:Maint.LastError = 'transport closure not confirmed - hold and lease kept'
    Add-MaintLog ('RELEASE REFUSED: ' + $script:Maint.LastError) | Out-Null
    return [pscustomobject]@{ ok = $false; error = $script:Maint.LastError; state = $cc.State
                              transport = 'still open'; aborted = $aborted }
}

function Invoke-MaintAbort {
    param([int]$WaitMs = 900)
    $cc = $script:Maint.Com
    $aborted = $false
    if ($null -ne $cc -and -not $cc.Fenced -and $cc.Sid -gt 0) {
        try { $aborted = [bool](Invoke-CanAbort $cc $WaitMs) } catch { $aborted = $false }
        Add-MaintLog ('ABORT sent (acknowledged: ' + $aborted + ')') | Out-Null
        # Leave the transfer state behind, so the release below does not send a second ABORT for the same
        # transfer: one cancel, one ABORT on the wire.
        if ($cc.State -eq 'Session' -or $cc.State -eq 'Uploading' -or $cc.State -eq 'Identifying') {
            Set-CanState $cc 'Aborting' 'operator cancel' | Out-Null
        }
    }
    $rel = Invoke-MaintRelease -Why 'aborted'
    return [pscustomobject]@{ ok = [bool]$rel.ok; aborted = $aborted; released = [bool]$rel.ok
                              error = $rel.error; state = 'Normal' }
}

function Get-MaintLeaseInfo {
    $cc = $script:Maint.Com
    if ($null -eq $cc -or $null -eq $cc.Lease) { return $null }
    return [pscustomobject]@{ pid = $cc.Lease.pid; instance = $cc.Lease.instance; token = $cc.Lease.token
                              mode = $cc.Lease.mode; started = $cc.Lease.started; heartbeat = $cc.Lease.heartbeat }
}

function Get-MaintTransportInfo {
    return [pscustomobject]@{
        held     = $script:Maint.Hold
        open     = $script:Maint.Open
        verified = $script:Maint.Verified
        lost     = $script:Maint.Lost
        kbps     = $(try { [int]$script:CanKbps } catch { 0 })
    }
}

function Invoke-MaintLeaseRelease {
    # Give the lease back IF it is still ours.
    #
    #  This exists because a fenced manager clears its own Lease/Token by design (Phase 2: a fenced owner must
    #  not act on a lease it may no longer hold). Without this, a transport loss fences the manager and its
    #  lease is then stranded in the file: the pid is alive, so no other server may take over, and maintenance
    #  is stuck until this process exits. Release-CANLease is token-verified, so calling it here is safe even
    #  when somebody else has already taken the lease: it simply refuses.
    $tok = [string]$script:Maint.Token
    $cc  = $script:Maint.Com
    if (-not $tok) { return $false }
    $ok = $false
    try { $ok = [bool](Release-CANLease -Dir $script:Maint.LeaseDir -Instance $script:Maint.Instance -Token $tok) }
    catch { $ok = $false }
    $script:Maint.Token = ''
    if ($null -ne $cc) { $cc.Token = ''; $cc.Lease = $null }
    if ($ok) { Add-MaintLog 'lease released (token-verified) despite the fenced manager' | Out-Null }
    return $ok
}


# ---------------------------------------------------------------------------------------------------
#  Operations. Every one of them refuses to work without a verified transport, so a lost socket cannot be
#  papered over by a route that simply tries again.
# ---------------------------------------------------------------------------------------------------
function Test-MaintReady {
    # Returns $null when maintenance may transmit, else the reason it may not.
    $cc = $script:Maint.Com
    if ($null -eq $cc -or $null -eq $cc.Lease) { return 'no maintenance lease - acquire first' }
    if ($cc.Fenced) { return ('manager is fenced: ' + $cc.FenceReason) }
    if (-not $script:Maint.Hold) { return 'the SLCAN connection is not held by maintenance' }
    if (-not $script:Maint.Open) { return ('the SLCAN connection is closed: ' + $script:Maint.Lost) }
    if (-not $script:Maint.Verified) { return 'the SLCAN connection was never verified' }
    return $null
}

function Invoke-MaintSession {
    param([string]$Uid, [int]$Sid = 1)

    $why = Test-MaintReady
    if ($why) { return [pscustomobject]@{ ok = $false; error = $why; state = (Get-MaintStateName) } }
    $cc = $script:Maint.Com
    $Uid = ([string]$Uid).Trim().ToUpper()
    if ($Uid.Length -ne 24) { return [pscustomobject]@{ ok = $false; error = 'uid must be 24 hex characters'; state = $cc.State } }

    $ok = $false
    try { $ok = [bool](Open-CanSession $cc $Uid $Sid) }
    catch {
        if ($null -ne $script:Maint.Com) { Set-CanFenced $script:Maint.Com ('session exception: ' + $_.Exception.Message) }
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message; state = (Get-MaintStateName) }
    }
    Add-MaintLog ('session ' + $(if ($ok) { 'open' } else { 'refused' }) + ' uid ' + $Uid + ' sid ' + $Sid +
                  $(if ($ok) { '' } else { ' - ' + $cc.LastError })) | Out-Null
    return [pscustomobject]@{ ok = $ok; state = $cc.State; uid = $Uid; sid = $cc.Sid
                              generation = $cc.Generation; error = $cc.LastError }
}

function Invoke-MaintIdentify {
    # "Doctor lookup, before the lease" (the page calls it before /acquire).
    #
    #  Honest limitation: the doctor answers per FLOOR (0x7E0 -> 'N' floor ver flags ...), and nothing in the
    #  V3.3 protocol carries the UID on the bus - the UID only exists inside the session the node refuses
    #  (see work\CAN_UID_SESSION_FAILURE_AUDIT.md). A UID therefore cannot be resolved to a floor over CAN.
    #  Identify asks the floor the operator typed, and says so instead of inventing an answer.
    param([string]$Uid, $Floor = $null)

    if (Test-MaintActive) {
        return [pscustomobject]@{ ok = $false; needFloor = $false
            error = 'identify must run before acquiring - discovery is suspended while maintenance holds the bus' }
    }
    $Uid = ([string]$Uid).Trim().ToUpper()
    if ($Uid.Length -ne 24) { return [pscustomobject]@{ ok = $false; error = 'uid must be 24 hex characters' } }
    if ($null -eq $Floor) {
        return [pscustomobject]@{ ok = $false; needFloor = $true; uid = $Uid; uidVerifiable = $false
            error = 'the node never reports its UID over CAN, so a UID cannot be resolved to a floor. ' +
                    'Send the floor the node is installed at (the doctor answer then confirms the physical node).' }
    }
    $fl = [int]$Floor
    if ($fl -lt 0 -or $fl -gt 63) { return [pscustomobject]@{ ok = $false; error = 'floor must be 0..63'; floor = $fl } }

    $scan = Get-Command Invoke-DoctorScan -ErrorAction SilentlyContinue
    if ($null -eq $scan) {
        return [pscustomobject]@{ ok = $false; floor = $fl; error = 'no discovery path in this host (server only)' }
    }
    $r = Invoke-DoctorScan -floors 1 -from $fl -repeat 2 -ms 400
    if (-not $r.ok) { return [pscustomobject]@{ ok = $false; floor = $fl; error = $r.error } }
    $row = @($r.rows)[0]
    if ($null -eq $row -or $null -eq $row.best) {
        return [pscustomobject]@{ ok = $false; floor = $fl; error = ('no node answered at floor ' + $fl) }
    }
    return [pscustomobject]@{ ok = $true; floor = $fl; uid = $Uid; uidVerifiable = $false
                              node = $row.best
                              note = 'the answer identifies the node at this floor; the UID is confirmed over the session, not here' }
}

function Get-MaintStateName {
    if ($null -eq $script:Maint.Com) { return 'Normal' }
    if ($script:Maint.Com.Fenced) { return 'Failed' }
    return $script:Maint.Com.State
}

function Get-MaintCount {
    # Count the items of a value that may be a List, an array, a single object, or $null.
    #
    #  Written as an explicit loop on purpose: '@($pscustomobject.property).Count' raises
    #  "Argument types do not match" in this host when that property holds a generic List - the same oddity
    #  that made the first smoke script fail, and it looked exactly like a dead socket from the outside.
    param($Value)
    if ($null -eq $Value) { return 0 }
    $n = 0
    foreach ($i in $Value) { $n++ }
    return $n
}

function Resolve-MaintObjects {
    # Exact (kind,index) pairing. Select-PackObjects filters kinds and indices independently, which for a
    # multi-object selection would send the cross product - so the pairs are matched here, one by one.
    param($Wanted = @(), [string]$PackPath = '')

    $path = $PackPath
    if (-not $path) { $path = $script:Maint.PackPath }
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ ok = $false; sel = @(); missing = @()
            error = ('no pack file at ' + $path + ' - build one with work\phase2\pack-select.ps1') }
    }
    try { $all = @(Read-PackObjects -Path $path) }
    catch { return [pscustomobject]@{ ok = $false; sel = @(); missing = @()
            error = ('pack unreadable: ' + $_.Exception.Message) } }

    $sel = New-Object 'System.Collections.Generic.List[object]'
    $missing = New-Object 'System.Collections.Generic.List[string]'
    $seen = @{}
    foreach ($w in @($Wanted)) {
        if ($null -eq $w) { continue }
        $k = [int]$w.kind
        $i = [int]$w.index
        $key = ($k.ToString() + '/' + $i.ToString())
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $hit = $null
        foreach ($o in $all) { if ([int]$o.kind -eq $k -and [int]$o.index -eq $i) { $hit = $o; break } }
        if ($null -ne $hit) { $sel.Add($hit) } else { $missing.Add($key) }
    }
    return [pscustomobject]@{ ok = ($missing.Count -eq 0); sel = $sel; missing = $missing; pack = $path }
}

function Invoke-MaintUpload {
    param($Objects = @(), [string]$PackPath = '', [switch]$StopOnError)

    $why = Test-MaintReady
    if ($why) { return [pscustomobject]@{ ok = $false; error = $why; results = @(); state = (Get-MaintStateName) } }
    $cc = $script:Maint.Com
    if ($cc.State -ne 'Session' -and $cc.State -ne 'Uploading') {
        return [pscustomobject]@{ ok = $false; results = @(); state = $cc.State
                                  error = ('upload refused: state ' + $cc.State + ' - no open session') }
    }
    if (@($Objects).Count -eq 0) {
        return [pscustomobject]@{ ok = $false; results = @(); state = $cc.State
                                  error = 'no objects selected - the whole pack is never sent implicitly' }
    }

    $res = Resolve-MaintObjects -Wanted $Objects -PackPath $PackPath
    if ((Get-MaintCount $res.sel) -eq 0) {
        return [pscustomobject]@{ ok = $false; results = @(); state = $cc.State; pack = $res.pack
                                  error = $res.error; missing = @($res.missing) }
    }

    $results = New-Object 'System.Collections.Generic.List[object]'
    foreach ($o in $res.sel) {
        $r = $null
        try { $r = Send-CanObject $cc $o.kind $o.data }
        catch {
            Set-CanFenced $cc ('upload exception: ' + $_.Exception.Message)
            $results.Add([pscustomobject]@{ kind = $o.kind; index = $o.index; name = $o.name; len = $o.len
                                            committed = $false; error = $_.Exception.Message })
            break
        }
        $results.Add([pscustomobject]@{ kind = $o.kind; index = $o.index; name = $o.name; len = $o.len
                                        committed = [bool]$r.committed; crc = $r.crc; frames = $r.frames
                                        error = $r.error })
        Add-MaintLog ('object ' + $o.name + '/' + $o.index + ' (' + $o.len + ' B) -> ' +
                      $(if ($r.committed) { 'committed' } else { 'FAILED: ' + $r.error })) | Out-Null
        if (-not $r.committed -and $StopOnError) { break }
        # A lost socket or a fence ends the loop: continuing would send into a connection nobody owns.
        if (-not $script:Maint.Open -or $cc.Fenced) { break }
    }

    $allOk = $true
    foreach ($x in $results) { if (-not $x.committed) { $allOk = $false } }
    if ($results.Count -ne (Get-MaintCount $res.sel)) { $allOk = $false }
    # NB: the lists are returned as they are. '@($listProperty)' raises "Argument types do not match" in this
    # host, and ConvertTo-Json serialises a List as a JSON array without any help.
    return [pscustomobject]@{ ok = $allOk; results = $results; state = $cc.State; pack = $res.pack
                              missing = $res.missing; fenced = $cc.Fenced
                              error = $(if ($allOk) { '' } elseif ($cc.Fenced) { $cc.FenceReason }
                                        elseif ((Get-MaintCount $res.missing) -gt 0) { 'objects missing from the pack' }
                                        else { 'one or more objects were not committed' }) }
}

function Invoke-MaintApply {
    param([int]$Mode = 1)

    $why = Test-MaintReady
    if ($why) { return [pscustomobject]@{ ok = $false; error = $why; state = (Get-MaintStateName) } }
    $cc = $script:Maint.Com
    $ok = $false
    try { $ok = [bool](Invoke-CanApply $cc $Mode) }
    catch {
        Set-CanFenced $cc ('apply exception: ' + $_.Exception.Message)
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message; state = (Get-MaintStateName) }
    }
    Add-MaintLog ('APPLY mode ' + $Mode + ' -> ' + $(if ($ok) { 'acknowledged' } else { $cc.LastError })) | Out-Null
    return [pscustomobject]@{ ok = $ok; mode = $Mode; state = $cc.State; error = $cc.LastError }
}

function Invoke-MaintState {
    $cc = $script:Maint.Com
    $log = @()
    $n = $script:Maint.Log.Count
    $from = [math]::Max(0, $n - 60)
    for ($i = $from; $i -lt $n; $i++) { $log += $script:Maint.Log[$i] }

    return [pscustomobject]@{
        ok             = $true
        state          = (Get-MaintStateName)
        instance       = $script:Maint.Instance
        fenced         = $(if ($null -ne $cc) { [bool]$cc.Fenced } else { $false })
        fenceReason    = $(if ($null -ne $cc) { $cc.FenceReason } else { '' })
        lastError      = $(if ($null -ne $cc) { $cc.LastError } else { $script:Maint.LastError })
        uid            = $(if ($null -ne $cc) { $cc.Uid } else { '' })
        sid            = $(if ($null -ne $cc) { $cc.Sid } else { 0 })
        generation     = $(if ($null -ne $cc) { $cc.Generation } else { 0 })
        doctorDisabled = $script:Maint.Hold
        lease          = (Get-MaintLeaseInfo)
        transport      = (Get-MaintTransportInfo)
        sent           = $(if ($null -ne $cc) { $cc.Sent.Count } else { 0 })
        blocked        = $(if ($null -ne $cc) { $cc.Blocked.Count } else { 0 })
        history        = $(if ($null -ne $cc) { $cc.History } else { @() })
        log            = $log
        batch          = (Get-MaintBatchSummary)
    }
}

# ---------------------------------------------------------------------------------------------------
#  Batch engine
#
#  The server is single-threaded: a 13-node batch cannot run inside one HTTP request, and a background
#  thread would own a second manager. So the batch is a state machine that each /batch/state poll advances
#  by a bounded slice (Invoke-MaintPump). Everything it does goes through the same manager, the same
#  transport and the same per-node transaction as maint-single.html - there is no second code path.
# ---------------------------------------------------------------------------------------------------
function Get-MaintBatchSummary {
    $b = $script:Maint.Batch
    if ($null -eq $b) { return $null }
    $nodes = @()
    foreach ($n in $b.nodes) {
        $nodes += [pscustomobject]@{
            uid     = $n.uid
            floor   = $n.floor
            state   = $n.state
            error   = $n.error
            objects = @($n.objects | ForEach-Object {
                [pscustomobject]@{ kind = $_.kind; index = $_.index; committed = [bool]$_.committed; error = $_.error }
            })
        }
    }
    return [pscustomobject]@{ id = $b.id; state = $b.state; policy = $b.policy; cursor = $b.cursor
                              count = $b.nodes.Count; started = $b.started; finished = $b.finished
                              error = $b.error; nodes = $nodes }
}

function Start-MaintBatch {
    param($Nodes = @(), $Objects = @(), [string]$Policy = 'continue', [string]$PackPath = '')

    if ($null -ne $script:Maint.Batch -and $script:Maint.Batch.state -eq 'running') {
        return [pscustomobject]@{ ok = $false; error = 'a batch is already running'; batchId = $script:Maint.Batch.id }
    }
    if (@($Nodes).Count -eq 0) { return [pscustomobject]@{ ok = $false; error = 'no nodes in the batch' } }
    if (@($Objects).Count -eq 0) { return [pscustomobject]@{ ok = $false; error = 'no objects selected' } }

    $res = Resolve-MaintObjects -Wanted $Objects -PackPath $PackPath
    if ((Get-MaintCount $res.sel) -eq 0) {
        return [pscustomobject]@{ ok = $false; error = $res.error; missing = @($res.missing) }
    }

    $acc = Invoke-MaintAcquire
    if (-not $acc.ok) { return [pscustomobject]@{ ok = $false; error = $acc.error; owner = $acc.owner } }

    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($nd in @($Nodes)) {
        $uid = ([string]$nd.uid).Trim().ToUpper()
        if ($uid.Length -ne 24) { continue }
        $objs = New-Object 'System.Collections.Generic.List[object]'
        foreach ($o in $res.sel) {
            $objs.Add([pscustomobject]@{ kind = $o.kind; index = $o.index; data = $o.data; committed = $false; error = '' })
        }
        $list.Add([pscustomobject]@{ uid = $uid; floor = $null; state = 'pending'; error = ''
                                     objects = $objs; sid = 0 })
    }
    if ($list.Count -eq 0) {
        $null = Invoke-MaintRelease -Why 'batch rejected'
        return [pscustomobject]@{ ok = $false; error = 'no valid UID in the batch (24 hex characters each)' }
    }

    $script:Maint.Batch = [pscustomobject]@{
        id       = ('b' + (Get-Date).ToString('yyMMddHHmmss') + '-' + (Get-Random -Minimum 1000 -Maximum 9999))
        state    = 'running'
        policy   = $(if ($Policy -eq 'stop') { 'stop' } else { 'continue' })
        nodes    = $list
        cursor   = 0
        started  = (Get-Date).ToString('HH:mm:ss')
        finished = ''
        error    = ''
        pack     = $res.pack
    }
    Add-MaintLog ('batch ' + $script:Maint.Batch.id + ' started: ' + $list.Count + ' node(s), ' +
                  (Get-MaintCount $res.sel) + ' object(s), policy ' + $script:Maint.Batch.policy) | Out-Null
    return [pscustomobject]@{ ok = $true; batchId = $script:Maint.Batch.id; count = $list.Count
                              objects = (Get-MaintCount $res.sel); pack = $res.pack }
}

function Set-MaintNodeFailed {
    param($Node, [string]$Why)
    $Node.state = 'failed'
    $Node.error = $Why
    $cc = $script:Maint.Com
    if ($null -ne $cc -and -not $cc.Fenced) {
        # A node that died mid-session leaves the manager in Session/Uploading, and the next node must be
        # able to reach Identifying. Failed is the only state both of them can leave.
        if ($cc.State -eq 'Session' -or $cc.State -eq 'Uploading' -or $cc.State -eq 'Applying') {
            Set-CanState $cc 'Failed' ('node ' + $Node.uid + ' failed') | Out-Null
        }
    }
    Add-MaintLog ('node ' + $Node.uid + ' FAILED: ' + $Why) | Out-Null
}

function Stop-MaintBatch {
    param([string]$State, [string]$Why = '')
    $b = $script:Maint.Batch
    if ($null -eq $b -or $b.state -ne 'running') { return }
    $b.state    = $State
    $b.error    = $Why
    $b.finished = (Get-Date).ToString('HH:mm:ss')
    foreach ($n in $b.nodes) { if ($n.state -eq 'pending') { $n.state = 'skipped' } }
    # A finished batch never leaves the bus held: close the transport, then release the lease.
    $rel = Invoke-MaintRelease -Why ('batch ' + $State)
    Add-MaintLog ('batch ' + $b.id + ' ' + $State + $(if ($Why) { ': ' + $Why } else { '' }) +
                  $(if ($rel.ok) { ' (bus released)' } else { ' (RELEASE FAILED: ' + $rel.error + ')' })) | Out-Null
}

function Invoke-MaintPump {
    # One bounded slice of work. Called by GET /api/maint/batch/state, so the page's poll is what advances
    # the batch. Never runs longer than the budget: the server must stay answerable for /api/maint/state.
    param([int]$BudgetMs = 1400)

    $b = $script:Maint.Batch
    if ($null -eq $b -or $b.state -ne 'running') { return }
    $deadline = (Get-Date).AddMilliseconds($BudgetMs)

    while ($b.state -eq 'running' -and (Get-Date) -lt $deadline) {

        if ($b.cursor -ge $b.nodes.Count) { Stop-MaintBatch 'completed' ''; return }
        $node = $b.nodes[$b.cursor]
        if ($node.state -eq 'completed' -or $node.state -eq 'skipped') { $b.cursor++; continue }

        # ownership must still be real before every step, not just at the start
        if (Test-MaintReady) {
            $acc = Invoke-MaintAcquire
            if (-not $acc.ok) { Stop-MaintBatch 'failed' ('lease/transport lost: ' + $acc.error); return }
        }
        $cc = $script:Maint.Com

        if ($node.state -eq 'pending') {
            $r = Invoke-MaintSession -Uid $node.uid -Sid (($b.cursor % 127) + 1)
            if (-not $r.ok) {
                Set-MaintNodeFailed $node $r.error
                if ($b.policy -eq 'stop') { Stop-MaintBatch 'failed' ('node failed: ' + $node.error); return }
                $b.cursor++
                continue
            }
            $node.state = 'session'
            continue
        }

        if ($node.state -eq 'session') {
            $obj = $null
            foreach ($o in $node.objects) { if (-not $o.committed) { $obj = $o; break } }
            if ($null -eq $obj) { $node.state = 'apply'; continue }
            $r = $null
            try { $r = Send-CanObject $cc $obj.kind $obj.data }
            catch {
                Set-CanFenced $cc ('upload exception: ' + $_.Exception.Message)
                $r = $null
            }
            if ($null -eq $r -or -not $r.committed) {
                $obj.error = $(if ($null -eq $r) { $cc.FenceReason } else { [string]$r.error })
                Set-MaintNodeFailed $node ('object ' + $obj.kind + '/' + $obj.index + ': ' + $obj.error)
                if ($b.policy -eq 'stop') { Stop-MaintBatch 'failed' ('node failed: ' + $node.error); return }
                $b.cursor++
                continue
            }
            $obj.committed = $true
            Add-MaintLog ('node ' + $node.uid + ' object ' + $obj.kind + '/' + $obj.index + ' committed') | Out-Null
            continue
        }

        if ($node.state -eq 'apply') {
            $r = Invoke-MaintApply -Mode 1
            if (-not $r.ok) {
                Set-MaintNodeFailed $node ('APPLY: ' + $r.error)
                if ($b.policy -eq 'stop') { Stop-MaintBatch 'failed' ('node failed: ' + $node.error); return }
                $b.cursor++
                continue
            }
            $node.state = 'completed'
            Add-MaintLog ('node ' + $node.uid + ' completed (session + objects + APPLY)') | Out-Null
            $b.cursor++
            continue
        }

        # unknown state: never spin on it
        Set-MaintNodeFailed $node ('internal: node state ' + $node.state)
        $b.cursor++
    }
}

function Invoke-MaintBatchRetry {
    param([string]$BatchId = '')

    $b = $script:Maint.Batch
    if ($null -eq $b) { return [pscustomobject]@{ ok = $false; error = 'no batch to retry' } }
    if ($BatchId -and $BatchId -ne $b.id) { return [pscustomobject]@{ ok = $false; error = ('unknown batch ' + $BatchId) } }
    if ($b.state -eq 'running') { return [pscustomobject]@{ ok = $false; error = 'the batch is still running' } }

    # Committed objects stay committed: a retry re-sends only what was not acknowledged.
    $any = $false
    foreach ($n in $b.nodes) {
        if ($n.state -ne 'completed') {
            $n.state = 'pending'
            $n.error = ''
            $any = $true
        }
    }
    if (-not $any) { return [pscustomobject]@{ ok = $false; error = 'every node completed - nothing to retry' } }

    $acc = Invoke-MaintAcquire
    if (-not $acc.ok) { return [pscustomobject]@{ ok = $false; error = $acc.error; owner = $acc.owner } }

    $b.cursor   = 0
    $b.state    = 'running'
    $b.error    = ''
    $b.finished = ''
    Add-MaintLog ('batch ' + $b.id + ' retry: failed/skipped nodes reset, committed objects kept') | Out-Null
    return [pscustomobject]@{ ok = $true; batchId = $b.id; state = 'running' }
}

# ---------------------------------------------------------------------------------------------------
#  Routing
#
#  Invoke-MaintRoute is the single hook the server's Invoke-Route calls: '/maint/single', '/maint/batch'
#  and every '/api/maint/*'. It returns $true when it answered, so the server's own switch is untouched.
# ---------------------------------------------------------------------------------------------------
function ConvertFrom-MaintBody {
    param([string]$Text)
    if (-not $Text) { return $null }
    try { return ($Text | ConvertFrom-Json) } catch { return $null }
}

function Get-MaintPage {
    param([string]$Name)
    $p = Join-Path $script:MaintRoot ('phase2\' + $Name)
    if (-not (Test-Path -LiteralPath $p)) {
        return ('<html><body><h3>' + $Name + ' is missing</h3><p>Expected at ' + $p + '</p></body></html>')
    }
    return [System.IO.File]::ReadAllText($p)
}

function Get-MaintQueryValue([string]$Query, [string]$Name) {
    if (-not $Query) { return '' }
    foreach ($kv in ($Query -split '&')) {
        $i = $kv.IndexOf('=')
        if ($i -lt 1) { continue }
        if ($kv.Substring(0, $i) -eq $Name) { return [Uri]::UnescapeDataString($kv.Substring($i + 1)) }
    }
    return ''
}

function Invoke-MaintApi {
    param([string]$Api, [string]$Query = '', $Body = $null)

    $pack = Get-MaintQueryValue $Query 'pack'
    $objects = @()
    if ($null -ne $Body -and $null -ne $Body.objects) { $objects = @($Body.objects) }

    try {
        switch ($Api) {
            'acquire' { return (Invoke-MaintAcquire) }
            'state'   { return (Invoke-MaintState) }
            'identify' {
                $floor = $null
                if ($null -ne $Body -and $null -ne $Body.floor -and "$($Body.floor)" -ne '') { $floor = [int]$Body.floor }
                $uid = $(if ($null -ne $Body) { [string]$Body.uid } else { '' })
                return (Invoke-MaintIdentify -Uid $uid -Floor $floor)
            }
            'session' {
                $uid = $(if ($null -ne $Body) { [string]$Body.uid } else { '' })
                $sid = 1
                if ($null -ne $Body -and $null -ne $Body.sid) { $sid = [int]$Body.sid }
                return (Invoke-MaintSession -Uid $uid -Sid $sid)
            }
            'upload' { return (Invoke-MaintUpload -Objects $objects -PackPath $pack) }
            'apply' {
                $mode = 1
                if ($null -ne $Body -and $null -ne $Body.mode) { $mode = [int]$Body.mode }
                return (Invoke-MaintApply -Mode $mode)
            }
            'release' { return (Invoke-MaintRelease) }
            'abort'   { return (Invoke-MaintAbort) }
            'batch/start' {
                $policy = $(if ($null -ne $Body) { [string]$Body.policy } else { 'continue' })
                $nodes  = $(if ($null -ne $Body -and $null -ne $Body.nodes) { @($Body.nodes) } else { @() })
                return (Start-MaintBatch -Nodes $nodes -Objects $objects -Policy $policy -PackPath $pack)
            }
            'batch/state' {
                $id = Get-MaintQueryValue $Query 'batchId'
                $b = $script:Maint.Batch
                if ($id -and ($null -eq $b -or $b.id -ne $id)) {
                    return [pscustomobject]@{ ok = $false; error = ('unknown batch ' + $id); state = 'unknown' }
                }
                # the poll is what advances the batch: one bounded slice per request
                Invoke-MaintPump -BudgetMs 1400
                $sum = Get-MaintBatchSummary
                if ($null -eq $sum) { return [pscustomobject]@{ ok = $false; error = 'no batch'; state = 'none' } }
                return $sum
            }
            'batch/retry' {
                $id = $(if ($null -ne $Body) { [string]$Body.batchId } else { '' })
                return (Invoke-MaintBatchRetry -BatchId $id)
            }
            default { return [pscustomobject]@{ ok = $false; error = ('unknown maintenance route /api/maint/' + $Api) } }
        }
    } catch {
        Add-MaintLog ('route ' + $Api + ' threw: ' + $_.Exception.Message) | Out-Null
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message; state = (Get-MaintStateName) }
    }
}

function Invoke-MaintRoute {
    param($Stream, [string]$Path, [string]$Query = '')

    if ($Path -eq '/maint/single') {
        Send-Text $Stream '200 OK' 'text/html; charset=utf-8' (Get-MaintPage 'maint-single.html')
        return $true
    }
    if ($Path -eq '/maint/batch') {
        Send-Text $Stream '200 OK' 'text/html; charset=utf-8' (Get-MaintPage 'maint-batch.html')
        return $true
    }
    if (-not $Path.StartsWith('/api/maint/')) { return $false }

    $api  = $Path.Substring('/api/maint/'.Length)
    $body = $null
    if ($script:LastMethod -eq 'POST') { $body = ConvertFrom-MaintBody $script:LastBody }
    $r = Invoke-MaintApi -Api $api -Query $Query -Body $body
    Send-Json $Stream $r
    return $true
}










