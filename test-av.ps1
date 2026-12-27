# test-av.ps1 - local Windows Defender probe for the stealth-rat scripts.
# Copies payload/install/panel/driver source to a temp sandbox, runs a Defender custom scan
# with remediation disabled, reports new detections, cleans up. Read-only for the repo.
# Note: the scan may raise a Windows Security notification - expected.
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

$mp = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
if (-not (Test-Path -LiteralPath $mp)) { $mp = Join-Path ${env:ProgramFiles(x86)} 'Windows Defender\MpCmdRun.exe' }
if (-not (Test-Path -LiteralPath $mp)) { 'SKIP: MpCmdRun not found'; exit 0 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$script:threatCache = @{}

function Remove-Tree {
  param([string]$Dir)
  if (-not (Test-Path -LiteralPath $Dir)) { return }
  try { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction Stop; return } catch {}
  try {
    Get-ChildItem -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
      try { $_.Attributes = [System.IO.FileAttributes]::Normal } catch {}
    }
  } catch {}
  try {
    $d = Get-Item -LiteralPath $Dir -Force -ErrorAction SilentlyContinue
    if ($d) { $d.Attributes = [System.IO.FileAttributes]::Directory }
  } catch {}
  try { [System.IO.Directory]::Delete($Dir, $true) } catch {}
}

function Invoke-MpScan {
  param([string]$Target, [int]$TimeoutSec = 60, [bool]$DisableRemediation = $true)
  $argStr = '-Scan -ScanType 3 -File "' + $Target + '"'
  if ($DisableRemediation) { $argStr += ' -DisableRemediation' }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $mp
  $psi.Arguments = $argStr
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $startErr = ''
  try { [void]$proc.Start() } catch { $startErr = $_.Exception.Message }
  $out = ''; $err = ''; $code = $null; $timedOut = $false
  if (-not $startErr) {
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($TimeoutSec * 1000)
    if (-not $exited) { $timedOut = $true; try { $proc.Kill() } catch {}; try { [void]$proc.WaitForExit(5000) } catch {} }
    try { if ($outTask.Wait(2000)) { $out = $outTask.Result } } catch {}
    try { if ($errTask.Wait(2000)) { $err = $errTask.Result } } catch {}
    if (-not $timedOut) { try { $code = $proc.ExitCode } catch {} }
  }
  $sw.Stop()
  [pscustomobject]@{
    Target = $Target; ExitCode = $code; TimedOut = $timedOut
    Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    Output = $out; Error = ($err + $startErr); DisableRemediation = $DisableRemediation; Retried = $false
  }
}

function Invoke-ScanWithRetry {
  param([string]$Target, [int]$TimeoutSec = 60)
  $r = Invoke-MpScan -Target $Target -TimeoutSec $TimeoutSec -DisableRemediation $true
  $all = $r.Output + "`n" + $r.Error
  $badArg = (-not $r.TimedOut) -and ($all -match '(?i)invalid|unrecognized|unknown arg|usage:|syntax')
  $badExit = (-not $r.TimedOut) -and ($null -ne $r.ExitCode) -and ($r.ExitCode -ne 0) -and ($r.ExitCode -ne 2) -and ($all -notmatch '(?i)found')
  if ($badArg -or $badExit) {
    $r2 = Invoke-MpScan -Target $Target -TimeoutSec $TimeoutSec -DisableRemediation $false
    $r2.Retried = $true
    "  note: retried without -DisableRemediation ($Target)"
    return $r2
  }
  return $r
}

function Get-ScanSummary {
  param($Scan)
  $text = $Scan.Output + "`n" + $Scan.Error
  $lines = @($text -split "`r?`n" | ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and ($_ -match '(?i)found|threat|detect|scan|error|invalid|fail|unable') } |
    Select-Object -Unique)
  $found = 0
  foreach ($m in [regex]::Matches($text, '(?i)found\s+(no|0|[1-9]\d*)\s+threat')) {
    if ($m.Groups[1].Value -match '^\d+$') { $found += [int]$m.Groups[1].Value }
  }
  [pscustomobject]@{ Lines = $lines; FoundCount = $found }
}

function Get-ThreatInfo {
  param([string]$tid)
  if ($script:threatCache.ContainsKey($tid)) { return $script:threatCache[$tid] }
  $name = $null; $sev = $null
  $num = 0L
  if ([long]::TryParse($tid, [ref]$num)) {
    try {
      $t = @(Get-MpThreat -ThreatID $num -ErrorAction Stop)
      $hit = $t | Where-Object { $_.ThreatName } | Select-Object -First 1
      if ($hit) { $name = $hit.ThreatName; $sev = $hit.SeverityID }
    } catch {}
    if (-not $name) {
      try {
        $hit = @(Get-MpThreat -ErrorAction Stop) | Where-Object { [string]$_.ThreatID -eq $tid } | Select-Object -First 1
        if ($hit) { $name = $hit.ThreatName; $sev = $hit.SeverityID }
      } catch {}
    }
  }
  $display = if ($name) { [string]$name } else { "(unknown ThreatID $tid)" }
  if ($null -ne $sev) {
    $sevNames = @('Unknown','Low','Moderate','High','Severe','Undefined')
    $sevLabel = if ([int]$sev -ge 0 -and [int]$sev -lt $sevNames.Count) { $sevNames[[int]$sev] } else { "$sev" }
    $display += " [severity $sevLabel]"
  }
  $script:threatCache[$tid] = $display
  return $display
}

# --- 1. baseline detections ---
$baseOk = $true
$base = @()
try { $base = @(Get-MpThreatDetection -ErrorAction Stop) } catch { $baseOk = $false; Write-Output "WARN: baseline Get-MpThreatDetection failed: $($_.Exception.Message)" }
$baseIds = @{}
$latest = $null
if ($base.Count) {
  $latest = $base | Sort-Object InitialDetectionTime -Descending | Select-Object -First 1
  foreach ($d in $base) { $baseIds[[string]$d.DetectionID] = $true }
}
$before = [datetime]::MinValue
if ($latest) { $before = [datetime]$latest.InitialDetectionTime }

$sandbox = Join-Path $env:TEMP ('avtest-' + [guid]::NewGuid().ToString('N'))
$files = @()
$scans = @()
$perFile = @{}
$newDetections = @()
$cleanupOk = $false
$totalSw = [System.Diagnostics.Stopwatch]::StartNew()

try {
  # --- 2. sandbox copy ---
  New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
  foreach ($f in @('payload.ps1','install.ps1','panel.ps1')) {
    $src = Join-Path $root $f
    if (Test-Path -LiteralPath $src) {
      $dst = Join-Path $sandbox $f
      Copy-Item -LiteralPath $src -Destination $dst -Force
      $files += [pscustomobject]@{ Rel = $f; Size = (Get-Item -LiteralPath $dst).Length }
    }
  }
  $drv = Join-Path $root 'driver\rtkbd.c'
  if (Test-Path -LiteralPath $drv) {
    $drvDir = Join-Path $sandbox 'driver'
    New-Item -ItemType Directory -Path $drvDir -Force | Out-Null
    $dst = Join-Path $drvDir 'rtkbd.c'
    Copy-Item -LiteralPath $drv -Destination $dst -Force
    $files += [pscustomobject]@{ Rel = 'driver\rtkbd.c'; Size = (Get-Item -LiteralPath $dst).Length }
  }

  $scanStart = Get-Date
  if (-not $baseOk) { $before = $scanStart.AddSeconds(-5) }

  # --- 3. folder scan ---
  if ($files.Count -eq 0) {
    Write-Output 'WARN: no files copied to sandbox; scanning empty folder'
  }
  $folderScan = Invoke-ScanWithRetry -Target $sandbox -TimeoutSec 60
  $scans += $folderScan
  $folderText = $folderScan.Output + "`n" + $folderScan.Error
  $folderOk = (-not $folderScan.TimedOut) -and ($null -ne $folderScan.ExitCode) -and ($folderScan.ExitCode -eq 0 -or $folderScan.ExitCode -eq 2) -and ($folderText -match '(?i)found|threat|scan finished')

  # --- 4. fallback: scan each file individually ---
  if (-not $folderOk -and $files.Count -gt 0) {
    foreach ($f in $files) {
      $remain = [int](85 - $totalSw.Elapsed.TotalSeconds)
      if ($remain -lt 8) { break }
      $t = [Math]::Min(30, $remain)
      $r = Invoke-ScanWithRetry -Target (Join-Path $sandbox $f.Rel) -TimeoutSec $t
      $scans += $r
      $perFile[$f.Rel] = $r
    }
  }

  # --- 5. new detections ---
  $after = @()
  try { $after = @(Get-MpThreatDetection -ErrorAction Stop) } catch { Write-Output "WARN: post-scan Get-MpThreatDetection failed: $($_.Exception.Message)" }
  foreach ($d in $after) {
    $did = [string]$d.DetectionID
    if (-not $baseIds.ContainsKey($did) -and [datetime]$d.InitialDetectionTime -gt $before) {
      $newDetections += $d
    }
  }
} finally {
  Remove-Tree -Dir $sandbox
  $cleanupOk = -not (Test-Path -LiteralPath $sandbox)
}
$totalSw.Stop()

# --- 6. report ---
$scanDetected = $false
foreach ($s in $scans) {
  $sum = Get-ScanSummary -Scan $s
  if ($s.ExitCode -eq 2 -or $sum.FoundCount -gt 0 -or (($s.Output + $s.Error) -match '(?i)threat detected|threats? found')) { $scanDetected = $true }
}
$detected = ($newDetections.Count -gt 0) -or $scanDetected

"== AV test =="
"MpCmdRun: $mp"
"Admin: $isAdmin"
if ($latest) {
  "Baseline: $($base.Count) detections, newest DetectionID=$($latest.DetectionID) ThreatID=$($latest.ThreatID) at $(([datetime]$latest.InitialDetectionTime).ToString('yyyy-MM-dd HH:mm:ss'))"
} else {
  "Baseline: $($base.Count) detections" + $(if (-not $baseOk) { ' (query failed)' } else { '' })
}
"Sandbox: $sandbox (cleaned: $cleanupOk)"
"Files:"
if ($files.Count) {
  foreach ($f in $files) {
    if ($perFile.ContainsKey($f.Rel)) {
      $r = $perFile[$f.Rel]
      $rs = Get-ScanSummary -Scan $r
      $res = if ($r.ExitCode -eq 2 -or $rs.FoundCount -gt 0 -or (($r.Output + $r.Error) -match '(?i)threat detected|threats? found')) { 'DETECTED' } else { 'clean' }
      "  {0} ({1} bytes) - separate scan: exit={2} {3} {4}s{5}" -f $f.Rel, $f.Size, $r.ExitCode, $res, $r.Seconds, $(if ($r.TimedOut) { ' TIMEOUT' } else { '' })
    } else {
      "  {0} ({1} bytes) - covered by folder scan" -f $f.Rel, $f.Size
    }
  }
} else { '  (none)' }

"Scans:"
foreach ($s in $scans) {
  $sum = Get-ScanSummary -Scan $s
  "  target={0}" -f $s.Target
  "    exit={0} time={1}s{2}{3}" -f $s.ExitCode, $s.Seconds, $(if ($s.TimedOut) { ' TIMEOUT' } else { '' }), $(if ($s.Retried) { ' (retried without -DisableRemediation)' } else { '' })
  if ($sum.Lines.Count) { foreach ($l in $sum.Lines) { "    | $l" } } else { '    | (no output parsed)' }
  if ($s.Error.Trim()) { "    stderr: $($s.Error.Trim())" }
}

"New detections: $($newDetections.Count)"
foreach ($d in $newDetections) {
  $info = Get-ThreatInfo -tid ([string]$d.ThreatID)
  $res = ''
  if ($d.Resources) { $res = (@($d.Resources) -join ', ') }
  "  DetectionID={0} ThreatID={1} {2} at {3}" -f $d.DetectionID, $d.ThreatID, $info, ([datetime]$d.InitialDetectionTime).ToString('yyyy-MM-dd HH:mm:ss')
  "    resource: $res"
  if ($d.ThreatStatusID -ne $null) { "    statusID=$($d.ThreatStatusID) cleaningActionID=$($d.CleaningActionID)" }
}

"Note: scanning may have raised a Windows Security notification (expected)."
"Total time: $([math]::Round($totalSw.Elapsed.TotalSeconds, 1))s"
if ($detected) {
  "Verdict: DETECTED (new=$($newDetections.Count), scanExit2=$scanDetected)"
  exit 1
} else {
  'Verdict: CLEAN (no new detections)'
  exit 0
}
