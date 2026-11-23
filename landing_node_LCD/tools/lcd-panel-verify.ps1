#
#  lcd-panel-verify.ps1 -- exercise the GUI's pack upload and show what the NODE answers.
#
#      powershell -File tools\lcd-panel-verify.ps1 [-Pack <PK01.bin>] [-Port COM5]
#
#  Posts the pack to /panel/lcd?via=uart and prints the JSON the server returns: the sender's report
#  plus the IDENT the server now asks the node for afterwards (objects / maps / mode). That IDENT is
#  the only trustworthy "the graphics are really in there" signal.
#
param(
    [string]$Pack = 'D:\Projects\Autinor\tools\out\lcd-pack-151844.bin',
    [string]$Port = 'COM5',
    [string]$Url  = 'http://127.0.0.1:8088/panel/lcd'
)

$out = 'D:\Projects\Autinor\tools\out\lcd-verify.json'
$b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($Pack))
$uri = $Url + '?via=uart&port=' + $Port
try {
    $r = (Invoke-WebRequest -Uri $uri -Method POST -Body $b64 -UseBasicParsing -TimeoutSec 120).Content
} catch {
    $r = '{"ok":false,"error":"' + $_.Exception.Message.Replace('"', "'") + '"}'
}
Set-Content -LiteralPath $out -Value $r -Encoding ascii
Write-Output $r
