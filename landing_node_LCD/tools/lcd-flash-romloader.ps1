#
#  lcd-flash-romloader.ps1 -- flash an STM32F103 node through the FACTORY ROM bootloader over UART.
#
#      powershell -File tools\lcd-flash-romloader.ps1 -Port COM5 -Image boot.bin
#      powershell -File tools\lcd-flash-romloader.ps1 -Port COM5 -Image boot.bin -DryRun
#
#  This is the vendor's own method: their Programmer20-8-1400.exe is a .NET app that drives the
#  FT232R through FTD2XX and speaks exactly this protocol (strings: STM32_CMD_INIT, STM32_ACK,
#  SendMemCommand). Doing it through the Windows COM port needs no ftd2xx.dll and no vendor tool.
#
#  On the board: BOOT0 = 1, pulse RESET. Serial = 115200, **8 data + EVEN parity + 1 stop**
#  (the ROM loader ignores 8N1). Protocol: ST AN3155.
#
#      0x7F                 -> 0x79                        sync
#      0x00 GET             -> N, version, cmds, 0x79       capability list
#      0x43 ERASE extended  -> 0x79, FF 00, 0x79            global erase
#      0x31 WRITE MEMORY    -> 0x79, addr+cks, n-1/n^, data+cks, 0x79   (<=256 B)
#      0x21 GO              -> 0x79, addr+cks, 0x79         start the image
#
[CmdletBinding()]
param(
    [string] $Port   = '',
    [string] $Image  = '',
    [string] $Base   = '0x08000000',
    [int]    $Baud   = 115200,
    [int]    $WaitSec = 20,
    [switch] $NoErase,
    [switch] $NoGo,
    [switch] $DryRun
)

$ACK = 0x79
$NAK = 0x1F

function Fail([string]$m) { Write-Host ('ERROR: ' + $m) -ForegroundColor Red; exit 1 }

if (-not $Image) { Fail 'give -Image <file.bin> (raw binary)' }
if (-not (Test-Path -LiteralPath $Image)) { Fail ('no such file: ' + $Image) }
$bin = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Image).Path)
if ($bin.Length -eq 0) { Fail 'image is empty' }
$baseAddr = [Convert]::ToUInt32($Base, 16)

function Cks([byte[]]$b) { $x = 0; foreach ($v in $b) { $x = $x -bxor $v }; return [byte]$x }
function AddrBytes([UInt32]$a) {
    return [byte[]]@((($a -shr 24) -band 0xFF), (($a -shr 16) -band 0xFF), (($a -shr 8) -band 0xFF), ($a -band 0xFF))
}

$chunks = [Math]::Ceiling($bin.Length / 256.0)
Write-Host ('image : ' + $Image + '  ' + $bin.Length + ' B  ->  ' + $chunks + ' block(s), base ' + $Base) -ForegroundColor Cyan

if ($DryRun) {
    Write-Host ''
    Write-Host 'frames this tool would send:'
    Write-Host '  7F                            sync'
    Write-Host '  00                            GET (read the command table)'
    if (-not $NoErase) { Write-Host '  43 FF 00                      ERASE extended (global)' }
    for ($i = 0; $i -lt [Math]::Min(2, $chunks); $i++) {
        $a = AddrBytes ($baseAddr + $i * 256)
        $n = [Math]::Min(256, $bin.Length - $i * 256)
        Write-Host ('  31 ' + (($a | ForEach-Object { $_.ToString('X2') }) -join ' ') + ' ' + (Cks $a).ToString('X2') +
                    '  n-1=' + ($n - 1).ToString('X2') + ' n^=' + ((255 - ($n - 1))).ToString('X2') + ' + ' + $n + ' B + cksum')
    }
    if ($chunks -gt 2) { Write-Host ('  ... ' + ($chunks - 2) + ' more block(s)') }
    if (-not $NoGo) { Write-Host '  21 <base>+cks                 GO' }
    Write-Host ''
    Write-Host ('dry run: nothing sent. Wire time at ' + $Baud + ' 8E1: ~' + [Math]::Round($bin.Length / ($Baud / 10.0), 1) + ' s + page erase')
    exit 0
}

if (-not $Port) {
    $ports = [System.IO.Ports.SerialPort]::GetPortNames()
    if ($ports.Count -eq 1) { $Port = $ports[0] } else { Fail ('give -Port <COMx>. ports: ' + ($ports -join ', ')) }
}

$sp = $null
try {
    $sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, 'Even', 8, 'One'
    $sp.ReadTimeout = 2000
    $sp.WriteTimeout = 3000
    $sp.DtrEnable = $false          # never reset the target through the adapter
    $sp.RtsEnable = $false
    $sp.Open()
} catch {
    Fail ('cannot open ' + $Port + ': ' + $_.Exception.Message)
}

function Get-Ack([string]$what, [int]$timeout = 2000) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeout) {
        if ($sp.BytesToRead -gt 0) {
            $b = $sp.ReadByte()
            if ($b -eq $ACK) { return }
            if ($b -eq $NAK) { Fail ($what + ': NAK from the bootloader') }
            if ($b -ge 0) { Fail ($what + ': unexpected byte 0x' + $b.ToString('X2')) }
        }
        Start-Sleep -Milliseconds 2
    }
    Fail ($what + ': no answer (BOOT0 high? RESET pulsed? TX/RX swapped?)')
}

function Send([byte[]]$bytes) { $sp.Write($bytes, 0, $bytes.Length); $sp.BaseStream.Flush() }

try {
    Write-Host ('syncing on ' + $Port + ' at ' + $Baud + ' 8E1 (waiting up to ' + $WaitSec + ' s) ...') -ForegroundColor Cyan
    Write-Host '  >>> set BOOT0 HIGH and press RESET now <<<' -ForegroundColor Yellow

    # Patient sync: keep offering 0x7F so the operator has time to press RESET after starting this.
    #   0x79 (ACK) = the loader just started and wants the sync byte: we are in.
    #   0x1F (NAK) = the loader is ALREADY in command mode (e.g. a previous run left it there, with no
    #                reset since). It does not need a sync at all - go straight to GET. Ignoring the NAK
    #                is what made a second flash attempt in the same power cycle hang forever.
    $synced = $false
    $already = $false
    $deadline = (Get-Date).AddSeconds([Math]::Max(3, $WaitSec))
    while (-not $synced -and (Get-Date) -lt $deadline) {
        Send ([byte[]](0x7F))
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $synced -and $sw.ElapsedMilliseconds -lt 250) {
            if ($sp.BytesToRead -gt 0) {
                $b = $sp.ReadByte()
                if ($b -eq $ACK) { $synced = $true }
                elseif ($b -eq $NAK) { $synced = $true; $already = $true }
            }
            Start-Sleep -Milliseconds 2
        }
    }
    if (-not $synced) {
        Fail 'no sync. BOOT0 must be HIGH while RESET is released, TX/RX crossed, GND shared, 8E1.'
    }
    if ($already) { Write-Host '  bootloader already in command mode (no reset needed)' -ForegroundColor Green }
    else          { Write-Host '  bootloader answered' -ForegroundColor Green }
    $sp.DiscardInBuffer()                              # a sync retry may have left a byte behind

    Send ([byte[]](0x00)); Send ([byte[]](0xFF))       # GET + its checksum
    Get-Ack 'GET'
    $n = $sp.ReadByte()
    $ver = $sp.ReadByte()
    $cmds = @()
    for ($i = 0; $i -lt $n; $i++) { $cmds += $sp.ReadByte() }
    Get-Ack 'GET end'
    Write-Host ('  bootloader 0x' + $ver.ToString('X2') + ', ' + $n + ' commands: ' +
                (($cmds | ForEach-Object { $_.ToString('X2') }) -join ' '))
    # AN3155 GET reply is exactly: ACK, N, version, N commands, ACK - there is NO second trailing ACK.
    # 'GET end' above consumed it; waiting for another one deadlocks every flash.

    # ---- chip identity + protection state, before touching the flash (all non-destructive) ----
    # Measured on this board through this same adapter:
    #   0x02 -> 79 01 04 10 79   PID 0x0410 = STM32F103 medium density
    #   0x01 -> 79 22 00 00 79   version 2.2, two protection bytes, both 0x00 = unprotected
    # Note the 0x01 reply carries NO length byte (the GET reply does), so dump raw bytes and interpret
    # them by content instead of assuming a fixed layout.
    function Ask([byte[]]$cmd, [int]$ms) {
        $sp.DiscardInBuffer()
        Send $cmd
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $got = @()
        while ($sw.ElapsedMilliseconds -lt $ms) {
            if ($sp.BytesToRead -gt 0) { $got += $sp.ReadByte() }
            Start-Sleep -Milliseconds 2
        }
        return , $got
    }

    $id = Ask ([byte[]](0x02, 0xFD)) 800
    if ($id.Count -ge 4 -and $id[0] -eq $ACK) {
        $partId = ([int]$id[2] -shl 8) -bor [int]$id[3]
        $pname = switch ($partId) {
            0x0410 { 'STM32F103 medium density' }
            0x0414 { 'STM32F103 high density' }
            default { 'unknown part' }
        }
        Write-Host ('  chip   : PID 0x' + $partId.ToString('X4') + '  (' + $pname + ')') -ForegroundColor Green
    } else {
        Write-Host ('  0x02 Get ID: ' + (($id | ForEach-Object { ([int]$_).ToString('X2') }) -join ' ')) -ForegroundColor Yellow
    }

    $st = Ask ([byte[]](0x01, 0xFE)) 800
    if ($st.Count -ge 4 -and $st[0] -eq $ACK) {
        $prot = ''
        if ($st.Count -ge 5) { $prot = 'read 0x' + ([int]$st[2]).ToString('X2') + ', write 0x' + ([int]$st[3]).ToString('X2') }
        Write-Host ('  loader : version 0x' + ([int]$st[1]).ToString('X2') + '  protection ' + $prot +
                    $(if ($prot -match 'read 0x00, write 0x00') { '  (unprotected)' } else { '' })) -ForegroundColor Green
        if ($prot -match 'write 0x(?!00)') {
            Write-Host '  the flash is WRITE-PROTECTED - that alone makes every erase framing NAK (0x73 first)' -ForegroundColor Yellow
        }
    } else {
        Write-Host ('  0x01 status: ' + (($st | ForEach-Object { ([int]$_).ToString('X2') }) -join ' ')) -ForegroundColor Yellow
    }
    $sp.DiscardInBuffer()

    if (-not $NoErase) {
        Write-Host '  erasing ...'

        # The erase framing differs between STM32 bootloader families and there is no way to ask the
        # chip which it wants. What they have in common: whatever the grouping, the chip answers with
        # exactly three ACKs (one per argument group, then one when the erase has finished). So try the
        # variants in order and keep the first that produces three ACKs.
        #   F1 (AN3155):      43 BC            then FF 00      (mass erase)
        #   older F1:         43               then FF 00
        #   F2/F4 style:      43 FF 00         (one burst)
        #   some F1:          43 BC then FF then 00
        $variants = @(
            @{ name = '43 BC + FF 00';    groups = @( @(0x43, 0xBC), @(0xFF, 0x00) ) },
            @{ name = '43 + FF 00';       groups = @( @(0x43),       @(0xFF, 0x00) ) },
            @{ name = '43 FF 00';         groups = @( @(0x43, 0xFF, 0x00) ) },
            @{ name = '43 BC + FF + 00';  groups = @( @(0x43, 0xBC), @(0xFF), @(0x00) ) }
        )

        $erased = $false
        foreach ($v in $variants) {
            # drain anything pending from a previous failed attempt
            $sp.DiscardInBuffer()
            Start-Sleep -Milliseconds 20

            $ok = $true
            $why = ''
            foreach ($g in $v.groups) {
                Send ([byte[]]$g)
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $acked = $false
                $nakd = $false
                while (-not $acked -and -not $nakd -and $sw.ElapsedMilliseconds -lt 3000) {
                    if ($sp.BytesToRead -gt 0) {
                        $b = $sp.ReadByte()
                        if ($b -eq $ACK) { $acked = $true }
                        elseif ($b -eq $NAK) { $nakd = $true }
                    }
                    Start-Sleep -Milliseconds 2
                }
                if (-not $acked) {
                    $ok = $false
                    $why = $(if ($nakd) { 'NAK' } else { 'no answer (chip reset or left the loader?)' })
                    break
                }
            }
            if ($ok) {
                # the erase itself now runs: wait for its ACK
                $sw = [Diagnostics.Stopwatch]::StartNew()
                while ($sw.ElapsedMilliseconds -lt 30000) {
                    if ($sp.BytesToRead -gt 0) {
                        $b = $sp.ReadByte()
                        if ($b -eq $ACK) { $erased = $true; break }
                        if ($b -eq $NAK) { break }
                    }
                    Start-Sleep -Milliseconds 5
                }
            }
            if ($erased) {
                Write-Host ('  erased (framing: ' + $v.name + ')') -ForegroundColor Green
                break
            }
            Write-Host ('  framing ' + $v.name + ' refused: ' + $why) -ForegroundColor Yellow
        }
        if (-not $erased) { Fail 'erase: none of the four known framings was accepted' }
    }

    $off = 0; $block = 0
    while ($off -lt $bin.Length) {
        $n = [Math]::Min(256, $bin.Length - $off)
        $addr = $baseAddr + $off
        $a = AddrBytes $addr
        Send ([byte[]](0x31)); Get-Ack ('write @0x' + $addr.ToString('X8'))
        Send ($a + [byte[]]@((Cks $a))); Get-Ack 'address'
        $data = New-Object byte[] $n
        [Array]::Copy($bin, $off, $data, 0, $n)
        Send ([byte[]]@([byte](($n - 1) -band 0xFF), [byte]((255 - ($n - 1)) -band 0xFF)))
        Send ($data + [byte[]]@((Cks $data)))
        Get-Ack ('block ' + $block) 5000
        $off += $n; $block++
        if (($block % 16) -eq 0) { Write-Host ('    ' + $off + ' / ' + $bin.Length + ' B') }
    }
    Write-Host ('  wrote ' + $bin.Length + ' B in ' + $block + ' block(s)') -ForegroundColor Green

    if (-not $NoGo) {
        $a = AddrBytes $baseAddr
        Send ([byte[]](0x21)); Get-Ack 'GO'
        Send ($a + [byte[]]@((Cks $a))); Get-Ack 'GO address'
        Write-Host '  GO sent - image running (BOOT0 back low + reset for a normal start)' -ForegroundColor Green
    }
} finally {
    try { if ($sp.IsOpen) { $sp.Close() } } catch { }
    try { $sp.Dispose() } catch { }
}
