# pdftext.ps1 -- pull the text out of a vendor PDF with no external tools
#
#   powershell -ExecutionPolicy Bypass -File tools\pdftext.ps1 -Path "...\visupc_en.pdf" -Out ...
#
# Why: the documentation that matters for this project ships as PDFs (the VisuPC manual), and
# there is no pdftotext / iText on the machines used here. Word can open a PDF, but it re-flows
# it through a converter that hung for several minutes on a 2003-era 1.2 MB file (and left a
# WINWORD process behind). This walks the PDF the dumb way instead: every FlateDecode stream is
# inflated with .NET and the text show operators (Tj / TJ) are collected. Good enough for the
# older, simply-encoded manuals; it prints nothing for pages that use fonts with custom
# encodings, which is why the output is a readable approximation, not a faithful copy.
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$Out,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression

if (-not (Test-Path -LiteralPath $Path)) { throw "not found: $Path" }
if (-not $Out) { $Out = [System.IO.Path]::ChangeExtension($Path, '.txt') }

$bytes = [System.IO.File]::ReadAllBytes($Path)
$sw    = [Diagnostics.Stopwatch]::StartNew()
$errs  = New-Object System.Collections.ArrayList
$sbOut = New-Object System.Text.StringBuilder
$enc   = [System.Text.Encoding]::GetEncoding(28591)      # Latin-1; no .Latin1 property on .NET Framework

function Inflate([byte[]]$data) {
    try {
        [int]$total = $data.Length
        [int]$count = $total - 2                            # skip the 2-byte zlib header
        $ms  = [System.IO.MemoryStream]::new($data, 2, $count)
        $ds  = [System.IO.Compression.DeflateStream]::new($ms, [System.IO.Compression.CompressionMode]::Decompress)
        $res = [System.IO.MemoryStream]::new()
        [byte[]]$buf = [byte[]]::new(16384)
        while (($got = $ds.Read($buf, 0, $buf.Length)) -gt 0) { $res.Write($buf, 0, $got) }
        $ds.Dispose(); $ms.Dispose()
        return $res.ToArray()
    } catch {
        [void]$errs.Add($_.Exception.Message)
        return $null
    }
}

$text     = $enc.GetString($bytes)
$pos      = 0
$streams  = 0
$inflated = 0

while (($i = $text.IndexOf('stream', $pos)) -ge 0) {
    $j = $text.IndexOf('endstream', $i)
    if ($j -lt 0) { break }

    $hdr   = $text.Substring([Math]::Max(0, $i - 300), [Math]::Min(300, $i))
    $start = $i + 6
    if ($text[$start] -eq "`r") { $start++ }
    if ($text[$start] -eq "`n") { $start++ }

    $len = $j - $start
    if ($len -gt 0 -and $hdr -match 'FlateDecode') {
        $streams++
        [byte[]]$body = [byte[]]::new($len)
        [Array]::Copy($bytes, $start, $body, 0, $len)
        $inf = Inflate $body
        if ($null -ne $inf) {
            $inflated++
            $s = $enc.GetString($inf)
            # text show operators, plus markers for the positioning operators that end a line
            foreach ($m in [regex]::Matches($s, '\((?:\\.|[^\\()])*\)\s*(?:Tj|TJ)|T\*|Td|TD|ET')) {
                if ($m.Value -match '^\((.*)\)\s*T') {
                    $raw = $matches[1] -replace '\\\(', '(' -replace '\\\)', ')' -replace '\\\\', '\'
                    [void]$sbOut.Append($raw)
                } else {
                    [void]$sbOut.Append("`n")
                }
            }
            [void]$sbOut.Append("`n")
        }
    }
    $pos = $j + 9
}

Set-Content -LiteralPath $Out -Value $sbOut.ToString() -Encoding UTF8

if (-not $Quiet) {
    Write-Output ('pdf        : {0} ({1} bytes)' -f (Split-Path -Leaf $Path), $bytes.Length)
    Write-Output ('streams    : {0} FlateDecode, {1} inflated' -f $streams, $inflated)
    Write-Output ('text       : {0} chars -> {1}' -f $sbOut.Length, $Out)
    Write-Output ('elapsed    : {0:N1} s' -f $sw.Elapsed.TotalSeconds)
    if ($errs.Count) { Write-Output ('first error: {0}' -f $errs[0]) }
}
