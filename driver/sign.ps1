[CmdletBinding()]
param(
    [string]$Thumbprint,
    [switch]$Trust,
    [switch]$Untrust,
    [switch]$Status
)

# Signs rtkbd.sys with a self-signed code-signing certificate so the driver
# loads WITHOUT "bcdedit /set testsigning on" - no reboot, no Test Mode
# watermark, and no testsigning flag for an EDR to read.
#
#   sign.ps1            create cert (if needed) + sign rtkbd.sys  [no elevation]
#   sign.ps1 -Trust     + import cert into LocalMachine\Root and
#                       TrustedPublisher so DSE accepts it         [elevation]
#   sign.ps1 -Untrust   remove the cert from those two stores
#   sign.ps1 -Status    report signing state of the host and the .sys
#
# Fully reversible: -Untrust removes the cert, and re-running build.ps1
# drops the signature entirely (it relinks from scratch).

$ErrorActionPreference = 'Stop'

$SysPath      = Join-Path $PSScriptRoot 'rtkbd.sys'
$Subject      = 'CN=Runtime Kernel Driver Signing'
$MyStore      = 'Cert:\CurrentUser\My'
$RootStore    = 'Cert:\LocalMachine\Root'
$PubStore     = 'Cert:\LocalMachine\TrustedPublisher'
$TimestampUrl = 'http://timestamp.digicert.com'

function Test-Admin {
    $id  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pri = New-Object Security.Principal.WindowsPrincipal($id)
    return $pri.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-Signtool {
    $bin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
    if (-not (Test-Path -LiteralPath $bin)) { return $null }
    $dirs = Get-ChildItem -LiteralPath $bin -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+(\.\d+){3}$' } |
            Sort-Object { [version]$_.Name } -Descending
    foreach ($d in $dirs) {
        $c = Join-Path $d.FullName 'x64\signtool.exe'
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

function Get-SigningCert {
    $all = Get-ChildItem -LiteralPath $MyStore -ErrorAction SilentlyContinue
    if ($Thumbprint) {
        return $all | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
    }
    return $all | Where-Object { $_.Subject -eq $Subject } |
           Sort-Object -Property NotAfter -Descending | Select-Object -First 1
}

function Show-Status {
    Write-Host '--- rtkbd signing status ---'
    try {
        $bc = (& bcdedit.exe /enum '{current}' 2>$null) -join "`n"
        if ($bc -match '(?m)^\s*testsigning\s+(\S+)') { Write-Host ('  test signing : ' + $Matches[1]) }
        else { Write-Host '  test signing : off' }
    } catch { Write-Host '  test signing : unknown (bcdedit needs elevation)' }
    try {
        Write-Host ('  Secure Boot  : ' + (Confirm-SecureBootUEFI))
    } catch { Write-Host '  Secure Boot  : unknown (needs elevation)' }
    try {
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' `
                -ClassName Win32_DeviceGuard -ErrorAction Stop
        Write-Host ('  VBS / HVCI   : VBS status ' + $dg.VirtualizationBasedSecurityStatus +
                    ', services running [' + ($dg.SecurityServicesRunning -join ',') + ']')
    } catch { Write-Host '  VBS / HVCI   : unavailable' }

    if (-not (Test-Path -LiteralPath $SysPath)) {
        Write-Host '  rtkbd.sys    : NOT BUILT (run build.ps1)'
    } else {
        $sig  = Get-AuthenticodeSignature -FilePath $SysPath
        $cert = Get-SigningCert
        $trusted = [bool]$cert
        if ($cert) {
            $trusted = [bool](Get-ChildItem -LiteralPath $RootStore -ErrorAction SilentlyContinue |
                              Where-Object { $_.Thumbprint -eq $cert.Thumbprint })
        }
        if ($sig.SignatureType -eq 'None') {
            Write-Host '  rtkbd.sys    : NOT SIGNED (run sign.ps1)'
        } elseif ($trusted) {
            Write-Host ('  rtkbd.sys    : SIGNED + TRUSTED  (' + $sig.Status + ')')
        } else {
            Write-Host '  rtkbd.sys    : SIGNED, cert not trusted yet (run sign.ps1 -Trust elevated)'
        }
        if ($cert) {
            Write-Host ('  cert         : ' + $cert.Thumbprint + '  expires ' + $cert.NotAfter.ToString('yyyy-MM-dd'))
        } else {
            Write-Host '  cert         : none in Cert:\CurrentUser\My'
        }
    }
}

if (-not (Test-Path -LiteralPath $SysPath)) {
    Write-Host "ERROR: $SysPath not found. Run build.ps1 first." -ForegroundColor Red
    exit 1
}

if ($Status) { Show-Status; exit 0 }

if ($Untrust) {
    if (-not (Test-Admin)) {
        Write-Host 'ERROR: -Untrust requires an elevated PowerShell.' -ForegroundColor Red
        exit 1
    }
    $c = Get-SigningCert
    if (-not $c) { Write-Host 'No signing cert found; nothing to remove.'; exit 0 }
    foreach ($store in @($RootStore, $PubStore)) {
        $hit = Get-ChildItem -LiteralPath $store -ErrorAction SilentlyContinue |
               Where-Object { $_.Thumbprint -eq $c.Thumbprint }
        if ($hit) {
            Remove-Item -LiteralPath ($store + '\' + $c.Thumbprint) -Force -ErrorAction SilentlyContinue
            Write-Host ('Removed ' + $c.Thumbprint + ' from ' + $store)
        }
    }
    Show-Status
    exit 0
}

$cert = Get-SigningCert
if (-not $cert) {
    Write-Host ('Creating self-signed code-signing certificate: ' + $Subject)
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject $Subject `
              -CertStoreLocation $MyStore -KeyAlgorithm RSA -KeyLength 2048 `
              -NotAfter (Get-Date).AddYears(10)
    Write-Host ('  created ' + $cert.Thumbprint)
} else {
    Write-Host ('Reusing certificate ' + $cert.Thumbprint)
}

$tool = Find-Signtool
if (-not $tool) {
    Write-Host 'ERROR: signtool.exe not found. Install the Windows SDK or WDK.' -ForegroundColor Red
    exit 1
}

$base = @('sign', '/fd', 'sha256', '/s', 'My', '/sha1', $cert.Thumbprint, '/v')
$signed = $false
try {
    & $tool ($base + @('/tr', $TimestampUrl, '/td', 'sha256') + $SysPath) 2>&1 | Out-Host
    if ($LASTEXITCODE -eq 0) { $signed = $true }
} catch { }
if (-not $signed) {
    Write-Warning 'Timestamping failed (offline?); re-signing without a timestamp.'
    & $tool ($base + $SysPath) 2>&1 | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'ERROR: signtool sign failed.' -ForegroundColor Red
        exit 1
    }
}

if ($Trust) {
    if (-not (Test-Admin)) {
        Write-Host ''
        Write-Host 'ERROR: -Trust requires an elevated PowerShell. Re-run elevated:' -ForegroundColor Red
        Write-Host ('  ' + $PSCommandPath + ' -Trust')
        exit 1
    }
    $cer = Join-Path $env:TEMP 'rtkbd-signing.cer'
    Export-Certificate -Cert $cert -FilePath $cer | Out-Null
    foreach ($store in @($RootStore, $PubStore)) {
        Import-Certificate -FilePath $cer -CertStoreLocation $store | Out-Null
        Write-Host ('Trusted in ' + $store)
    }
    Remove-Item -LiteralPath $cer -Force -ErrorAction SilentlyContinue
    Write-Host ''
    Write-Host 'Driver is trusted. Load it with:' -ForegroundColor Green
    Write-Host '  .\load.ps1'
} else {
    Write-Host ''
    Write-Host 'Signed, but the cert is not yet trusted machine-wide.' -ForegroundColor Yellow
    Write-Host 'To load without test-signing mode, run elevated:' -ForegroundColor Yellow
    Write-Host ('  ' + $PSCommandPath + ' -Trust')
}

Show-Status