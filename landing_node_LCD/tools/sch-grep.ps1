#
#  sch-grep.ps1 -- pull readable records out of an Altium .SchDoc (an OLE compound file) and look for
#  named pins / net labels. Altium stores pin names, designators and net labels as plain ASCII and
#  UTF-16 text inside the binary, so a token search with context is enough to trace a connector.
#
#      powershell -File tools\sch-grep.ps1 -Path <file.SchDoc> [-Tokens PROGRAM,USB,PA9]
#
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string[]]$Tokens = @('PROGRAM', 'MINIUSB', 'MiniUSB', 'USB', 'PA9', 'PA10', 'PA11', 'PA12',
                          'BOOT0', 'NRST', 'RXD', 'TXD', 'USART1', 'D+', 'D-', 'VBUS'),
    [int]$Context = 70,
    [int]$MaxPerToken = 14
)

$out = 'D:\Projects\Autinor\tools\out\sch-grep.txt'
Set-Content -LiteralPath $out -Value ('=== ' + (Split-Path $Path -Leaf) + '  ' + (Get-Date).ToString('HH:mm:ss')) -Encoding utf8

$bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
# ASCII pass: Altium's text records are ASCII; a second pass as UTF-16LE catches the wide strings
$ascii = [Text.Encoding]::GetEncoding(28591).GetString($bytes)        # Latin-1: 1 byte = 1 char, no loss
$wide = [Text.Encoding]::Unicode.GetString($bytes)

foreach ($t in $Tokens) {
    $hits = New-Object 'System.Collections.Generic.List[string]'
    foreach ($pair in @(@('ascii', $ascii), @('wide', $wide))) {
        $text = $pair[1]; $tag = $pair[0]
        $start = 0
        $count = 0
        while ($count -lt $MaxPerToken) {
            $i = $text.IndexOf($t, $start, [StringComparison]::OrdinalIgnoreCase)
            if ($i -lt 0) { break }
            $from = [Math]::Max(0, $i - $Context)
            $len = [Math]::Min($Context * 2, $text.Length - $from)
            $snip = $text.Substring($from, $len)
            # keep only printable characters so the record structure shows through
            $snip = -join ($snip.ToCharArray() | ForEach-Object { if ([int]$_ -ge 32 -and [int]$_ -lt 127) { $_ } else { '.' } })
            $line = '  [' + $tag + '] ...' + $snip + '...'
            if (-not $hits.Contains($line)) { $hits.Add($line) }
            $start = $i + $t.Length
            $count++
        }
    }
    Add-Content -LiteralPath $out -Value ('--- ' + $t + '  (' + $hits.Count + ' context(s)) ---')
    foreach ($h in $hits) { Add-Content -LiteralPath $out $h }
}

Add-Content -LiteralPath $out '=== done'
Get-Content -LiteralPath $out | Select-Object -First 12
