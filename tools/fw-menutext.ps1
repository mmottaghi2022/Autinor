#
#  fw-menutext.ps1 -- pull the LCD menu label / description strings out of the iCAN
#  firmware image into a table you can read.
#
#  Why: the board shows its parameters as a *menu with descriptions* on its own LCD, and
#  the bytes that feed that menu are NOT reachable over the serial link. The serial link
#  only implements 8 opcodes ('0','1','2','3','4','5','8','B') and every read is mapped
#  to RAM (0x20000000 + address); the text lives in the code/data area of the flash image
#  (0x038000-0x03BFFF in the 4.23 build), which no request can address
#  (docs\ican-serial-protocol.md §13, docs\ican-firmware.md §2).
#
#  What IS available, offline, is this:
#    * the parameter descriptor table at 0x212D4  -> tools\fw-nametable.ps1
#      (name, RAM address, width, bit, decimals, engineering limit, unit, enum list)
#    * the label / description string pool        -> this script
#
#  The pool is one concatenated char run: no NULs and no absolute pointers (a scan of the
#  whole image finds only 20 words that point into 0x38000..0x3FFFF and none of them forms
#  a table), so the firmware reaches a label with base+offset arithmetic. That is also why
#  the string -> parameter mapping cannot be read out of the pool directly: it has to be
#  recovered from the code (the per-language menu index) or matched by hand.
#
#      powershell -File tools\fw-menutext.ps1
#      -> tools\out\ican-fw-menutext.csv   (machine readable)
#      -> tools\out\ican-fw-menutext.md    (grouped by pool, human readable)
#
#  Caveat: the image is ICAN-V4.23 190130, the board on the bench reports ICAN-V4.29
#  191025. Wording may differ; only a dump of the running chip (or the LCD itself) is
#  authoritative for 4.29.
#
param(
    [string] $Bin     = 'D:\Projects\Autinor\tools\out\ican-fw.bin',
    [string] $OutDir  = '',
    [string] $OutName = 'ican-fw-menutext',
    [int]    $From    = 0x038000,
    [int]    $To      = 0x03C000,
    [int]    $MinLen  = 3
)

if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'out' }
if (-not (Test-Path -LiteralPath $Bin)) {
    throw ('missing ' + $Bin + ' (run tools\hex2bin.ps1 on "VERJEN 4.23\iCan.hex" first)')
}

$b = [System.IO.File]::ReadAllBytes($Bin)
if ($To -gt $b.Length) { $To = $b.Length }

# ---- known pool starts (offsets reported by tools\strings.ps1) --------------
$pools = @(
    @{ Off = 0x0389C8; What = 'menu labels (Mode / Inspection / Floor settings / Level ...)' },
    @{ Off = 0x039338; What = 'parameter help texts (parking for the slave, Time OU/FE ...)' },
    @{ Off = 0x0399C8; What = 'parameter help texts (timers / selector / sensors)' },
    @{ Off = 0x03A481; What = 'operator messages (inspection, SD card, restore point ...)' },
    @{ Off = 0x03AE76; What = 'CAN menu + fault texts (Bus 1 bt, CAN-V errors ...)' },
    @{ Off = 0x03B6CB; What = 'fault / option texts (cell fault, speed limit ...)' }
)

function Get-PoolName([int]$off) {
    $hit = $null
    foreach ($p in ($pools | Sort-Object { $_.Off })) {
        if ($off -ge $p.Off) { $hit = $p } else { break }
    }
    if ($hit) { return ('0x{0:X5} {1}' -f $hit.Off, $hit.What) }
    return ''
}

# ---- split the window into printable runs (bytes >= 0x80 end a run) ----------
$rows = New-Object System.Collections.Generic.List[object]
$sb    = New-Object System.Text.StringBuilder
$start = 0
for ($i = $From; $i -le $To; $i++) {
    $ok = $false
    if ($i -lt $To) {
        $c = $b[$i]
        if ($c -ge 32 -and $c -lt 127) { $ok = $true }
    }
    if ($ok) {
        if ($sb.Length -eq 0) { $start = $i }
        [void]$sb.Append([char]$b[$i])
    }
    else {
        if ($sb.Length -ge $MinLen) {
            # The pool is a concatenation of labels with no separator between them, so a run
            # is cut again at every lower->UPPER boundary: that is where a new label starts
            # ("ModeInspectionMachineroom inspection" -> Mode / Inspection / Machineroom inspection).
            $txt = $sb.ToString()
            $parts = [regex]::Split($txt, '(?<=[a-z0-9)])(?=[A-Z])')
            $cur = $start
            foreach ($p in $parts) {
                if ($p.Length -ge $MinLen) {
                    $words = @($p -split ' ' | Where-Object { $_ -ne '' }).Count
                    $rows.Add([pscustomobject]@{
                        Offset = ('0x{0:X5}' -f $cur)
                        Len    = $p.Length
                        Words  = $words
                        Kind   = $(if ($words -ge 3) { 'description' } elseif ($words -eq 2) { 'label-pair' } else { 'label' })
                        Pool   = (Get-PoolName $cur)
                        Text   = $p
                    })
                }
                $cur += $p.Length
            }
        }
        [void]$sb.Clear()
    }
}

$csvOut = Join-Path $OutDir ($OutName + '.csv')
$rows | Export-Csv -LiteralPath $csvOut -NoTypeInformation -Encoding UTF8

# ---- markdown ---------------------------------------------------------------
$md = New-Object System.Collections.Generic.List[string]
$md.Add('# iCAN firmware: LCD menu / help strings')
$md.Add('')
$md.Add('Generated by `tools\fw-menutext.ps1` from `tools\out\ican-fw.bin` - do not edit,')
$md.Add('regenerate. **This text is not reachable over the serial link**: it sits in the')
$md.Add('flash image, and the iCAN serial protocol only exposes RAM (`0x000`-`0x1FFF`).')
$md.Add('The image is `ICAN-V4.23 190130`; the board reports `ICAN-V4.29 191025`, so wording')
$md.Add('may differ from what the LCD shows today.')
$md.Add('')
$md.Add('| | value |')
$md.Add('|---|---|')
$md.Add('| scan window | `0x' + $From.ToString('X5') + '` - `0x' + $To.ToString('X5') + '` |')
$md.Add('| strings | ' + $rows.Count + ' |')
$md.Add('| descriptions (3+ words) | ' + @($rows | Where-Object { $_.Kind -eq 'description' }).Count + ' |')
$md.Add('| single labels | ' + @($rows | Where-Object { $_.Kind -eq 'label' }).Count + ' |')
$md.Add('')
foreach ($p in ($pools | Sort-Object { $_.Off })) {
    $inPool = @($rows | Where-Object { $_.Pool -like ('0x{0:X5} *' -f $p.Off) })
    $md.Add('## `0x' + $p.Off.ToString('X5') + '` - ' + $p.What)
    $md.Add('')
    $md.Add('| offset | kind | text |')
    $md.Add('|---|---|---|')
    foreach ($r in $inPool) {
        $t = $r.Text
        if ($t.Length -gt 160) { $t = $t.Substring(0, 160) + ' ...' }
        $md.Add('| `' + $r.Offset + '` | ' + $r.Kind + ' | ' + $t + ' |')
    }
    $md.Add('')
}
$mdOut = Join-Path $OutDir ($OutName + '.md')
$md | Set-Content -LiteralPath $mdOut -Encoding UTF8

Write-Output ('strings     : ' + $rows.Count)
Write-Output ('descriptions: ' + @($rows | Where-Object { $_.Kind -eq 'description' }).Count)
Write-Output ('csv         : ' + $csvOut)
Write-Output ('md          : ' + $mdOut)

