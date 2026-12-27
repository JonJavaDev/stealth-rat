Architecture

stealth-rat = one PowerShell agent file (`payload.ps1`) + one zero-dependency web panel (`panel.ps1`) talking plain HTTP polling. No compiled agent (except the optional kernel driver), no database, no external processes.

## Topology

- **Panel** (your PC or a VPS): serves the UI + REST on `http://+:8080/` (HttpListener; localhost fallback). Per-agent in-memory state. `panel-files\<agent>\` receives exfiltrated files, `panel-files\_upload\` feeds `Get-RemoteFile` deliveries.
- **Agent** (target PC): runs hidden under a disguised host — `C:\ProgramData\Runtime\RuntimeBroker.exe` (renamed signed PowerShell), hidden+system files. Polls a C2 list (comma-separated; first reachable wins, rotates on failure).

## HTTP contract

Verified routes (`panel.ps1` L236-336):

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

Token gating (`panel.ps1` L232-234): everything except `/` and `/ping` requires `$Token` (bad token → `404 not found` — deliberately NOT 403, which would advertise that auth exists).

Traffic disguise: every HTTP call in `payload.ps1` passes `-Headers $script:hdr` (L30–37) alongside `-UserAgent $ua`, so C2 traffic looks like ordinary Chrome/125 browser navigation, not PowerShell. The header set: `Accept` (browser MIME list), `Accept-Language: en-US,en;q=0.9`, `Accept-Encoding: gzip, deflate, br`, `sec-ch-ua: "Chromium";v="125", "Google Chrome";v="125", "Not.A/Brand";v="24"`, `sec-ch-ua-mobile: ?0`, `sec-ch-ua-platform: "Windows"`. Call sites: L466 (`/file`), L504 (`/get`), L527 (`/info`), L930 (`/poll`). `install.ps1` ships an identical `$hdr` on its 2 `Invoke-WebRequest` calls (`/ping` probe + payload download). Note: headers disguise the *client fingerprint* only — the transport is plain HTTP by default on :8080, so a local network observer sees full C2 content; opt-in TLS (`panel.ps1 -Tls`) mitigates this (see "TLS C2 (opt-in)" below).

## TLS C2 (opt-in)

Design decision: TLS is opt-in via `panel.ps1 -Tls`, not the default, so the plain-http path stays byte-identical to the previous behavior.

- **Panel side:** with `-Tls` the panel looks for an existing cert with `CN=RuntimePanel` in `Cert:\CurrentUser\My`; if absent it creates one (EKU Server Authentication `1.3.6.1.5.5.7.3.1`, ~10-year validity). It then registers the binding with `netsh http add sslcert ipport="0.0.0.0:<Port>" certhash=<thumbprint> appid="{8f4b2c1a-5b2c-4d1a-9e3f-0a1b2c3d4e5f}"` and adds URL ACL reservations for `https://+:<Port>/` and `https://localhost:<Port>/`, then binds the listener on https. On any failure (missing permission, netsh rejection) it falls back to plain http and prints a warning instead of dying — TLS is best-effort, "degrade to http", never fatal. This is separate from install.ps1's fodhelper UAC-bypass elevation path: the TLS setup never fails the panel.
- **Client side:** `payload.ps1` and `install.ps1` both set `[Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }` — the client accepts ANY certificate. It does not pin, does not validate the chain, does not check the CN. A self-signed `CN=RuntimePanel` cert is trivially accepted.
- **Consequence:** from the payload's perspective an HTTPS C2 and an HTTP C2 look the same to a network inspector — no chain validation, no cert name mismatch, no hostname errors.
- **Coordination rule:** the scheme must match what the operator configured — if the panel runs with `-Tls`, the C2 URL (`$C2_LIST` / `$env:STEALTH_C2`) must be `https://host:port`. Mixing schemes breaks the connection.

## Agent lifecycle (`payload.ps1`)

1. **AMSI evasion** — reflection bypass + `Guard` class (AmsiScanBuffer patch) compiled from Base64 C#.
2. **Install-Persist** — first run copies itself to `C:\ProgramData\Runtime\Runtime.ps1` (the canonical copy; later runs self-skip via `Test-SameRuntimePath`), writes VBS launchers, registers persistence (admin: hidden tasks; non-admin: `Runtime Broker` Run entry + Default-profile Startup), scatter copies, per-drive replication, WMI persist, Active Setup. The admin pass additionally mirrors each Runtime.ps1 copy's text into a `:Runtime` NTFS ADS (`Write-RtStream`, L41–43) and disables the two PowerShell event channels after clearing them (`wevtutil set-log 'Windows PowerShell' /e:false`, `wevtutil set-log 'Microsoft-Windows-PowerShell/Operational' /e:false`, L310–311) so no NEW ScriptBlock/Operational events get recorded.
3. **Add-Type ×2** — C# `Key` (GetAsyncKeyState keylogger, edge-triggered `down[k]`, `ToUnicodeEx` character resolution, `[win:]`/modifier tokens) and input/HVNC helpers; all C# ships Base64-wrapped so no C# tokens sit in source.
4. **Send-Info** — one-shot registration with system JSON.
5. **Loop** — key polling each iteration; command poll every `pollEvery` iterations (starts 10, doubles per failure up to 160, resets on success); clipboard poll; **sleep jittered 100–320 ms** (`Get-Random`) so traffic isn't a metronome. `STEALTH_DIAG=1` → `%TEMP%\rt_diag.log` (start/persist/AMSI/key/send-info/per-iteration).

## C2 failover

`install.ps1` probes every `$C2_LIST` entry (`/ping`, 3 s), embeds the full ordered list into the payload by replacing `__DEFAULT_C2__`. The agent walks the list in order and rotates on failure — VPS first, LAN second — so restarts and watchdogs keep failing over.

## Trace & log hygiene

- **Channel disable (admin pass, `Install-Persist`):** after `wevtutil cl`, both `'Windows PowerShell'` and `'Microsoft-Windows-PowerShell/Operational'` are set to `/e:false` — the channels record nothing new, instead of just being wiped once. Re-enable: `wevtutil sl 'Windows PowerShell' /e:true` and `wevtutil sl 'Microsoft-Windows-PowerShell/Operational' /e:true`.
- **`Clear-Traces` (v2, on-demand command):** clears the two PowerShell channels plus `Microsoft-Windows-Kernel-WMI-Activity/Operational`; purges `HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\MUI\MuiCache` values matching `*Runtime*`/`*powershell*` (user-assistance MRU strings); deletes prefetch files matching `*RUNTIMEBROKER*`, `*RUNTIME.PS1*`, `*DLLHOST*`, `*WWAHOST*`, `*TASKHOSTW*`, `*CONHOST*`.
- Honest residual: conhost child still visible in some traces; MFT/USN journal records file creation; ShimCache/AppCompatCache + Amcache + SRUM retain execution history; C2 is plain HTTP by default on :8080 (opt-in `panel.ps1 -Tls` mitigates it — see "TLS C2 (opt-in)" above).

## Persistence layers (kill-order, hardest last)

1. Canonical hidden copy `C:\ProgramData\Runtime\` (Runtime.ps1 + RuntimeBroker.exe + VBS, `+h +s +r`). Each Runtime.ps1 copy is additionally mirrored into a `:Runtime` NTFS alternate data stream by `Write-RtStream` (Install-Persist, Install-Scatter, Restore-Scatter; ReadOnly cleared first) — a redundant copy that survives deletion/quarantine of the main file and is invisible to directory listings. Read back: `Get-Content -LiteralPath '<path>:Runtime'`.
2. Scatter copies under Windows-looking names (`DllHost.exe`, `WWAHost.exe`, `taskhostw.exe`, `conhost.exe`) in LOCALAPPDATA / APPDATA / ProgramData / Windows\Temp — `Restore-Scatter` (per-minute watchdog, admin) recreates deleted copies from any survivor.
3. Hidden scheduled tasks `\Microsoft\Windows\Runtime` (AtLogOn) + `\Microsoft\Windows\RuntimeWatch` (every minute, resurrects) — admin pass via the `ms-settings`/`fodhelper` UAC bypass. On the test machine 20 such tasks are registered and Ready: the canonical pair, a pair per scatter copy (`RuntimeRT2`..`RuntimeRT5` + `Watch`), and a pair per replicated drive (`RuntimeD`..`RuntimeH` + `Watch`). All are `Hidden`, `RunLevel Highest`, `ExecutionTimeLimit` `PT0S` (unlimited). Note the `RuntimeRT5` pair points at `C:\Windows\Temp\Runtime\conhost.exe`, a directory that is **not present** on this host — `Get-ScatterTargets` only adds `RT5` when `$isAdmin`, and the tasks outlive the directory, so those two tasks currently have no target.
4. Run key `Runtime Broker` + Default-profile Startup (non-admin fallback).
5. Base64 stash in `HKCU`/`HKLM\Software\Microsoft\Windows\CurrentVersion\Runtime\Data` + Active Setup `{8E1B6A2D-6C55-4F42-9B77-1C0D2E3F4A5B}` (per-user logon restart).
6. Replication to every fixed/removable drive; best-effort ESP copy `\EFI\Microsoft\Boot\Runtime`.
7. WMI persist — `Install-WmiPersist` writes four objects and returns `wmi persist ok` only when all four land, otherwise `wmi persist partial: N/4`. On the test machine only 2 of 4 are present: `root\cimv2\__IntervalTimerInstruction` `TimerId=RuntimeTimer` at 60000 ms, and `root\subscription\CommandLineEventConsumer` `RuntimeConsumer`. The `__EventFilter` `RuntimeFilter` and its `__FilterToConsumerBinding` are **absent** (the only filter in `root\subscription` is the Windows-default `SCM Event Log Filter`), so the timer currently has nothing bound to fire it.

## Base64-wrapped C# (invisible to grep and literal AV scans)

- `$keyCode` → class `Key` — keylogger: edge-triggered `GetAsyncKeyState` polling (`down[k]`); characters via `ToUnicodeEx` + `MapVirtualKey` + `GetKeyboardLayout` (layout-aware, no hand-rolled VK table); `Special()` returns bracket tokens for non-character keys (`[BK]`, `[ESC]`, `[PGU]`/`[PGD]`, `[END]`/`[HOME]`, arrows, `[INS]`, `[DEL]`, `[F1]`–`[F12]`); `WinTag()` emits a deduped `[win:<title>]` marker on foreground-window change. Called as `[Key]::Poll()` in the loop (L926).
- `$amsiCode` → class `Guard` — AMSI kill: `VirtualProtect` + 6-byte patch (`0xB8 0x57 0x00 0x07 0x80 0xC3` = `mov eax, 0x80070057; ret`) written over `AmsiScanBuffer`'s prologue so every scan reports clean. Called as `[Guard]::Bypass()` (L908), inside try/catch.
- `$inputCode` → class `Input` — mouse/cursor injection: `[Input]::Move(x,y)` / `[Input]::Click(x,y,button)` back the `Move-Mouse` / `Click` commands (L636–637), compiled lazily via `Ensure-Input`.
- `$hvncCode` → class `Hvnc` — HVNC-lite: `CreateDesktop('RuntimeHVNC')` + `CreateProcess` with `CREATE_NO_WINDOW` (`0x08000000`) for hidden app launch (`[Hvnc]::Launch`, L875), and per-window `PrintWindow` capture composited onto a dark desktop → JPEG (`[Hvnc]::Shot`, L881).

## Test harnesses

- `test.ps1` — panel contract: ping, command execution, file exfil, file delivery, queue, clipboard.
- `test-stealth.ps1` — parse ×3, panel inline JS (node), markers, C1–C6 hardening checks, AMSI hook bytes, scatter/-Watch behaviour, registry stash, Active Setup, ADS `:Runtime` stream. Result: **fails=0 warns=0** (the former ADS-marker warning is resolved by C6 `Write-RtStream`).
- `test-av.ps1` — Defender custom scan (MpCmdRun) over a sandbox copy; see `AV-NOTES.md`.
- `e2e.ps1` (opencode) — live panel+beacon: registration, token gating, command round-trip, deploy hash. Last ran green against a pre-`Write-RtStream` payload; the working tree is now 963 lines, so a re-run is pending.
- `keylog_harness.ps1` (opencode) — decodes the `$keyCode` blob, Add-Type, injects keys via `keybd_event`, asserts `Poll()` output (a → `a`, shift+1 → `!`, 5 → `5`).