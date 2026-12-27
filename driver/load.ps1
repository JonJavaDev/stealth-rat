[CmdletBinding()]
param(
    [switch]$TestSign,
    [switch]$Unload
)

$ErrorActionPreference = 'Stop'

$ServiceName = 'rtkbd'
$SourceSys   = Join-Path $PSScriptRoot 'rtkbd.sys'
$TargetSys   = Join-Path $env:SystemRoot 'System32\drivers\rtkbd.sys'
$LogDir      = Join-Path $env:ProgramData 'Runtime'
$LogFile     = Join-Path $LogDir 'klog.txt'

function Test-Admin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
    Write-Host 'ERROR: run this script from an elevated (Administrator) PowerShell.' -ForegroundColor Red
    exit 1
}

# An unsigned .sys is refused by DSE (stop 0xC0000428 / error 577) unless test
# signing is on. Catch that here instead of letting sc.exe fail obscurely.
if (Test-Path -LiteralPath $SourceSys) {
    if ((Get-AuthenticodeSignature -FilePath $SourceSys).SignatureType -eq 'None') {
        Write-Warning 'rtkbd.sys is UNSIGNED - Windows will refuse to load it unless test signing is on. Fix: run sign.ps1, then sign.ps1 -Trust from an elevated PowerShell.'
    }
}

if ($TestSign) {
    & bcdedit.exe /set testsigning on | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Host "ERROR: bcdedit failed (exit $LASTEXITCODE). Secure Boot may be blocking it; disable Secure Boot and retry." -ForegroundColor Red
        exit 1
    }
    Write-Warning 'Test signing enabled. REBOOT REQUIRED. This is the fallback path only - "sign.ps1 -Trust" avoids it entirely (no reboot, no Test Mode watermark).'
    if (-not $Unload) {
        exit 0
    }
}

if ($Unload) {
    & sc.exe stop $ServiceName 2>$null | Out-Null
    Start-Sleep -Seconds 2
    & sc.exe delete $ServiceName | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Note: sc delete returned $LASTEXITCODE (service may not exist or is still STOP_PENDING)." -ForegroundColor Yellow
    } else {
        Write-Host "Service '$ServiceName' stopped and deleted."
    }
    if (Test-Path -LiteralPath $TargetSys) {
        Remove-Item -LiteralPath $TargetSys -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'If the service was STOP_PENDING, press a key (pending keyboard reads must complete) or reboot.'
    exit 0
}

if (-not (Test-Path -LiteralPath $SourceSys)) {
    Write-Host "ERROR: $SourceSys not found. Run build.ps1 first." -ForegroundColor Red
    exit 1
}

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

Copy-Item -LiteralPath $SourceSys -Destination $TargetSys -Force
Write-Host "Copied driver to $TargetSys"

& sc.exe query $ServiceName 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    & sc.exe create $ServiceName type= kernel binPath= 'System32\drivers\rtkbd.sys' start= demand | Out-Host
    if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 1073) {
        Write-Host "ERROR: sc create failed (exit $LASTEXITCODE)." -ForegroundColor Red
        exit 1
    }
} else {
    Write-Host "Service '$ServiceName' already exists; reusing it."
}

& sc.exe start $ServiceName | Out-Host
if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 1056) {
    Write-Host "ERROR: sc start failed (exit $LASTEXITCODE)." -ForegroundColor Red
    Write-Host '  Most likely cause: the certificate is not trusted on this machine.'
    Write-Host '  Fix:            run sign.ps1 -Trust from an elevated PowerShell, then retry.'
    Write-Host '  Fallback:       .\load.ps1 -TestSign  (needs a reboot)'
    Write-Host '  Details:        Event Viewer > Windows Logs > System > source "Service Control Manager"'
}

& sc.exe query $ServiceName | Out-Host
Write-Host "Log file: $LogFile"
