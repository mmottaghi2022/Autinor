#
#  node-uid-com5.ps1 -- read the node's 96-bit UID from its own console.
#
#  main.c:285-292 prints it exactly once, at boot:
#      id: uid=AABBCCDDEEFF001122334455
#  There is no console command that prints it again (uio.c has no handler for it), so either the banner is
#  still waiting in the buffer, or the board has to be reset while this script is listening.
#
param([string] $Com = 'COM5', [int] $Baud = 115200, [int] $BootWait = 25)
$ErrorActionPreference = 'Stop'

function Try-Baud([int]$b, [int]$listenMs, [string]$tag) {
    try {
        $sp = New-Object System.IO.Ports.SerialPort $Com, $b, 'None', 8, 'One'
        $sp.ReadTimeout = 60; $sp.WriteTimeout = 1000
        $sp.DtrEnable = $false; $sp.RtsEnable = $false
        $sp.Open()
    } catch {
        Write-Host ('  ' + $tag + ': cannot open ' + $Com + ' at ' + $b + ' - ' + $_.Exception.Message)
        return $null
    }
    $acc = ''
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMilliseconds -lt $listenMs) {
        try { $acc += [string]$sp.ReadExisting() } catch { }
        Start-Sleep -Milliseconds 50
    }
    return @{ sp = $sp; text = $acc }
}

Write-Host ('=== ' + $Com + ' : node console')

# --- passive listen: the node may already be talking (banner still buffered, or a status line) ---
$r = Try-Baud $Baud 2500 'passive'
if (-not $r) { exit 2 }
$sp = $r.sp
$text = $r.text
Write-Host ('  passive 2.5 s: ' + $(if ($text) { ($text.Length.ToString() + ' chars') } else { 'silence' }))
if ($text) { Write-Host ('  --- ' + (($text -replace "`r", '\r') -replace "`n", '\n')) }

# --- ask for a prompt, in case the console greets on a newline ---
$sp.Write("`r"); Start-Sleep -Milliseconds 300
$t0 = Get-Date; $more = ''
while (((Get-Date) - $t0).TotalMilliseconds -lt 1200) {
    try { $more += [string]$sp.ReadExisting() } catch { }
    Start-Sleep -Milliseconds 50
}
if ($more) { Write-Host ('  after CR: ' + (($more -replace "`r", '\r') -replace "`n", '\n')) }
$text += $more

$m = [regex]::Match($text, 'uid=([0-9A-Fa-f]{24})')
if (-not $m.Success) {
    Write-Host ''
    Write-Host ('  the boot banner has not appeared. PRESS RESET ON THE NODE NOW - listening ' + $BootWait + ' s ...')
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalSeconds -lt $BootWait -and -not $m.Success) {
        $chunk = ''
        try { $chunk = [string]$sp.ReadExisting() } catch { }
        if ($chunk) {
            $text += $chunk
            Write-Host ('  ' + (($chunk -replace "`r", '\r') -replace "`n", '\n'))
            $m = [regex]::Match($text, 'uid=([0-9A-Fa-f]{24})')
        }
        Start-Sleep -Milliseconds 60
    }
}

Write-Host ''
if ($m.Success) {
    $uid = $m.Groups[1].Value.ToUpper()
    Write-Host ('UID = ' + $uid)
    Write-Host ('      uid[0..5]  = ' + $uid.Substring(0, 12) + '   (bus discovery gave 92B947543138)')
    Write-Host ('      uid[6..11] = ' + $uid.Substring(12, 12) + '   (bus discovery could only give uid[6..9])')
    # UID_Tag() = uid[0] | uid[1]<<8 | uid[2]<<16 | uid[3]<<24
    $b0 = [Convert]::ToByte($uid.Substring(0, 2), 16); $b1 = [Convert]::ToByte($uid.Substring(2, 2), 16)
    $b2 = [Convert]::ToByte($uid.Substring(4, 2), 16); $b3 = [Convert]::ToByte($uid.Substring(6, 2), 16)
    $tag = [uint32]$b0 -bor ([uint32]$b1 -shl 8) -bor ([uint32]$b2 -shl 16) -bor ([uint32]$b3 -shl 24)
    Write-Host ('TARGET tag = 0x' + ('{0:X8}' -f $tag))
    Write-Host ''
    Write-Host ('TARGET frame : t2A08' + '0B' + $uid.Substring(0, 8) + '<sid>' + '<genlo><genhi>')
    Write-Host ('UID_LO frame : t2A08' + '0C' + $uid.Substring(0, 12) + '<sid>')
    Write-Host ('UID_HI frame : t2A08' + '0D' + $uid.Substring(12, 12) + '<sid>')
} else {
    Write-Host 'no uid= line seen - is COM5 really the node console, and is the baud right?'
}
try { $sp.Close() } catch { }
