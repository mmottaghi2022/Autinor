#
#  run-phase3.ps1 -- Phase 3 tests: transport ownership, background suspension, batch engine.
#
#      powershell -NoProfile -ExecutionPolicy Bypass -File work\phase3\tests\run-phase3.ps1
#
#  Tests 22-31. No hardware, no dongle, no CAN transmission outside this process: the "wire" is a compiled
#  .NET object (FakeDongle below) with real Available/Read/Write/Close methods, so the module talks to it
#  exactly as it talks to a NetworkStream. That is deliberate - the previous version of this file stood in for
#  the socket with PowerShell scripted hooks, and invoking those failed in this host with "Argument types do
#  not match" before the hook body ran, which made the suite unusable. Real methods: no binding step to fail.
#
#  The node behind the fake wire is a faithful transcription of the rules Phase 2 verified against
#  firmware_2/app/proto.c (TARGET tag/gen, UID halves -> ACCEPT, BEGIN needs SES_OPEN, END needs the sid,
#  DATA acked every 16 frames, APPLY after commit) - see work/phase2/tests/mock-can.ps1, which this mirrors.
#
#  STATUS: 10 / 10 green (tests 22-31), verified in the Phase 3 acceptance review.
#
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent $here)
. (Join-Path $root 'phase3\maint-server.ps1')

$UID = '92B947543138350141323433'

$script:Pass = 0
$script:Fail = 0
$script:Failed = New-Object 'System.Collections.Generic.List[string]'

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        Reset-MaintState
        & $Body
        $script:Pass++
        Write-Host ('PASS  ' + $Name)
    } catch {
        $script:Fail++
        $where = ''
        $st = $_.ScriptStackTrace
        if ($st) { $where = '  @' + (@($st -split "`n")[0]).Trim() }
        $script:Failed.Add($Name + ' :: ' + $_.Exception.Message + $where)
        Write-Host ('FAIL  ' + $Name + '  -> ' + $_.Exception.Message + $where)
    }
}
function Assert-True {
    param([bool]$Cond, [string]$Msg = 'assertion failed')
    if (-not $Cond) { throw $Msg }
}
function Assert-Equal {
    param($Expected, $Actual, [string]$Msg = '')
    if ("$Expected" -ne "$Actual") { throw ("expected '" + $Expected + "', got '" + $Actual + "' " + $Msg) }
}
function New-TempDir {
    $d = Join-Path ([System.IO.Path]::GetTempPath()) ('canp3_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $d -Force
    return $d
}
function New-ObjBytes {
    param([int]$Len, [int]$Index)
    $b = New-Object 'byte[]' $Len
    for ($i = 0; $i -lt $Len; $i++) { $b[$i] = [byte](($i * 5 + 1) -band 0xFF) }
    if ($Len -ge 5) { $b[4] = [byte]($Index -band 0xFF) }      # proto.c: the object index travels in byte 4
    return $b
}

# ---------------------------------------------------------------------------------------------------
#  The fake wire: a compiled .NET object with the same four members a real NetworkStream offers
#  (Available, Read, Write, Close) plus a node that answers the V3.3 rules. Nothing scripted is invoked.
# ---------------------------------------------------------------------------------------------------
if (-not ('FakeDongle' -as [type])) {

    $cs = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

public class FakeDongle {

    // ---- the wire ----
    private readonly List<byte> _rx = new List<byte>();
    private readonly List<string> _written = new List<string>();
    public bool FailWrite;      // Write throws  -> transport loss on transmit
    public bool FailRead;       // Available/Read throw -> transport loss on receive
    public bool FailClose;      // Close throws -> closure cannot be confirmed
    public bool NoNode;         // the wire works, but no node ever answers
    public bool Closed;

    public int Available {
        get {
            if (FailRead) { throw new IOException("read failed: the connection is dead"); }
            return _rx.Count;
        }
    }

    public int Read(byte[] buf, int off, int len) {
        if (FailRead) { throw new IOException("read failed: the connection is dead"); }
        int k = Math.Min(len, _rx.Count);
        for (int i = 0; i < k; i++) { buf[off + i] = _rx[i]; }
        if (k > 0) { _rx.RemoveRange(0, k); }
        return k;
    }

    public void Write(byte[] buf, int off, int len) {
        if (FailWrite) { throw new IOException("write failed: the connection is dead"); }
        string text = Encoding.ASCII.GetString(buf, off, len);
        foreach (string piece in text.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries)) {
            _written.Add(piece);
            if (NoNode) { continue; }
            Handle(piece.Trim());
        }
    }

    public void Close() {
        if (FailClose) { throw new IOException("close failed: the socket refused to close"); }
        Closed = true;
    }

    // ---- observation (what the tests assert on) ----
    public int WrittenCount { get { return _written.Count; } }
    public string WrittenAt(int i) { return _written[i]; }

    public int CountOp(int op) {
        int n = 0;
        foreach (string line in _written) {
            if (line.Length >= 5 && line[0] == 't') {
                int id = Convert.ToInt32(line.Substring(1, 3), 16);
                if (id != 0x2A0) { continue; }
                string hex = line.Substring(5);
                if (hex.Length >= 2 && Convert.ToInt32(hex.Substring(0, 2), 16) == op) { n++; }
            }
        }
        return n;
    }

    public string WrittenHex(int i) {
        string line = _written[i];
        return line.Length > 5 ? line.Substring(5) : "";
    }
'@

    $cs += @'

    // ---- the node: V3.3 rules, transcribed from proto.c (mirrors work\phase2\tests\mock-can.ps1) ----
    public string Uid = "";
    public int StoredGen;
    public bool UidReject;
    public int CommittedCount;
    public int Applied = -1;
    public int SessionId;

    private int _gen;
    private bool _open;
    private bool _haveLow, _haveHigh;
    private string _low = "", _high = "";
    private int _kind = -1, _len, _uploaded, _dataCount;

    private void Answer(byte[] data) {
        StringBuilder sb = new StringBuilder();
        sb.Append("t2A1");
        sb.Append(data.Length.ToString());
        foreach (byte b in data) { sb.Append(b.ToString("X2")); }
        sb.Append('\r');
        _rx.AddRange(Encoding.ASCII.GetBytes(sb.ToString()));
    }

    private static bool Newer(int n, int o) {
        int d = (n - o) & 0xFFFF;                       // gen.h: window 1..32767, 0 = replay
        return d != 0 && d < 0x8000;
    }

    private static string Hex(byte[] d, int from, int count) {
        StringBuilder sb = new StringBuilder();
        for (int i = from; i < from + count; i++) { sb.Append(d[i].ToString("X2")); }
        return sb.ToString();
    }

    private void CompleteUid() {
        string full = (_low + _high).ToUpperInvariant();
        if (UidReject || full != Uid.ToUpperInvariant()) {
            Answer(new byte[] { 0x8B, 0x02 });                       // SES_UID_BAD
            _haveLow = false; _haveHigh = false;
            return;
        }
        _open = true;
        StoredGen = _gen;
        Answer(new byte[] { 0x8B, 0x00 });                           // SES_ACCEPT
    }

    private void Handle(string line) {
        if (line.Length < 6) { return; }
        if (line[0] != 't' && line[0] != 'T') { return; }
        int id;
        try { id = Convert.ToInt32(line.Substring(1, 3), 16); } catch { return; }
        if (id != 0x2A0) { return; }
        int dlc;
        try { dlc = Convert.ToInt32(line.Substring(4, 1), 16); } catch { return; }
        string hex = line.Substring(5);
        if (dlc < 1 || hex.Length < dlc * 2) { return; }
        byte[] d = new byte[dlc];
        for (int i = 0; i < dlc; i++) { d[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16); }

        switch (d[0]) {
            case 0x01:                                               // PING -> IDENT
                Answer(new byte[] { 0x02, 0x00, 0x01, 0x03, 0x03, 0x00, 0x00, 0x00 });
                return;
            case 0x0B:                                               // TARGET: 0B tag[4] sid|op<<7 gen[2]
                if (dlc < 8) { return; }
                if (Hex(d, 1, 4) != Uid.Substring(0, 8).ToUpperInvariant()) { return; }   // wrong tag: silence
                int sid = d[5] & 0x7F;
                if (sid == 0) { Answer(new byte[] { 0x8B, 0x05 }); return; }
                int gen = d[6] | (d[7] << 8);
                if (!Newer(gen, StoredGen)) { Answer(new byte[] { 0x8B, 0x03 }); return; }
                SessionId = sid; _gen = gen; _open = false;
                _haveLow = false; _haveHigh = false; _low = ""; _high = "";
                Answer(new byte[] { 0x8B, 0x01 });                    // SES_UID: send the halves now
                return;
            case 0x0C:                                               // UID_LO
                if (dlc < 8) { return; }
                if ((d[7] & 0x7F) != SessionId) { return; }           // wrong sid: silence, like the node
                _low = Hex(d, 1, 6); _haveLow = true;
                if (_haveLow && _haveHigh) { CompleteUid(); }
                return;
            case 0x0D:                                               // UID_HI
                if (dlc < 8) { return; }
                if ((d[7] & 0x7F) != SessionId) { return; }
                _high = Hex(d, 1, 6); _haveHigh = true;
                if (_haveLow && _haveHigh) { CompleteUid(); }
                return;
'@

    $cs += @'
            case 0x02:                                               // BEGIN
                if (!_open) { Answer(new byte[] { 0x01, 0x0A }); return; }     // NAK 10: no session
                _kind = d[1]; _len = d[2] | (d[3] << 8); _uploaded = 0; _dataCount = 0;
                Answer(new byte[] { 0x00, 0x00 });
                return;
            case 0x08:                                               // BEGIN2 (32-bit length)
                if (!_open) { Answer(new byte[] { 0x01, 0x0A }); return; }
                _kind = d[1];
                _len = d[2] | (d[3] << 8) | (d[4] << 16) | (d[5] << 24);
                _uploaded = 0; _dataCount = 0;
                Answer(new byte[] { 0x00, 0x00 });
                return;
            case 0x03:                                               // DATA (6 bytes per frame)
                if (!_open) { Answer(new byte[] { 0x01, 0x0A }); return; }
                if (_kind < 0) { Answer(new byte[] { 0x01, 0x07 }); return; }  // NAK 7: no transfer
                if (_uploaded < _len) { _uploaded += 6; }
                _dataCount++;
                if ((_dataCount % 16) == 0) {
                    Answer(new byte[] { 0x00, (byte)((_uploaded / 6) & 0xFF) }); // ack: next expected seq
                }
                return;
            case 0x04:                                               // END: the sid lives in d[6]
                if (dlc < 7) { return; }
                if (d[6] == 0 || d[6] != SessionId) { Answer(new byte[] { 0x01, 0x0B }); return; }
                if (_kind < 0) { Answer(new byte[] { 0x01, 0x07 }); return; }
                CommittedCount++;
                _kind = -1;
                Answer(new byte[] { 0x00, 0x00 });
                return;
            case 0x05:                                               // APPLY
                Applied = dlc > 2 ? d[2] : 0;
                Answer(new byte[] { 0x00, 0x00 });
                return;
            case 0x07:                                               // ABORT (sid in d[1])
                _open = false; _kind = -1;
                Answer(new byte[] { 0x00, 0x00 });
                return;
        }
    }
}
'@

    Add-Type -TypeDefinition $cs -Language CSharp
}

# ---------------------------------------------------------------------------------------------------
#  Harness: a fresh lease directory, a fresh fake wire, and the module state reset between tests.
# ---------------------------------------------------------------------------------------------------
function Reset-MaintState {
    $script:Maint.Com      = $null
    $script:Maint.Hold     = $false
    $script:Maint.Open     = $false
    $script:Maint.Verified = $false
    $script:Maint.Lost     = ''
    $script:Maint.Partial  = ''
    $script:Maint.Batch    = $null
    $script:Maint.Instance = ''
    $script:Maint.LastError = ''
    $script:Maint.Token     = ''
    $script:Maint.WriteHook = $null
    $script:Maint.ReadHook  = $null
    $script:Maint.CloseHook = $null
    if ($null -ne $script:Maint.Log) { $script:Maint.Log.Clear() }
    $script:CanBusyUntil = [datetime]::MinValue
}

function New-MaintHarness {
    param(
        [int]$StoredGen = 0,          # the node's stored generation: the host starts at 1, so 0 accepts it
        [switch]$FailOpen,
        [switch]$FailWrite,
        [switch]$FailRead,
        [switch]$FailClose,
        [switch]$NoNode
    )

    $dir = New-TempDir
    $d = New-Object FakeDongle
    $d.Uid          = $script:UID
    $d.StoredGen    = $StoredGen
    $d.NoNode       = [bool]$NoNode
    $d.FailWrite    = [bool]$FailWrite
    $d.FailRead     = [bool]$FailRead
    $d.FailClose    = [bool]$FailClose

    $script:MaintDongle   = $d
    $script:MaintFailOpen = [bool]$FailOpen
    $script:MaintOpenCalls = 0
    $script:Maint.LeaseDir = $dir

    # Only the OPENER is a hook, and it takes no arguments: the module calls it as & $hook, which works.
    # Write, Read and Close go straight to the compiled object's real methods.
    $script:Maint.OpenHook = {
        $script:MaintOpenCalls = $script:MaintOpenCalls + 1
        if ($script:MaintFailOpen) { return 'no dongle at 10.0.0.9:8090' }
        $script:Maint.Sock = $script:MaintDongle
        return $null
    }
    $script:Maint.CloseHook = $null
    $script:Maint.WriteHook = $null
    $script:Maint.ReadHook  = $null

    return [pscustomobject]@{ Dongle = $d; Dir = $dir }
}

function New-TestPack {
    param([string]$Dir)
    $p = Join-Path $Dir 'maint.pack'
    $items = @(
        [pscustomobject]@{ kind = 1; data = (New-ObjBytes 40 3) },     # FNT1 index 3
        [pscustomobject]@{ kind = 6; data = (New-ObjBytes 90 0) }      # BGD1 index 0
    )
    New-TestPackFile -Path $p -Items $items
    $script:Maint.PackPath = $p
    return $p
}

# ---------------------------------------------------------------------------------------------------
#  22 -- opening the transport fails: no lease left behind, background restored, not one byte written
# ---------------------------------------------------------------------------------------------------
Test-Case '22 acquire: transport-open failure releases the lease and restores background' {
    $h = New-MaintHarness -FailOpen
    $r = Invoke-MaintAcquire -Instance 'gui-test'
    Assert-True (-not $r.ok) 'acquire must fail when the connection cannot be opened'
    Assert-True ($r.error -match 'SLCAN connection refused') ('error was: ' + $r.error)
    Assert-True ($null -eq (Get-CANLeaseOwner $h.Dir 90)) 'the lease must be released after the failed open'
    Assert-True (-not $script:Maint.Hold) 'background activity must be restored'
    Assert-True ($script:CanBusyUntil -eq [datetime]::MinValue) 'CanBusyUntil must be cleared'
    Assert-Equal 'Normal' $script:Maint.Com.State
    Assert-Equal 0 $h.Dongle.WrittenCount 'nothing may reach the wire when the open failed'
}

# ---------------------------------------------------------------------------------------------------
#  23 -- the socket opens but cannot carry a frame: verification fails, so the acquire is undone
# ---------------------------------------------------------------------------------------------------
Test-Case '23 acquire: transport-verification failure closes, releases and restores' {
    $h = New-MaintHarness -FailWrite
    $r = Invoke-MaintAcquire -Instance 'gui-test'
    Assert-True (-not $r.ok) 'acquire must fail when the transport cannot carry a frame'
    Assert-True ($r.error -match 'transport not usable') ('error was: ' + $r.error)
    Assert-True ($null -eq (Get-CANLeaseOwner $h.Dir 90)) 'the lease must be released'
    Assert-True (-not $script:Maint.Hold) 'background activity must be restored'
    Assert-True (-not $script:Maint.Verified) 'the transport must not be marked verified'
    Assert-True $h.Dongle.Closed 'the connection must have been closed'
}

# ---------------------------------------------------------------------------------------------------
#  24 -- successful acquire and release, with the closure confirmed before the lease is released
# ---------------------------------------------------------------------------------------------------
Test-Case '24 acquire and release: verified transport, closure before lease release' {
    $h = New-MaintHarness
    $r = Invoke-MaintAcquire -Instance 'gui-test'
    Assert-True $r.ok ('acquire: ' + $r.error)
    Assert-Equal 'MaintReady' $script:Maint.Com.State
    Assert-True $script:Maint.Hold 'background must be suspended while held'
    Assert-True ($script:CanBusyUntil -gt (Get-Date).AddYears(50)) 'the server switch must be closed'
    Assert-True ($null -ne (Get-CANLeaseOwner $h.Dir 90)) 'the lease must be held'
    Assert-True ($h.Dongle.WrittenCount -ge 1) 'the verification PING must reach the wire'
    Assert-Equal 1 $h.Dongle.CountOp(0x01) 'exactly one PING during acquire'

    $rel = Invoke-MaintRelease
    Assert-True $rel.ok ('release: ' + $rel.error)
    Assert-Equal 'closed' $rel.transport 'the release must report a closed transport'
    Assert-True $h.Dongle.Closed 'the socket must be closed'
    Assert-True $rel.leaseReleased 'the lease must be released by us'
    Assert-True ($null -eq (Get-CANLeaseOwner $h.Dir 90)) 'the lease must be gone afterwards'
    Assert-True (-not $script:Maint.Hold) 'background activity must be restored'
    Assert-True ($script:CanBusyUntil -eq [datetime]::MinValue) 'the server switch must be reopened'
    Assert-Equal 'Normal' $script:Maint.Com.State
}

# ---------------------------------------------------------------------------------------------------
#  25 -- an unverified transport refuses every maintenance operation (nothing reaches the bus)
# ---------------------------------------------------------------------------------------------------
Test-Case '25 an unverified transport refuses session, upload and apply' {
    $h = New-MaintHarness
    $null = New-TestPack $h.Dir
    Assert-True (Invoke-MaintAcquire -Instance 'gui-test').ok 'acquire'

    $script:Maint.Verified = $false                    # what a connection that never answered looks like
    $s = Invoke-MaintSession -Uid $UID
    Assert-True (-not $s.ok) 'session must be refused'
    Assert-True ($s.error -match 'never verified') ('session error was: ' + $s.error)
    $u = Invoke-MaintUpload -Objects @([pscustomobject]@{ kind = 1; index = 3 })
    Assert-True (-not $u.ok) 'upload must be refused'
    Assert-True ($u.error -match 'never verified') ('upload error was: ' + $u.error)
    $a = Invoke-MaintApply
    Assert-True (-not $a.ok) 'apply must be refused'
    Assert-True ($a.error -match 'never verified') ('apply error was: ' + $a.error)
    Assert-Equal 0 $h.Dongle.CountOp(0x0B) 'no TARGET may be sent'
    Assert-Equal 0 $h.Dongle.CountOp(0x02) 'no BEGIN may be sent'
    Assert-Equal 0 $h.Dongle.CountOp(0x05) 'no APPLY may be sent'
}

# ---------------------------------------------------------------------------------------------------
#  26 -- transport loss during transfer: fenced, closed, and no silent reconnect
# ---------------------------------------------------------------------------------------------------
Test-Case '26 transport lost mid-transfer: fenced, closed, no reconnect attempted' {
    $h = New-MaintHarness
    $null = New-TestPack $h.Dir
    Assert-True (Invoke-MaintAcquire -Instance 'gui-test').ok 'acquire'
    Assert-True (Invoke-MaintSession -Uid $UID).ok 'session'
    $opensBefore = $script:MaintOpenCalls

    $h.Dongle.FailWrite = $true                        # the cable is pulled between two frames
    $u = Invoke-MaintUpload -Objects @([pscustomobject]@{ kind = 1; index = 3 })
    Assert-True (-not $u.ok) 'the upload must fail'

    $cc = $script:Maint.Com
    Assert-True $cc.Fenced ('the manager must be fenced, reason: ' + $cc.FenceReason)
    Assert-Equal 'Failed' $cc.State
    Assert-True (-not $script:Maint.Open) 'the transport must be marked closed'
    Assert-True ($script:Maint.Lost -match 'write failed') ('lost reason: ' + $script:Maint.Lost)

    $s = Invoke-MaintSession -Uid $UID
    Assert-True (-not $s.ok) 'a fenced manager must refuse the next session'
    Assert-Equal $opensBefore $script:MaintOpenCalls 'no reconnect may be attempted'
}

# ---------------------------------------------------------------------------------------------------
#  27 -- an unconfirmed closure refuses the release: hold and lease are kept
# ---------------------------------------------------------------------------------------------------
Test-Case '27 release refuses when the closure cannot be confirmed' {
    $h = New-MaintHarness -FailClose
    Assert-True (Invoke-MaintAcquire -Instance 'gui-test').ok 'acquire'
    $rel = Invoke-MaintRelease
    Assert-True (-not $rel.ok) 'the release must be refused'
    Assert-True ($rel.error -match 'closure not confirmed') ('error was: ' + $rel.error)
    Assert-True $script:Maint.Hold 'the hold must be kept'
    Assert-True ($null -ne (Get-CANLeaseOwner $h.Dir 90)) 'the lease must be kept: a live socket may not be handed on'
    Assert-True (-not $h.Dongle.Closed) 'the socket really did not close'
}

# ---------------------------------------------------------------------------------------------------
#  28 -- the physical fence: no hold, no byte. Suspension closes the doors and restoration reopens them.
# ---------------------------------------------------------------------------------------------------
Test-Case '28 no hold, no byte; suspension closed during and reopened after' {
    $h = New-MaintHarness
    Assert-True (Invoke-MaintAcquire -Instance 'gui-test').ok 'acquire'
    Assert-True (Test-MaintActive) 'maintenance counts as active'
    Assert-True ($script:CanBusyUntil -gt (Get-Date).AddYears(50)) 'the polling switch is closed while held'

    $before = $h.Dongle.WrittenCount
    $script:Maint.Hold = $false                        # the physical ownership claim, forced off
    $threw = $false
    try { Maint-Write 0x2A0 ([byte[]]@(0x01, 0, 0, 0, 0, 0, 0, 0)) } catch { $threw = $true }
    Assert-True $threw 'a write without the hold must be refused'
    Assert-Equal $before $h.Dongle.WrittenCount 'not one byte may reach the wire'

    $script:Maint.Hold = $true
    Restore-BackgroundCan
    Assert-True (-not $script:Maint.Hold) 'the hold is cleared on restore'
    Assert-True ($script:CanBusyUntil -eq [datetime]::MinValue) 'the polling switch is reopened on restore'
    Suspend-BackgroundCan
    Assert-True $script:Maint.Hold 'the hold is set again on suspend'
    Assert-True ($script:CanBusyUntil -gt (Get-Date).AddYears(50)) 'the polling switch is closed again'
}

# ---------------------------------------------------------------------------------------------------
#  29 -- cancellation during a transfer: one ABORT, transport closed, lease released
# ---------------------------------------------------------------------------------------------------
Test-Case '29 cancellation during a transfer aborts, closes and releases' {
    $h = New-MaintHarness
    $null = New-TestPack $h.Dir
    Assert-True (Invoke-MaintAcquire -Instance 'gui-test').ok 'acquire'
    Assert-True (Invoke-MaintSession -Uid $UID).ok 'session'
    $one = Invoke-MaintUpload -Objects @([pscustomobject]@{ kind = 1; index = 3 })
    Assert-True $one.ok ('first object: ' + $one.error)
    Assert-Equal 1 $h.Dongle.CommittedCount 'one object committed before cancelling'

    $ab = Invoke-MaintAbort
    Assert-True $ab.ok ('abort: ' + $ab.error)
    Assert-True $ab.aborted 'the node acknowledged ABORT'
    Assert-Equal 1 $h.Dongle.CountOp(0x07) 'exactly one ABORT on the wire, not two'
    Assert-True $h.Dongle.Closed 'the socket must be closed'
    Assert-True ($null -eq (Get-CANLeaseOwner $h.Dir 90)) 'the lease must be released'
    Assert-True (-not $script:Maint.Hold) 'background restored'
    Assert-Equal 'Normal' $script:Maint.Com.State
}

# ---------------------------------------------------------------------------------------------------
#  30 -- a two-node batch: session + objects + APPLY per node, then nothing left held
# ---------------------------------------------------------------------------------------------------
Test-Case '30 batch of two nodes completes and releases everything' {
    $h = New-MaintHarness
    $null = New-TestPack $h.Dir
    $nodes = @(@{ uid = $UID }, @{ uid = $UID })
    $objs  = @(@{ kind = 1; index = 3 }, @{ kind = 6; index = 0 })
    $start = Start-MaintBatch -Nodes $nodes -Objects $objs -Policy 'continue'
    Assert-True $start.ok ('start: ' + $start.error)
    Assert-Equal 2 $start.count 'two nodes queued'

    $deadline = (Get-Date).AddSeconds(40)
    while ($script:Maint.Batch.state -eq 'running' -and (Get-Date) -lt $deadline) {
        Invoke-MaintPump -BudgetMs 2500
    }
    Assert-Equal 'completed' $script:Maint.Batch.state
    Assert-Equal 4 $h.Dongle.CommittedCount 'two objects per node'
    Assert-Equal 2 $h.Dongle.CountOp(0x0B) 'one session per node'
    Assert-Equal 2 $h.Dongle.CountOp(0x05) 'one APPLY per node'
    Assert-True $h.Dongle.Closed 'the transport is closed when the batch finishes'
    Assert-True (-not $script:Maint.Hold) 'background restored'
    Assert-True ($null -eq (Get-CANLeaseOwner $h.Dir 90)) 'the lease is released'
    foreach ($n in $script:Maint.Batch.nodes) { Assert-Equal 'completed' $n.state }
}

# ---------------------------------------------------------------------------------------------------
#  31 -- server interruption during a transfer: the old owner is fenced, the restarted server takes over
# ---------------------------------------------------------------------------------------------------
Test-Case '31 server interruption mid-transfer: old owner fenced, new owner continues' {
    $h = New-MaintHarness
    $null = New-TestPack $h.Dir
    Assert-True (Invoke-MaintAcquire -Instance 'gui-A').ok 'first acquire'
    Assert-True (Invoke-MaintSession -Uid $UID).ok 'session'
    $one = Invoke-MaintUpload -Objects @([pscustomobject]@{ kind = 1; index = 3 })
    Assert-True $one.ok ('first object: ' + $one.error)

    $oldCom   = $script:Maint.Com
    $oldToken = [string]$oldCom.Token

    # a live owner is never evicted, however quiet it looks: "is it wedged?" is not decidable from here
    $probe = Acquire-CANLease -Dir $h.Dir -Mode maint -Instance 'gui-B'
    Assert-True (-not $probe.ok) 'a live owner must not be evicted'
    Assert-Equal 'held' $probe.error

    # the server dies mid-transfer: its lease now names a pid that no longer exists
    $leasePath = Join-Path $h.Dir 'can-lease.json'
    $rec = (Get-Content -LiteralPath $leasePath -Raw) | ConvertFrom-Json
    $rec.pid = 65534
    $rec.pidStart = ''
    [System.IO.File]::WriteAllText($leasePath, ($rec | ConvertTo-Json -Compress))

    # restart: no manager in memory, a new instance takes over and re-opens the transport
    $script:Maint.Com = $null
    $r = Invoke-MaintAcquire -Instance 'gui-B'
    Assert-True $r.ok ('takeover: ' + $r.error)
    Assert-True ([string]$script:Maint.Com.Token -ne $oldToken) 'the new owner holds a different token'
    Assert-Equal 2 $script:MaintOpenCalls 'the connection was opened, then re-opened after the restart'

    # the old manager wakes up mid-transfer and tries to keep sending: not one byte may reach the bus.
    # (The counter is taken AFTER the restart, because the new owner's own verification PING is legitimate.)
    $before = $h.Dongle.WrittenCount
    $sent = $false
    try { $sent = [bool](Send-CanFrame $oldCom 0x2A0 ([byte[]]@(0x03, 0, 0, 0, 0, 0, 0, 0))) } catch { $sent = $false }
    Assert-True (-not $sent) 'the old owner must not transmit'
    Assert-True $oldCom.Fenced ('the old manager must be fenced, reason: ' + $oldCom.FenceReason)
    Assert-Equal $before $h.Dongle.WrittenCount 'not one byte from the old owner after the takeover'

    $rel = Invoke-MaintRelease
    Assert-True $rel.ok ('release: ' + $rel.error)
    Assert-True ($null -eq (Get-CANLeaseOwner $h.Dir 90)) 'the new owner releases cleanly'
}

Write-Host ''
if ($script:Fail -eq 0) {
    Write-Host ('RESULT: ' + $script:Pass + ' passed, 0 failed')
    exit 0
}
Write-Host ('RESULT: ' + $script:Pass + ' passed, ' + $script:Fail + ' failed')
foreach ($f in $script:Failed) { Write-Host ('  FAILED: ' + $f) }
exit 1








