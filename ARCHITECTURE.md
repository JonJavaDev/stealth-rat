# Architecture

stealth-rat = one PowerShell agent file (`payload.ps1`) + one zero-dependency web panel (`panel.ps1`) talking plain HTTP polling. No compiled agent (except the optional kernel driver), no database, no external processes.

## Topology

- **Panel** (your PC or a VPS): serves the UI + REST on `http://+:8080/` (HttpListener; localhost fallback). Per-agent in-memory state. `panel-files\<agent>\` receives exfiltrated files, `panel-files\_upload\` feeds `Get-RemoteFile` deliveries.
- **Agent** (target PC): runs hidden under a disguised host — `C:\ProgramData\Runtime\RuntimeBroker.exe` (renamed signed PowerShell), hidden+system files. Polls a C2 list (comma-separated; first reachable wins, rotates on failure).

## HTTP contract

Verified routes (`panel.ps1` L202-290):

| Endpoint | Direction | Purpose |
|---|---|---|
| `/ping` | probe | liveness; also used by `install.ps1` to pick the C2 |
| `/info?id=&tk=` | agent → panel | one-shot registration + system info (os, user, host, x64, ps version, uptime) |
| `/poll?id=&tk=` | agent → panel | command-queue fetch (returns queued command or `cid=0`) |
| `/out?id=&tk=` | agent → panel | command output + status |
| `/keys?id=&tk=` | agent → panel | keylogger buffer flush |
| `/clip?id=&tk=` | agent → panel | clipboard text |
| `/file?id=&tk=` | agent → panel | file exfil (`Send-File`) |
| `/upload?agent=&name=` | panel UI | file upload (lands in `panel-files\_upload\`) |
| `/get?id=&tk=` | agent → panel | fetch an uploaded file to target `%TEMP%` |
| `/api/state?tk=` | panel UI | state feed (all agents, token-gated) |
| `/api/cmd?tk=` | panel UI → queue | POST a command for one agent |
| `/dl` | panel | file download with image MIME so previews render inline |

Token gating (`panel.ps1` L196): everything except `/` and `/ping` requires `$Token` (403 without).

## Agent lifecycle (`payload.ps1`)

1. **AMSI evasion** — reflection bypass + `Guard` class (AmsiScanBuffer patch) compiled from Base64 C#.
2. **Install-Persist** — first run copies itself to `C:\ProgramData\Runtime\Runtime.ps1` (the canonical copy; later runs self-skip via `Test-SameRuntimePath`), writes VBS launchers, registers persistence (admin: hidden tasks; non-admin: `Runtime Broker` Run entry + Default-profile Startup), scatter copies, per-drive replication, WMI persist, Active Setup.
3. **Add-Type ×2** — C# `Key` (GetAsyncKeyState keylogger, edge-triggered `down[k]`, shift/caps aware) and input/HVNC helpers; all C# ships Base64-wrapped so no C# tokens sit in source.
4. **Send-Info** — one-shot registration with system JSON.
5. **Loop** — key polling each iteration; command poll every `pollEvery` iterations (starts 10, doubles per failure up to 160, resets on success); clipboard poll; **sleep jittered 100–320 ms** (`Get-Random`) so traffic isn't a metronome. `STEALTH_DIAG=1` → `%TEMP%\rt_diag.log` (start/persist/AMSI/key/send-info/per-iteration).

## C2 failover

`install.ps1` probes every `$C2_LIST` entry (`/ping`, 3 s), embeds the full ordered list into the payload by replacing `__DEFAULT_C2__`. The agent walks the list in order and rotates on failure — VPS first, LAN second — so restarts and watchdogs keep failing over.

## Persistence layers (kill-order, hardest last)

1. Canonical hidden copy `C:\ProgramData\Runtime\` (Runtime.ps1 + RuntimeBroker.exe + VBS, `+h +s +r`).
2. Scatter copies under Windows-looking names (`DllHost.exe`, `WWAHost.exe`, `taskhostw.exe`, `conhost.exe`) in LOCALAPPDATA / APPDATA / ProgramData / Windows\Temp — `Restore-Scatter` (per-minute watchdog, admin) recreates deleted copies from any survivor.
3. Hidden scheduled tasks `\Microsoft\Windows\Runtime` (AtLogOn) + `\Microsoft\Windows\RuntimeWatch` (every minute, resurrects) — admin pass via fodhelper UAC bypass.
4. Run key `Runtime Broker` + Default-profile Startup (non-admin fallback).
5. Base64 stash in `HKCU`/`HKLM\Software\Microsoft\Windows\CurrentVersion\Runtime\Data` + Active Setup `{8E1B6A2D-6C55-4F42-9B77-1C0D2E3F4A5B}` (per-user logon restart).
6. Replication to every fixed/removable drive; best-effort ESP copy `\EFI\Microsoft\Boot\Runtime`.
7. WMI persist.

## Base64-wrapped C# (invisible to grep and literal AV scans)

- `$keyCode` → class `Key` (keylogger)
- `$amsiCode` → class `Guard` (AmsiScanBuffer patch, VirtualProtect)
- `$inputCode` → mouse/cursor injection
- `$hvncCode` → HVNC-lite (hidden desktop + PrintWindow capture)

## Test harnesses

- `test.ps1` — panel contract: ping, command execution, file exfil, file delivery, queue, clipboard.
- `test-stealth.ps1` — parse ×3, panel inline JS (node), markers, scatter/-Watch behaviour, registry stash, Active Setup. Result: fails=0 warns=1 (ADS marker).
- `test-av.ps1` — Defender custom scan (MpCmdRun) over a sandbox copy; see `AV-NOTES.md`.
- `e2e.ps1` (opencode) — live panel+beacon: registration, token gating, command round-trip, deploy hash. All green on the 874-line payload.
- `keylog_harness.ps1` (opencode) — decodes the `$keyCode` blob, Add-Type, injects keys via `keybd_event`, asserts `Poll()` output (a → `a`, shift+1 → `!`, 5 → `5`).