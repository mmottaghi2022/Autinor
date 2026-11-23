#
#  ftdi-dll.ps1 -- make ftd2xx.dll usable on any machine, then tell the caller where it is.
#
#      . (Join-Path $PSScriptRoot 'ftdi-dll.ps1') -Caller $PSCommandPath
#
#  The FTDI scripts (ftdi-flash.ps1, ftdi-boot.ps1, ftdi-arm*.ps1) talk to the PROGRAM lead through the
#  D2XX API, and three different things stop that dead, all of them machine setup rather than code:
#
#    1. no FTDI driver installed: "Unable to load DLL 'ftd2xx.dll': The specified module could not be
#       found" - the CDM driver puts ftd2xx.dll in System32, a fresh machine has no such file;
#    2. only the VENDOR's copy is around (can IO landing node\Programmer 1400-08-20\CDM-...\i386\
#       ftd2xx.dll) and it is 32-BIT: a 64-bit PowerShell cannot load it, and D2XX cannot be mixed;
#    3. the DLL exists but is not on the process' search path, so DllImport does not find it.
#
#  Order used here: the System32 copy when the CDM driver is installed; otherwise the vendored copy -
#  re-launching the caller under 32-bit PowerShell (SysWOW64) when only the i386 file is available; then
#  SetDllDirectory()/PATH so the caller's own [DllImport("ftd2xx.dll")] resolves.
#
#  On return (dot-sourced, so plain variables in the caller's scope):
#      $FtdiDll      full path of the DLL that will be used  ('' = System32, nothing was needed)
#      $FtdiDllDir   its folder                              ('' = System32)
#  The process exits when it has to re-launch itself.
#
param([string]$Caller = '')

$nodeDir = Split-Path $PSScriptRoot -Parent          # ...\landing_node_LCD
$repo    = Split-Path $nodeDir -Parent               # ...\Autinor

$sysDll  = Join-Path $env:WINDIR 'System32\ftd2xx.dll'
$wantDir = if ([Environment]::Is64BitProcess) { 'amd64' } else { 'i386' }

$vendored = @(Get-ChildItem -LiteralPath (Join-Path $repo 'can IO landing node') -Recurse -Filter 'ftd2xx.dll' `
              -File -ErrorAction SilentlyContinue)

$FtdiDll    = ''
$FtdiDllDir = ''

if (Test-Path -LiteralPath $sysDll) {
    # the driver is installed: DllImport finds it by name, nothing to do
    $FtdiDll = $sysDll
} else {
    $match = $vendored | Where-Object { $_.Directory.Name -eq $wantDir } | Select-Object -First 1
    if ($match) {
        $FtdiDll = $match.FullName
    } elseif ([Environment]::Is64BitProcess) {
        # only the vendor's i386 copy exists: D2XX is process-wide, so the caller has to be 32-bit
        $other = $vendored | Select-Object -First 1
        if ($other -and $other.Directory.Name -eq 'i386' -and $env:AUTINOR_FTDI_RELAUNCHED -ne '1' -and $Caller) {
            $ps32 = Join-Path $env:WINDIR 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'
            if (Test-Path -LiteralPath $ps32) {
                $cmd = [Environment]::GetCommandLineArgs()
                $i   = [Array]::IndexOf($cmd, '-File')
                # everything after '-File' is the caller script path plus its own arguments
                $rest = if ($i -ge 0 -and ($i + 1) -lt $cmd.Length) { $cmd[($i + 1)..($cmd.Length - 1)] } else { @($Caller) }
                Write-Host 'ftdi: only the vendor''s 32-bit ftd2xx.dll is present - re-running under 32-bit PowerShell'
                $env:AUTINOR_FTDI_RELAUNCHED = '1'
                & $ps32 (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File') + $rest)
                # 'exit' in a DOT-SOURCED script does not stop the caller (measured: the line after the
                # dot-source still runs and the process exits 0), so the caller would carry on and call
                # FT_* with no driver loaded. Terminate the process for real, with the child's code.
                [Environment]::Exit($LASTEXITCODE)
            }
            Write-Host ('ftdi: 32-bit PowerShell not found at ' + $ps32)
        }
    }

    if (-not $FtdiDll) {
        Write-Host 'RESULT: ftd2xx.dll not found - install the FTDI CDM driver'
        Write-Host '        (the vendor one ships in can IO landing node\Programmer 1400-08-20\CDM-v2.12.36.20-WHQL-Certified)'
        [Environment]::Exit(9)          # same reason as above: exit does not propagate out of a dot-source
    }

    # put the folder on the search path BEFORE the caller's first FT_* call
    $FtdiDllDir = Split-Path $FtdiDll -Parent
    if (-not ('AutinorFtdi.Native' -as [type])) {
        Add-Type -Namespace AutinorFtdi -Name Native -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool SetDllDirectory(string lpPathName);
'@
    }
    [void][AutinorFtdi.Native]::SetDllDirectory($FtdiDllDir)
    $env:PATH = $FtdiDllDir + ';' + $env:PATH
}
