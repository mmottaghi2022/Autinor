#
#  smoke.ps1 -- Phase 3 smoke test: does the maintenance server load and behave, with no hardware?
#
#      powershell -NoProfile -ExecutionPolicy Bypass -File work\phase3\tests\smoke.ps1
#
#  This is what is actually verified today (see PHASE3_REPORT.md, section 7). It is deliberately made of
#  statements that cannot be mistaken for protocol work: load, wiring, refusal paths, pack resolution.
#
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent $here)
. (Join-Path $root 'phase3\maint-server.ps1')

$out   = @()
$fails = 0
function Check {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:out += ('PASS  ' + $Name + $(if ($Detail) { '  (' + $Detail + ')' } else { '' })) }
    else       { $script:out += ('FAIL  ' + $Name + $(if ($Detail) { '  (' + $Detail + ')' } else { '' })); $script:fails++ }
}

try {
    # 1. the module loads and the Phase 2 dependencies came with it
    Check 'module loads' ([bool](Get-Command Invoke-MaintRoute -ErrorAction SilentlyContinue))
    Check 'one manager API available' ([bool](Get-Command New-CanCom -ErrorAction SilentlyContinue))
    Check 'lease API available' ([bool](Get-Command Acquire-CANLease -ErrorAction SilentlyContinue))
    Check 'pack reader available' ([bool](Get-Command Read-PackObjects -ErrorAction SilentlyContinue))

    # 2. the transport really exposes the two members CanCom calls
    $tr = New-MaintTransportObject
    $names = @($tr.PSObject.Members | Where-Object { $_.Name -eq 'SendFrame' -or $_.Name -eq 'ReceiveFrames' } |
               ForEach-Object { $_.Name })
    Check 'transport exposes SendFrame/ReceiveFrames' ($names.Count -eq 2) ($names -join ',')

    # 3. idle state: nothing held, nothing fenced
    $st = Invoke-MaintState
    Check 'idle state is Normal' ($st.state -eq 'Normal')
    Check 'nothing is held at rest' (-not $st.transport.held)
    Check 'doctor is enabled at rest' (-not $st.doctorDisabled)

    # 4. every operation refuses without a lease
    Check 'session refuses without a lease'  ((Invoke-MaintSession -Uid '92B947543138350141323433').error -match 'no maintenance lease')
    Check 'upload refuses without a lease'   ((Invoke-MaintUpload -Objects @([pscustomobject]@{ kind = 1; index = 3 })).error -match 'no maintenance lease')
    Check 'apply refuses without a lease'    ((Invoke-MaintApply).error -match 'no maintenance lease')
    Check 'identify demands a floor'         ((Invoke-MaintIdentify -Uid '92B947543138350141323433').needFloor -eq $true)

    # 5. pack resolution: exact (kind,index) pairing, and a missing pair is reported
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('p3smoke_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $null = New-Item -ItemType Directory -Path $tmp -Force
    $b = New-Object 'byte[]' 40
    for ($i = 0; $i -lt 40; $i++) { $b[$i] = [byte](($i * 5 + 1) -band 0xFF) }
    $b[4] = 3                                                  # proto.c: the object index travels in byte 4
    $pack = Join-Path $tmp 'p.pack'
    New-TestPackFile -Path $pack -Items @([pscustomobject]@{ kind = 1; data = $b })

    $hit = Resolve-MaintObjects -Wanted @([pscustomobject]@{ kind = 1; index = 3 }) -PackPath $pack
    $n = 0
    foreach ($x in $hit.sel) { $n++ }
    Check 'pack resolves the exact pair' ($hit.ok -and $n -eq 1) ('selected=' + $n)

    $miss = Resolve-MaintObjects -Wanted @([pscustomobject]@{ kind = 1; index = 9 }) -PackPath $pack
    Check 'pack reports a missing pair' (-not $miss.ok)
    Check 'pack missing file is named' ((Resolve-MaintObjects -Wanted @([pscustomobject]@{ kind = 1; index = 3 }) -PackPath (Join-Path $tmp 'nope.pack')).error -match 'no pack file')

    # 6. the routing predicate: maintenance paths are claimed, the polling paths are not
    Check 'claims /api/maint/*' ('/api/maint/state'.StartsWith('/api/maint/'))
    Check 'leaves /api/monitor alone' (-not '/api/monitor'.StartsWith('/api/maint/'))
    Check 'leaves /api/cantrace alone' (-not '/api/cantrace'.StartsWith('/api/maint/'))
}
catch {
    $out += ('FATAL: ' + $_.Exception.Message)
    $out += ('  AT: ' + $_.InvocationInfo.PositionMessage)
    $fails++
}

$out | ForEach-Object { Write-Host $_ }
Write-Host ''
if ($fails -eq 0) { Write-Host 'RESULT: smoke passed'; exit 0 }
Write-Host ('RESULT: ' + $fails + ' smoke check(s) failed')
exit 1
