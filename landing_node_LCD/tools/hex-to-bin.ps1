#
#  hex-to-bin.ps1 -- convert an Intel HEX file into the raw .bin the ROM-loader flasher expects,
#                    checking every record and refusing an image that is not at the right address.
#
#      powershell -File tools\hex-to-bin.ps1 -Hex firmware\out\lcdnode-full.hex
#      powershell -File tools\hex-to-bin.ps1 -Hex C:\tmp\upload.hex -Bin C:\tmp\upload.bin -Base 0x08000000
#
#  The flasher (tools\ftdi-flash.ps1) writes a .bin starting at 0x08000000, so a .hex has to be
#  flattened first. Records of type 00 (data), 01 (EOF), 02 (extended segment) and 04 (extended linear)
#  are handled; type 03/05 (start address) are ignored. Overlapping data, a bad record checksum, or a
#  first byte anywhere other than -Base are all errors rather than silent truncation.
#
#  Output: exactly one JSON line on stdout, so a caller (the flash page) can parse it.
#          {"ok":true,"bin":"...","size":21220,"lo":"0x08000000","hi":"0x080052E3","records":832}
#          {"ok":false,"error":"..."}
#
param(
    [Parameter(Mandatory = $true)][string]$Hex,
    [string]$Bin,
    [uint32]$Base = 0x08000000,
    [int]$Span = 262144,           # 256 KB guard: the biggest part we might ever flash is 128 KB
    [switch]$AllowAnyBase
)

function Emit($obj) { Write-Output ($obj | ConvertTo-Json -Compress); }

try {
    if (-not (Test-Path -LiteralPath $Hex)) { Emit @{ ok = $false; error = 'hex not found: ' + $Hex }; exit 1 }
    if (-not $Bin) { $Bin = [System.IO.Path]::ChangeExtension($Hex, '.bin') }

    $bytes = @{}                   # address -> byte
    $upper = [uint32]0
    $records = 0
    $lo = [uint32]::MaxValue
    $hi = [uint32]0
    $sawEOF = $false
    $lineNo = 0

    foreach ($raw in [System.IO.File]::ReadLines($Hex)) {
        $lineNo++
        $line = $raw.Trim()
        if ($line -eq '') { continue }
        if (-not $line.StartsWith(':')) { Emit @{ ok = $false; error = 'line ' + $lineNo + ': not an Intel HEX record' }; exit 1 }

        $body = $line.Substring(1)
        if (($body.Length % 2) -ne 0) { Emit @{ ok = $false; error = 'line ' + $lineNo + ': odd number of hex digits' }; exit 1 }

        $rec = New-Object byte[] ($body.Length / 2)
        for ($i = 0; $i -lt $rec.Length; $i++) {
            $rec[$i] = [Convert]::ToByte($body.Substring($i * 2, 2), 16)
        }
        if ($rec.Length -lt 5) { Emit @{ ok = $false; error = 'line ' + $lineNo + ': record too short' }; exit 1 }

        $len = [int]$rec[0]
        if ($rec.Length -ne ($len + 5)) {
            Emit @{ ok = $false; error = 'line ' + $lineNo + ': length byte says ' + $len + ' but the record carries ' + ($rec.Length - 5) }; exit 1
        }
        $sum = 0
        foreach ($b in $rec) { $sum = ($sum + [int]$b) -band 0xFF }
        if ($sum -ne 0) { Emit @{ ok = $false; error = 'line ' + $lineNo + ': checksum error' }; exit 1 }

        $off = ([int]$rec[1] -shl 8) -bor [int]$rec[2]
        $typ = [int]$rec[3]
        $records++

        switch ($typ) {
            0x00 {
                $a = $upper + [uint32]$off
                for ($k = 0; $k -lt $len; $k++) {
                    $addr = $a + [uint32]$k
                    if ($bytes.ContainsKey($addr)) {
                        Emit @{ ok = $false; error = ('line ' + $lineNo + ': address 0x' + $addr.ToString('X8') + ' appears twice') }
                        exit 1
                    }
                    $bytes[$addr] = $rec[4 + $k]
                    if ($addr -lt $lo) { $lo = $addr }
                    if ($addr -gt $hi) { $hi = $addr }
                }
            }
            0x01 { $sawEOF = $true }
            0x02 {
                if ($len -ne 2) { Emit @{ ok = $false; error = 'line ' + $lineNo + ': bad segment record' }; exit 1 }
                $upper = (([uint32]$rec[4] -shl 8) -bor [uint32]$rec[5]) -shl 4
            }
            0x04 {
                if ($len -ne 2) { Emit @{ ok = $false; error = 'line ' + $lineNo + ': bad linear-address record' }; exit 1 }
                $upper = (([uint32]$rec[4] -shl 8) -bor [uint32]$rec[5]) -shl 16
            }
            0x03 { }
            0x05 { }
            default {
                Emit @{ ok = $false; error = 'line ' + $lineNo + ': unsupported record type 0x' + $typ.ToString('X2') }
                exit 1
            }
        }
        if ($typ -eq 0x01) { break }
    }

    if ($records -eq 0) { Emit @{ ok = $false; error = 'the file holds no records' }; exit 1 }
    if (-not $sawEOF) { Emit @{ ok = $false; error = 'no end-of-file record (truncated file?)' }; exit 1 }
    if ($lo -eq [uint32]::MaxValue) { Emit @{ ok = $false; error = 'the file holds no data records' }; exit 1 }
    if (-not $AllowAnyBase -and $lo -ne $Base) {
        Emit @{ ok = $false; error = ('the image starts at 0x' + $lo.ToString('X8') + ' but the flasher writes 0x' + $Base.ToString('X8') + ' (merge boot+app first: tools\mk-flash-image.ps1)') }
        exit 1
    }
    if (($hi - $lo) -ge $Span) { Emit @{ ok = $false; error = 'the image spans more than ' + $Span + ' bytes' }; exit 1 }

    $size = [int]($hi - $lo) + 1
    $out = New-Object byte[] $size
    for ($i = 0; $i -lt $size; $i++) {
        $addr = $lo + [uint32]$i
        if ($bytes.ContainsKey($addr)) { $out[$i] = $bytes[$addr] } else { $out[$i] = 0xFF }   # gaps read as erased flash
    }

    $dir = [System.IO.Path]::GetDirectoryName($Bin)
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllBytes($Bin, $out)

    Emit @{
        ok      = $true
        bin     = $Bin
        size    = $size
        lo      = ('0x' + $lo.ToString('X8'))
        hi      = ('0x' + $hi.ToString('X8'))
        records = $records
    }
} catch {
    Emit @{ ok = $false; error = $_.Exception.Message }
    exit 1
}
