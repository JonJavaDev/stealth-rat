[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$SourceFile = Join-Path $PSScriptRoot 'rtkbd.c'
$ObjectFile = Join-Path $PSScriptRoot 'rtkbd.obj'
$OutputFile = Join-Path $PSScriptRoot 'rtkbd.sys'

function Get-WdkPaths {
    $roots = @()
    if (${env:ProgramFiles(x86)}) { $roots += (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10') }
    if ($env:ProgramFiles)       { $roots += (Join-Path $env:ProgramFiles 'Windows Kits\10') }

    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $incRoot = Join-Path $root 'Include'
        $libRoot = Join-Path $root 'Lib'
        if (-not (Test-Path -LiteralPath $incRoot) -or -not (Test-Path -LiteralPath $libRoot)) { continue }

        $versions = Get-ChildItem -LiteralPath $incRoot -Directory | Sort-Object Name -Descending
        foreach ($ver in $versions) {
            $verInc = $ver.FullName
            $kmInc  = Join-Path $verInc 'km'
            $kmLib  = Join-Path $libRoot ($ver.Name + '\km\x64')
            $hasHeaders = (Test-Path -LiteralPath (Join-Path $kmInc 'ntddk.h')) -and
                          (Test-Path -LiteralPath (Join-Path $kmInc 'wdm.h'))
            $hasLibs    = Test-Path -LiteralPath (Join-Path $kmLib 'ntoskrnl.lib')
            if ($hasHeaders -and $hasLibs) {
                return [pscustomobject]@{
                    Root          = $root
                    Version       = $ver.Name
                    KmInclude     = $kmInc
                    KmCrtInclude  = (Join-Path $kmInc 'crt')
                    SharedInclude = (Join-Path $verInc 'shared')
                    UcrtInclude   = (Join-Path $verInc 'ucrt')
                    KmLib         = $kmLib
                    KmLibCrt      = (Join-Path $libRoot ($ver.Name + '\km\crt\x64'))
                }
            }
        }
    }
    return $null
}

function Find-VsWhere {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\Installer\vswhere.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    return $null
}

function Find-VcVars64 {
    $vswhere = Find-VsWhere
    if (-not $vswhere) { return $null }
    $vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vsPath) {
        $vsPath = & $vswhere -latest -products * -property installationPath
    }
    if (-not $vsPath) { return $null }
    $vcvars = Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat'
    if (Test-Path -LiteralPath $vcvars) { return $vcvars }
    return $null
}

function Import-VcEnvironment {
    param([string]$VcVars)
    $lines = & cmd.exe /c "`"$VcVars`" >nul 2>&1 && set"
    if ($LASTEXITCODE -ne 0) { throw "Failed to run vcvars64.bat: $VcVars" }
    foreach ($line in $lines) {
        if ($line -match '^([^=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process')
        }
    }
}

if (-not (Test-Path -LiteralPath $SourceFile)) {
    Write-Host "ERROR: source file not found: $SourceFile" -ForegroundColor Red
    exit 1
}

$wdk = Get-WdkPaths
if (-not $wdk) {
    Write-Host 'WDK kernel headers/libs not found.' -ForegroundColor Yellow
    $kitRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10'
    if (Test-Path -LiteralPath (Join-Path $kitRoot 'Include')) {
        $vers = (Get-ChildItem -LiteralPath (Join-Path $kitRoot 'Include') -Directory | ForEach-Object { $_.Name }) -join ', '
        Write-Host "  Include versions present under Windows Kits\10: $vers"
        Write-Host '  Need Include\<ver>\km\ntddk.h + wdm.h and Lib\<ver>\km\x64\ntoskrnl.lib (km = WDK, not just the Windows SDK).'
    } else {
        Write-Host "  Windows Kits\10 not found under ${env:ProgramFiles(x86)} or $env:ProgramFiles"
    }
    $vcvars = Find-VcVars64
    if ($vcvars) { Write-Host "  VS Build Tools found: $vcvars" } else { Write-Host '  VS Build Tools (cl.exe/link.exe) not found either.' }
    Write-Host ''
    Write-Host 'To build rtkbd.sys:'
    Write-Host '  1. Install Visual Studio Build Tools 2022 with "Desktop development with C++" (MSVC x64 tools).'
    Write-Host '  2. Install the Windows 11 SDK and the Windows Driver Kit (WDK) for the same version,'
    Write-Host '     via Visual Studio Installer individual components, or: https://learn.microsoft.com/windows-hardware/drivers/download-the-wdk'
    Write-Host '  3. Re-run .\build.ps1'
    exit 2
}

Write-Host "WDK: $($wdk.Root)  version $($wdk.Version)"

$cl = Get-Command cl.exe -ErrorAction SilentlyContinue
if (-not $cl) {
    $vcvars = Find-VcVars64
    if (-not $vcvars) {
        Write-Host 'ERROR: cl.exe/link.exe not found and vcvars64.bat could not be located.' -ForegroundColor Red
        Write-Host 'Install Visual Studio Build Tools 2022 with the MSVC v143 x64/x86 C++ build tools component.'
        exit 3
    }
    Write-Host "Loading MSVC environment: $vcvars"
    Import-VcEnvironment -VcVars $vcvars
    $cl = Get-Command cl.exe -ErrorAction SilentlyContinue
    if (-not $cl) {
        Write-Host 'ERROR: cl.exe still not found after loading vcvars64.bat.' -ForegroundColor Red
        exit 3
    }
}
Write-Host "Compiler: $($cl.Source)"

if (Test-Path -LiteralPath $OutputFile) { Remove-Item -LiteralPath $OutputFile -Force }

$clArgs = @(
    '/nologo', '/c', '/GS-', '/Zl', '/Gm-', '/Gy', '/Zp8', '/W4', '/O2',
    '/DUNICODE', '/D_UNICODE', '/DWIN32', '/D_WIN64', '/D_AMD64_', '/D_KERNEL', '/D_KERNEL_MODE',
    '/DNTDDI_VERSION=0x0A000000', '/D_WIN32_WINNT=0x0A00',
    ('/I' + $wdk.KmInclude)
)
if (Test-Path -LiteralPath $wdk.KmCrtInclude)  { $clArgs += ('/I' + $wdk.KmCrtInclude) }
if (Test-Path -LiteralPath $wdk.SharedInclude) { $clArgs += ('/I' + $wdk.SharedInclude) }
if (Test-Path -LiteralPath $wdk.UcrtInclude)   { $clArgs += ('/I' + $wdk.UcrtInclude) }
$clArgs += @(('/Fo' + $ObjectFile), $SourceFile)

Write-Host "Compiling rtkbd.c ..."
& cl.exe @clArgs
if ($LASTEXITCODE -ne 0) {
    Write-Host "COMPILE FAILED (cl exit $LASTEXITCODE)" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $ObjectFile)) {
    Write-Host 'COMPILE FAILED: rtkbd.obj was not produced.' -ForegroundColor Red
    exit 1
}

$libs = @('ntoskrnl.lib', 'hal.lib', 'wdmsec.lib', 'ntstrsafe.lib')
foreach ($extraLib in @('BufferOverflowK.lib', 'BufferOverflowK.Lib')) {
    if ((Test-Path -LiteralPath (Join-Path $wdk.KmLib $extraLib)) -or
        (Test-Path -LiteralPath (Join-Path $wdk.KmLibCrt $extraLib))) {
        $libs += 'BufferOverflowK.lib'
        break
    }
}

$linkBase = @(
    '/nologo', '/NODEFAULTLIB', '/DRIVER', '/SUBSYSTEM:NATIVE', '/MACHINE:X64',
    ('/OUT:' + $OutputFile),
    ('/LIBPATH:' + $wdk.KmLib)
)
if (Test-Path -LiteralPath $wdk.KmLibCrt) { $linkBase += ('/LIBPATH:' + $wdk.KmLibCrt) }
$linkBase += $ObjectFile
$linkBase += $libs

$linkArgs = @('/ENTRY:GsDriverEntry') + $linkBase
Write-Host 'Linking rtkbd.sys (entry GsDriverEntry) ...'
& link.exe @linkArgs
$linkExit = $LASTEXITCODE

if (($linkExit -ne 0) -or -not (Test-Path -LiteralPath $OutputFile)) {
    Write-Host 'Retrying link with /ENTRY:DriverEntry ...' -ForegroundColor Yellow
    $linkArgs = @('/ENTRY:DriverEntry') + $linkBase
    & link.exe @linkArgs
    $linkExit = $LASTEXITCODE
}

if (($linkExit -ne 0) -or -not (Test-Path -LiteralPath $OutputFile)) {
    Write-Host "LINK FAILED (link exit $linkExit)" -ForegroundColor Red
    exit 1
}

Remove-Item -LiteralPath $ObjectFile -Force -ErrorAction SilentlyContinue
$info = Get-Item -LiteralPath $OutputFile
Write-Host ''
Write-Host "BUILD OK: $($info.FullName) ($($info.Length) bytes)"
Write-Host 'Next: .\sign.ps1, then .\sign.ps1 -Trust (elevated), then .\load.ps1'
Write-Host '      Fallback (needs reboot): .\load.ps1 -TestSign'
exit 0
