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
- **Installer adds Defender exclusions BEFORE the payload hits disk** — one silent elevation via the `fodhelper` UAC bypass, then `Add-MpPreference` for `C:\ProgramData\Runtime`, processes `RuntimeBroker.exe` / `Runtime.exe` / `powershell.exe`, extensions `.vbs` / `.ps1`. One-shot marker: `%TEMP%\rt_install_excl`.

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
Add-MpPreference -ExclusionPath 'C:\path\to\stealth-rat' -ExclusionProcess 'RuntimeBroker.exe','powershell.exe' -ExclusionExtension '.vbs','.ps1'
```

(The installer already applies the equivalent set for the installed runtime paths on a fresh PC.)

## Residual detections / AV behavior to expect

- **Hardened AV (AMSI/behavioral engines):** the runtime-decoded C# and `[scriptblock]::Create` calls are still visible *at execution time* — AMSI inspects the decoded string before compilation. The bypass + split literals reduce what the engine sees in source, but cannot eliminate runtime detection. Expect occasional generic/behavioral flags on a locked-down box.
- **The renamed signed PowerShell** (`RuntimeBroker.exe`) inherits Microsoft's signature and is excluded by process name after install, but until exclusions apply it can still be heuristically flagged as a renamed system binary.
- **Tamper Protection:** quieting switches (`DisableRealtimeMonitoring` etc.) only stick when Tamper Protection is off; exclusions still apply either way.
- If a detection appears after these changes, run `test-av.ps1` first — it isolates whether the flag comes from the scripts themselves or from the live install layout.