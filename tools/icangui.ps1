#
#  icangui.ps1 -- VisuPC-style GUI for the Autinor iCAN board.
#
#  Why PowerShell + WinForms: the protocol and the definition model are already in this repo
#  (docs\ican-serial-protocol.md, tools\out\ican-defs.csv), the tools are plain PowerShell
#  5.1 with System.IO.Ports, and WinForms needs no install.
#
#      powershell -ExecutionPolicy Bypass -File tools\icangui.ps1
#
#  What it does
#    * finds the board: probes every COM port at 9600 8N1 with the "50" identify frame and
#      shows the identity string (ICAN-V4.29 191025)
#    * reads the two pages with the proven "3" + 5 hex address command (16-byte blocks):
#         parameters 0x00000..0x003FF      variables 0x00800..0x01BFF
#    * decodes all 427 definitions: little-endian fields, bit sub-fields, decimal scaling,
#      units, enum tables (@DEFAUT, @APRI, ...) and bit-name lists
#    * live tab polls 0x00800 + 0x00810 like VisuPC and spells the active fault out
#    * CAN tab drives the ESP32-S3 dongle (SLCAN) at the same time, so the bus can be watched
#      while the board is read
#    * exports what is on screen to CSV
#
#  The board's parameter/variable protocol is its RS-232 link; the CAN pair carries a
#  different protocol (docs\ican-can-h-map.md 5.2), so the CAN tab is monitoring only.
#
param(
    [string] $Port    = '',
    [int]    $Baud    = 9600,
    [string] $Dongle  = '',        # '' = find the ESP32 dongle's own COM port (hardcoding COM4 broke other PCs)
    [string] $DefsCsv = '',
    [switch] $SelfTest
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Root     = Split-Path -Parent $PSScriptRoot
$script:OutDir   = Join-Path $PSScriptRoot 'out'
if (-not $DefsCsv) { $DefsCsv = Join-Path $script:OutDir 'ican-defs.csv' }
$script:Defs     = @()
$script:Enums    = @{}
$script:Params   = New-Object byte[] 0x0400
$script:Vars     = New-Object byte[] 0x1C00
$script:BoardSp     = $null
$script:Identity = ''
$script:Dongle   = $null

# The dongle's USB port differs per machine (ESP32-S3 native USB-Serial/JTAG = VID_303A), so find it
# instead of assuming COM4; the textbox below is only prefilled with what was found.
if (-not $Dongle) {
    foreach ($d in @(Get-PnpDevice -Class Ports -PresentOnly -ErrorAction SilentlyContinue)) {
        if (($d.InstanceId -like 'USB\VID_303A*' -or $d.FriendlyName -match 'ESP32|USB-Serial.*JTAG') -and
            $d.FriendlyName -match '\((COM\d+)\)') { $Dongle = $matches[1]; break }
    }
}
$script:CanCount = 0
$script:Busy     = $false

# ---------------------------------------------------------------------------
# definitions
# ---------------------------------------------------------------------------

function Import-Definitions {
    if (-not (Test-Path -LiteralPath $DefsCsv)) {
        throw ("definitions not found: $DefsCsv  (run: powershell -File tools\parse_vpc.ps1)")
    }
    $script:Defs = @(Import-Csv -LiteralPath $DefsCsv | ForEach-Object {
        [pscustomobject]@{
            Region   = $_.Region
            Addr     = [Convert]::ToInt32($_.AddrHex, 16)
            Bit      = [int]$_.BitIndex
            Bits     = [int]$_.Bits
            Type     = $_.Type
            Format   = $_.Format
            Decimals = [int]$_.Decimals
            Unit     = $_.Unit
            Enum     = $_.EnumTable
            Name     = $_.Name
            BitNames = $_.BitNames
        }
    })

    foreach ($csv in @('ican-enums.csv', 'visupc-enums.csv')) {
        $p = Join-Path $script:OutDir $csv
        if (-not (Test-Path -LiteralPath $p)) { continue }
        foreach ($row in (Import-Csv -LiteralPath $p)) {
            if (-not $script:Enums.ContainsKey($row.Table)) { $script:Enums[$row.Table] = @{} }
            $code = 0
            if ([int]::TryParse($row.Code, [ref]$code)) {
                if (-not $script:Enums[$row.Table].ContainsKey($code)) {
                    $script:Enums[$row.Table][$code] = $row.Text
                }
            }
        }
    }
    return $script:Defs.Count
}

function Get-EnumText([string]$table, [int]$value) {
    if (-not $table) { return '' }
    $name = $table.TrimStart('@')
    foreach ($k in $script:Enums.Keys) {
        if ($k -ieq $name -and $script:Enums[$k].ContainsKey($value)) { return $script:Enums[$k][$value] }
    }
    return ''
}

# ---------------------------------------------------------------------------
# protocol -- docs\ican-serial-protocol.md
#   request : STX <ascii> ETX     identify "50", read "3" + 5 hex address
#   reply   : STX <ascii> ETX     read reply = 32 hex chars = 16 bytes
# ---------------------------------------------------------------------------

function Open-Board([string]$comPort) {
    Close-Board
    $sp = New-Object System.IO.Ports.SerialPort $comPort, $Baud, 'None', 8, 'One'
    $sp.ReadTimeout = 250
    $sp.WriteTimeout = 1000
    $sp.Open()
    $script:BoardSp = $sp
}

function Close-Board {
    if ($script:BoardSp) {
        try { $script:BoardSp.Close() } catch { }
        try { $script:BoardSp.Dispose() } catch { }
        $script:BoardSp = $null
    }
}

function Send-Frame([string]$payload) {
    if (-not $script:BoardSp) { return }
    $bytes = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes($payload) + @([byte]0x03)
    $script:BoardSp.DiscardInBuffer()
    $script:BoardSp.Write($bytes, 0, $bytes.Length)
}

function Read-Frame([int]$timeoutMs = 400) {
    if (-not $script:BoardSp) { return '' }
    $sb = New-Object System.Text.StringBuilder
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt $timeoutMs) {
        try {
            $b = $script:BoardSp.ReadByte()
            if ($b -lt 0) { break }
            if ($b -eq 3) { break }
            if ($b -ne 2) { [void]$sb.Append([char]$b) }
        } catch {
            if ($sb.Length -gt 0) { break }
        }
    }
    return $sb.ToString()
}

function Get-Identity {
    Send-Frame '50'
    return (Read-Frame 600).Trim()
}

function Read-Block([int]$addr, [int]$retries = 3) {
    for ($i = 1; $i -le $retries; $i++) {
        Send-Frame ('3' + $addr.ToString('X5'))
        $reply = (Read-Frame 500).Trim()
        if ($reply.Length -ge 32) {
            $bytes = New-Object byte[] 16
            for ($k = 0; $k -lt 16; $k++) {
                $bytes[$k] = [Convert]::ToByte($reply.Substring($k * 2, 2), 16)
            }
            return ,$bytes
        }
    }
    return $null
}

function Find-Board {
    $found = @()
    $script:DetectErrors = @()
    $script:DetectLog = @()
    foreach ($name in ([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object)) {
        $sp = $null
        try {
            $sp = New-Object System.IO.Ports.SerialPort $name, $Baud, 'None', 8, 'One'
            $sp.ReadTimeout = 120
            $sp.Open()
            $frame = @([byte]0x02) + [System.Text.Encoding]::ASCII.GetBytes('50') + @([byte]0x03)
            $sp.DiscardInBuffer()
            $sp.Write($frame, 0, $frame.Length)

            # collect until ETX or 700 ms: the reply arrives in several chunks, so a single
            # ReadExisting() can return just the STX byte
            $sb = New-Object System.Text.StringBuilder
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.Elapsed.TotalMilliseconds -lt 700) {
                try {
                    $b = $sp.ReadByte()
                    if ($b -eq 3) { break }
                    if ($b -ge 0 -and $b -ne 2) { [void]$sb.Append([char]$b) }
                } catch { }
            }
            $text = $sb.ToString()
            $script:DetectLog += ('{0}: len={1} [{2}]' -f $name, $text.Length, $text)
            if ($text -match 'ICAN') {
                $found += [pscustomobject]@{ Port = $name; Identity = $text.Trim() }
            }
        } catch {
            $script:DetectErrors += ($name + ': ' + $_.Exception.Message)
        } finally {
            if ($sp) { try { $sp.Close(); $sp.Dispose() } catch { } }
        }
    }
    return $found
}

# ---------------------------------------------------------------------------
# decoding (all fields little-endian, docs\ican-parameter-map.md)
# ---------------------------------------------------------------------------

function Read-Field([byte[]]$buf, [int]$addr, [int]$bits) {
    if ($null -eq $buf) { return $null }
    if ($addr -lt 0 -or $addr -ge $buf.Length) { return $null }
    [uint64]$value = 0
    for ($i = 0; $i -lt 8; $i++) {
        $b = $addr + $i
        if ($b -ge $buf.Length) { break }
        $value = $value -bor ([uint64]$buf[$b] -shl (8 * $i))
    }
    if ($bits -gt 0 -and $bits -lt 64) {
        $mask = ([uint64]1 -shl $bits) - 1
        $value = $value -band $mask
    }
    return [int64]$value
}

function Get-RawValue($def, [byte[]]$buf) {
    if ($null -eq $buf) { return $null }
    if ($def.Bit -ge 0) {
        $b = Read-Field $buf $def.Addr 8
        if ($null -eq $b) { return $null }
        return (([int64]$b -shr $def.Bit) -band 1)
    }
    return (Read-Field $buf $def.Addr $def.Bits)
}

function Format-Value($def, [byte[]]$buf) {
    $raw = Get-RawValue $def $buf
    if ($null -eq $raw) { return '' }

    if ($def.Type -eq 'B' -and $def.Bit -lt 0) {
        $names = @()
        if ($def.BitNames) { $names = $def.BitNames -split ',' }
        $set = @()
        for ($i = 0; $i -lt $names.Count; $i++) {
            if (([int64]$raw -shr $i) -band 1) {
                $n = $names[$i].Trim()
                $set += $(if ($n) { $n } else { 'bit' + $i })
            }
        }
        if ($set.Count) { return ($set -join '+') }
        return '0'
    }

    if ($def.Enum) {
        $text = Get-EnumText $def.Enum ([int]$raw)
        if ($text) { return $text }
    }

    if ($def.Decimals -gt 0) {
        $scaled = [double]$raw / [math]::Pow(10, $def.Decimals)
        return ($scaled.ToString('F' + $def.Decimals)).Trim()
    }
    return [string]$raw
}

function Format-Raw($def, [byte[]]$buf) {
    $raw = Get-RawValue $def $buf
    if ($null -eq $raw) { return '' }
    $nibbles = [math]::Ceiling([math]::Max(1, $def.Bits) / 4.0)
    return ('0x' + ([int64]$raw).ToString('X' + [int]$nibbles))
}

# fill a DataGridView with every definition of one region
function Fill-Grid($grid, [string]$region, [byte[]]$buf) {
    $grid.SuspendLayout()
    $grid.Rows.Clear()
    foreach ($def in $script:Defs) {
        if ($def.Region -ne $region) { continue }
        $unit = $def.Unit
        $note = ''
        if ($def.Enum) { $note = $def.Enum.TrimStart('@') }
        if ($def.Bit -ge 0) { $note = ('bit ' + $def.Bit) }
        $grid.Rows.Add(
            ('0x{0:X5}' -f $def.Addr),
            $def.Name,
            $def.Bits,
            (Format-Raw $def $buf),
            (Format-Value $def $buf),
            $unit,
            $note) | Out-Null
    }
    $grid.ResumeLayout()
}

# ---------------------------------------------------------------------------
# UI
# ---------------------------------------------------------------------------

function New-Grid([string[]]$columns) {
    $g = New-Object System.Windows.Forms.DataGridView
    $g.Dock = 'Fill'
    $g.ReadOnly = $true
    $g.AllowUserToAddRows = $false
    $g.AllowUserToDeleteRows = $false
    $g.RowHeadersVisible = $false
    $g.AutoSizeColumnsMode = 'Fill'
    $g.SelectionMode = 'FullRowSelect'
    $g.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(245, 245, 245)
    foreach ($c in $columns) { [void]$g.Columns.Add($c, $c) }
    return $g
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'iCAN control - board parameters and variables'
$form.Width = 1150
$form.Height = 780
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

# ---- top bar --------------------------------------------------------------
$top = New-Object System.Windows.Forms.Panel
$top.Dock = 'Top'
$top.Height = 76
$form.Controls.Add($top)

$lblPort = New-Object System.Windows.Forms.Label
$lblPort.Text = 'Board port'
$lblPort.Location = New-Object System.Drawing.Point(12, 12)
$lblPort.AutoSize = $true
$top.Controls.Add($lblPort)

$cmbPort = New-Object System.Windows.Forms.ComboBox
$cmbPort.Location = New-Object System.Drawing.Point(12, 32)
$cmbPort.Width = 110
$cmbPort.DropDownStyle = 'DropDown'
$top.Controls.Add($cmbPort)
foreach ($p in ([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object)) { [void]$cmbPort.Items.Add($p) }
if ($Port) { $cmbPort.Text = $Port } elseif ($cmbPort.Items.Count) { $cmbPort.SelectedIndex = 0 }

$btnDetect = New-Object System.Windows.Forms.Button
$btnDetect.Text = 'Detect boards'
$btnDetect.Location = New-Object System.Drawing.Point(130, 30)
$btnDetect.Width = 110
$top.Controls.Add($btnDetect)

$btnConnect = New-Object System.Windows.Forms.Button
$btnConnect.Text = 'Connect'
$btnConnect.Location = New-Object System.Drawing.Point(248, 30)
$btnConnect.Width = 90
$top.Controls.Add($btnConnect)

$lblId = New-Object System.Windows.Forms.Label
$lblId.Text = 'not connected'
$lblId.Location = New-Object System.Drawing.Point(348, 34)
$lblId.AutoSize = $true
$lblId.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
$top.Controls.Add($lblId)

$btnParams = New-Object System.Windows.Forms.Button
$btnParams.Text = 'Read parameters'
$btnParams.Location = New-Object System.Drawing.Point(560, 30)
$btnParams.Width = 120
$top.Controls.Add($btnParams)

$btnVars = New-Object System.Windows.Forms.Button
$btnVars.Text = 'Read variables'
$btnVars.Location = New-Object System.Drawing.Point(686, 30)
$btnVars.Width = 120
$top.Controls.Add($btnVars)

$btnLive = New-Object System.Windows.Forms.Button
$btnLive.Text = 'Live: off'
$btnLive.Location = New-Object System.Drawing.Point(812, 30)
$btnLive.Width = 90
$top.Controls.Add($btnLive)

$btnExport = New-Object System.Windows.Forms.Button
$btnExport.Text = 'Export CSV'
$btnExport.Location = New-Object System.Drawing.Point(908, 30)
$btnExport.Width = 90
$top.Controls.Add($btnExport)

$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(560, 58)
$bar.Width = 560
$bar.Height = 12
$top.Controls.Add($bar)

# ---- tabs -----------------------------------------------------------------
$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$form.Controls.Add($tabs)

$tabParams = New-Object System.Windows.Forms.TabPage
$tabParams.Text = 'Parameters  0x00000-0x003FF'
$tabs.TabPages.Add($tabParams)
$gParams = New-Grid @('Addr', 'Name', 'Bits', 'Raw', 'Value', 'Unit', 'Note')
$tabParams.Controls.Add($gParams)

$tabVars = New-Object System.Windows.Forms.TabPage
$tabVars.Text = 'Variables  0x00800-0x01BFF'
$tabs.TabPages.Add($tabVars)
$gVars = New-Grid @('Addr', 'Name', 'Bits', 'Raw', 'Value', 'Unit', 'Note')
$tabVars.Controls.Add($gVars)

$tabLive = New-Object System.Windows.Forms.TabPage
$tabLive.Text = 'Live'
$tabs.TabPages.Add($tabLive)
$gLive = New-Grid @('Field', 'Value')
$gLive.Columns[0].FillWeight = 30
$gLive.Columns[1].FillWeight = 70
$tabLive.Controls.Add($gLive)

$tabCan = New-Object System.Windows.Forms.TabPage
$tabCan.Text = 'CAN bus (dongle)'
$tabs.TabPages.Add($tabCan)

$canTop = New-Object System.Windows.Forms.Panel
$canTop.Dock = 'Top'
$canTop.Height = 40
$tabCan.Controls.Add($canTop)

$lblDongle = New-Object System.Windows.Forms.Label
$lblDongle.Text = 'Dongle port'
$lblDongle.Location = New-Object System.Drawing.Point(8, 12)
$lblDongle.AutoSize = $true
$canTop.Controls.Add($lblDongle)

$txtDongle = New-Object System.Windows.Forms.TextBox
$txtDongle.Text = $Dongle
$txtDongle.Location = New-Object System.Drawing.Point(90, 9)
$txtDongle.Width = 90
$canTop.Controls.Add($txtDongle)

$btnCan = New-Object System.Windows.Forms.Button
$btnCan.Text = 'Connect / stop'
$btnCan.Location = New-Object System.Drawing.Point(190, 8)
$btnCan.Width = 120
$canTop.Controls.Add($btnCan)

$lblCanStats = New-Object System.Windows.Forms.Label
$lblCanStats.Text = '0 frames'
$lblCanStats.Location = New-Object System.Drawing.Point(320, 12)
$lblCanStats.AutoSize = $true
$canTop.Controls.Add($lblCanStats)

$rtbCan = New-Object System.Windows.Forms.RichTextBox
$rtbCan.Dock = 'Fill'
$rtbCan.Font = New-Object System.Drawing.Font('Consolas', 9)
$rtbCan.WordWrap = $false
$tabCan.Controls.Add($rtbCan)

$tabLog = New-Object System.Windows.Forms.TabPage
$tabLog.Text = 'Log'
$tabs.TabPages.Add($tabLog)
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Dock = 'Fill'
$txtLog.Multiline = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$tabLog.Controls.Add($txtLog)

function Log([string]$message) {
    $line = ('{0:HH:mm:ss}  {1}' -f (Get-Date), $message)
    $txtLog.AppendText($line + "`r`n")
    [System.Windows.Forms.Application]::DoEvents()
}

function Save-Grid($grid, [string]$path) {
    $rows = @()
    foreach ($r in $grid.Rows) {
        if ($r.IsNewRow) { continue }
        $rows += [pscustomobject]@{
            Addr  = $r.Cells[0].Value
            Name  = $r.Cells[1].Value
            Bits  = $r.Cells[2].Value
            Raw   = $r.Cells[3].Value
            Value = $r.Cells[4].Value
            Unit  = $r.Cells[5].Value
            Note  = $r.Cells[6].Value
        }
    }
    $rows | Export-Csv -LiteralPath $path -NoTypeInformation -Encoding UTF8
    return $rows.Count
}

# ---------------------------------------------------------------------------
# page reads
# ---------------------------------------------------------------------------

# $buf is 0x400 or 0x1400 bytes; the wire works in 16-byte blocks
function Read-Page([byte[]]$buf, [int]$base) {
    $blocks = [int]($buf.Length / 16)
    $ok = 0; $bad = 0
    $bar.Minimum = 0; $bar.Maximum = $blocks; $bar.Value = 0
    for ($i = 0; $i -lt $blocks; $i++) {
        $addr = $base + ($i * 16)
        $data = Read-Block $addr
        if ($null -ne $data) {
            # definitions are absolute-addressed, so the buffer is too (0x000 or 0x800 base)
            [Array]::Copy($data, 0, $buf, $addr, 16)
            $ok++
        } else {
            $bad++
        }
        if (($i % 8) -eq 0) {
            $bar.Value = [math]::Min($i, $blocks)
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    $bar.Value = 0
    return [pscustomobject]@{ Ok = $ok; Bad = $bad; Blocks = $blocks }
}

function Get-DefByName([string]$name) {
    foreach ($d in $script:Defs) { if ($d.Name -eq $name) { return $d } }
    return $null
}

# the fields VisuPC shows while polling (0x00800 + 0x00810)
function Update-Live {
    if ($null -eq $script:BoardSp) { return }
    $b800 = Read-Block 0x00800
    $b810 = Read-Block 0x00810
    if ($null -eq $b800 -and $null -eq $b810) { return }
    if ($null -ne $b800) { [Array]::Copy($b800, 0, $script:Vars, 0x800, 16) }
    if ($null -ne $b810) { [Array]::Copy($b810, 0, $script:Vars, 0x810, 16) }

    $rows = @()
    foreach ($name in @('DEFAUT', 'POS', 'POSPV', 'SECU', 'MOUVE1', 'MOUVE', 'VITESSE', 'BANDE', 'ECRANS', 'CPUMAX', 'CPUFREQ')) {
        $def = Get-DefByName $name
        if ($null -eq $def) { continue }
        $rows += ,@($name, (Format-Value $def $script:Vars) + '  (raw ' + (Format-Raw $def $script:Vars) + ')')
    }
    $gLive.Rows.Clear()
    foreach ($r in $rows) { $gLive.Rows.Add($r[0], $r[1]) | Out-Null }

    $fault = Get-DefByName 'DEFAUT'
    if ($fault) {
        $code = Get-RawValue $fault $script:Vars
        if ($null -ne $code) {
            $text = Get-EnumText '@DEFAUT' ([int]$code)
            if (-not $text) { $text = Get-EnumText 'Defaut' ([int]$code) }
            if ($text) { $gLive.Rows.Add('fault in words', $text) | Out-Null }
        }
    }
    [System.Windows.Forms.Application]::DoEvents()
}

# ---------------------------------------------------------------------------
# events
# ---------------------------------------------------------------------------

$btnDetect.Add_Click({
    Log 'probing every COM port at 9600 with frame 02 35 30 03 ...'
    $cmbPort.Items.Clear()
    $found = Find-Board
    if ($found.Count -eq 0) {
        Log 'no board answered'
        foreach ($p in ([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object)) { [void]$cmbPort.Items.Add($p) }
        return
    }
    foreach ($f in $found) {
        [void]$cmbPort.Items.Add($f.Port)
        Log ('board on ' + $f.Port + ' : ' + $f.Identity)
    }
    $cmbPort.SelectedIndex = 0
})

$btnConnect.Add_Click({
    try {
        Close-Board
        $name = $cmbPort.Text.Trim()
        if (-not $name) { Log 'pick a port first'; return }
        Open-Board $name
        $id = Get-Identity
        if ($id) {
            $script:Identity = $id
            $lblId.Text = $id + '  @' + $name + ' ' + $Baud + ' 8N1'
            Log ('connected: ' + $id)
        } else {
            $lblId.Text = 'no answer on ' + $name
            Log 'port opened but the board did not answer "50"'
        }
    } catch {
        Log ('connect failed: ' + $_.Exception.Message)
    }
})

$btnParams.Add_Click({
    if ($null -eq $script:BoardSp) { Log 'connect first'; return }
    try {
        Log 'reading parameters 0x00000-0x003FF (64 blocks)'
        $r = Read-Page $script:Params 0x000
        Fill-Grid $gParams 'Parametres' $script:Params
        Log ('parameters: {0}/{1} blocks ok, {2} failed' -f $r.Ok, $r.Blocks, $r.Bad)
        $tabs.SelectedTab = $tabParams
    } catch { Log ('read failed: ' + $_.Exception.Message) }
})

$btnVars.Add_Click({
    if ($null -eq $script:BoardSp) { Log 'connect first'; return }
    try {
        Log 'reading variables 0x00800-0x01BFF (320 blocks)'
        $r = Read-Page $script:Vars 0x800
        Fill-Grid $gVars 'Variables' $script:Vars
        Log ('variables: {0}/{1} blocks ok, {2} failed' -f $r.Ok, $r.Blocks, $r.Bad)
        $tabs.SelectedTab = $tabVars
    } catch { Log ('read failed: ' + $_.Exception.Message) }
})

$liveTimer = New-Object System.Windows.Forms.Timer
$liveTimer.Interval = 700
$liveTimer.Add_Tick({
    if ($script:Busy -or $null -eq $script:BoardSp) { return }
    $script:Busy = $true
    try { Update-Live } catch { } finally { $script:Busy = $false }
})

$btnLive.Add_Click({
    if ($liveTimer.Enabled) {
        $liveTimer.Stop()
        $btnLive.Text = 'Live: off'
        Log 'live polling stopped'
    } else {
        if ($null -eq $script:BoardSp) { Log 'connect first'; return }
        $liveTimer.Start()
        $btnLive.Text = 'Live: on'
        Log 'live polling 0x00800 + 0x00810 every 700 ms'
        $tabs.SelectedTab = $tabLive
    }
})

$btnExport.Add_Click({
    $grid = $null
    $suggest = 'ican-export.csv'
    if ($tabs.SelectedTab -eq $tabParams) { $grid = $gParams; $suggest = 'ican-parameters.csv' }
    elseif ($tabs.SelectedTab -eq $tabVars) { $grid = $gVars; $suggest = 'ican-variables.csv' }
    if ($null -eq $grid) { Log 'switch to the Parameters or Variables tab to export it'; return }

    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = 'CSV|*.csv'
    $dlg.FileName = $suggest
    $dlg.InitialDirectory = $script:OutDir
    if ($dlg.ShowDialog() -eq 'OK') {
        $n = Save-Grid $grid $dlg.FileName
        Log ('exported {0} rows to {1}' -f $n, $dlg.FileName)
    }
})

# ---- CAN tab: drive the ESP32-S3 dongle (SLCAN) ---------------------------
$canTimer = New-Object System.Windows.Forms.Timer
$canTimer.Interval = 60
$script:CanBuffer = ''
$canTimer.Add_Tick({
    if ($null -eq $script:Dongle) { return }
    try { $script:CanBuffer += $script:Dongle.ReadExisting() } catch { return }
    $added = 0
    while ($true) {
        $i = $script:CanBuffer.IndexOf("`r")
        if ($i -lt 0) { break }
        $line = $script:CanBuffer.Substring(0, $i).Replace("`n", '').Trim()
        $script:CanBuffer = $script:CanBuffer.Substring($i + 1)
        if (-not $line) { continue }
        if ($line.Length -ge 6 -and ($line[0] -ceq 't' -or $line[0] -ceq 'T')) {
            $script:CanCount++
            $id = $line.Substring(1, 3)
            $dlc = $line.Substring(4, 1)
            $data = ($line.Substring(5) -replace '(..)', '$1 ').Trim()
            $rtbCan.AppendText(('{0:HH:mm:ss.fff}  {1}  [{2}] {3}' -f (Get-Date), $id, $dlc, $data) + "`r`n")
            $added++
            if ($rtbCan.Lines.Count -gt 800) {
                $rtbCan.Text = ($rtbCan.Lines[400..($rtbCan.Lines.Count - 1)]) -join "`r`n"
            }
        }
    }
    if ($added) {
        $lblCanStats.Text = ('{0} frames' -f $script:CanCount)
        $rtbCan.SelectionStart = $rtbCan.TextLength
        $rtbCan.ScrollToCaret()
    }
})

$btnCan.Add_Click({
    if ($script:Dongle) {
        try { $script:Dongle.Write("C`r") } catch { }
        try { $script:Dongle.Close(); $script:Dongle.Dispose() } catch { }
        $script:Dongle = $null
        $canTimer.Stop()
        Log 'dongle disconnected'
        return
    }
    try {
        $name = $txtDongle.Text.Trim()
        $sp = New-Object System.IO.Ports.SerialPort $name, 115200, 'None', 8, 'One'
        $sp.ReadTimeout = 100
        $sp.DtrEnable = $false      # ESP32-S3: DTR/RTS are the reset straps
        $sp.RtsEnable = $false
        $sp.Open()
        $script:Dongle = $sp
        foreach ($c in @('C', 'S3', 'O')) { $sp.Write($c + "`r"); Start-Sleep -Milliseconds 120 }
        Start-Sleep -Milliseconds 150
        $sp.DiscardInBuffer()
        $script:CanCount = 0
        $canTimer.Start()
        Log ('dongle connected on ' + $name + ' at 100 kbit/s')
    } catch {
        Log ('dongle failed: ' + $_.Exception.Message)
    }
})

# ---------------------------------------------------------------------------
# start
# ---------------------------------------------------------------------------

try {
    $n = Import-Definitions
    Log ('definitions loaded: ' + $n + ' fields, ' + $script:Enums.Count + ' enum tables')
} catch {
    Log ('ERROR: ' + $_.Exception.Message)
    [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'iCAN control')
}

$form.Add_Shown({
    if ($Port) { $btnConnect.PerformClick() }
    else { $btnDetect.PerformClick() }
})

$form.Add_FormClosing({
    $liveTimer.Stop()
    $canTimer.Stop()
    if ($script:Dongle) {
        try { $script:Dongle.Write("C`r") } catch { }
        try { $script:Dongle.Close() } catch { }
    }
    Close-Board
})

if ($SelfTest) {
    # headless check: identify, read the parameter page, decode, export, exit.
    $result = @()
    $result += ('definitions: ' + $script:Defs.Count + ' fields, ' + $script:Enums.Count + ' enum tables')
    $target = $Port
    if (-not $target) {
        $found = @(Find-Board)
        $result += ('detect: ' + $found.Count + ' board(s)')
        if ($found.Count) { $target = $found[0].Port }
        if ($script:DetectErrors -and $script:DetectErrors.Count) {
            $result += 'port errors:'
            $result += ($script:DetectErrors | ForEach-Object { '  ' + $_ })
        }
        if ($script:DetectLog -and $script:DetectLog.Count) {
            $result += 'port probes:'
            $result += ($script:DetectLog | ForEach-Object { '  ' + $_ })
        }
    }
    if (-not $target) {
        $result += 'no board found'
    } else {
        Open-Board $target
        $id = Get-Identity
        $result += ('identity on ' + $target + ' : ' + $id)
        $r = Read-Page $script:Params 0x000
        $result += ('parameters: ' + $r.Ok + '/' + $r.Blocks + ' blocks, ' + $r.Bad + ' failed')
        Fill-Grid $gParams 'Parametres' $script:Params
        $result += ('grid rows: ' + $gParams.Rows.Count)
        foreach ($name in @('NBNIV', 'NIVREC', 'PASBANDE', 'TPV', 'BOUPAL', 'BOUCAB')) {
            $def = Get-DefByName $name
            if ($def) { $result += ('  ' + $name + ' = ' + (Format-Value $def $script:Params) + '  (' + (Format-Raw $def $script:Params) + ')') }
        }
        $csv = Join-Path $script:OutDir 'icangui-selftest.csv'
        $n = Save-Grid $gParams $csv
        $result += ('exported ' + $n + ' rows to ' + $csv)
        Update-Live
        foreach ($name in @('DEFAUT', 'POS', 'MOUVE1', 'CPUMAX')) {
            $def = Get-DefByName $name
            if ($def) { $result += ('  live ' + $name + ' = ' + (Format-Value $def $script:Vars) + '  (' + (Format-Raw $def $script:Vars) + ')') }
        }
        Close-Board
    }
    $result | ForEach-Object { Write-Output $_ }
    return
}

[void]$form.ShowDialog()






