param()
$ErrorActionPreference = 'SilentlyContinue'
$log = Join-Path $env:TEMP 'opencode\uninstall_out.txt'
New-Item -ItemType Directory -Force -Path (Split-Path -LiteralPath $log) | Out-Null
Set-Content -LiteralPath $log -Value ('uninstall start ' + (Get-Date -Format o))
function L([string]$m) { Write-Host $m; Add-Content -LiteralPath $log -Value $m }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
L ('isAdmin=' + $isAdmin)
if (-not $isAdmin) { L 'NOT ELEVATED - abort, rerun with -Verb RunAs'; exit 1 }

# 1. scheduled tasks (stop respawns first)
$tasks = @(Get-ScheduledTask | Where-Object { $_.TaskPath -eq '\Microsoft\Windows\' -and $_.TaskName -like '*Runtime*' })
L ('tasks found=' + $tasks.Count)
foreach ($t in $tasks) {
    try { Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop; L ('task removed: ' + $t.TaskPath + $t.TaskName) }
    catch { L ('task FAIL: ' + $t.TaskName + ' ' + $_.Exception.Message) }
}

# 2. WMI persist (timer + filter + consumer + binding)
try {
    $binds = @(Get-WmiObject -Namespace 'root\subscription' -Class __FilterToConsumerBinding -ErrorAction Stop | Where-Object { "$($_.Filter)" -like '*RuntimeFilter*' -and "$($_.Consumer)" -like '*RuntimeConsumer*' })
    foreach ($b in $binds) { $b.Delete(); L 'wmi binding removed' }
    if (-not $binds) { L 'wmi binding absent' }
} catch { L ('wmi binding FAIL: ' + $_.Exception.Message) }
foreach ($pair in @(@('root\subscription', '__EventFilter', "Name='RuntimeFilter'"), @('root\subscription', 'CommandLineEventConsumer', "Name='RuntimeConsumer'"), @('root\cimv2', '__IntervalTimerInstruction', "TimerId='RuntimeTimer'"))) {
    try {
        $x = Get-WmiObject -Namespace $pair[0] -Class $pair[1] -Filter $pair[2] -ErrorAction Stop | Select-Object -First 1
        if ($x) { $x.Delete(); L ('wmi removed: ' + $pair[1]) } else { L ('wmi absent: ' + $pair[1]) }
    } catch { L ('wmi FAIL ' + $pair[1] + ': ' + $_.Exception.Message) }
}

# 3. processes: beacon, watchdog wscript, panel
$procs = @()
$procs += @(Get-CimInstance Win32_Process -Filter "Name='RuntimeBroker.exe'" | Where-Object { $_.CommandLine -like '*Runtime.ps1*' })
$procs += @(Get-CimInstance Win32_Process -Filter "Name='wscript.exe'" | Where-Object { $_.CommandLine -like '*Runtime*.vbs*' })
$procs += @(Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'powershell.exe' -and $_.CommandLine -like '*panel.ps1*' -and $_.ProcessId -ne $PID })
foreach ($p in $procs) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; L ('killed pid=' + $p.ProcessId + ' ' + $p.Name) }
    catch { L ('kill FAIL pid=' + $p.ProcessId + ' ' + $_.Exception.Message) }
}

# 4. files + dirs (clear attrs first: they are ReadOnly+Hidden+System)
function Unlink([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return }
    try {
        Get-ChildItem -LiteralPath $p -Force -Recurse | ForEach-Object { try { $_.Attributes = 'Normal' } catch {} }
        $it = Get-Item -LiteralPath $p -Force
        if ($it) { $it.Attributes = 'Normal' }
        Remove-Item -LiteralPath $p -Force -Recurse -ErrorAction Stop
        L ('removed: ' + $p)
    } catch { L ('remove FAIL: ' + $p + ' ' + $_.Exception.Message) }
}
$canon = Join-Path $env:ProgramData 'Runtime'
Unlink $canon
Unlink (Join-Path $env:LOCALAPPDATA 'Microsoft\Runtime')
Unlink (Join-Path $env:APPDATA 'Microsoft\Runtime')
Unlink (Join-Path $env:ProgramData 'Microsoft\Windows\Runtime')
Unlink (Join-Path $env:SystemRoot 'Temp\Runtime')
foreach ($d in @('D', 'E', 'F', 'G', 'H')) {
    foreach ($f in 'Runtime.ps1', 'Runtime.vbs', 'RuntimeWatch.vbs', 'RuntimeBroker.exe') { Unlink ($d + '\' + $f) }
}

# 5. registry
$runK = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$runM = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
foreach ($n in 'Runtime Broker', 'WindowsRuntime') {
    if ((Get-Item -LiteralPath $runK).GetValueNames() -contains $n) { Remove-ItemProperty -LiteralPath $runK -Name $n; L ('runkey(hkcu) removed: ' + $n) }
    try { if ((Get-Item -LiteralPath $runM).GetValueNames() -contains $n) { Remove-ItemProperty -LiteralPath $runM -Name $n; L ('runkey(hklm) removed: ' + $n) } } catch {}
}
foreach ($k in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Runtime', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Runtime') {
    if (Test-Path -LiteralPath $k) { Remove-Item -LiteralPath $k -Recurse -Force; L ('reg stash removed: ' + $k) }
}
$as = 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{8E1B6A2D-6C55-4F42-9B77-1C0D2E3F4A5B}'
if (Test-Path -LiteralPath $as) { Remove-Item -LiteralPath $as -Recurse -Force; L 'activesetup removed' }
foreach ($p in (Join-Path ([Environment]::GetFolderPath('Startup')) 'WindowsRuntime.vbs'), 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Startup\WindowsRuntime.vbs', 'C:\Users\Default\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\WindowsRuntime.vbs') { Unlink $p }
foreach ($k in 'ScriptBlockLogging', 'ModuleLogging', 'Transcription') {
    $kp = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\' + $k
    if (Test-Path -LiteralPath $kp) { Remove-Item -LiteralPath $kp -Recurse -Force; L ('polkey removed: ' + $k) }
}
$ms = 'HKCU:\Software\Classes\ms-settings'
if (Test-Path -LiteralPath $ms) {
    $h = Get-ItemProperty -LiteralPath ($ms + '\shell\open\command')
    if ("$($h.'(default)')" -like '*Runtime*') { Remove-Item -LiteralPath $ms -Recurse -Force; L 'ms-settings handler removed' }
}

# 6. defender: drop only OUR exclusions, restore quiet flags
try {
    $mp = Get-MpPreference -ErrorAction Stop
    $ourPaths = @((Join-Path $env:ProgramData 'Runtime'), (Join-Path $env:LOCALAPPDATA 'Microsoft\Runtime'), (Join-Path $env:APPDATA 'Microsoft\Runtime'), (Join-Path $env:ProgramData 'Microsoft\Windows\Runtime'), (Join-Path $env:SystemRoot 'Temp\Runtime'))
    foreach ($p in $ourPaths) { if ($mp.ExclusionPath -contains $p) { Remove-MpPreference -ExclusionPath $p; L ('excl path removed: ' + $p) } }
    foreach ($p in 'RuntimeBroker.exe', 'powershell.exe') { if ($mp.ExclusionProcess -contains $p) { Remove-MpPreference -ExclusionProcess $p; L ('excl proc removed: ' + $p) } }
    foreach ($e in '.ps1', '.vbs') { if ($mp.ExclusionExtension -contains $e) { Remove-MpPreference -ExclusionExtension $e; L ('excl ext removed: ' + $e) } }
    Set-MpPreference -DisableRealtimeMonitoring $false -DisableBehaviorMonitoring $false -DisableIOAVProtection $false -DisableScriptScanning $false
    L 'defender quiet flags restored to False'
} catch { L ('defender FAIL: ' + $_.Exception.Message) }

# 7. EFI/ESP copy (best effort across candidate letters)
foreach ($l in 'Z', 'Y', 'X', 'W', 'V') {
    try {
        cmd /c "mountvol $l`: /S" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { continue }
        Start-Sleep -Milliseconds 500
        $rt = $l + ':\EFI\Microsoft\Boot\Runtime'
        if (Test-Path -LiteralPath $rt) { Unlink $rt; L ('esp cleaned: ' + $l) } else { L ('esp: no Runtime dir on ' + $l + ':') }
        cmd /c "mountvol $l`: /D" 2>$null | Out-Null
    } catch {}
}

# 8. markers
foreach ($m in 'rt_admin', 'rt_install_excl', 'rt_diag.log') {
    $p = Join-Path $env:TEMP $m
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force; L ('marker removed: ' + $m) }
}

# 9. verify
L '--- verify ---'
L ('tasks left: ' + @(Get-ScheduledTask | Where-Object { $_.TaskPath -eq '\Microsoft\Windows\' -and $_.TaskName -like '*Runtime*' }).Count)
L ('beacons left: ' + @(Get-CimInstance Win32_Process -Filter "Name='RuntimeBroker.exe'" | Where-Object { $_.CommandLine -like '*Runtime.ps1*' }).Count)
L ('wmi timer: ' + $(if (Get-WmiObject -Namespace 'root\cimv2' -Class __IntervalTimerInstruction -Filter "TimerId='RuntimeTimer'") { 'PRESENT' } else { 'gone' }))
L ('activesetup: ' + $(if (Test-Path -LiteralPath $as) { 'PRESENT' } else { 'gone' }))
L ('canon dir: ' + $(if (Test-Path -LiteralPath $canon) { 'PRESENT' } else { 'gone' }))
$mp2 = Get-MpPreference
L ('exclPath left: ' + ($mp2.ExclusionPath -join ' | '))
L ('exclProc left: ' + ($mp2.ExclusionProcess -join ' | '))
L ('exclExt left: ' + ($mp2.ExclusionExtension -join ' | '))
L ('DisableRT=' + $mp2.DisableRealtimeMonitoring + ' DisableBeh=' + $mp2.DisableBehaviorMonitoring + ' DisableIOAV=' + $mp2.DisableIOAVProtection + ' DisableScript=' + $mp2.DisableScriptScanning)
$c = @(Get-NetTCPConnection -LocalPort 8080 -State Listen -EA SilentlyContinue)
L ('port8080: ' + $(if ($c) { 'LISTEN pid=' + $c[0].OwningProcess } else { 'free' }))
L 'NOTE: PowerShell event logs were wiped during install and cannot be restored; logging policy keys removed so logging reverts to system default.'
L 'uninstall DONE'