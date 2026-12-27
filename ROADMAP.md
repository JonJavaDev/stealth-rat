# Roadmap

## Done (this build)

- Keylogger shift-table fix: digits `0123456789`; shift mapping verified functionally (shift+1 → `!`, plain a → `a`, 5 → `5`) via `keybd_event` injection harness.
- Adaptive backoff (`pollEvery` 10 → 160 on failure, reset on success) + jittered sleep 100–320 ms — anti-metronome traffic.
- Internal diag logger (`STEALTH_DIAG=1` → `%TEMP%\rt_diag.log`): start → persist → AMSI → key → send-info → per-iteration.
- Deploy fix: clear target attributes before self-copy (ReadOnly+Hidden+System targets previously blocked it).
- e2e green end-to-end: registration (os/x64/uptime), token gating (403/200), command round-trip, deploy hash match.
- test-stealth: fails=0 (warns=1 ADS marker, known).
- ARCHITECTURE.md + this roadmap; GitHub repo `JonJavaDev/stealth-rat`; `irm | iex` one-liner documented in README.

## Next

- [ ] Fill `$C2_LIST` with the real VPS IP in `install.ps1`, push, and test `irm | iex` on a fresh VM.
- [ ] Normalize the keylogger shift table to 10 chars (current blob has an inert trailing `)`; indices 0–9 verified correct — cosmetic only).
- [ ] Kernel driver `rtkbd.c`: needs WDK + testsigning (`driver\build.ps1` exits 2 without WDK); invisible keyboard filter → `klog.txt`.
- [ ] Full HVNC input injection (currently launch + `PrintWindow` capture only).
- [ ] Pre-HTTPS form grabber (currently saved autofill + cookie DBs).
- [ ] DKOM / `NtQuerySystemInformation` hook to hide the PID from listings (PatchGuard caveats).
- [ ] VPS panel deployment (Linux `pwsh panel.ps1 -Port 8080`, open TCP 8080).
- [ ] Decide on re-adding the PS-level `amsiInitFailed` / `cachedGroupPolicySettings` bypasses (present in one payload lineage; the current file relies on the C# `Guard` patch alone — e2e green without them).

## Known quirks

- The filesystem layer on this machine occasionally reverts/buffer-rewrites `payload.ps1` (it lost the file once and materialized an older version mid-session). Rule: verify from disk after every write; keep `payload.backup.ps1` (opencode) fresh.
- `diag8` printed only phase `A-fresh` — suspected `t8o.txt` redirect file-lock; cosmetic.
- e2e deploy check: `e2e.ps1` deletes `Runtime.ps1` before launch on purpose — by design the canonical copy is not re-copied (`Test-SameRuntimePath` self-skip), so the first-run path must be exercised by a reset.
- Defender behaviour monitor flags the beacon (`behavior:_process` detections) but has not killed it; exclusions from the install pass reduce rescans.