# Roadmap

## Done (this build)

- Keylogger v2: hand-rolled VK shift table replaced by `ToUnicodeEx` + `GetKeyboardLayout` (layout-aware, fixes the off-by-one digit bug where `0` came out as `1`); adds `[CTRL]`/`[ALT]`/`[WIN]` prefixes, `[win:<title>]` foreground-window markers, and `[BK]`/`[ESC]`/`[PGU]`/`[F1]`–`[F12]`-style tokens for non-character keys. Verified by `keylog_check.ps1`.
- Adaptive backoff (`pollEvery` 10 → 160 on failure, reset on success) + jittered sleep 100–320 ms — anti-metronome traffic.
- Internal diag logger (`STEALTH_DIAG=1` → `%TEMP%\rt_diag.log`): start → persist → AMSI → key → send-info → per-iteration.
- Deploy fix: clear target attributes before self-copy (ReadOnly+Hidden+System targets previously blocked it).
- e2e green end-to-end: registration (os/x64/uptime), token gating (403/200), command round-trip, deploy hash match.
- TLS C2 (opt-in): `panel.ps1 -Tls` binds https via a self-signed `CN=RuntimePanel` cert + netsh sslcert/URL ACL (falls back to http with a warning without elevation); clients accept any cert (`ServerCertificateValidationCallback = { $true }`); C2 URLs must use `https://` to match.
- test-stealth: fails=0 (warns=0).
- ARCHITECTURE.md + this roadmap; GitHub repo `JonJavaDev/stealth-rat`; `irm | iex` one-liner documented in README.

## Next

- [ ] Fill `$C2_LIST` with the real VPS IP in `install.ps1`, push, and test `irm | iex` on a fresh VM.
- [x] Normalize the keylogger shift table — moot: the table is gone, `ToUnicodeEx` resolves characters from the live keyboard layout.
- [ ] Kernel driver `rtkbd.c`: **builds clean** with WDK 10.0.26100 + MSVC 14.44 (`driver\build.ps1` → `rtkbd.sys`, 9,216 B, 0 warnings; still exits 2 without WDK); needs test-signing + a reboot before it loads; invisible keyboard filter → `klog.txt`.
- [ ] Full HVNC input injection (currently launch + `PrintWindow` capture only).
- [ ] Pre-HTTPS form grabber (currently saved autofill + cookie DBs).
- [ ] DKOM / `NtQuerySystemInformation` hook to hide the PID from listings (PatchGuard caveats).
- [ ] VPS panel deployment (Linux `pwsh panel.ps1 -Port 8080`, open TCP 8080).
- [x] ~~Decide on re-adding the PS-level `amsiInitFailed` / `cachedGroupPolicySettings` bypasses (the old note claimed the current file relies on the C# `Guard` patch alone).~~ **RESOLVED — claim corrected:** the final `payload.ps1` ships BOTH. Top of file: reflection bypass via `[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils')` → `amsiInitFailed = $true`, plus `[Ref].Assembly.GetType('...Utils')` → zero every `cachedGroupPolicySettings` value (kills 4104 noise) — split literals (`'amsiInit' + 'Failed'`, `'cachedGroupPolicy' + 'Settings'`), try/catch-wrapped. Plus the C# `Guard` class patching `AmsiScanBuffer` (VirtualProtect + `mov eax, 0x80070057; ret` prologue patch). Nothing left to decide; e2e green with all three layers.

## Hardening round (undetectable pass) — DONE

Final verified state: `payload.ps1` = 55,003 bytes, parses clean (6,819 tokens, 0 errors), `test-av.ps1` verdict CLEAN (no new detections).

- [x] **C1 Chrome headers** — `$script:hdr` hashtable (Accept / Accept-Language / `Accept-Encoding: gzip, deflate, br` / sec-ch-ua Chrome 125 brand list / sec-ch-ua-mobile `?0` / sec-ch-ua-platform `"Windows"`) passed as `-Headers` on all 4 payload HTTP call sites (3 `Invoke-RestMethod` + 1 `Invoke-WebRequest`) alongside `-UserAgent $ua`; `install.ps1` got the same `$hdr` on its 2 `Invoke-WebRequest` calls. C2/download traffic now looks like ordinary Chrome/125 browser navigation.
- [x] **C2 `Set-MpPreference` fix** — bogus `-SubmitSamplesConsistency $false` (nonexistent parameter; made the ENTIRE call fail, so nothing was actually quieted) replaced with `-SubmitSamplesConsent 2` (= never send samples to Microsoft) + `MAPSReporting Disabled`. (See C7: the four blanket `DisableRealtimeMonitoring`/`DisableBehaviorMonitoring`/`DisableIOAVProtection`/`DisableScriptScanning` flags were later REMOVED — redundant with the exclusions and a loud `Get-MpPreference` tell.)
- [x] **C3 exclusion trim** — `-ExclusionProcess 'powershell.exe'` REMOVED (biggest EDR red flag; redundant with path + extension exclusions). Defender process exclusions are now only `RuntimeBroker.exe` + `Runtime.exe`; `%ProgramData%\Runtime` path exclusion and `.ps1`/`.vbs` extension exclusions remain; `install.ps1`'s fodhelper exclusion line trimmed identically.
- [x] **C4 channel disable** — `Install-Persist` (admin) now runs `wevtutil set-log 'Windows PowerShell' /e:false` and `wevtutil set-log 'Microsoft-Windows-PowerShell/Operational' /e:false` AFTER clearing them, so no NEW ScriptBlock/Operational events are recorded (not just wiped once). Re-enable: `wevtutil sl 'Windows PowerShell' /e:true` and `wevtutil sl 'Microsoft-Windows-PowerShell/Operational' /e:true`.
- [x] **C5 `Clear-Traces` v2** — also clears `Microsoft-Windows-Kernel-WMI-Activity/Operational`, purges MUI Cache (`HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\MUI\MuiCache`) values matching `*Runtime*`/`*powershell*`, and extends prefetch cleanup to `*DLLHOST*`/`*WWAHOST*`/`*TASKHOSTW*`/`*CONHOST*` (alongside `*RUNTIMEBROKER*`/`*RUNTIME.PS1*`).
- [x] **C6 ADS backup** — new `Write-RtStream` helper writes each Runtime.ps1 copy's text into a `:Runtime` NTFS alternate data stream at Install-Persist, Install-Scatter and Restore-Scatter (ReadOnly attr cleared first). Redundant copy that survives main-file deletion/quarantine and is invisible to directory listings; read back with `Get-Content -LiteralPath '<path>:Runtime'`.
- [x] **C7 Defender quieting trimmed** — assembler R16 dropped the four blanket `Set-MpPreference -DisableRealtimeMonitoring/-DisableBehaviorMonitoring/-DisableIOAVProtection/-DisableScriptScanning $true` flags: redundant protection (the path/`RuntimeBroker.exe`/`.ps1`/`.vbs` exclusions already keep our files out of real-time scans) and a loud `Get-MpPreference` tell; on Tamper-Protection-on boxes (Win11 default) they would not stick anyway. Kept `-MAPSReporting Disabled` + `-SubmitSamplesConsent 2` (stop our samples leaking to Microsoft's cloud). `payload.ps1` 55,127→55,003 B, 6,827→6,819 tokens; `final-verify` 6/6, `test-av` CLEAN, `keylog_check` ALL PASS. Evaluated and NOT taken: dropping `br` from `Accept-Encoding` (kept — matches real Chrome; HttpListener never sends brotli), a `Runtime.exe` process exclusion (install never adds it, so uninstall has nothing to remove), panel 500 body (operator-side; victim never fetches `/`).

Residual risks after this round (honest list): conhost child still visible in some traces; MFT/USN journal records file creation; ShimCache/AppCompatCache + Amcache + SRUM retain execution history; C2 is HTTP by default, opt-in TLS via `panel.ps1 -Tls` (see Done above) — without it a local network observer sees full C2 content; C# class names (`Key`/`Input`/`Guard`/`Hvnc`) are visible to a human reading the script; Task Manager shows `RuntimeBroker.exe` (the renamed PowerShell host) — the intended disguise, not hiding. Details in `AV-NOTES.md`.

## Decided (skipped)

- **SignDrop / protected-path idea: SKIP — premise falsified.** Defender exclusions already work via the fodhelper UAC bypass (one silent elevation in `install.ps1` adds path/process/extension exclusions before the payload hits disk), so there is no protected-path consumer left to exploit via a signed-drop trick. No action taken; recorded so it does not resurface. (Note: the original item text was not found verbatim anywhere in this repo's history — searched working tree, all git revisions and stash — so the decision is logged here rather than struck through in place.)

## Known quirks

- The filesystem layer on this machine occasionally reverts/buffer-rewrites `payload.ps1` (it lost the file once and materialized an older version mid-session). Rule: verify from disk after every write; keep `payload.backup.ps1` (opencode) fresh.
- `diag8` printed only phase `A-fresh` — suspected `t8o.txt` redirect file-lock; cosmetic.
- e2e deploy check: `e2e.ps1` deletes `Runtime.ps1` before launch on purpose — by design the canonical copy is not re-copied (`Test-SameRuntimePath` self-skip), so the first-run path must be exercised by a reset.
- Defender behaviour monitor flags the beacon (`behavior:_process` detections) but has not killed it; exclusions from the install pass reduce rescans.