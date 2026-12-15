#
#  lease-race.ps1 -- one racer in a separate PROCESS, so two of them can contend for the same lease for real.
#  Writes its verdict to race-<instance>.json inside the lease directory.
#
param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$Dir,
    [Parameter(Mandatory)][string]$Instance
)
. (Join-Path $Root 'can-lease.ps1')
$r = Acquire-CANLease -Dir $Dir -Mode maint -Instance $Instance
$out = [pscustomobject]@{
    instance = $Instance
    ok       = [bool]$r.ok
    error    = [string]$r.error
    token    = $(if ($r.ok) { [string]$r.lease.token } else { '' })
}
[System.IO.File]::WriteAllText((Join-Path $Dir ('race-' + $Instance + '.json')), ($out | ConvertTo-Json -Compress))

# HOLD the lease, staying alive. Without this the racer exits at once, its pid dies, and the other racer's
# takeover of a dead owner is legitimate - the test would measure "sequential ownership" instead of
# "exclusive ownership". Ownership must be held to be contested.
if ($r.ok) { Start-Sleep -Milliseconds 3000 }
