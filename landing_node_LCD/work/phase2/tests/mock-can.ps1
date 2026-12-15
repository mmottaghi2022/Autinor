#
#  mock-can.ps1 -- a scripted V3.3 node behind the same transport interface CanCom uses.
#
#  Tests only. It models exactly the rules verified in firmware_2/app/proto.c:
#    TARGET tag/gen window -> SES_*, UID halves -> ACCEPT, BEGIN needs SES_OPEN, END needs the sid,
#    DATA acked every 16 frames with the next expected sequence, APPLY after commit.
#  It can also inject what the bench actually does: duplicated answers, late answers, dropped opcodes, NAKs.
#
function Mock-GenNewer([int]$n, [int]$o) {
    $d = ($n - $o) -band 0xFFFF
    return ($d -ne 0 -and $d -lt 0x8000)          # gen.h: window 1..32767, 0 = replay, >=32768 ambiguous
}

function Mock-Answer {
    param($m, [int]$Id, [byte[]]$Data)
    $at = [Environment]::TickCount + [int]$m.LateMs
    $m.Pending.Add([pscustomobject]@{ at = $at; id = $Id; data = [byte[]]$Data })
    if ($m.DupAnswers) {
        $m.Pending.Add([pscustomobject]@{ at = $at + 12; id = $Id; data = [byte[]]$Data })
    }
}

function Mock-HexOf {
    param([byte[]]$Data, [int]$From, [int]$Count)
    $s = ''
    for ($i = $From; $i -lt ($From + $Count); $i++) { $s += ('{0:X2}' -f $Data[$i]) }
    return $s
}

function Mock-CompleteUid {
    param($m)
    $full = ($m.LowHex + $m.HighHex).ToUpper()
    if ($m.UidReject) {
        Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 2))
        $m.HaveLow = $false; $m.HaveHigh = $false
        return
    }
    if ($full -ne $m.Uid) {
        Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 2))          # SES_UID_BAD
        $m.HaveLow = $false; $m.HaveHigh = $false
        return
    }
    if ($m.GenPersistFail) { Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 6)); return }   # SES_GEN_FAIL
    $m.SessionOpen = $true
    $m.StoredGen   = $m.Gen
    Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 0))              # SES_ACCEPT
}

function New-MockCan {
    param(
        [string]$Uid = '92B947543138350141323433',
        [int]$StoredGen = 0,
        [switch]$DupAnswers,
        [int]$LateMs = 0,
        [int[]]$DropOps = @(),
        [switch]$UidReject,
        [switch]$GenPersistFail,
        [int]$EndNak = 0,
        [int[]]$DataNak = @()
    )

    $m = New-Object psobject
    $m | Add-Member NoteProperty Uid            $Uid.ToUpper()
    $m | Add-Member NoteProperty StoredGen      $StoredGen
    $m | Add-Member NoteProperty DupAnswers     ([bool]$DupAnswers)
    $m | Add-Member NoteProperty LateMs         ([int]$LateMs)
    $m | Add-Member NoteProperty DropOps        @($DropOps)
    $m | Add-Member NoteProperty UidReject      ([bool]$UidReject)
    $m | Add-Member NoteProperty GenPersistFail ([bool]$GenPersistFail)
    $m | Add-Member NoteProperty EndNak         ([int]$EndNak)
    $m | Add-Member NoteProperty DataNak        @($DataNak)
    $m | Add-Member NoteProperty Sent           (New-Object 'System.Collections.Generic.List[object]')
    $m | Add-Member NoteProperty Pending        (New-Object 'System.Collections.Generic.List[object]')
    $m | Add-Member NoteProperty SessionId      0
    $m | Add-Member NoteProperty SessionOpen    $false
    $m | Add-Member NoteProperty HaveLow        $false
    $m | Add-Member NoteProperty HaveHigh       $false
    $m | Add-Member NoteProperty LowHex         ''
    $m | Add-Member NoteProperty HighHex        ''
    $m | Add-Member NoteProperty Gen            0
    $m | Add-Member NoteProperty Obj            $null
    $m | Add-Member NoteProperty Uploaded       0
    $m | Add-Member NoteProperty DataCount      0
    $m | Add-Member NoteProperty Committed      (New-Object 'System.Collections.Generic.List[object]')
    $m | Add-Member NoteProperty Applied        -1

    $m | Add-Member ScriptMethod SendFrame {
        param([int]$Id, [byte[]]$Data)
        $d = [byte[]]$Data
        $hex = ''
        foreach ($x in $d) { $hex += ('{0:X2}' -f $x) }
        $this.Sent.Add([pscustomobject]@{ id = $Id; op = [int]$d[0]; len = $d.Length; hex = $hex })
        if ($Id -ne 0x2A0) { return }
        if ($this.DropOps -contains [int]$d[0]) { return }
        Mock-OnFrame $this ([int]$d[0]) $d
    }

    $m | Add-Member ScriptMethod ReceiveFrames {
        $now  = [Environment]::TickCount
        $out  = New-Object 'System.Collections.Generic.List[object]'
        $keep = New-Object 'System.Collections.Generic.List[object]'
        foreach ($p in $this.Pending) {
            if ($p.at -le $now) { $out.Add([pscustomobject]@{ id = $p.id; data = $p.data }) } else { $keep.Add($p) }
        }
        $this.Pending = $keep
        return $out
    }

    return $m
}

function Mock-OnFrame {
    param($m, [int]$Op, [byte[]]$D)

    switch ($Op) {

        0x01 {   # PING -> IDENT
            Mock-Answer $m 0x2A1 ([byte[]]@(2, 0, 1, 3, 3, 0, 0, 0))
            return
        }

        0x0B {   # TARGET: 0B tag[4] sid|op<<7 gen[2]
            if ((Mock-HexOf $D 1 4) -ne $m.Uid.Substring(0, 8)) { return }        # wrong tag: silence
            $sid = [int]($D[5] -band 0x7F)
            if ($sid -eq 0) { Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 5)); return }
            $gen = [int]$D[6] -bor ([int]$D[7] -shl 8)
            if (-not (Mock-GenNewer $gen $m.StoredGen)) { Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 3)); return }
            $m.SessionId  = $sid
            $m.SessionOpen = $false
            $m.Gen = $gen
            $m.HaveLow = $false; $m.HaveHigh = $false; $m.LowHex = ''; $m.HighHex = ''
            Mock-Answer $m 0x2A1 ([byte[]]@(0x8B, 1))                              # SES_UID
            return
        }

        0x0C {   # UID_LO: 0C uid[0..5] sid
            if ([int]($D[7] -band 0x7F) -ne [int]$m.SessionId) { return }          # silent
            $m.LowHex  = Mock-HexOf $D 1 6
            $m.HaveLow = $true
            if ($m.HaveLow -and $m.HaveHigh) { Mock-CompleteUid $m }
            return
        }

        0x0D {   # UID_HI: 0D uid[6..11] sid
            if ([int]($D[7] -band 0x7F) -ne [int]$m.SessionId) { return }
            $m.HighHex  = Mock-HexOf $D 1 6
            $m.HaveHigh = $true
            if ($m.HaveLow -and $m.HaveHigh) { Mock-CompleteUid $m }
            return
        }

        0x02 {   # BEGIN
            if (-not $m.SessionOpen) { Mock-Answer $m 0x2A1 ([byte[]]@(1, 10)); return }   # NAK 10
            $m.Obj = [pscustomobject]@{ kind = [int]$D[1]; len = ([int]$D[2] -bor ([int]$D[3] -shl 8)) }
            $m.Uploaded = 0; $m.DataCount = 0
            Mock-Answer $m 0x2A1 ([byte[]]@(0, 0))
            return
        }

        0x08 {   # BEGIN2 (32-bit length)
            if (-not $m.SessionOpen) { Mock-Answer $m 0x2A1 ([byte[]]@(1, 10)); return }
            $len = [int]$D[2] -bor ([int]$D[3] -shl 8) -bor ([int]$D[4] -shl 16) -bor ([int]$D[5] -shl 24)
            $m.Obj = [pscustomobject]@{ kind = [int]$D[1]; len = $len }
            $m.Uploaded = 0; $m.DataCount = 0
            Mock-Answer $m 0x2A1 ([byte[]]@(0, 0))
            return
        }

        0x03 {   # DATA
            if (-not $m.SessionOpen) { Mock-Answer $m 0x2A1 ([byte[]]@(1, 10)); return }
            if ($null -eq $m.Obj)   { Mock-Answer $m 0x2A1 ([byte[]]@(1, 7));  return }
            $seq = [int]$D[1]
            if ($m.DataNak -contains $seq) { Mock-Answer $m 0x2A1 ([byte[]]@(1, 3)); return }
            if ($m.Uploaded -lt [int]$m.Obj.len) { $m.Uploaded += 6 }
            $m.DataCount++
            if (($m.DataCount % 16) -eq 0) {
                $next = [int](($m.Uploaded / 6) -band 0xFF)
                Mock-Answer $m 0x2A1 ([byte[]]@(0, $next))
            }
            return
        }

        0x04 {   # END: the sid lives in f[6], must be non-zero and matching over CAN
            $sid = [int]$D[6]
            if ($sid -eq 0 -or $sid -ne [int]$m.SessionId) { Mock-Answer $m 0x2A1 ([byte[]]@(1, 11)); return }
            if ($m.EndNak -ne 0) { Mock-Answer $m 0x2A1 ([byte[]]@(1, $m.EndNak)); return }
            if ($null -eq $m.Obj) { Mock-Answer $m 0x2A1 ([byte[]]@(1, 7)); return }
            $m.Committed.Add($m.Obj)
            $m.Obj = $null
            Mock-Answer $m 0x2A1 ([byte[]]@(0, 0))
            return
        }

        0x05 {   # APPLY
            $m.Applied = [int]$D[2]
            Mock-Answer $m 0x2A1 ([byte[]]@(0, 0))
            return
        }

        0x07 {   # ABORT (sid in f[1])
            $m.Obj = $null
            $m.SessionOpen = $false
            Mock-Answer $m 0x2A1 ([byte[]]@(0, 0))
            return
        }
    }
}
